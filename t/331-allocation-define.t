#!/usr/bin/env perl
# The allocation held at define and at set --tenant, and the memory room of the compute
# host (HPS::Capacity, HPS::Workload define). The refusals are tested harder than the
# successes: each figure, exactly at the limit and one over, with the numbers in the text;
# the replaced definition counted out; a net outside the list; a tenant with no allocation;
# an allocation that cannot be read; and that a refused define writes nothing.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Path ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

sub define { my ($wl, $def, %o) = @_; return $wl->define($def->{name}, TenantFixture::js($def), %o) }
sub refusal { my ($wl, $def, %o) = @_; my $r = eval { define($wl, $def, %o); 1 } ? undef : $@; return $r }
sub msg { my ($e) = @_; return $e ? $e->message : '' }
sub stored { my ($wl, $n) = @_; return -e $wl->definition_path($n) ? 1 : 0 }

# a fixture whose tenant has this allocation
sub fresh {
    my (%a) = @_;
    my ($f, $wl) = TenantFixture::setup();
    TenantFixture::alloc($f, 'acme', %a);
    return ($f, $wl);
}

#--- each figure: exactly at the limit is accepted, one over is refused with the numbers
{
    my ($f, $wl) = fresh(workloads => 2, mem_mib => 2048, vcpus => 3, disk_gib => 20);
    define($wl, TenantFixture::odef('a1', 'acme', mem => 1024, vcpus => 1, disk => '10G'));
    my $e = refusal($wl, TenantFixture::odef('a2', 'acme', mem => 1025));
    is($e && $e->kind, 'refused', 'memory one MiB over: refused');
    is(msg($e), 'tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 1024 MiB, requested 1025 MiB; 1024 MiB remain', 'the text names the figure, the limit, the use and the request');
    ok(!stored($wl, 'a2'), 'nothing was written');
    define($wl, TenantFixture::odef('a2', 'acme', mem => 1024));
    ok(stored($wl, 'a2'), 'exactly at the limit: accepted');
    $e = refusal($wl, TenantFixture::odef('a3', 'acme', mem => 256));
    is(msg($e), 'tenant acme: workloads would exceed the allocation: limit 2 workloads, in use 2 workloads, requested 1 workloads; 0 workloads remain', 'the third workload: refused, the count in the text');
    ok(!stored($wl, 'a3'), 'nothing was written');
}
{
    my ($f, $wl) = fresh(vcpus => 3, mem_mib => 8192);
    define($wl, TenantFixture::odef('a1', 'acme', vcpus => 2));
    my $e = refusal($wl, TenantFixture::odef('a2', 'acme', vcpus => 2));
    is(msg($e), 'tenant acme: vcpus would exceed the allocation: limit 3 vcpus, in use 2 vcpus, requested 2 vcpus; 1 vcpus remain', 'vcpus: refused with the numbers');
    define($wl, TenantFixture::odef('a2', 'acme', vcpus => 1));
    ok(stored($wl, 'a2'), 'vcpus: at the limit is accepted');
}
{
    my ($f, $wl) = fresh(disk_gib => 20, mem_mib => 8192);
    define($wl, TenantFixture::odef('a1', 'acme', disk => '10G'));
    my $e = refusal($wl, TenantFixture::odef('a2', 'acme', disk => '11G'));
    is(msg($e), 'tenant acme: disk would exceed the allocation: limit 20 GiB, in use 10 GiB, requested 11 GiB; 10 GiB remain', 'disk: refused with the numbers in GiB');
    define($wl, TenantFixture::odef('a2', 'acme', disk => '10G'));
    ok(stored($wl, 'a2'), 'disk: at the limit is accepted');
}

