#!/usr/bin/env perl
# The timer of the copy of the IPS state (docs/STATE.md, "The timer"): HPS::State::Sync::once and
# bin/hps-state-sync. A pass with no target does nothing and says nothing; in step it queues nothing; behind
# it queues one state-push job; a job already queued or running is not doubled; a target behind for more than
# three intervals gets the issue state-lag, resolved when it holds the generation again.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use POSIX ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::Jobs;
use HPS::Issues;
use HPS::State;
use HPS::State::Sync;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
local $ENV{HPS_ISSUES_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $NOW = 1_800_000_000;

# --- the interval -----------------------------------------------------------------------------------------
{
    my $i = sub { my ($v) = @_; return [ HPS::State::Sync::interval(sub { $v }) ] };
    is_deeply($i->(undef), [15], 'unset: 15');
    is_deeply($i->(''), [15], 'empty: 15');
    is_deeply($i->('30'), [30], '30 is used');
    is_deeply($i->(' 20 '), [20], 'surrounding space is ignored');
    is_deeply($i->('5'), [5], '5 is the least');
    is_deeply($i->('3600'), [3600], '3600 is the most');
    for my $bad ('4', '3601', '0', '-5', 'x', '1.5', '10 s') {
        my $r = $i->($bad);
        is($r->[0], 15, "'$bad': 15 is used");
        like($r->[1] // '', qr/ips_state_sync_seconds='\Q$bad\E' is not a whole number of seconds from 5 to 3600; using 15/, '... with a warning');
    }
    is_deeply([ HPS::State::Sync::interval(sub { die "no registry\n" }) ], [15], 'a getter that dies: 15');
}

# --- the world ---------------------------------------------------------------------------------------------------
my $base = "$TMP/srv/hps-config";
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->host_set('525400000001', TYPE => 'SCH');
$reg->host_set('525400000001', HOSTNAME => 'sch-001');
$reg->host_set('525400000001', ctrl_exec_paired_at => 1799999000);
my $jobs = HPS::Jobs->new(dir => "$base/clusters/lab/jobs", now => sub { $NOW });
$jobs->ensure_dirs;
my @log;
my $logger = sub { push @log, "$_[0] $_[1]" };
my $issues = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => $logger);
my ($A, $B) = ('525400000011', '525400000012');
sub once { return HPS::State::Sync::once(registry => $reg, jobs => $jobs, issues => $issues, interval => 15, now => sub { $NOW }, logger => $logger, @_) }
sub gen { HPS::Generation::current($base) }
sub drain_jobs { for my $n ($jobs->pending) { my ($j) = $jobs->claim($n); unlink $jobs->sub_dir('run') . "/$n" if $j } }
sub issue_keys { return sort map { $_->{key} } $issues->list }

# --- no target ----------------------------------------------------------------------------------------------------
my $before_files = join ',', sort map { s{.*/}{}r } glob("$base/clusters/lab/jobs/new/*");
my $r = once();
is($r->{action}, 'none', 'no target: nothing to do');
is(scalar(@log), 0, '... and nothing is logged');
is_deeply([ $jobs->pending ], [], '... and nothing is queued');
is_deeply([ issue_keys() ], [], '... and no issue is opened');

# --- in step ---------------------------------------------------------------------------------------------------------
for my $m ([ $A, 'bsl-a' ], [ $B, 'bsl-b' ]) {
    $reg->host_set($m->[0], TYPE => 'BSL');
    $reg->host_set($m->[0], HOSTNAME => $m->[1]);
    $reg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
}
my $g = gen();
sub confirm { my ($mac, $gen) = @_; HPS::State::record_put($reg, $mac, { generation => $gen, content_sha256 => 'a' x 64, confirmed_at => $NOW }) }
confirm($A, $g);
confirm($B, $g);
$r = once();
is($r->{action}, 'in-step', 'every target holds the generation: in step');
is(scalar(@log), 0, '... nothing is logged');
is_deeply([ $jobs->pending ], [], '... nothing is queued');
is(gen(), $g, '... and the pass did not move the counter');

# --- behind ------------------------------------------------------------------------------------------------------------
$reg->cluster_set('lab', 'K1', 'v');
my $g1 = gen();
cmp_ok($g1, '>', $g, 'the counter moved');
$r = once();
is($r->{action}, 'queued', 'both targets are behind: a job is queued');
is_deeply($r->{behind}, [ 'bsl-a', 'bsl-b' ], '... the targets behind');
my @q = $jobs->queued('state-push');
is(scalar(@q), 1, '... one job');
like($q[0], qr/-\Q$r->{job}\E\.json\z/, '... the one the pass named');
is(scalar(@log), 1, '... one line is logged');
like($log[0], qr/^info .*HPS-EVENT pri=info kind=job subject=state-push state=requested .*bsl-a, bsl-b not at generation $g1; queued job $r->{job}/, '... an event line that says what and why');

# --- a job is already queued or running ----------------------------------------------------------------------------------
@log = ();
$r = once();
is($r->{action}, 'job-active', 'a job is queued already: none is added');
is(scalar($jobs->queued('state-push')), 1, '... still one');
is(scalar(@log), 0, '... nothing is logged');
my ($job) = $jobs->claim($q[0]);
$r = once();
is($r->{action}, 'job-active', 'the job is running: none is added');
is(scalar($jobs->queued('state-push')), 0, '... none is queued');
$jobs->finish($job, exit => 1, stdout => '', stderr => 'failed');
$r = once();
is($r->{action}, 'queued', 'the job ended and the targets are still behind: the next pass queues one again');
drain_jobs();

# --- one target behind ----------------------------------------------------------------------------------------------------------
confirm($A, $g1);
$r = once();
is_deeply($r->{behind}, ['bsl-b'], 'only the target that is behind is named');
is($r->{action}, 'queued', '... a job is queued');
drain_jobs();

# --- a target that has no record at all: behind ----------------------------------------------------------------------------------
unlink "$base/clusters/lab/hosts/$A.db/state_generation.json";
$r = once();
is_deeply($r->{behind}, [ 'bsl-a', 'bsl-b' ], 'a target with no record is behind');
drain_jobs();
confirm($A, $g1);

# --- the lag issue ---------------------------------------------------------------------------------------------------------------------
{
    my $t0 = $NOW;
    my $rec = HPS::State::record_get($reg, $B);
    is($rec->{behind_since}, $t0, 'a target seen behind has the time of the first sighting');
    is(scalar(@{ [ issue_keys() ] }), 0, 'no issue yet');
    $NOW = $t0 + 40;
    my $x = once();
    is_deeply($x->{opened}, [], 'behind for 40 s (under three intervals of 15 s): no issue');
    $NOW = $t0 + 46;
    $x = once();
    is_deeply($x->{opened}, ['bsl-b'], 'behind for 46 s (over three intervals of 15 s): the issue is opened');
    is_deeply([ issue_keys() ], ['state-lag:bsl-b'], '... keyed by the target');
    my ($is) = $issues->list;
    like($is->{summary}, qr/bsl-b holds generation \d+ of the IPS state, the boot server is at $g1/, '... the summary names both generations');
    like($is->{trail}[0]{detail}, qr/behind for 46 s, more than 3 intervals of 15 s/, '... and the trail the age');
    is($is->{severity}, 'warning', '... a warning');
    is($is->{fields}{current}, $g1, '... the fields hold the two generations');
    $NOW += 15;
    $x = once();
    is_deeply($x->{opened}, [], 'the next pass does not open it again');
    is(scalar($issues->list), 1, '... one issue');
    # The push fails once, then the target confirms.
    HPS::State::record_put($reg, $B, { %{ HPS::State::record_get($reg, $B) }, last_error => 'boom', failed_at => $NOW });
    confirm($B, gen());    # opening the issue moved the counter
    $x = once();
    is_deeply($x->{resolved}, ['bsl-b'], 'the target confirms the generation: the issue is resolved');
    is_deeply([ issue_keys() ], [], '... and no issue is open');
    cmp_ok(gen(), '>', $g1, '... and the resolution moved the counter (every write of an issue does)');
    my ($all) = grep { $_->{key} eq 'state-lag:bsl-b' } $issues->all;
    is($all->{state}, 'resolved', '... the record is kept, resolved');
    is($all->{resolution}{by}, 'monitor', '... by the monitor');
    # A later lag is a new issue that names the old one.
    $reg->cluster_set('lab', 'K2', 'v');
    $x = once();
    drain_jobs();
    $NOW += 100;
    $x = once();
    is_deeply($x->{opened}, [ 'bsl-a', 'bsl-b' ], 'a later lag opens an issue again');
    my @open = grep { $_->{state} ne 'resolved' && $_->{key} eq 'state-lag:bsl-b' } $issues->all;
    ok($open[0]{previous}, '... that names the earlier one');
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{resolved}, [ 'bsl-a', 'bsl-b' ], 'both resolved');
}

