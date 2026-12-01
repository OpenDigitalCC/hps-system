#!/usr/bin/env perl
# hps-onboard pair-open for two hosts registered by hand (fault of 2026-12-01: the second host's window
# could not be opened while the first was open). A host's window is its own record (pair_open_at,
# pair_open_seconds, pair_open_used_at); the dispatcher's listener is the hook's business
# (scripts/hps-forget-hook.sh pair-window, ce_pairing_window_ensure, tested in
# scripts/tests/test_rebuild_r2_pair_open_two_hosts.bats). Here the record of each host is proved
# independent of the other's, and a hook that cannot make the listener last takes back only its own host's keys.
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
my ($a, $b) = ('5254000000a1', '5254000000b2');
for my $h ([ $a, 'bsl-001', '10.9.0.50' ], [ $b, 'bsl-002', '10.9.0.51' ]) {
    $reg->host_set($h->[0], 'STATE', 'UNMANAGED');
    $reg->host_set($h->[0], 'HOSTNAME', $h->[1]);
    $reg->host_set($h->[0], 'IP', $h->[2]);
    $reg->host_set($h->[0], 'TYPE', 'BSL');
}

my $log  = "$base/hook.log";
my $hook = "$base/hook.sh";
open(my $hfh, '>', $hook) or die;
print {$hfh} <<'HOOK';
#!/usr/bin/env bash
echo "$*" >> "$HOOK_LOG"
if [[ -n "${HOOK_SAY:-}" ]]; then echo "$HOOK_SAY"; fi
exit "${HOOK_RC:-0}"
HOOK
close $hfh;
chmod 0755, $hook;
$ENV{HOOK_LOG} = $log;
sub calls { open(my $fh, '<', $log) or return (); chomp(my @l = <$fh>); close $fh; return @l }

my $now = 1_800_000_000;
my @events;
my $ob = HPS::Onboard->new(registry => $reg, forget_cmd => $hook, now => sub { $now }, logger => sub { push @events, "$_[0] $_[1]" });

# the first host, then the second while the first is open
my $ra = $ob->pair_open('bsl-001', seconds => 300);
$now += 40;
my $rb = $ob->pair_open('bsl-002', seconds => 300);
is_deeply([ calls() ], [ 'pair-window 300', 'pair-window 300' ], 'each pair-open asks the hook for its own window, one after the other');
is($reg->host_get($a, 'pair_open_at'), 1_800_000_000, 'host 1: its window starts when it was opened');
is($reg->host_get($b, 'pair_open_at'), 1_800_000_040, 'host 2: its own start');
is($reg->host_get($b, 'pair_open_seconds'), 300, 'host 2: its own length');
is($ob->pair_window($a)->{state}, 'open', 'host 1 is still open');
is($ob->pair_window($b)->{state}, 'open', 'host 2 is open');
is($ob->pair_window($a)->{left}, 260, 'host 1 has what is left of its own window');
is($ob->pair_window($b)->{left}, 300, 'host 2 has all of its own');
is($rb->{ends_at}, 1_800_000_340, 'host 2 ends 300 s after it was opened, whatever host 1 did');

# the first pairs: its window is used; the second stays open
$reg->host_set($a, 'ctrl_exec_paired_at', $now);
$reg->host_set($a, 'pair_open_used_at', $now);
is($ob->pair_window($a)->{state}, 'used', 'host 1: used by its pairing');
is($ob->pair_window($b)->{state}, 'open', 'host 2: still open after host 1 paired');
ok(!$reg->host_exists($b, 'pair_open_used_at') && !$reg->host_exists($b, 'ctrl_exec_paired_at'), "host 2's record has none of host 1's marks");

# a third pair-open of host 1 clears only host 1's marks
$now += 10;
$ob->pair_open('bsl-001', seconds => 120);
ok(!$reg->host_exists($a, 'pair_open_used_at') && !$reg->host_exists($a, 'ctrl_exec_paired_at'), "reopening host 1 clears host 1's used and paired marks");
is($reg->host_get($a, 'pair_open_seconds'), 120, 'and sets its new length');
is($reg->host_get($b, 'pair_open_seconds'), 300, "host 2's length is as it was");
is($reg->host_get($b, 'pair_open_at'), 1_800_000_040, "host 2's start is as it was");

# the hook cannot make the listener last (exit 6): the second host's keys go, the first's stay
{
    unlink $log;
    $reg->host_unset($b, $_) for qw(pair_open_at pair_open_by pair_open_seconds);
    local $ENV{HOOK_RC}  = 6;
    local $ENV{HOOK_SAY} = 'an approved pairing is being handed over to its agent; the listener was left as it is.';
    my $e = err_of(sub { $ob->pair_open('bsl-002', seconds => 300) });
    is($e && $e->kind, 'failed', 'a hook that cannot make the listener last fails the verb');
    like($e && $e->message, qr/did not open \(exit 6\), so none is open for \Q$b\E: an approved pairing is being handed over/, 'with the hook words');
    ok(!$reg->host_exists($b, 'pair_open_at') && !$reg->host_exists($b, 'pair_open_seconds') && !$reg->host_exists($b, 'pair_open_by'), "host 2 has no window recorded");
    is($ob->pair_window($b)->{state}, 'none', 'and none shown');
    is($reg->host_get($a, 'pair_open_seconds'), 120, "host 1's window is untouched by the failure");
    is($ob->pair_window($a)->{state}, 'open', 'and still open');
}

done_testing;
