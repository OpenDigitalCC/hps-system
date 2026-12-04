package HPS::Capacity;
# What the cluster has, what the stored definitions commit of it, and what each
# tenant uses of its allocation (docs/TENANTS.md, docs/WORKLOADS.md "capacity").
#
# Everything "committed" and "used" is computed from the stored definitions
# (workloads/<name>.json), so it needs no node call and counts a workload whether
# it is created or not, running or not. The limits that only a node knows come
# from the node: a compute host's guest memory and guest CPUs (the RESERVE line of
# host-resources, the same call `hps-node resources` makes) and a storage pool's
# size (storage-pool-inspect on the imported pool). A figure that cannot be read
# is never replaced by a guess: the host or pool is reported as unreadable and the
# report is not ok.
#
# How a disk is counted: what the cluster spends. Every leg of every disk is its
# size, so a mirrored 20G disk is 40 GiB, 20 GiB on each leg's pool. The same count
# is the "disk" used against an allocation (disk_gib) and the pool's committed.
#
# A disk held in memory (a disk with "memory": "8G", docs/WORKLOADS.md "A disk held in memory") is MEMORY, not disk: it
# counts in the memory of its machine (vm_memory_mib) and in nothing of the disk figures.
#
# A definition that cannot be counted (not JSON, a size that is not a size) is an
# error, never a zero: fail closed.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();
use HPS::Allocation ();
use HPS::Vxlan ();
use HPS::Labels ();

