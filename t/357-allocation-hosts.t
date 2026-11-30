#!/usr/bin/env perl
# An allocation that names several compute hosts (docs/TENANTS.md, "The allocation"): HPS::Allocation and
# bin/hps-tenant-admin set, show and list, hps-workload capacity, the scalar host stored before, and the rules
# of several hosts: distinct, every copy on a storage host that is none of them, no single copy alone, and the
# placement and storage-network checks for every compute host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Capacity;
use HPS::Workload::Tenant;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $reg = $f->{reg};
TenantFixture::add_compute($f, 'sch-003', 'sch-004');

sub admin { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) }
my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt');
my @mirror = ('--disk-host', 'sch-001', '--disk-host', 'sch-002');
sub rec { return $reg->cluster_get_json('lab', "tenant_allocation_$_[0]") }
sub bad { my ($in) = @_; my $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], %$in }); 1 } ? undef : $@; return $e ? $e->message : undef }

#--- the module
{
    my $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], hosts => [ 'b', 'a' ], disk_hosts => [ 'x', 'y' ] });
    is_deeply($a->{hosts}, [ 'b', 'a' ], 'hosts are kept in the order given');
    ok(!exists $a->{host}, 'and there is no scalar host');
    $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'sch-001', single_copy => 1 });
    is_deeply($a->{hosts}, ['sch-001'], 'a scalar host is read as a list of one');
    is_deeply($a->{disk_hosts}, ['sch-001'], 'and single copy alone is the compute host, as before');
    is_deeply([ HPS::Allocation::hosts({ host => 'h1' }) ], ['h1'], 'hosts(): the older scalar');
    is_deeply([ HPS::Allocation::hosts({ hosts => [ 'h1', 'h2' ] }) ], [ 'h1', 'h2' ], 'hosts(): the list');
    is_deeply([ HPS::Allocation::hosts({}) ], [], 'hosts(): none');
    is(scalar(my @n = HPS::Allocation::hosts({ hosts => [ 'a', 'b', 'c' ] })), 3, 'hosts() counts in scalar context');
    is(scalar(HPS::Allocation::hosts({ hosts => [ 'a', 'b', 'c' ] })), 3, 'hosts() in scalar context is the count');
    my %case = (
        'host and hosts'               => [ { host => 'a', hosts => ['b'] }, qr/host or as hosts, not both/ ],
        'hosts that is not a list'     => [ { hosts => 'a' }, qr/hosts is a list of one to 16/ ],
        'an empty list'                => [ { hosts => [] }, qr/hosts is a list of one to 16/ ],
        'seventeen hosts'              => [ { hosts => [ map {"h$_"} 1 .. 17 ] }, qr/one to 16/ ],
        'the same host twice'          => [ { hosts => [ 'a', 'b', 'a' ] }, qr/the compute host 'a' is given twice/ ],
        'a malformed host in a list'   => [ { hosts => [ 'a', 'b c' ] }, qr/compute host must be a host name or MAC/ ],
        'a list in a list'             => [ { hosts => [ [ 'a' ] ] }, qr/compute host must be a host name or MAC/ ],
        'a disk host that computes'    => [ { hosts => [ 'a', 'b' ], disk_hosts => [ 'b', 'x' ] }, qr/the disk host 'b' is also a compute host/ ],
        'single copy alone, several'   => [ { hosts => [ 'a', 'b' ], single_copy => 1 }, qr/single copy alone means one copy on the compute host, and the allocation has several compute hosts/ ],
    );
    for my $w (sort keys %case) {
        like(bad($case{$w}[0]), $case{$w}[1], "refused: $w");
    }
    is(bad({ hosts => ['a'], single_copy => 1 }), undef, 'a list of one with single copy alone: as before');
    is(bad({ hosts => [ 'a', 'b' ], disk_hosts => ['x'], single_copy => 1 }), undef, 'several hosts, one remote disk host, single copy: the module accepts (the registry check decides)');
}