# --- a lag that began before the last confirmation does not count from before it ----------------------------------------------------
{
    $reg->cluster_set('lab', 'K3', 'v');
    my $t = $NOW + 1000;
    $NOW = $t;
    HPS::State::record_put($reg, $A, { generation => 1, content_sha256 => 'a' x 64, confirmed_at => $t - 5000, behind_since => $t - 4000 });
    my $x = once();
    is_deeply($x->{opened}, [ 'bsl-a' ], 'a target behind for an hour is a lag, one that has just fallen behind is not');
    drain_jobs();
}

# --- frozen: the push is queued, issues are left to the first pass after the thaw ----------------------------------------------------
{
    use HPS::Freeze;
    drain_jobs();
    $reg->cluster_set('lab', 'K4', 'v');
    my $x = once();    # records when each target was first seen behind
    drain_jobs();
    $NOW += 1000;
    HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => $NOW);
    ok(HPS::Freeze::info($base), 'the state is frozen');
    my $k = join ',', issue_keys();
    $x = eval { once() };
    ok($x, 'frozen, both targets behind for far more than three intervals: the pass does not die') or diag($@);
    is($x->{action}, 'queued', '... and queues the push') if $x;
    is_deeply($x->{opened}, [], '... opens no issue') if $x;
    is(join(',', issue_keys()), $k, '... and no issue is written');
    is_deeply($x->{errors}, [], '... and reports no error') if $x;
    is(scalar($jobs->queued('state-push')), 1, '... one state-push job is in the queue');
    drain_jobs();

    # after the thaw the next pass opens the issues as before
    HPS::Freeze::thaw($base);
    $x = once();
    is_deeply($x->{opened}, ['bsl-b'], 'thawed: the next pass opens the issue that the frozen pass left (bsl-a has one open from before)');
    is_deeply([ issue_keys() ], [ 'state-lag:bsl-a', 'state-lag:bsl-b' ], '... both are open');
    drain_jobs();

    # an open issue for a level target, frozen: no die, and the target after it is still handled
    confirm($A, gen());
    HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => $NOW);
    confirm($A, gen());    # the freeze moved the counter
    my @open_before = issue_keys();
    $x = eval { once() };
    ok($x, 'frozen, an issue is open for a level target: the pass does not die') or diag($@);
    is_deeply($x->{resolved}, [], '... resolves nothing') if $x;
    is_deeply($x->{behind}, ['bsl-b'], '... and still looks at the target after it') if $x;
    is($x->{action}, 'queued', '... and queues the push for it') if $x;
    is_deeply([ issue_keys() ], \@open_before, '... the issue stays open');
    drain_jobs();
    HPS::Freeze::thaw($base);
    confirm($A, gen());
    $x = once();
    is_deeply($x->{resolved}, ['bsl-a'], 'thawed: the next pass resolves the issue as before');
    drain_jobs();

    # an issue call that dies for another reason does not stop the pass before the queue step
    {
        package BoomIssues;
        sub new { bless {}, shift }
        sub find_open { return undef }
        sub open_issue { die "disk full\n" }
        sub resolve_key { die "disk full\n" }
    }
    @log = ();
    $x = once(issues => BoomIssues->new);
    is($x->{action}, 'queued', 'an issue write that dies: the pass still queues the push');
    is(scalar(@{ $x->{errors} }), 1, '... and reports the error in the result');
    like($x->{errors}[0], qr/cannot open state-lag:bsl-b: disk full/, '... naming the issue and the cause');
    ok(scalar(grep { /state=failed .*cannot open state-lag:bsl-b: disk full/ } @log), '... and logs it');
    is_deeply($x->{opened}, [], '... and it is not counted as opened');
    drain_jobs();
    confirm($A, gen());
    confirm($B, gen());
    once();    # resolves what is open
}

