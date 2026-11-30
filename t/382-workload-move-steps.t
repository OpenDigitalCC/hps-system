#!/usr/bin/env perl
# hps-workload move, step by step (HPS::Workload::Move): a failure at each step and the re-run that finishes it (the
# end state is the one a clean move gives), what a move that stopped part way says and refuses meanwhile, the way
# back (--to the old host), a host that has no pool (the image directory of the recorded vm-define arguments),
# a second move, the storage network (the target needs an address on it), the stored exports of an operator's
# workload, and the dry run.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub mv { my ($wl, $to, %o) = @_; return HPS::Workload::Move::move($wl, 'web', (defined $to ? (to => $to) : ()), %o) }
sub fresh { my ($f, $wl, $sim) = MoveFixture::setup(); MoveFixture::stopped($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
# snap: what a finished move leaves, to compare a re-run with a clean move
sub snap {
    my ($f, $wl, $n) = @_;
    return $js->encode({ def => MoveFixture::def_of($wl, $n), rec => MoveFixture::rec_of($f, $n), x1 => MoveFixture::exports_of($f, 'sch-001'), x2 => MoveFixture::exports_of($f, 'sch-002') });
}
my $CLEAN;
{
    my ($f, $wl) = fresh();
    mv($wl, 'cb');
    $CLEAN = snap($f, $wl, 'web');
}
ok($CLEAN =~ /"host":"cb"/, 'a clean move to cb is the reference');

# the steps a failure is injected at: [label, host, script, what the message says about the state]
my @STEPS = (
    [ 'the ask of the old host', 'ca', 'vm-status', 0 ],
    [ 'the bridges of the new host', 'cb', 'net-bridge-ensure', 0 ],
    [ 'vm-undefine on the old host', 'ca', 'vm-undefine', 1 ],
    [ 'the unexport on the first storage host', 'sch-001', 'iscsi-unexport', 1 ],
    [ 'the export on the first storage host', 'sch-001', 'iscsi-export', 1 ],
    [ 'the unexport on the second storage host', 'sch-002', 'iscsi-unexport', 1 ],
    [ 'the export on the second storage host', 'sch-002', 'iscsi-export', 1 ],
);
for my $s (@STEPS) {
    my ($label, $host, $script, $marked) = @$s;
    my ($f, $wl, $sim) = fresh();
    $sim->fail_once(MoveFixture::mac($f, $host), $script, 1);
    my $before = snap($f, $wl, 'web');
    my $e = MoveFixture::err_of(sub { mv($wl, 'cb') });
    ok($e, "$label: the move stops") or next;
    my $m = MoveFixture::msg($e);
    my $rec = MoveFixture::rec_of($f, 'web');
    if ($marked) {
        like($m, qr/The move is part done and the record is marked move_pending: start and the other verbs refuse web until it is finished\. Run hps-workload move web --to cb to finish it, or --to ca to put it back\./, "$label: it says what state the workload is in and what to run");
        is($rec->{move_pending}{to}, 'cb', "$label: the record is marked");
        is_deeply([ @{ $rec->{move_pending} }{qw(from to by)} ], [ 'ca', 'cb', 'tester' ], "$label: with the two hosts and who");
        my $r = MoveFixture::err_of(sub { $wl->run('start', 'web') });
        like(MoveFixture::msg($r), qr/workload 'web' is part way through a move from ca to cb; finish it with hps-workload move web --to cb, or put it back with hps-workload move web --to ca/, "$label: start is refused");
        is(MoveFixture::kind($r), 'refused', "$label: as a refusal");
        for my $op (qw(stop suspend resume)) {
            like(MoveFixture::msg(MoveFixture::err_of(sub { $wl->run($op, 'web') })), qr/part way through a move/, "$label: $op is refused too");
        }
        ok(!MoveFixture::err_of(sub { $wl->run('status', 'web') }), "$label: status still works");
        ok(!MoveFixture::err_of(sub { $wl->plan('console', 'web') }), "$label: so does console");
    }
    else {
        unlike($m, qr/move_pending/, "$label: nothing is marked");
        ok(!$rec->{move_pending}, "$label: the record has no mark");
        is(snap($f, $wl, 'web'), $before, "$label: nothing changed, the workload starts on ca as it did") if $script eq 'vm-status';
        ok(!MoveFixture::err_of(sub { $wl->plan('start', 'web') }), "$label: and start is planned on the old host") if $script eq 'vm-status' || $script eq 'net-bridge-ensure';
        is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'ca', "$label: the definition still names ca");
        ok(!$f->{reg}->host_exists(MoveFixture::mac($f, 'cb'), 'nets'), "$label: the host key nets of cb is as it was") if $script eq 'net-bridge-ensure';
    }
    my $r = eval { mv($wl, 'cb') };
    ok($r && $r->{moved}, "$label: the same move run again finishes") or diag $@ ? MoveFixture::msg($@) : '';
    is(snap($f, $wl, 'web'), $CLEAN, "$label: and ends as a clean move does: definition, record and every export");
    ok(!MoveFixture::err_of(sub { $wl->run('start', 'web') }), "$label: start then works");
    is_deeply([ grep { $_->{script} =~ /^(?:vm-define|vm-start|mirror-assemble)$/ && $_->{mac} eq MoveFixture::mac($f, 'ca') } $sim->calls ], [], "$label: and start is not run on ca");
}

#--- the record cannot be written at the end: the definition says cb, the record ca, the mark stays
{
    my ($f, $wl, $sim) = fresh();
    my $n = 0;
    my $orig = \&HPS::Workload::_rec_update;
    my $e;
    {
        no warnings 'redefine';
        local *HPS::Workload::_rec_update = sub { if (++$n == 2) { die HPS::Keysafe::Error->new('failed', 'the registry cannot be written') } goto &$orig };
        $e = MoveFixture::err_of(sub { mv($wl, 'cb') });
    }
    like(MoveFixture::msg($e), qr/rewriting the definition and the record: the registry cannot be written\. The move is part done/, 'the last step fails and says so');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'cb', 'the definition already names cb');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, 'ca', 'the record still says ca');
    ok(MoveFixture::rec_of($f, 'web')->{move_pending}, 'and is marked');
    like(MoveFixture::msg(MoveFixture::err_of(sub { $wl->run('start', 'web') })), qr/part way through a move/, 'start is refused, not run on a host the record does not name');
    my $r = mv($wl, undef);
    ok($r->{moved}, 'move with no --to finishes toward the host in the mark');
    is(snap($f, $wl, 'web'), $CLEAN, 'and the end state is the clean one');
}

