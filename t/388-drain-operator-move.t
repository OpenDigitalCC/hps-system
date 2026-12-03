#!/usr/bin/env perl
# drain moves a workload that has no tenant (docs/WORKLOADS.md "Drain and undrain", "A host with no pool"): the new host is
# chosen among every host of the registry that can run guests (HPS::Workload::Move, any_host), never the draining host or
# another host marked drain, only one with room and with the networks of the VMs attached, the most free memory first, then
# the name. The plain move verb without --to still refuses an operator's workload, and a tenant's workload stays bound to its
# allocation.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;
use HPS::Workload::Drain;
use HPS::Placement;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
my $TCH = 'tch-001';
# these tests are of the move path (--no-migrate); t/391 is of drain choosing migrate first
sub drain { my ($wl, $host, @a) = @_; return HPS::Workload::Drain::drain($wl, $host, no_migrate => 1, @a) }
sub undrain { my ($wl, $host, @a) = @_; return HPS::Workload::Drain::undrain($wl, $host, @a) }
sub mark { my ($f, $h) = @_; my $m = MoveFixture::mac($f, $h); return $f->{reg}->host_exists($m, 'drain') ? $f->{reg}->host_get_json($m, 'drain') : undef }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }
sub where { my ($f, $n) = @_; my $r = MoveFixture::rec_of($f, $n); return join ',', map { "$_=$r->{vms}{$_}{state}\@$r->{vms}{$_}{host}" } sort keys %{ $r->{vms} } }

# An operator's workload `ops` running on the thin host with both disk copies on the storage hosts; the other compute
# hosts have the network mgmt attached (host key nets).
sub fresh {
    my %o = @_;
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->{lock_wait} = 0;
    for my $h (qw(ca cb cc)) { $f->{reg}->host_set(MoveFixture::mac($f, $h), 'nets', ['mgmt']); $f->{reg}->host_set(MoveFixture::mac($f, $h), 'TYPE', 'TCH') }
    my $d = TenantFixture::odef('ops', undef);
    $d->{vms}[0]{compute_host} = $TCH;
    $d->{vms}[0]{disks}[0]{legs} = [ map { +{ host => $_, iqn => "iqn.2026-11.hps.lab:$_:ops-root", portal => $_ eq 'sch-001' ? '192.0.2.11' : '192.0.2.12', managed => JSON::PP::true } } qw(sch-001 sch-002) ];
    $wl->define('ops', $js->encode($d));
    $wl->run('create', 'ops');
    $wl->run('start', 'ops');
    $sim->reset;
    return ($f, $wl, $sim);
}

#--- the most free memory, then the name
{
    my ($f, $wl, $sim) = fresh();
    @MoveFixture::LIMIT{qw(ca cb cc)} = (5000, 9000, 7000);
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{action}, 'move', 'dry run: action move for an operator\'s workload');
    is($r->{guests}[0]{move_to}, 'cb', 'dry run: the host it would go to, the one with the most memory left');
    ok(!exists $r->{guests}[0]{move_error}, 'no reason it cannot');
    is(scalar(() = $sim->calls), 0, 'no node call');
    is(scalar(MoveFixture::events($f, qr/placed|chose/)), 0, 'and no event that says something was placed');
    ok(!mark($f, $TCH), 'the host is not marked');
    like(HPS::Workload::Drain::render($r), qr/would go to cb/, 'the text says where');
    $r = drain($wl, $TCH);
    is($r->{outcome}, 'drained', 'drained');
    is($r->{exit}, 0, 'exit 0');
    is($r->{guests}[0]{moved_to}, 'cb', 'moved to cb');
    is(where($f, 'ops'), 'ops-vm=running@cb', 'running on cb');
    is(MoveFixture::def_of($wl, 'ops')->{vms}[0]{compute_host}, 'cb', 'its definition names cb');
    my $e = mark($f, $TCH)->{guests}[0];
    is_deeply([ @$e{qw(workload action result moved_to)} ], [ 'ops', 'move', 'done', 'cb' ], 'the drain record: move, done, moved_to');
    $sim->reset;
    my $u = undrain($wl, $TCH);
    is($u->{outcome}, 'undrained', 'undrain');
    like($u->{guests}[0]{note}, qr/drain moved the workload to cb, where it now runs/, 'says where it runs');
    is(scalar(() = $sim->calls), 0, 'brings nothing back');
    is(where($f, 'ops'), 'ops-vm=running@cb', 'still on cb');
}
{
    my ($f, $wl) = fresh();
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'ca', 'equal memory left: the first by name');
}

