#!/usr/bin/env perl
# hps-workload drain on a compute host with no storage pool (HPS::Workload::Drain, HPS::Workload::Move; docs/WORKLOADS.md
# "Drain and undrain"). Suspend saves a guest's memory to the host's pool, so a running guest of class 1 to 3 on a host
# with no pool cannot be suspended: drain stops its workload cleanly, moves it with HPS::Workload::Move and starts it on the
# new host. Covered: the plan and the dry run, the order of the node calls, the drain record, undrain, a host with a pool as
# before, the host chosen (never a draining host, the allocation, needs, apart_from), every way a workload is left (never
# stopped, stopped and not moved, moved and not started), the whole workload as one unit, the run lock taken once, the
# node and class 4 rules, the entries an operator's move takes out of the drain record, and undrain of an entry whose
# workload is no longer on the host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;
use HPS::Workload::Drain;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
my $TCH = 'tch-001';

# these tests are of the move path (--no-migrate); t/391 is of drain choosing migrate first
sub drain   { my ($wl, $host, @a) = @_; return HPS::Workload::Drain::drain($wl, $host, no_migrate => 1, @a) }
sub undrain { my ($wl, $host, @a) = @_; return HPS::Workload::Drain::undrain($wl, $host, @a) }
sub mark    { my ($f, $host) = @_; my $m = MoveFixture::mac($f, $host); return $f->{reg}->host_exists($m, 'drain') ? $f->{reg}->host_get_json($m, 'drain') : undef }
sub calls   { my ($sim) = @_; return map { "$_->{mac} $_->{script}" } $sim->calls }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }
sub vms_state { my ($f, $n) = @_; my $r = MoveFixture::rec_of($f, $n); return { map { $_ => $r->{vms}{$_}{state} . '@' . $r->{vms}{$_}{host} } sort keys %{ $r->{vms} } } }