#--- a move that stopped is finished only toward the host in its mark, or put back
{
    my ($f, $wl, $sim) = fresh();
    $sim->fail_once(MoveFixture::mac($f, 'sch-002'), 'iscsi-unexport', 1);
    ok(MoveFixture::err_of(sub { mv($wl, 'cb') }), 'a move stops at the second unexport');
    is(MoveFixture::exports_of($f, 'sch-001')->[0]{initiator}, MoveFixture::init_of($f, 'cb'), 'the first storage host already allows cb');
    is(MoveFixture::exports_of($f, 'sch-002')->[0]{initiator}, MoveFixture::init_of($f, 'ca'), 'the second still allows ca');
    my $e = MoveFixture::err_of(sub { mv($wl, 'cc') });
    is(MoveFixture::kind($e), 'refused', 'a move to a third host is refused');
    like(MoveFixture::msg($e), qr/a move to cb is under way for workload 'web'; finish it with --to cb, or put it back with --to ca/, 'naming the host in the mark and the old one');
    $sim->reset;
    my $r = mv($wl, 'ca');
    ok($r->{moved} && $r->{back}, 'move --to the old host puts it back');
    is_deeply([ map { $_->{script} } $sim->calls ], [ qw(vm-status mirror-status iscsi-unexport iscsi-export) ], 'by asking the old host and swapping the one export that moved, nothing else (no vm-undefine, one swap)');
    is(MoveFixture::exports_of($f, 'sch-001')->[0]{initiator}, MoveFixture::init_of($f, 'ca'), 'sch-001 allows ca again');
    is(MoveFixture::exports_of($f, 'sch-002')->[0]{initiator}, MoveFixture::init_of($f, 'ca'), 'sch-002 allows ca');
    my $rec = MoveFixture::rec_of($f, 'web');
    ok(!$rec->{move_pending}, 'the mark is gone');
    is($rec->{vms}{'web-vm'}{host}, 'ca', 'the record: ca');
    ok(!exists $rec->{vms}{'web-vm'}{moved_from}, 'and no moved_from: nothing moved');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'ca', 'the definition: ca');
    $sim->reset;
    $wl->run('start', 'web');
    is_deeply([ map { $_->{script} } $sim->calls ], [ 'mirror-assemble', 'vm-status', 'vm-define', 'vm-start' ], 'start on ca re-defines the guest the move removed');
    ok(!grep({ $_->{mac} ne MoveFixture::mac($f, 'ca') } $sim->calls), 'with every call to ca');
}

