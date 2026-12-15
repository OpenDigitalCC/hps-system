#!/usr/bin/env perl
# A node switched off on purpose by hps-node power-off carries host key powered_off_at: hps-monitor
# does not call it, reports it as STOPPED ("powered off on purpose") and never as UNREACHABLE, the
# unreachable issue rule resolves on that line, and hps-onboard show names it (docs/MONITORING.md).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Monitor;
use HPS::Metrics;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/replies");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
my %mac = (sch => 'aabbccddee01', off => 'aabbccddee02', odd => 'aabbccddee03', nameless => 'aabbccddee04');
$reg->host_set($mac{sch}, 'HOSTNAME', 'sch-001');
$reg->host_set($mac{off}, 'HOSTNAME', 'tch-001');
$reg->host_set($mac{odd}, 'HOSTNAME', 'tch-002');
$reg->host_set($mac{off}, 'powered_off_at', 1_800_000_000);
$reg->host_set($mac{odd}, 'powered_off_at', 'sometime');
$reg->host_set($mac{nameless}, 'powered_off_at', 1_800_000_000);
$ENV{HPS_CONFIG_BASE}     = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
my $F = 'tch-001.hps.test';

#--- powered_off_hosts ---------------------------------------------------------------------
my $po = HPS::Monitor::powered_off_hosts($reg);
is_deeply($po, { $F => { powered_off_at => '2027-01-15 08:00:00 UTC' }, 'tch-002.hps.test' => { powered_off_at => 'sometime' } },
    'hosts with the key, by FQDN; the epoch shown as a date; a host with no HOSTNAME left out');

#--- the line ------------------------------------------------------------------------------
my $line = "hps-monitor: host=$F state=STOPPED powered off on purpose at 2027-01-15 08:00:00 UTC (hps-node power-off); not checked";
is_deeply([ HPS::Monitor::stopped_lines($po, [ 'sch-001.hps.test', $F ], 1000) ], [ [ 'info', $line ] ], 'one info line, STOPPED, naming power-off');
my %memo;
is(scalar(() = HPS::Monitor::stopped_lines($po, [$F], 1000, \%memo)), 1, 'loop: logged when first seen');
is(scalar(() = HPS::Monitor::stopped_lines($po, [$F], 1300, \%memo)), 0, 'loop: not again within 600 s');
is(scalar(() = HPS::Monitor::stopped_lines({}, [$F], 1400, \%memo)), 0, 'loop: the flag gone: no line, and it is a target again');
unlike($line, qr/UNREACHABLE/, 'the line never says UNREACHABLE');
is_deeply(HPS::Monitor::mark([ 'info', $line ])->[0], 'info', 'mark leaves the priority');
like(HPS::Monitor::mark([ 'info', $line ])->[1], qr/\AHPS-EVENT pri=info kind=monitor subject=\Q$F\E state=stopped hps-monitor: host=\Q$F\E state=STOPPED /, 'mark gives the event line the unreachable rule resolves on')
    or diag explain HPS::Monitor::mark([ 'info', $line ]);

#--- the issue rules ---------------------------------------------------------------------------
{
    open(my $fh, '<', "$Bin/../lib/hps-issue-rules.conf") or die $!;
    my @r = grep { /\Aresolve\s+unreachable\s/ } <$fh>;
    close $fh;
    my ($stopped_rule) = grep { /state=stopped/ } @r;
    ok($stopped_rule, 'the unreachable rule has a resolve line for state=stopped');
    my ($re) = $stopped_rule =~ /from=ips\s+(\S.*?)\s*\z/;
    my $ev = "hps: HPS-EVENT pri=info kind=monitor subject=$F state=stopped $line";
    like($ev, qr/$re/, 'it matches the powered-off line');
    my ($open) = grep { /\Aopen\s+unreachable\s/ } do { open(my $g, '<', "$Bin/../lib/hps-issue-rules.conf") or die; <$g> };
    my ($ore) = $open =~ /from=ips\s+after=\S+\s+(\S.*?)\s*\z/;
    unlike($ev, qr/$ore/, 'and does not match the rule that opens it');
}

#--- hps-metrics reads it back --------------------------------------------------------------------
my $m = HPS::Metrics::parse_message($line);
is($m->{kind}, 'stopped', 'metrics: a stopped line');

