package HPS::Workload::Tenant;
# What a tenant may put in a workload definition (docs/TENANTS.md, "Define through the
# tenant credential"). A definition from a tenant is held to an allow list: a field that is
# not on it is refused, naming the field. What is accepted is then completed by HPS (the
# tenant, the project when absent, and where the disks are) and handed to HPS::Workload
# define, which checks it as it checks any definition and holds it to the allocation.
#
# The allow list, by level (everything else is refused):
#   workload   name project access vms flavour egress tenant
#   access     ssh_keys console
#   vm         name memory_mib vcpus image disks nets hardware seed cpu_max_pct boot ("disk" only)
#   disk       name size                               (no legs: HPS places the disk)
#   nets       a network name, or {net, model}         (no pvid, no tagged)
#   hardware   disk_bus smbios
# Refused, on the same reasoning: class and dns at the workload level; priority, compute_host,
# provides_network, boot_server, boot_nic, cpu_weight, io_weight and mem_hard_limit_mib at the
# VM level; legs, mbps_max, iops_max and mbps_max_derived on a disk.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();
use HPS::Allocation ();
use HPS::Capacity ();
use HPS::Workload ();

my %TOP  = map { $_ => 1 } qw(name project access vms flavour egress tenant);
my %VMK  = map { $_ => 1 } qw(name memory_mib vcpus image disks nets hardware seed cpu_max_pct boot);
my %DSK  = map { $_ => 1 } qw(name size);
my %NICK = map { $_ => 1 } qw(net model);
my %ACC  = map { $_ => 1 } qw(ssh_keys console);
my $PROJECT_RE = qr/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/;

sub _refuse ($msg) { die HPS::Keysafe::Error->new('refused', $msg) }

# A name as it is shown back: the tenant typed it, so only plain characters survive.
sub shown ($s) {
    $s = defined $s ? "$s" : '';
    $s =~ s/[^A-Za-z0-9._-]/?/g;
    return length $s > 48 ? substr($s, 0, 48) . '...' : $s;
}

sub _only ($where, $h, $allowed) {
    for my $k (sort keys %$h) {
        next if $allowed->{$k};
        _refuse("$where" . (length $where ? '.' : '') . shown($k) . ' is not available to a tenant');
    }
    return;
}

