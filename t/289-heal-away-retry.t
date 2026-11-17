#!/usr/bin/env perl
# An issue escalated to needs-human only because the heal was impossible while a
# host was away is tried again, once, when the host is back (HPS::IssueHeal head
# comment, docs/STORAGE-FAULTS.md). 17 Nov lab, issue 20261117-016: all three
# nodes hard powered off; the compute node answered again at 16:01:06 with no mirror
# (it runs from RAM: mirror-status exit 3), the issue went to needs-human, the
# storage host's storage-up finished at 16:01:10, and retry_portal skipped the
# needs-human issue; the mirror stayed degraded until a manual hps-issues retry.
# An escalation for a refusal (DIVERGED, no workload record, an operator's pause,
# a refusal for the disks) is never retried here.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Issues;
use HPS::IssueHeal;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my $MAC = '525400000012';
$reg->host_set($MAC, 'HOSTNAME', 'tch-001');
$reg->host_set($MAC, 'IP', '10.9.0.12');
$reg->host_set($MAC, 'ctrl_exec_paired_at', '1794400000');
my $REMOTE = 'iscsi:10.113.0.20:iqn.2026-01.hps.s1:sch-002-app';
$reg->cluster_set('lab', 'workload_t1', { state => 'running', vms => {
    'app' => { host => 'tch-001', disks => { root => { md => '/dev/md/t1-app-root', legs => [ 'local:s/app', $REMOTE ] },
        div => { md => '/dev/md/t1-app-div', legs => [ 'local:s/div', $REMOTE ] } } },
} });

$reg->cluster_set('lab', 'workload_t2', { state => 'partial', vms => {
    idleapp => { host => 'tch-001', state => 'stopped', disks => { root => { md => '/dev/md/t2-idle-root', legs => [ 'local:s/i', $REMOTE ] } } },
    runapp  => { host => 'tch-001', state => 'running', disks => { root => { md => '/dev/md/t2-run-root',  legs => [ 'local:s/r', $REMOTE ] } } },
} });

my $now = 1_794_500_000;
my @log;
my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });

# the node: what each script answers is set per test
my %answer;
my @calls;
my $runner = bless {}, 'Rec';
sub Rec::call {
    my ($s, %a) = @_;
    push @calls, join ' ', $a{script}, @{ $a{args} };
    my $r = $answer{ $a{script} } or return { rc => 1, stdout => '', stderr => "no answer set for $a{script}" };
    return ref $r eq 'CODE' ? $r->(%a) : $r;
}
my $heal = HPS::IssueHeal->new(issues => $is, runner => $runner, now => sub { $now });

my $NOT_A_MIRROR = { rc => 3, stdout => '', stderr => "[mirror-status] refused: t1-app-root is not a mirror on this node\n" };
my $DOWN = { rc => 1, stdout => '', stderr => "host 'tch-001.lab.hps' is unreachable - no route to host or network down\n" };
my $CLEAN = sub { my (%a) = @_; return { rc => 0, stdout => "MIRROR $a{args}[0] clean\n", stderr => '' } };

sub leg_issue {
    my ($mirror) = @_;
    my ($r) = $is->open_issue(kind => 'mirror-leg', key_fields => [qw(host mirror)],
        fields => { host => 'tch-001', mirror => $mirror, leg => 'iqn.2026-01.hps.s1:sch-002-app@10.113.0.20:3260' });
    $is->update($r->{id}, sub { my ($x) = @_; $x->{heal} = { attempts => 0, next_at => $now } });
    return $r->{id};
}
sub retries { my ($id) = @_; return [ map { $_->{detail} } grep { $_->{event} eq 'retry' } @{ $is->get($id)->{trail} } ] }

#--- 1. escalated because the node came back without its mirror: cause away
my $id = leg_issue('t1-app-root');
%answer = ('mirror-status' => $NOT_A_MIRROR);
is($heal->tick, 1, 'the due issue is attempted');
my $rec = $is->get($id);
is($rec->{state}, 'needs-human', 'mirror-status exit 3: needs-human');
is($rec->{heal}{cause}, 'away', 'the cause is recorded: away');
is($rec->{heal}{away_pair}, '1794400000', 'with the pairing time of the host at that moment');

