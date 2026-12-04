#!/usr/bin/env perl
# IPS-50: ONE meaning of what a machine counts while a NEXT START edit of memory or CPUs is stored and the machine still runs the old figures: the
# figures it has now (the recorded vm-define). `hps-workload capacity` (HPS::Capacity::report), `hps-tenant-admin show` (usage) and the host's room
# read the same figure; the edit itself is checked against the allocation at its stored figure when it is stored (a figure the tenant could never
# start is refused); a stopped machine counts at its definition (the edit redefines it).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;
use HPS::Capacity;
use MigrateFixture;
use HPS::Workload::Migrate;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }
sub machine {
    my %o = @_;
    my ($f, $wl, $sim) = EditFixture::setup();
    my $d = TenantFixture::tdef('web', mem => 1024, vcpus => 2);
    $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', $js->encode($d)), as_tenant => 'acme');
    $wl->run('create', 'web');
    $wl->run('start', 'web') unless $o{stopped};
    return ($f, $wl, $sim);
}
sub edit { my ($wl, $set, %a) = @_; return EditFixture::edit($wl, 'web', sub { $set->($_[0]{vms}[0]) }, %a) }
sub used { my ($wl) = @_; my $defs = HPS::Capacity::definitions($wl); return HPS::Capacity::usage($defs, 'acme') }
sub reported { my ($wl) = @_; my ($t) = grep { $_->{tenant} eq 'acme' } @{ HPS::Capacity::report($wl)->{tenants} }; return $t->{used} }
sub host_mem { my ($wl) = @_; my $r = HPS::Capacity::report($wl); return join ',', map { "$_->{host}=$_->{mem_mib}{committed}/$_->{vcpus}{committed}" } @{ $r->{hosts} } }

# a running machine, a stored NEXT START raise (memory 1024 -> 8192, vcpus 2 -> 6; no maximum, so nothing is applied): it counts at 1024 and 2
{
    my ($f, $wl, $sim) = machine();
    my $before_host = host_mem($wl);
    is(used($wl)->{mem_mib}, 1024, 'running: the tenant counts 1024');
    my $r = edit($wl, sub { $_[0]{memory_mib} = 8192; $_[0]{vcpus} = 6 });
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{memory_mib}, 8192, 'the definition holds the stored figure');
    is(used($wl)->{mem_mib}, 1024, 'usage (hps-tenant-admin show) counts the figure the machine has now');
    is(used($wl)->{vcpus}, 2, 'and its CPUs');
    is(reported($wl)->{mem_mib}, 1024, 'capacity counts the same memory');
    is(reported($wl)->{vcpus}, 2, 'and the same CPUs');
    is(host_mem($wl), $before_host, 'the host row counts the same as before the edit');
    # and the node's COMMITTED (the record's figures) agrees
    require HPS::Workload::List;
    my $c = HPS::Workload::List::committed($f->{reg}, 'lab', MoveFixture::mac($f, 'ca'));
    is($c->{mem_mib}, 1024, 'hps-node resources COMMITTED counts 1024 too');
}

# a stopped machine: the node holds the old figure until its next start (which defines it again from the definition), so that is what it counts;
# after the start it counts the new one
{
    my ($f, $wl, $sim) = machine();
    $wl->run('stop', 'web');
    edit($wl, sub { $_[0]{memory_mib} = 3000 });
    is(used($wl)->{mem_mib}, 1024, 'stopped: counted at the figure it is defined with until the next start');
    is(reported($wl)->{mem_mib}, 1024, 'in capacity too');
    $wl->run('start', 'web');
    is(used($wl)->{mem_mib}, 3000, 'started: the new figure');
    is(reported($wl)->{mem_mib}, 3000, 'in capacity too');
}

# the edit is checked at the stored figure when it is stored: a figure the tenant could never start is refused
{
    my ($f, $wl, $sim) = machine();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 4000, vcpus => 16, disk_gib => 500, workloads => 20, nets => [ 'mgmt', 'db', 'acme-lan', 'other-lan' ]);
    my $before = EditFixture::state($f, $wl, 'web');
    my $e = err_of(sub { edit($wl, sub { $_[0]{memory_mib} = 8192 }) });
    like(msg($e), qr/would exceed the allocation/, 'a stored figure beyond the allocation: refused');
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing stored');
    ok(!err_of(sub { edit($wl, sub { $_[0]{memory_mib} = 3500 }) }), 'a stored figure within it: accepted');
    is(used($wl)->{mem_mib}, 1024, 'and counted at what the machine has now');
}

# another workload's define is checked against the figures now of the first, not its stored NEXT START figure
{
    my ($f, $wl, $sim) = machine();
    edit($wl, sub { $_[0]{memory_mib} = 8192 });
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 4096, vcpus => 16, disk_gib => 500, workloads => 20, nets => [ 'mgmt', 'db', 'acme-lan', 'other-lan' ]);
    my $d2 = TenantFixture::tdef('api', mem => 2048, vcpus => 1);
    my $e = err_of(sub { $wl->define('api', HPS::Workload::Tenant::prepare($wl, 'acme', 'api', $js->encode($d2)), as_tenant => 'acme') });
    ok(!$e, 'a second machine of 2048 fits beside the running 1024 in 4096') or diag msg($e);
}

# the room of a destination is asked for what the machine has now: a stored NEXT START figure above the destination's room does not refuse the migrate
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    MigrateFixture::running($wl, 'web');
    my $d = MoveFixture::def_of($wl, 'web');
    $d->{vms}[0]{memory_mib} = 9000;
    ok($wl->define('web', $js->encode($d), replace => 1)->{written}, 'a NEXT START raise to 9000 is stored');
    { no warnings 'once'; $MoveFixture::LIMIT{cb} = 4000; }
    my $r = eval { HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb', dry_run => 1) };
    ok($r && $r->{dry_run}, 'the migration to a host giving 4000 MiB is planned: the machine has less than that now') or diag $@ && (ref $@ ? $@->message : $@);
}

done_testing;
