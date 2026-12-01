#!/usr/bin/env perl
# A target that answers and then refuses is not sent a full pack on every pass (docs/STATE.md, "Back-off"): the
# record keeps the number of consecutive refusals and the time of the next try, which doubles from one interval
# to 300 seconds; a confirmation or a different reason starts again; hps-state status shows when the next try is
# due; an operator who names the target, and a key that is waiting, are not held back; the timer does not queue a
# job for targets that are all waiting.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::Jobs;
use HPS::Issues;
use HPS::State;
use HPS::State::Sync;
use HPS::State::KeyWait;
use StateNodes;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $NOW = 1_800_000_000;

my $src = "$TMP/srv";
my $cfg = "$src/hps-config";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my ($A, $B) = ('525400000011', '525400000012');
for my $m ([ $A, 'bsl-a' ], [ $B, 'bsl-b' ]) {
    $reg->host_set($m->[0], TYPE => 'BSL');
    $reg->host_set($m->[0], HOSTNAME => $m->[1]);
    $reg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
}
my $nodes = StateNodes->new(base => "$TMP/nodes");
sub gen { HPS::Generation::current($cfg) }
sub rec { HPS::State::record_get($reg, $_[0]) }
sub run_push { my (%o) = @_; return HPS::State::push_all(registry => $reg, runner => $nodes, root => $src, sender => 't', tmpdir => $TMP, interval => 15, now => sub { $NOW }, lock_wait => 1, %o) }
sub of { my ($res, $n) = @_; my ($r) = grep { $_->{name} eq $n } @{ $res->{results} }; return $r }

# --- the delay -----------------------------------------------------------------------------------------------------
is_deeply([ map { HPS::State::backoff_delay(15, $_) } 1 .. 8 ], [ 15, 30, 60, 120, 240, 300, 300, 300 ], 'the delay doubles from one interval and stops at 300 s');
is_deeply([ map { HPS::State::backoff_delay(60, $_) } 1 .. 4 ], [ 60, 120, 240, 300 ], '... from a longer interval too');
is(HPS::State::backoff_delay(3600, 1), 300, '... never above 300 s');

# --- a target that refuses ------------------------------------------------------------------------------------------
my $refusal = 'refused: this host holds the IPS (live/.holder exists); it never receives a copy';
$nodes->refuse($A, 'begin', $refusal, 1);
my $g_before = gen();
my $res = run_push();
is(of($res, 'bsl-a')->{state}, 'failed', 'the first refusal is a failure');
is(of($res, 'bsl-b')->{state}, 'sent', '... the other target is sent');
my $r = rec($A);
is($r->{refusals}, 1, '... counted once');
is($r->{next_try_at}, $NOW + 15, '... the next try is one interval away');
is($r->{refusal_reason}, $refusal, '... and the reason is kept');
is(gen(), $g_before, 'the record moves nothing');

my $begins = sub { $nodes->count_action($A, 'begin') };
my $t0 = $NOW;
$NOW = $t0 + 5;
$nodes->reset_calls;
$res = run_push();
is(of($res, 'bsl-a')->{state}, 'skipped', 'five seconds later the target is skipped');
like(of($res, 'bsl-a')->{text}, qr/backing off after 1 refusal: next try in 10 s; it said: refused: this host holds the IPS/, '... with the time left and what it said');
is(scalar($nodes->calls_of($A)), 0, '... and it is not called at all, not even for its status');
ok(!$res->{ok}, '... the run is not ok: it does not hold the generation');
is(rec($A)->{refusals}, 1, '... the count is as it was');

my @expect = (15, 30, 60, 120, 240, 300, 300);
my $due = $t0 + 15;
for my $n (2 .. 7) {
    $NOW = $due;
    $nodes->reset_calls;
    $res = run_push();
    is(of($res, 'bsl-a')->{state}, 'failed', "refusal $n: tried again when it was due");
    $r = rec($A);
    is($r->{refusals}, $n, "... counted $n");
    is($r->{next_try_at}, $NOW + $expect[ $n - 1 ], "... the next try is $expect[$n-1] s away");
    $due = $r->{next_try_at};
}
is($nodes->count_action($A, 'chunk'), 0, 'nothing was sent in chunks to a target that refuses begin');

# --- the report ------------------------------------------------------------------------------------------------------------
{
    $NOW = $due - 100;
    my $rep = HPS::State::report(registry => $reg, root => $src, now => sub { $NOW });
    is($rep->{targets}[0]{refusals}, 7, 'the report: the refusals');
    is($rep->{targets}[0]{next_try_in}, 100, '... and the time to the next try');
    like(HPS::State::report_text($rep), qr/bsl-a .*\n  last error .*\n  refused 7 times in a row; next try in 100 s\n/, '... in the text');
    $rep = HPS::State::report(registry => $reg, root => $src, now => sub { $due + 1 });
    like(HPS::State::report_text($rep), qr/refused 7 times in a row; next try is due/, '... "due" once it has passed');
    ok(!defined $rep->{targets}[1]{next_try_in}, 'a target that never refused has none');
}