# prepare($wl, $tenant, $name, $text): the definition text to store: the tenant's definition
# checked against the allow list, with tenant and disk placement filled in. Dies (refused)
# naming the field; dies (failed) when the placement cannot be made.
sub prepare ($wl, $tenant, $name, $text) {
    my $raw = eval { JSON::PP->new->utf8->decode($text) };
    _refuse('the definition is not valid JSON') unless defined $raw;
    _refuse('the definition must be a JSON object') unless ref $raw eq 'HASH';
    _only('', $raw, \%TOP);
    _refuse('name is missing or differs from the workload name') unless defined $raw->{name} && !ref $raw->{name} && $raw->{name} eq $name;
    if (exists $raw->{tenant}) {
        _refuse('tenant is the caller\'s own tenant, or left out')
            unless defined $raw->{tenant} && !ref $raw->{tenant} && $raw->{tenant} eq $tenant;
    }
    if (exists $raw->{project}) {
        _refuse("project must match $PROJECT_RE") unless defined $raw->{project} && !ref $raw->{project} && $raw->{project} =~ $PROJECT_RE;
    }
    if (exists $raw->{access}) {
        _refuse('access must be an object') unless ref $raw->{access} eq 'HASH';
        _only('access', $raw->{access}, \%ACC);
    }
    _refuse('vms must be a non-empty list') unless ref $raw->{vms} eq 'ARRAY' && @{ $raw->{vms} };

    my $alloc = HPS::Allocation::get($wl->{registry}, $wl->_cluster, $tenant)
        or _refuse("tenant $tenant has no allocation: the HPS operator sets one before a tenant defines a workload");
    _refuse("the allocation of tenant $tenant names no compute host: the HPS operator sets one") unless defined $alloc->{host};
    my $mode = HPS::Allocation::placement($alloc)->{mode};
    _refuse("the allocation of tenant $tenant does not say whether disks are mirrored: the HPS operator sets a mirror host or single copy on it")
        if $mode eq 'unchosen';
    my ($host, $pool);
    {
        my $st = eval { $wl->_st($alloc->{host}) };
        _fail_placement() unless $st;
        $host = $alloc->{host};
        $pool = eval { $st->pool };
        _fail_placement() unless defined $pool;
    }
    my $mirror = $mode eq 'mirrored' ? $alloc->{mirror_host} : undef;
    if (defined $mirror) {
        # The second leg is checked again as the operator's two-leg disk is: the host may have changed since set.
        my $why = check_mirror($wl, $host, $pool, $mirror);
        if (defined $why) {
            $wl->_log('err', "tenant $tenant: the mirror host of its allocation cannot take a leg: $why");
            _fail_placement();
        }
    }

    my $i = 0;
    for my $vm (@{ $raw->{vms} }) {
        my $w = "vms[$i]";
        $i++;
        _refuse("$w must be an object") unless ref $vm eq 'HASH';
        _only($w, $vm, \%VMK);
        if (exists $vm->{boot}) {
            _refuse("$w.boot must be \"disk\"") unless defined $vm->{boot} && !ref $vm->{boot} && $vm->{boot} eq 'disk';
        }
        _refuse("$w.disks must be a non-empty list") unless ref $vm->{disks} eq 'ARRAY' && @{ $vm->{disks} };
        my $j = 0;
        for my $d (@{ $vm->{disks} }) {
            _refuse("$w.disks[$j] must be an object") unless ref $d eq 'HASH';
            _only("$w.disks[$j]", $d, \%DSK);
            $d->{legs} = [ { host => $host, pool => $pool } ];
            push @{ $d->{legs} }, mirror_leg($wl, $mirror, $name, $vm->{name}, $d->{name}) if defined $mirror;
            $j++;
        }
        _refuse("$w.nets must be a non-empty list") unless ref $vm->{nets} eq 'ARRAY' && @{ $vm->{nets} };
        my $k = 0;
        for my $e (@{ $vm->{nets} }) {
            if (ref $e eq 'HASH') { _only("$w.nets[$k]", $e, \%NICK) }
            elsif (ref $e) { _refuse("$w.nets[$k] must be a network name") }
            $k++;
        }
        if (exists $vm->{hardware}) {
            _refuse("$w.hardware must be an object") unless ref $vm->{hardware} eq 'HASH';
            _only("$w.hardware", $vm->{hardware}, { map { $_ => 1 } qw(disk_bus smbios) });
        }
    }
    $raw->{tenant}  = $tenant;
    $raw->{project} = $tenant unless exists $raw->{project};
    return JSON::PP->new->utf8->canonical->pretty->encode($raw);
}

# mirror_leg($wl, $mirror_host, $workload, $vm, $disk): the second leg of a disk, in the form an
# operator writes: {host, iqn}, the iSCSI target the mirror host exports for this disk, named by
# the house rule iqn.2026-11.hps.<cluster>:<host>:<workload>-<vm>-<disk>. The portal is left out:
# create resolves it from the host's export, else its address in the registry. managed => true marks the
# leg as HPS's own: create makes its zvol and export on the mirror host and destroy removes them. Only
# this function writes the mark; a tenant's definition may carry no legs.
sub mirror_leg ($wl, $mirror, $workload, $vm, $disk) {
    my $clean = sub ($s) { my $v = defined $s && !ref $s ? lc "$s" : ''; $v =~ s/[^a-z0-9-]/-/g; return $v };
    my $cluster = $clean->($wl->_cluster);
    return { host => $mirror, iqn => "iqn.2026-11.hps.$cluster:$mirror:" . join('-', map { $clean->($_) } $workload, $vm, $disk),
        managed => JSON::PP::true };
}

