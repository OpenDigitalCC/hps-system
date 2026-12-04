package HPS::Placement;
# Where a tenant's machines go when its allocation names several compute hosts
# (docs/TENANTS.md, "Placement"). The choice is made once, at tenant define, and
# written into the stored definition as each VM's compute_host; nothing moves a
# machine by itself afterwards. The operator's hps-workload move (HPS::Workload::Move) takes a stopped
# workload to another host and chooses it here (assign, the current host left out). An operator's define
# names its host and is not placed.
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
# checked at define and by move, and is not looked at again.
#
# needs (a workload-level list of labels, HPS::Labels): only a host that carries every one is a candidate (a need
# `name` is met by `name` or any `name=value` on the host, `name=value` by exactly that). This holds with one host in
# the allocation too. It is checked at define and by move: a label changed on a host later moves and stops nothing.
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
use HPS::Labels ();

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# rank(\@hosts): the hosts in the order of choice. Each is {name, count, remaining}.
sub rank ($hosts) {
    my @order = sort { $a->{count} <=> $b->{count} || $b->{remaining} <=> $a->{remaining} || $a->{name} cmp $b->{name} } @$hosts;
    return @order;
}

# plan(hosts => [\%h], vms => [{name, mem_mib, mem_max_mib?}]): the choice for every VM, in order.
#   %h: {name, usable (1|0), why (when not usable), limit (MiB, undef when unreadable), limit_why,
#        committed (MiB), max_committed (MiB of memory maximums) and max_ceiling (MiB, undef: none), count (VMs of this tenant), carries => [workload names of apart_from on it],
#        lacks => [the needs the host does not meet] (absent or empty: it meets them all)}
# Returns {ok => 1, host => {vm => host name}} or
#   {ok => 0, kind => 'room'|'label'|'apart'|'unreadable', vm => name, detail => [one line for each host]}.
# kind: room (no host is usable or has the memory), label (no usable host meets the needs), apart (the hosts that
# had room all carry a named workload), unreadable (every usable host has a limit that could not be read).
sub plan (%o) {
    my %st = map { $_->{name} => { %$_, placed_mem => 0, placed_max => 0, placed => 0 } } @{ $o{hosts} };
    my @order = map { $_->{name} } @{ $o{hosts} };
    my %choice;
    for my $vm (@{ $o{vms} }) {
        my (@detail, @usable, @carry, @readable, @room, @free);
        for my $n (@order) {
            my $h = $st{$n};
            if (!$h->{usable}) { push @detail, "$n: $h->{why}"; next }
            push @usable, $h;
            if (@{ $h->{lacks} // [] }) { push @detail, "$n: " . lacks_text($h->{lacks}); next }
            push @carry, $h;
            if (!defined $h->{limit}) { push @detail, "$n: the memory limit cannot be read ($h->{limit_why})"; next }
            push @readable, $h;
            my $have = $h->{committed} + $h->{placed_mem};
            if ($have + $vm->{mem_mib} > $h->{limit}) {
                push @detail, "$n: memory $have MiB committed and $vm->{mem_mib} MiB requested exceed the $h->{limit} MiB it gives guests";
                next;
            }
            # the ceiling on the sum of the memory maximums (cluster key host_memory_max_ratio); what is counted above is the figure each machine has now
            if (defined $h->{max_ceiling}) {
                my $mhave = ($h->{max_committed} // 0) + $h->{placed_max};
                my $mask = $vm->{mem_max_mib} // $vm->{mem_mib};
                if ($mhave + $mask > $h->{max_ceiling}) {
                    push @detail, "$n: memory maximums $mhave MiB committed and $mask MiB requested exceed the $h->{max_ceiling} MiB ceiling (cluster key host_memory_max_ratio)";
                    next;
                }
            }
            push @room, $h;
            if (@{ $h->{carries} // [] }) { push @detail, "$n: carries a VM of " . join(', ', @{ $h->{carries} }) . ' (apart_from)'; next }
            push @free, $h;
        }
        my $kind = !@usable ? 'room' : !@carry ? 'label' : !@readable ? 'unreadable' : !@room ? 'room' : !@free ? 'apart' : undef;
        return { ok => 0, kind => $kind, vm => $vm->{name}, detail => \@detail } if defined $kind;
        my ($best) = rank([ map { { name => $_->{name}, count => $_->{count} + $_->{placed}, remaining => $_->{limit} - $_->{committed} - $_->{placed_mem} } } @free ]);
        $choice{ $vm->{name} } = $best->{name};
        $st{ $best->{name} }{placed}++;
        $st{ $best->{name} }{placed_mem} += $vm->{mem_mib};
        $st{ $best->{name} }{placed_max} += $vm->{mem_max_mib} // $vm->{mem_mib};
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
    return (0, "a base host (TYPE BASE): it runs only the machines of the cluster itself, never a tenant's") if is_base_host($reg, $mac);
    return (0, 'draining') if $reg->host_exists($mac, 'drain');
    return (1, $mac);
}

# is_compute_host($reg, $mac): true when the host has the compute role. A host's roles are its registry host key TYPE, a comma list of
# role words (SCH storage, TCH compute, DRH, CNH container host, BLD builder; `hps-onboard` writes it and the node's host-reserve-apply
# reads the same key into `RESERVE roles=...`, `roles_from=registry`). A converged host (TYPE SCH,TCH) is a compute host; one with no
# TYPE, or one that is not a role list as the node reads it (^[A-Z]+(,[A-Z]+)*$), has no role the registry knows.
sub is_compute_host ($reg, $mac) {
    return 0 unless $reg->host_exists($mac, 'TYPE');
    my $type = $reg->host_get($mac, 'TYPE') // '';
    $type =~ s/\s+//g;
    return 0 unless $type =~ /\A[A-Z]+(?:,[A-Z]+)*\z/;
    my @w = split /,/, $type;
    return 0 if grep { $_ eq 'BASE' } @w;    # a base host is never a compute host of the tenants (is_base_host)
    return (grep { $_ eq 'TCH' } @w) ? 1 : 0;
}

# is_base_host($reg, $mac): true when the host's TYPE has the role word BASE: the machine that runs the cluster's own machines (docs/WORKLOADS.md
# "The base"). It runs machines as a compute host does and holds no pool, but placement, drain's choice of a new host and a tenant's allocation
# never take it, and only a machine that is a node or infrastructure may be defined on it (check_base). hps-onboard refuses BASE with any other
# role word, so a host is a base host or not.
sub is_base_host ($reg, $mac) {
    return 0 unless $reg->host_exists($mac, 'TYPE');
    my $type = $reg->host_get($mac, 'TYPE') // '';
    $type =~ s/\s+//g;
    return 0 unless $type =~ /\A[A-Z]+(?:,[A-Z]+)*\z/;
    return (grep { $_ eq 'BASE' } split /,/, $type) ? 1 : 0;
}

# check_base($wl, $name, \%summary): a refusal (kind refused) when a VM of the definition has a base host as its compute host and is not a node or
# infrastructure. At define what is known is the way it boots: a VM that boots from the network can be a host of the cluster; a VM that boots from a
# disk image is refused, because none of its MACs can be a registered host before it has been created. Nothing returned otherwise.
sub check_base ($wl, $name, $new) {
    for my $vm (@{ $new->{vms} }) {
        my $mac = eval { $wl->_mac($vm->{host}) } // next;
        next unless is_base_host($wl->{registry}, $mac);
        next if ($vm->{boot} // 'disk') eq 'network';
        _fail('refused', "VM $vm->{name} has compute host $vm->{host}, a base host (TYPE BASE): it runs only machines that are nodes or infrastructure of the cluster "
            . '(a machine that boots from the network, "boot": "network"), never a machine that boots from a disk image');
    }
    return;
}

# lacks_text(\@needs): the log's words for a host that does not meet them.
sub lacks_text ($lacks) { return 'lacks the label' . (@$lacks == 1 ? ' ' : 's ') . join(', ', @$lacks) . ' (needs)' }

# message($kind, \@apart_from, \@needs): what the tenant is told. Names no host and no figure. With needs, a refusal for
# room or for the labels says no machine with them has room.
sub message ($kind, $apart, $needs = undef) {
    return 'the machine cannot be kept apart from ' . join(', ', @$apart) . ' now; the HPS operator has the detail' if $kind eq 'apart';
    return 'no machine with ' . join(', ', @$needs) . ' has room now; the HPS operator has the detail' if $needs && @$needs && ($kind eq 'label' || $kind eq 'room');
    return 'no room for the machine now; the HPS operator has the detail';
}

# assign($wl, tenant => T, name => W, hosts => [..], vms => [{name, mem_mib}], apart_from => [..]|undef, needs => [..]|undef, only_apart => 0|1,
#         verb => 'define', operator => 0|1):
# verb: the word the events open with (define; move for hps-workload move). operator: the refusal carries the detail of each host (an
# operator's verb), not the tenant's two lines.
# the host of each VM, {vm name => host as the allocation names it}. Dies (refused) with the tenant's text when no
# host can take a VM, and (failed) when no limit can be read; the detail of each host is logged first.
# quiet: write no event that says something was placed (a dry run, drain's check before it stops anything). A refusal is still logged.
# only_apart: the allocation has one host, so nothing is chosen and only apart_from and needs are held to (an empty result).
# The caller holds the define lock, so two defines cannot both take the last room.
sub assign ($wl, %o) {
    my ($tenant, $name, $apart, $needs) = @o{qw(tenant name apart_from needs)};
    my $verb = $o{verb} // 'define';
    $needs = [] unless ref $needs eq 'ARRAY';
    my %apart = map { $_ => 1 } grep { $_ ne $name } @{ $apart // [] };
    my $defs = eval { HPS::Capacity::definitions($wl) };
    unless ($defs) {
        $wl->_event('notice', $name, 'refused', "$verb $name: the placement could not be worked out: a stored definition cannot be counted (by $wl->{by})");
        _fail('failed', 'the workload could not be placed; the HPS operator has the detail');
    }
    my (%mem, %mem_max, %count, %carries);
    my $ratio = HPS::Capacity::max_ratio($wl);
    for my $d (@$defs) {
        next if $d->{name} eq $name;
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) } // next;
            $mem{$mac} += $vm->{mem_mib};
            $mem_max{$mac} += $vm->{mem_max_mib} // $vm->{mem_mib};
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
            $row{lacks} = [ HPS::Labels::missing($needs, [ defined $mac ? HPS::Labels::of($wl->{registry}, $mac) : () ]) ] if @$needs;
        }
        else {
            my ($ok, $v) = host_state($wl, $h);
            if (!$ok) { @row{qw(usable why)} = (0, $v) }
            else {
                my ($lim, $why) = HPS::Capacity::host_limits($wl, $v);
                @row{qw(limit limit_why)} = ($lim ? $lim->{mem_mib} : undef, $why // 'no guest memory limit');
                @row{qw(committed count)} = ($mem{$v} // 0, $count{$v} // 0);
                $row{max_committed} = $mem_max{$v} // 0;
                $row{max_ceiling} = defined $ratio && $lim ? int($lim->{mem_mib} * $ratio) : undef;
                $row{carries} = [ sort keys %{ $carries{$v} // {} } ];
                $row{lacks} = [ HPS::Labels::missing($needs, [ HPS::Labels::of($wl->{registry}, $v) ]) ] if @$needs;
            }
        }
        push @hosts, \%row;
    }
    my $r;
    if ($o{only_apart}) {
        my ($h) = @hosts;
        $r = @{ $h->{lacks} // [] } ? { ok => 0, kind => 'label', vm => $o{vms}[0]{name}, detail => [ "$h->{name}: " . lacks_text($h->{lacks}) ] }
            : @{ $h->{carries} } ? { ok => 0, kind => 'apart', vm => $o{vms}[0]{name}, detail => [ "$h->{name}: carries a VM of " . join(', ', @{ $h->{carries} }) . ' (apart_from)' ] }
            : { ok => 1, host => {} };
    }
    else { $r = plan(hosts => \@hosts, vms => $o{vms}) }
    unless ($r->{ok}) {
        $wl->_event('notice', $name, 'refused', "$verb $name: no host can take VM $r->{vm} of tenant $tenant ($r->{kind}): "
            . join('; ', @{ $r->{detail} }) . " (by $wl->{by})");
        _fail('failed', 'the workload could not be placed; the HPS operator has the detail') if $r->{kind} eq 'unreadable';
        _fail('refused', $o{operator} ? "no host can take VM $r->{vm} ($r->{kind}): " . join('; ', @{ $r->{detail} }) : message($r->{kind}, $apart, $needs));
    }
    $wl->_event('notice', $name, 'done', "$verb $name: placed " . join(', ', map { "$_ on $r->{host}{$_}" } map { $_->{name} } @{ $o{vms} }) . " for tenant $tenant (by $wl->{by})")
        if %{ $r->{host} } && !$o{quiet};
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

# check_needs($wl, $name, \%summary, \@needs, strict => 0|1): for a definition that names its own hosts (an operator's):
# nothing, or a refusal when the host of a VM lacks a need. strict (the call is a tenant's): the text names no host.
sub check_needs ($wl, $name, $new, $needs, %o) {
    for my $vm (@{ $new->{vms} }) {
        my $mac = eval { $wl->_mac($vm->{host}) };
        my @lack = HPS::Labels::missing($needs, [ defined $mac ? HPS::Labels::of($wl->{registry}, $mac) : () ]);
        next unless @lack;
        my $detail = defined $mac ? "VM $vm->{name} is on compute host $vm->{host}, which " . lacks_text(\@lack)
            : "VM $vm->{name} is on compute host $vm->{host}, which is not a host in the registry, so it carries no label (needs)";
        if ($o{strict}) {
            $wl->_event('notice', $name, 'refused', "define $name: $detail (by $wl->{by})");
            _fail('refused', message('label', [], $needs));
        }
        _fail('refused', $detail);
    }
    return;
}

1;