# A workload running on the thin host (no pool): defined while the allocation names that host alone, then the allocation
# is widened to the other hosts so that a move has somewhere to go.
sub widen { my ($f, %o) = @_; TenantFixture::alloc($f, 'acme', hosts => $o{hosts} // [ 'ca', 'cb', 'cc', $TCH ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20, %{ $o{alloc} // {} }); return }
sub thin {
    my ($f, $wl, $name, %o) = @_;
    TenantFixture::alloc($f, 'acme', hosts => [$TCH], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20, %{ $o{alloc} // {} });
    my $d = MoveFixture::tdefine($wl, $name, %o);
    $wl->run('create', $name);
    $wl->run('start', $name);
    widen($f, %o);
    return $d;
}
sub fresh { my ($f, $wl, $sim) = MoveFixture::setup(hosts => [$TCH]); $wl->{lock_wait} = 0; return ($f, $wl, $sim) }

#--- plan(): the rule on plain data
{
    my $g = sub { my ($w, $v, %o) = @_; return { workload => $w, vm => $v, class => 3, memory_mib => 512, node => undef, order => 0, no_pool => 1, %o } };
    my $p = HPS::Workload::Drain::plan([ $g->('a', 'a1'), $g->('a', 'a2', order => 1) ], no_migrate => 1);
    is_deeply([ map { $_->{action} } @$p ], [ 'move', 'move' ], 'guests of class 3 whose host has no pool: move, every VM of the workload');
    like($p->[0]{note}, qr/no storage pool to save memory to/, 'with the reason');
    ok(!defined $p->[0]{state_file_bytes_estimate}, 'and no state file estimate');
    $p = HPS::Workload::Drain::plan([ $g->('a', 'a1', class => 1) ], no_migrate => 1);
    is($p->[0]{action}, 'move', 'class 1 as well');
    $p = HPS::Workload::Drain::plan([ $g->('a', 'a1', no_pool => 0) ], no_migrate => 1);
    is($p->[0]{action}, 'suspend', 'a host with a pool: suspend, as before');
    $p = HPS::Workload::Drain::plan([ $g->('a', 'a1', class => 4) ], no_migrate => 1);
    is($p->[0]{action}, 'stop', 'class 4: stop, as before, with or without a pool');
    $p = HPS::Workload::Drain::plan([ $g->('n', 'n1', node => 'registered host x') ], no_migrate => 1);
    is($p->[0]{action}, 'stop', 'a node or infrastructure guest keeps its rule: stop');
    $p = HPS::Workload::Drain::plan([ $g->('m', 'm1', node => 'registered host x'), $g->('m', 'm2') ], no_migrate => 1);
    is_deeply([ sort map { "$_->{vm} $_->{action}" } @$p ], [ 'm1 stop', 'm2 suspend' ], 'a workload with a node guest is not moved: the others keep the suspend rule');
}

#--- the reproduction of 30 November 2026, on the old code: the guest is attempted and refused for want of a pool
# (this test file holds the new behaviour: the same host and workload now move; see the "behaviour" block)

#--- a host with a pool behaves exactly as today
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'old');
    $wl->run('start', 'old');
    $sim->reset;
    my $host = MoveFixture::def_of($wl, 'old')->{vms}[0]{compute_host};
    my $r = drain($wl, $host, dry_run => 1);
    is_deeply([ map { $_->{action} } @{ $r->{guests} } ], ['suspend'], 'a host with a pool: suspend');
    ok(!exists $r->{guests}[0]{move_to}, 'nothing about a move');
    $r = drain($wl, $host);
    is($r->{outcome}, 'drained', 'drained');
    is(MoveFixture::rec_of($f, 'old')->{vms}{'old-vm'}{state}, 'suspended', 'the guest is suspended, on its host');
    ok(!grep({ $_ eq 'vm-undefine' } scripts($sim)), 'nothing moved');
    is($r->{guests}[0]{action}, 'suspend', 'and the record says suspend');
}

#--- the dry run: each workload with action move, and where it would go
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    $sim->reset;
    my $before = $js->encode({ rec => MoveFixture::rec_of($f, 'web'), def => MoveFixture::def_of($wl, 'web') });
    my $r = drain($wl, $TCH, dry_run => 1);
    is($r->{outcome}, 'plan', 'dry run: plan');
    is($r->{exit}, 0, 'exit 0');
    is_deeply([ map { "$_->{workload}/$_->{vm} $_->{action}" } @{ $r->{guests} } ], ['web/web-vm move'], 'the workload with action move');
    is($r->{guests}[0]{move_to}, 'ca', 'and the host it would go to');
    ok(!exists $r->{guests}[0]{move_error}, 'no reason it cannot');
    is(scalar(() = $sim->calls), 0, 'no node is called');
    is(scalar(MoveFixture::events($f, qr/placed/)), 0, 'a dry run writes no event that says something was placed');
    ok(!mark($f, $TCH), 'the host is not marked');
    is($js->encode({ rec => MoveFixture::rec_of($f, 'web'), def => MoveFixture::def_of($wl, 'web') }), $before, 'nothing changed');
    my $text = HPS::Workload::Drain::render($r);
    like($text, qr{web/web-vm\s+class 3\s+move\s}, 'the text shows the action');
    like($text, qr/would go to ca/, 'and where it would go');
    # the reason it cannot be moved
    $f->{reg}->host_set(MoveFixture::mac($f, $_), 'powered_off_at', 1) for qw(ca cb cc);
    $r = drain($wl, $TCH, dry_run => 1);
    is($r->{outcome}, 'plan', 'still a plan');
    ok(!exists $r->{guests}[0]{move_to}, 'no host to go to');
    like($r->{guests}[0]{move_error}, qr/no host can take VM web \(room\): ca: powered off on purpose; cb: powered off on purpose; cc: powered off on purpose/, 'the reason, for each host');
    like(HPS::Workload::Drain::render($r), qr/cannot be moved now: no host can take VM web/, 'in the text too');
    is(scalar(() = $sim->calls), 0, 'still no node call');
}

#--- the behaviour: stop, move, start, the record, undrain
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    my $tm = MoveFixture::mac($f, $TCH);
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->reset;
    @{ $f->{log} } = ();
    my $r = drain($wl, $TCH);
    is(scalar(MoveFixture::events($f, qr/placed/)), 1, 'the pre-check wrote no "placed" event: only the real move did, once');
    is($r->{outcome}, 'drained', 'drained') or diag $js->encode($r);
    is($r->{exit}, 0, 'exit 0');
    ok($r->{ready_for_reboot}, 'ready for reboot');
    is_deeply([ map { "$_->{workload}/$_->{vm} $_->{action} $_->{result} $_->{moved_to}" } @{ $r->{guests} } ], ['web/web-vm move done ca'], 'one guest: moved to ca');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@ca' }, 'the workload runs on ca');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'ca', 'and its stored definition names ca');
    my @c = calls($sim);
    is((grep { $_ eq "$tm vm-stop" } @c), 1, 'it was stopped on the draining host');
    my ($stop, $undef, $start) = map { my $x = $_; (grep { $c[$_] =~ $x } 0 .. $#c)[0] } qr/\Q$tm\E vm-stop/, qr/\Q$tm\E vm-undefine/, qr/\Q$ca\E vm-start/;
    ok(defined $stop && defined $undef && defined $start && $stop < $undef && $undef < $start, 'in the order stop, move (vm-undefine), start on the new host');
    my ($stop_call) = grep { $_->{script} eq 'vm-stop' } $sim->calls;
    ok(!grep({ $_ eq '--force' } @{ $stop_call->{args} }), 'the stop was clean, never forced');
    my $m = mark($f, $TCH);
    is($m->{state}, 'drained', 'the host stays marked');
    is(scalar(@{ $m->{guests} }), 1, 'one entry');
    my $e = $m->{guests}[0];
    is_deeply([ @$e{qw(workload vm class action result moved_to)} ], [ 'web', 'web-vm', 3, 'move', 'done', 'ca' ], 'action move, result done, moved_to ca');
    ok(!exists $e->{error}, 'no error');
    like(HPS::Workload::Drain::render($r), qr/ok, moved to ca/, 'the text says where it went');
    ok((grep { /drain tch-001: move of web \(class 3\) ok: stopped, moved to ca and started there/ } @{ $f->{log} }), 'an event line for the guest');
    # undrain does not bring it back
    $sim->reset;
    my $dry = undrain($wl, $TCH, dry_run => 1);
    is($dry->{outcome}, 'plan', 'undrain dry run: plan');
    is_deeply([ map { "$_->{workload}/$_->{vm} $_->{action} to " . ($_->{moved_to} // '-') } @{ $dry->{guests} } ], ['web/web-vm none to ca'], 'the entry stays where it went');
    $r = undrain($wl, $TCH);
    is($r->{outcome}, 'undrained', 'undrain: undrained');
    is($r->{exit}, 0, 'exit 0');
    is_deeply([ map { "$_->{result}" } @{ $r->{guests} } ], ['done'], 'the entry is counted as done');
    like($r->{guests}[0]{note}, qr/drain moved the workload to ca, where it now runs; it is not brought back/, 'and says where the workload runs');
    like(HPS::Workload::Drain::render($r), qr/drain moved the workload to ca, where it now runs/, 'in the text too');
    ok(!mark($f, $TCH), 'the mark is gone');
    is(scalar(() = $sim->calls), 0, 'no node was called: nothing is brought back');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@ca' }, 'the workload still runs on ca');
}

#--- the run lock is taken once: a lock that is held by someone else is respected, and drain does not wait on itself
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    $sim->reset;
    my $held = $wl->_workload_lock('web');
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'a workload another operation holds: left');
    like($r->{guests}[0]{error}, qr/not moved and not stopped, the guest still runs: another operation on workload 'web' is running/, 'and says so');
    is(scalar(() = $sim->calls), 0, 'nothing was called');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@tch-001' }, 'it still runs where it was');
    undef $held;
    $r = drain($wl, $TCH);
    is($r->{outcome}, 'drained', 'with the lock free, with lock_wait 0: stop, move and start each took the held lock, none waited on it');
}

#--- never a draining host; the allocation's hosts only; needs; apart_from
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    for my $h (qw(ca cc)) { $f->{reg}->host_set(MoveFixture::mac($f, $h), 'drain', { state => 'drained', guests => [] }) }
    my $r = drain($wl, $TCH);
    is($r->{guests}[0]{moved_to}, 'cb', 'ca and cc are draining: it goes to cb');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@cb' }, 'and runs there');
}
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    widen($f, hosts => [ $TCH, 'cb' ]);
    my $r = drain($wl, $TCH);
    is($r->{guests}[0]{moved_to}, 'cb', 'only the allocation\'s hosts are candidates: ca and cc are not in it');
}
{
    my ($f, $wl, $sim) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [$TCH], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20, labels => ['gpu']);
    $f->{reg}->host_set(MoveFixture::mac($f, $TCH), 'labels', ['gpu']);
    MoveFixture::tdefine($wl, 'web', needs => ['gpu']);
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    widen($f, alloc => { labels => ['gpu'] });
    $f->{reg}->host_set(MoveFixture::mac($f, 'cc'), 'labels_audit', ['gpu=nvidia-a100-pcie-40gb']);
    my $dry = drain($wl, $TCH, dry_run => 1);
    is($dry->{guests}[0]{move_to}, 'cc', 'needs gpu: the dry run names the only host that carries it (a gpu=<model> counts)');
    my $r = drain($wl, $TCH);
    is($r->{guests}[0]{moved_to}, 'cc', 'and the drain goes there, not to ca (fewest VMs, first by name) which lacks the label');
}
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'db');    # the thin host
    $wl->run('stop', 'db');
    MoveFixture::stopped($wl, 'pad');    # ca by name order once the thin host is wide: see below
    my $pad = MoveFixture::def_of($wl, 'pad')->{vms}[0]{compute_host};
    thin($f, $wl, 'web', apart_from => ['pad']);
    is($pad, 'ca', 'pad is on ca, which is first by name');
    my $r = drain($wl, $TCH);
    is($r->{guests}[0]{moved_to}, 'cb', 'apart_from: not ca, which carries a VM of pad, though it is first by name');
}

