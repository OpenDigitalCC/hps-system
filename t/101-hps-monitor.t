#!/usr/bin/env perl
# hps-monitor (docs/MONITORING.md): log lines from canned nagios-check replies, the
# interval key, the tick schedule, and that only check names (--all) are sent.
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
use HPS::ClusterConfig;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/replies");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
$reg->cluster_set('lab', 'monitor_ips_check_interval_seconds', '0');    # the self-check has its own test (t/570-monitor-ips-check.t)
my %mac = (sch => 'aabbccddee01', tch => 'aabbccddee02', gone => 'aabbccddee03', held => 'aabbccddee04');
$reg->host_set($mac{sch},  'HOSTNAME', 'sch-001');
$reg->host_set($mac{tch},  'HOSTNAME', 'tch-001');
$reg->host_set($mac{gone}, 'HOSTNAME', 'tch-002');
$reg->host_set($mac{held}, 'HOSTNAME', 'held-001');    # in the registry, not paired
$ENV{HPS_CONFIG_BASE}     = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spew { open(my $fh, '>', $_[0]) or die $!; print {$fh} $_[1]; close $fh }

# Canned replies, in ctrl-exec-cli --json form (stdout is the nagios-check document).
sub reply {
    my (@checks) = @_;
    my $doc = encode_json({ host => 'x', state => 'OK', code => 0, checks => \@checks });
    return encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => $doc, stderr => '' } ] });
}
sub chk { my ($n, $s, $sum, @p) = @_; return { name => $n, state => $s, code => 0, summary => $sum, perfdata => [@p], long_output => '', duration_ms => 5 } }
sub pd { my ($l, $v, $u) = @_; return { label => $l, value => $v, uom => $u, warn => 1, crit => 2, min => 0, max => 100 } }

spew("$base/replies/sch-001.hps.test", reply(
    chk('disk_root', 'OK', 'DISK OK - free space: / 3000 MiB (60%)', pd('/', 3000, 'MB')),
    chk('mem', 'OK', 'MEM OK - 62% available (9.8 GiB of 15.6 GiB)', pd('available', 10522, 'MB'), pd('available_pct', 62, '%')),
));
spew("$base/replies/tch-001.hps.test", reply(
    chk('load', 'WARNING', 'LOAD WARNING - total load average: 1.60, 1.10, 0.90', pd('load1', 1.6), pd('load5', 1.1)),
    chk('procs', 'OK', 'PROCS OK: 120 processes'),
));

# The runner stub: records its arguments, answers from replies/<fqdn>; tch-002 is not registered.
my $runner = "$base/hps-run.sh";
spew($runner, <<"SH");
#!/bin/sh
echo "\$*" >> '$base/run-args'
for last; do :; done
host=\$2
if [ -f '$base/replies/'"\$host" ]; then cat '$base/replies/'"\$host"; exit 0; fi
echo "hps-run: \$host -> agent \$host, script nagios-check" >&2
echo "hps-run: no registered agent for \$host; expected the FQDN" >&2
exit 4
SH
chmod 0755, $runner;
my $agents = "$base/agents.sh";
spew($agents, "#!/bin/sh\nprintf '%s\\n' ips.hps.test sch-001.hps.test tch-001.hps.test tch-002.hps.test stale-old.hps.test\n");
chmod 0755, $agents;
my $logger = "$base/logger.sh";
spew($logger, "#!/bin/sh\necho \"\$1 \$2\" >> '$base/log'\n");
chmod 0755, $logger;
$ENV{HPS_MONITOR_RUN}    = $runner;
$ENV{HPS_MONITOR_AGENTS} = $agents;
$ENV{HPS_MONITOR_LOGGER} = $logger;
# The IPS's own filesystems: two directories and a df stub (t/207 covers the grading).
make_path("$base/res", "$base/hpslog");
$ENV{HPS_RESOURCES} = "$base/res";
$ENV{HPS_LOG}       = "$base/hpslog";
spew("$base/df.sh", "#!/bin/sh\ncase \"\$2\" in -i) printf 'Filesystem Inodes IUsed IFree IUse%% Mounted\\n/dev/x 1000 100 900 10%% /srv\\n' ;; *) printf 'Filesystem 1-blocks Used Available Capacity Mounted\\n/dev/x 1000 400 600 40%% /srv\\n' ;; esac\n");
chmod 0755, "$base/df.sh";
$ENV{HPS_MONITOR_DF} = "$base/df.sh";

