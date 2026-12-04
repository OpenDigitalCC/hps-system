package HPS::Workload::Volumes;
# hps-workload volumes and hps-tenant <tenant> volumes (docs/WORKLOADS.md "Volumes"): the volumes of the cluster, each with its
# owner, size, copies, the host of each leg and the state of each leg. Read-only.
#
# Where the facts come from: the owner, size and legs from the records the cluster keeps (the stored definitions, the machines'
# records, the record of what is kept); the state of each leg from the storage hosts and compute hosts, by one read-only call of
# storage-zvol-list per pool (a leg whose host does not answer is "unreachable", never guessed; --no-probe asks no node and says
# "not probed"). A zvol in the pools of the cluster's hosts under <pool>/enc/vm/ that no record names is "unowned": it is shown, with
# its host and size, and nothing here or anywhere else touches it. The memory scratch volume of a migration (<name>-memstate) is shown as
# "scratch", not as unowned.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Capacity ();
use HPS::Workload::List ();

sub _text_of_mib ($mib) { return !defined $mib ? '?' : $mib % 1024 == 0 ? ($mib / 1024) . 'G' : "${mib}M" }

# disk_legs($wl, $def, $vm, $in, $rec, $d): the legs of one disk of a machine as they are on the hosts: [{host, mac, dataset, pool?, iqn?}].
# $vm is the definition's VM, $in its _vm_info, $rec the machine's record (or undef), $d the definition's disk.
sub disk_legs ($wl, $def, $vm, $in, $rec, $d) {
    my ($id) = grep { $_->{name} eq $d->{name} } @{ $in->{disks} };
    my $rv = ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH' ? $rec->{vms}{ $vm->{name} } : undef;
    my $recd = ref $rv eq 'HASH' && ref $rv->{disks} eq 'HASH' ? $rv->{disks}{ $d->{name} } : undef;
    my @out;
    for my $l (@{ $d->{legs} }) {
        my $mac = eval { $wl->_mac($l->{host}) };
        if (exists $l->{pool}) {
            push @out, { host => $l->{host}, mac => $mac, dataset => $id->{dataset}, pool => $l->{pool} };
            next;
        }
        my ($r) = grep { ref $_ eq 'HASH' && ($_->{iqn} // '') eq $l->{iqn} } (ref $recd eq 'HASH' && ref $recd->{remote} eq 'ARRAY' ? @{ $recd->{remote} } : ());
        my $ds = $r ? $r->{dataset} : undef;
        $ds //= $l->{managed} ? eval { $wl->_managed_dataset($def, $vm, $d, $l) } : $wl->_export_zvol($l->{host}, $l->{iqn});
        push @out, { host => $l->{host}, mac => $mac, dataset => $ds, iqn => $l->{iqn} };
    }
    return @out;
}

sub _pool_of ($dataset) { return defined $dataset && $dataset =~ m{\A([^/]+)/} ? $1 : undef }

# _probe($wl, $mac, $pool): ({dataset => {size, used}}, undef) of storage-zvol-list, or (undef, why).
sub _probe ($wl, $mac, $pool) {
    my $r = eval { $wl->{runner}->call(mac => $mac, script => 'storage-zvol-list', args => [$pool], input => undef) };
    return (undef, 'the node did not answer') unless ref $r eq 'HASH';
    return (undef, "storage-zvol-list exited $r->{rc}") if ($r->{rc} // 1) != 0;
    my %z;
    for my $line (split /\n/, $r->{stdout} // '') {
        my ($n, $size, $used) = split ' ', $line;
        next unless defined $size && defined $n && $n =~ m{/};
        $z{$n} = { size => $size, used => $used };
    }
    return (\%z, undef);
}

# list($wl, tenant => T, probe => 1|0): { volumes => [...], notes => [...] }; each volume:
# {owner => {state => machine|kept|unowned|scratch, workload, vm, disk}, owner_text, tenant, size_mib, size, copies,
#  legs => [{host, dataset, state => present|missing|unreachable|not-probed, exported?, node_size?}], health}
# tenant => T keeps the volumes of that tenant's workloads only (and never an unowned one).
sub list ($wl, %a) {
    my $probe = exists $a{probe} ? $a{probe} : 1;
    my (@vols, @notes, %known);
    my %names = map { $_ => 1 } (HPS::Capacity::names($wl), HPS::Workload::List::names($wl));
    $names{$_->{workload}} = 1 for @{ HPS::Workload::List::kept($wl) };
    for my $name (sort keys %names) {
        my $rec = $wl->record($name);
        my $kr = $wl->kept_record($name);
        my $tenant = (ref $rec eq 'HASH' ? HPS::Workload::tenant_of($rec) : undef) // (ref $kr eq 'HASH' && defined $kr->{tenant} ? $kr->{tenant} : undef);
        my $def = $rec ? eval { $wl->load($name) } : undef;
        $tenant //= $def->{tenant} if ref $def eq 'HASH';
        next if defined $a{tenant} && (!defined $tenant || $tenant ne $a{tenant});
        my $over = HPS::Capacity::grown_overlay($wl, $name);
        my %seen;
        if ($rec && ref $def eq 'HASH') {
            for my $vm (@{ $def->{vms} }) {
                my $in = eval { $wl->_vm_info($def, $vm) } or do { push @notes, "workload $name: machine $vm->{name}: its volumes cannot be worked out"; next };
                for my $d (@{ $vm->{disks} }) {
                    next if defined $d->{memory} || defined $d->{host_disk};
                    my @legs = eval { disk_legs($wl, $def, $vm, $in, $rec, $d) };
                    my $mib = HPS::Capacity::size_mib($d->{size});
                    my $g = $over->{"$vm->{name}/$d->{name}"};
                    $mib = $g if defined $g && $g > $mib;
                    $seen{"$vm->{name}/$d->{name}"} = 1;
                    push @vols, { owner => { state => 'machine', workload => $name, vm => $vm->{name}, disk => $d->{name} }, tenant => $tenant,
                        kept => ($d->{keep} ? JSON::PP::true : JSON::PP::false), size_mib => $mib, legs => [@legs] };
                }
            }
        }
        for my $e ($wl->kept_disks($name)) {
            next if $seen{"$e->{vm}/$e->{disk}"};
            my $mib = HPS::Capacity::size_mib(defined $e->{grown_to} ? $e->{grown_to} : $e->{size});
            push @vols, { owner => { state => 'kept', workload => $name, vm => $e->{vm}, disk => $e->{disk} }, tenant => $tenant, kept => JSON::PP::true,
                size_mib => $mib, legs => [ map { +{ host => $_->{host}, mac => eval { $wl->_mac($_->{host}) }, dataset => $_->{dataset},
                    (exists $_->{pool} ? (pool => $_->{pool}) : (iqn => $_->{iqn})) } } @{ $e->{legs} // [] } ] };
        }
    }
    # the probes: one storage-zvol-list per (host, pool)
    my (%pools, %answer);
    for my $v (@vols) { for my $l (@{ $v->{legs} }) { $pools{ ($l->{mac} // '?') . ' ' . (_pool_of($l->{dataset}) // '?') } = [ $l->{mac}, _pool_of($l->{dataset}) ] if $l->{mac} && _pool_of($l->{dataset}) } }
    unless (defined $a{tenant}) {
        for my $mac (sort $wl->{registry}->host_list_all) {
            next unless $wl->{registry}->host_exists($mac, 'storage_pool');
            my $p = $wl->{registry}->host_get($mac, 'storage_pool');
            $pools{"$mac $p"} //= [ $mac, $p ];
        }
    }
    if ($probe) {
        for my $k (sort keys %pools) {
            my ($mac, $pool) = @{ $pools{$k} };
            my ($z, $why) = _probe($wl, $mac, $pool);
            $answer{$k} = $z ? { ok => 1, z => $z } : { ok => 0, why => $why };
        }
    }
    for my $v (@vols) {
        for my $l (@{ $v->{legs} }) {
            my $k = ($l->{mac} // '?') . ' ' . (_pool_of($l->{dataset}) // '?');
            $known{"$l->{mac} $l->{dataset}"} = 1 if $l->{mac} && defined $l->{dataset};
            if (!$probe) { $l->{state} = 'not-probed' }
            elsif (!$l->{mac} || !defined $l->{dataset} || !$answer{$k}) { $l->{state} = 'unreachable' }
            elsif (!$answer{$k}{ok}) { $l->{state} = 'unreachable' }
            elsif (my $n = $answer{$k}{z}{ $l->{dataset} }) { $l->{state} = 'present'; $l->{node_size} = $n->{size} }
            else { $l->{state} = 'missing' }
            if ($l->{iqn} && $l->{mac}) {
                my $st = eval { $wl->_st($l->{host}) };
                my @ex = $st && $st->can('exports') ? eval { $st->exports } : ();
                $l->{exported} = (grep { $_->{iqn} eq $l->{iqn} } @ex) ? JSON::PP::true : JSON::PP::false;
            }
            $l->{host_name} = $l->{host};
            delete $l->{mac};
        }
    }
    if ($probe && !defined $a{tenant}) {
        for my $k (sort keys %pools) {
            my ($mac, $pool) = @{ $pools{$k} };
            next unless $answer{$k}{ok};
            for my $ds (sort keys %{ $answer{$k}{z} }) {
                next unless $ds =~ m{\A\Q$pool\E/enc/vm/[^/]+\z};
                next if $known{"$mac $ds"};
                my $scratch = $ds =~ /-memstate\z/;
                my $host = $wl->{names_cache}{$mac} //= eval { $wl->{registry}->host_exists($mac, 'HOSTNAME') ? $wl->{registry}->host_get($mac, 'HOSTNAME') : $mac } // $mac;
                push @vols, { owner => { state => ($scratch ? 'scratch' : 'unowned') }, tenant => undef, kept => JSON::PP::false,
                    size_mib => undef, node_size => $answer{$k}{z}{$ds}{size},
                    legs => [ { host => $host, host_name => $host, dataset => $ds, state => 'present', node_size => $answer{$k}{z}{$ds}{size} } ] };
            }
        }
    }
    for my $v (@vols) {
        my $o = $v->{owner};
        $v->{owner_text} = $o->{state} eq 'machine' ? "$o->{workload}/$o->{vm}/$o->{disk}" . ($v->{kept} ? ' (kept)' : '')
            : $o->{state} eq 'kept' ? "kept, no machine: $o->{workload}/$o->{vm}/$o->{disk}"
            : $o->{state} eq 'scratch' ? 'scratch (migration memory)' : 'unowned';
        $v->{size} = defined $v->{size_mib} ? _text_of_mib($v->{size_mib}) : ($v->{node_size} // '?');
        $v->{copies} = scalar @{ $v->{legs} };
        my @st = map { $_->{state} } @{ $v->{legs} };
        $v->{health} = (grep { $_ eq 'not-probed' } @st) ? 'unknown'
            : (grep { $_ eq 'unreachable' } @st) ? 'unknown'
            : (grep { $_ eq 'missing' } @st) == @st ? 'missing'
            : (grep { $_ eq 'missing' } @st) ? 'degraded' : 'ok';
        $v->{health} = 'degraded' if $v->{health} eq 'ok' && grep { defined $_->{exported} && !$_->{exported} } @{ $v->{legs} };
    }
    @vols = sort { $a->{owner_text} cmp $b->{owner_text} } @vols;
    return { volumes => \@vols, notes => \@notes };
}

# for_tenant(\%result): the tenant's view: no host names, no dataset names (the leg's state only).
sub for_tenant ($r) {
    my @v = map { my $v = $_; +{ %$v, legs => [ map { +{ state => $_->{state}, (defined $_->{exported} ? (exported => $_->{exported}) : ()) } } @{ $v->{legs} } ] } } @{ $r->{volumes} };
    return { volumes => \@v, notes => [] };
}

sub render ($r, %a) {
    return "no volumes\n" unless @{ $r->{volumes} };
    my @h = (qw(OWNER SIZE COPIES HEALTH LEGS), ($a{tenant_col} ? 'TENANT' : ()));
    my @rows = map { my $v = $_; [ $v->{owner_text}, $v->{size}, $v->{copies}, $v->{health},
        join('; ', map { ($_->{host_name} ? "$_->{host_name}: " : '') . $_->{state} . (defined $_->{exported} ? ($_->{exported} ? ', exported' : ', not exported') : '') } @{ $v->{legs} }),
        ($a{tenant_col} ? ($v->{tenant} // '-') : ()) ] } @{ $r->{volumes} };
    my @w = map { my $c = $_; (sort { $b <=> $a } map { length $_->[$c] } \@h, @rows)[0] } 0 .. $#h;
    my $line = sub ($r) { return join('  ', map { sprintf('%-*s', $w[$_], $r->[$_]) } 0 .. $#h) =~ s/\s+\z//r . "\n" };
    return $line->(\@h) . join('', map { $line->($_) } @rows) . join('', map {"note: $_\n"} @{ $r->{notes} });
}

1;