#--- no host can take it: left running, never stopped
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    $f->{reg}->host_set(MoveFixture::mac($f, $_), 'drain', { state => 'drained', guests => [] }) for qw(ca cb cc);
    $sim->reset;
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'no host to go to: guests-left');
    is($r->{exit}, 5, 'exit 5');
    ok(!$r->{ready_for_reboot}, 'not ready for reboot');
    is($r->{guests}[0]{result}, 'left', 'the entry is left');
    like($r->{guests}[0]{error}, qr/^not moved and not stopped, the guest still runs: no host can take VM web \(room\): ca: draining; cb: draining; cc: draining/, 'it says which and why');
    is(scalar(() = $sim->calls), 0, 'it was never stopped: no node call');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@tch-001' }, 'it runs where it was');
    is_deeply($r->{still_running}, [ { workload => 'web', vm => 'web-vm', class => 3, error => $r->{guests}[0]{error} } ], 'still_running lists it');
    is(mark($f, $TCH)->{state}, 'guests-left', 'the record says guests-left');
    like(HPS::Workload::Drain::render($r), qr/drain INCOMPLETE: .*NOT ready for reboot; still running: web\/web-vm/, 'the text says so');
    # not room
    $f->{reg}->host_unset(MoveFixture::mac($f, $_), 'drain') for qw(ca cb cc);
    $MoveFixture::LIMIT{$_} = 100 for qw(ca cb cc);
    $sim->reset;
    $r = drain($wl, $TCH);
    like($r->{guests}[0]{error}, qr/exceed the 100 MiB it gives guests/, 'no room anywhere: left, with the figures');
    is(scalar(() = $sim->calls), 0, 'and still not stopped');
}

