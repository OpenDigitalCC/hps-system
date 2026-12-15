#!/usr/bin/env perl
# The in-band sensors check on the monitor side (docs/MONITORING.md "The in-band sensors check"):
# its raw series temp_max_c, fan_max_pct, fan_max_rpm and power_watts beside the BMC's, the hardware
# reading (the BMC's value, the in-band one where the BMC has none), and the rule that an UNKNOWN `bmc`
# check on a host whose `sensors` check is OK raises nothing.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Time::Local qw(timegm);
use POSIX qw(strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Metrics;
use HPS::Monitor;

# --- utilisation(): the check's own summary labels ---
my $perf = HPS::Metrics::parse_perf('temps=2 fans=3 temp_max_c=54.3 fan_max_pct=32% fan_max_rpm=5400 power_watts=212 coretemp_core_0_temp_c=50 fan_1_fan_pct=32%');
my ($u, $raw) = HPS::Metrics::utilisation({ check => 'sensors', perf => $perf });
is_deeply($raw, { temp_max_c => 54.3, fan_max_pct => 32, fan_max_rpm => 5400, power_watts => 212 }, 'sensors: the four summary labels are the raw values');
is_deeply($u, {}, 'sensors: no utilisation, not in the compound');
($u, $raw) = HPS::Metrics::utilisation({ check => 'sensors', perf => HPS::Metrics::parse_perf('temps=0 fans=0') });
is_deeply($raw, {}, 'sensors: a host with no sensor has no raw value');
($u, $raw) = HPS::Metrics::utilisation({ check => 'bmc', perf => HPS::Metrics::parse_perf('a_temp_c=40 power_watts=100') });
is_deeply($raw, { bmc_temp_max_c => 40, bmc_power_watts => 100 }, 'bmc: still its own bmc_* names');

# --- hw_reading() ---
my ($v, $s) = HPS::Metrics::hw_reading({ temp_max_c => 50, fan_max_pct => 20, bmc_temp_max_c => 41 });
is_deeply($v, { temp_max_c => 41, fan_max_pct => 20 }, 'hw: the BMC value where both exist, the in-band one where only it exists');
is_deeply($s, { temp_max_c => 'bmc', fan_max_pct => 'sensors' }, 'hw: the source of each');
($v, $s) = HPS::Metrics::hw_reading({});
is_deeply($v, {}, 'hw: nothing when neither exists');

# --- bmc_covered() ---
my $chk = sub { [ map { { check => $_->[0], state => $_->[1] } } @_ ] };
ok(HPS::Metrics::bmc_covered($chk->([ bmc => 'UNKNOWN' ], [ sensors => 'OK' ])), 'covered: bmc UNKNOWN and sensors OK');
ok(!HPS::Metrics::bmc_covered($chk->([ bmc => 'UNKNOWN' ], [ sensors => 'WARNING' ])), 'not covered: sensors WARNING');
ok(!HPS::Metrics::bmc_covered($chk->([ bmc => 'UNKNOWN' ])), 'not covered: no sensors check');
ok(!HPS::Metrics::bmc_covered($chk->([ bmc => 'OK' ], [ sensors => 'OK' ])), 'not covered: bmc is OK');

# --- the log: series and last ---
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
$reg->host_set('aabbccddee01', 'HOSTNAME', 'base-001');
$reg->host_set('aabbccddee02', 'HOSTNAME', 'base-002');
my $now = timegm(0, 30, 8, 12, 10, 2026);
sub iso { strftime('%Y-%m-%dT%H:%M:%S', gmtime $_[0]) . '.123456+00:00' }
sub ev  { my ($t, $msg) = @_; return iso($t) . " metric ips hps: hps-monitor: $msg" }
sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} map { "$_\n" } @l; close $fh }
my $t1 = $now - 400;    # bucket 08:20 at step 300
my $t2 = $now - 100;    # bucket 08:25
my $a = 'host=base-001.hps.test';
my $b = 'host=base-002.hps.test';
my @l = (
    # base-001: the BMC answers in the first bucket, is out of reach in the second; sensors reads both
    ev($t1, "$a check=bmc state=OK BMC OK - 1 fans | fans=1 a_temp_c=41 fan_1_fan_pct=30% power_watts=150"),
    ev($t1 + 1, "$a check=sensors state=OK SENSORS OK - hottest 50 C | temps=1 fans=1 temp_max_c=50 fan_max_pct=25% fan_max_rpm=4000 power_watts=140"),
    ev($t1 + 2, "$a checks=2 worst=OK duration=1.0"),
    ev($t2, "$a check=bmc state=UNKNOWN BMC UNKNOWN - the BMC did not answer"),
    ev($t2 + 1, "$a check=sensors state=OK SENSORS OK - hottest 52 C | temps=1 fans=1 temp_max_c=52 fan_max_pct=27% fan_max_rpm=4200 power_watts=145"),
    ev($t2 + 2, "$a checks=2 worst=OK duration=1.0"),
    # base-002: sensors only (no BMC)
    ev($t2, "$b check=sensors state=OK SENSORS OK - hottest 60 C | temps=1 temp_max_c=60"),
    ev($t2 + 2, "$b checks=1 worst=OK duration=1.0"),
);
my $logd = "$base/log";
make_path($logd);
spew("$logd/metrics.log", @l);
my $mx = HPS::Metrics->new(log_dir => $logd, registry => $reg, now => $now);