#--- both legs of a mirror count, as the cluster spends them
{
    my ($f, $wl) = fresh(disk_gib => 30, mem_mib => 8192);
    my @mirror = ({ host => 'sch-001', pool => 'lab' }, { host => 'sch-002', iqn => 'iqn.2026-01.lab.sch-002:x-root', portal => '192.0.2.50' });
    my $e = refusal($wl, TenantFixture::odef('m1', 'acme', disk => '16G', legs => \@mirror));
    is(msg($e), 'tenant acme: disk would exceed the allocation: limit 30 GiB, in use 0 GiB, requested 32 GiB; 30 GiB remain', 'a 16G disk with two legs is 32 GiB');
    define($wl, TenantFixture::odef('m1', 'acme', disk => '15G', legs => \@mirror));
    ok(stored($wl, 'm1'), 'a 15G disk with two legs is 30 GiB: accepted');
    $e = refusal($wl, TenantFixture::odef('m2', 'acme', disk => '1G'));
    is(msg($e), 'tenant acme: disk would exceed the allocation: limit 30 GiB, in use 30 GiB, requested 1 GiB; 0 GiB remain', 'the mirror is counted twice in the use');
    my $u = HPS::Capacity::usage(HPS::Capacity::definitions($wl), 'acme');
    is($u->{disk_mib}, 30 * 1024, 'usage: 30720 MiB');
}

#--- the first figure that does not fit is named; the networks come first
{
    my ($f, $wl) = fresh(workloads => 1, mem_mib => 256, vcpus => 1, disk_gib => 1);
    my $e = refusal($wl, TenantFixture::odef('big', 'acme', mem => 4096, vcpus => 8, disk => '50G', nets => ['db']));
    like(msg($e), qr/network 'db' is not in the allocation \(allowed: mgmt\)/, 'a net outside the list is named before any figure');
    $e = refusal($wl, TenantFixture::odef('big', 'acme', mem => 4096, vcpus => 8, disk => '50G'));
    like(msg($e), qr/^tenant acme: memory would exceed/, 'then memory');
}

#--- a net outside the list
{
    my ($f, $wl) = fresh(nets => ['mgmt']);
    my $e = refusal($wl, TenantFixture::odef('n1', 'acme', nets => ['db']));
    is(msg($e), "tenant acme: network 'db' is not in the allocation (allowed: mgmt)", 'db is not in the list');
    $e = refusal($wl, TenantFixture::odef('n1', 'acme', nets => [ 'mgmt', 'db' ]));
    like(msg($e), qr/network 'db' is not in the allocation/, 'one allowed and one not: refused');
    $e = refusal($wl, TenantFixture::odef('n1', 'acme', nets => [ { net => 'db' } ]));
    like(msg($e), qr/network 'db' is not in the allocation/, 'the object form does not hide it');
    ok(!stored($wl, 'n1'), 'nothing written');
    define($wl, TenantFixture::odef('n1', 'acme', nets => [ 'mgmt', 'mgmt' ]));
    ok(stored($wl, 'n1'), 'a listed net, twice: accepted');
    TenantFixture::alloc($f, 'acme', nets => [ 'mgmt', 'db' ]);
    define($wl, TenantFixture::odef('n2', 'acme', nets => ['db']));
    ok(stored($wl, 'n2'), 'after the operator adds db: accepted');
}

#--- --replace counts the replaced definition out
{
    my ($f, $wl) = fresh(mem_mib => 2048);
    define($wl, TenantFixture::odef('r1', 'acme', mem => 2048));
    my $e = refusal($wl, TenantFixture::odef('r1', 'acme', mem => 2048));
    like(msg($e), qr/already defined/, 'without --replace: the name is taken');
    define($wl, TenantFixture::odef('r1', 'acme', mem => 2048), replace => 1);
    pass('replace with the same size fits: the old one is not counted twice');
    $e = refusal($wl, TenantFixture::odef('r1', 'acme', mem => 2049), replace => 1);
    is(msg($e), 'tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 2048 MiB, requested 1 MiB; 0 MiB remain', 'replace over the limit: the use holds the replaced machine, and what is asked is the 1 MiB more');
    is(decode_json(TenantFixture::slurp($wl->definition_path('r1')))->{vms}[0]{memory_mib}, 2048, 'the refused replace left the old definition');
    my ($f2, $wl2) = fresh(mem_mib => 2048);
    define($wl2, TenantFixture::odef('r1', 'acme', mem => 1024));
    define($wl2, TenantFixture::odef('r2', 'acme', mem => 1024));
    $e = refusal($wl2, TenantFixture::odef('r1', 'acme', mem => 1025), replace => 1);
    is(msg($e), 'tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 2048 MiB, requested 1 MiB; 0 MiB remain', 'the other workload counts in the use, and the request is the 1 MiB more');
    define($wl2, TenantFixture::odef('r1', 'acme', mem => 1024), replace => 1);
    pass('and the replace that fits goes through');
    define($wl2, TenantFixture::odef('r1', 'acme', mem => 256), replace => 1);
    define($wl2, TenantFixture::odef('r3', 'acme', mem => 768));
    ok(stored($wl2, 'r3'), 'a smaller replace frees what it gave back');
    # replace that moves the workload out of the tenant: it no longer counts
    define($wl2, TenantFixture::odef('r1', 'beta', mem => 256), replace => 1);
    my $u = HPS::Capacity::usage(HPS::Capacity::definitions($wl2), 'acme');
    is($u->{workloads}, 2, 'a workload given another tenant by replace is no longer acme\'s');
}