#--- the stop did not complete: left as it is, nothing moved
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    my $tm = MoveFixture::mac($f, $TCH);
    $sim->reset;
    $sim->fail_once($tm, 'vm-stop', 1);
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'the stop fails: guests-left');
    is($r->{exit}, 5, 'exit 5');
    ok(!$r->{ready_for_reboot}, 'a guest still running blocks the reboot');
    is(scalar(@{ $r->{still_running} }), 1, 'and is listed as still running');
    ok((grep { /drain tch-001: NOT ready for reboot, 1 guest\(s\) still running: web\/web-vm/ } @{ $f->{log} }), 'the node event says still running');
    like($r->{guests}[0]{error}, qr/^the clean stop did not complete, so the workload was not moved; it is left as it is/, 'the entry says the stop did not complete');
    ok(!grep({ $_ eq 'vm-undefine' || $_ eq 'vm-start' } scripts($sim)), 'nothing was moved or started');
    my ($stop) = grep { $_->{script} eq 'vm-stop' } $sim->calls;
    ok(!grep({ $_ eq '--force' } @{ $stop->{args} }), 'and the stop was not forced');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@tch-001' }, 'it runs where it was');
    is(mark($f, $TCH)->{guests}[0]{result}, 'left', 'the record: left');
}

#--- the stop worked and the move was refused: left stopped
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    my $tm = MoveFixture::mac($f, $TCH);
    $sim->reset;
    $sim->fail_once($tm, 'vm-status', 1);    # the old host does not answer the move's own question
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'the move is refused: guests-left');
    is($r->{exit}, 5, 'exit 5');
    ok($r->{ready_for_reboot}, 'a guest stopped on the draining host does not block the reboot');
    is_deeply($r->{still_running}, [], 'nothing is still running');
    is_deeply([ map { "$_->{workload}/$_->{vm}" } @{ $r->{not_moved} } ], ['web/web-vm'], 'it is listed as not moved');
    is($r->{guests}[0]{running}, 0, 'the entry says it is not running');
    like(HPS::Workload::Drain::render($r), qr/FAILED, stopped, not moved.*drain INCOMPLETE: stopped on tch-001, not moved: web\/web-vm\./s, 'the text says stopped, not "still running"');
    unlike(HPS::Workload::Drain::render($r), qr/still running|NOT ready/, 'and does not say still running');
    ok((grep { /state=failed drain tch-001: 1 guest\(s\) stopped on tch-001, not moved: web\/web-vm$/ } @{ $f->{log} }), 'the node event says stopped on the host, not moved');
    ok(!(grep { /drain tch-001: NOT ready for reboot/ } @{ $f->{log} }), 'and not NOT ready for reboot');
    ok((grep { /subject=web state=failed drain tch-001: move of web .*; it is stopped on tch-001, not moved$/ } @{ $f->{log} }), 'the workload event says so too');
    like($r->{guests}[0]{error}, qr/^stopped cleanly, but the move failed; the workload is left stopped on tch-001 .*: .*did not answer vm-status web-vm on tch-001 usably/, 'the entry says it was stopped and the move failed');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'stopped@tch-001' }, 'it is stopped, on the draining host');
    ok(!grep({ $_ eq 'vm-start' } scripts($sim)), 'and was not started anywhere');
    ok(!MoveFixture::rec_of($f, 'web')->{move_pending}, 'the record is not marked move_pending (nothing was changed)');
    is(mark($f, $TCH)->{guests}[0]{result}, 'left', 'the record: left');
}

