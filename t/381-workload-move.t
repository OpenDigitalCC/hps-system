#!/usr/bin/env perl
# hps-workload move (HPS::Workload::Move, docs/WORKLOADS.md "Move a stopped workload"), in process on a simulated
# node runner: every refusal (each with nothing changed), the old host that does not answer or does not confirm (and
# that nothing is called after the failed ask), the order of the node calls, the exports that end with the new host's
# initiator alone and storage_exports agreeing, the definition and the record after the move, start on the new host
# (no call to the old one), the verbs that read the host (status, list, capacity, drain, destroy), a failure at each
# step and the re-run, the way back, tenant placement without --to, an operator's workload, the dry run.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;
use HPS::Workload::List;
use HPS::Workload::Drain;
use HPS::Capacity;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub move { my ($wl, @a) = @_; return HPS::Workload::Move::move($wl, @a) }
sub mv { my ($wl, $to, %o) = @_; return HPS::Workload::Move::move($wl, 'web', to => $to, %o) }
sub refused { my ($label, $wl, $re, @a) = @_; my $e = MoveFixture::err_of(sub { move($wl, @a) }); ok($e && MoveFixture::kind($e) eq 'refused', "$label: refused (exit 3)") or diag MoveFixture::msg($e); like(MoveFixture::msg($e), $re, "$label: says why"); return $e }
# state($f, $wl, $name): everything a refused move must not change
sub state { my ($f, $wl, $name) = @_; return $js->encode({ def => MoveFixture::def_of($wl, $name), rec => MoveFixture::rec_of($f, $name), x1 => MoveFixture::exports_of($f, 'sch-001'), x2 => MoveFixture::exports_of($f, 'sch-002'),
    nets => { map { $_ => $f->{reg}->host_exists(MoveFixture::mac($f, $_), 'nets') ? 1 : 0 } qw(ca cb cc) } }) }
sub fresh { my ($f, $wl, $sim) = MoveFixture::setup(); MoveFixture::stopped($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
my ($MA, $MB, $S1, $S2) = ($TenantFixture::NEXT, 0, $StorageFixture::MAC, $StorageFixture::MAC2);

#--- the workload as it is before any move
{
    my ($f, $wl, $sim) = fresh();
    my $d = MoveFixture::def_of($wl, 'web');
    is($d->{vms}[0]{compute_host}, 'ca', 'the tenant workload is on ca');
    is_deeply([ map { $_->{host} } @{ $d->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001', 'sch-002' ], 'with both copies on the storage hosts');
    is(MoveFixture::rec_of($f, 'web')->{state}, 'stopped', 'and it is stopped');
    my $x = MoveFixture::exports_of($f, 'sch-001');
    is($x->[0]{initiator}, MoveFixture::init_of($f, 'ca'), 'its export allows the initiator of ca');
}

#--- the refusals that need no node
{
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    refused('a workload with no record', $wl, qr/has not been created \(it has no registry record\)/, 'ghost', to => 'cb');
    $wl->define('op0', $js->encode(TenantFixture::odef('op0', undef)));
    refused('a defined, never created workload', $wl, qr/no registry record/, 'op0', to => 'cb');
    refused('--to not a host', $wl, qr/'nohost' is not a host in the registry/, 'web', to => 'nohost');
    refused('--to the current host', $wl, qr/host 'ca' is the compute host of workload 'web' already/, 'web', to => 'ca');
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'drain', {});
    refused('--to a draining host', $wl, qr/cannot take a workload: it is draining/, 'web', to => 'cb');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'cb'), 'drain');
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'powered_off_at', 1);
    refused('--to a host powered off', $wl, qr/powered off on purpose/, 'web', to => 'cb');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'cb'), 'powered_off_at');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'cb'), 'ctrl_exec_paired_at');
    refused('--to a host not paired', $wl, qr/not paired/, 'web', to => 'cb');
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'ctrl_exec_paired_at', 1000);
    TenantFixture::add_compute($f, 'cd');
    refused('--to a host outside the allocation of the tenant', $wl, qr/not one of the compute hosts of the allocation of tenant acme/, 'web', to => 'cd');
    TenantFixture::pair($f, 'sch-001');
    refused('--to a storage host', $wl, qr/not one of the compute hosts of the allocation/, 'web', to => 'sch-001');
    $MoveFixture::LIMIT{cb} = 1000;
    refused('--to a host with no room', $wl, qr/host 'cb' has no room: memory 0 MiB committed and 1024 MiB requested exceed the 1000 MiB it gives guests/, 'web', to => 'cb');
    $MoveFixture::LIMIT{cb} = undef;
    refused('--to a host whose memory limit cannot be read', $wl, qr/memory it gives guests cannot be read/, 'web', to => 'cb');
    $MoveFixture::LIMIT{cb} = 10000;
    is(scalar(() = $sim->calls), 0, 'none of those refusals called a node');
    is(state($f, $wl, 'web'), $before, 'and none changed anything');
}

