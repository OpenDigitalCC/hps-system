#!/usr/bin/env perl
# bin/hps-workload autostart: usage, --dry-run, --json, the exit code of each
# outcome and the text, against a shim hps-run whose vm-status says what
# FAKE_VM_STATE says.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Issues;

my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
{
    open(my $fh, '<', "$tmp/hps-run") or die;
    local $/;
    my $t = <$fh>;
    close $fh;
    $t =~ s/vm-status\) out="VM \$\{3\} running"/vm-status) out="VM \${3} \${FAKE_VM_STATE:-running}"/ or die 'shim changed';
    open($fh, '>', "$tmp/hps-run") or die;
    print {$fh} $t;
    close $fh;
}
local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{HPS_STORAGE_NO_SYSLOG}  = 1;
local $ENV{SHIM_DIR}               = $tmp;
local $ENV{SUDO_USER}              = 'tester';

sub cli {
    my ($f, @args) = @_;
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}       = $f->{base};
    my $q = join ' ', map {"'$_'"} ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @args);
    my $out = qx($q 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e> // '';
    return ($rc, $out, $err);
}
sub node_calls {
    return () unless -e "$tmp/args";
    open(my $h, '<', "$tmp/args") or die;
    my @l = grep { / vm-(?:stop|save|start|restore|status) / } <$h>;
    return map { / (vm-\S+) (\S+)/ ? "$1 $2" : () } @l;
}
sub reset_shim { unlink "$tmp/args"; return }
sub fleet {
    my ($f, $wl) = DrainFixture::setup();
    DrainFixture::make($f, $wl, 'plain', undef);
    DrainFixture::make($f, $wl, 'batch', 4);
    DrainFixture::make($f, $wl, 'core', 1);
    DrainFixture::make($f, $wl, 'off', 3, 'stopped');
    reset_shim();
    return ($f, $wl);
}

#--- usage
{
    my ($f) = fleet();
    my ($rc, $out, $err) = cli($f, 'autostart');
    is($rc, 2, 'autostart without a host: usage (2)');
    like($err, qr/host required/, 'says a host is required');
    like($err, qr/^  hps-workload autostart <host> \[--after-net-job <id>\] \[--after-job <id> \[--on-storage-arrival\]\] \[--dry-run\] \[--json\]/m, 'usage: the autostart line');
    is((cli($f, 'autostart', 'sch-001', 'extra'))[0], 2, 'an extra argument: usage');
    is((cli($f, 'autostart', 'sch-001', '--vm', 'x'))[0], 2, '--vm: usage');
    is((cli($f, 'autostart', 'sch-001', '--force'))[0], 2, '--force: usage');
    is((cli($f, 'autostart', 'sch-001', '--include-nodes'))[0], 2, '--include-nodes: usage');
    is((cli($f, 'autostart', 'sch-001', '--after-job', 'XYZ'))[0], 2, '--after-job that is no job id: usage');
    is((cli($f, 'autostart', 'sch-001', '--after-net-job', 'XYZ'))[0], 2, '--after-net-job that is no job id: usage');
    is((cli($f, 'start', 'plain', '--after-net-job', 'aaaa0001'))[0], 2, '--after-net-job on another verb: usage');
    is((cli($f, 'drain', 'sch-001', '--after-net-job', 'aaaa0001'))[0], 2, '--after-net-job on drain: usage');
    is((cli($f, 'autostart-retry', 'sch-001', '--after-job', 'aaaa0001', '--after-net-job', 'aaaa0002'))[0], 2, '--after-net-job on autostart-retry: usage');
    is((cli($f, 'start', 'plain', '--after-job', 'aaaa0001'))[0], 2, '--after-job on another verb: usage');
    is((cli($f, 'drain', 'sch-001', '--after-job', 'aaaa0001'))[0], 2, '--after-job on drain: usage');
    is((cli($f, 'autostart', 'bad host!'))[0], 2, 'a host that is no MAC or hostname: usage');
    is((cli($f, 'autostart', 'nohost'))[0], 4, 'a host the registry does not know: not found (4)');
    is(scalar(() = node_calls()), 0, 'none of these calls a node');
}

