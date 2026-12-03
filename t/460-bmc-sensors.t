#!/usr/bin/env perl
# The BMC sensors read and its check (docs/BMC.md "Sensors", docs/MONITORING.md "The
# BMC check"): HPS::BMC->run($host, 'sensors') through a stub driver (the document is
# reduced to the contract, nothing is recorded, a success is not logged, the
# credential reaches the driver on stdin only), HPS::BMCSensors (labels, grading,
# the plugin line read back) and hps-metrics reading the bmc check back with its
# raw series.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use Time::Local qw(timegm);
use POSIX qw(strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::BMC;
use HPS::BMCSensors;
use HPS::Metrics;

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

#--- normalise_sensors -----------------------------------------------------------------
{
    my $n = HPS::BMC::normalise_sensors({
        fans         => [ { name => 'Fan 1', percent => '23', health => 'ok', serial => 'X' }, { name => 'Fan 2', rpm => 5400, health => 'Weird' }, 'junk' ],
        temperatures => [ { name => 'Inlet', celsius => 22, upper_critical => 42, health => 'warning' }, { name => 'No reading' } ],
        power        => { consumed_watts => 168, supplies => [ { name => 'PS1', health => 'critical', watts => 84, model => 'M' } ], extra => 1 },
        serial       => 'SN',
    });
    is_deeply($n, {
        fans         => [ { name => 'Fan 1', health => 'ok', percent => 23 }, { name => 'Fan 2', health => 'unknown', rpm => 5400 } ],
        temperatures => [ { name => 'Inlet', celsius => 22, health => 'warning', upper_critical => 42 } ],
        power        => { consumed_watts => 168, supplies => [ { name => 'PS1', health => 'critical', watts => 84 } ] },
    }, 'the document is reduced to the contract: numbers, health words, no other field');
    is_deeply(HPS::BMC::normalise_sensors({}), { fans => [], temperatures => [], power => { supplies => [] } }, 'an empty document is empty lists');
    ok(!eval { HPS::BMC::normalise_sensors([]); 1 }, 'a document that is not an object is refused');
    ok(!eval { HPS::BMC::normalise_sensors({ fans => 'x' }); 1 }, 'fans that is not a list is refused');
}

#--- run($host, 'sensors') through a stub driver -------------------------------------------
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
my $mac = '52:54:00:46:00:01';
$reg->host_set($mac, 'HOSTNAME', 'base-001');
$reg->host_set($mac, 'bmc_driver', 'hpe-ilo');
$reg->host_set($mac, 'bmc_addr', 'bmc.example.invalid');
my $PASS = 'pw"with\\odd';
my $USER = 'admin-test';
HPS::BMC->new(registry => $reg, logger => sub { })->credential_set($mac, $USER, $PASS);

my $drv = tempdir(CLEANUP => 1);
my $rec = tempdir(CLEANUP => 1);
open(my $dfh, '>', "$drv/hpe-ilo") or die;
print $dfh <<"SH";
#!/usr/bin/env bash
echo "\$*" >> "$rec/argv"
cat > "$rec/stdin"
rc=0
[[ -f "$rec/rc" ]] && rc="\$(cat "$rec/rc")"
[[ -f "$rec/out" ]] && cat "$rec/out"
echo "driver note" >&2
exit "\$rc"
SH
close $dfh;
chmod 0755, "$drv/hpe-ilo";
sub driver_out { open(my $fh, '>', "$rec/out") or die; print {$fh} $_[0]; close $fh }
sub driver_rc  { open(my $fh, '>', "$rec/rc") or die; print {$fh} $_[0]; close $fh }

my @logs;
my $bmc = HPS::BMC->new(registry => $reg, drivers_dir => $drv, tries => 1, logger => sub { push @logs, "$_[0] $_[1]" });
my $doc = { fans => [ { name => 'Fan 1', percent => 23, health => 'ok' } ], temperatures => [ { name => 'Inlet', celsius => 22, health => 'ok', upper_critical => 42 } ],
            power => { consumed_watts => 168, supplies => [] } };
driver_out(encode_json($doc) . "\n");
my $r = $bmc->run('base-001', 'sensors');
is($r->{rc}, 0, 'sensors exits 0');
is_deeply($r->{sensors}, { fans => [ { name => 'Fan 1', health => 'ok', percent => 23 } ], temperatures => [ { name => 'Inlet', celsius => 22, health => 'ok', upper_critical => 42 } ],
    power => { consumed_watts => 168, supplies => [] } }, 'the sensors of the driver, in the contract form');
is(slurp("$rec/argv"), "sensors\n", 'the driver is called with the action only');
is(slurp("$rec/stdin"), "$USER\n$PASS\n", 'the credential arrived on the driver stdin');
is_deeply(\@logs, [], 'a successful sensors read is not logged (the monitor repeats it every tick)');
ok(!$reg->host_exists($mac, 'bmc_last'), 'a read is not recorded as the last action (bmc_last)');
ok(!$reg->host_exists($mac, 'bmc_off_at') && !$reg->host_exists($mac, 'bmc_power_on_at'), 'and touches no power key');

driver_out("not json\n");
$r = $bmc->run('base-001', 'sensors');
is($r->{rc}, 1, 'a driver that prints no JSON fails with 1');
like($r->{stderr}, qr/no valid sensors JSON/, 'and says so');
ok((grep { /action=sensors host=525400460001 driver=hpe-ilo exit=1/ } @logs), 'a failed read is logged');
{
    my $dump = join "\n", @logs;
    unlike($dump, qr/\Q$PASS\E/, 'the log never carries the password');
}

for my $code (3, 4, 5) {
    driver_rc($code);
    driver_out('');
    @logs = ();
    $r = $bmc->run('base-001', 'sensors');
    is($r->{rc}, $code, "driver exit $code is returned");
    ok(!$r->{sensors}, "and there are no sensors");
}
unlink "$rec/rc";
ok(!eval { $bmc->run('base-001', 'explode'); 1 }, 'an unknown action is still refused');

#--- HPS::BMCSensors ------------------------------------------------------------------
is(HPS::BMCSensors::slug('01-Inlet Ambient'), '01-inlet_ambient', 'slug: lower case, other characters one _');
is(HPS::BMCSensors::slug('  CPU 1 (DIE) '), 'cpu_1_die', 'slug: trimmed');
is(HPS::BMCSensors::slug('###'), 'x', 'slug: nothing left');

my %ilo = (
    fans => [ map { { name => "Fan $_", percent => 20 + $_, health => 'ok' } } 1 .. 3 ],
    temperatures => [ { name => '01-Inlet Ambient', celsius => 22, health => 'ok', upper_critical => 42, upper_fatal => 47 },
                      { name => '02-CPU 1', celsius => 40, health => 'ok', upper_critical => 70 } ],
    power => { consumed_watts => 168, supplies => [ { name => 'HpeServerPowerSupply', health => 'ok', watts => 84 }, { name => 'HpeServerPowerSupply', health => 'ok', watts => 83 } ] },
);
my $ok = HPS::BMCSensors::result(\%ilo);
is($ok->{state}, 'OK', 'healthy: OK');
is($ok->{code}, 0, 'healthy: exit code 0');
is($ok->{perf}, 'fans=3 temps=2 psus=2 fan_1_fan_pct=21% fan_2_fan_pct=22% fan_3_fan_pct=23% 01-inlet_ambient_temp_c=22;;42 02-cpu_1_temp_c=40;;70 power_watts=168 hpeserverpowersupply_psu_watts=84 hpeserverpowersupply_2_psu_watts=83',
    'healthy: the perfdata labels, thresholds as warn;crit, a duplicate name numbered');
is($ok->{summary}, 'BMC OK - 3 fans (max 23%), 2 temperatures (max 40 C, 02-CPU 1), 168 W, 2 power supplies', 'healthy: the summary');
is(HPS::BMCSensors::line($ok), "$ok->{summary} | $ok->{perf}", 'the plugin line');

sub with { my ($f) = @_; my $d = decode_json(encode_json(\%ilo)); $f->($d); return HPS::BMCSensors::result($d) }
my $w = with(sub { $_[0]{temperatures}[1]{upper_warning} = 38 });
is($w->{state}, 'WARNING', 'a temperature at its upper warning threshold: WARNING');
like($w->{summary}, qr/\ABMC WARNING - temperature 02-CPU 1 40 C at or over warning 38\z/, 'and says which');
is($w->{code}, 1, 'exit code 1');
is(with(sub { $_[0]{temperatures}[0]{celsius} = 42 })->{state}, 'CRITICAL', 'a temperature at its upper critical threshold: CRITICAL');
is(with(sub { $_[0]{temperatures}[0]{celsius} = 41.9 })->{state}, 'OK', 'just below it: OK');
my $zero = with(sub { $_[0]{temperatures}[1]{upper_critical} = 0; $_[0]{temperatures}[1]{upper_warning} = 0 });
is($zero->{state}, 'OK', 'a threshold of 0 is no threshold (an iLO gives 0 for a sensor without one): OK');
like($zero->{perf}, qr/ 02-cpu_1_temp_c=40;; /, 'and it is left out of the perfdata');
is(with(sub { $_[0]{fans}[1]{health} = 'warning' })->{state}, 'WARNING', 'a fan the BMC calls warning: WARNING');
is(with(sub { $_[0]{fans}[1]{health} = 'critical' })->{code}, 2, 'a fan the BMC calls critical: exit code 2');
is(with(sub { $_[0]{power}{supplies}[1]{health} = 'critical' })->{state}, 'CRITICAL', 'a power supply the BMC calls critical: CRITICAL');
is(with(sub { $_[0]{fans}[0]{health} = 'unknown' })->{state}, 'OK', 'a health the BMC does not give counts for nothing');
my $many = with(sub { $_->{health} = 'warning' for @{ $_[0]{fans} }, @{ $_[0]{power}{supplies} } });
like($many->{summary}, qr/; and 1 more\z/, 'many reasons: the first four and a count');
my $none = HPS::BMCSensors::result({ fans => [], temperatures => [], power => { supplies => [] } });
is($none->{state}, 'UNKNOWN', 'a BMC that reports no sensor: UNKNOWN');
my $rpm = HPS::BMCSensors::result({ fans => [ { name => 'System Fan 1', rpm => 5400, health => 'ok' } ], temperatures => [], power => { supplies => [] } });
is($rpm->{perf}, 'fans=1 temps=0 psus=0 system_fan_1_fan_rpm=5400', 'rpm fans: <name>_fan_rpm');
my $u = HPS::BMCSensors::unknown("the BMC did not answer:\n a  long\tline");
is(HPS::BMCSensors::line($u), 'BMC UNKNOWN - the BMC did not answer: a long line', 'unknown: one line, no perfdata');
is($u->{code}, 3, 'unknown: exit code 3');

# read back as hps-monitor reads the plugin
my $pp = HPS::BMCSensors::parse_plugin(1, HPS::BMCSensors::line($w) . "\n");
is_deeply([ @$pp{qw(name state)} ], [ 'bmc', 'WARNING' ], 'parse_plugin: the check name and the state of the exit code');
is($pp->{perf}, $w->{perf}, 'parse_plugin: the perfdata');
is(HPS::BMCSensors::parse_plugin(0, "garbage\n")->{state}, 'UNKNOWN', 'parse_plugin: no plugin line is UNKNOWN');
is(HPS::BMCSensors::parse_plugin(124, '')->{summary}, 'BMC UNKNOWN - the check timed out', 'parse_plugin: a timeout');
is(HPS::BMCSensors::parse_plugin(9, "BMC OK - x\n")->{state}, 'UNKNOWN', 'parse_plugin: an exit code outside 0..3 is UNKNOWN');

#--- hps-metrics reads the check back --------------------------------------------------
my $now = timegm(0, 30, 8, 12, 10, 2026);
sub iso { strftime('%Y-%m-%dT%H:%M:%S', gmtime $_[0]) . '.123456+00:00' }
sub ev  { my ($t, $msg) = @_; return iso($t) . " metric ips hps: hps-monitor: $msg" }
sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} map { "$_\n" } @l; close $fh }
my ($mu, $mr) = HPS::Metrics::utilisation(HPS::Metrics::parse_message('hps-monitor: host=base-001.hps.test check=bmc state=OK ' . HPS::BMCSensors::line($ok)));
is_deeply($mu, {}, 'bmc has no utilisation');
is_deeply($mr, { bmc_temp_max_c => 40, bmc_fan_max_pct => 23, bmc_power_watts => 168 }, 'bmc: raw hottest sensor, fastest percent fan, watts');
my (undef, $rr) = HPS::Metrics::utilisation(HPS::Metrics::parse_message('hps-monitor: host=base-001.hps.test check=bmc state=OK ' . HPS::BMCSensors::line($rpm)));
is_deeply($rr, { bmc_fan_max_rpm => 5400 }, 'bmc: rpm fans give bmc_fan_max_rpm');
ok(!(grep { $_ eq 'bmc' } @HPS::Metrics::RESOURCES), 'bmc is not a utilisation resource');