# --- a new active instance: a target it has never pushed to, started frozen ------------------------------------------------------------------
# The record of a target is not part of the copy, so after a takeover or a move the new boot server has none for the other host. While frozen its
# lag is not counted; the clock starts at the first pass after the thaw, and the issue needs more than three intervals from there.
{
    my $C = '525400000013';
    $reg->host_set($C, TYPE => 'BSL');
    $reg->host_set($C, HOSTNAME => 'bsl-c');
    $reg->host_set($C, ctrl_exec_paired_at => 1799999000);
    confirm($A, gen());
    confirm($B, gen());
    $NOW += 10000;
    HPS::Freeze::freeze($base, by => 'tester', reason => 'move', now => $NOW);
    confirm($A, gen());
    confirm($B, gen());
    my $x = once();
    is_deeply($x->{behind}, ['bsl-c'], 'frozen start: the target with no record is behind');
    is($x->{action}, 'queued', '... and its push is queued');
    ok(!defined HPS::State::record_get($reg, $C)->{behind_since}, '... but the lag is not counted: no time is recorded while frozen');
    $NOW += 1000;
    $x = once();
    is_deeply($x->{opened}, [], 'frozen for a long time: no issue');
    drain_jobs();
    HPS::Freeze::thaw($base);
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{opened}, [], 'the first pass after the thaw: no state-lag issue yet, though the start was long ago');
    is(HPS::State::record_get($reg, $C)->{behind_since}, $NOW, '... the lag counts from this pass');
    drain_jobs();
    $NOW += 46;
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{opened}, ['bsl-c'], 'more than three intervals after the thaw with no push confirmed: the issue is opened');
    confirm($C, gen());
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{resolved}, ['bsl-c'], 'and it is resolved when the target holds the generation');
    drain_jobs();
}