#--- a host that has no pool: the image directory of the recorded arguments follows
{
    my ($f, $wl, $sim) = fresh();
    my $before = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{define};
    like(join(' ', @$before), qr{--image /lab/enc/images/debian-13-generic-amd64\.qcow2}, 'on ca the guest is made from the image directory of the pool');
    mv($wl, 'tch-001');
    my $after = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{define};
    my @img = grep { /\.qcow2$/ } @$after;
    is_deeply(\@img, ['/run/hps/images/debian-13-generic-amd64.qcow2'], 'on tch-001 (no pool) it is /run/hps/images');
    is_deeply([ grep { !/\.qcow2$/ } @$after ], [ grep { !/\.qcow2$/ } @$before ], 'and nothing else of the arguments changed');
    $sim->reset;
    $wl->run('start', 'web');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->calls;
    ok($def, 'start re-defines it on tch-001') or diag join ' ', map { $_->{script} } $sim->calls;
    like(join(' ', @{ $def->{args} }), qr{--image /run/hps/images/debian-13-generic-amd64\.qcow2}, 'with the image directory of a thin host');
    $wl->run('stop', 'web');
    #--- a second move: the old host is now tch-001
    $sim->reset;
    my $r = mv($wl, 'cc');
    ok($r->{moved}, 'a second move, from tch-001 to cc');
    my $rv = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'};
    is($rv->{moved_from}, 'tch-001', 'moved_from is the host it left');
    is($rv->{host}, 'cc', 'host cc');
    is((grep { /\.qcow2$/ } @{ $rv->{define} })[0], '/lab/enc/images/debian-13-generic-amd64.qcow2', 'and the image directory is the pool\'s again');
    is(MoveFixture::exports_of($f, 'sch-002')->[0]{initiator}, MoveFixture::init_of($f, 'cc'), 'the exports allow cc alone');
    is(MoveFixture::exports_of($f, 'sch-001')->[0]{initiator}, MoveFixture::init_of($f, 'cc'), 'on both');
}

#--- the storage network: the new host needs an address on it
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    my $reg = $f->{reg};
    my %ip = ($StorageFixture::MAC => '10.15.0.10', $TenantFixture::MAC2 => '10.15.0.11', $TenantFixture::MAC3 => '10.15.0.30');
    my $i = 21;
    $ip{ MoveFixture::mac($f, $_) } = '10.15.0.' . $i++ for qw(ca cb cc);
    for my $m (keys %ip) { $reg->host_set($m, 'IP', $ip{$m}); $reg->host_set($m, 'NETMASK', '255.255.255.0') }
    $reg->cluster_set('lab', 'network_storage_vlan200_subnet', '10.153.0.0/24');
    $reg->cluster_set('lab', 'network_storage_vlan200_gateway', '10.153.0.1');
    MoveFixture::stopped($wl, 'web');
    $reg->host_unset(MoveFixture::mac($f, 'cc'), 'IP');    # after the define: cc has no address on the storage network now
    my $legs = MoveFixture::def_of($wl, 'web')->{vms}[0]{disks}[0]{legs};
    ok($legs->[0]{portal}, 'the legs carry storage portals: ' . ($legs->[0]{portal} // '-'));
    $sim->reset;
    my $e = MoveFixture::err_of(sub { mv($wl, 'cc') });
    is(MoveFixture::kind($e), 'refused', 'a host with no address on the storage network is refused');
    like(MoveFixture::msg($e), qr/host 'cc' cannot take workload 'web': it has no address on the storage networks the legs need: .*'cc' has no provisioning address/, 'saying why');
    is(scalar(() = $sim->calls), 0, 'with no node called');
    my $r = eval { mv($wl, 'cb') };
    ok($r && $r->{moved}, 'a host with one is fine') or diag MoveFixture::msg($@);
    my $x = MoveFixture::exports_of($f, 'sch-001')->[0];
    is($x->{portal}, $legs->[0]{portal}, 'and the exports keep their storage portal');
    is($x->{initiator}, MoveFixture::init_of($f, 'cb'), 'for cb');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{disks}{root}{legs}[0], "iscsi:$legs->[0]{portal}:$legs->[0]{iqn}", 'the recorded leg specs are as they were');
}

