#!/usr/bin/env perl
# D3 (IPS-65): define --replace of a machine that exists asks the allocation and the hosts for the DIFFERENCE between the new definition
# and the stored one, never the whole machine again on top of a use that holds it already. A disk costs its size times its copies, kept or
# not. Every figure of an allocation is checked the same way: disk, memory, vCPUs, workloads. So are the operator's room check and the
# message: it names the use (the machine counted in it) and the true request.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };

# acme's allocation: exactly what the machine 'web' holds (mirrored 10G root: 20 GiB; 1024 MiB; 1 vCPU; one workload), or more by the figures given
sub fit {
    my ($f, %o) = @_;
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ],
        mem_mib => 1024, vcpus => 1, disk_gib => 20, workloads => 1, nets => ['mgmt'], %o);
}
sub fresh { my ($f, $wl, $sim) = EditFixture::setup(); EditFixture::running($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
sub grow_disks { my (@d) = @_; return sub { my $legs = $_[0]{vms}[0]{disks}[0]{legs}; push @{ $_[0]{vms}[0]{disks} }, map { +{ name => $_->[0], size => $_->[1], legs => $legs } } @d } }
sub tenant_edit { my ($wl, $mut, %a) = @_; return MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', $mut, as_tenant => 'acme', dry_run => 1, %a) }) }
sub exceeds { my ($e) = @_; return MoveFixture::msg($e) =~ /exceed the allocation/ ? 1 : 0 }

# an unchanged definition replaced on an allocation with no room left at all is accepted: nothing more is asked
{
    my ($f, $wl) = fresh();
    fit($f);
    my $e = tenant_edit($wl, sub { });
    ok(!$e, 'unchanged, allocation exactly full: accepted') or diag MoveFixture::msg($e);
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { }, as_tenant => 'acme') });
    ok(!$e, 'unchanged, not a dry run: accepted') or diag MoveFixture::msg($e);
    fit($f, disk_gib => 10, mem_mib => 512, vcpus => 1);
    $e = tenant_edit($wl, sub { });
    ok(!exceeds($e), 'an allocation already below its use (lowered afterwards): an unchanged definition asks nothing and is not refused for it');
}

# a new disk asks exactly its own cost: size times the copies
{
    my ($f, $wl) = fresh();
    fit($f, disk_gib => 30);
    my $e = tenant_edit($wl, grow_disks([ data => '5G' ]));
    ok(!exceeds($e), '5G mirrored is 10 GiB: 20 in use and 10 asked fit in 30') or diag MoveFixture::msg($e);
    fit($f, disk_gib => 29);
    $e = tenant_edit($wl, grow_disks([ data => '5G' ]));
    is(MoveFixture::kind($e), 'refused', 'one GiB short: refused');
    is(MoveFixture::msg($e), 'tenant acme: disk would exceed the allocation: limit 29 GiB, in use 20 GiB, requested 10 GiB; 9 GiB remain',
        'the in use holds the machine once and the request is the new disk alone');
    fit($f, disk_gib => 40);
    $e = tenant_edit($wl, grow_disks([ data => '5G' ], [ more => '5G' ]));
    ok(!exceeds($e), 'two new disks: 20 in use and 20 asked fit in 40') or diag MoveFixture::msg($e);
    $e = tenant_edit($wl, grow_disks([ data => '5G' ], [ more => '6G' ]));
    is(MoveFixture::msg($e), 'tenant acme: disk would exceed the allocation: limit 40 GiB, in use 20 GiB, requested 22 GiB; 20 GiB remain', 'the request is the sum of the new disks, each size times copies');
}

# a kept disk is counted as any other: its size times its copies
{
    my ($f, $wl) = fresh();
    fit($f, disk_gib => 29);
    my $e = tenant_edit($wl, sub { my $legs = $_[0]{vms}[0]{disks}[0]{legs}; push @{ $_[0]{vms}[0]{disks} }, { name => 'data', size => '5G', keep => JSON::PP::true, legs => $legs } });
    like(MoveFixture::msg($e), qr/limit 29 GiB, in use 20 GiB, requested 10 GiB; 9 GiB remain\z/, 'a new kept disk of 5G on two copies asks 10 GiB');
}