# --- a host that stops being a target: the host key ips_state_target off -----------------------------------------------------------------
# The issue state-lag opened for it while it was one is resolved by the next pass (not while frozen); it is not queued for any more.
{
    my $C = '525400000013';
    $reg->cluster_set('lab', 'K9', 'v');
    confirm($A, gen());
    confirm($B, gen());
    my $x = once();
    drain_jobs();
    $NOW += 100;
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{opened}, ['bsl-c'], 'a target that refuses every copy: the issue is open');
    drain_jobs();
    ok((grep { $_ eq 'state-lag:bsl-c' } issue_keys()), '... state-lag:bsl-c');
    $reg->host_set($C, 'ips_state_target', 'off');
    HPS::Freeze::freeze($base, by => 'tester', reason => 'check', now => $NOW);
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{resolved}, [], 'frozen: the issue of a host that is not a target is left alone');
    ok((grep { $_ eq 'state-lag:bsl-c' } issue_keys()), '... still open');
    HPS::Freeze::thaw($base);
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{resolved}, ['bsl-c'], 'thawed: the host is no target, its issue is resolved');
    ok(!(grep { $_ eq 'state-lag:bsl-c' } issue_keys()), '... and no state-lag issue is open for it');
    ok(!(grep { $_ eq 'bsl-c' } @{ $x->{behind} }), '... it is not behind: it is not looked at');
    my ($res) = grep { $_->{key} eq 'state-lag:bsl-c' && $_->{state} eq 'resolved' } $issues->all;
    is($res->{resolution}{by}, 'monitor', '... resolved by the monitor');
    confirm($A, gen());
    confirm($B, gen());
    $x = once();
    is_deeply($x->{resolved}, [], 'the next pass has nothing to resolve');
    ok(!(grep { $_ eq 'bsl-c' } @{ $x->{behind} }), '... and bsl-c is never behind');
    $reg->host_unset($C, 'ips_state_target');
    confirm($C, gen());
    once();
}