#--- moved, and the start failed: the entry says so and names the new host
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->reset;
    $sim->fail_once($ca, 'vm-start', 1);
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'guests-left', 'the start fails: guests-left');
    is($r->{exit}, 5, 'exit 5');
    is($r->{guests}[0]{result}, 'moved-stopped', 'the result: moved-stopped');
    is($r->{guests}[0]{moved_to}, 'ca', 'it names the new host');
    like($r->{guests}[0]{error}, qr/^moved to ca, but the start on ca failed \(it is stopped there; hps-workload start web\): /, 'and says the start failed');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'stopped@ca' }, 'the workload is on ca, stopped');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'ca', 'with its definition on ca');
    is_deeply($r->{not_started}, [ { workload => 'web', vm => 'web-vm', class => 3, moved_to => 'ca', error => $r->{guests}[0]{error} } ], 'not_started lists it');
    ok($r->{ready_for_reboot}, 'the draining host has nothing of it left');
    ok((grep { /state=failed drain tch-001: 1 guest\(s\) moved but not started: web\/web-vm \(moved to ca, not started\)$/ } @{ $f->{log} }), 'the node event says moved to ca, not started');
    unlike(join("\n", grep { /drain tch-001/ } @{ $f->{log} }), qr/still running/, 'no event calls it still running');
    my $e = mark($f, $TCH)->{guests}[0];
    is_deeply([ @$e{qw(action result moved_to)} ], [ 'move', 'moved-stopped', 'ca' ], 'the record names ca');
    like(HPS::Workload::Drain::render($r), qr/moved to ca, NOT started.*moved but not started: web\/web-vm \(moved to ca, not started\)/s, 'the text says so');
    $r = undrain($wl, $TCH);
    is($r->{outcome}, 'undrained', 'undrain: nothing to bring back, mark cleared');
    like($r->{guests}[0]{note}, qr/not started there; it is stopped on ca \(hps-workload start web\)/, 'and it says where the workload is and what to do');
    ok(!mark($f, $TCH), 'the mark is gone');
}