# every figure of the allocation is the difference, not the whole machine again
{
    my ($f, $wl) = fresh();
    fit($f);
    my $e = tenant_edit($wl, sub { $_[0]{vms}[0]{memory_mib} = 1536 });
    is(MoveFixture::msg($e), 'tenant acme: memory would exceed the allocation: limit 1024 MiB, in use 1024 MiB, requested 512 MiB; 0 MiB remain', 'memory: the 512 MiB more, in a use that holds the 1024');
    fit($f, mem_mib => 1536);
    $e = tenant_edit($wl, sub { $_[0]{vms}[0]{memory_mib} = 1536 });
    ok(!exceeds($e), 'memory raised to exactly the allocation: accepted') or diag MoveFixture::msg($e);
    fit($f);
    $e = tenant_edit($wl, sub { $_[0]{vms}[0]{vcpus} = 3 });
    is(MoveFixture::msg($e), 'tenant acme: vcpus would exceed the allocation: limit 1 vcpus, in use 1 vcpus, requested 2 vcpus; 0 vcpus remain', 'vCPUs: the 2 more');
    fit($f, vcpus => 3);
    $e = tenant_edit($wl, sub { $_[0]{vms}[0]{vcpus} = 3 });
    ok(!exceeds($e), 'vCPUs raised to exactly the allocation: accepted') or diag MoveFixture::msg($e);
    fit($f);
    $e = tenant_edit($wl, sub { $_[0]{vms}[0]{memory_mib} = 512 });
    ok(!exceeds($e), 'an edit that gives memory back is accepted');
}

# the count of workloads: the machine is one workload that exists, and an edit of it is not another
{
    my ($f, $wl) = fresh();
    fit($f, workloads => 1);
    my $e = tenant_edit($wl, sub { $_[0]{project} = 'other' });
    ok(!exceeds($e), 'one workload allowed, one stored: replacing it asks for no second') or diag MoveFixture::msg($e);
    $e = MoveFixture::err_of(sub { MoveFixture::tdefine($wl, 'second') });
    is(MoveFixture::msg($e), 'tenant acme: workloads would exceed the allocation: limit 1 workloads, in use 1 workloads, requested 1 workloads; 0 workloads remain', 'a second workload is still asked for whole');
}

# a disk grown by grow-disk counts at its grown size on both sides: a definition that still says the size it was made at asks nothing
{
    my ($f, $wl) = fresh();
    $f->{reg}->cluster_set('lab', 'workload_web', do { my $r = MoveFixture::rec_of($f, 'web'); $r->{vms}{'web-vm'}{disks}{root}{grown_to} = '15G'; $r });
    fit($f, disk_gib => 30);
    my $e = tenant_edit($wl, sub { });
    ok(!exceeds($e), 'the grown disk (15G, 30 GiB on two copies) in a 30 GiB allocation: the unchanged definition asks nothing') or diag MoveFixture::msg($e);
    $e = tenant_edit($wl, grow_disks([ data => '1G' ]));
    is(MoveFixture::msg($e), 'tenant acme: disk would exceed the allocation: limit 30 GiB, in use 30 GiB, requested 2 GiB; 0 GiB remain', 'a new disk beside it asks its own 2 GiB, in a use that holds the grown 30');
}

# the operator's guard of the compute host's memory: the same difference, said so
{
    my ($f, $wl) = fresh();
    my $host = MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host};
    $MoveFixture::LIMIT{$host} = 1024;
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { }, dry_run => 1) });
    ok(!$e, 'the host holds exactly the machine: an unchanged definition asks nothing of it') or diag MoveFixture::msg($e);
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_mib} = 1536 }, dry_run => 1) });
    like(MoveFixture::msg($e), qr/compute host \S+: memory 1024 MiB committed and 512 MiB requested exceed the 1024 MiB it gives guests/, 'the host: what it holds with the machine, and the 512 MiB more');
    $MoveFixture::LIMIT{$host} = 1536;
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_mib} = 1536 }, dry_run => 1) });
    ok(!$e, 'the host with room for exactly the 512 MiB more: accepted') or diag MoveFixture::msg($e);
}

done_testing;