#--- dry run holds too, and writes nothing
{
    my ($f, $wl) = fresh(mem_mib => 1024);
    my $e = refusal($wl, TenantFixture::odef('d1', 'acme', mem => 2048), dry_run => 1);
    like(msg($e), qr/memory would exceed/, 'dry run: refused');
    my $r = define($wl, TenantFixture::odef('d1', 'acme', mem => 1024), dry_run => 1);
    ok($r->{dry_run} && !$r->{written}, 'dry run that fits: nothing written');
    ok(!stored($wl, 'd1'), 'no file');
}

#--- no allocation: an operator's define is allowed, with a note; no tenant: nothing is held
{
    my ($f, $wl) = TenantFixture::setup();
    my $r = define($wl, TenantFixture::odef('free', 'nobody', mem => 8192, vcpus => 32, disk => '2T'));
    ok($r->{written}, 'a tenant with no allocation: the operator\'s define is written');
    ok((grep { /tenant nobody has no allocation: nothing is held/ } @{ $r->{notes} }), 'with a note');
    $r = define($wl, TenantFixture::odef('none', undef, mem => 8192));
    ok($r->{written}, 'a workload with no tenant: written');
    ok(!$r->{notes} || !grep({ /allocation/ } @{ $r->{notes} }), 'no allocation note for it');
    # a tenant that has an allocation is held even for the operator
    TenantFixture::alloc($f, 'held', mem_mib => 1024);
    my $e = refusal($wl, TenantFixture::odef('h1', 'held', mem => 2048));
    like(msg($e), qr/memory would exceed/, 'an allocation holds the operator\'s define too');
    # as the tenant: required
    $e = eval { $wl->define('t1', TenantFixture::js(TenantFixture::odef('t1', 'nobody')), as_tenant => 'nobody'); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'through the credential: no allocation, no define');
    like(msg($e), qr/tenant nobody has no allocation/, 'with the reason');
    ok(!stored($wl, 't1'), 'nothing written');
    $e = eval { $wl->define('t2', TenantFixture::js(TenantFixture::odef('t2', 'held', mem => 256)), as_tenant => 'other'); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'through the credential: a definition of another tenant');
    $e = eval { $wl->define('t3', TenantFixture::js(TenantFixture::odef('t3', undef, mem => 256)), as_tenant => 'held'); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'through the credential: a definition with no tenant');
    ok(!stored($wl, 't2') && !stored($wl, 't3'), 'nothing written');
}

#--- an allocation that is stored and not well formed holds everything of that tenant
{
    my ($f, $wl) = TenantFixture::setup();
    $f->{reg}->cluster_set('lab', 'tenant_allocation_odd', { mem_mib => -1, vcpus => 4, disk_gib => 10, workloads => 1, nets => ['mgmt'] });
    my $e = refusal($wl, TenantFixture::odef('o1', 'odd'));
    like(msg($e), qr/the allocation of tenant odd is not readable/, 'a tenant label with an unreadable allocation: refused');
    ok(!stored($wl, 'o1'), 'nothing written');
    my $r = define($wl, TenantFixture::odef('o2', undef));
    ok($r->{written}, 'a workload with no tenant is not held by it');
    StorageFixture::write_def($f, TenantFixture::odef('o3', undef));
    $e = eval { $wl->set_tenant('o3', 'odd'); 1 } ? undef : $@;
    like(msg($e), qr/not readable/, 'set --tenant into it: refused');
}