#--- 2. a tick alone does nothing more
$now += 120;
is($heal->tick, 0, 'a needs-human issue is not attempted by the tick');
is(scalar @{ retries($id) }, 0, 'no retry in the trail');

#--- 3. the storage host's storage-up finishes: the escalated issue is retried
my @due = $heal->storage_back('10.113.0.20:3260');
is_deeply(\@due, [$id], 'storage_back: the away issue is made due');
$rec = $is->get($id);
is($rec->{state}, 'open', 'back to open');
is($rec->{heal}{attempts}, 0, 'with its attempts again');
is($rec->{heal}{next_at}, $now, 'due at once');
ok(!exists $rec->{heal}{cause}, 'the cause is cleared with the retry');
like(retries($id)->[0], qr/\Aautomatic retry: storage 10\.113\.0\.20 back \(escalated while it was away\)\z/, 'the trail records the automatic retry and its cause');
ok((grep { /^info hps-issue: retry \Q$id\E mirror-leg:tch-001:t1-app-root: storage 10\.113\.0\.20 back, healing now/ } @log), 'logged');
my @again = $heal->storage_back('10.113.0.20:3260');
is_deeply(\@again, [], 'the same event again: nothing more (the issue is open and due)');
is(scalar @{ retries($id) }, 1, 'one retry in the trail');

#--- 4. the fresh attempts fail too: it escalates again and stays
is($heal->tick, 1, 'the retry is attempted');
is($is->get($id)->{state}, 'needs-human', 'not mended: needs-human again');
is($is->get($id)->{heal}{cause}, 'away', 'still away');
$now += 3600;
is($heal->tick, 0, 'no loop: nothing is attempted without a new event');
is(scalar @{ retries($id) }, 1, 'no further retry');

#--- 5. the next return event retries it again, and it mends
$answer{'mirror-status'} = $CLEAN;
$heal->storage_back('10.113.0.20');
is($is->get($id)->{state}, 'open', 'the next storage-up: retried again');
is(scalar @{ retries($id) }, 2, 'a second retry in the trail');
$heal->tick;
is($is->get($id)->{state}, 'resolved', 'mirror-status clean: resolved');

#--- 6. the compute host pairing again retries it (its ctrl_exec_paired_at changed)
%answer = ('mirror-status' => $NOT_A_MIRROR);
$id = leg_issue('t1-app-other');
$heal->tick;
is($is->get($id)->{heal}{cause}, 'away', 'a second away issue');
$now += 60;
is($heal->tick, 0, 'host not paired again: no retry');
is($is->get($id)->{state}, 'needs-human', 'it stays');
$reg->host_set($MAC, 'ctrl_exec_paired_at', '1794500100');
is($heal->tick, 2, 'host paired again: retried (1) and attempted (2)');
like(retries($id)->[0], qr/\Aautomatic retry: host tch-001 paired again \(escalated while it was away\)\z/, 'the trail names the cause');
is($is->get($id)->{state}, 'needs-human', 'escalated again after the failed attempt');
is($is->get($id)->{heal}{away_pair}, '1794500100', 'with the new pairing time');
$now += 60;
is($heal->tick, 0, 'the same pairing is not a new event');
is(scalar @{ retries($id) }, 1, 'one retry only');
$is->resolve($id, 'test');

#--- 7. refusals are never retried
my $degraded = { rc => 0, stdout => "LEG $REMOTE kind=remote dev= write_mostly=0\nMIRROR t1-app-div degraded\n", stderr => '' };
my $div = leg_issue('t1-app-div');
%answer = ('mirror-status' => $degraded, 'mirror-rejoin' => { rc => 3, stdout => "DIVERGED t1-app-div: the legs differ\n", stderr => '' });
$heal->tick;
is($is->get($div)->{state}, 'needs-human', 'DIVERGED: needs-human');
is($is->get($div)->{heal}{cause}, 'refusal', 'the cause is refusal');
ok(!exists $is->get($div)->{heal}{away_pair}, 'no pairing time kept');

