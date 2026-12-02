#!/usr/bin/env perl
# hps-bmc on after a power-off or force-off (lab 2026-12-02, iLO 4): a driver answers
# "already on" from one read of the power state, which is wrong in the window in
# which the BMC is still carrying out an off it accepted. HPS::BMC records when a
# power-off or force-off was issued (host key bmc_off_at) and, inside the settle
# window (cluster key bmc_power_settle_seconds, default 60), reads the state until
# it settles before the on goes to the driver. No recent off: no extra read, no wait.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::BMC;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my $mac = '52:54:00:45:20:01';
$reg->host_set($mac, 'STATE', 'INSTALLED');
$reg->host_set($mac, 'HOSTNAME', 'base-001');
$reg->host_set($mac, 'bmc_driver', 'hpe-ilo');
$reg->host_set($mac, 'bmc_addr', '192.0.2.50');

# A scripted hpe-ilo: $rec/power holds the states the BMC will read, one per read
# (the last repeats). status prints it; on reads it as the real drivers do and
# either says "already on" or records that the power-on was sent. force-off and
# off are accepted. Every call is logged to $rec/argv.
my $drv = tempdir(CLEANUP => 1);
my $rec = tempdir(CLEANUP => 1);
open(my $fh, '>', "$drv/hpe-ilo") or die;
print $fh <<"SH";
#!/usr/bin/env bash
echo "\$*" >> "$rec/argv"
cat > /dev/null
read_power() {
  local p
  p="\$(head -n1 "$rec/power")"
  if [[ \$(wc -l < "$rec/power") -gt 1 ]]; then tail -n +2 "$rec/power" > "$rec/power.new"; mv "$rec/power.new" "$rec/power"; fi
  printf '%s' "\$p"
}
case "\$1" in
  status) printf '{"power":"%s","model":"M","serial":"S","bmc_firmware":"F"}\\n' "\$(read_power)" ;;
  on)
    if [[ "\$(read_power)" == on ]]; then echo "hpe-ilo: already on" >&2; else echo sent >> "$rec/sent"; fi ;;
  *) ;;
esac
exit 0
SH
close $fh;
chmod 0755, "$drv/hpe-ilo";

sub slurp { open(my $h, '<', $_[0]) or return ''; local $/; return scalar <$h> }
sub states { open(my $h, '>', "$rec/power") or die; print $h map {"$_\n"} @_; close $h; unlink "$rec/argv", "$rec/sent" }
sub calls { return grep { length } split /\n/, slurp("$rec/argv") }

my $clock = 1_800_000_000;
my @sleeps;
my @logs;
my $bmc = HPS::BMC->new(registry => $reg, drivers_dir => $drv, logger => sub { push @logs, "$_[0] $_[1]" },
    now => sub { $clock }, sleep => sub { push @sleeps, $_[0]; $clock += $_[0] }, settle_poll => 5);

# --- no recent off, state on: one read (the driver's), "already on", no waiting
states('on');
my $r = $bmc->run($mac, 'on');
is($r->{rc}, 0, 'no recent off: on exits 0');
is_deeply([ calls() ], ['on'], 'no recent off: the driver is asked once and nothing else is read');
is_deeply(\@sleeps, [], 'no recent off: no delay');
ok(!-e "$rec/sent", 'no recent off: state on, no power-on sent (already on stands)');

# --- an off is recorded by off and by force-off
states('on');
$r = $bmc->run($mac, 'force-off');
is($r->{rc}, 0, 'force-off accepted');
is($reg->host_get($mac, 'bmc_off_at'), $clock, 'force-off records bmc_off_at');
$reg->host_unset($mac, 'bmc_off_at');
$bmc->run($mac, 'off');
is($reg->host_get($mac, 'bmc_off_at'), $clock, 'off records bmc_off_at');