#--- dry run: the order, no node call, --json
{
    my ($f) = fleet();
    my ($rc, $out, $err) = cli($f, 'autostart', 'sch-001', '--dry-run');
    is($rc, 0, 'dry run: exit 0');
    like($out, qr/^Autostart sch-001 \(dry run: the order, nothing is sent or changed\):\n  core\/core-vm\s+class 1  would be checked and started if the node says it is not running\n  plain\/plain-vm\s+class 3 .*\n  batch\/batch-vm\s+class 4 /, 'class 1, 3, 4');
    like($out, qr/left as it is: off\/off-vm \(recorded stopped\)/, 'and what is left');
    is(scalar(() = node_calls()), 0, 'no node call');
    ($rc, $out) = cli($f, 'autostart', 'sch-001', '--dry-run', '--json');
    my $j = decode_json($out);
    is_deeply([ $rc, @$j{qw(op outcome dry_run mode)} ], [ 0, 'autostart', 'plan', 1, 'on' ], '--json: outcome plan');
    is_deeply([ map { $_->{vm} } @{ $j->{guests} } ], [qw(core-vm plain-vm batch-vm)], 'in order');
}

#--- real: shut-off guests are started (exit 0); running ones are not
{
    my ($f) = fleet();
    local $ENV{FAKE_VM_STATE} = 'shut off';
    my ($rc, $out, $err) = cli($f, 'autostart', 'sch-001');
    is($rc, 0, 'exit 0');
    like($out, qr/^autostart ok: sch-001$/m, 'text');
    is_deeply([ grep { /^vm-start/ } node_calls() ], [ 'vm-start core-vm', 'vm-start plain-vm', 'vm-start batch-vm' ], 'vm-start in the order');
    like($err, qr/^hps-workload: autostart sch-001: core\/core-vm started$/m, 'an event line per decision');
    like($err, qr/^hps-workload: autostart sch-001: off\/off-vm left as it is: recorded stopped$/m, 'also for what is left');
    reset_shim();
    local $ENV{FAKE_VM_STATE} = 'running';
    ($rc, $out) = cli($f, 'autostart', 'sch-001', '--json');
    my $j = decode_json($out);
    is_deeply([ $rc, $j->{outcome} ], [ 0, 'started' ], 'every guest running: exit 0');
    is_deeply([ map { $_->{result} } @{ $j->{guests} } ], [ ('skipped') x 3 ], 'all skipped');
    is(scalar(grep { /^vm-start/ } node_calls()), 0, 'no vm-start');
}

#--- failure: exit 1, an issue
{
    my ($f) = fleet();
    local $ENV{FAKE_VM_STATE} = 'shut off';
    local $ENV{FAKE_NODE_EXIT} = 3;
    local $ENV{FAKE_NODE_STDERR} = 'refused: disk missing';
    # vm-status exits 3 too, so the state is unknown and the start is tried
    my ($rc, $out, $err) = cli($f, 'autostart', 'sch-001');
    is($rc, 1, 'guests that could not be started: exit 1');
    like($out, qr/^autostart INCOMPLETE: not started: core\/core-vm, plain\/plain-vm, batch\/batch-vm\./m, 'text');
    my @i = grep { $_->{kind} eq 'guest-not-running' } HPS::Issues->new(registry => $f->{reg}, logger => sub { })->list;
    is(scalar(@i), 3, 'an issue per guest');
}

#--- the cluster key and the drain mark
{
    my ($f) = fleet();
    $f->{reg}->cluster_set('lab', 'workload_autostart', 'off');
    local $ENV{FAKE_VM_STATE} = 'shut off';
    my ($rc, $out) = cli($f, 'autostart', 'sch-001');
    is($rc, 0, 'workload_autostart=off: exit 0');
    like($out, qr/workload_autostart is off; no guest is started/, 'says so');
    is(scalar(() = node_calls()), 0, 'no node call');
    $f->{reg}->cluster_set('lab', 'workload_autostart', 'on');
    $f->{reg}->host_set($StorageFixture::MAC, 'drain', { state => 'drained', guests => [] });
    ($rc, $out) = cli($f, 'autostart', 'sch-001', '--json');
    is(decode_json($out)->{outcome}, 'draining', 'a drained host: draining');
    is($rc, 0, 'exit 0');
    is(scalar(() = node_calls()), 0, 'no node call');
}

done_testing;