#--- the workload is the unit: every VM of it on the host goes together
{
    my ($f, $wl, $sim) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [$TCH], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20);
    my $def = TenantFixture::tdef('pair');
    push @{ $def->{vms} }, { %{ $def->{vms}[0] }, name => 'pair-b', disks => [ { name => 'root', size => '10G' } ] };
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', 'pair', MoveFixture::js($def));
    $wl->define('pair', $text, as_tenant => 'acme');
    $wl->run('create', 'pair');
    $wl->run('start', 'pair');
    widen($f);
    $sim->reset;
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'drained', 'a workload of two VMs: drained') or diag $js->encode($r);
    is_deeply([ map { "$_->{vm} $_->{action} $_->{result} $_->{moved_to}" } @{ $r->{guests} } ], [ 'pair-b move done ca', 'pair-vm move done ca' ], 'both VMs, one move, one host')
        or diag $js->encode($r->{guests});
    is_deeply(vms_state($f, 'pair'), { 'pair-b' => 'running@ca', 'pair-vm' => 'running@ca' }, 'both run on ca');
    is(scalar(grep { $_ eq 'vm-undefine' } scripts($sim)), 2, 'each VM left the old host');
    is(scalar(@{ mark($f, $TCH)->{guests} }), 2, 'two entries, both move');
}

#--- an operator's workload (no tenant), no host with its network attached: left (t/387 has the moves)
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->{lock_wait} = 0;
    my $d = TenantFixture::odef('ops', undef, legs => [ { host => 'sch-001', iqn => 'iqn.2026-11.hps.lab:sch-001:ops', portal => '192.0.2.11', managed => JSON::PP::true } ]);
    $d->{vms}[0]{compute_host} = $TCH;
    $d->{vms}[0]{disks}[0]{legs} = [ map { +{ host => $_, iqn => "iqn.2026-11.hps.lab:$_:ops-root", portal => $_ eq 'sch-001' ? '192.0.2.11' : '192.0.2.12', managed => JSON::PP::true } } qw(sch-001 sch-002) ];
    $f->{reg}->host_set(MoveFixture::mac($f, $_), 'TYPE', 'TCH') for qw(ca cb cc);    # compute hosts, none with a network attached
    my $ok = eval { $wl->define('ops', $js->encode($d)); 1 };
    SKIP: {
        skip "the operator's remote-leg definition could not be built here: $@", 6 unless $ok;
        $wl->run('create', 'ops');
        $wl->run('start', 'ops');
        $sim->reset;
        my $r = drain($wl, $TCH);
        is($r->{outcome}, 'guests-left', "an operator's workload: guests-left");
        like($r->{guests}[0]{error}, qr/no host of the cluster can take workload 'ops': .*ca: it does not have the network mgmt attached/, 'the reason, for each host (changed 2026-12-01: drain now chooses for an operator\'s workload)');
        is(scalar(() = $sim->calls), 0, 'never stopped');
        is_deeply(vms_state($f, 'ops'), { 'ops-vm' => 'running@tch-001' }, 'it runs where it was');
        is($r->{exit}, 5, 'exit 5');
        is($r->{guests}[0]{action}, 'move', 'the action is move');
    }
}