#--- set with several hosts
{
    my ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    is($rc, 0, 'set with two --host exits 0') or diag $err;
    like($out, qr/^set ok: allocation of tenant multi set$/m, 'says so');
    like($out, qr/^  hosts      sch-003, sch-004  \(HPS chooses among them at each define\)$/m, 'show lists the hosts and says who chooses');
    like($out, qr/^  disks\s+mirrored: copies on sch-001 and sch-002$/m, 'and the copies');
    is_deeply(rec('multi')->{hosts}, [ 'sch-003', 'sch-004' ], 'the stored allocation holds the list');
    ok(!exists rec('multi')->{host}, 'no scalar host is stored');
    ($rc, $out) = admin('show', 'multi', '--json');
    my $j = decode_json($out);
    is_deeply($j->{allocation}{hosts}, [ 'sch-003', 'sch-004' ], 'show --json: the hosts');
    is_deeply([ map { $_->{host} } @{ $j->{copies} } ], [ 'sch-001', 'sch-002' ], 'the operator view of the copies');
    unlike(join(' ', map { $_->{via} } @{ $j->{copies} }), qr/\blocal\b/, 'no copy is local');
    ($rc, $out) = admin('list');
    like($out, qr/^  hosts      sch-003, sch-004/m, 'list: the hosts');
    ($rc, $out) = admin('list', '--json');
    is_deeply((grep { $_->{tenant} eq 'multi' } @{ decode_json($out)->{allocations} })[0]{allocation}{hosts}, [ 'sch-003', 'sch-004' ], 'list --json: the hosts');
    # a set with one --host is a list of one, shown as host
    ($rc, $out) = admin('set', 'multi', @base, '--host', 'sch-003', @mirror);
    is($rc, 0, 'set with one --host: as before') or diag $err;
    like($out, qr/^  host       sch-003$/m, 'shown as host');
    is_deeply(rec('multi')->{hosts}, ['sch-003'], 'stored as a list of one');
    ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    is($rc, 0, 'and back to two') or diag $err;
    admin('set', 'multi', @base, '--host', 'sch-004', '--host', 'sch-003', @mirror);
    is_deeply(rec('multi')->{hosts}, [ 'sch-004', 'sch-003' ], 'the order given is kept');
}