#--- a stored definition that cannot be counted holds the tenant's defines (fail closed)
{
    my ($f, $wl) = fresh();
    File::Path::make_path($wl->{registry}->workload_dir('lab'));
    open(my $h, '>', $wl->definition_path('broken')) or die;
    print {$h} '{ not json';
    close $h;
    my $e = refusal($wl, TenantFixture::odef('c1', 'acme'));
    like(msg($e), qr/workload broken: its definition is not JSON/, 'a definition that is not JSON: the define of a tenant is refused, not counted as zero');
    ok(!stored($wl, 'c1'), 'nothing written');
    my $r = define($wl, TenantFixture::odef('c2', undef));
    ok($r->{written}, 'a define with no tenant is not held');
    unlink $wl->definition_path('broken');
    open($h, '>', $wl->definition_path('broken2')) or die;
    print {$h} JSON::PP->new->encode({ name => 'broken2', project => 'lab', vms => [ { name => 'x', memory_mib => 'lots', vcpus => 1, disks => [], nets => ['mgmt'] } ] });
    close $h;
    $e = refusal($wl, TenantFixture::odef('c1', 'acme'));
    like(msg($e), qr/cannot be counted \(VM x: memory_mib is not a whole number\)/, 'a size that is not a size: refused');
}

#--- set --tenant into a tenant's allocation
{
    my ($f, $wl) = fresh(mem_mib => 2048, workloads => 2);
    define($wl, TenantFixture::odef('own', 'acme', mem => 1024));
    StorageFixture::write_def($f, TenantFixture::odef('big', undef, mem => 2048));
    $wl->run('create', 'big');
    my $e = eval { $wl->set_tenant('big', 'acme'); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'set --tenant into a full allocation: refused');
    is(msg($e), 'tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 1024 MiB, requested 2048 MiB; 1024 MiB remain', 'with the numbers');
    ok(!defined HPS::Workload::tenant_of(DrainFixture::rec($f, 'big')), 'the record is unchanged');
    ok(!exists decode_json(TenantFixture::slurp($wl->definition_path('big')))->{tenant}, 'the definition is unchanged');
    $e = eval { $wl->set_tenant('big', 'acme', dry_run => 1); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'a dry run is refused too');
    StorageFixture::write_def($f, TenantFixture::odef('small', undef, mem => 1024));
    my $r = $wl->set_tenant('small', 'acme');
    is($r->{tenant}, 'acme', 'one that fits: moved in');
    $e = eval { $wl->set_tenant('big', 'acme'); 1 } ? undef : $@;
    like(msg($e), qr/would exceed the allocation/, 'now both fit no more');
    # a third workload: the count
    StorageFixture::write_def($f, TenantFixture::odef('tiny', undef, mem => 256));
    $e = eval { $wl->set_tenant('tiny', 'acme'); 1 } ? undef : $@;
    like(msg($e), qr/^tenant acme: workloads would exceed the allocation: limit 2 workloads, in use 2 workloads, requested 1 workloads; 0 workloads remain/, 'the workload count holds at set --tenant');
    # moving a workload that is already the tenant's is not counted twice
    $r = $wl->set_tenant('own', 'acme');
    is($r->{tenant}, 'acme', 'a workload already of the tenant: no check against itself');
    # removing the label and giving it another tenant are never held by the old one
    $r = $wl->set_tenant('own', undef);
    ok(!defined $r->{tenant}, 'the label removed');
    $wl->set_tenant('small', undef);
    $r = $wl->set_tenant('big', 'acme');
    is($r->{tenant}, 'acme', 'after the room is made: moved in');
    # into a tenant with no allocation: allowed, noted
    $r = $wl->set_tenant('tiny', 'nobody');
    is($r->{tenant}, 'nobody', 'a tenant with no allocation: allowed');
    like(join('', @{ $r->{notes} }), qr/tenant nobody has no allocation/, 'with a note');
    # a net outside the list
    StorageFixture::write_def($f, TenantFixture::odef('wide', undef, mem => 256, nets => ['db']));
    $e = eval { $wl->set_tenant('wide', 'acme'); 1 } ? undef : $@;
    like(msg($e), qr/network 'db' is not in the allocation/, 'a workload on a net outside the list is not taken in');
    # no stored definition and an allocation: refused
    $f->{reg}->cluster_set('lab', 'workload_ghost', { state => 'created', vms => {}, tenant => 'beta', class => 3 });
    TenantFixture::alloc($f, 'gamma');
    $e = eval { $wl->set_tenant('ghost', 'gamma'); 1 } ? undef : $@;
    like(msg($e), qr/no stored definition to count/, 'a record with no definition cannot be counted: refused');
}