#--- the role filter: the compute role is TCH in the host key TYPE
{
    my ($f, $wl, $sim) = fresh();
    @MoveFixture::LIMIT{qw(ca cb cc)} = (5000, 9000, 7000);
    # cb becomes storage-only with the most memory and the network attached: skipped, with the reason
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'TYPE', 'SCH');
    $MoveFixture::LIMIT{cb} = 20000;
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'cc', 'a storage-only host (TYPE SCH) with the most memory is skipped');
    # converged: accepted
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'TYPE', 'SCH,TCH');
    $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'cb', 'a converged SCH,TCH host is accepted');
    # others: no TYPE, a container host, a builder
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'TYPE', 'CNH');
    $f->{reg}->host_set(MoveFixture::mac($f, 'cc'), 'TYPE', 'BLD');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'ca'), 'TYPE');
    $r = drain($wl, $TCH, dry_run => 1);
    ok(!exists $r->{guests}[0]{move_to}, 'no TYPE, a container host and a builder: none qualifies');
    like($r->{guests}[0]{move_error}, qr/ca: is not a compute host; cb: is not a compute host; cc: is not a compute host/, 'each reported "is not a compute host"');
    $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'the drain leaves it');
    is(scalar(() = $sim->calls), 0, 'never stopped');
    ok(HPS::Placement::is_compute_host($f->{reg}, MoveFixture::mac($f, $TCH)), 'the thin host itself is a compute host (TYPE TCH)');
    $f->{reg}->host_set(MoveFixture::mac($f, 'ca'), 'TYPE', 'tch');
    ok(!HPS::Placement::is_compute_host($f->{reg}, MoveFixture::mac($f, 'ca')), 'a TYPE that is not a role list as the node reads it is no role');
}

#--- draining and full hosts are skipped
{
    my ($f, $wl, $sim) = fresh();
    @MoveFixture::LIMIT{qw(ca cb cc)} = (5000, 9000, 7000);
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'drain', { state => 'drained', guests => [] });
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'cc', 'cb is draining: cc');
    $MoveFixture::LIMIT{cc} = 500;
    $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'ca', 'cc has no room for 1024 MiB: ca');
    $r = drain($wl, $TCH);
    is($r->{guests}[0]{moved_to}, 'ca', 'the drain goes there');
    is(where($f, 'ops'), 'ops-vm=running@ca', 'and runs on ca');
}

#--- no host can take it: left running, never stopped
{
    my ($f, $wl, $sim) = fresh();
    $f->{reg}->host_set(MoveFixture::mac($f, $_), 'powered_off_at', 1) for qw(cb cc);
    $f->{reg}->host_unset(MoveFixture::mac($f, 'ca'), 'nets');
    my $r = drain($wl, $TCH, dry_run => 1);
    like($r->{guests}[0]{move_error}, qr/ca: it does not have the network mgmt attached/, 'dry run: the reason for the only other host with room');
    like($r->{guests}[0]{move_error}, qr/cb: powered off on purpose; cc: powered off on purpose|cb: powered off on purpose/, 'and for the others');
    $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'guests-left');
    is($r->{exit}, 5, 'exit 5');
    like($r->{guests}[0]{error}, qr/^not moved and not stopped, the guest still runs: no host of the cluster can take workload 'ops': .*ca: it does not have the network mgmt attached/, 'the entry names the reason for each host');
    is(scalar(() = $sim->calls), 0, 'never stopped');
    is(where($f, 'ops'), 'ops-vm=running@tch-001', 'it runs where it was');
    # no room anywhere
    $f->{reg}->host_set(MoveFixture::mac($f, 'ca'), 'nets', ['mgmt']);
    $MoveFixture::LIMIT{ca} = 100;
    $r = drain($wl, $TCH);
    like($r->{guests}[0]{error}, qr/ca: has no room: memory 0 MiB committed and 1024 MiB requested exceed the 100 MiB it gives guests/, 'no room: the figures');
}

#--- the plain verb is as it was
{
    my ($f, $wl, $sim) = fresh();
    $wl->run('stop', 'ops');
    my $e = MoveFixture::err_of(sub { HPS::Workload::Move::move($wl, 'ops') });
    is(MoveFixture::kind($e), 'refused', 'move without --to for an operator\'s workload: refused');
    like(MoveFixture::msg($e), qr/is an operator's: its host is not chosen for it. Say where it goes with --to <host>/, 'and says to name the host');
    my $r = HPS::Workload::Move::move($wl, 'ops', to => 'cb');
    ok($r->{moved}, 'with --to it moves');
}

#--- a tenant's workload stays bound to its allocation
{
    my ($f, $wl, $sim) = MoveFixture::setup(hosts => [$TCH]);
    $wl->{lock_wait} = 0;
    TenantFixture::alloc($f, 'acme', hosts => [$TCH], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20);
    MoveFixture::tdefine($wl, 'web');
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    TenantFixture::alloc($f, 'acme', hosts => [ $TCH, 'ca', 'cc' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20);
    @MoveFixture::LIMIT{qw(ca cb cc)} = (5000, 9000, 7000);    # cb has the most, and is not in the allocation
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{guests}[0]{move_to}, 'cc', 'a tenant\'s workload: among its allocation\'s hosts (cc has the most memory of ca and cc), not cb which has more but is not in it');
    $r = drain($wl, $TCH);
    isnt($r->{guests}[0]{moved_to}, 'cb', 'and the drain keeps to the allocation');
}

done_testing;