#--- a disk that is not remote: the workload is left running, never stopped
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->{lock_wait} = 0;
    my $remote = sub { my ($n) = @_; return [ map { +{ host => $_, iqn => "iqn.2026-11.hps.lab:$_:$n", portal => ($_ eq 'sch-001' ? '192.0.2.11' : '192.0.2.12'), managed => JSON::PP::true } } qw(sch-001 sch-002) ] };
    my $d = TenantFixture::odef('mix', 'acme');
    $d->{vms}[0]{compute_host} = $TCH;
    $d->{vms}[0]{disks}[0]{legs} = $remote->('mix-a-root');
    my %b = %{ $d->{vms}[0] };
    $d->{vms}[1] = { %b, name => 'mix-b', compute_host => $TCH, disks => [ { name => 'root', size => '10G', legs => [ { host => $TCH, pool => 'lab' } ] } ] };
    my $ok = eval { $wl->define('mix', $js->encode($d)); $wl->run('create', 'mix'); $wl->run('start', 'mix'); 1 };
    SKIP: {
        skip "the mixed definition could not be built here: $@", 6 unless $ok;
        $sim->reset;
        my $r = drain($wl, $TCH);
        is($r->{outcome}, 'guests-left', 'a workload with a local disk leg: guests-left');
        is($r->{exit}, 5, 'exit 5');
        like($r->{guests}[0]{error}, qr/^not moved and not stopped, the guest still runs: .*has a leg on the compute host itself \(a local zvol in pool lab\)/, 'the reason: the disk cannot follow the guest');
        is(scalar(() = $sim->calls), 0, 'never stopped');
        is(MoveFixture::rec_of($f, 'mix')->{vms}{'mix-b'}{state}, 'running', 'the guests still run');
        is(mark($f, $TCH)->{guests}[0]{action}, 'move', 'the action was move');
    }
}

#--- class 4 stops, with no pool too (as before)
{
    my ($f, $wl, $sim) = fresh();
    thin($f, $wl, 'web');
    my $rec = MoveFixture::rec_of($f, 'web');
    $rec->{class} = 4;
    $f->{reg}->cluster_set('lab', 'workload_web', $rec);
    my $r = drain($wl, $TCH);
    is($r->{outcome}, 'drained', 'class 4: drained');
    is($r->{guests}[0]{action}, 'stop', 'stopped, not moved');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'stopped@tch-001' }, 'on its host');
    ok(!grep({ $_ eq 'vm-undefine' } scripts($sim)), 'nothing moved');
    $r = undrain($wl, $TCH);
    is_deeply(vms_state($f, 'web'), { 'web-vm' => 'running@tch-001' }, 'undrain starts it again, as before');
}

