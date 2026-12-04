package HPS::Segment;
# Segments: a VXLAN workload network made and removed at run time (docs/TENANTS.md "Segments",
# docs/CLUSTER-CONFIG.md). A segment is a network_layout entry of kind vxlan written by a verb
# instead of by hand:
#
#   "<name>": {"kind":"vxlan","vni":N,"over":"<transit net>","bridge":"br-sN",
#              "purpose":"workload","segment":true,"tenant":"<t>"}      (tenant optional)
#
# HPS supplies the bare network only: no cidr, no DHCP, no address service. Those are the tenant's
# (its own router on the segment). VNI 10000 to 19999 are the ones this module hands out (the lowest
# number no layout entry uses); a hand-written network keeps whatever number it has.
#
# Both tools use it: bin/hps-segment (the operator, not capped) and bin/hps-tenant segment (the
# tenant, capped by the segments figure of its allocation). A tenant's segment is stored as
# <tenant>-<short>; every output shows the full name.
#
# create: refuse an existing name, allocate the VNI, write the layout (HPS::ClusterConfig, which
# validates the whole layout), add the name to the owner's allocation nets (layout and allocation
# change together or not at all), then build the network on every transit host with the call the
# workload create and net-up make (HPS::Vxlan::host_plan, net-vxlan-ensure). A host that cannot be
# reached or fails is reported and does not undo the segment: the next net-up, workload create or
# start builds it there.
#
# remove: only a segment (never a hand-written network); refused while a stored definition names it
# or an allocation other than the owner's lists it, or when it is the owner's only network. The node
# script net-vxlan-remove runs on every transit host (a host that fails, is unreachable or has an
# older bundle without the script is reported and does not stop the removal), then the owner's
# allocation and the layout lose it.
#
# All changes run under one flock (<workload definitions dir>/.segment.lock). The metadata steps also
# take the define lock, so a tenant define cannot name a segment while it is being removed.
#
# Results: create and remove return a hash with hosts => [{host, ok, error?}] and the count of hosts
# not built or not cleaned; refusals die as HPS::Keysafe::Error (usage, refused, failed).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Fcntl qw(O_WRONLY O_CREAT O_NOFOLLOW LOCK_EX);
use JSON::PP ();
use HPS::Registry ();
use HPS::Keysafe ();
use HPS::Event ();
use HPS::Storage ();
use HPS::Workload ();
use HPS::Allocation ();
use HPS::Capacity ();
use HPS::ClusterConfig ();
use HPS::Vxlan ();
use HPS::CarryIn ();

our $VNI_MIN = 10_000;
our $VNI_MAX = 19_999;
our $MAX_NAME = 40;
our $REMOVE_SCRIPT = 'net-vxlan-remove';

my $NAME_RE  = qr/\A[a-z][a-z0-9-]{0,39}\z/;
my $SHORT_RE = qr/\A[a-z][a-z0-9-]{0,15}\z/;

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub _msg ($e) { return ref $e && $e->can('message') ? $e->message : ($e =~ s/\s+\z//r) }

# new(registry => $reg, cluster => NAME, runner => obj with call(mac, script, args, input),
#     logger => sub ($level, $msg), by => NAME, wl => an HPS::Workload (to read the stored definitions))
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    return bless {
        registry => $reg, cluster => $opt{cluster}, runner => $opt{runner},
        logger => $opt{logger} // \&_default_logger, wl => $opt{wl},
        by => $opt{by} // HPS::Event::acting_user('operator'),
    }, $class;
}

sub _default_logger ($level, $msg) {
    return if $ENV{HPS_SEGMENT_NO_SYSLOG} || $ENV{HPS_WORKLOAD_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-segment: $msg");
    };
    return;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

# An event line (docs/LOGGING.md): kind workload, subject segment:<name>. Ordinary lines carry no
# word hps-log reads as a severity (refused, failed, denied, error) and no word it withholds.
sub _event ($self, $pri, $name, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) },
        pri => $pri, kind => 'workload', subject => "segment:$name", state => $state, text => $text);
    return;
}