#--- the record: every VM stopped, none suspended
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::tdefine($wl, 'web');
    $wl->run('create', 'web');
    refused('a created workload that was never started', $wl, qr/VM web-vm is recorded as defined, not stopped/, 'web', to => 'cb');
    $wl->run('start', 'web');
    refused('a running workload', $wl, qr/VM web-vm is recorded as running, not stopped; stop it first \(hps-workload stop web\)/, 'web', to => 'cb');
    $wl->run('suspend', 'web');
    refused('a suspended workload', $wl, qr/VM web-vm is suspended \(its memory is saved in \/lab\/enc\/state\/web-vm.save\)/, 'web', to => 'cb');
    is(scalar(grep { $_->{script} =~ /^vm-status|mirror-status|vm-undefine|iscsi-/ } grep { $_->{mac} eq MoveFixture::mac($f, 'ca') } $sim->calls),
        1, 'none asked the old host again or changed anything there (only start\'s own vm-status was called)');
}

#--- a disk with a leg local to the compute host
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('loc', $js->encode(do { my $d = TenantFixture::odef('loc', undef); $d->{vms}[0]{compute_host} = 'sch-001'; $d }));
    $wl->run('create', 'loc');
    $wl->run('start', 'loc');
    $wl->run('stop', 'loc');
    my $before = state($f, $wl, 'loc');
    refused('a disk with a local leg', $wl, qr/disk root of VM loc-vm has a leg on the compute host itself \(a local zvol in pool lab\): the disk cannot follow the guest/, 'loc', to => 'ca');
    is(state($f, $wl, 'loc'), $before, 'nothing changed');
}