my $NAME_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;
my %UNIT_MIB = (M => 1, G => 1024, T => 1024 * 1024);

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub _msg ($e) { return ref $e && $e->can('message') ? $e->message : ($e =~ s/\s+\z//r) }

# size_mib('20G'): MiB, or undef for anything but a size like 512M, 20G, 2T.
sub size_mib ($s) {
    return unless defined $s && !ref $s && $s =~ /\A([1-9][0-9]*)([MGT])\z/;
    return $1 * $UNIT_MIB{$2};
}

# The most a memory disk may be (docs/WORKLOADS.md "A disk held in memory"), and the least, in MiB.
our $MEMDISK_MAX_MIB = 64 * 1024;
our $MEMDISK_MIN_MIB = 64;

# memdisk_mib(\%disk): the MiB of a memory disk, 0 for a disk that is not one. Dies (refused) for a memory
# size that is not a size: a figure that cannot be counted is never a zero.
sub memdisk_mib ($d) {
    return 0 unless ref $d eq 'HASH' && exists $d->{memory};
    my $mib = size_mib($d->{memory});
    _fail('refused', 'a memory disk has no size like 8G') unless defined $mib;
    return $mib;
}

# vm_memory_mib(\%vm): THE memory of a machine for every budget (the host's guest memory, a tenant's allocation, the
# capacity report, placement, the room check of define, move and drain): its memory_mib plus the sum of its memory disks.
# \%vm is a stored definition's VM (raw) or a checked one. A memory disk that cannot be counted dies (refused).
sub vm_memory_mib ($vm) {
    return $vm->{memory_mib} + memdisk_total($vm);
}

# vm_memory_max_mib(\%vm): the most memory a machine can be given while it runs (memory_max_mib, else memory_mib) plus its memory disks.
# NEVER counted in an allocation or in a host's room (owner, 4 December 2026: those count the figure the machine has now); it is what
# the ceiling of host_memory_max_ratio holds the sum of on a host under.
sub vm_memory_max_mib ($vm) {
    my $max = defined $vm->{memory_max_mib} && !ref $vm->{memory_max_mib} && $vm->{memory_max_mib} =~ /\A[1-9][0-9]*\z/ && $vm->{memory_max_mib} > $vm->{memory_mib}
        ? $vm->{memory_max_mib} : $vm->{memory_mib};
    return $max + memdisk_total($vm);
}

# max_ratio($wl): the ceiling of the cluster key host_memory_max_ratio: the sum of the memory maximums on a compute host may be this many
# times the guest memory the host gives (default 2.0, a default the owner may change; 0: no ceiling, returned as undef).
sub max_ratio ($wl) {
    my $reg = $wl->{registry};
    my $v = $reg->cluster_exists($wl->_cluster, 'host_memory_max_ratio') ? $reg->cluster_get($wl->_cluster, 'host_memory_max_ratio') : undef;
    $v = '2.0' unless defined $v && !ref $v && length $v;
    return unless $v =~ /\A[0-9]+(?:\.[0-9]+)?\z/ && $v > 0;
    return $v + 0;
}

# max_refusal($wl, $host_text, $limit_mib, $have_max_mib, $ask_max_mib): the refusal text (or undef) when the maximums on a host, those it
# holds and those asked, exceed the ratio of the guest memory it gives. A request that adds nothing is never refused by it.
sub max_refusal ($wl, $host, $limit, $have, $ask) {
    return if $ask <= 0;
    my $ratio = max_ratio($wl);
    return unless defined $ratio;
    my $ceiling = int($limit * $ratio);
    return if $have + $ask <= $ceiling;
    return "compute host $host: memory maximums $have MiB committed and $ask MiB requested exceed $ratio times the $limit MiB it gives guests ($ceiling MiB; cluster key host_memory_max_ratio)";
}

# memdisk_total(\%vm): the MiB of all the memory disks of a machine (0 for none).
sub memdisk_total ($vm) {
    my $m = 0;
    $m += memdisk_mib($_) for grep { ref $_ eq 'HASH' } @{ ref $vm->{disks} eq 'ARRAY' ? $vm->{disks} : [] };
    return $m;
}

#--- the stored definitions ---------------------------------------------------------

sub _tenant_of_raw ($raw) {
    return unless ref $raw eq 'HASH' && defined $raw->{tenant} && !ref $raw->{tenant};
    return unless JSON::PP->new->allow_nonref->encode($raw->{tenant}) =~ /\A"/;
    return HPS::Workload::valid_tenant($raw->{tenant}) ? "$raw->{tenant}" : undef;
}

sub _read_json ($wl, $name) {
    my $path = $wl->definition_path($name);
    _fail('failed', "workload $name: its definition cannot be read") if -l $path || !-f $path;
    open(my $fh, '<:raw', $path) or _fail('failed', "workload $name: its definition cannot be read");
    my $text = do { local $/; <$fh> };
    close $fh;
    my $raw = eval { JSON::PP->new->utf8->decode($text // '') };
    _fail('failed', "workload $name: its definition is not JSON") unless defined $raw;
    return $raw;
}

# names($wl): the workloads with a stored definition, sorted.
sub names ($wl) {
    my $dir = $wl->{registry}->workload_dir($wl->_cluster);
    return () unless -d $dir;
    opendir(my $dh, $dir) or _fail('failed', 'the definitions directory cannot be read');
    my @n = sort map { /\A([a-z][a-z0-9-]{0,31})\.json\z/ ? $1 : () } readdir $dh;
    closedir $dh;
    return @n;
}

# summarise($name, \%raw): what a definition commits, or a refusal that it cannot be counted.
# {name, tenant, workloads => 1, mem_mib, vcpus, disk_mib, nets, vm_names,
#  vms => [{name, host, mem_mib, memdisk_mib, vcpus}], legs => [{host, pool|iqn, mib}]}
# mem_mib (of the workload and of each VM) is the machine's memory plus its memory disks (vm_memory_mib); memdisk_mib is
# the memory disks' part of it.
#
# $grown (optional): {"<vm>/<disk>" => MiB} the sizes grow-disk made the volumes (grown_overlay): a disk counts at that size when it is
# bigger than the definition says, every leg of it, so the allocation and the pools hold what the disks really use.
sub summarise ($name, $raw, $grown = {}) {
    my $bad = sub ($why) { _fail('failed', "workload $name: its definition cannot be counted ($why)") };
    $bad->('not an object') unless ref $raw eq 'HASH';
    $bad->('no VMs') unless ref $raw->{vms} eq 'ARRAY' && @{ $raw->{vms} };
    my $tenant = _tenant_of_raw($raw);    # scalar: a bare return in a list would shorten the hash below
    my %s = (name => $name, tenant => $tenant, workloads => 1, mem_mib => 0, vcpus => 0, disk_mib => 0,
        vms => [], legs => [], vm_names => [], nets => []);
    my %net;
    for my $vm (@{ $raw->{vms} }) {
        $bad->('a VM is not an object') unless ref $vm eq 'HASH';
        my $vn = defined $vm->{name} && !ref $vm->{name} ? "$vm->{name}" : $bad->('a VM has no name');
        for my $f (qw(memory_mib vcpus)) {
            $bad->("VM $vn: $f is not a whole number") unless defined $vm->{$f} && !ref $vm->{$f} && $vm->{$f} =~ /\A[1-9][0-9]*\z/;
        }
        my $disks = exists $vm->{disks} ? $vm->{disks} : [];
        $bad->("VM $vn: disks is not a list") unless ref $disks eq 'ARRAY';
        my ($first_local, @vm_legs, @host_disks);
        my $memdisk = 0;
        for my $d (@$disks) {
            $bad->("VM $vn: a disk is not an object") unless ref $d eq 'HASH';
            if (exists $d->{memory}) {
                # A disk held in the memory of the compute host: memory, not disk. It adds nothing to the legs, the disk
                # figure of an allocation or a pool's commitment; vm_memory_mib counts it with the machine's memory.
                my $mib = size_mib($d->{memory});
                $bad->("VM $vn: a memory disk has no size like 8G") unless defined $mib;
                $memdisk += $mib;
                next;
            }
            if (exists $d->{host_disk}) {
                # A whole disk of the compute host: not a volume of any pool, so it adds nothing to the legs, the disk
                # figure of an allocation or a pool's commitment.
                $bad->("VM $vn: host_disk is not a name") unless defined $d->{host_disk} && !ref $d->{host_disk} && length $d->{host_disk};
                push @host_disks, "$d->{host_disk}";
                next;
            }
            my $mib = size_mib($d->{size});
            $bad->("VM $vn: a disk has no size like 20G") unless defined $mib;
            my $gm = defined $d->{name} && !ref $d->{name} ? $grown->{"$vn/$d->{name}"} : undef;
            $mib = $gm if defined $gm && $gm > $mib;
            $bad->("VM $vn: a disk has no legs") unless ref $d->{legs} eq 'ARRAY' && @{ $d->{legs} } >= 1 && @{ $d->{legs} } <= 2;
            for my $l (@{ $d->{legs} }) {
                $bad->("VM $vn: a leg is not an object") unless ref $l eq 'HASH';
                $bad->("VM $vn: a leg has no host") unless defined $l->{host} && !ref $l->{host} && length $l->{host};
                my $has_pool = defined $l->{pool} && !ref $l->{pool} && length $l->{pool};
                my $has_iqn  = defined $l->{iqn} && !ref $l->{iqn} && length $l->{iqn};
                $bad->("VM $vn: a leg names a pool or an iqn, not both and not neither") unless $has_pool xor $has_iqn;
                my $leg = { host => "$l->{host}", mib => $mib, ($has_pool ? (pool => "$l->{pool}") : (iqn => "$l->{iqn}")) };
                $first_local //= $leg->{host} if $has_pool;
                push @{ $s{legs} }, $leg;
                $s{disk_mib} += $mib;
            }
        }
        my $host = defined $vm->{compute_host} && !ref $vm->{compute_host} ? "$vm->{compute_host}" : $first_local;
        $bad->("VM $vn: no compute host") unless defined $host && length $host;
        $bad->('nets is not a list') unless ref $vm->{nets} eq 'ARRAY';
        for my $e (@{ $vm->{nets} }) {
            my $n = ref $e eq 'HASH' ? $e->{net} : $e;
            $bad->("VM $vn: a net has no name") unless defined $n && !ref $n && length $n;
            $net{$n} = 1;
        }
        my $vm_mem = vm_memory_mib($vm);
        push @{ $s{vms} }, { name => $vn, host => $host, mem_mib => $vm_mem, mem_max_mib => vm_memory_max_mib($vm), memdisk_mib => $memdisk, vcpus => $vm->{vcpus} + 0,
            boot => (defined $vm->{boot} && !ref $vm->{boot} && $vm->{boot} eq 'network' ? 'network' : 'disk'), host_disks => \@host_disks };
        push @{ $s{vm_names} }, $vn;
        $s{mem_mib} += $vm_mem;
        $s{vcpus} += $vm->{vcpus};
    }
    $s{nets} = [ sort keys %net ];
    return \%s;
}

# as_running($wl, $name, \%raw): the definition with the memory_mib and vcpus of each machine that EXISTS (a record with its vm-define) set to the
# figures it has now: the recorded --memory and --vcpus. A NEXT START edit of a machine that runs stores a larger (or smaller) figure in the
# definition that the machine does not have yet; by the owner's ruling (4 December 2026) what is counted is what a machine has now, so the one
# place that counts (this module, and with it the tenant's usage, `capacity`, placement, the room of a host, move and drain) reads the record.
# A machine with no record (not created) is counted at its definition's figures. Returns a copy; \%raw is not changed.
sub as_running ($wl, $name, $raw) {
    return $raw unless ref $raw eq 'HASH' && ref $raw->{vms} eq 'ARRAY';
    my $rec = eval { $wl->record($name) };
    return $raw unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
    my @vms;
    for my $vm (@{ $raw->{vms} }) {
        my $rv = ref $vm eq 'HASH' && defined $vm->{name} && !ref $vm->{name} ? $rec->{vms}{ $vm->{name} } : undef;
        if (ref $rv eq 'HASH' && ref $rv->{define} eq 'ARRAY') {
            my %now;
            for my $i (0 .. $#{ $rv->{define} } - 1) {
                my $k = $rv->{define}[$i];
                $now{ $k eq '--memory' ? 'memory_mib' : 'vcpus' } = $rv->{define}[ $i + 1 ] if ($k eq '--memory' || $k eq '--vcpus') && ($rv->{define}[ $i + 1 ] // '') =~ /\A[1-9][0-9]*\z/;
            }
            $vm = { %$vm, %now } if %now;
        }
        push @vms, $vm;
    }
    return { %$raw, vms => \@vms };
}

# definitions($wl): the summary of every stored definition, by name, counted at the figures each machine has now (as_running). Dies when one cannot be counted.
sub definitions ($wl) {
    require HPS::Workload::Snapshot;
    # snapshot_mib: what the workload's snapshots hold (HPS::Workload::Snapshot::held_mib); usage() counts it with the disk
    return [ map { my $s = summarise($_, as_running($wl, $_, _read_json($wl, $_)), grown_overlay($wl, $_)); $s->{snapshot_mib} = HPS::Workload::Snapshot::held_mib($wl, $_); $s } names($wl) ];
}

# grown_overlay($wl, $name): {"<vm>/<disk>" => MiB} of the disks of the workload that grow-disk made bigger than the definition says:
# the record of the machine (disks.<disk>.grown_to, while the machine exists) and the record of what is kept (grown_to, which stays
# after the machine is destroyed). A figure is there only once the array (or the single volume) really has the size: grow-disk writes
# it after the node said so, never before.
sub grown_overlay ($wl, $name) {
    my %g;
    my $set = sub ($k, $v) { my $m = size_mib($v); $g{$k} = $m if defined $m && (!defined $g{$k} || $m > $g{$k}) };
    my $rec = $wl->record($name);
    if (ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH') {
        for my $vm (keys %{ $rec->{vms} }) {
            my $ds = ref $rec->{vms}{$vm} eq 'HASH' ? $rec->{vms}{$vm}{disks} : undef;
            next unless ref $ds eq 'HASH';
            for my $dn (keys %$ds) { $set->("$vm/$dn", $ds->{$dn}{grown_to}) if ref $ds->{$dn} eq 'HASH' }
        }
    }
    $set->("$_->{vm}/$_->{disk}", $_->{grown_to}) for $wl->kept_disks($name);
    return \%g;
}

# pool_committed($wl, \@defs): {"<mac>/<pool>" => MiB} that the stored definitions commit on each pool, every leg counted (as report does).
sub pool_committed ($wl, $defs) {
    my %c;
    for my $d (@$defs) {
        for my $l (@{ $d->{legs} }) {
            my $mac = eval { $wl->_mac($l->{host}) } // next;
            my $p = $l->{pool} // eval { $wl->_st($l->{host})->pool } // next;
            $c{"$mac/$p"} += $l->{mib};
        }
    }
    return \%c;
}

# guard_grow($wl, $name, $tenant, $extra_mib): applies the tenant's disk allocation to a grow-disk of $extra_mib MiB over all the
# legs of the disk (a mirror of 2G grown to 3G is 2 x 1 GiB). Nothing for a workload with no tenant or a tenant with no allocation (a
# note says so). Dies (refused) when it does not fit; the use counted is the sizes the disks have now (grown_overlay).
sub guard_grow ($wl, $name, $tenant, $extra_mib) {
    return () unless defined $tenant && $extra_mib > 0;
    my $alloc = HPS::Allocation::get($wl->{registry}, $wl->_cluster, $tenant);
    return ("tenant $tenant has no allocation: nothing is held, as for any operator grow-disk") unless $alloc;
    my $used = usage(definitions($wl), $tenant);
    my $limit = $alloc->{disk_gib} * 1024;
    _fail('refused', "tenant $tenant: disk would exceed the allocation: limit " . gib($limit) . ' GiB, in use ' . gib($used->{disk_mib})
        . ' GiB, requested ' . gib($extra_mib) . ' GiB (every leg counted); ' . gib($limit > $used->{disk_mib} ? $limit - $used->{disk_mib} : 0) . ' GiB remain') if $used->{disk_mib} + $extra_mib > $limit;
    return ();
}

# guard_snapshot($wl, $name, $tenant): a snapshot is refused for a tenant whose use (snapshots included) leaves no room for even one MiB; the
# snapshot itself holds nothing when it is taken, and what it comes to hold is counted as it is read (HPS::Workload::Snapshot). Returns notes.
sub guard_snapshot ($wl, $name, $tenant) {
    return () unless defined $tenant;
    my $alloc = HPS::Allocation::get($wl->{registry}, $wl->_cluster, $tenant);
    return ("tenant $tenant has no allocation: nothing is held") unless $alloc;
    my $why = held($tenant, $alloc, usage(definitions($wl), $tenant), { workloads => 0, mem_mib => 0, vcpus => 0, disk_mib => 1 }, []);
    _fail('refused', $why) if defined $why;
    return ();
}

# usage(\@defs, $tenant, exclude => $name): what the tenant's defined workloads use.
sub usage ($defs, $tenant, %o) {
    my %u = (mem_mib => 0, vcpus => 0, disk_mib => 0, workloads => 0);
    for my $d (@$defs) {
        next unless defined $d->{tenant} && $d->{tenant} eq $tenant;
        next if defined $o{exclude} && $d->{name} eq $o{exclude};
        $u{$_} += $d->{$_} for keys %u;
        $u{disk_mib} += $d->{snapshot_mib} // 0;    # the space snapshots hold counts as disk (docs/WORKLOADS.md "Snapshots")
    }
    return \%u;
}

# owned_names($wl, $tenant): the workloads the tenant owns by label: a stored definition or a
# record that carries it. Dies when a definition cannot be read.
sub owned_names ($wl, $tenant) {
    my %own;
    for my $n (names($wl)) {
        my $t = _tenant_of_raw(_read_json($wl, $n));
        $own{$n} = 1 if defined $t && $t eq $tenant;
    }
    for my $n (HPS::Workload::List::names($wl)) {
        my $t = HPS::Workload::tenant_of($wl->record($n));
        $own{$n} = 1 if defined $t && $t eq $tenant;
    }
    my @own = sort keys %own;
    return @own;
}

#--- the allocation held at define ---------------------------------------------------

my @FIGURE_ROWS = (    # figure => [allocation key, usage key, unit, divisor of the usage]
    [ 'workloads',      'workloads', 'workloads', 'workloads', 1 ],
    [ 'memory',         'mem_mib',   'mem_mib',   'MiB',       1 ],
    [ 'vcpus',          'vcpus',     'vcpus',     'vcpus',     1 ],
    [ 'disk',           'disk_gib',  'disk_mib',  'GiB',       1024 ],
);

# gib($mib): a figure of GiB from MiB, up to one decimal place when it is not whole.
sub gib ($mib) {
    return $mib / 1024 == int($mib / 1024) ? int($mib / 1024) : sprintf('%.1f', $mib / 1024);
}

# held($tenant, \%alloc, \%in_use, \%request, \@nets): undef when the request fits, else the
# refusal text naming the figure, its limit, the current use, the request and what remains. The first
# figure that does not fit is named; the network list is checked first, since it is not a quantity.
sub held ($tenant, $alloc, $used, $req, $nets) {
    for my $n (@$nets) {
        next if grep { $_ eq $n } @{ $alloc->{nets} };
        return "tenant $tenant: network '$n' is not in the allocation (allowed: " . join(', ', @{ $alloc->{nets} }) . ')';
    }
    for my $row (@FIGURE_ROWS) {
        my ($fig, $akey, $ukey, $unit, $div) = @$row;
        my $limit = $akey eq 'disk_gib' ? $alloc->{disk_gib} * 1024 : $alloc->{$akey};
        my ($cur, $ask) = ($used->{$ukey}, $req->{$ukey});
        next if $ask <= 0 || $cur + $ask <= $limit;    # a request of nothing, or less (an edit that gives back), fits whatever the use is
        my $show = $div == 1 ? sub { $_[0] } : \&gib;
        return "tenant $tenant: $fig would exceed the allocation: limit " . $show->($limit) . " $unit, in use " . $show->($cur)
            . " $unit, requested " . $show->($ask) . " $unit; " . $show->($limit > $cur ? $limit - $cur : 0) . " $unit remain";
    }
    return;
}

# guard_define($wl, $name, \%summary_of_the_new_definition, as_tenant => T, replace => 0|1):
# applies the tenant's allocation to a definition about to be stored. Returns a list of notes.
# Dies (refused) when it does not fit. The replaced definition of the same name counts out
# before the new one counts in. as_tenant: the call comes through the tenant credential: the
# definition's tenant must be that tenant, and an allocation is required.
sub guard_define ($wl, $name, $new, %o) {
    my $tenant = $new->{tenant};
    if (defined $o{as_tenant}) {
        _fail('refused', 'the definition does not belong to the caller\'s tenant') unless defined $tenant && $tenant eq $o{as_tenant};
    }
    return () unless defined $tenant;
    my $reg = $wl->{registry};
    my $alloc = HPS::Allocation::get($reg, $wl->_cluster, $tenant);
    unless ($alloc) {
        _fail('refused', "tenant $tenant has no allocation: the HPS operator sets one before a tenant defines a workload") if defined $o{as_tenant};
        return ("tenant $tenant has no allocation: nothing is held, as for any operator define");
    }
    my $defs = definitions($wl);
    # What the tenant uses counts the stored definition of this name, if it is the tenant's; what is asked is the DIFFERENCE between the new
    # definition and that one (a replaced machine is counted once: the figures it already holds are not asked for again).
    my $why = held($tenant, $alloc, usage($defs, $tenant), request($name, $tenant, $new, $defs), $new->{nets});
    _fail('refused', $why) if defined $why;
    return ();
}

# _held_by($name, $tenant, \@defs): the stored definition of this name as a summary when it counts for the tenant, else undef.
sub _held_by ($name, $tenant, $defs) {
    my ($old) = grep { $_->{name} eq $name } @$defs;
    return $old if $old && defined $old->{tenant} && $old->{tenant} eq $tenant;
    return;
}

# request($name, $tenant, \%new, \@defs): what the new definition asks of the tenant's allocation beyond what the stored definition of the
# same name holds: {workloads, mem_mib, vcpus, disk_mib}, each the new figure less the old one (the whole machine when there is no old
# definition; below nothing when the edit gives back). A disk is its size times its copies, kept or not. \%new is summarised with the
# sizes grow-disk made the volumes (grown_overlay), as the stored definitions are, so a definition that still says the size a disk was
# made at asks nothing for the growth.
sub request ($name, $tenant, $new, $defs) {
    my $old = _held_by($name, $tenant, $defs);
    return { map { $_ => $new->{$_} - ($old ? $old->{$_} : 0) } qw(workloads mem_mib vcpus disk_mib) };
}

# guard_move($wl, $name, $tenant): the same for a workload given to a tenant by `set --tenant`
# (the workload's stored definition counts in). Returns notes; dies (refused) when it does not fit.
sub guard_move ($wl, $name, $tenant) {
    my $alloc = HPS::Allocation::get($wl->{registry}, $wl->_cluster, $tenant);
    return ("tenant $tenant has no allocation: nothing is held") unless $alloc;
    my $path = eval { $wl->definition_path($name) };
    _fail('refused', "tenant $tenant has an allocation and workload $name has no stored definition to count; define it first") unless defined $path && -f $path;
    my $mine = summarise($name, _read_json($wl, $name), grown_overlay($wl, $name));
    return () if defined $mine->{tenant} && $mine->{tenant} eq $tenant;    # already counted for it
    my $defs = definitions($wl);
    my $why = held($tenant, $alloc, usage($defs, $tenant, exclude => $name), $mine, $mine->{nets});
    _fail('refused', $why) if defined $why;
    return ();
}

#--- the node's figures --------------------------------------------------------------

# parse_reserve($stdout): {mem_mib, cpus} from the RESERVE line of host-resources: the guest
# memory limit and the number of guest CPUs; a field the line does not carry is undef; no
# usable RESERVE line is undef.
sub parse_reserve ($out) {
    my ($line) = ($out // '') =~ /^RESERVE (.*)$/m or return;
    my %kv = $line =~ /\b([a-z_]+)=(\S+)/g;
    my %r;
    $r{mem_mib} = $kv{guest_mem_max_mib} + 0 if defined $kv{guest_mem_max_mib} && $kv{guest_mem_max_mib} =~ /\A[0-9]+\z/;
    if (defined $kv{guest_cpus} && $kv{guest_cpus} ne '-') {
        my $n = 0;
        for my $part (split /,/, $kv{guest_cpus}) {
            if ($part =~ /\A([0-9]+)-([0-9]+)\z/ && $2 >= $1) { $n += $2 - $1 + 1 }
            elsif ($part =~ /\A[0-9]+\z/) { $n++ }
            else { $n = undef; last }
        }
        $r{cpus} = $n if defined $n && $n > 0;
    }
    elsif (defined $kv{cpus} && $kv{cpus} =~ /\A[1-9][0-9]*\z/ && ($kv{guest_cpus} // '-') eq '-') {
        $r{cpus} = $kv{cpus} + 0;    # no CPU is kept back for the host: every CPU is a guest CPU
    }
    return \%r;
}

# host_limits($wl, $mac): ({mem_mib, cpus}, undef) from the node, or (undef, why). cpus may be undef.
sub host_limits ($wl, $mac) {
    return $wl->{limits_probe}->($mac) if ref $wl->{limits_probe} eq 'CODE';
    my $r = eval { $wl->{runner}->call(mac => $mac, script => 'host-resources', args => [], input => undef) };
    return (undef, 'the node did not answer') unless ref $r eq 'HASH';
    return (undef, "host-resources exited $r->{rc}") if $r->{rc};
    my $p = parse_reserve($r->{stdout});
    return (undef, 'the node reports no guest memory limit (no usable RESERVE line)') unless $p && defined $p->{mem_mib};
    return ($p, undef);
}

# pool_mib($text): MiB from a zpool size such as 3.62T, 952G, 512M, 1.00P; undef otherwise.
sub pool_mib ($t) {
    return unless defined $t && $t =~ /\A([0-9]+(?:\.[0-9]+)?)([KMGTP]?)\z/;
    my %f = ('' => 1 / 1048576, K => 1 / 1024, M => 1, G => 1024, T => 1024**2, P => 1024**3);
    my $m = int($1 * $f{$2});
    return $m > 0 ? $m : undef;
}

# pool_size($wl, $mac, $pool): (MiB, undef) of an imported pool from the node, or (undef, why).
sub pool_size ($wl, $mac, $pool) {
    return $wl->{pool_probe}->($mac, $pool) if ref $wl->{pool_probe} eq 'CODE';
    my $r = eval { $wl->{runner}->call(mac => $mac, script => 'storage-pool-inspect', args => [ $pool, '--already-imported' ], input => undef) };
    return (undef, 'the node did not answer') unless ref $r eq 'HASH';
    return (undef, "storage-pool-inspect exited $r->{rc}") if $r->{rc};
    my ($v) = ($r->{stdout} // '') =~ /^\Q$pool\E\tsize\t(\S+)\t/m;
    my $m = pool_mib($v);
    return (undef, 'the node reports no pool size') unless defined $m;
    return ($m, undef);
}

#--- the room check at define --------------------------------------------------------

# check_room($wl, $name, \%summary, strict => 0|1): refuses a definition whose VMs do not fit in
# the guest memory of their compute hosts, counting what the other stored definitions commit
# there (the replaced one of the same name excluded). Returns notes. The host's limit is the
# node's (RESERVE guest_mem_max_mib). A limit that cannot be read: strict (a tenant define)
# refuses with kind 'failed'; otherwise the check is skipped and a note says so when the
# definition belongs to a tenant. strict refusals say nothing of hosts or figures of the
# cluster; the detail goes to the operator through the returned event text (detail).
sub check_room ($wl, $name, $new, %o) {
    my @notes;
    my $skip = sub ($why) {
        if ($o{strict}) {
            $wl->_event('notice', $name, 'refused', "define $name: the cluster's room could not be checked: $why");
            _fail('failed', 'the cluster\'s room could not be checked; nothing was defined');
        }
        push @notes, "memory room of the cluster not checked: $why" if defined $new->{tenant};
        return @notes;
    };
    my $defs = eval { definitions($wl) };
    return $skip->('a stored definition cannot be counted') unless $defs;
    my (%want, %committed, %want_max, %committed_max, %was_max);
    for my $vm (@{ $new->{vms} }) {
        my $mac = eval { $wl->_mac($vm->{host}) };
        return $skip->('a compute host is not known') unless defined $mac;
        $want{$mac} += $vm->{mem_mib};
        $want_max{$mac} += $vm->{mem_max_mib} // $vm->{mem_mib};
    }
    # A stored definition of this name is a replaced one: what it commits on a host is counted in what the host holds, and what is asked of
    # the host is the new definition's memory there LESS the old one's (the machine is not counted twice).
    my %was;
    for my $d (@$defs) {
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) } // next;
            next unless exists $want{$mac};
            $committed{$mac} += $vm->{mem_mib};
            $committed_max{$mac} += $vm->{mem_max_mib} // $vm->{mem_mib};
            $was{$mac} += $vm->{mem_mib} if $d->{name} eq $name;
            $was_max{$mac} += $vm->{mem_max_mib} // $vm->{mem_mib} if $d->{name} eq $name;
        }
    }
    for my $mac (sort keys %want) {
        my ($lim, $why) = host_limits($wl, $mac);
        return $skip->($why) unless $lim;
        my $have = $committed{$mac} // 0;
        my $ask = $want{$mac} - ($was{$mac} // 0);
        my $host = $wl->{registry}->host_exists($mac, 'HOSTNAME') ? $wl->{registry}->host_get($mac, 'HOSTNAME') : $mac;
        my $detail = $ask <= 0 || $have + $ask <= $lim->{mem_mib} ? undef : "compute host $host: memory $have MiB committed and $ask MiB requested exceed the $lim->{mem_mib} MiB it gives guests";
        $detail //= max_refusal($wl, $host, $lim->{mem_mib}, $committed_max{$mac} // 0, ($want_max{$mac} // 0) - ($was_max{$mac} // 0));
        next unless defined $detail;
        if ($o{strict}) {
            $wl->_event('notice', $name, 'refused', "define $name: $detail");    # the operator's detail; the tenant is told no more than this
            _fail('refused', 'the cluster has no room for this workload; the HPS operator has the detail');
        }
        _fail('refused', $detail);
    }
    return @notes;
}

# check_host_disks($wl, $name, \%summary): a whole disk of a host (host_disk) is given to one machine of that host only. Refuses
# (kind refused) a definition that gives a disk to a VM on a compute host where another stored definition, or another VM of this one,
# has it already. The node refuses the same at create and at every start (vm-define, vm-start); this is the early answer, by the
# definitions. Returns notes (none).
sub check_host_disks ($wl, $name, $new) {
    return () unless grep { @{ $_->{host_disks} // [] } } @{ $new->{vms} };
    my $defs = eval { definitions($wl) } or _fail('failed', "define $name: the host disks could not be checked: a stored definition cannot be counted");
    my %have;
    for my $d (@$defs) {
        next if $d->{name} eq $name;
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) } // next;
            $have{"$mac $_"} = "$d->{name}/$vm->{name}" for @{ $vm->{host_disks} // [] };
        }
    }
    my %mine;
    for my $vm (@{ $new->{vms} }) {
        my $mac = eval { $wl->_mac($vm->{host}) } // next;
        for my $id (@{ $vm->{host_disks} // [] }) {
            _fail('refused', "VM $vm->{name}: the host disk $id of compute host $vm->{host} is given to $have{\"$mac $id\"} already; a whole disk goes to one machine")
                if $have{"$mac $id"};
            _fail('refused', "VM $vm->{name}: the host disk $id of compute host $vm->{host} is given to VM $mine{\"$mac $id\"} of this workload already; a whole disk goes to one machine")
                if $mine{"$mac $id"};
            $mine{"$mac $id"} = $vm->{name};
        }
    }
    return ();
}

#--- the report ----------------------------------------------------------------------

# _is_base($wl, $mac): the host has the role BASE (HPS::Placement::is_base_host; loaded at run time, as Placement loads this module).
sub _is_base ($wl, $mac) {
    require HPS::Placement;
    return HPS::Placement::is_base_host($wl->{registry}, $mac) ? 1 : 0;
}

sub _host_name ($wl, $mac) {
    my $reg = $wl->{registry};
    return $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $mac;
}

# report($wl): the cluster's capacity as a data structure (render() prints it).
#   ok        true when every host and pool could be read
#   errors    one line for each host or pool that could not be
#   hosts     [{host, id, ok, error?, mem_mib => {limit, committed, remaining}, vcpus => {guest_cpus, committed, ratio}, workloads, labels => [the host's labels]}]
#   pools     [{host, pool, ok, error?, size_mib, committed_mib, remaining_mib}]
#   total     {mem_mib => {committed, limit?, remaining?}, vcpus => {committed, guest_cpus?, ratio?}, complete}
#             the limits of the total are given only when every compute host was read
#   tenants   [{tenant, allocation, placement => {mode: mirrored|single-copy|unchosen, hosts}, used => {workloads, mem_mib, vcpus, disk_mib, segments}, exceeds => [figures]}]
sub report ($wl) {
    my $defs = definitions($wl);
    my (@errors, %host, %pool);
    my $err = sub ($msg) { push @errors, $msg; return };
    for my $d (@$defs) {
        for my $vm (@{ $d->{vms} }) {
            my $mac = eval { $wl->_mac($vm->{host}) };
            if (!defined $mac) {
                $host{"?$vm->{host}"} //= { id => "unknown:$vm->{host}", host => $vm->{host}, mem => 0, cpus => 0, workloads => {}, unknown => 1 };
                my $h = $host{"?$vm->{host}"};
                $h->{mem} += $vm->{mem_mib};
                $h->{cpus} += $vm->{vcpus};
                $h->{workloads}{ $d->{name} } = 1;
                next;
            }
            my $h = $host{$mac} //= { id => $mac, host => _host_name($wl, $mac), mem => 0, cpus => 0, workloads => {}, base => _is_base($wl, $mac) };
            $h->{mem} += $vm->{mem_mib};
            $h->{cpus} += $vm->{vcpus};
            $h->{workloads}{ $d->{name} } = 1;
        }
        for my $l (@{ $d->{legs} }) {
            my $mac = eval { $wl->_mac($l->{host}) };
            if (!defined $mac) {
                $pool{"?$l->{host}"} //= { host => $l->{host}, pool => '?', mib => 0, unknown => 1 };
                $pool{"?$l->{host}"}{mib} += $l->{mib};
                next;
            }
            my $p = $l->{pool} // eval { $wl->_st($l->{host})->pool };
            if (!defined $p) {
                $pool{"?$l->{host}"} //= { host => $l->{host}, pool => '?', mib => 0, unknown => 1 };
                $pool{"?$l->{host}"}{mib} += $l->{mib};
                next;
            }
            my $q = $pool{"$mac/$p"} //= { id => $mac, host => _host_name($wl, $mac), pool => $p, mib => 0 };
            $q->{mib} += $l->{mib};
        }
    }

    my (@hosts, @base, @pools, %tot);
    my $complete = 1;
    for my $k (sort { $host{$a}{host} cmp $host{$b}{host} } keys %host) {
        my $h = $host{$k};
        my $row = { host => $h->{host}, id => $h->{id}, ok => 1, workloads => scalar(keys %{ $h->{workloads} }),
            mem_mib => { committed => $h->{mem} }, vcpus => { committed => $h->{cpus} },
            labels => [ $h->{unknown} ? () : HPS::Labels::of($wl->{registry}, $h->{id}) ] };
        if ($h->{unknown}) {
            @$row{qw(ok error)} = (0, "host $h->{host} is not in the registry");
            $err->("compute host $h->{host}: not in the registry");
        }
        else {
            my ($lim, $why) = host_limits($wl, $h->{id});
            if ($lim && defined $lim->{mem_mib} && defined $lim->{cpus}) {
                $row->{mem_mib}{limit} = $lim->{mem_mib};
                $row->{mem_mib}{remaining} = $lim->{mem_mib} - $h->{mem};
                $row->{vcpus}{guest_cpus} = $lim->{cpus};
                $row->{vcpus}{ratio} = sprintf('%.2f', $h->{cpus} / $lim->{cpus}) + 0;
            }
            else {
                $why //= 'the node reports no guest CPU count (no usable RESERVE line)';
                @$row{qw(ok error)} = (0, $why);
                $err->("compute host $h->{host}: $why");
            }
        }
        $complete = 0 unless $row->{ok};
        # A base host runs the cluster's own machines: listed apart, with what its machines commit, and not in the total of the compute hosts.
        if ($h->{base}) { push @base, $row; next }
        push @hosts, $row;
        $tot{mem} += $h->{mem};
        $tot{cpus} += $h->{cpus};
        $tot{mem_limit} += $row->{mem_mib}{limit} // 0;
        $tot{cpu_limit} += $row->{vcpus}{guest_cpus} // 0;
    }
    for my $k (sort { $pool{$a}{host} cmp $pool{$b}{host} || $pool{$a}{pool} cmp $pool{$b}{pool} } keys %pool) {
        my $p = $pool{$k};
        my $row = { host => $p->{host}, pool => $p->{pool}, ok => 1, committed_mib => $p->{mib} };
        if ($p->{unknown}) {
            @$row{qw(ok error)} = (0, "storage host $p->{host} or its pool is not known");
            $err->("storage host $p->{host}: not in the registry, or its pool is not known");
        }
        else {
            my ($size, $why) = pool_size($wl, $p->{id}, $p->{pool});
            if (defined $size) { @$row{qw(size_mib remaining_mib)} = ($size, $size - $p->{mib}) }
            else {
                @$row{qw(ok error)} = (0, $why);
                $err->("storage pool $p->{host}/$p->{pool}: $why");
            }
        }
        push @pools, $row;
    }
    my $total = { complete => ($complete ? 1 : 0), mem_mib => { committed => $tot{mem} // 0 }, vcpus => { committed => $tot{cpus} // 0 } };
    if ($complete && @hosts) {
        $total->{mem_mib}{limit} = $tot{mem_limit};
        $total->{mem_mib}{remaining} = $tot{mem_limit} - $tot{mem};
        $total->{vcpus}{guest_cpus} = $tot{cpu_limit};
        $total->{vcpus}{ratio} = sprintf('%.2f', $tot{cpus} / $tot{cpu_limit}) + 0;
    }

    my $layout = eval { $wl->layout };
    my (%t, @tenants);
    $t{$_} = 1 for HPS::Allocation::tenants($wl->{registry}, $wl->_cluster);
    $t{$_->{tenant}} = 1 for grep { defined $_->{tenant} } @$defs;
    for my $tn (sort keys %t) {
        my $alloc = eval { HPS::Allocation::get($wl->{registry}, $wl->_cluster, $tn) };
        $err->("tenant $tn: " . _msg($@)) if !$alloc && $@;
        my $u = usage($defs, $tn);
        $u->{segments} = scalar(my @seg = HPS::Vxlan::segments($layout, tenant => $tn));    # the segments it owns, made by it or for it
        my @over;
        if ($alloc) {
            push @over, 'workloads' if $u->{workloads} > $alloc->{workloads};
            push @over, 'memory' if $u->{mem_mib} > $alloc->{mem_mib};
            push @over, 'vcpus' if $u->{vcpus} > $alloc->{vcpus};
            push @over, 'disk' if $u->{disk_mib} > $alloc->{disk_gib} * 1024;
            push @over, 'segments' if $u->{segments} > $alloc->{segments};
        }
        push @tenants, { tenant => $tn, allocation => $alloc, placement => ($alloc ? HPS::Allocation::placement($alloc) : undef), used => $u, exceeds => \@over };
    }
    return { ok => (@errors ? 0 : 1), errors => \@errors, hosts => \@hosts, base => \@base, pools => \@pools, total => $total, tenants => \@tenants };
}

# placement_word(\%placement): the DISKS column: mirrored across the hosts, single-copy, NOT CHOSEN, or '-'.
sub placement_word ($p) {
    return '-' unless ref $p eq 'HASH';
    return 'mirrored ' . join('+', @{ $p->{hosts} }) if $p->{mode} eq 'mirrored';
    return 'single-copy' if $p->{mode} eq 'single-copy';
    return 'NOT CHOSEN';
}

sub _n ($v) { return defined $v ? $v : '-' }

# render($report): the text of the report.
sub render ($r) {
    my $o = "Compute hosts (guest memory in MiB; virtual CPUs; committed by the stored definitions)\n";
    # A LABELS column is there when some host (or, below, some allocation) has labels.
    my $host_labels = grep { @{ $_->{labels} // [] } } @{ $r->{hosts} };
    my @h = ([ qw(HOST WORKLOADS MEM-LIMIT MEM-COMMITTED MEM-REMAINING GUEST-CPUS VCPUS-COMMITTED RATIO), ($host_labels ? 'LABELS' : ()) ]);
    for my $x (@{ $r->{hosts} }) {
        push @h, [ $x->{host}, $x->{workloads}, _n($x->{mem_mib}{limit}), $x->{mem_mib}{committed}, _n($x->{mem_mib}{remaining}),
            _n($x->{vcpus}{guest_cpus}), $x->{vcpus}{committed}, _n($x->{vcpus}{ratio}), ($host_labels ? (@{ $x->{labels} // [] } ? join(',', @{ $x->{labels} }) : '-') : ()) ];
        $h[-1][0] .= ' (UNREADABLE)' unless $x->{ok};
    }
    my $t = $r->{total};
    push @h, [ 'TOTAL', '', _n($t->{mem_mib}{limit}), $t->{mem_mib}{committed}, _n($t->{mem_mib}{remaining}),
        _n($t->{vcpus}{guest_cpus}), $t->{vcpus}{committed}, _n($t->{vcpus}{ratio}), ($host_labels ? '' : ()) ] if @{ $r->{hosts} };
    $o .= _table(\@h);
    $o .= "  no workload is defined\n" unless @{ $r->{hosts} } || @{ $r->{base} // [] };
    $o .= "  no tenant's machine is on a compute host\n" if !@{ $r->{hosts} } && @{ $r->{base} // [] };
    $o .= "  the limits of the total are not given: a host could not be read\n" if @{ $r->{hosts} } && !$t->{complete};

    if (@{ $r->{base} // [] }) {
        $o .= "\nBase hosts (run the machines of the cluster itself, never a tenant's; guest memory in MiB; committed by their machines)\n";
        my @b = ([ qw(HOST WORKLOADS MEM-LIMIT MEM-COMMITTED MEM-REMAINING GUEST-CPUS VCPUS-COMMITTED RATIO) ]);
        for my $x (@{ $r->{base} }) {
            push @b, [ $x->{host} . ($x->{ok} ? '' : ' (UNREADABLE)'), $x->{workloads}, _n($x->{mem_mib}{limit}), $x->{mem_mib}{committed}, _n($x->{mem_mib}{remaining}),
                _n($x->{vcpus}{guest_cpus}), $x->{vcpus}{committed}, _n($x->{vcpus}{ratio}) ];
        }
        $o .= _table(\@b);
    }

    $o .= "\nStorage pools (MiB; committed to workload disks, every leg counted)\n";
    my @p = ([ qw(HOST POOL SIZE COMMITTED REMAINING) ]);
    for my $x (@{ $r->{pools} }) {
        push @p, [ $x->{host} . ($x->{ok} ? '' : ' (UNREADABLE)'), $x->{pool}, _n($x->{size_mib}), $x->{committed_mib}, _n($x->{remaining_mib}) ];
    }
    $o .= @{ $r->{pools} } ? _table(\@p) : "  no workload disk is defined\n";

    $o .= "\nTenants (use is what the stored definitions commit; disk counts every leg, so a mirrored tenant's disk use is twice its disk size)\n";
    # The LABELS column is there when some allocation lists labels.
    my $with_labels = grep { $_->{allocation} && HPS::Allocation::labels($_->{allocation}) } @{ $r->{tenants} };
    my @tn = ([ qw(TENANT WORKLOADS MEM-MIB VCPUS DISK-GIB SEGMENTS NETS HOST DISKS OVER), ($with_labels ? 'LABELS' : ()) ]);
    for my $x (@{ $r->{tenants} }) {
        my ($al, $u) = ($x->{allocation}, $x->{used});
        my $of = sub { my ($k, $v, $lim) = @_; return defined $lim ? "$v of $lim" : "$v of -" };
        push @tn, [ $x->{tenant}, $of->('w', $u->{workloads}, $al && $al->{workloads}), $of->('m', $u->{mem_mib}, $al && $al->{mem_mib}),
            $of->('v', $u->{vcpus}, $al && $al->{vcpus}), $of->('d', gib($u->{disk_mib}), $al && $al->{disk_gib}),
            $of->('s', $u->{segments}, $al && $al->{segments}),
            $al ? join(',', @{ $al->{nets} }) : '-', $al ? (join(',', HPS::Allocation::hosts($al)) || '-') : '-', placement_word($x->{placement}), @{ $x->{exceeds} } ? join(',', @{ $x->{exceeds} }) : ($al ? '-' : 'no allocation'),
            ($with_labels ? ($al ? (join(',', HPS::Allocation::labels($al)) || '-') : '-') : ()) ];
    }
    $o .= @{ $r->{tenants} } ? _table(\@tn) : "  no tenant has an allocation or a workload\n";
    $o .= "\nNOT OK:\n" . join('', map {"  $_\n"} @{ $r->{errors} }) unless $r->{ok};
    return $o;
}

sub _table ($rows) {
    my @w = map { my $c = $_; (sort { $b <=> $a } map { length $_->[$c] } @$rows)[0] } 0 .. $#{ $rows->[0] };
    return join('', map { my $r = $_; '  ' . (join('  ', map { sprintf('%-*s', $w[$_], $r->[$_]) } 0 .. $#$r) =~ s/\s+\z//r) . "\n" } @$rows);
}

1;