#--- hps-workload move takes the workload's entries out of the old host's drain record
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->{lock_wait} = 0;
    MoveFixture::tdefine($wl, 'web');
    MoveFixture::tdefine($wl, 'api');
    for my $n (qw(web api)) {
        $wl->run('create', $n);
        $wl->run('start', $n);
        my $rec = MoveFixture::rec_of($f, $n);
        $rec->{class} = 4;
        $f->{reg}->cluster_set('lab', "workload_$n", $rec);
    }
    my %h = map { $_ => MoveFixture::def_of($wl, $_)->{vms}[0]{compute_host} } qw(web api);
    # put both on one host so that one drain holds both entries
    my $host = $h{web};
    my $r;
    if ($h{api} ne $host) {
        $wl->run('stop', 'api');
        HPS::Workload::Move::move($wl, 'api', to => $host);
        $wl->run('start', 'api');
    }
    $r = drain($wl, $host);
    is($r->{outcome}, 'drained', 'class 4 workloads on one host: stopped by drain') or diag $js->encode($r);
    is(scalar(@{ mark($f, $host)->{guests} }), 2, 'two entries in the drain record');
    my $to = $host eq 'cb' ? 'cc' : 'cb';
    $sim->reset;
    my $mv = HPS::Workload::Move::move($wl, 'web', to => $to);
    ok($mv->{moved}, 'the operator moves web to another host');
    like(join("\n", @{ $mv->{notes} }), qr/removed 1 entry of web from the drain record of $host \(the host stays marked\)/, 'the move says it took the entry out');
    my $m = mark($f, $host);
    ok($m, 'the mark is still there');
    is_deeply([ map { $_->{workload} } @{ $m->{guests} } ], ['api'], 'only the other workload\'s entry is left');
    is($m->{state}, 'drained', 'and the state is untouched');
    $r = undrain($wl, $host);
    is($r->{outcome}, 'undrained', 'undrain: undrained');
    is_deeply([ map { "$_->{workload} $_->{action} $_->{result}" } @{ $r->{guests} } ], ['api start done'], 'it acts on api only');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => "stopped\@$to" }, 'web stays stopped on the host the operator chose');
    is_deeply(vms_state($f, 'api'), { 'api-vm' => "running\@$host" }, 'api is started again');
    # a host that is not marked: nothing to remove, nothing said
    $sim->reset;
    $wl->run('stop', 'api');
    my $mv2 = HPS::Workload::Move::move($wl, 'api', to => $to);
    ok(!grep({ /drain record/ } @{ $mv2->{notes} }), 'a host that is not marked: no note');
    ok(!mark($f, $host), 'and no mark made');
}

#--- undrain: an entry whose workload is no longer on the host is nothing to do, and says where it is
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->{lock_wait} = 0;
    MoveFixture::tdefine($wl, 'web');
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    my $rec = MoveFixture::rec_of($f, 'web');
    $rec->{class} = 4;
    $f->{reg}->cluster_set('lab', 'workload_web', $rec);
    my $host = MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host};
    drain($wl, $host);
    my $to = $host eq 'cb' ? 'cc' : 'cb';
    my $saved = mark($f, $host);
    HPS::Workload::Move::move($wl, 'web', to => $to);
    ok(!@{ mark($f, $host)->{guests} }, 'the move took the entry out');
    $f->{reg}->host_set(MoveFixture::mac($f, $host), 'drain', $saved);    # as a drain record written before this change would still hold it
    $wl->run('start', 'web');
    $sim->reset;
    my $dry = undrain($wl, $host, dry_run => 1);
    is($dry->{outcome}, 'plan', 'dry run: plan');
    my $r = undrain($wl, $host);
    is($r->{outcome}, 'undrained', 'undrain: undrained, not incomplete');
    is($r->{exit}, 0, 'exit 0');
    is_deeply([ map { $_->{result} } @{ $r->{guests} } ], ['skipped'], 'the entry is skipped');
    like($r->{guests}[0]{note}, qr/^the workload is no longer on $host; it now runs on $to, nothing to do here$/, 'and says where the workload is');
    is(scalar(() = $sim->calls), 0, 'no node was called');
    ok(!mark($f, $host), 'the mark is gone');
    is_deeply(vms_state($f, 'web'), { 'web-vm' => "running\@$to" }, 'the workload is untouched');
}

done_testing;
