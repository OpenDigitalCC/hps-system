#!/usr/bin/env perl
# HPS::GuestWatch: a guest the workload records say is running, that the newest
# vms sample of its reachable host does not list, is an issue (guest-not-running)
# once it has been missing from samples 300 s apart; it resolves when the guest is
# listed or is no longer recorded running. Independent of workload_autostart.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Issues;
use HPS::GuestWatch;
use HPS::Workload::Autostart;

my $T0 = $StorageFixture::NOW;    # the guests were started at this time

package FakeMetrics {
    sub new { bless { r => undef }, shift }
    sub latest { my ($s, $n) = @_; die "no monitor results\n" unless $s->{r}; return $s->{r} }
}

# sample(epoch => E, guests => [vm...], paused => [vm...], %host): the Metrics->latest('all') result
# of one host sch-001 with a vms check.
sub sample {
    my %o = @_;
    my %perf = ((map { ("${_}_vcpus" => 1, "${_}_rss" => 1000) } @{ $o{guests} // [] }),
        (map { ("${_}_paused_ioerror" => 1) } @{ $o{paused} // [] }), vms => scalar @{ $o{guests} // [] });
    my $check = { check => 'vms', state => 'OK', text => 'VMS OK', epoch => $o{epoch}, perf => \%perf, ($o{truncated} ? (truncated => 1) : ()) };
    return { hosts => [ { host => 'sch-001.lab', name => 'sch-001', mac => $StorageFixture::MAC, epoch => $o{epoch},
        worst => 'OK', checks => ($o{nocheck} ? [] : [$check]), ($o{unreachable} ? (unreachable => 'no route') : ()) } ] };
}

sub fixture {
    my ($f, $wl) = DrainFixture::setup();
    DrainFixture::make($f, $wl, 'core', 1);
    DrainFixture::make($f, $wl, 'plain', 3);
    my $m = FakeMetrics->new;
    my $now = $T0 + 1000;
    my @ev;
    my $is = HPS::Issues->new(registry => $f->{reg}, now => sub { $now }, logger => sub { });
    my $w = HPS::GuestWatch->new(registry => $f->{reg}, issues => $is, metrics => $m, workload => $wl, now => sub { $now },
        logger => sub { push @ev, "$_[0] $_[1]" });
    return { f => $f, wl => $wl, m => $m, is => $is, w => $w, ev => \@ev, now => \$now };
}

# scan($x, $epoch_of_sample, %sample): advance the clock to the sample's time, set the sample, tick.
sub scan {
    my ($x, $epoch, %o) = @_;
    ${ $x->{now} } = $epoch + 5;
    $x->{m}{r} = sample(epoch => $epoch, %o);
    $x->{w}{next_scan} = 0;
    return $x->{w}->tick;
}
sub open_issues { my ($x) = @_; return [ grep { $_->{kind} eq 'guest-not-running' } $x->{is}->list ] }
sub keys_of { my ($x) = @_; return [ sort map { $_->{key} } @{ open_issues($x) } ] }

#--- running guests: nothing
{
    my $x = fixture();
    is(scan($x, $T0 + 100, guests => [qw(core-vm plain-vm)]), 0, 'every guest listed: nothing');
    is(scalar(@{ open_issues($x) }), 0, 'no issue');
}

#--- missing: reported only after GRACE, once
{
    my $x = fixture();
    is(scan($x, $T0 + 100, guests => ['plain-vm']), 0, 'first sample without core-vm: not yet');
    is(scalar(@{ open_issues($x) }), 0, 'no issue');
    is(scan($x, $T0 + 250, guests => ['plain-vm']), 0, '150 s later: still not');
    is(scalar(@{ open_issues($x) }), 0, 'no issue');
    is(scan($x, $T0 + 400, guests => ['plain-vm']), 1, '300 s after the first: the issue opens');
    my ($i) = @{ open_issues($x) };
    is($i->{key}, 'guest-not-running:core:core-vm', 'key: workload and VM');
    is($i->{severity}, 'warning', 'warning');
    is($i->{state}, 'open', 'open');
    is($i->{opened_by}, 'hps-guestwatch', 'the issue records who opened it');
    is_deeply($i->{fields}, { workload => 'core', vm => 'core-vm', host => 'sch-001' }, 'fields: workload, VM, host');
    like($i->{summary}, qr/^workload core VM core-vm on sch-001 is recorded running but is shut off \(or not defined\) there; start it with hps-workload start core --vm core-vm$/, 'summary');
    like($i->{trail}[0]{detail}, qr/recorded running, not in the vms samples of the host since \d+ \(newest \d+\)/, 'trail says what was seen');
    ok(scalar(grep { /HPS-ALERT pri=warning kind=workload subject=core\/core-vm state=warning recorded running but its host does not run it \(sch-001\); issue / } @{ $x->{ev} }), 'a warning event');
    is(scan($x, $T0 + 460, guests => ['plain-vm']), 0, 'the next scans add nothing');
    is($x->{is}->get($i->{id})->{seen}, 1, 'the issue was not reported again');

    # seen running: resolved
    is(scan($x, $T0 + 520, guests => [qw(core-vm plain-vm)]), 1, 'listed again: resolved');
    is(scalar(@{ open_issues($x) }), 0, 'no open issue');
    my $r = $x->{is}->get($i->{id});
    is($r->{state}, 'resolved', 'resolved');
    is($r->{resolution}{by}, 'monitor', 'by the monitor');
    like($r->{resolution}{result}, qr/listed by the vms sample of \d+/, 'with its evidence');
    ok(scalar(grep { /HPS-EVENT pri=notice kind=workload subject=core\/core-vm state=ok guest-not-running issue \S+ resolved/ } @{ $x->{ev} }), 'a clearing event');

    # and the grace starts again
    is(scan($x, $T0 + 580, guests => ['plain-vm']), 0, 'missing again: the grace begins again');
}

#--- a guest missing only in one sample, then back: never reported
{
    my $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 160, guests => [qw(core-vm plain-vm)]);
    scan($x, $T0 + 460, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a listing in between restarts the count: no issue');
}

#--- with workload_autostart off the state is still reported
{
    my $x = fixture();
    $x->{f}{reg}->cluster_set('lab', 'workload_autostart', 'off');
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    is_deeply(keys_of($x), ['guest-not-running:core:core-vm'], 'workload_autostart=off: the issue is raised all the same');
}

#--- the issue autostart opened is the same issue: no second one, and the watch resolves it
{
    my $x = fixture();
    my $rec = HPS::Workload::Autostart::open_issue($x->{is}, 'core', 'core-vm', 'sch-001', 'it could not be started: boom', 'detail', 'hps-workload autostart');
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 1, 'one issue for the guest');
    is($x->{is}->get($rec->{id})->{seen}, 1, 'the watch did not add to it');
    scan($x, $T0 + 510, guests => [qw(core-vm plain-vm)]);
    is($x->{is}->get($rec->{id})->{state}, 'resolved', 'seen running: the autostart issue resolves');
}

#--- what the watch must not judge
{
    my $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm'], paused => ['core-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm'], paused => ['core-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a paused guest is the guest-paused issue\'s');

    $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm'], unreachable => 1);
    scan($x, $T0 + 450, guests => ['plain-vm'], unreachable => 1);
    is(scalar(@{ open_issues($x) }), 0, 'an unreachable host: nothing is known');

    $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm'], nocheck => 1);
    scan($x, $T0 + 450, guests => ['plain-vm'], nocheck => 1);
    is(scalar(@{ open_issues($x) }), 0, 'no vms check: nothing is known');

    $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm'], truncated => 1);
    scan($x, $T0 + 450, guests => ['plain-vm'], truncated => 1);
    is(scalar(@{ open_issues($x) }), 0, 'a line cut short by syslog: the list may be missing guests');

    $x = fixture();
    my @many = map { sprintf('g%02d-vm', $_) } 1 .. 64;
    scan($x, $T0 + 100, guests => \@many);
    scan($x, $T0 + 450, guests => \@many);
    is(scalar(@{ open_issues($x) }), 0, 'a list as long as the cap may be cut: nothing is known');

    $x = fixture();
    scan($x, $T0 - 500, guests => ['plain-vm']);
    ${ $x->{now} } = $T0 + 2000;
    scan($x, $T0 - 200, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a sample from before the recorded start says nothing about the guest');

    $x = fixture();
    $x->{m}{r} = sample(epoch => $T0 + 100, guests => ['plain-vm']);
    ${ $x->{now} } = $T0 + 100 + 1000;
    $x->{w}{next_scan} = 0;
    $x->{w}->tick;
    $x->{m}{r} = sample(epoch => $T0 + 450, guests => ['plain-vm']);
    ${ $x->{now} } = $T0 + 450 + 1000;
    $x->{w}{next_scan} = 0;
    $x->{w}->tick;
    is(scalar(@{ open_issues($x) }), 0, 'a sample older than 900 s is stale: not judged');

    $x = fixture();
    $x->{f}{reg}->host_set($StorageFixture::MAC, 'drain', { state => 'drained', guests => [] });
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a drained host: its guests were stopped on purpose');

    $x = fixture();
    DrainFixture::set_rec($x->{f}, 'core', sub { $_[0]{vms}{'core-vm'}{state} = 'stopped' });
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a guest recorded stopped is not "found shut off"');

    $x = fixture();
    $x->{m}{r} = undef;
    ${ $x->{now} } = $T0 + 100;
    is($x->{w}->tick, 0, 'no monitor result: nothing happens');
    ok(scalar(grep { /state=unreadable cannot read the monitor results: no monitor results/ } @{ $x->{ev} }), 'and is said once');
}

#--- the issue ends when the record stops saying running, or is gone
{
    my $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 1, 'fixture: the issue is open');
    DrainFixture::set_rec($x->{f}, 'core', sub { $_[0]{vms}{'core-vm'}{state} = 'stopped' });
    scan($x, $T0 + 510, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'recorded stopped on purpose: the issue resolves');
    like($x->{is}->get('' . ($x->{is}->list(all => 1))[0]{id})->{resolution}{result}, qr/the record says stopped now, not running/, 'and says why');

    $x = fixture();
    scan($x, $T0 + 100, guests => ['plain-vm']);
    scan($x, $T0 + 450, guests => ['plain-vm']);
    $x->{f}{reg}->cluster_unset('lab', 'workload_core');
    scan($x, $T0 + 510, guests => ['plain-vm']);
    is(scalar(@{ open_issues($x) }), 0, 'a destroyed workload: the issue resolves');
}

#--- rate limit
{
    my $x = fixture();
    ${ $x->{now} } = $T0 + 105;
    $x->{m}{r} = sample(epoch => $T0 + 100, guests => ['plain-vm']);
    $x->{w}{next_scan} = 0;
    $x->{w}->tick;
    $x->{m}{r} = sample(epoch => $T0 + 450, guests => ['plain-vm']);
    ${ $x->{now} } = $T0 + 130;
    is($x->{w}->tick, 0, 'a second tick within 60 s does not scan');
    is(scalar(@{ open_issues($x) }), 0, 'so nothing opened');
}

done_testing;