#--- the memory room of the compute host
{
    my ($f, $wl) = TenantFixture::setup();
    my $probe = sub { ({ mem_mib => 4096, cpus => 4 }, undef) };
    my $w = $f->{wl}->(limits_probe => $probe);
    define($w, TenantFixture::odef('r1', undef, mem => 3000));
    pass('3000 MiB fits a host that gives 4096');
    my $e = refusal($w, TenantFixture::odef('r2', undef, mem => 1097));
    is($e && $e->kind, 'refused', 'one MiB too many: refused');
    is(msg($e), 'compute host sch-001: memory 3000 MiB committed and 1097 MiB requested exceed the 4096 MiB it gives guests', 'the text names the host and the figures');
    ok(!stored($w, 'r2'), 'nothing written');
    define($w, TenantFixture::odef('r2', undef, mem => 1096));
    ok(stored($w, 'r2'), 'exactly at the limit: accepted');
    define($w, TenantFixture::odef('r1', undef, mem => 3000), replace => 1);
    pass('replace counts the old definition out');
    $e = refusal($w, TenantFixture::odef('r1', undef, mem => 3001), replace => 1);
    like(msg($e), qr/memory 4096 MiB committed and 1 MiB requested exceed/, 'replace over the room: refused, the host holds the machine and the request is the 1 MiB more');
    # a limit that cannot be read: an operator's define goes ahead; a tenant's note says so
    my $dead = $f->{wl}->(limits_probe => sub { (undef, 'the node did not answer') });
    my $r = define($dead, TenantFixture::odef('r5', undef, mem => 8192));
    ok($r->{written}, 'a limit that cannot be read: the operator\'s define is written');
    ok(!$r->{notes} || !grep({ /room/ } @{ $r->{notes} }), 'with no note for a workload that has no tenant');
    $r = define($dead, TenantFixture::odef('r6', 'nobody', mem => 8192));
    ok((grep { /memory room of the cluster not checked: the node did not answer/ } @{ $r->{notes} }), 'a tenant label: the note says the room was not checked');
    # strict: the credential's own define
    TenantFixture::alloc($f, 'acme', mem_mib => 16384);
    $e = eval { $dead->define('t1', TenantFixture::js(TenantFixture::odef('t1', 'acme', mem => 256)), as_tenant => 'acme'); 1 } ? undef : $@;
    is($e && $e->kind, 'failed', 'through the credential: a room that cannot be read is a failure, not a pass');
    is(msg($e), 'the cluster\'s room could not be checked; nothing was defined', 'with a text that says nothing of the cluster');
    ok(!stored($dead, 't1'), 'nothing written');
    $e = eval { $w->define('t2', TenantFixture::js(TenantFixture::odef('t2', 'acme', mem => 2000)), as_tenant => 'acme'); 1 } ? undef : $@;
    is($e && $e->kind, 'refused', 'through the credential: no room');
    is(msg($e), 'the cluster has no room for this workload; the HPS operator has the detail', 'the text names no host and no figure');
    ok(grep({ /define t2: compute host sch-001: memory \d+ MiB committed and 2000 MiB requested/ } @{ $f->{log} }), 'the operator has the detail in the log');
    # a compute host the registry does not know
    my $odd = TenantFixture::odef('r7', undef, mem => 256);
    $odd->{vms}[0]{disks}[0]{legs} = [ { host => 'ghost-host', pool => 'lab' } ];
    $r = eval { define($w, $odd) };
    ok($r && $r->{written}, 'an operator define for a host that is not known: not blocked by the room check');
}

done_testing;
