#!/usr/bin/env perl
# Rebuild R1, L3: the base (role word BASE) as a kind of host: hps-onboard assign --type BASE, never a compute host,
# never chosen by placement, drain or a tenant's allocation, capacity lists it apart, and only a machine that is a
# node or infrastructure (one that boots from the network) may be defined on it. And it holds no pool.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Onboard;
use HPS::Placement;
use HPS::Capacity;
use HPS::Workload::Move;
use HPS::Storage;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }

#=== hps-onboard assign --type BASE
{
    local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
    my $base = tempdir(CLEANUP => 1);
    my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
    make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
    $reg->system_set('ACTIVE_CLUSTER', 'lab');
    $reg->os_set('x86_64:nixos:26.05', 'kernel', 'bzImage');
    my $ob = HPS::Onboard->new(registry => $reg, resources => "$base/res");
    my @h = map { sprintf '52:54:00:00:02:%02x', $_ } 1 .. 5;
    $reg->host_set($_, 'STATE', 'HELD') for @h;
    my %starter = (profile => 'STARTER', os => 'x86_64:nixos:26.05');
    my $r = $ob->assign($h[0], { %starter, type => 'BASE' });
    is($r->{state}, 'NETWORK_BOOT', 'assign --type BASE with the stock starter profile: network boot');
    is($reg->host_get('525400000201', 'TYPE'), 'BASE', 'TYPE is BASE');
    is($reg->host_get('525400000201', 'HOST_PROFILE'), 'STARTER', 'with the stock starter');
    ok(!$reg->host_exists('525400000201', 'storage_pool'), 'no pool is recorded or asked for');
    for my $bad ('BASE,TCH', 'TCH,BASE', 'BASE,SCH', 'BASE,BLD', 'BASE,BASE') {
        my $e = err_of(sub { $ob->assign($h[1], { %starter, type => $bad }) });
        is(kind($e), 'usage', "type $bad is refused");
        like(msg($e), qr/BASE is the base host and takes no other role|comma list/, "type $bad: the message says why") or diag msg($e);
        is($reg->host_get($h[1], 'STATE'), 'HELD', "type $bad: nothing was written");
    }
    like(msg(err_of(sub { $ob->assign($h[1], { %starter, type => 'BASE,TCH' }) })), qr/BASE is the base host and takes no other role/, 'BASE with another role: refused with the reason');
    my $e = err_of(sub { $ob->assign($h[1], { %starter, type => 'XYZ' }) });
    like(msg($e), qr/comma list of SCH, TCH, DRH, CNH, BLD, BSL, BASE/, 'the list of words in the usage message has BASE');
    $r = $ob->assign($h[2], { %starter, type => 'TCH' });
    is($reg->host_get('525400000203', 'TYPE'), 'TCH', 'a TCH host is as before');
}

#=== the role in the registry
my ($f, $wl, $sim) = MoveFixture::setup();
my $reg = $f->{reg};
my $BASE = '5254000000f1';
$reg->host_set($BASE, 'STATE', 'NETWORK_BOOT');
$reg->host_set($BASE, 'TYPE', 'BASE');
$reg->host_set($BASE, 'HOSTNAME', 'base-001');
$reg->host_set($BASE, 'ctrl_exec_paired_at', 1000);
$reg->host_set($BASE, 'IP', '192.0.2.99');
$f->{macs}{'base-001'} = $BASE;
$f->{names}{$BASE} = 'base-001';
$MoveFixture::LIMIT{'base-001'} = 200000;
my $TCH = $TenantFixture::MAC3;

ok(HPS::Placement::is_base_host($reg, $BASE), 'is_base_host: TYPE BASE');
ok(!HPS::Placement::is_base_host($reg, $TCH), 'is_base_host: a TCH host is not');
ok(!HPS::Placement::is_base_host($reg, $StorageFixture::MAC), 'is_base_host: an SCH host is not');
ok(!HPS::Placement::is_compute_host($reg, $BASE), 'is_compute_host stays false for BASE');
ok(HPS::Placement::is_compute_host($reg, $TCH), 'and true for a TCH host, as before');
{
    my $odd = '5254000000f2';
    $reg->host_set($odd, 'TYPE', 'BASE,TCH');
    ok(!HPS::Placement::is_compute_host($reg, $odd), 'a TYPE that is both BASE and TCH is no compute host (hps-onboard refuses to make one)');
    ok(HPS::Placement::is_base_host($reg, $odd), 'and is read as a base');
    $reg->host_set($odd, 'TYPE', ' BASE ');
    ok(HPS::Placement::is_base_host($reg, $odd), 'a TYPE with spaces is read as the node reads it');
    $reg->host_set($odd, 'TYPE', 'base');
    ok(!HPS::Placement::is_base_host($reg, $odd), 'the word is upper case; "base" is no role');
}
my ($ok, $why) = HPS::Placement::host_state($wl, 'base-001');
ok(!$ok, 'host_state: a base host is not usable for a new machine of placement') ;
like($why, qr/a base host \(TYPE BASE\)/, 'with the reason');
($ok) = HPS::Placement::host_state($wl, 'tch-001');
ok($ok, 'host_state: a compute host is');