#--- the scalar host stored before: read, not rewritten
{
    $reg->cluster_set('lab', 'tenant_allocation_older', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001', single_copy => 1, disk_hosts => ['sch-001'] });
    my $a = HPS::Allocation::get($reg, 'lab', 'older');
    is_deeply($a->{hosts}, ['sch-001'], 'get reads a stored scalar host as hosts => [host]');
    my $before = TenantFixture::slurp("$f->{base}/clusters/lab/cluster.db/tenant_allocation_older.json");
    my ($rc, $out) = admin('show', 'older');
    is($rc, 0, 'show reads it');
    like($out, qr/^  host       sch-001$/m, 'as host');
    admin('list');
    admin('show', 'older', '--json');
    is(TenantFixture::slurp("$f->{base}/clusters/lab/cluster.db/tenant_allocation_older.json"), $before, 'reading never rewrites it');
    is(rec('older')->{host}, 'sch-001', 'it still holds the scalar');
    my $r = HPS::Capacity::report($f->{wl}->(limits_probe => sub { ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { (102400, undef) }));
    my ($t) = grep { $_->{tenant} eq 'older' } @{ $r->{tenants} };
    is_deeply([ HPS::Allocation::hosts($t->{allocation}) ], ['sch-001'], 'the capacity report reads it too');
    admin('unset', 'older');
}

#--- the rules of several hosts
{
    my %case = (
        'a compute host that is a disk host'        => [ [ '--host', 'sch-001', '--host', 'sch-003', @mirror ], qr/the disk host 'sch-001' is also a compute host: with several compute hosts every copy is on a storage host that is none of them/ ],
        'the same compute host by name and by MAC'  => [ [ '--host', 'sch-003', '--host', $f->{macs}{'sch-003'}, @mirror ], qr/the compute hosts '\S+' and another are the same host/ ],
        'a disk host that is a compute host by MAC' => [ [ '--host', 'sch-003', '--host', $TenantFixture::MAC2, '--disk-host', 'sch-001', '--disk-host', 'sch-002' ], qr/the disk host 'sch-002' is also a compute host/ ],
        'a compute host twice'                      => [ [ '--host', 'sch-003', '--host', 'sch-003', @mirror ], qr/the compute host 'sch-003' is given twice/ ],
        '--single-copy alone'                       => [ [ '--host', 'sch-003', '--host', 'sch-004', '--single-copy' ], qr/^hps-tenant-admin: single copy alone means one copy on the compute host, and the allocation has several compute hosts: name a storage host as the disk host, or give one compute host$/ ],
        'a compute host not in the registry'        => [ [ '--host', 'sch-003', '--host', 'no-such-host', @mirror ], qr/host 'no-such-host' is not a host in the registry/ ],
        'a single remote copy'                      => [ [ '--host', 'sch-003', '--host', 'sch-004', '--disk-host', 'sch-001', '--single-copy' ], qr/a single copy cannot be a remote leg/ ],
        'a malformed host'                          => [ [ '--host', 'sch-003', '--host', 'a b', @mirror ], qr/compute host must be a host name or MAC/ ],
        'disk hosts and no compute host'            => [ [ @mirror ], qr/need the compute host/ ],
    );
    admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    my $stored = TenantFixture::slurp("$f->{base}/clusters/lab/cluster.db/tenant_allocation_multi.json");
    for my $w (sort keys %case) {
        my ($rc, $out, $err) = admin('set', 'multi', @base, @{ $case{$w}[0] });
        is($rc, 3, "set with $w: refused (3)") or diag $err;
        like($err, $case{$w}[1], "set with $w: says why");
        is($out, '', "set with $w: nothing on stdout");
    }
    is(TenantFixture::slurp("$f->{base}/clusters/lab/cluster.db/tenant_allocation_multi.json"), $stored, 'no refusal changed the stored allocation');
    # a compute host that is thin is fine: its copies are all remote
    my ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'tch-001', '--host', 'sch-003', @mirror);
    is($rc, 0, 'a thin compute host among several is fine: every copy is remote') or diag $err;
    # a disk host with no pool recorded still cannot hold a copy
    $reg->host_unset($TenantFixture::MAC2, 'storage_pool');
    ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    is($rc, 3, 'a disk host with no pool: refused with several compute hosts too');
    like($err, qr/has no storage pool recorded/, 'with the reason');
    $reg->host_set($TenantFixture::MAC2, 'storage_pool', 'lab');
}

#--- every compute host must reach the storage network
{
    my %ip = ($StorageFixture::MAC => '10.15.0.10', $TenantFixture::MAC2 => '10.15.0.11', $f->{macs}{'sch-003'} => '10.15.0.13');
    for my $m (keys %ip) {
        $reg->host_set($m, 'IP', $ip{$m});
        $reg->host_set($m, 'NETMASK', '255.255.255.0');
    }
    $reg->cluster_set('lab', 'network_storage_vlan200_subnet', '10.153.0.0/24');
    $reg->cluster_set('lab', 'network_storage_vlan200_gateway', '10.153.0.1');
    my ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    is($rc, 3, 'a compute host with no address on the storage network: refused') or diag $out;
    like($err, qr/the compute host 'sch-004' has no provisioning address, so no address on the storage network \(VLAN 200\)/, 'naming that compute host');
    $reg->host_set($f->{macs}{'sch-004'}, 'IP', '10.15.0.14');
    $reg->host_set($f->{macs}{'sch-004'}, 'NETMASK', '255.255.255.0');
    ($rc, $out, $err) = admin('set', 'multi', @base, '--host', 'sch-003', '--host', 'sch-004', @mirror);
    is($rc, 0, 'with an address on each: accepted') or diag $err;
    my ($p, $why) = HPS::Workload::Tenant::storage_portals($wl, HPS::Allocation::get($reg, 'lab', 'multi'));
    is_deeply($p, { 'sch-001' => '10.153.0.10', 'sch-002' => '10.153.0.11' }, 'the portals are the disk hosts\' (the compute hosts log in to them)') or diag $why;
    $reg->cluster_unset('lab', 'network_storage_vlan200_subnet');
    $reg->cluster_unset('lab', 'network_storage_vlan200_gateway');
}

#--- hps-workload capacity shows the list
{
    my $cap = $f->{wl}->(limits_probe => sub { ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { (102400, undef) });
    TenantFixture::alloc($f, 'capt', hosts => [ 'sch-003', 'sch-004' ], disk_hosts => [ 'sch-001', 'sch-002' ]);
    TenantFixture::alloc($f, 'cap1', host => 'sch-001');
    my $text = HPS::Capacity::render(HPS::Capacity::report($cap));
    like($text, qr/\bHOST\s+DISKS\b/, 'the tenants table keeps its HOST column, which lists them');
    like($text, qr/^  capt\s.*\bsch-003,sch-004\b/m, 'capacity: several hosts as a list');
    like($text, qr/^  cap1\s.*\bsch-001\b/m, 'capacity: one host as before');
    my ($t) = grep { $_->{tenant} eq 'capt' } @{ HPS::Capacity::report($cap)->{tenants} };
    is_deeply($t->{allocation}{hosts}, [ 'sch-003', 'sch-004' ], 'capacity --json: the allocation holds the list');
}

done_testing;