my $sr = $mx->series('base-001', hours => 1);
my @t = @{ $sr->{t} };
my %at = map { $t[$_] => $_ } 0 .. $#t;
my $b1 = $at{ int($t1 / 300) * 300 };
my $b2 = $at{ int($t2 / 300) * 300 };
is($sr->{raw}{bmc_temp_max_c}[$b1], 41, 'series: the BMC raw value');
is($sr->{raw}{temp_max_c}[$b1], 50, 'series: the in-band raw value beside it (both recorded)');
is($sr->{raw}{fan_max_rpm}[$b2], 4200, 'series: fan_max_rpm');
is($sr->{raw}{power_watts}[$b2], 145, 'series: power_watts');
ok(!defined $sr->{raw}{bmc_temp_max_c}[$b2], 'series: the BMC has no value when UNKNOWN');
is($sr->{hw}{temp_max_c}[$b1], 41, 'series hw: the BMC value is the shown one where it exists');
is($sr->{hw}{temp_max_c}[$b2], 52, 'series hw: the in-band value where the BMC has none');
is($sr->{hw}{power_watts}[$b1], 150, 'series hw: power from the BMC');
is($sr->{hw}{power_watts}[$b2], 145, 'series hw: power in-band');
is($sr->{hw}{fan_max_pct}[$b2], 27, 'series hw: fan percent in-band');
is($sr->{units}{temp_max_c}, 'C', 'series: unit of temp_max_c');
is($sr->{units}{fan_max_rpm}, 'rpm', 'series: unit of fan_max_rpm');
is($sr->{units}{power_watts}, 'W', 'series: unit of power_watts');

my $only = $mx->series('base-002', hours => 1);
is($only->{hw}{temp_max_c}[$b2], 60, 'series hw: a host with no BMC check at all shows the in-band value');
ok(!exists $only->{raw}{bmc_temp_max_c}, 'series: and no BMC value');

my $last = $mx->latest('base-001');
my $h = $last->{hosts}[0];
is($h->{worst}, 'OK', 'last: an UNKNOWN bmc beside an OK sensors does not colour the host');
is($h->{hw}{temp_max_c}, 52, 'last: hw temperature is the in-band one');
is($h->{hw_source}{temp_max_c}, 'sensors', 'last: and says so');
my ($bmc) = grep { $_->{check} eq 'bmc' } @{ $h->{checks} };
is($bmc->{covered_by}, 'sensors', 'last: the bmc check is marked as covered by sensors');

# --- Monitor::bmc_pair(): no event, no err line for a covered UNKNOWN ---
my $unknown = { name => 'bmc', state => 'UNKNOWN', summary => 'BMC UNKNOWN - the BMC did not answer', perf => '' };
my $ok_node = [ [ 'info', 'hps-monitor: host=base-001.hps.test check=sensors state=OK SENSORS OK - hottest 50 C | temps=1' ] ];
my ($pair, $quiet) = HPS::Monitor::bmc_pair('base-001.hps.test', $unknown, $ok_node);
ok($quiet, 'bmc_pair: UNKNOWN with an OK sensors check is quiet');
is($pair->[0], 'info', 'bmc_pair: logged at the OK priority');
like($pair->[1], qr/check=bmc state=UNKNOWN/, 'bmc_pair: the line itself is still logged (the data stays)');
($pair, $quiet) = HPS::Monitor::bmc_pair('base-001.hps.test', $unknown, [ [ 'warning', 'hps-monitor: host=base-001.hps.test check=sensors state=WARNING SENSORS WARNING - x' ] ]);
ok(!$quiet, 'bmc_pair: a WARNING sensors check does not silence it');
is($pair->[0], 'err', 'bmc_pair: still err');
($pair, $quiet) = HPS::Monitor::bmc_pair('base-001.hps.test', $unknown, []);
ok(!$quiet, 'bmc_pair: no sensors check, as it was');
is($pair->[0], 'err', 'bmc_pair: no sensors check, err');
($pair, $quiet) = HPS::Monitor::bmc_pair('base-001.hps.test', { %$unknown, state => 'CRITICAL' }, $ok_node);
ok(!$quiet, 'bmc_pair: a CRITICAL bmc is never silenced');
my @ev = HPS::Monitor::check_events({}, 1000, $pair);
is(scalar @ev, 1, 'check_events: a CRITICAL bmc still gets its event');

done_testing;
