#!/usr/bin/env perl
# Step 12 batch 3b part B: hps-onboard pair-open opens the pairing window of a host
# registered by hand (STATE UNMANAGED) and of no other; show displays the window.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
local $ENV{USER} = 'tester';
delete @ENV{qw(SUDO_USER ENVEXEC_CALLER_NAME CTRL_EXEC_PAIR_WINDOW)};
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
my $m = '5254000000b1';
$reg->host_set($m, 'STATE', 'UNMANAGED');
$reg->host_set($m, 'HOSTNAME', 'bsl-001');
$reg->host_set($m, 'IP', '10.9.0.50');
$reg->host_set($m, 'TYPE', 'BSL');

my $log  = "$base/hook.log";
my $hook = "$base/hook.sh";
open(my $hfh, '>', $hook) or die;
print {$hfh} "#!/usr/bin/env bash\necho \"\$*\" >> \"\$HOOK_LOG\"\nexit \"\${HOOK_RC:-0}\"\n";
close $hfh;
chmod 0755, $hook;
$ENV{HOOK_LOG} = $log;
sub calls { open(my $fh, '<', $log) or return (); chomp(my @l = <$fh>); close $fh; return @l }

my $now = 1_800_000_000;
my @events;
my $ob = HPS::Onboard->new(registry => $reg, forget_cmd => $hook, now => sub { $now }, logger => sub { push @events, "$_[0] $_[1]" });

is($ob->pair_window($m)->{state}, 'none', 'no window before');

# refusals write nothing and open nothing
for my $t ([ { seconds => 59 }, 'usage' ], [ { seconds => 601 }, 'usage' ], [ { seconds => 'x' }, 'usage' ], [ { seconds => 0 }, 'usage' ]) {
    my $e = err_of(sub { $ob->pair_open('bsl-001', %{ $t->[0] }) });
    is($e && $e->kind, $t->[1], "seconds $t->[0]{seconds}: refused");
}
for my $st (qw(HELD NETWORK_BOOT INSTALLED CONFIGURED INSTALLING)) {
    $reg->host_set($m, 'STATE', $st);
    my $e = err_of(sub { $ob->pair_open($m) });
    is($e && $e->kind, 'refused', "$st: refused");
    like($e && $e->message, qr/pairs when it boots/, "$st: the line says such a host pairs when it boots");
}
$reg->host_set($m, 'STATE', 'UNMANAGED');
my $e = err_of(sub { $ob->pair_open('no-such-host') });
is($e && $e->kind, 'notfound', 'an unknown host');
$reg->host_set('5254000000b2', 'STATE', 'UNMANAGED');
$e = err_of(sub { $ob->pair_open('5254000000b2') });
like($e && $e->message, qr/no registered address or name/, 'an UNMANAGED host with no address or name (made by the iPXE menu) is refused');
is_deeply([ calls() ], [], 'no refusal opened a window');
ok(!$reg->host_exists($m, 'pair_open_at'), '... or wrote a key');
{
    my $ob2 = HPS::Onboard->new(registry => $reg, forget_cmd => '');
    local $ENV{HPS_ONBOARD_FORGET_CMD}; delete $ENV{HPS_ONBOARD_FORGET_CMD};
    $e = err_of(sub { $ob2->pair_open($m) });
    like($e && $e->message, qr/no pairing hook/, 'no hook: refused, since the dispatcher window cannot be opened');
}

# open it; stale marks go
$reg->host_set($m, 'ctrl_exec_paired_at', 1);
$reg->host_set($m, 'ctrl_exec_paired', 1);
$reg->host_set($m, 'pair_open_used_at', 1);
$reg->host_set($m, 'last_boot_at', 12345);
my $r = $ob->pair_open('bsl-001', seconds => 120);
is($r->{seconds}, 120, 'seconds');
is($r->{fqdn}, 'bsl-001.lab.hps', 'the FQDN the request must carry');
is($r->{ends_at}, $now + 120, 'ends_at');
is($reg->host_get($m, 'pair_open_at'), $now, 'pair_open_at');
is($reg->host_get($m, 'pair_open_seconds'), 120, 'pair_open_seconds');
is($reg->host_get($m, 'pair_open_by'), 'tester', 'pair_open_by');
ok(!$reg->host_exists($m, 'ctrl_exec_paired_at') && !$reg->host_exists($m, 'ctrl_exec_paired'), 'previous pairing marks cleared as the boot path does');
ok(!$reg->host_exists($m, 'pair_open_used_at'), 'the used mark of an earlier window is cleared');
is($reg->host_get($m, 'last_boot_at'), 12345, 'last_boot_at is not touched (it means a boot script was served)');
is_deeply([ calls() ], ['pair-window 120'], 'the dispatcher window is opened through the hook for those seconds');
my ($ev) = grep { /HPS-EVENT pri=notice kind=pairing subject=5254000000b1 state=requested/ } @events;
like($ev, qr/opened by tester for 120s/, 'an event line: who, host, seconds');

my $w = $ob->pair_window($m);
is($w->{state}, 'open', 'window open');
is($w->{left}, 120, '120 s left');
$now += 100;
is($ob->pair_window($m)->{left}, 20, 'left counts down');
$now += 21;
is($ob->pair_window($m)->{state}, 'expired', 'expired');
$reg->host_set($m, 'pair_open_used_at', $now);
is($ob->pair_window($m)->{state}, 'used', 'used');

# default length
unlink $log;
$now = 1_800_001_000;
$r = $ob->pair_open($m);
is($r->{seconds}, 300, 'default 300');
{
    local $ENV{CTRL_EXEC_PAIR_WINDOW} = 200;
    $r = $ob->pair_open($m);
    is($r->{seconds}, 200, 'the default follows CTRL_EXEC_PAIR_WINDOW');
}
ok(!$reg->host_exists($m, 'pair_open_used_at'), 'reopening clears the used mark');

# the dispatcher's window does not open: the keys are taken back
{
    local $ENV{HOOK_RC} = 1;
    $e = err_of(sub { $ob->pair_open($m, seconds => 90) });
    is($e && $e->kind, 'failed', 'a hook failure fails the verb');
    ok(!$reg->host_exists($m, 'pair_open_at'), '... and no window is recorded as open');
}

# show carries the window
$ob->pair_open($m, seconds => 60);
is($ob->show($m)->{pair_window}{state}, 'open', 'show: the window state');

done_testing;