# --- on right after a force-off: the BMC still reads on, then off: the power-on is sent
states('on', 'on', 'off', 'off');
@sleeps = ();
$clock += 1;
$r = $bmc->run($mac, 'on');
is($r->{rc}, 0, 'on after a recent force-off: exit 0');
is(scalar(() = slurp("$rec/sent") =~ /sent/g), 1, 'on after a recent force-off: the power-on is sent once the BMC reads off');
is_deeply(\@sleeps, [ 5, 5 ], 'waited at the poll interval until the BMC read off');
is_deeply([ calls() ], [ 'status', 'status', 'status', 'on' ], 'three reads, then the on');
ok(!$reg->host_exists($mac, 'bmc_off_at'), 'a successful on clears bmc_off_at');

# --- on after a recent off where the state stays on to the limit: "already on" stands
$reg->host_set($mac, 'bmc_off_at', $clock);
states('on');
@sleeps = ();
$bmc->run($mac, 'off');
$clock += 1;
my $t0 = $clock;
$r = $bmc->run($mac, 'on');
is($r->{rc}, 0, 'on, state on at the limit: exit 0');
ok(!-e "$rec/sent", 'on, state on at the limit: no power-on is sent');
like(join(' ', calls()), qr/^(?:off )?(?:status )+on$/, 'it read the state, then handed the on to the driver, which answers already on');
my $total = 0;
$total += $_ for @sleeps;
cmp_ok($total, '>=', 58, 'it waited out the window (60 s from the off)');
cmp_ok($total, '<=', 60, 'and not longer than the window');
ok((grep { /still reads on at the end of the settle window/ } @logs), 'the log says it gave up waiting');

# --- the window is over: no reads before the on
$reg->host_set($mac, 'bmc_off_at', $clock - 120);
states('on');
@sleeps = ();
$bmc->run($mac, 'on');
is_deeply([ calls() ], ['on'], 'an off older than the window: one read, no waiting');
is_deeply(\@sleeps, [], 'and no delay');

# --- a clean hps-node power-off (host key powered_off_at, no BMC off call) opens the window too
$reg->host_unset($mac, 'bmc_off_at');
$reg->host_set($mac, 'powered_off_at', $clock - 10);
states('on', 'off');
@sleeps = ();
$bmc->run($mac, 'on');
is(scalar(() = slurp("$rec/sent") =~ /sent/g), 1, 'powered_off_at 10 s ago: the BMC is read until off, then the on is sent');
$reg->host_unset($mac, 'powered_off_at');

# --- the window is the cluster key
$reg->cluster_set('lab', 'bmc_power_settle_seconds', 10);
$reg->host_set($mac, 'bmc_off_at', $clock);
states('on');
@sleeps = ();
my $b2 = HPS::BMC->new(registry => $reg, drivers_dir => $drv, logger => sub { },
    now => sub { $clock }, sleep => sub { push @sleeps, $_[0]; $clock += $_[0] }, settle_poll => 5);
$b2->run($mac, 'on');
is_deeply(\@sleeps, [ 5, 5 ], 'bmc_power_settle_seconds 10: waits 10 s, not 60');

# --- a BMC that cannot be read does not hold the on back
$reg->host_set($mac, 'bmc_off_at', $clock);
open(my $x, '>', "$drv/hpe-ilo") or die;
print $x "#!/usr/bin/env bash\necho \"\$*\" >> \"$rec/argv\"\ncat > /dev/null\n[[ \"\$1\" == status ]] && exit 4\nexit 0\n";
close $x;
unlink "$rec/argv";
@sleeps = ();
my $b3 = HPS::BMC->new(registry => $reg, drivers_dir => $drv, logger => sub { }, tries => 1,
    now => sub { $clock }, sleep => sub { push @sleeps, $_[0]; $clock += $_[0] }, settle_poll => 5);
$r = $b3->run($mac, 'on');
is($r->{rc}, 0, 'status unreadable: the on is still sent to the driver');
is_deeply(\@sleeps, [], 'status unreadable: no waiting');

# --- the shared reader of the key
{
    my ($v, $w) = HPS::BMC::settle_seconds(registry => $reg);
    is($v, 10, 'settle_seconds reads the cluster key');
    $reg->cluster_set('lab', 'bmc_power_settle_seconds', 'soon');
    ($v, $w) = HPS::BMC::settle_seconds(registry => $reg);
    is($v, 60, 'a bad value gives the default 60');
    like($w, qr/bmc_power_settle_seconds/, 'and a warning naming the key');
}

done_testing;