#=== a tenant's allocation never names it
{
    local @ENV{ keys %{ $f->{env} } } = values %{ $f->{env} };
    my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt');
    my ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-tenant-admin', [ 'set', 'bt', @base, '--host', 'base-001', '--single-copy' ]);
    is($rc, 3, '--host a base host: refused (3)');
    like($err, qr/host 'base-001' is a base host \(TYPE BASE\).*no tenant's machine or disk goes there/, 'with the reason');
    ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-tenant-admin', [ 'set', 'bt', @base, '--host', 'ca', '--disk-host', 'sch-001', '--disk-host', 'base-001' ]);
    is($rc, 3, '--disk-host a base host: refused (3)');
    like($err, qr/base-001' is a base host/, 'with the reason');
    ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-tenant-admin', [ 'set', 'bt', @base, '--host', 'ca', '--host', 'base-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002' ]);
    is($rc, 3, '--host among others, a base host: refused (3)');
    ok(!$reg->cluster_exists('lab', 'tenant_allocation_bt'), 'nothing was stored');
    ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-tenant-admin', [ 'set', 'bt', @base, '--host', 'ca', '--disk-host', 'sch-001', '--disk-host', 'sch-002' ]);
    is($rc, 0, 'the same allocation with compute hosts only is accepted') or diag $err;
}

#=== placement never chooses it
{
    my $r = eval { HPS::Placement::assign($wl, tenant => 'acme', name => 'zz', hosts => [ 'base-001', 'ca' ], vms => [ { name => 'zz', mem_mib => 1024 } ], quiet => 1) };
    is($r && $r->{zz}, 'ca', 'a tenant allocation that named it (an older one) is placed on its other host');
    my $e = err_of(sub { HPS::Placement::assign($wl, tenant => 'acme', name => 'zz', hosts => ['base-001'], vms => [ { name => 'zz', mem_mib => 1024 } ], quiet => 1, operator => 1) });
    is(kind($e), 'refused', 'a base host alone is no room');
    like(msg($e), qr/base-001: a base host \(TYPE BASE\)/, 'the operator is told why');
    my $p = HPS::Placement::plan(hosts => [ { name => 'base-001', usable => 0, why => 'a base host' } ], vms => [ { name => 'v', mem_mib => 1 } ]);
    is($p->{ok}, 0, 'plan: an unusable host takes nothing');
}

#=== only a node or infrastructure may be defined on it
sub node_def {
    my (%o) = @_;
    return { name => $o{name} // 'bn', project => 'lab',
        vms => [ { name => $o{vm} // 'bn-vm', memory_mib => $o{mem} // 8192, vcpus => 4, boot => 'network', nets => ['mgmt'], compute_host => 'base-001',
            ($o{disk} ? (disks => [ { name => 'data', host_disk => $o{disk} } ]) : ()) } ] };
}
{
    my $d = TenantFixture::odef('plain', undef);
    $d->{vms}[0]{compute_host} = 'base-001';
    $d->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', iqn => 'iqn.2026-01.lab.x:a', portal => '192.0.2.11' }, { host => 'sch-002', iqn => 'iqn.2026-01.lab.x:a2', portal => '192.0.2.12' } ];
    my $e = err_of(sub { $wl->define('plain', MoveFixture::js($d)) });
    is(kind($e), 'refused', 'define of a disk-boot machine on a base host is refused');
    like(msg($e), qr/VM plain-vm has compute host base-001, a base host \(TYPE BASE\): it runs only machines that are nodes or infrastructure/, 'with the reason');
    ok(!-e $wl->definition_path('plain'), 'nothing was written');
    $e = err_of(sub { $wl->define('plain', MoveFixture::js($d), dry_run => 1) });
    is(kind($e), 'refused', 'the dry run refuses it too');
    my $r = eval { $wl->define('bn', MoveFixture::js(node_def())) };
    ok($r && $r->{written}, 'a machine that boots from the network is accepted') or diag msg($@);
    $r = eval { $wl->define('bs', MoveFixture::js(node_def(name => 'bs', vm => 'bs-vm', disk => 'ata-X_1'))) };
    ok($r && $r->{written}, 'so is one with a whole disk of the host') or diag msg($@);
    # the tenant's define never reaches it
    my $t = TenantFixture::tdef('tn');
    $t->{vms}[0]{compute_host} = 'base-001';
    $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tn', MoveFixture::js($t)) });
    like(msg($e), qr/compute_host is not available to a tenant/, "a tenant's define cannot name a host");
    my $pre = HPS::Workload::Tenant::prepare($wl, 'acme', 'tn2', MoveFixture::js(TenantFixture::tdef('tn2')));
    unlike($pre, qr/base-001/, "and HPS never places a tenant's machine on it");
}
{
    # a stored definition made before the host had the role: create refuses it
    my $d = TenantFixture::odef('old', undef);
    $d->{vms}[0]{compute_host} = 'base-001';
    $d->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', iqn => 'iqn.2026-01.lab.x:b', portal => '192.0.2.11' }, { host => 'sch-002', iqn => 'iqn.2026-01.lab.x:b2', portal => '192.0.2.12' } ];
    StorageFixture::write_def($f, $d);
    my $e = err_of(sub { $wl->plan('create', 'old') });
    is(kind($e), 'refused', 'create of a stored disk-boot machine on a base host is refused');
    like(msg($e), qr/a base host \(TYPE BASE\)/, 'with the reason');
}

#=== move and drain never take a machine to it
{
    my ($f2, $wl2, $sim2) = MoveFixture::setup();
    $f2->{reg}->host_set($BASE, $_, $reg->host_get($BASE, $_)) for qw(STATE TYPE HOSTNAME ctrl_exec_paired_at IP);
    $f2->{macs}{'base-001'} = $BASE;
    $MoveFixture::LIMIT{'base-001'} = 200000;
    MoveFixture::stopped($wl2, 'web');
    my $e = err_of(sub { HPS::Workload::Move::move($wl2, 'web', to => 'base-001') });
    is(kind($e), 'refused', 'move --to a base host is refused');
    like(msg($e), qr/host 'base-001' cannot take a workload: it is a base host \(TYPE BASE\)/, 'with the reason');
}

#=== capacity lists it apart, with what its machines commit
{
    my $rep = HPS::Capacity::report($wl);
    is_deeply([ map { $_->{host} } @{ $rep->{base} } ], ['base-001'], 'capacity: the base host is in the base list');
    ok(!grep({ $_->{host} eq 'base-001' } @{ $rep->{hosts} }), 'and not among the compute hosts');
    my ($row) = @{ $rep->{base} };
    is($row->{mem_mib}{committed}, 17408, 'it shows what its machines commit (two of 8192 MiB and the stored one of 1024)');
    is($row->{mem_mib}{limit}, 200000, 'and what it gives guests');
    is($row->{workloads}, 3, 'and how many workloads');
    is($rep->{total}{mem_mib}{committed}, 0, 'the total is of the compute hosts: the base adds nothing to it');
    my $text = HPS::Capacity::render($rep);
    like($text, qr/Base hosts \(run the machines of the cluster itself, never a tenant's/, 'the text has a section for it');
    like($text, qr/base-001\s+3\s+200000\s+17408/, 'with its row');
}

#=== it holds no pool and is never asked for one
{
    my $st = $f->{mk}->(host => $BASE);
    my $e = err_of(sub { $st->plan('create', disks => ['ata-X_1']) });
    is(kind($e), 'refused', 'a pool-create on a base host is refused');
    like(msg($e), qr/is a base host \(TYPE BASE\): it holds no pool/, 'with the reason');
    $e = err_of(sub { $f->{mk}->(host => $StorageFixture::MAC)->plan('create', disks => ['ata-X_1']) });
    ok(!$e || msg($e) !~ /base host/, 'a storage host is not refused for being a base');
}

done_testing;