my $nowl = leg_issue('t1-no-record');
%answer = ('mirror-status' => { rc => 0, stdout => "MIRROR t1-no-record degraded\n", stderr => '' });
$heal->tick;
is($is->get($nowl)->{state}, 'needs-human', 'no workload record for the mirror: needs-human');
is($is->get($nowl)->{heal}{cause}, 'refusal', 'refusal too');

my $old = leg_issue('t1-old');    # escalated before the cause was recorded
$is->update($old, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'by an older healer'); $x->{heal} = { attempts => 2 } });

@due = $heal->storage_back('10.113.0.20:3260');
is_deeply(\@due, [], 'storage back: no refusal and no older escalation is retried');
$reg->host_set($MAC, 'ctrl_exec_paired_at', '1794500900');
is($heal->tick, 0, 'host paired again: none retried either');
for my $i ($div, $nowl, $old) {
    is($is->get($i)->{state}, 'needs-human', "$i stays needs-human");
    is(scalar @{ retries($i) }, 0, "$i has no retry in the trail");
}

#--- 8. guest-paused: given up after tries that were all the node not answering is away; a refusal among them makes it a refusal
sub give_up {
    my ($guest, @answers) = @_;
    my ($g) = $is->open_issue(kind => 'guest-paused', key_fields => [qw(host guest)], fields => { host => 'tch-001', guest => $guest });
    $is->update($g->{id}, sub { $_[0]{heal} = { attempts => 0, next_at => $now } });
    my $n = 0;
    $answer{'vm-status'} = sub { return $answers[ $n++ < $#answers ? $n - 1 : $#answers ] };
    for (1 .. HPS::GuestHeal::MAX_TRIES) {
        $now += 1000;
        $heal->tick;
    }
    return $g->{id};
}
my $g1 = give_up('ga', $DOWN);
is($is->get($g1)->{state}, 'needs-human', 'every try found the node away: given up');
is($is->get($g1)->{heal}{cause}, 'away', 'cause away');
my $g2 = give_up('gb', $DOWN, $DOWN, { rc => 2, stdout => '', stderr => "vm-status: something refused\n" });
is($is->get($g2)->{state}, 'needs-human', 'tries that included a refusal: given up');
is($is->get($g2)->{heal}{cause}, 'refusal', 'cause refusal');
$reg->host_set($MAC, 'ctrl_exec_paired_at', '1794501999');
$now += 10;
$heal->tick;
is(scalar @{ retries($g1) }, 1, 'the away guest issue is retried when its host pairs again');
is(scalar @{ retries($g2) }, 0, 'the refusal is not');

#--- 9. a mirror the node does not know for a guest the workload records as not running is idle, not an escalation
%answer = ('mirror-status' => $NOT_A_MIRROR);
my $idle = leg_issue('t2-idle-root');
$heal->tick;
$rec = $is->get($idle);
is($rec->{state}, 'open', 'VM recorded stopped: not escalated');
is($rec->{severity}, 'warning', 'not urgent');
is($rec->{heal}{attempts}, 0, 'no attempt spent');
is($rec->{heal}{next_at}, $now + $HPS::IssueHeal::DELAYS[-1], 'looked at again slowly');
ok(!exists $rec->{heal}{cause}, 'no cause: nothing was escalated');
like($rec->{trail}[-1]{detail}, qr/records VM idleapp stopped: not started, nothing to heal until it is/, 'the trail says why');
$now += 100;
my $ncalls = @calls;
$heal->tick;
ok(!(grep { /t2-idle-root/ } @calls[ $ncalls .. $#calls ]), 'not due: the node is not asked about it');
my @ids = HPS::IssueHeal::assembled($is, 'tch-001', ['t2-idle-root'], 'idleapp', 'mirror t2-idle-root assembled by start of t2');
is_deeply(\@ids, [$idle], 'a start assembling its mirror makes the open issue due now');
is($is->get($idle)->{heal}{next_at}, $now, 'due at once');
is_deeply(retries($idle), ['mirror t2-idle-root assembled by start of t2'], 'with the trail entry');
is_deeply([ HPS::IssueHeal::assembled($is, 'tch-001', ['t2-idle-root'], 'idleapp', 'again') ], [], 'already due: nothing more');
$is->resolve($idle, 'test');

my $run = leg_issue('t2-run-root');
$heal->tick;
is($is->get($run)->{state}, 'needs-human', 'VM recorded running, node without its mirror: escalated');
is($is->get($run)->{heal}{cause}, 'away', 'away');
$is->resolve($run, 'test');

#--- 10. assembled(): who is retried
my $aw = leg_issue('t2-run-root');
my $rf = leg_issue('t2-run-other');
my $ow = leg_issue('t2-run-root');    # same key as $aw: one issue
is($ow, $aw, 'same key, same issue');
$is->update($aw, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'away'); $x->{heal} = { attempts => 6, cause => 'away', away_pair => '' } });
$is->update($rf, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'DIVERGED'); $x->{heal} = { attempts => 1, cause => 'refusal' } });
my ($gp) = $is->open_issue(kind => 'guest-paused', key_fields => [qw(host guest)], fields => { host => 'tch-001', guest => 'runapp' });
$is->update($gp->{id}, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'gave up'); $x->{heal} = { attempts => 6, cause => 'away', away_pair => '' } });
my ($gp2) = $is->open_issue(kind => 'guest-paused', key_fields => [qw(host guest)], fields => { host => 'tch-001', guest => 'other' });
$is->update($gp2->{id}, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'gave up'); $x->{heal} = { attempts => 6, cause => 'away', away_pair => '' } });
my ($elsewhere) = $is->open_issue(kind => 'mirror-leg', key_fields => [qw(host mirror)], fields => { host => 'tch-009', mirror => 't2-run-root' });
$is->update($elsewhere->{id}, sub { my ($x) = @_; $is->set_state($x, 'needs-human', 'away'); $x->{heal} = { attempts => 6, cause => 'away', away_pair => '' } });
@ids = sort(HPS::IssueHeal::assembled($is, 'tch-001', ['t2-run-root'], 'runapp', 'mirror t2-run-root assembled by start of t2'));
is_deeply(\@ids, [ sort($aw, $gp->{id}) ], 'the away mirror-leg issue of the mirror and the away guest-paused issue of the guest');
like(retries($aw)->[0], qr/\Aautomatic retry: mirror t2-run-root assembled by start of t2 \(escalated while it was away\)\z/, 'trail: the automatic retry and its cause');
is($is->get($aw)->{state}, 'open', 'back to open');
is($is->get($aw)->{heal}{attempts}, 0, 'fresh attempts');
for my $i ($rf, $gp2->{id}, $elsewhere->{id}) {
    is($is->get($i)->{state}, 'needs-human', "$i: a refusal, another guest or another host is left");
    is(scalar @{ retries($i) }, 0, "$i: no retry");
}
HPS::IssueHeal::assembled($is, 'tch-001', ['t2-run-root'], 'runapp', 'x');
is(scalar @{ retries($aw) }, 1, 'once per event: the same call again retries nothing');

is(HPS::IssueHeal::unreachable({ rc => 1, stderr => "host 'x' did not respond on port 7443 - connection refused\n" }), 1, 'unreachable: did not respond');
is(HPS::IssueHeal::unreachable({ rc => 1, stderr => "vm-status: boom\n" }), 0, 'a script failing with exit 1 is not unreachable');
is(HPS::IssueHeal::unreachable({ rc => 3, stderr => "is unreachable\n" }), 0, 'nor is a refusal');

done_testing;