#--- the old host does not answer, or does not confirm: refused, and nothing is called after the failed ask
{
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->{down}{$ca} = 1;
    my $e = refused('the old host does not answer', $wl, qr/the old compute host ca did not answer vm-status web-vm on ca usably .*nothing was changed\. A host that does not answer is the fenced case \(the guests of a dead host\), which this verb does not handle\./, 'web', to => 'cb');
    is_deeply([ map { "$_->{mac} $_->{script}" } $sim->calls ], [ "$ca vm-status" ], 'only the one ask was made: nothing was called on any host after it');
    is(state($f, $wl, 'web'), $before, 'nothing changed');
    ok(!MoveFixture::rec_of($f, 'web')->{move_pending}, 'and the record is not marked');
    $sim->{down} = {};
    $sim->reset;
    $sim->fail_once($ca, 'vm-status', 1);
    refused('an old host whose answer is an exit 1', $wl, qr/did not answer vm-status web-vm on ca usably \(exit 1: boom from vm-status\).*fenced case/, 'web', to => 'cb');
    is(scalar(() = $sim->calls), 1, 'one ask, nothing after');
    $sim->reset;
    $sim->{domain}{"$ca web-vm"} = 'running';
    refused('an old host that says a guest is running', $wl, qr/the old compute host ca says VM web-vm is 'running', not shut off; nothing was changed/, 'web', to => 'cb');
    is(scalar(() = $sim->calls), 1, 'one ask, nothing after');
    $sim->reset;
    $sim->{domain}{"$ca web-vm"} = 'paused';
    refused('an old host that says a guest is paused', $wl, qr/'paused', not shut off/, 'web', to => 'cb');
    $sim->{domain}{"$ca web-vm"} = 'shut off';
    $sim->reset;
    $sim->{mirror}{"$ca web-vm-root"} = 'clean';
    refused('an old host that still holds an assembled mirror', $wl, qr/says mirror web-vm-root is clean, not absent: it still holds the disk/, 'web', to => 'cb');
    is_deeply([ map { $_->{script} } $sim->calls ], [ 'vm-status', 'mirror-status' ], 'both asks, then nothing');
    $sim->{mirror}{"$ca web-vm-root"} = 'absent+session';
    refused('an old host that still has an iSCSI session of a leg', $wl, qr/still has an iSCSI session for a leg of mirror web-vm-root/, 'web', to => 'cb');
    delete $sim->{mirror}{"$ca web-vm-root"};
    $sim->reset;
    $sim->fail_once($ca, 'mirror-status', 1);
    refused('an old host that does not answer the mirror ask', $wl, qr/did not answer mirror-status web-vm-root on ca usably.*fenced case/, 'web', to => 'cb');
    is(state($f, $wl, 'web'), $before, 'after all of them nothing changed');
    is_deeply([ grep { !/^(?:vm-status|mirror-status)$/ } map { $_->{script} } $sim->calls ], [], 'and no other script was called');
    # a guest that is not defined on the old host (it rebooted) is fine, so is no mirror
    $sim->reset;
    delete $sim->{domain}{"$ca web-vm"};
    my $r = mv($wl, 'cb', dry_run => 1);
    ok($r->{dry_run}, 'a dry run does not ask the old host');
    is(scalar(() = $sim->calls), 0, 'and calls no node');
}

