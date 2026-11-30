#!/usr/bin/env perl
# The address a tenant's managed remote leg is reached on (docs/TENANTS.md "Placement"): on a cluster with
# storage networks, the disk host's address on a storage network (HPS::ClusterConfig::vlan_host_address of its
# provisioning address), the same for the export and for the leg the compute host logs in to, carried on the
# leg; with no storage network the registry address as before; a refusal, never the provisioning network,
# when the address cannot be worked out. An operator's own leg with a portal is left alone.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Tenant;

my $ISCSI0 = 'iqn.2026-11.hps.lab:sch-001:pw1-pw1-vm-root';
my $ISCSI1 = 'iqn.2026-11.hps.lab:sch-002:pw1-pw1-vm-root';

# a cluster with two storage networks; the hosts have provisioning addresses 10.15.0.10, .11 and .20
sub fresh {
    my (%o) = @_;
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    my $reg = $f->{reg};
    my %ip = ($StorageFixture::MAC => '10.15.0.10', $TenantFixture::MAC2 => '10.15.0.11', $TenantFixture::MAC3 => '10.15.0.20');
    for my $m (keys %ip) {
        $reg->host_set($m, 'IP', $ip{$m});
        $reg->host_set($m, 'NETMASK', '255.255.255.0');
    }
    unless ($o{no_storage_net}) {
        $reg->cluster_set('lab', 'network_storage_vlan200_subnet', '10.153.0.0/24');
        $reg->cluster_set('lab', 'network_storage_vlan200_gateway', '10.153.0.1');
        $reg->cluster_set('lab', 'network_storage_vlan201_subnet', '10.153.1.0/24');
        $reg->cluster_set('lab', 'network_storage_vlan201_gateway', '10.153.1.1');
    }
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'tch-001', disk_hosts => [ 'sch-001', 'sch-002' ], %{ $o{alloc} // {} });
    $wl = $f->{wl}->(limits_probe => sub { return ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { return (102400, undef) });
    return ($f, $wl, $tmp, $env);
}
sub define {
    my ($wl, $name) = @_;
    my $text = HPS::Workload::Tenant::prepare($wl, 'mirt', $name, JSON::PP->new->encode(TenantFixture::tdef($name)));
    $wl->define($name, $text, as_tenant => 'mirt');
    return JSON::PP->new->decode($text);
}
sub calls { my ($f) = @_; return map { [ $_->{mac}, $_->{script}, @{ $_->{args} } ] } $f->{ce}->calls }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }

#--- the derivation: copy i on storage network i, the host part of its provisioning address
{
    my ($f, $wl) = fresh();
    my $alloc = HPS::Allocation::get($f->{reg}, 'lab', 'mirt');
    my ($p, $why) = HPS::Workload::Tenant::storage_portals($wl, $alloc);
    is_deeply($p, { 'sch-001' => '10.153.0.10', 'sch-002' => '10.153.1.11' }, 'two storage hosts: each on its own storage subnet') or diag $why;
    is(HPS::Workload::Tenant::check_placement($wl, $alloc), undef, 'the allocation is accepted');
    my $d = define($wl, 'pw1');
    is_deeply([ map { $_->{portal} } @{ $d->{vms}[0]{disks}[0]{legs} } ], [ '10.153.0.10', '10.153.1.11' ], 'the stored legs carry the storage addresses');
    my $copies = HPS::Workload::Tenant::copy_addresses($wl, $alloc);
    is_deeply($copies, [ { host => 'sch-001', via => '10.153.0.10' }, { host => 'sch-002', via => '10.153.1.11' } ], 'the operator view says how each copy is reached');

    # create: the export is made on the storage address, and the compute host logs in to the same one
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 'pw1');
    ok($r->{ok}, 'create ok');
    my @c = calls($f);
    my @ex = grep { $_->[1] eq 'iscsi-export' } @c;
    is_deeply([ map { my @a = @$_; $a[ 1 + (grep { $a[$_] eq '--portal' } 0 .. $#a)[0] ] } @ex ], [ '10.153.0.10', '10.153.1.11' ], 'iscsi-export on the storage addresses');
    my ($mc) = grep { $_->[1] eq 'mirror-create' } @c;
    is(join(' ', @$mc[ 2 .. $#$mc ]), "pw1-vm-root --leg iscsi:10.153.0.10:$ISCSI0 --leg iscsi:10.153.1.11:$ISCSI1", 'mirror-create logs in to the same addresses');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_pw1');
    is_deeply([ map { $_->{portal} } @{ $rec->{vms}{'pw1-vm'}{disks}{root}{remote} } ], [ '10.153.0.10', '10.153.1.11' ], 'the record keeps them');
    # start after a compute host reboot: the same legs from the stored definition
    my $plan = $wl->run('start', 'pw1', dry_run => 1)->{plan};
    ok(!(grep { $_->{script} eq 'iscsi-export' } @$plan), 'start does not export again');
    my @ma = grep { $_->{script} eq 'mirror-assemble' } @$plan;
    is(join(' ', @{ $ma[0]{args} }[ 1 .. $#{ $ma[0]{args} } ]), "--leg iscsi:10.153.0.10:$ISCSI0 --leg iscsi:10.153.1.11:$ISCSI1", 'start assembles from the stored addresses, whatever the configuration says now');
    # the configuration may change: the stored legs do not
    $f->{reg}->cluster_unset('lab', 'network_storage_vlan201_subnet');
    $plan = $wl->run('start', 'pw1', dry_run => 1)->{plan};
    @ma = grep { $_->{script} eq 'mirror-assemble' } @$plan;
    like(join(' ', @{ $ma[0]{args} }), qr/iscsi:10\.153\.1\.11:/, 'a changed storage configuration does not move a created mirror');
}

#--- one storage network: both copies on it
{
    my ($f, $wl) = fresh();
    $f->{reg}->cluster_unset('lab', 'network_storage_vlan201_subnet');
    my ($p) = HPS::Workload::Tenant::storage_portals($wl, HPS::Allocation::get($f->{reg}, 'lab', 'mirt'));
    is_deeply($p, { 'sch-001' => '10.153.0.10', 'sch-002' => '10.153.0.11' }, 'one storage network: both on it');
}

#--- no storage network: the registry address, as before
{
    my ($f, $wl) = fresh(no_storage_net => 1);
    my ($p, $why) = HPS::Workload::Tenant::storage_portals($wl, HPS::Allocation::get($f->{reg}, 'lab', 'mirt'));
    is_deeply($p, {}, 'no storage network: no portal worked out') or diag $why;
    my $d = define($wl, 'pw1');
    ok(!(grep { exists $_->{portal} } @{ $d->{vms}[0]{disks}[0]{legs} }), 'the legs carry no portal');
    $f->{ce}{calls} = [];
    $wl->run('create', 'pw1');
    my ($mc) = grep { $_->[1] eq 'mirror-create' } calls($f);
    like(join(' ', @$mc), qr/--leg iscsi:10\.15\.0\.10:\Q$ISCSI0\E --leg iscsi:10\.15\.0\.11:/, 'the registry addresses, as today');
    is_deeply(HPS::Workload::Tenant::copy_addresses($wl, HPS::Allocation::get($f->{reg}, 'lab', 'mirt')),
        [ { host => 'sch-001', via => '10.15.0.10 (registry address: the cluster has no storage network)' },
          { host => 'sch-002', via => '10.15.0.11 (registry address: the cluster has no storage network)' } ], 'and the operator view says so');
}

#--- a storage network exists and an address cannot be worked out: refused, never the provisioning network
{
    my ($f, $wl, $tmp, $env) = fresh();
    local @ENV{ keys %$env } = values %$env;
    my $admin = sub { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) };
    my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--host', 'tch-001');
    my ($rc, $out, $err) = $admin->('set', 'mir2', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 0, 'set with addresses on the storage networks') or diag $err;
    like($out, qr/^  copies\s+sch-001 via 10\.153\.0\.10; sch-002 via 10\.153\.1\.11$/m, 'set states the address of each copy');
    ($rc, $out) = $admin->('show', 'mir2', '--json');
    is_deeply(decode_json($out)->{copies}, [ { host => 'sch-001', via => '10.153.0.10' }, { host => 'sch-002', via => '10.153.1.11' } ], 'show --json: copies');
    $f->{reg}->host_unset($TenantFixture::MAC2, 'IP');
    ($rc, $out, $err) = $admin->('set', 'mir2', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 3, 'a disk host with no provisioning address: refused');
    like($err, qr/the disk host 'sch-002' has no provisioning address, so no address on the storage network \(VLAN 201\)/, 'with the reason');
    $f->{reg}->host_set($TenantFixture::MAC2, 'IP', '10.15.0.0');
    ($rc, $out, $err) = $admin->('set', 'mir2', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 3, 'an address that maps to the network address of the storage subnet: refused');
    like($err, qr/the disk host 'sch-002' has no address on the storage network \(VLAN 201, 10\.153\.1\.0\/24\): .*network address/, 'with the reason');
    $f->{reg}->host_set($TenantFixture::MAC2, 'IP', '10.15.0.11');
    $f->{reg}->host_unset($TenantFixture::MAC3, 'IP');
    ($rc, $out, $err) = $admin->('set', 'mir2', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 3, 'a compute host with no address on the storage network: refused');
    like($err, qr/the compute host 'tch-001' has no provisioning address/, 'with the reason');
    $f->{reg}->host_set($TenantFixture::MAC3, 'IP', '10.15.0.20');
    $f->{reg}->host_set($TenantFixture::MAC2, 'TYPE', 'NIXOS');
    ($rc, $out, $err) = $admin->('set', 'mir2', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 3, 'a disk host that is not an SCH or TCH: refused');
    like($err, qr/is not an SCH or TCH host/, 'with the reason');
    $f->{reg}->host_set($TenantFixture::MAC2, 'TYPE', 'SCH');
    $admin->('unset', 'mir2');

    # a tenant define after the host lost its address: the generic line, the reason in the log, no fall back
    $f->{reg}->host_unset($TenantFixture::MAC2, 'IP');
    my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'mirt', 'pw2', JSON::PP->new->encode(TenantFixture::tdef('pw2'))) });
    is($e && $e->kind, 'failed', 'a tenant define: failed, not placed on the provisioning network');
    unlike(msg($e), qr/10\.|sch-00|tch-00/, 'the tenant is told no host or address');
    ok((grep { /no provisioning address, so no address on the storage network/ } @{ $f->{log} }), 'the operator has the reason in the log');
}

#--- an operator's leg with its own portal is untouched
{
    my ($f, $wl) = fresh();
    my $od = TenantFixture::odef('op1', 'mirt', legs => [ { host => 'sch-001', pool => 'lab' }, { host => 'sch-002', iqn => 'iqn.2026-11.hps.lab:sch-002:op1-root', portal => '10.99.0.5' } ]);
    StorageFixture::write_def($f, $od);
    $f->{ce}{calls} = [];
    $wl->run('create', 'op1');
    my ($mc) = grep { $_->[1] eq 'mirror-create' } calls($f);
    like(join(' ', @$mc), qr/--leg iscsi:10\.99\.0\.5:iqn\.2026-11\.hps\.lab:sch-002:op1-root/, 'the portal the operator wrote is used');
    ok(!(grep { $_->[1] eq 'iscsi-export' } calls($f)), 'and nothing is exported for it');
}

done_testing;
