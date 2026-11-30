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
use HPS::Vxlan ();
use HPS::ClusterConfig ();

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
    _refuse("the allocation of tenant $tenant does not say where the disks go: the HPS operator sets two disk hosts (mirrored) or one disk host with single copy on it")
        if $mode eq 'unchosen';
    _fail_placement() unless eval { $wl->_st($alloc->{host}); 1 };
    # The copies are checked again as the operator's disk of those legs is: a host may have changed since set.
    my $why = check_placement($wl, $alloc);
    if (defined $why) {
        $wl->_log('err', "tenant $tenant: the disk hosts of its allocation cannot take its disks: $why");
        _fail_placement();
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
            $d->{legs} = legs_for($wl, $alloc, $name, $vm->{name}, $d->{name});
            $j++;
        }
        # A thin compute host holds no copy itself (both legs are remote): the VM then names its compute host.
        $vm->{compute_host} = $alloc->{host} unless grep { exists $_->{pool} } map { @{ $_->{legs} } } @{ $vm->{disks} };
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

# legs_for($wl, $alloc, $workload, $vm, $disk): the legs of one disk, in the form an operator writes them: for
# each disk host of the allocation, in order with a local one first, either {host, pool} (the disk host is the
# compute host: a local zvol in its pool) or {host, iqn, managed => true}: a remote leg, the iSCSI target the disk
# host exports for this disk, named iqn.2026-11.hps.<cluster>:<host>:<workload>-<vm>-<disk>. The leg carries the
# portal (storage_portals) when the cluster has storage networks: the address the export is made on and the
# compute host logs in to; with no storage network it has none and create resolves the host's export, else its
# registry address (today's behaviour). managed marks the leg as
# HPS's own: create makes its zvol and export on the disk host and destroy removes them. Only this function writes
# the mark; a tenant's definition may carry no legs.
sub legs_for ($wl, $alloc, $workload, $vm, $disk) {
    my $clean = sub ($s) { my $v = defined $s && !ref $s ? lc "$s" : ''; $v =~ s/[^a-z0-9-]/-/g; return $v };
    my $cluster = $clean->($wl->_cluster);
    my $cmac = eval { $wl->_mac($alloc->{host}) };
    my ($portal) = storage_portals($wl, $alloc);
    _fail_placement() unless $portal;    # check_placement has refused this allocation already
    my (@local, @remote);
    for my $h (@{ $alloc->{disk_hosts} // [] }) {
        my $mac = eval { $wl->_mac($h) };
        if ($h eq $alloc->{host} || (defined $mac && defined $cmac && $mac eq $cmac)) {
            push @local, { host => $alloc->{host}, pool => scalar $wl->_st($alloc->{host})->pool };
        }
        else {
            push @remote, { host => $h, iqn => "iqn.2026-11.hps.$cluster:$h:" . join('-', map { $clean->($_) } $workload, $vm, $disk),
                managed => JSON::PP::true, (defined $portal->{$h} ? (portal => $portal->{$h}) : ()) };
        }
    }
    return [ @local, @remote ];
}

# storage_portals($wl, $alloc): ({disk host => address}, undef) of the remote disk hosts, or (undef, $why).
# A cluster with storage networks (cluster keys network_storage_vlan<N>_subnet, docs/CLUSTER-CONFIG.md) reaches
# a remote leg on them, never on the provisioning network. Every SCH and TCH host has an address on each storage
# network, with no state of its own: HPS::ClusterConfig::vlan_host_address of its provisioning address
# (hps-node net-up gives it to the host). The copy at position i of the disk hosts uses storage network
# i mod the number of networks, in VLAN order, so two copies take two networks when there are two (the way
# an operator spreads a mirror over the storage networks). The compute host must have an address on
# that network as well, to log in to it. The result is empty for a cluster with no storage network: the legs then
# carry no portal. It is a refusal when a remote host or the compute host has no such address.
sub storage_portals ($wl, $alloc) {
    my $reg = $wl->{registry};
    my $c = $wl->_cluster;
    my @vl = sort { $a <=> $b } map { /\Anetwork_storage_vlan([0-9]+)_subnet\z/ ? $1 : () } $reg->cluster_list($c);
    return ({}, undef) unless @vl;
    my $cmac = eval { $wl->_mac($alloc->{host}) };
    return (undef, "the compute host '$alloc->{host}' is not a host in the registry") unless defined $cmac;
    my %out;
    my $i = -1;
    for my $h (@{ $alloc->{disk_hosts} // [] }) {
        $i++;
        my $mac = eval { $wl->_mac($h) };
        return (undef, "host '$h' is not a host in the registry") unless defined $mac;
        next if $mac eq $cmac;    # a local leg: no portal
        my $v = $vl[ $i % @vl ];
        my $subnet = $reg->cluster_get($c, "network_storage_vlan${v}_subnet");
        my $gw = $reg->cluster_exists($c, "network_storage_vlan${v}_gateway") ? $reg->cluster_get($c, "network_storage_vlan${v}_gateway") : undef;
        for my $pair ([ $h, $mac, 'disk host' ], [ $alloc->{host}, $cmac, 'compute host' ]) {
            my ($name, $m, $what) = @$pair;
            my %type = map { $_ => 1 } split /,/, ($reg->host_exists($m, 'TYPE') ? $reg->host_get($m, 'TYPE') : '');
            return (undef, "the $what '$name' is not an SCH or TCH host, so it has no address on the storage network (VLAN $v)") unless $type{SCH} || $type{TCH};
            my ($ip, $prefix) = HPS::Vxlan::provisioning($reg, $c, $m);
            return (undef, "the $what '$name' has no provisioning address, so no address on the storage network (VLAN $v)") unless defined $ip;
            return (undef, "the $what '$name' has no provisioning prefix (host key NETMASK or cluster key network_cidr), so no address on the storage network (VLAN $v)") unless defined $prefix;
            my ($addr, $why) = HPS::ClusterConfig::vlan_host_address($ip, $prefix, $subnet, gateway => $gw);
            return (undef, "the $what '$name' has no address on the storage network (VLAN $v, $subnet): $why") unless defined $addr;
            $out{$name} = $addr if $what eq 'disk host';
        }
    }
    return (\%out, undef);
}

# copy_addresses($wl, $alloc): for the operator's view, [{host, via}] per disk host: how the copy is reached
# ("local" for the compute host's own, the storage address, or the registry address when the cluster has no
# storage network), or the reason when it cannot be worked out.
sub copy_addresses ($wl, $alloc) {
    my ($portal, $why) = storage_portals($wl, $alloc);
    my $reg = $wl->{registry};
    my @out;
    for my $h (@{ $alloc->{disk_hosts} // [] }) {
        my $mac = eval { $wl->_mac($h) };
        my $cmac = eval { $wl->_mac($alloc->{host} // '') };
        my $via = defined $mac && defined $cmac && $mac eq $cmac ? 'local'
            : !$portal ? "unknown: $why"
            : defined $portal->{$h} ? $portal->{$h}
            : defined $mac && $reg->host_exists($mac, 'IP') ? $reg->host_get($mac, 'IP') . ' (registry address: the cluster has no storage network)'
            : 'unknown: no registry address';
        push @out, { host => $h, via => $via };
    }
    return \@out;
}

# check_placement($wl, $alloc): undef when the allocation's compute host and disk hosts can hold a tenant's
# disk, else the reason. The leg rules are the ones define applies to an operator's disk
# (HPS::Workload::validate on a probe definition with the legs legs_for gives: one or two legs, at most one
# local, one leg only when it is local); on top of them every host must be in the registry (create resolves
# a remote leg's portal from it), the two disk hosts must be two hosts (by MAC too), and every disk host
# must have a pool recorded (host key storage_pool or storage_state: the pool the zvol goes in is
# storage_pool, else the cluster name, as on the compute side). A thin compute host has no pool of its own.
sub check_placement ($wl, $alloc) {
    my @h = @{ $alloc->{disk_hosts} // [] };
    return 'the allocation has no disk host' unless @h && defined $alloc->{host};
    my $reg = $wl->{registry};
    my %mac;
    for my $h ($alloc->{host}, @h) {
        my $m = eval { $wl->_mac($h) };
        return "host '$h' is not a host in the registry" unless defined $m;
        $mac{$h} = $m;
    }
    my %seen;
    for my $h (@h) {
        return "the disk hosts '$h' and another are the same host: the two copies of a disk must be on two hosts" if $seen{ $mac{$h} }++;
    }
    for my $h (@h) {
        next if $reg->host_exists($mac{$h}, 'storage_pool') || $reg->host_exists($mac{$h}, 'storage_state');
        return "the compute host '$h' has no storage pool of its own (a thin compute host holds no copy): name storage hosts as the disk hosts"
            if $mac{$h} eq $mac{ $alloc->{host} };
        return "host '$h' has no storage pool recorded (neither storage_pool nor storage_state): give it one with hps-storage first";
    }
    my ($portal, $pwhy) = storage_portals($wl, $alloc);
    return $pwhy unless $portal;
    my $legs = legs_for($wl, $alloc, 'probe', 'probe', 'probe');
    my $has_local = grep { exists $_->{pool} } @$legs;
    my $probe = { name => 'probe', project => 'probe', vms => [ { name => 'probe', memory_mib => 1024, vcpus => 1,
        image => 'probe', nets => ['probe'], disks => [ { name => 'probe', size => '1G', legs => $legs } ],
        ($has_local ? () : (compute_host => $alloc->{host})) } ] };
    unless (eval { HPS::Workload::validate($probe); 1 }) {
        my $why = _why($@);
        return "a single copy cannot be a remote leg ($why): a single copy goes on the compute host itself, which must have a pool; or name two disk hosts to mirror"
            if @$legs == 1 && !$has_local;
        return "the legs are not accepted: $why";
    }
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