# --- the command line ----------------------------------------------------------------------------------------------------------------------
{
    my $dir = "$TMP/cli";
    my $cfg = "$dir/srv/hps-config";
    make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
    my $r2 = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
    $r2->system_set('ACTIVE_CLUSTER', 'lab');
    my $j2 = HPS::Jobs->new(dir => "$cfg/clusters/lab/jobs");
    $j2->ensure_dirs;
    my $loglines = "$dir/logger.out";
    open(my $lg, '>', "$dir/logger") or die;
    print {$lg} "#!/bin/bash\necho \"\$*\" >> $loglines\n";
    close $lg;
    chmod 0755, "$dir/logger";
    my $run = sub {
        my (@cmd) = @_;
        my $f = "$dir/io";
        my $pid = fork() // die;
        if (!$pid) {
            open(STDOUT, '>', "$f.out");
            open(STDERR, '>', "$f.err");
            %ENV = (PATH => $ENV{PATH}, HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db", HPS_STATE_SYNC_LOGGER => "$dir/logger",
                HPS_STATE_NO_SYSLOG => 1, HPS_ISSUES_NO_SYSLOG => 1);
            exec($^X, "$Bin/../bin/hps-state-sync", @cmd) or exit 127;
        }
        waitpid($pid, 0);
        my $slurp = sub { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> };
        return ($? >> 8, $slurp->("$f.out"), $slurp->("$f.err"));
    };
    my ($rc, $out, $err) = $run->('once');
    is($rc, 0, 'hps-state-sync once with no target: exit 0');
    is($out . $err, '', '... says nothing');
    ok(!-e $loglines, '... logs nothing');
    is(scalar($j2->pending), 0, '... queues nothing');
    for my $m ([ $A, 'bsl-a' ]) {
        $r2->host_set($m->[0], TYPE => 'BSL');
        $r2->host_set($m->[0], HOSTNAME => $m->[1]);
        $r2->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
    }
    ($rc, $out, $err) = $run->('once');
    is($rc, 0, 'with a target that is behind: exit 0');
    like($out, qr/^hps-state-sync: queued \(behind: bsl-a\)$/m, '... says it queued a job');
    is(scalar($j2->queued('state-push')), 1, '... one state-push job is in the queue');
    like(do { open(my $fh, '<', $loglines) or die; local $/; <$fh> }, qr/HPS-EVENT pri=info kind=job subject=state-push state=requested/, '... and the event line went to the logger');
    ($rc, $out) = $run->('once');
    like($out, qr/job-active/, 'a second pass finds the job and adds none');
    is(scalar($j2->queued('state-push')), 1, '... still one');
    ($rc) = $run->('frobnicate');
    is($rc, 2, 'an unknown command: usage, 2');
    ($rc) = $run->('once', '--max-ticks', 3);
    is($rc, 2, '--max-ticks is for loop');
    ($rc) = $run->('loop', '--max-ticks', 1);
    is($rc, 0, 'loop --max-ticks 1: one pass, exit 0');

    # TERM ends the loop.
    my $pid = fork() // die;
    if (!$pid) {
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', '/dev/null');
        %ENV = (PATH => $ENV{PATH}, HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db", HPS_STATE_SYNC_LOGGER => "$dir/logger");
        exec($^X, "$Bin/../bin/hps-state-sync", 'loop') or exit 127;
    }
    select(undef, undef, undef, 1.5);
    kill 'TERM', $pid;
    my $end = time + 10;
    my $w = 0;
    while (time < $end) { $w = waitpid($pid, POSIX::WNOHANG()); last if $w == $pid; select(undef, undef, undef, 0.2) }
    is($w, $pid, 'TERM ends the loop within seconds');
    is($? >> 8, 0, '... cleanly, exit 0');
    kill 'KILL', $pid if $w != $pid;
}

done_testing;