# check_mirror($wl, $compute, $pool, $mirror): undef when the mirror host can hold the second leg of a
# disk of a guest on the compute host, else the reason. The leg rules are the ones define applies to an
# operator's two-leg disk (HPS::Workload::validate: a local {host,pool} leg and a remote {host,iqn}
# leg, never two local legs); on top of them the host must be in the registry (create resolves the
# leg's portal from the registry, and refuses a leg host that is not in it), and must not be the compute host
# (define itself would take two legs on one host; the copy would protect nothing).
sub check_mirror ($wl, $compute, $pool, $mirror) {
    return "the mirror host '$mirror' is the compute host: a second copy on the same host protects nothing" if $mirror eq $compute;
    my $probe = { name => 'probe', project => 'probe', vms => [ { name => 'probe', memory_mib => 1024, vcpus => 1,
        image => 'probe', nets => ['probe'], disks => [ { name => 'probe', size => '1G',
            legs => [ { host => $compute, pool => $pool }, mirror_leg($wl, $mirror, 'probe', 'probe', 'probe') ] } ] } ] };
    eval { HPS::Workload::validate($probe); 1 } or return 'the two legs are not accepted: ' . _why($@);
    my $mac = eval { $wl->_mac($mirror) };
    return "host '$mirror' is not a host in the registry" unless defined $mac;
    my $cmac = eval { $wl->_mac($compute) };
    return "the mirror host '$mirror' is the compute host: a second copy on the same host protects nothing" if defined $cmac && $cmac eq $mac;
    # The pool the zvol goes in is the one the host's storage role uses (host key storage_pool, else the cluster
    # name, as on the compute side). A host with no storage_pool and no storage_state has no pool made by HPS.
    my $reg = $wl->{registry};
    return "host '$mirror' has no storage pool recorded (neither storage_pool nor storage_state): give it one with hps-storage first"
        unless $reg->host_exists($mac, 'storage_pool') || $reg->host_exists($mac, 'storage_state');
    return;
}

sub _why ($e) { return ref $e && $e->can('message') ? $e->message : ($e =~ s/\s+\z//r) }

sub _fail_placement () { die HPS::Keysafe::Error->new('failed', 'the workload could not be placed; the HPS operator has the detail') }

# names_free($wl, $name, \@vm_names): the names a tenant's workload takes are its own: no other
# stored definition has a VM of the same name and no registered host has that name. Names are
# global (a VM name is a DNS label of the cluster). Dies (refused) without saying whose.
sub names_free ($wl, $name, $vm_names) {
    my $defs = HPS::Capacity::definitions($wl);
    my %taken;
    for my $d (@$defs) {
        next if $d->{name} eq $name;
        $taken{$_} = 1 for @{ $d->{vm_names} };
    }
    my $reg = $wl->{registry};
    for my $m ($reg->host_list_all) {
        next unless $reg->host_exists($m, 'HOSTNAME');
        (my $first = $reg->host_get($m, 'HOSTNAME')) =~ s/\..*//;
        $taken{$first} = 1;
    }
    for my $v (@$vm_names) {
        _refuse('the name ' . shown($v) . ' is not available') if $taken{$v};
    }
    return;
}

# view(\%raw): the stored definition as a tenant may see and send it back: the fields of the
# allow list only (no disk legs, no host, no limit HPS derived, nothing an operator set that a
# tenant may not set).
sub view ($raw) {
    my %o;
    return \%o unless ref $raw eq 'HASH';
    for my $k (qw(name project tenant flavour egress)) { $o{$k} = $raw->{$k} if exists $raw->{$k} }
    if (ref $raw->{access} eq 'HASH') {
        my %a = map { exists $raw->{access}{$_} ? ($_ => $raw->{access}{$_}) : () } qw(ssh_keys console);
        $o{access} = \%a if %a;
    }
    my @vms;
    for my $vm (ref $raw->{vms} eq 'ARRAY' ? @{ $raw->{vms} } : ()) {
        next unless ref $vm eq 'HASH';
        my %v = map { exists $vm->{$_} ? ($_ => $vm->{$_}) : () } qw(name memory_mib vcpus image seed cpu_max_pct);
        $v{boot} = 'disk' if ($vm->{boot} // 'disk') eq 'disk' && exists $vm->{boot};
        my @disks;
        for my $d (ref $vm->{disks} eq 'ARRAY' ? @{ $vm->{disks} } : ()) {
            next unless ref $d eq 'HASH';
            push @disks, { map { exists $d->{$_} ? ($_ => $d->{$_}) : () } qw(name size) };
        }
        $v{disks} = \@disks;
        my @nets;
        for my $e (ref $vm->{nets} eq 'ARRAY' ? @{ $vm->{nets} } : ()) {
            if (ref $e eq 'HASH') { push @nets, exists $e->{model} ? { net => $e->{net}, model => $e->{model} } : $e->{net} }
            else { push @nets, $e }
        }
        $v{nets} = \@nets;
        if (ref $vm->{hardware} eq 'HASH') {
            my %h = map { exists $vm->{hardware}{$_} ? ($_ => $vm->{hardware}{$_}) : () } qw(disk_bus smbios);
            $v{hardware} = \%h if %h;
        }
        push @vms, \%v;
    }
    $o{vms} = \@vms;
    return \%o;
}

1;