my $logd = "$base/log";
make_path($logd);
my @l;
for my $k (0 .. 2) {
    my $t = $now - 300 + $k * 100;
    my $c = decode_json(encode_json(\%ilo));
    $c->{temperatures}[1]{celsius} = 40 + $k;
    push @l,
        ev($t, 'host=base-001.hps.test check=bmc state=OK ' . HPS::BMCSensors::line(HPS::BMCSensors::result($c))),
        ev($t, 'host=base-001.hps.test check=load state=OK LOAD OK | load1=0.5 scaled_load1=0.02'),
        ev($t, 'host=base-001.hps.test checks=1 worst=OK duration=1.0');
}
# a host that is down: the bmc line comes before its UNREACHABLE line
push @l, ev($now - 50, 'host=base-002.hps.test check=bmc state=OK ' . HPS::BMCSensors::line($ok)),
         ev($now - 50, 'host=base-002.hps.test state=UNREACHABLE hps-run exit 4: timed out');
spew("$logd/metrics.log", @l);
$reg->host_set('aabbccddee09', 'HOSTNAME', 'base-002');
my $mx = HPS::Metrics->new(log_dir => $logd, registry => $reg, now => $now, last_window => 900);
my $last = $mx->latest('base-001');
my $h = $last->{hosts}[0];
is_deeply([ map { $_->{check} } @{ $h->{checks} } ], [qw(bmc load)], 'last: the bmc check is in the host\'s newest run, with the node checks');
is($h->{checks}[0]{perf}{'02-cpu_1_temp_c'}, 42, 'last: each temperature is in the perfdata');
is($h->{checks}[0]{perf}{fan_1_fan_pct}, 21, 'last: and each fan');
is($h->{checks}[0]{perf}{power_watts}, 168, 'last: and the watts');
is($h->{raw}{bmc_temp_max_c}, 42, 'last: raw hottest sensor');
is_deeply($h->{util}, { load => 2 }, 'last: the bmc check adds no utilisation');
my $down = $mx->latest('base-002')->{hosts}[0];
is($down->{worst}, 'UNREACHABLE', 'last: a host that is down is UNREACHABLE (its bmc line does not hide that)');
my $s = $mx->series('base-001', hours => 1, step => 100);
my @tmax = grep { defined } @{ $s->{raw}{bmc_temp_max_c} };
is_deeply(\@tmax, [ 40, 41, 42 ], 'series: raw bmc_temp_max_c per bucket');
is($s->{units}{bmc_temp_max_c}, 'C', 'series: its unit');
is($s->{units}{bmc_power_watts}, 'W', 'series: the unit of the watts');
is($s->{state}{bmc}[ (grep { defined $s->{state}{bmc}[$_] } 0 .. $#{ $s->{state}{bmc} })[0] ], 'OK', 'series: the state of the bmc check');

done_testing;