# --- an operator and a waiting key are not held back -------------------------------------------------------------------------
{
    $NOW = $due - 100;
    $nodes->reset_calls;
    $res = run_push(names => ['bsl-a']);
    is(of($res, 'bsl-a')->{state}, 'failed', 'hps-state push --target bsl-a ignores the back-off: the target is tried');
    is($begins->(), 1, '... it was called');
    $NOW += 1;
    $nodes->reset_calls;
    $res = run_push(force => 1);
    is(of($res, 'bsl-a')->{state}, 'failed', 'force: the same');
    is($begins->(), 1, '... it was called');
    $NOW += 1;
    $nodes->reset_calls;
    $res = run_push();
    is(of($res, 'bsl-a')->{state}, 'skipped', 'a run with no name still waits for the time the last one set');
}

# --- a different reason starts again; a failure that is no refusal leaves the count -----------------------------------------------
{
    my $before = rec($A)->{refusals};
    $nodes->refuse($A, 'begin', 'refused: generation 1 is held and the two states have the same generation and differ (a split)', 1);
    $NOW = rec($A)->{next_try_at};
    run_push();
    is(rec($A)->{refusals}, 1, 'another reason: the count starts again at 1');
    is(rec($A)->{next_try_at}, $NOW + 15, '... and so does the delay');
    my $keep = rec($A);
    $nodes->{down}{$A} = 1;
    $NOW = $keep->{next_try_at};
    $res = run_push();
    like(of($res, 'bsl-a')->{text}, qr/no registered agent/, 'a target that does not answer is a failure, not a refusal');
    is(rec($A)->{refusals}, 1, '... the count is as it was');
    is(rec($A)->{next_try_at}, $keep->{next_try_at}, '... and so is the time');
    delete $nodes->{down}{$A};
}

# --- the timer: no job for targets that all wait -------------------------------------------------------------------------------------
{
    $nodes->allow($A, 'begin');
    $nodes->refuse($B, 'begin', $refusal, 1);
    $reg->cluster_set('lab', 'K1', 'v');
    $NOW += 1000;
    my $jobs = HPS::Jobs->new(dir => "$cfg/clusters/lab/jobs", now => sub { $NOW });
    $jobs->ensure_dirs;
    my $issues = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => sub { });
    my $once = sub { HPS::State::Sync::once(registry => $reg, jobs => $jobs, issues => $issues, interval => 15, now => sub { $NOW }, logger => sub { }) };
    run_push(names => ['bsl-b']);    # bsl-b refuses (and records it); bsl-a is behind and not refusing
    my $x = $once->();
    is($x->{action}, 'queued', 'one target is behind and not waiting: a job is queued');
    for my $n ($jobs->pending) { my ($j) = $jobs->claim($n); unlink $jobs->sub_dir('run') . "/$n" if $j }
    run_push(names => ['bsl-a']);    # bsl-a is brought up to date by the operator
    is(rec($A)->{generation}, gen(), 'set up: bsl-a holds the generation');
    $x = $once->();
    is($x->{action}, 'backing-off', 'every target that is behind is waiting: no job is queued');
    is(scalar($jobs->queued('state-push')), 0, '... none in the queue');
    $NOW = rec($B)->{next_try_at} + 1;
    $x = $once->();
    is($x->{action}, 'queued', 'when its time has come, the pass queues a job');
    for my $n ($jobs->pending) { my ($j) = $jobs->claim($n); unlink $jobs->sub_dir('run') . "/$n" if $j }
    # A confirmation resets it.
    $nodes->allow($B, 'begin');
    $res = run_push();
    is(of($res, 'bsl-b')->{state}, 'sent', 'the target is fixed and sent');
    my $rb = rec($B);
    ok(!exists $rb->{refusals} && !exists $rb->{next_try_at} && !exists $rb->{refusal_reason}, 'a confirmation removes the count, the time and the reason');
}

# --- a key that waits asks for the copy now -----------------------------------------------------------------------------------------------
{
    $nodes->refuse($A, 'begin', $refusal, 1);
    $reg->cluster_set('lab', 'K2', 'v');
    run_push();
    ok(defined rec($A)->{next_try_at}, 'set up: bsl-a is backing off');
    my $seen;
    my $g = gen();
    my $e = eval {
        HPS::State::KeyWait::confirm(registry => $reg, generation => $g, in_job => 1,
            push => sub { $seen = rec($A)->{next_try_at}; return {} });
        1;
    };
    ok(!$e, 'the target still does not hold it: refused');
    ok(!defined $seen, 'but the back-off was cleared before the push, so the push tries it');
    ok(defined rec($A)->{refusals}, 'the count is kept');
}

done_testing;