#--- hps-monitor run: the node is not called -----------------------------------------------------
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spew { open(my $fh, '>', $_[0]) or die $!; print {$fh} $_[1]; close $fh }
my $doc = encode_json({ host => 'x', state => 'OK', code => 0, checks => [ { name => 'procs', state => 'OK', code => 0, summary => 'PROCS OK: 120 processes', perfdata => [] } ] });
spew("$base/replies/sch-001.hps.test", encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => $doc, stderr => '' } ] }));
my $runner = "$base/hps-run.sh";
spew($runner, <<"SH");
#!/bin/sh
echo "\$*" >> '$base/run-args'
host=\$2
if [ -f '$base/replies/'"\$host" ]; then cat '$base/replies/'"\$host"; exit 0; fi
echo "hps-run: host '\$host' is unreachable" >&2
exit 4
SH
spew("$base/agents.sh", "#!/bin/sh\nprintf '%s\\n' ips.hps.test sch-001.hps.test $F\n");
spew("$base/logger.sh", "#!/bin/sh\necho \"\$1 \$2\" >> '$base/log'\n");
spew("$base/df.sh", "#!/bin/sh\ncase \"\$2\" in -i) printf 'Filesystem Inodes IUsed IFree IUse%% Mounted\\n/dev/x 1000 100 900 10%% /srv\\n' ;; *) printf 'Filesystem 1-blocks Used Available Capacity Mounted\\n/dev/x 1000 400 600 40%% /srv\\n' ;; esac\n");
chmod 0755, $runner, "$base/agents.sh", "$base/logger.sh", "$base/df.sh";
make_path("$base/res", "$base/hpslog");
@ENV{qw(HPS_MONITOR_RUN HPS_MONITOR_AGENTS HPS_MONITOR_LOGGER HPS_MONITOR_DF HPS_RESOURCES HPS_LOG)}
    = ($runner, "$base/agents.sh", "$base/logger.sh", "$base/df.sh", "$base/res", "$base/hpslog");
sub monitor { my $out = `perl $Bin/../bin/hps-monitor @_ 2>$base/stderr`; return ($? >> 8, $out) }

my ($rc, $out) = monitor('run');
is($rc, 0, 'run exits 0');
like($out, qr/^HPS-EVENT pri=info kind=monitor subject=\Q$F\E state=stopped hps-monitor: host=\Q$F\E state=STOPPED powered off on purpose at 2027-01-15 08:00:00 UTC/m, 'run: one STOPPED line for the powered-off node');
unlike($out, qr/UNREACHABLE/, 'run: nothing says UNREACHABLE');
unlike(slurp("$base/run-args"), qr/\Q$F\E/, 'run: the node was not called');
like(slurp("$base/run-args"), qr/sch-001\.hps\.test/, 'run: the other node was');
($rc, $out) = monitor('run', '--host', $F);
unlike($out, qr/STOPPED/, 'a named --host is called, as for a stopped workload');
like(slurp("$base/run-args"), qr/\Q$F\E/, 'it was called');

$reg->host_unset($mac{off}, 'powered_off_at');
unlink "$base/run-args";
($rc, $out) = monitor('run');
unlike($out, qr/powered off on purpose/, 'flag removed: no powered-off line');
like(slurp("$base/run-args"), qr/\Q$F\E/, 'flag removed: the node is a target again');
like($out, qr/host=\Q$F\E state=UNREACHABLE/, 'flag removed: an unanswering node is unreachable again');

#--- hps-onboard show ----------------------------------------------------------------------------------
$reg->host_set($mac{off}, 'powered_off_at', 1_800_000_000);
$out = `perl $Bin/../bin/hps-onboard show $mac{off}`;
like($out, qr/^  Powered off on purpose: 2027-01-15 08:00:00 UTC \(hps-node power-off; cleared at its next network boot or pairing\)$/m, 'show: names it');
$out = `perl $Bin/../bin/hps-onboard show $mac{sch}`;
unlike($out, qr/Powered off on purpose/, 'show: a host without the key says nothing');
$out = `perl $Bin/../bin/hps-onboard show $mac{off} --json`;
is(JSON::PP::decode_json($out)->{powered_off_at}, 1_800_000_000, 'show --json: powered_off_at');

#--- the boot handler and the pairing approver clear it ---------------------------------------------------
for my $f (qw(lib/functions.d/ipxe-menu-functions.sh lib/functions.d/ctrl-exec-functions.sh)) {
    like(slurp("$Bin/../$f"), qr/host_registry "\$mac" delete powered_off_at/, "$f deletes powered_off_at");
}
like(slurp("$Bin/../lib/functions.d/ipxe-menu-functions.sh"), qr/set last_boot_at.*\n.*\n\s*host_registry "\$mac" delete powered_off_at/, 'the boot handler clears it where it writes last_boot_at');