sub registry ($self) { return $self->{registry} }
sub _cluster ($self) { return $self->{cluster} //= $self->{registry}->active_cluster }
sub _runner ($self) { return $self->{runner} //= HPS::Storage::Runner::HpsRun->new }

sub _wl ($self) {
    return $self->{wl} //= HPS::Workload->new(registry => $self->{registry}, runner => $self->_runner,
        logger => $self->{logger}, by => $self->{by});
}

# _layout(): ($hashref, $text). The stored network_layout, {} and '' when there is none.
sub _layout ($self) {
    my ($reg, $c) = ($self->{registry}, $self->_cluster);
    return ({}, '') unless $reg->cluster_exists($c, 'network_layout');
    my $text = $reg->cluster_get($c, 'network_layout');
    my $data = eval { $reg->cluster_get_json($c, 'network_layout') };
    _fail('failed', 'the cluster key network_layout cannot be read') unless ref $data eq 'HASH';
    return ($data, $text);
}

# _write_layout(\%layout): store it through HPS::ClusterConfig (the whole layout is validated).
sub _write_layout ($self, $layout) {
    my $cc = HPS::ClusterConfig->new(registry => $self->{registry}, cluster => $self->_cluster, logger => sub { });
    my $r = $cc->set('network_layout', JSON::PP->new->canonical->encode($layout));
    unless ($r->{ok}) {
        my $e = $r->{errors}[0];
        _fail('refused', 'the layout would not be valid: ' . ($e ? $e->{message} : 'unknown'));
    }
    return;
}

# _restore_layout($text): put the stored text back (undo); an empty text is a layout that was not there.
sub _restore_layout ($self, $text) {
    my ($reg, $c) = ($self->{registry}, $self->_cluster);
    if (length $text) { $reg->cluster_set($c, 'network_layout', $text) }
    else { $reg->cluster_unset($c, 'network_layout') }
    return;
}

# _lock($file): an exclusive flock on <definitions dir>/$file, held while the handle lives.
sub _lock ($self, $file) {
    my $dir = $self->{registry}->workload_dir($self->_cluster);
    HPS::Registry::mkdir_p($dir);
    sysopen(my $fh, "$dir/$file", O_WRONLY | O_CREAT | O_NOFOLLOW, 0660) or _fail('failed', "cannot take the segment lock: $!");
    flock($fh, LOCK_EX) or _fail('failed', "cannot take the segment lock: $!");
    return $fh;
}

sub _safe ($s) { $s = defined $s ? "$s" : ''; $s =~ s/[^A-Za-z0-9._-]/?/g; return length $s > 48 ? substr($s, 0, 48) . '...' : $s }

#--- names, numbers, the transit network ----------------------------------------------

# full_name($tenant, $short): <tenant>-<short>; dies (refused) when the short name or the whole is not allowed.
sub full_name ($tenant, $short) {
    _fail('refused', "the segment name must match $SHORT_RE (1-16 of a-z 0-9 -, starting with a letter)")
        unless defined $short && $short =~ $SHORT_RE;
    my $full = "$tenant-$short";
    _fail('refused', "the segment name $full has " . length($full) . " characters; a segment name has at most $MAX_NAME (the tenant name, a dash and the name given)")
        if length $full > $MAX_NAME;
    return $full;
}

# next_vni(\%layout): the lowest number in the reserved range no layout entry uses.
sub next_vni ($layout) {
    my %used = map { $_->{vni} => 1 } grep { ref $_ eq 'HASH' && defined $_->{vni} && !ref $_->{vni} } values %$layout;
    for my $v ($VNI_MIN .. $VNI_MAX) {
        return $v unless $used{$v};
    }
    _fail('refused', "no VXLAN number is free in $VNI_MIN to $VNI_MAX");
}

# transit_for(\%layout, $over): the name of the transit network a new segment goes over.
sub transit_for ($layout, $over) {
    my @t = grep { ref $layout->{$_} eq 'HASH' && !defined $layout->{$_}{kind} && ($layout->{$_}{purpose} // '') eq 'transit' } sort keys %$layout;
    if (defined $over) {
        _fail('refused', "network '$over' is not a transit network of the layout (purpose transit)") unless grep { $_ eq $over } @t;
        return $over;
    }
    _fail('refused', 'the layout has no transit network (purpose transit): a segment is carried over one') unless @t;
    _fail('refused', 'the layout has more than one transit network (' . join(', ', @t) . '): give --over NAME') if @t > 1;
    return $t[0];
}

# resolve($layout, $tenant, $typed): the full name of the tenant's segment the caller typed (the full
# name, else <tenant>-<typed>), or undef when it is not a segment of that tenant.
sub resolve ($layout, $tenant, $typed) {
    return unless defined $typed && $typed =~ $NAME_RE;
    for my $cand ($typed, "$tenant-$typed") {
        next unless length $cand <= $MAX_NAME && HPS::Vxlan::is_segment($layout, $cand);
        my $t = $layout->{$cand}{tenant};
        return $cand if defined $t && $t eq $tenant;
    }
    return;
}

#--- the stored definitions and allocations that name a network ---------------------------------

# _users($name): ([workload names whose stored definition names the network], [tenants whose allocation lists it]).
# A definition or an allocation that cannot be read is a failure, never "none".
sub _users ($self, $name) {
    my $defs = eval { HPS::Capacity::definitions($self->_wl) };
    _fail('failed', 'the stored definitions cannot all be read: ' . _msg($@)) unless $defs;
    my @w = sort map { $_->{name} } grep { grep { $_ eq $name } @{ $_->{nets} } } @$defs;
    my @t;
    for my $t (HPS::Allocation::tenants($self->{registry}, $self->_cluster)) {
        my $a = HPS::Allocation::get($self->{registry}, $self->_cluster, $t);    # dies (refused) when it cannot be read
        push @t, $t if $a && grep { $_ eq $name } @{ $a->{nets} };
    }
    my %own = map { $_->{name} => $_->{tenant} } @$defs;    # the label of each workload, for a message to a tenant
    return (\@w, \@t, \%own);
}

#--- the hosts ----------------------------------------------------------------------

# _transit_hosts(\%layout, $over): [{mac, name, refused?}], every transit host.
sub _transit_hosts ($self, $layout, $over) {
    return [ HPS::Vxlan::transit_hosts($self->{registry}, $self->_cluster, $layout->{$over}) ];
}

sub _last ($text) { my ($l) = reverse grep { length } split /\n/, ($text // ''); return $l // '' }

# _build($name, \%layout): net-vxlan-ensure on every transit host. [{host, ok, error?}].
sub _build ($self, $name, $layout) {
    my (@out);
    for my $h (@{ $self->_transit_hosts($layout, $layout->{$name}{over}) }) {
        my $row = { host => $h->{name}, mac => $h->{mac}, ok => 0 };
        push @out, $row;
        if ($h->{refused}) {
            $row->{error} = "no address on the transit network: $h->{refused}";
            next;
        }
        my ($x) = HPS::Vxlan::host_plan($self->{registry}, $h->{mac}, layout => $layout, only => [$name], cluster => $self->_cluster);
        if (!$x || $x->{refused}) {
            $row->{error} = $x ? $x->{refused} : 'no plan for the host';
            next;
        }
        my $r = eval { $self->_runner->call(mac => $h->{mac}, script => $x->{script}, args => [ @{ $x->{args} } ], input => undef) };
        if (!$r) {
            $row->{error} = 'the call failed: ' . _msg($@);
        }
        elsif ($r->{rc} != 0) {
            $row->{error} = _last($r->{stderr}) || "$x->{script} exited $r->{rc}";
        }
        else { $row->{ok} = 1 }
    }
    return \@out;
}

# _clean($vni, $bridge, $over, \%layout): net-vxlan-remove on every transit host. [{host, ok, error?}].
sub _clean ($self, $vni, $bridge, $over, $layout) {
    my @out;
    for my $h (@{ $self->_transit_hosts($layout, $over) }) {
        my $row = { host => $h->{name}, mac => $h->{mac}, ok => 0 };
        push @out, $row;
        my $r = eval { $self->_runner->call(mac => $h->{mac}, script => $REMOVE_SCRIPT, args => [ "$vni", $bridge ], input => undef) };
        if (!$r) { $row->{error} = 'the call failed: ' . _msg($@) }
        elsif ($r->{rc} == 0) { $row->{ok} = 1 }
        elsif (HPS::CarryIn::_absent($r)) { $row->{error} = "the host's bundle has no $REMOVE_SCRIPT (an older bundle): its links stay until it reboots" }
        else { $row->{error} = _last($r->{stderr}) || "$REMOVE_SCRIPT exited $r->{rc}" }
    }
    return \@out;
}

#--- create ----------------------------------------------------------------------------------

# create(name => NAME, tenant => T, over => NET, as_tenant => 0|1)
# With tenant, name is the short name and the stored name <tenant>-<name>. as_tenant (the tenant's own
# verb): the segments figure of its allocation caps the number; an operator's create is not capped but
# counts. Returns {name, vni, bridge, over, tenant, hosts => [...], not_built => N}.
sub create ($self, %a) {
    my ($tenant, $name) = ($a{tenant}, $a{name});
    _fail('usage', 'a segment name is needed') unless defined $name;
    if (defined $tenant) {
        _fail('usage', "the tenant is $HPS::Workload::TENANT_RULE") unless HPS::Workload::valid_tenant($tenant);
        $name = full_name($tenant, $name);
    }
    else {
        _fail('refused', "the segment name must match $NAME_RE (1-40 of a-z 0-9 -, starting with a letter)") unless $name =~ $NAME_RE;
    }
    my $seg = $self->_lock('.segment.lock');
    my ($layout, $entry, $old_text, $alloc);
    {
        my $dl = $self->_lock('.define.lock');
        my $text;
        ($layout, $text) = $self->_layout;
        $old_text = $text;
        if (exists $layout->{$name}) {
            _fail('refused', $a{as_tenant}
                ? (HPS::Vxlan::is_segment($layout, $name) && ($layout->{$name}{tenant} // '') eq $tenant ? "the segment $name exists already" : "the name $name is not available")
                : "network '$name' is already in the layout");
        }
        # What the layout and the numbers say is the operator's: a tenant is told no more than that.
        my $hide = sub ($code) {
            my @r = eval { $code->() };
            return @r unless $@;
            my $e = $@;
            die $e unless $a{as_tenant};
            $self->_event('notice', $name, 'refused', "create segment $name for tenant $tenant not made: " . _msg($e));
            _fail('refused', 'a segment cannot be made now; the HPS operator has the detail');
        };
        my ($over) = $hide->(sub { transit_for($layout, $a{over}) });
        if (defined $tenant) {
            $alloc = HPS::Allocation::get($self->{registry}, $self->_cluster, $tenant)
                or _fail('refused', "tenant $tenant has no allocation: the HPS operator sets one before a segment is made for it");
            if ($a{as_tenant}) {
                my $have = () = HPS::Vxlan::segments($layout, tenant => $tenant);
                _fail('refused', "tenant $tenant: segments would exceed the allocation: limit $alloc->{segments}, in use $have, requested 1; " . ($alloc->{segments} > $have ? $alloc->{segments} - $have : 0) . ' remain')
                    if $have + 1 > $alloc->{segments};
            }
        }
        my ($vni) = $hide->(sub { next_vni($layout) });
        $entry = { kind => 'vxlan', vni => $vni + 0, over => $over, bridge => "br-s$vni", purpose => 'workload',
            segment => JSON::PP::true, (defined $tenant ? (tenant => $tenant) : ()) };
        my %new = (%$layout, $name => $entry);
        $hide->(sub { $self->_write_layout(\%new) });
        if (defined $tenant) {
            my $ok = eval {
                my %n = %$alloc;
                delete @n{qw(set_at set_by)};
                $n{nets} = [ sort(@{ $alloc->{nets} }, $name) ];
                HPS::Allocation::set($self->{registry}, $self->_cluster, $tenant, \%n, at => $self->{registry}->timestamp, by => $self->{by});
                1;
            };
            unless ($ok) {
                my $e = $@;
                eval { $self->_restore_layout($old_text) };
                my $undone = $@ ? 'the layout could not be put back: ' . _msg($@) : 'nothing was changed';
                $self->_log('err', "segment $name: the allocation of tenant $tenant could not be written ("
                    . _msg($e) . "); $undone");
                _fail('failed', "the allocation of tenant $tenant could not be written; $undone");
            }
        }
        $layout = \%new;
    }
    $self->_event('notice', $name, 'created', "segment $name created by $self->{by}: vni $entry->{vni} bridge $entry->{bridge} over $entry->{over}"
        . (defined $tenant ? " for tenant $tenant" : ''));
    my $hosts = $self->_build($name, $layout);
    my @bad = grep { !$_->{ok} } @$hosts;
    $self->_event('warning', $name, 'failed', "segment $name is not built on host $_->{host}: $_->{error}") for @bad;
    return { name => $name, vni => $entry->{vni}, bridge => $entry->{bridge}, over => $entry->{over}, tenant => $tenant,
        hosts => $hosts, not_built => scalar(@bad) };
}

#--- remove ----------------------------------------------------------------------------------

# remove(name => NAME, as_tenant => T)
# as_tenant: the tenant's own verb; name is as typed (the full name or the short one), and anything
# that is not a segment of that tenant is the one refusal "no segment <typed> of tenant <t>" (kind notfound).
# Returns {name, hosts => [...], not_cleaned => N}.
sub remove ($self, %a) {
    my ($typed, $as) = ($a{name}, $a{as_tenant});
    _fail('usage', 'a segment name is needed') unless defined $typed;
    my $seg = $self->_lock('.segment.lock');
    my $dl  = $self->_lock('.define.lock');
    my ($layout, $old_text) = $self->_layout;
    my $name;
    if (defined $as) {
        $name = resolve($layout, $as, $typed);
        _fail('notfound', 'no segment ' . _safe($typed) . ' of tenant ' . _safe($as)) unless defined $name;    # the one refusal, whatever the reason
    }
    else {
        $name = $typed;
        _fail('refused', "no segment '" . _safe($name) . "' in the layout") unless $name =~ $NAME_RE && ref $layout->{$name} eq 'HASH' && HPS::Vxlan::is_vxlan($layout, $name);
        _fail('refused', "network '$name' is not a segment: a network written by hand is never removed by this verb")
            unless HPS::Vxlan::is_segment($layout, $name);
    }
    my $entry  = $layout->{$name};
    my $owner  = $entry->{tenant};
    my ($works, $tenants, $labels) = $self->_users($name);
    my @others = grep { !defined $owner || $_ ne $owner } @$tenants;
    my $why;
    if (@$works) {
        # A tenant is told which of ITS OWN workloads hold the segment (a stored definition with no machine too), and only how many belong to others.
        my @mine = defined $as ? grep { defined $labels->{$_} && $labels->{$_} eq $as } @$works : ();
        my $other = defined $as ? @$works - @mine : 0;
        $why = defined $as
            ? 'the segment ' . $name . ' is used by ' . (@mine ? (@mine == 1 ? 'a workload of yours' : scalar(@mine) . ' workloads of yours') . ' (' . join(', ', map { _safe($_) } @mine) . ')' : 'a workload')
                . ($other ? ($other == 1 ? ' and 1 of another owner' : " and $other of another owner") : '') . ': destroy it, or define it without the segment, first'
            : "segment $name is named by " . scalar(@$works) . ' stored definition' . (@$works == 1 ? '' : 's') . ' (' . join(', ', @$works)
                . '): destroy --forget them or define them without it first';
    }
    elsif (@others) {
        $why = defined $as
            ? "the segment $name cannot be removed; the HPS operator has the detail"
            : "segment $name is in the allocation of tenant" . (@others == 1 ? '' : 's') . ' ' . join(', ', @others) . ': take it out of ' . (@others == 1 ? 'that allocation' : 'those allocations') . ' first';
    }
    my $alloc;
    if (!$why && defined $owner && grep { $_ eq $owner } @$tenants) {
        $alloc = HPS::Allocation::get($self->{registry}, $self->_cluster, $owner);
        $why = defined $as
            ? "the segment $name is the only network of the allocation; the HPS operator adds another network first"
            : "segment $name is the only network in the allocation of tenant $owner: an allocation keeps at least one network (add another with hps-tenant-admin set first)"
            if @{ $alloc->{nets} } <= 1;
    }
    _fail('refused', $why) if $why;

    my $hosts = $self->_clean($entry->{vni}, $entry->{bridge}, $entry->{over}, $layout);
    my @bad = grep { !$_->{ok} } @$hosts;
    if (defined $alloc) {
        my %n = %$alloc;
        delete @n{qw(set_at set_by)};
        $n{nets} = [ grep { $_ ne $name } @{ $alloc->{nets} } ];
        HPS::Allocation::set($self->{registry}, $self->_cluster, $owner, \%n, at => $self->{registry}->timestamp, by => $self->{by});
    }
    my %new = %$layout;
    delete $new{$name};
    my $ok = eval { $self->_write_layout(\%new); 1 };
    unless ($ok) {
        my $e = $@;
        if (defined $alloc) {    # put the allocation back: layout and allocation change together
            eval { HPS::Allocation::set($self->{registry}, $self->_cluster, $owner, { map { $_ => $alloc->{$_} } grep { !/\Aset_(?:at|by)\z/ } keys %$alloc },
                at => $alloc->{set_at}, by => $alloc->{set_by}) };
        }
        _fail('failed', "segment $name: the layout could not be written (" . _msg($e) . '); the node links are gone and the next net-up builds them again');
    }
    $self->_event('notice', $name, 'destroyed', "segment $name removed by $self->{by}" . (defined $owner ? " (tenant $owner)" : '')
        . ': cleaned on ' . scalar(grep { $_->{ok} } @$hosts) . ' of ' . scalar(@$hosts) . ' host(s)');
    $self->_event('warning', $name, 'failed', "segment $name is not cleaned on host $_->{host}: $_->{error}") for @bad;
    return { name => $name, vni => $entry->{vni}, bridge => $entry->{bridge}, tenant => $owner, hosts => $hosts, not_cleaned => scalar(@bad) };
}

#--- list and show -----------------------------------------------------------------------------

# _row($name, \%entry, \%names_by_net, \%layout)
# mtu: what the segment's bridge and VXLAN carry (net-vxlan-ensure --mtu): the entry's own mtu, else its transit
# network's MTU (9000 unless the layout says) less the 50 bytes of VXLAN over IPv4. Worked out from the layout alone,
# no node is asked; a card on the segment is given it by vm-define (docs/TENANTS.md).
sub _row ($name, $e, $works, $layout) {
    return { name => $name, vni => $e->{vni} + 0, bridge => $e->{bridge}, over => $e->{over}, tenant => $e->{tenant},
        mtu => HPS::ClusterConfig::vxlan_mtu($e, $layout->{ $e->{over} // '' }),
        workloads => scalar(@{ $works->{$name} // [] }), workload_names => [ @{ $works->{$name} // [] } ] };
}

sub _workloads_by_net ($self) {
    my $defs = eval { HPS::Capacity::definitions($self->_wl) };
    _fail('failed', 'the stored definitions cannot all be read: ' . _msg($@)) unless $defs;
    my %w;
    for my $d (@$defs) {
        push @{ $w{$_} }, $d->{name} for @{ $d->{nets} };
    }
    return \%w;
}

# list(tenant => T): the segments, sorted: [{name, vni, bridge, over, mtu, tenant, workloads, workload_names}].
sub list ($self, %a) {
    my ($layout) = $self->_layout;
    my $works = $self->_workloads_by_net;
    my @names = exists $a{tenant} ? HPS::Vxlan::segments($layout, tenant => $a{tenant}) : HPS::Vxlan::segments($layout);
    return [ map { _row($_, $layout->{$_}, $works, $layout) } @names ];
}

# show($name): the row of one segment; dies (refused) when it is not one.
sub show ($self, $name) {
    my ($layout) = $self->_layout;
    _fail('refused', "no segment '" . _safe($name) . "' in the layout") unless defined $name && HPS::Vxlan::is_segment($layout, $name);
    return _row($name, $layout->{$name}, $self->_workloads_by_net, $layout);
}

1;

__END__

=head1 NAME

HPS::Segment - VXLAN segments made and removed at run time

=head1 FUNCTIONS

C<new(%opt)>, C<create(name =E<gt> N, tenant =E<gt> T, over =E<gt> NET, as_tenant =E<gt> 0|1)>,
C<remove(name =E<gt> N, as_tenant =E<gt> T)>, C<list(tenant =E<gt> T)>, C<show($name)>; helpers
C<full_name($tenant, $short)>, C<next_vni(\%layout)>, C<transit_for(\%layout, $over)>,
C<resolve(\%layout, $tenant, $typed)>.

=cut