#--- exports that are not recorded as this workload's are never adopted
{
    my ($f, $wl, $sim) = fresh();
    my $x1 = MoveFixture::mac($f, 'sch-001');
    my $good = $f->{reg}->host_get_json($x1, 'storage_exports');
    my $before = state($f, $wl, 'web');
    $f->{reg}->host_set($x1, 'storage_exports', [ { %{ $good->[0] }, initiator => 'iqn.2026-11.hps.lab:someone-else' } ]);
    refused('an export for another initiator', $wl, qr/allows iqn.2026-11.hps.lab:someone-else, which is not the old compute host's initiator: it is not recorded as this workload's and is not adopted/, 'web', to => 'cb');
    $f->{reg}->host_set($x1, 'storage_exports', [ { %{ $good->[0] }, zvol => 'lab/enc/vm/another' } ]);
    refused('an export of another zvol', $wl, qr/is for the zvol lab\/enc\/vm\/another, not lab\/enc\/vm\/web-web-vm-root; it is not adopted/, 'web', to => 'cb');
    $f->{reg}->host_unset($x1, 'storage_exports');
    refused('no export recorded', $wl, qr/'sch-001' has no export of it recorded in storage_exports; a target that is not recorded as this workload's is not adopted/, 'web', to => 'cb');
    $f->{reg}->host_set($x1, 'storage_exports', [ @$good, { zvol => 'lab/enc/vm/web-web-vm-root', iqn => 'iqn.2026-11.hps.lab:sch-001:copy', initiator => 'iqn.2026-11.hps.lab:ca', portal => '192.0.2.11' } ]);
    refused('the zvol exported as a second iqn', $wl, qr/exported as another iqn on 'sch-001'; it is not adopted/, 'web', to => 'cb');
    $f->{reg}->host_set($x1, 'storage_exports', $good);
    is(state($f, $wl, 'web'), $before, 'nothing changed');
    is(scalar(() = $sim->calls), 0, 'and no node was called: exports are read from the registry');
}

#--- the move: the order of the node calls, the exports, the definition and the record
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb, $s1, $s2) = map { MoveFixture::mac($f, $_) } qw(ca cb sch-001 sch-002);
    my $before_rec = MoveFixture::rec_of($f, 'web');
    my $r = mv($wl, 'cb');
    is($r->{moved}, 1, 'the move is done');
    is_deeply([ map { MoveFixture::init_of($f, 'cb') eq $_ ? 'cb' : $_ } ($r->{initiator}) ], ['cb'], 'for the initiator of cb');
    is_deeply([ map { my %n = ($ca => 'ca', $cb => 'cb', $s1 => 'sch-001', $s2 => 'sch-002'); "$n{$_->{mac}} $_->{script}" } $sim->calls ],
        [ 'ca vm-status', 'ca mirror-status', 'cb net-bridge-ensure', 'ca vm-undefine', 'sch-001 iscsi-unexport', 'sch-001 iscsi-export', 'sch-002 iscsi-unexport', 'sch-002 iscsi-export' ],
        'the node calls, in order: the old host is asked, the new host prepared, the guest removed, each export replaced');
    my @c = $sim->calls;
    is_deeply($c[0]{args}, ['web-vm'], 'vm-status asks for the VM');
    is_deeply($c[1]{args}, ['web-vm-root'], 'mirror-status asks for the mirror');
    is_deeply($c[4]{args}, ['iqn.2026-11.hps.lab:sch-001:web-web-vm-root'], 'iscsi-unexport names the target');
    is_deeply($c[5]{args}, [ 'lab/enc/vm/web-web-vm-root', '--iqn', 'iqn.2026-11.hps.lab:sch-001:web-web-vm-root', '--initiator', MoveFixture::init_of($f, 'cb'), '--portal', '192.0.2.11' ],
        'iscsi-export allows the initiator of cb, on the portal it had');
    for my $h (qw(sch-001 sch-002)) {
        my $x = MoveFixture::exports_of($f, $h);
        is(scalar(@$x), 1, "$h: one export recorded");
        is($x->[0]{initiator}, MoveFixture::init_of($f, 'cb'), "$h: storage_exports carries the initiator of cb alone");
        is($x->[0]{zvol}, 'lab/enc/vm/web-web-vm-root', "$h: for the same zvol");
    }
    my $d = MoveFixture::def_of($wl, 'web');
    is($d->{vms}[0]{compute_host}, 'cb', 'the stored definition names cb');
    is($d->{tenant}, 'acme', 'and keeps the rest');
    my $rec = MoveFixture::rec_of($f, 'web');
    my $rv = $rec->{vms}{'web-vm'};
    is($rv->{host}, 'cb', 'the record: host cb');
    is($rv->{last_owner}, 'ca', 'last_owner stays as history');
    is($rv->{moved_from}, 'ca', 'moved_from');
    like($rv->{moved_at}, qr/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC$/, 'moved_at');
    is($rec->{state}, 'stopped', 'still stopped');
    ok(!exists $rec->{move_pending}, 'and the mark is gone');
    is_deeply($rv->{macs}, $before_rec->{vms}{'web-vm'}{macs}, 'the MACs are kept');
    is_deeply($rv->{disks}, $before_rec->{vms}{'web-vm'}{disks}, 'and the disks and legs');
    is_deeply($rv->{define}, $before_rec->{vms}{'web-vm'}{define}, 'the vm-define arguments are the same (both hosts have a pool)');
    ok(grep({ $_ eq 'mgmt' } @{ $f->{reg}->host_get_json($cb, 'nets') }), 'the new host has the net in its host key nets');
    my @ev = MoveFixture::events($f, qr/HPS-EVENT .*subject=web .*move web ok/);
    is(scalar(@ev), 1, 'one event');
    like($ev[0], qr/state=done .*move web ok: moved from ca to cb by tester/, 'it names the user, the workload and the two hosts');
    unlike(join("\n", @{ $f->{log} }), qr/(?:credential|token|key|secret|passw|psk|private)/i, 'no log line has a word the log viewer withholds') or diag join "\n", grep { /(?:credential|token|key|secret|passw|psk|private)/i } @{ $f->{log} };

    # start: every call goes to the new host, none to the old
    $sim->reset;
    $wl->run('start', 'web');
    is_deeply([ map { $_->{mac} eq $cb ? 'cb' : $_->{mac} eq $ca ? 'ca' : 'other' } $sim->calls ], [ ('cb') x scalar(() = $sim->calls) ], 'start: every node call is to cb, none to ca');
    is_deeply([ map { $_->{script} } $sim->calls ], [ 'mirror-assemble', 'vm-status', 'vm-define', 'vm-start' ], 'start assembles the mirror, finds no guest, re-defines it, starts it');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->calls;
    like(join(' ', @{ $def->{args} }), qr/--mac 52:54:00:aa:bb:01 .*--image \/lab\/enc\/images\/debian-13-generic-amd64\.qcow2/, 'the guest is re-defined with its recorded MAC');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{last_owner}, 'cb', 'last_owner is now cb');
    is($sim->{domain}{"$cb web-vm"}, 'running', 'the guest runs on cb');
    ok(!exists $sim->{domain}{"$ca web-vm"}, 'and there is none on ca');

    # the verbs that read the host
    $sim->reset;
    my $st = $wl->run('status', 'web');
    is($st->{vms}[0]{host}, 'cb', 'status: cb');
    is_deeply([ map { $_->{mac} } $sim->calls ], [ ($cb) x scalar(() = $sim->calls) ], 'status asks cb only');
    my ($row) = grep { $_->{name} eq 'web' } @{ HPS::Workload::List::list($wl) };
    is_deeply($row->{hosts}, ['cb'], 'list: cb');
    my $cap = HPS::Capacity::report($wl);
    my %h = map { $_->{host} => $_ } @{ $cap->{hosts} };
    is($h{cb}{workloads}, 1, 'capacity: one workload on cb');
    ok(!$h{ca}, 'and none on ca');
    my $dr = HPS::Workload::Drain::drain($wl, 'ca', dry_run => 1);
    is(scalar(@{ $dr->{guests} // [] }), 0, 'drain of ca: nothing runs there');
    my $dr2 = HPS::Workload::Drain::drain($wl, 'cb', dry_run => 1);
    is(join(',', map { $_->{vm} } @{ $dr2->{guests} // [] }), 'web-vm', 'drain of cb: the guest');
    my $committed = HPS::Workload::List::committed($f->{reg}, 'lab', $cb);
    is($committed->{guests}, 1, 'the committed figures of cb count it');
    is(HPS::Workload::List::committed($f->{reg}, 'lab', $ca)->{guests}, 0, 'and those of ca do not');

    # destroy leaves nothing on either host
    $wl->run('stop', 'web');
    $sim->reset;
    $wl->run('destroy', 'web');
    my $on_ca = join ' ', grep { /^(?:vm-|mirror-)/ } $sim->scripts_on($ca);
    is($on_ca, '', 'destroy: nothing is called on ca');
    ok(!$sim->{domain}{"$cb web-vm"} && !$sim->{domain}{"$ca web-vm"}, 'no guest is left on either host');
    ok(!$sim->{mirror}{"$cb web-vm-root"} && !$sim->{mirror}{"$ca web-vm-root"}, 'no mirror is left on either host');
    is_deeply(MoveFixture::exports_of($f, 'sch-001'), [], 'no export is left on sch-001');
    is_deeply(MoveFixture::exports_of($f, 'sch-002'), [], 'nor on sch-002');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_web'), 'and the record is gone');
}

done_testing;