#--- an operator's workload: --to is needed; its own exports are swapped, an unrecorded one is not
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    my ($s1, $s2) = map { MoveFixture::mac($f, $_) } qw(sch-001 sch-002);
    my $ia = MoveFixture::init_of($f, 'ca');
    my %iqn = (a => 'iqn.2026-11.hps.lab:sch-001:op-a', b => 'iqn.2026-11.hps.lab:sch-002:op-b');
    $f->{reg}->host_set($s1, 'storage_exports', [ { zvol => 'lab/enc/vm/op-a', iqn => $iqn{a}, initiator => $ia, portal => '192.0.2.11' } ]);
    $f->{reg}->host_set($s2, 'storage_exports', [ { zvol => 'lab/enc/vm/op-b', iqn => $iqn{b}, initiator => $ia, portal => '192.0.2.12' } ]);
    my $def = TenantFixture::odef('op', undef, legs => [ { host => 'sch-001', iqn => $iqn{a}, portal => '192.0.2.11' }, { host => 'sch-002', iqn => $iqn{b}, portal => '192.0.2.12' } ]);
    $def->{vms}[0]{compute_host} = 'ca';
    $wl->define('op', $js->encode($def));
    $wl->run('create', 'op');
    $wl->run('start', 'op');
    $wl->run('stop', 'op');
    $sim->reset;
    my $e = MoveFixture::err_of(sub { HPS::Workload::Move::move($wl, 'op') });
    is(MoveFixture::kind($e), 'refused', 'an operator\'s workload with no --to is refused');
    like(MoveFixture::msg($e), qr/workload 'op' is an operator's: its host is not chosen for it\. Say where it goes with --to <host>/, 'saying so');
    is(scalar(() = $sim->calls), 0, 'with no call');
    TenantFixture::pair($f, 'sch-002');
    $e = MoveFixture::err_of(sub { HPS::Workload::Move::move($wl, 'op', to => 'sch-002') });
    like(MoveFixture::msg($e), qr/host 'sch-002' cannot take workload 'op': it holds a leg of the workload's disks \(sch-002\)/, 'a storage host that holds a leg cannot take the guest');
    my $r = HPS::Workload::Move::move($wl, 'op', to => 'cb');
    ok($r->{moved}, 'with --to it moves');
    is(MoveFixture::exports_of($f, 'sch-001')->[0]{initiator}, MoveFixture::init_of($f, 'cb'), 'the operator\'s own export now allows cb alone');
    is(MoveFixture::exports_of($f, 'sch-002')->[0]{zvol}, 'lab/enc/vm/op-b', 'for the same zvol');
    is(MoveFixture::def_of($wl, 'op')->{vms}[0]{compute_host}, 'cb', 'the definition names cb');
    is(MoveFixture::rec_of($f, 'op')->{vms}{'op-vm'}{host}, 'cb', 'and so does the record');
    ok(!MoveFixture::err_of(sub { $wl->run('start', 'op') }), 'start works on cb');
    $wl->run('stop', 'op');
    # a record that does not know the zvol of an unmanaged leg: the export cannot be shown to be its own
    my $rec = MoveFixture::rec_of($f, 'op');
    delete $_->{dataset} for @{ $rec->{vms}{'op-vm'}{disks}{root}{remote} };
    $f->{reg}->cluster_set('lab', 'workload_op', $rec);
    $e = MoveFixture::err_of(sub { HPS::Workload::Move::move($wl, 'op', to => 'cc') });
    like(MoveFixture::msg($e), qr/no zvol is recorded for it, so the export cannot be shown to be this workload's \(it is not adopted\)/, 'an unmanaged leg whose zvol is not recorded is not adopted');
}

#--- the dry run: the plan, no node call, nothing changed
{
    my ($f, $wl, $sim) = fresh();
    my $before = snap($f, $wl, 'web');
    my $r = mv($wl, 'cb', dry_run => 1);
    ok($r->{dry_run} && !$r->{moved}, 'dry run: planned, not done');
    is(scalar(() = $sim->calls), 0, 'no node was called');
    is(snap($f, $wl, 'web'), $before, 'nothing changed');
    ok(!MoveFixture::rec_of($f, 'web')->{move_pending}, 'and nothing is marked');
    is_deeply([ map { "$_->{host} $_->{script}" } @{ $r->{plan} } ],
        [ 'ca vm-status', 'ca mirror-status', 'cb net-bridge-ensure', 'ca vm-undefine', 'sch-001 iscsi-unexport', 'sch-001 iscsi-export', 'sch-002 iscsi-unexport', 'sch-002 iscsi-export' ],
        'the plan is the calls a move makes, in order');
    is_deeply([ map { $_->{n} } @{ $r->{plan} } ], [ 1 .. 8 ], 'numbered');
    my $text = HPS::Workload::Move::render($r);
    like($text, qr/^Dry run: move web from ca to cb; nothing is changed\.$/m, 'the text says it is a dry run');
    like($text, qr/a host that does not answer is the fenced case, which this verb does not handle/, 'and that the old host is asked, and the fenced case is not handled');
    like($text, qr/^  1\. on ca: vm-status web-vm /m, 'the first line of the plan is the ask');
    my $ev = join "\n", @{ $f->{log} };
    unlike($ev, qr/move web ok/, 'no event says it was moved');
    my $e = MoveFixture::err_of(sub { mv($wl, 'ca', dry_run => 1) });
    like(MoveFixture::msg($e), qr/is the compute host of workload 'web' already/, 'a dry run refuses what the move refuses');
}

done_testing;
