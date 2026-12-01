#!/usr/bin/env perl
# The job kind state-push (ADR 0006): hps-state push with at most --json and --target NAME, 900 s, the work lane; the Perl and the
# Bash lists agree; and the kind end to end: queued through HPS::Jobs, taken by bin/hps-jobs, run as
# `hps-state push` against the real node scripts of the bootstrap layer, its result in done/ or failed/.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Jobs;
use HPS::Registry;
use HPS::Generation;
use HPS::State::Receive;
use StateCli;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $ROOT   = "$Bin/..";
my $RUNNER = "$ROOT/bin/hps-jobs";
my $TMP    = tempdir(CLEANUP => 1);

sub slurp { open(my $fh, '<:raw', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spit  { make_path($_[0] =~ s{/[^/]+\z}{}r); open(my $fh, '>:raw', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh; chmod 0755, $_[0] if $_[2] }

# --- the kind --------------------------------------------------------------------------------------
is(HPS::Jobs::validate('state-push'), undef, 'state-push with no argument is allowed');
for my $bad ([ 'state-push', 'x' ], [ 'state-push', '--force' ], [ 'state-push', '' ], [ 'state-push', 'bsl-a', 'bsl-b' ], [ 'state-push', '--root', '/x' ], [ 'state-push', '--target' ], [ 'state-push', '--target', 'a b' ], [ 'state-push', '--target', '-x' ], [ 'state-push', '--json', '--json' ], [ 'state-push', '--target', 'a', '--target', 'a' ]) {
    my $why = HPS::Jobs::validate(@$bad);
    like($why // '', qr/\Astate-push: (?:only --json and --target NAME are allowed|--target needs|--json given twice|--target a given twice)/, 'refused: ' . join(' ', map { "'$_'" } @$bad));
}
is_deeply([ HPS::Jobs::command('state-push', [], state => 'hs') ], [qw(hs push)], 'the command is hps-state push, an argument list');
is(HPS::Jobs::validate('state-push', '--json', '--target', 'bsl-001', '--target', '525400aabbcc'), undef, 'the options the operator API passes: --json and --target NAME');
is_deeply([ HPS::Jobs::command('state-push', [qw(--target bsl-001 --json)], state => 'hs') ], [qw(hs push --target bsl-001 --json)], '... reach the command');
is_deeply([ HPS::Jobs::command('state-push', []) ], [qw(hps-state push)], '... hps-state by default');
is(HPS::Jobs::timeout_for('state-push'), 900, 'it times out after 900 s');
is(HPS::Jobs::lane_of('state-push'), 'work', 'it runs in the work lane');
ok((grep { $_ eq 'state-push' } HPS::Jobs::kinds()), 'it is in the kind list');

# The Bash twin refuses and allows the same.
{
    my $lib = "$ROOT/lib/functions.d/jobs-functions.sh";
    my $v = sub { system('bash', '-c', 'source "$1"; shift; hps_job_validate "$@"', 'x', $lib, @_) >> 8 };
    is($v->('state-push'), 0, 'Bash hps_job_validate: state-push is allowed');
    is($v->('state-push', 'x'), 1, '... with a stray argument it is refused');
    is($v->('state-push', '--json', '--target', 'bsl-001', '--target', '525400aabbcc'), 0, '... --json and --target NAME are allowed');
    is($v->('state-push', '--target', 'a b'), 1, '... a target that is not a plain name is refused');
    is($v->('state-push', '--target', 'a', '--target', 'a'), 1, '... a target twice is refused');
    is($v->('state-push', '--root', '/x'), 1, '... --root is refused');
    is($v->('state-pushx'), 1, '... a name that only starts like it is not a kind');
}

# queued and running: what hps-state-sync looks at.
{
    my $j = HPS::Jobs->new(dir => "$TMP/q", now => do { my $c = 1_800_000_000; sub { $c++ } });
    $j->ensure_dirs;
    is_deeply([ $j->queued('state-push') ], [], 'queued: nothing');
    my $other = $j->submit('pairing-list');
    is_deeply([ $j->queued('state-push') ], [], 'queued: a job of another kind is not counted');
    my $id = $j->submit('state-push');
    my @q = $j->queued('state-push');
    is(scalar(@q), 1, 'queued: the job is found');
    like($q[0], qr/-\Q$id\E\.json\z/, '... by its file name');
    is_deeply([ $j->running('state-push') ], [], 'running: none while it is queued');
    my ($job) = $j->claim($q[0]);
    is_deeply([ $j->queued('state-push') ], [], 'queued: none once the runner has taken it');
    is(scalar($j->running('state-push')), 1, 'running: it is in run/');
    $j->finish($job, exit => 0, stdout => '', stderr => '');
    is_deeply([ $j->running('state-push') ], [], 'running: none once finished');
}

# --- end to end -----------------------------------------------------------------------------------------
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
spit("$cfg/blob.txt", join('', map { "line $_ of a file\n" } 1 .. 2000));
my $sc = StateCli::setup("$TMP/cli");
my $jobs = HPS::Jobs->new(dir => "$cfg/clusters/lab/jobs");
$jobs->ensure_dirs;

sub run_runner {
    my (%env) = @_;
    local %ENV = (PATH => $ENV{PATH}, HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db", HPS_JOBS_DIR => "$cfg/clusters/lab/jobs",
        %{ $sc->{env} }, %env);
    return scalar `$^X "$RUNNER" --once 2>&1`;
}
sub result { my ($id) = @_; return $jobs->result($id) }

my $id = $jobs->submit('state-push');
my $log = run_runner();
my $r = result($id);
ok($r, 'the runner finished the job') or diag $log;
is($r->{exit}, 0, '... exit 0') or diag explain $r;
is($r->{kind}, 'state-push', '... the kind');
like($r->{stdout}, qr/^bsl-a: sent \(generation \d+\)/m, '... its output has a line for each target');
like($r->{stdout}, qr/^bsl-b: sent/m, '... both');
like($log, qr/lane=work kind=state-push/, '... in the work lane');
my $g = HPS::Generation::current($cfg);
for my $mac ($A, $B) {
    is(HPS::State::Receive::status($sc->{state_root}->($mac))->{current}{generation}, $g, "$mac holds generation $g");
}
is(HPS::Generation::current($cfg), $g, 'the generation did not move: the job\'s records are uncounted');
ok(-e "$cfg/clusters/lab/jobs/done/$id.result.json", 'the result is in done/');

# A target that refuses: the job fails, the other target is good.
$reg->cluster_set('lab', 'K1', 'v');
make_path($sc->{state_root}->($A) . '/live');
spit($sc->{state_root}->($A) . '/live/.holder', "this host holds the IPS\n");
$id = $jobs->submit('state-push');
run_runner();
$r = result($id);
is($r->{exit}, 1, 'a target that refuses: the job exits 1') or diag explain $r;
like($r->{stdout}, qr/^bsl-a: failed: .*holds the IPS/m, '... and says which and why');
like($r->{stdout}, qr/^bsl-b: sent/m, '... the other one was sent');
ok(-e "$cfg/clusters/lab/jobs/failed/$id.result.json", '... the result is in failed/');

# The runner tells the command it is in a job.
{
    my $probe = "$TMP/probe-state";
    spit($probe, "#!/bin/bash\nprintf '%s\\n' \"\${HPS_RUNNER_JOB:-unset}\" > $TMP/probe.out\nexit 0\n", 1);
    my $jid = $jobs->submit('state-push');
    run_runner(HPS_STATE_CMD => $probe);
    is(result($jid)->{exit}, 0, 'a stand-in command runs as the job');
    is(slurp("$TMP/probe.out"), "$jid\n", '... and sees HPS_RUNNER_JOB as the job id');
}

done_testing;
