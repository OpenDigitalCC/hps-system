package HPS::Placement;
# Where a tenant's machines go when its allocation names several compute hosts
# (docs/TENANTS.md, "Placement"). The choice is made once, at tenant define, and
# written into the stored definition as each VM's compute_host; nothing moves a
# machine afterwards. An operator's define names its host and is not placed.
#
# A candidate host of the allocation is: in the registry; paired (host key
# ctrl_exec_paired_at); not marked powered off (powered_off_at); not draining
# (drain); and with memory room for the VM by the rule HPS::Capacity::check_room
# applies (the node's guest memory limit minus what the other stored definitions
# commit there). A host whose limit cannot be read is not a candidate. This is the one
# "host is usable" predicate (host_state); Autostart and Monitor keep their own.
#
# Order: the host with the fewest VMs of this tenant, then the most memory left
# (limit minus committed), then the host name. A workload with several VMs places
# each in turn by the same rule, counting the VMs placed so far in the same define.
#
# apart_from (a workload-level list of the tenant's own workload names): a host that
# carries a VM of a named workload is not a candidate for any VM of this workload. It is
# checked at define only and is not looked at again.
#
# plan() holds the rules and takes plain data, so it is tested without a cluster;
# assign() reads the registry, the stored definitions and the nodes, and calls it.
# The tenant is told only the two lines of message(); the detail of each host goes to
# the log (an event, with the acting user).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::Keysafe ();
use HPS::Capacity ();

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# rank(\@hosts): the hosts in the order of choice. Each is {name, count, remaining}.
sub rank ($hosts) {
    my @order = sort { $a->{count} <=> $b->{count} || $b->{remaining} <=> $a->{remaining} || $a->{name} cmp $b->{name} } @$hosts;
    return @order;
}

