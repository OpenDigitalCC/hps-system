#!/usr/bin/env perl
# hps-workload restart <name> [--force]: stop, then start, each as the verb alone is (the same refusals
# and exit codes), stopping at the first half that does not end 0 and naming it. hps-tenant restart runs
# the same two steps (HPS::Workload::restart_steps).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;

$StorageFixture::NOW = time;
my $f   = StorageFixture::setup_workload();
my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");

local $ENV{HPS_CONFIG_BASE}         = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}     = "$f->{base}/system.db";
local $ENV{HPS_RUN_CMD}             = "$tmp/hps-run";
local $ENV{HPS_RESOURCES}           = $f->{base};
local $ENV{HPS_WORKLOAD_NO_SYSLOG}  = 1;
local $ENV{HPS_STORAGE_NO_SYSLOG}   = 1;
local $ENV{SHIM_DIR}                = $tmp;
local $ENV{SUDO_USER}               = 'tester';

sub cli {
    my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @_);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out, $err);
}
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; chomp @l; @l } : () }
sub reset_shim { unlink "$tmp/args" }
sub node_scripts { return map { (split ' ', $_)[2] // () } grep { /\bvm-(?:stop|start)\b/ } calls() }
sub state { return $f->{reg}->cluster_get_json('lab', 'workload_t0')->{state} }

# the steps are one definition, shared by both tools
is_deeply([ HPS::Workload::restart_steps() ], [ ['stop'], ['start'] ], 'restart_steps: stop, then start');
is_deeply([ HPS::Workload::restart_steps(force => 1) ], [ [ 'stop', '--force' ], ['start'] ], 'restart_steps --force: the stop half takes it');

# --- usage
my ($rc, $out, $err) = cli('restart');
is($rc, 2, 'restart without a name: usage (2)');
($rc, $out, $err) = cli('restart', 't0', '--vm', 't0-app');
is($rc, 2, 'restart --vm: usage (2)');
($rc, $out, $err) = cli('restart', 't0', '--json');
is($rc, 2, 'restart --json: usage (2)');
($rc, $out, $err) = cli('restart', 't0', 'extra');
is($rc, 2, 'restart with an extra argument: usage (2)');
($rc, $out, $err) = cli('restart', 't0', '--forget');
is($rc, 2, 'restart --forget: usage (2)');
($rc, $out, $err) = cli('start', 't0', '--force');
is($rc, 2, '--force on start is still usage (2)');
like($err, qr/--force is only for stop and restart/, 'and says where it belongs');

# --- a workload that does not exist: the refusal of stop, and start is not run
($rc, $out, $err) = cli('restart', 'ghost');
my ($rc_stop) = cli('stop', 'ghost');
is($rc, $rc_stop, "restart of an unknown workload ends as stop does ($rc_stop)");
is($rc, 4, 'not found (4)');
like($err, qr/restart ghost: stop refused \(exit 4\); nothing was stopped or started; start was not run/, 'names the half');

# --- created and running
($rc) = cli('create', 't0');
is($rc, 0, 'create ok') or diag $err;
($rc) = cli('start', 't0');
is($rc, 0, 'start ok');
reset_shim();
($rc, $out, $err) = cli('restart', 't0');
is($rc, 0, 'restart ok: exit 0') or diag $err;
my @ns = node_scripts();
my ($last_stop) = grep { $ns[$_] eq 'vm-stop' } reverse 0 .. $#ns;
my ($first_start) = grep { $ns[$_] eq 'vm-start' } 0 .. $#ns;
ok(defined $last_stop && defined $first_start && $last_stop < $first_start, 'every vm-stop comes before the first vm-start') or diag join "\n", calls();
like($out, qr/^stop ok: workload t0$/m, 'the stop half says what stop says');
like($out, qr/^start ok: workload t0$/m, 'the start half says what start says');
like($out, qr/\Arestart ok|\A.*\n(?:.*\n)*restart ok: workload t0\n\z/s, 'the last line is restart ok');
unlike($out . $err, qr/failed|refused|denied|error/i, 'a good restart carries no severity word');
is(state(), 'running', 'the record is running');
ok(!(grep { / --force/ } calls()), 'no --force unless asked');

# --- --force goes to the stop half only
reset_shim();
($rc, $out, $err) = cli('restart', 't0', '--force');
is($rc, 0, 'restart --force ok');
my @stops = grep { /\bvm-stop\b/ } calls();
my @starts = grep { /\bvm-start\b/ } calls();
ok(@stops && !grep({ !/--force/ } @stops), 'vm-stop got --force');
ok(@starts && !grep({ /--force/ } @starts), 'vm-start did not');

# --- the stop half fails: start is not run, the exit code is stop's
{
    reset_shim();
    local $ENV{FAKE_NODE_EXIT_vm_stop} = 1;
    my ($src) = cli('stop', 't0');
    ok($src != 0, "stop alone fails ($src)");
    reset_shim();
    ($rc, $out, $err) = cli('restart', 't0');
    is($rc, $src, "restart exits with the code stop gives ($src)");
    like($err, qr/restart t0: stop failed \(exit $src\); nothing was stopped or started; start was not run/, 'names the stop half');
    ok(!(grep { /\bvm-start\b/ } calls()), 'vm-start was not called');
}

# --- the start half fails: the code is start's and the message says stop was done
{
    ($rc) = cli('stop', 't0');
    local $ENV{FAKE_NODE_EXIT_vm_start} = 3;
    my ($src) = cli('start', 't0');
    ok($src != 0, "start alone fails ($src)");
    ($rc) = cli('stop', 't0');
    ($rc, $out, $err) = cli('restart', 't0');
    is($rc, $src, "restart exits with the code start gives ($src)");
    like($err, qr/restart t0: start (?:failed|refused) \(exit $src\); stop done$/m, 'names the start half and that stop was done');
    unlike($err, qr/start was not run/, 'and does not say start was not run');
}

# --- dry run: both halves, nothing sent
{
    reset_shim();
    ($rc, $out, $err) = cli('restart', 't0', '--dry-run');
    is($rc, 0, 'restart --dry-run: exit 0');
    like($out, qr/Dry run: stop t0.*Dry run: start t0/s, 'both halves are shown');
    is(scalar(() = node_scripts()), 0, 'no node call that changes anything');
}

# --- hps-tenant restart runs the same steps
{
    my $src = do { local $/; open(my $h, '<', "$Bin/../bin/hps-tenant") or die; <$h> };
    like($src, qr/HPS::Workload::restart_steps/, 'hps-tenant takes its steps from HPS::Workload::restart_steps');
    unlike($src, qr/qw\(stop start\)/, 'and has no list of its own');
}

done_testing;