sub monitor { my $out = `perl $Bin/../bin/hps-monitor @_ 2>$base/stderr`; return ($? >> 8, $out) }
sub reset_logs { unlink "$base/log", "$base/run-args" }

# --- run: every paired node, once, lines exact ------------------------------------------
my ($rc, $out) = monitor('run');
is($rc, 0, 'run exits 0');
my @lines = split /\n/, $out;
my @logged = grep { !/ hps-monitor: \S+ on \S+ is / } map { s/^\S+ //r } split /\n/, slurp("$base/log");
is_deeply(\@logged, \@lines, 'stdout carries exactly the lines that went to the logger');

my $d = qr/\d+\.\d/;
like($lines[0], qr/^hps-monitor: host=sch-001\.hps\.test check=disk_root state=OK DISK OK - free space: \/ 3000 MiB \(60%\) \| \/=3000MB$/, 'OK check line with perfdata');
is($lines[1], 'hps-monitor: host=sch-001.hps.test check=mem state=OK MEM OK - 62% available (9.8 GiB of 15.6 GiB) | available=10522MB available_pct=62%', 'two perfdata items, compact');
like($lines[2], qr/^hps-monitor: host=sch-001\.hps\.test checks=2 worst=OK duration=$d$/, 'host summary, OK');
is($lines[3], 'hps-monitor: host=tch-001.hps.test check=load state=WARNING LOAD WARNING - total load average: 1.60, 1.10, 0.90 | load1=1.6 load5=1.1', 'WARNING check line');
is($lines[4], 'hps-monitor: host=tch-001.hps.test check=procs state=OK PROCS OK: 120 processes', 'no perfdata: no separator');
like($lines[5], qr/^hps-monitor: host=tch-001\.hps\.test checks=2 worst=WARNING duration=$d$/, 'host summary, worst is WARNING');
like($lines[6], qr/^HPS-ALERT pri=warning kind=monitor subject=tch-002\.hps\.test state=unreachable hps-monitor: host=tch-002\.hps\.test state=UNREACHABLE hps-run exit 4: hps-run: no registered agent for tch-002\.hps\.test/, 'unreachable host: one line with the reason');
is($lines[7], "hps-monitor: host=ips.hps.test check=disk_resources state=OK DISK OK - $base/res 40% used (0.0 MiB of 0.0 MiB), inodes 10% on /srv | used_pct=40% inode_pct=10% used=400B size=1000B", 'the IPS: its resources filesystem');
like($lines[8], qr/^hps-monitor: host=ips\.hps\.test check=disk_log state=OK DISK OK - \Q$base\E\/hpslog 40% used/, 'the IPS: its log filesystem');
like($lines[9], qr/^hps-monitor: host=ips\.hps\.test checks=2 worst=OK duration=$d$/, 'the IPS: summary line');
like($lines[10], qr/^hps-monitor: tick hosts=3 duration=$d$/, 'tick line');
is(scalar @lines, 11, 'nothing else');
is_deeply([ map { (split ' ')[0] } split /\n/, slurp("$base/log") ],
    [ qw(info info info warning info warning warning warning info info info info) ], 'priorities: OK info, WARNING warning (and its event), unreachable warning');
my @args = split /\n/, slurp("$base/run-args");
is_deeply([ sort @args ], [ '--json sch-001.hps.test nagios-check --all', '--json tch-001.hps.test nagios-check --all', '--json tch-002.hps.test nagios-check --all' ],
    'the node is sent the script name and --all only; IPS, unpaired and stale hosts are not called');

# --- run --host --------------------------------------------------------------------------
reset_logs();
($rc, $out) = monitor('run', '--host', 'tch-001', '--parallel', 1);
is($rc, 0, 'run --host exits 0');
@lines = split /\n/, $out;
is(scalar @lines, 4, 'one host: two checks, summary, tick');
is(slurp("$base/run-args"), "--json tch-001.hps.test nagios-check --all\n", 'a HOSTNAME is resolved to its FQDN');
reset_logs();
($rc, $out) = monitor('run', '--host', 'sch-001.hps.test', '--host', 'tch-002');
like($out, qr/host=tch-002\.hps\.test state=UNREACHABLE/, 'several --host');

# --- the interval -----------------------------------------------------------------------
is_deeply([ HPS::Monitor::interval(undef) ], [ 60, undef ], 'unset: default 60');
is_deeply([ HPS::Monitor::interval('0') ], [ 0, undef ], '0 disables');
is_deeply([ HPS::Monitor::interval('30') ], [ 30, undef ], 'an interval of 30');
is_deeply([ HPS::Monitor::interval('10') ], [ 10, undef ], 'lower bound 10');
is_deeply([ HPS::Monitor::interval('86400') ], [ 86400, undef ], 'upper bound 86400');
for my $bad (qw(9 1 86401 abc -5 1.5)) {
    my ($v, $w) = HPS::Monitor::interval($bad);
    is($v, 60, "'$bad': default 60");
    like($w, qr/monitor_interval_seconds='\Q$bad\E'/, "'$bad': a warning names the value");
}
my $q = HPS::ClusterConfig::question('monitor_interval_seconds');
is($q->{default}, '60', 'catalogue default 60');
is($q->{rule}, 'int0:10..86400', 'catalogue rule');
is(scalar HPS::ClusterConfig::validate_value($q, $_), undef, "valid: $_") for qw(0 10 30 86400);
isnt(scalar HPS::ClusterConfig::validate_value($q, $_), undef, "refused: $_") for qw(1 9 86401 -1 x 007);

($rc, $out) = monitor('interval');
is($out, "60\n", 'interval: key unset gives 60');
$reg->cluster_set('lab', 'monitor_interval_seconds', '30');
($rc, $out) = monitor('interval');
is($out, "30\n", 'interval: the lab value');

is(HPS::Monitor::missed_ticks(5, 30), 0, 'a run inside its interval misses nothing');
is(HPS::Monitor::missed_ticks(30, 30), 1, 'a run of one interval skips the next tick');
is(HPS::Monitor::missed_ticks(95, 30), 3, 'a long run skips every tick it covered');

# --- loop ----------------------------------------------------------------------------------
reset_logs();
$reg->cluster_set('lab', 'monitor_interval_seconds', '0');
($rc, $out) = monitor('loop', '--max-ticks', 1);
is($rc, 0, 'loop with 0 exits cleanly after its tick limit');
ok(!-e "$base/run-args", 'interval 0: no node is called');
is(scalar(() = slurp("$base/log") =~ /disabled \(monitor_interval_seconds=0\)/g), 1, 'disabled is logged once');
is($out, '', 'loop prints nothing (supervisor logs stdout; the logger has the lines)');
like(slurp("$base/log"), qr/info HPS-EVENT pri=info kind=service subject=hps-monitor state=started hps-monitor: started\n.*info HPS-EVENT pri=info kind=service subject=hps-monitor state=ok hps-monitor: alive, checks off\n/s, 'loop: a started event, then a heartbeat even when the checks are off');

reset_logs();
$reg->cluster_set('lab', 'monitor_interval_seconds', '10');
($rc, $out) = monitor('loop', '--max-ticks', 1);
is($rc, 0, 'loop, one tick');
like(slurp("$base/log"), qr/hps-monitor: tick hosts=3 duration=$d/, 'the tick line is logged');
unlike(slurp("$base/log"), qr/tick skipped/, 'no skipped tick when the run is quick');

reset_logs();
my $slow = "$base/slow.sh";
spew($slow, "#!/bin/sh\nsleep 11\ncat '$base/replies/sch-001.hps.test'\n");
chmod 0755, $slow;
{
    local $ENV{HPS_MONITOR_RUN} = $slow;
    local $ENV{HPS_MONITOR_AGENTS} = "$base/agents-one.sh";
    spew("$base/agents-one.sh", "#!/bin/sh\necho sch-001.hps.test\n");
    chmod 0755, "$base/agents-one.sh";
    ($rc, $out) = monitor('loop', '--max-ticks', 1);
}
like(slurp("$base/log"), qr/warning HPS-ALERT pri=warning kind=service subject=hps-monitor state=failed hps-monitor: tick skipped missed=1 run=1[1-9]\.\d+s interval=10s/, 'a run longer than the interval logs one skipped-tick line');

($rc, $out) = monitor('frobnicate');
is($rc, 2, 'unknown command is a usage error');

# --- throttle: an unreachable host is logged once, then every 600 s; recovery is logged
{
    my %memo;
    my $n = sub { my @r = HPS::Monitor::throttle(@_); scalar @r };
    my $u = [ [ 'err', 'hps-monitor: host=n1.lab.hps state=UNREACHABLE no route' ] ];
    my $ok = [ [ 'info', 'hps-monitor: host=n1.lab.hps check=mem state=OK MEM OK' ], [ 'info', 'hps-monitor: host=n1.lab.hps checks=1 worst=OK duration=0.1' ] ];
    is($n->(\%memo, 'n1.lab.hps', $u, 1000), 1, 'first unreachable: logged');
    is($n->(\%memo, 'n1.lab.hps', $u, 1030), 0, 'unreachable again 30 s later: not logged');
    is($n->(\%memo, 'n1.lab.hps', $u, 1599), 0, 'still within 600 s: not logged');
    is($n->(\%memo, 'n1.lab.hps', $u, 1600), 1, 'at 600 s: logged again');
    my @r = HPS::Monitor::throttle(\%memo, 'n1.lab.hps', $ok, 1660);
    is(scalar @r, 3, 'back: a recovery line before the check lines');
    is($r[0][1], 'hps-monitor: host=n1.lab.hps state=REACHABLE after 660s unreachable', 'recovery line names the time since it became unreachable');
    is($n->(\%memo, 'n1.lab.hps', $ok, 1690), 2, 'reachable again: lines unchanged');
    is($n->(\%memo, 'n2.lab.hps', $ok, 1690), 2, 'a host never unreachable: unchanged');
}

# --- skip_call: an unreachable host is called every 300 s, or at once after a netboot
{
    my %memo;
    my $u = [ [ 'err', 'hps-monitor: host=n1.lab.hps state=UNREACHABLE no route' ] ];
    my @x = HPS::Monitor::throttle(\%memo, 'n1.lab.hps', $u, 1000);
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1030), 1, 'unreachable 30 s ago: not called');
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1300), 0, 'after 300 s: called again');
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1030, 1020), 0, 'a netboot since the last call: called at once');
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1030, 900), 1, 'a netboot before the last call does not count');
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1061, 900), 0, 'within 15 min of a netboot: called every 60 s');
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1059, 900), 1, 'within 15 min of a netboot: not before 60 s');
    is(HPS::Monitor::skip_call(\%memo, 'n2.lab.hps', 1030), 0, 'a host that was never unreachable: called');
    my $ok = [ [ 'info', 'hps-monitor: host=n1.lab.hps checks=1 worst=OK duration=0.1' ] ];
    @x = HPS::Monitor::throttle(\%memo, 'n1.lab.hps', $ok, 1040);
    is(HPS::Monitor::skip_call(\%memo, 'n1.lab.hps', 1050), 0, 'reachable again: called every tick');
}

done_testing;