# plan(hosts => [\%h], vms => [{name, mem_mib}]): the choice for every VM, in order.
#   %h: {name, usable (1|0), why (when not usable), limit (MiB, undef when unreadable), limit_why,
#        committed (MiB), count (VMs of this tenant), carries => [workload names of apart_from on it]}
# Returns {ok => 1, host => {vm => host name}} or
#   {ok => 0, kind => 'room'|'apart'|'unreadable', vm => name, detail => [one line for each host]}.
# kind: room (no host is usable or has the memory), apart (the hosts that had room all carry a
# named workload), unreadable (every usable host has a limit that could not be read).
sub plan (%o) {
    my %st = map { $_->{name} => { %$_, placed_mem => 0, placed => 0 } } @{ $o{hosts} };
    my @order = map { $_->{name} } @{ $o{hosts} };
    my %choice;
    for my $vm (@{ $o{vms} }) {
        my (@detail, @usable, @readable, @room, @free);
        for my $n (@order) {
            my $h = $st{$n};
            if (!$h->{usable}) { push @detail, "$n: $h->{why}"; next }
            push @usable, $h;
            if (!defined $h->{limit}) { push @detail, "$n: the memory limit cannot be read ($h->{limit_why})"; next }
            push @readable, $h;
            my $have = $h->{committed} + $h->{placed_mem};
            if ($have + $vm->{mem_mib} > $h->{limit}) {
                push @detail, "$n: memory $have MiB committed and $vm->{mem_mib} MiB requested exceed the $h->{limit} MiB it gives guests";
                next;
            }
            push @room, $h;
            if (@{ $h->{carries} // [] }) { push @detail, "$n: carries a VM of " . join(', ', @{ $h->{carries} }) . ' (apart_from)'; next }
            push @free, $h;
        }
        my $kind = !@usable ? 'room' : !@readable ? 'unreadable' : !@room ? 'room' : !@free ? 'apart' : undef;
        return { ok => 0, kind => $kind, vm => $vm->{name}, detail => \@detail } if defined $kind;
        my ($best) = rank([ map { { name => $_->{name}, count => $_->{count} + $_->{placed}, remaining => $_->{limit} - $_->{committed} - $_->{placed_mem} } } @free ]);
        $choice{ $vm->{name} } = $best->{name};
        $st{ $best->{name} }{placed}++;
        $st{ $best->{name} }{placed_mem} += $vm->{mem_mib};
    }
    return { ok => 1, host => \%choice };
}

# host_state($wl, $host): (1, $mac) when the host is usable for a new machine, else (0, $why).
sub host_state ($wl, $host) {
    my $mac = eval { $wl->_mac($host) };
    return (0, 'not a host in the registry') unless defined $mac;
    my $reg = $wl->{registry};
    return (0, 'not paired') unless $reg->host_exists($mac, 'ctrl_exec_paired_at');
    return (0, 'powered off on purpose') if $reg->host_exists($mac, 'powered_off_at');
    return (0, 'draining') if $reg->host_exists($mac, 'drain');
    return (1, $mac);
}

# message($kind, \@apart_from): what the tenant is told. Names no host and no figure.
sub message ($kind, $apart) {
    return 'the machine cannot be kept apart from ' . join(', ', @$apart) . ' now; the HPS operator has the detail' if $kind eq 'apart';
    return 'no room for the machine now; the HPS operator has the detail';
}

# assign($wl, tenant => T, name => W, hosts => [..], vms => [{name, mem_mib}], apart_from => [..]|undef, only_apart => 0|1):
# the host of each VM, {vm name => host as the allocation names it}. Dies (refused) with the tenant's text when no
# host can take a VM, and (failed) when no limit can be read; the detail of each host is logged first.
# only_apart: the allocation has one host, so nothing is chosen and only apart_from is held to (an empty result).
# The caller holds the define lock, so two defines cannot both take the last room.
sub assign ($wl, %o) {
    my ($tenant, $name, $apart) = @o{qw(tenant name apart_from)};
    my %apart = map { $_ => 1 } grep { $_ ne $name } @{ $apart // [] };
    my $defs = eval { HPS::Capacity::definitions($wl) };
    unless ($defs) {
        $wl->_event('notice', $name, 'refused', "define $name: the placement could not be worked out: a stored definition cannot be counted (by $wl->{by})");
        _fail('failed', 'the workload could not be placed; the HPS operator has the detail');
    }
    my (%mem, %count, %carries);
    for my $d (@$defs) {
        next if $d->{name} eq $name;
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) } // next;
            $mem{$mac} += $vm->{mem_mib};
            $count{$mac}++ if defined $d->{tenant} && $d->{tenant} eq $tenant;
            $carries{$mac}{ $d->{name} } = 1 if $apart{ $d->{name} };
        }
    }
    my @hosts;
    for my $h (@{ $o{hosts} }) {
        my %row = (name => $h, usable => 1);
        if ($o{only_apart}) {
            my $mac = eval { $wl->_mac($h) };
            @row{qw(limit committed count carries)} = (undef, 0, 0, [ defined $mac ? sort keys %{ $carries{$mac} // {} } : () ]);
        }
        else {
            my ($ok, $v) = host_state($wl, $h);
            if (!$ok) { @row{qw(usable why)} = (0, $v) }
            else {
                my ($lim, $why) = HPS::Capacity::host_limits($wl, $v);
                @row{qw(limit limit_why)} = ($lim ? $lim->{mem_mib} : undef, $why // 'no guest memory limit');
                @row{qw(committed count)} = ($mem{$v} // 0, $count{$v} // 0);
                $row{carries} = [ sort keys %{ $carries{$v} // {} } ];
            }
        }
        push @hosts, \%row;
    }
    my $r;
    if ($o{only_apart}) {
        my ($h) = @hosts;
        $r = @{ $h->{carries} } ? { ok => 0, kind => 'apart', vm => $o{vms}[0]{name}, detail => [ "$h->{name}: carries a VM of " . join(', ', @{ $h->{carries} }) . ' (apart_from)' ] }
            : { ok => 1, host => {} };
    }
    else { $r = plan(hosts => \@hosts, vms => $o{vms}) }
    unless ($r->{ok}) {
        $wl->_event('notice', $name, 'refused', "define $name: no host can take VM $r->{vm} of tenant $tenant ($r->{kind}): "
            . join('; ', @{ $r->{detail} }) . " (by $wl->{by})");
        _fail('failed', 'the workload could not be placed; the HPS operator has the detail') if $r->{kind} eq 'unreadable';
        _fail('refused', message($r->{kind}, $apart));
    }
    $wl->_event('notice', $name, 'done', "define $name: placed " . join(', ', map { "$_ on $r->{host}{$_}" } map { $_->{name} } @{ $o{vms} }) . " for tenant $tenant (by $wl->{by})")
        if %{ $r->{host} };
    return $r->{host};
}

# check_apart($wl, $name, \%summary, \@apart_from, strict => 0|1): for a definition that names its own hosts
# (an operator's): the notes, or a refusal when a VM's host carries a VM of a workload named in apart_from. A name
# that no stored definition has carries nothing and is noted. strict (the call is a tenant's): the text names no host.
sub check_apart ($wl, $name, $new, $apart, %o) {
    my %want = map { $_ => 1 } grep { $_ ne $name } @$apart;
    my $defs = eval { HPS::Capacity::definitions($wl) };
    unless ($defs) {
        $wl->_event('notice', $name, 'refused', "define $name: apart_from could not be checked: a stored definition cannot be counted");
        _fail('failed', 'apart_from could not be checked; nothing was defined');
    }
    my (%on, %known);
    for my $d (@$defs) {
        next if $d->{name} eq $name || !$want{ $d->{name} };
        $known{ $d->{name} } = 1;
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) } // next;
            $on{$mac}{ $d->{name} } = 1;
        }
    }
    for my $vm (@{ $new->{vms} }) {
        my $mac = eval { $wl->_mac($vm->{host}) } // next;
        next unless $on{$mac};
        my $with = join(', ', sort keys %{ $on{$mac} });
        my $detail = "VM $vm->{name} is on compute host $vm->{host}, which carries a VM of $with (apart_from)";
        if ($o{strict}) {
            $wl->_event('notice', $name, 'refused', "define $name: $detail (by $wl->{by})");
            _fail('refused', message('apart', $apart));
        }
        _fail('refused', $detail);
    }
    return map {"apart_from names workload $_, which is not defined: it carries nothing to keep apart from"} grep { !$known{$_} } sort keys %want;
}

1;