#--- a host that boots from its own disk: the mark goes when it answers again ----------------------------
{
    delete $ENV{HPS_POWEROFF_GUARD_SECONDS};
    is(HPS::Monitor::poweroff_guard(), 300, 'the guard is 300 s by default');
    my $mark = int(time) - 1000;
    my $key  = sub { $reg->host_exists($mac{off}, 'powered_off_at') ? 1 : 0 };
    $reg->host_set($mac{off}, 'powered_off_at', $mark);
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'test', $mark - 10), undef, 'a signal older than the mark: kept');
    is($key->(), 1, 'the key is still there');
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'test', $mark + 100), undef, 'a signal inside the guard window: kept');
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'test', $mark + 299), undef, 'one second inside the guard: kept');
    is($key->(), 1, 'the key is still there');
    $reg->host_set($mac{off}, 'powered_off_at', 'sometime');
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'test', $mark + 5000), undef, 'a mark that is not epoch digits: kept');
    $reg->host_set($mac{off}, 'powered_off_at', $mark);
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'boot progress report', $mark + 300),
        "hps-monitor: host=$F power-off mark cleared: the host answers again (boot progress report)", 'a signal past the guard: cleared, one log line');
    is($key->(), 0, 'the key is gone');
    is(HPS::Monitor::poweroff_mark_clear($reg, $mac{off}, 'test', $mark + 5000), undef, 'no mark: nothing to clear');

    # powered_off_due: only a mark at least the guard old
    $reg->host_set($mac{off}, 'powered_off_at', int(time) - 10);
    is_deeply(HPS::Monitor::powered_off_due($reg, int(time)), {}, 'due: a mark made 10 s ago is not due');
    $reg->host_set($mac{off}, 'powered_off_at', $mark);
    is_deeply(HPS::Monitor::powered_off_due($reg, int(time)), { $F => $mac{off} }, 'due: an old mark is, by FQDN');

    # a run: the host answers (its reply is there) -> checked, shown running, mark cleared
    unlink "$base/run-args";
    spew("$base/replies/$F", encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => $doc, stderr => '' } ] }));
    ($rc, $out) = monitor('run');
    is($key->(), 0, 'run: a disk-booted host that answers again: the mark is cleared');
    like($out, qr/host=\Q$F\E power-off mark cleared: the host answers again \(its monitor check was answered\)/, 'run: the clearing is logged');
    unlike($out, qr/state=STOPPED/, 'run: it is not shown as stopped');
    like(slurp("$base/run-args"), qr/\Q$F\E/, 'run: it was called');
    like($out, qr/host=\Q$F\E state=OK|host=\Q$F\E .*OK/, 'run: its checks are recorded');

    # a run: the host is still off (no reply) -> STOPPED as before, no issue raised, key stays
    unlink "$base/replies/$F";
    $reg->host_set($mac{off}, 'powered_off_at', $mark);
    ($rc, $out) = monitor('run');
    is($key->(), 1, 'run: a host that really is off keeps the mark');
    like($out, qr/host=\Q$F\E state=STOPPED powered off on purpose/, 'run: it is STOPPED as today');
    unlike($out, qr/UNREACHABLE/, 'run: no UNREACHABLE, so no issue');
    unlike($out, qr/power-off mark cleared/, 'run: nothing cleared');

    # a run: the mark is inside the guard -> the host is not called, even when it answers
    spew("$base/replies/$F", encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => $doc, stderr => '' } ] }));
    $reg->host_set($mac{off}, 'powered_off_at', int(time) - 20);
    unlink "$base/run-args";
    ($rc, $out) = monitor('run');
    is($key->(), 1, 'run: a mark inside the guard window is kept');
    unlike(slurp("$base/run-args"), qr/\Q$F\E/, 'run: and the host is not called');
    like($out, qr/host=\Q$F\E state=STOPPED/, 'run: it stays STOPPED');
    $reg->host_unset($mac{off}, 'powered_off_at');
    unlink "$base/replies/$F";
}

#--- the shell side: progress reports and init results clear it (scripts/tests/test_poweroff_mark_clear.bats) ----
like(slurp("$Bin/../lib/functions.d/host-functions.sh"), qr/host_poweroff_mark_clear "\$mac" "boot progress report"/, 'host_progress_intake calls the clearing');

done_testing;
