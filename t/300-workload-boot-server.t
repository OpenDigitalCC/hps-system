#!/usr/bin/env perl
# VM field boot_server (docs/WORKLOADS.md "Guests after a host restart"): the definition check,
# `set --boot-server`, the order and the wait of autostart (one wait per boot server, ready at once,
# the bound that passes, the unrelated guests that go on), the readiness probe (node script
# cnh-ips-status, the settle fallback) and the wait of `start`. No test sleeps: the clock, the sleep and
# (except where the probe itself is under test) the probe are injected.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use POSIX qw(strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Issues;
use HPS::Workload;
use HPS::Workload::Net;
use HPS::Workload::Autostart;
use HPS::Workload::BootServer;

package StateCE {
    our @ISA = ('FakeCE');
    sub call {
        my ($self, %c) = @_;
        my $r = $self->SUPER::call(%c);
        return $r unless $c{script} eq 'vm-status';
        my $vm = $c{args}[0];
        my $a = $self->{state}{$vm} // 'shut off';
        return { rc => 0, stdout => "NIC $vm 0 - br-mgmt 52:54:00:00:00:aa vlans=-\nVM $vm $a\n", stderr => '' };
    }
    sub ping { my ($self, $mac) = @_; return $self->{pings}{$mac} // 1 }
}

#--- definitions
sub dep_def {    # a network-boot node whose boot server is $spec
    my ($name, $spec) = @_;
    my $d = DrainFixture::wdef($name, 3);
    my $v = $d->{vms}[0];
    delete $v->{image};
    $v->{boot} = 'network';
    $v->{compute_host} = $DrainFixture::HOST;
    $v->{boot_server} = $spec if defined $spec;
    return $d;
}
sub vdef { my ($name, %v) = @_; my $d = dep_def($name); @{ $d->{vms}[0] }{ keys %v } = values %v; delete $d->{vms}[0]{boot_server} unless defined $v{boot_server}; return $d }
sub refused_def {
    my ($re, $what, $d) = @_;
    my $ok = eval { HPS::Workload::validate($d); 1 };
    ok(!$ok && ref $@ && $@->message =~ $re, $what) or diag($ok ? 'accepted' : (ref $@ ? $@->message : $@));
}

#--- the definition check
{
    my $d = dep_def('anode', 'zips');
    my $v = HPS::Workload::validate($d);
    is($v->{vms}[0]{boot_server}, 'zips', 'a workload name is accepted and kept');
    is(HPS::Workload::validate(dep_def('anode', 'zips/zips-vm'))->{vms}[0]{boot_server}, 'zips/zips-vm', 'workload/vm too');
    ok(!exists HPS::Workload::validate(dep_def('anode'))->{vms}[0]{boot_server}, 'absent stays absent');
    refused_def(qr/boot_server must be a workload name, or workload\/vm/, 'a bad name', dep_def('anode', 'Zips'));
    refused_def(qr/boot_server must be a workload name/, 'two slashes', dep_def('anode', 'a/b/c'));
    refused_def(qr/boot_server must be a workload name/, 'a number', dep_def('anode', 5));
    refused_def(qr/boot_server must be a workload name/, 'a list', dep_def('anode', ['zips']));
    my $disk = DrainFixture::wdef('adisk', 3);
    $disk->{vms}[0]{boot_server} = 'zips';
    refused_def(qr/boot_server is only for a VM with "boot": "network"/, 'a disk-boot VM', $disk);
    refused_def(qr/boot_server must not name the VM itself/, 'its own workload (one VM)', dep_def('anode', 'anode'));
    refused_def(qr/boot_server must not name the VM itself/, 'itself', dep_def('anode', 'anode/anode-vm'));
    my $two = dep_def('duo', 'duo/duo-b');
    my %b = %{ dep_def('duo')->{vms}[0] };
    $b{name} = 'duo-b';
    push @{ $two->{vms} }, \%b;
    is(HPS::Workload::validate($two)->{vms}[0]{boot_server}, 'duo/duo-b', 'another VM of its own workload is allowed');
    $two->{vms}[0]{boot_server} = 'duo';
    refused_def(qr/names this workload without a VM/, 'its own workload without a VM (two VMs)', $two);
    $two->{vms}[0]{boot_server} = 'duo/duo-x';
    refused_def(qr/names the VM 'duo-x', which this workload does not have/, 'an unknown VM of its own workload', $two);
}

#--- the fleet: a boot server (a plain class 4 guest, sorting AFTER its dependents), two nodes that boot from it,
# an unrelated guest, all recorded running and shut off on the node
my $NOW = 1_800_000_000;
my @sleeps;
my %clock = (now => sub { $NOW }, sleep => sub { push @sleeps, $_[0]; $NOW += $_[0] });
sub fleet {
    my %o = @_;
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    DrainFixture::make($f, $wl, 'zips', 4);
    for my $n (qw(anode bnode)) {
        StorageFixture::write_def($f, dep_def($n, 'zips'));
        $wl->run('create', $n);
        $wl->run('start', $n);
    }
    DrainFixture::make($f, $wl, 'plain', 3);
    DrainFixture::reset_calls($f);
    $f->{ce}{state} = {};
    @sleeps = ();
    return ($f, $wl);
}
sub autostart { my ($wl, @a) = @_; return HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, bs_now => $clock{now}, bs_sleep => $clock{sleep}, bs_interval => 5, @a) }
sub starts { my ($f) = @_; return [ map { $_->{args}[0] } grep { $_->{script} eq 'vm-start' } $f->{ce}->calls ] }
sub open_issues { my ($f) = @_; return [ grep { $_->{kind} eq 'guest-not-running' } HPS::Issues->new(registry => $f->{reg}, logger => sub { })->list ] }
sub order { my ($r) = @_; return [ map { $_->{workload} } @{ $r->{guests} } ] }

#--- the order: the boot server before its dependents, wherever the names fall; the dry run says so
{
    my ($f, $wl) = fleet();
    my $r = HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, dry_run => 1);
    is_deeply(order($r), [qw(plain zips anode bnode)], 'the guests with no boot_server first (the boot server among them, by its tier), the dependents last');
    is(join(',', map { $_->{boot_server} // '-' } @{ $r->{guests} }), '-,-,zips,zips', 'each dependent carries its boot server');
    my $t = HPS::Workload::Autostart::render($r);
    like($t, qr/anode\/anode-vm .*\n\s+would wait for its boot server zips \(cluster key boot_server_wait_seconds\)/, 'dry run text: names the boot server a dependent waits for');
    is(scalar(() = $t =~ /would wait for its boot server zips/g), 2, 'once per dependent');
    is(scalar(() = $f->{ce}->calls), 0, 'a dry run sends nothing');
    # without the field the node tier comes first, as it always did
    my ($f2, $wl2) = DrainFixture::setup();
    bless $f2->{ce}, 'StateCE';
    DrainFixture::make($f2, $wl2, 'zips', 4);
    StorageFixture::write_def($f2, dep_def('anode'));
    $wl2->run('create', 'anode');
    $wl2->run('start', 'anode');
    is_deeply(order(HPS::Workload::Autostart::autostart($wl2, $DrainFixture::HOST, dry_run => 1)), [qw(anode zips)], 'baseline: with no boot_server the network-boot VM sorts first');
}

#--- one wait for several dependents; not ready, not ready, then ready
{
    my ($f, $wl) = fleet();
    my @looks;
    my $r = autostart($wl, bs_wait => 600, bs_settle => 90,
        bs_probe => sub { my ($w, $info, %o) = @_; push @looks, $info->{key}; return @looks < 3 ? { ready => 0, signal => 'node script', detail => 'dhcp: nothing listens' } : { ready => 1, signal => 'node script', detail => 'IPS ready' } });
    is($r->{outcome}, 'started', 'all started');
    is($r->{exit}, 0, 'exit 0');
    is_deeply(starts($f), [qw(plain-vm zips-vm anode-vm bnode-vm)], 'started in the order: the unrelated guest and the boot server, then the nodes');
    is(scalar(@looks), 3, 'the boot server was looked at 3 times for TWO dependents: one wait');
    is_deeply(\@sleeps, [ 5, 5 ], 'it slept between the looks only');
    is_deeply([ @looks[0, 1] ], [ 'zips/zips-vm', 'zips/zips-vm' ], 'the key is workload/vm');
    my $log = join "\n", @{ $f->{log} };
    like($log, qr/waiting for the boot server zips\/zips-vm \(up to 600 s\) before starting anode\/anode-vm/, 'logged: the wait begins');
    like($log, qr/boot server zips\/zips-vm ready after waiting 10 s \(node script signal: IPS ready\)/, 'logged: ready, with the signal used');
    is(scalar(() = $log =~ /waiting for the boot server/g), 1, 'logged once');
}

#--- ready at once: no wait at all
{
    my ($f, $wl) = fleet();
    my $n = 0;
    my $r = autostart($wl, bs_probe => sub { $n++; return { ready => 1, signal => 'settle', detail => 'running for 4000 s, settle time 90 s passed' } });
    is($r->{exit}, 0, 'ready at once: ok');
    is($n, 1, 'looked at once');
    is_deeply(\@sleeps, [], 'and not slept');
    is_deeply(starts($f), [qw(plain-vm zips-vm anode-vm bnode-vm)], 'everything started');
}

#--- the bound passes: the dependents are not started, issue, event, the rest go on, exit 1
{
    my ($f, $wl) = fleet();
    my $n = 0;
    my $r = autostart($wl, bs_wait => 20, bs_probe => sub { $n++; return { ready => 0, signal => 'node script', detail => 'cnh-001: IPS not ready: dhcp: nothing listens for DHCP (UDP 67)' } });
    is($r->{outcome}, 'failed', 'outcome failed');
    is($r->{exit}, 1, 'exit status as for a failed guest');
    is_deeply(starts($f), [qw(plain-vm zips-vm)], 'the boot server and the unrelated guest are started; the dependents are NOT');
    is($n, 5, 'looked at 5 times in 20 s at 5 s steps, for both dependents together');
    is_deeply(\@sleeps, [ 5, 5, 5, 5 ], 'slept to the bound and no further');
    my %g = map { $_->{workload} => $_ } @{ $r->{guests} };
    is($g{anode}{result}, 'failed', 'dependent 1 failed');
    is($g{bnode}{result}, 'failed', 'dependent 2 failed');
    is($g{plain}{result}, 'started', 'the unrelated guest started');
    like($g{anode}{error}, qr/its boot server zips\/zips-vm did not become ready within 20 s \(cnh-001: IPS not ready: dhcp/, 'the error names the boot server and what was found');
    like($g{bnode}{error}, qr/its boot server zips\/zips-vm is not ready/, 'the second one reports the same answer without a second wait');
    my @is = sort { $a->{key} cmp $b->{key} } @{ open_issues($f) };
    is(scalar(@is), 2, 'one guest-not-running issue per dependent');
    like($is[0]{trail}[0]{detail} // '', qr/boot server zips\/zips-vm did not become ready within 20 s/, 'its detail names the boot server') or diag explain $is[0];
    like(join("\n", map { $_->{summary} } @is), qr/workload anode VM anode-vm on sch-001 was not started .* its boot server zips\/zips-vm did not become ready/, 'and so does the summary');
    my $log = join "\n", @{ $f->{log} };
    like($log, qr/state=failed autostart sch-001: anode\/anode-vm not started: its boot server zips\/zips-vm did not become ready/, 'the event is logged');
    like($log, qr/boot server zips\/zips-vm NOT ready after waiting 20 s/, 'and the wait');
    like(HPS::Workload::Autostart::render($r), qr/autostart INCOMPLETE: not started: anode\/anode-vm, bnode\/bnode-vm/, 'the text says what was not started');
    # the next run, the boot server up now: the dependents start and the issues resolve
    $f->{ce}{state}{'zips-vm'} = 'running';
    $f->{ce}{state}{'plain-vm'} = 'running';
    DrainFixture::reset_calls($f);
    $r = autostart($wl, bs_probe => sub { return { ready => 1, signal => 'node script', detail => 'IPS ready' } });
    is($r->{exit}, 0, 'a later run is clean');
    is_deeply(starts($f), [qw(anode-vm bnode-vm)], 'it starts the dependents only');
    is(scalar(@{ open_issues($f) }), 0, 'and the issues are resolved');
}

#--- the new order: unrelated guests start BEFORE the wait; groups per boot server; chain; cycle
sub fleet2 {    # plain guests, two boot servers (zips, zaps), nodes on each, a chain and a loop
    my %o = @_;
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    DrainFixture::make($f, $wl, $_, 4) for qw(zips zaps);
    DrainFixture::make($f, $wl, 'plain', 3);
    for my $p ([ anode => 'zips' ], [ bnode => 'zaps' ], [ cnode => 'zips' ]) {
        StorageFixture::write_def($f, dep_def(@$p));
        $wl->run('create', $p->[0]);
        $wl->run('start', $p->[0]);
    }
    DrainFixture::reset_calls($f);
    $f->{ce}{state} = {};
    @sleeps = ();
    return ($f, $wl);
}
{
    my ($f, $wl) = fleet2();
    my $r = HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, dry_run => 1);
    is_deeply(order($r), [qw(plain zaps zips anode cnode bnode)], 'plain guests first (zips and zaps among them), then one group per boot server, in order of first appearance');
    my $t = HPS::Workload::Autostart::render($r);
    like($t, qr/plain\/plain-vm .*\n.*zaps\/zaps-vm .*\n.*zips\/zips-vm .*\n.*anode\/anode-vm .*\n.*would wait for its boot server zips .*\n.*cnode\/cnode-vm .*\n.*would wait for its boot server zips .*\n.*bnode\/bnode-vm .*\n.*would wait for its boot server zaps/, 'dry run text, in that order, naming each boot server');

    # the unrelated guests are started before the first look at a boot server
    my @seen;
    $r = autostart($wl, bs_probe => sub { push @seen, join ',', @{ starts($f) }; return { ready => 1, signal => 'node script', detail => 'IPS ready' } });
    is_deeply(starts($f), [qw(plain-vm zaps-vm zips-vm anode-vm cnode-vm bnode-vm)], 'started in the new order');
    is($seen[0], 'plain-vm,zaps-vm,zips-vm', 'the first look comes after every unrelated guest and both boot servers are started');
    is(scalar(@seen), 2, 'one look per boot server (zips for anode and cnode, zaps for bnode)');
}

# a timeout on one boot server still lets the other group start
{
    my ($f, $wl) = fleet2();
    my %n;
    my $r = autostart($wl, bs_wait => 10, bs_probe => sub { my ($w, $info) = @_; $n{ $info->{key} }++; return $info->{key} eq 'zips/zips-vm' ? { ready => 0, signal => 'node script', detail => 'IPS not ready: dhcp' } : { ready => 1, signal => 'node script', detail => 'IPS ready' } });
    is($r->{exit}, 1, 'exit 1');
    is_deeply(starts($f), [qw(plain-vm zaps-vm zips-vm bnode-vm)], 'the zaps group started, the zips group did not');
    my %g = map { $_->{workload} => $_->{result} } @{ $r->{guests} };
    is("$g{anode} $g{cnode} $g{bnode}", 'failed failed started', 'results per group');
    is($n{'zips/zips-vm'}, 3, 'the bound spent once on zips (0, 5, 10 s)');
}

# a chain: C boots from B, B boots from A; the chain is in dependency order whatever the names
{
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    DrainFixture::make($f, $wl, 'aaa', 3);
    for my $p ([ zb => 'aaa' ], [ ac => 'zb' ]) {
        StorageFixture::write_def($f, dep_def(@$p));
        $wl->run('create', $p->[0]);
        $wl->run('start', $p->[0]);
    }
    DrainFixture::reset_calls($f);
    my $r = HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, dry_run => 1);
    is_deeply(order($r), [qw(aaa zb ac)], 'a chain: the middle one after its boot server, the last after the middle one (names would say ac first)');
    my @looks;
    $r = autostart($wl, bs_probe => sub { my ($w, $info) = @_; push @looks, $info->{key}; return { ready => 1, signal => 'x', detail => 'x' } });
    is_deeply(starts($f), [qw(aaa-vm zb-vm ac-vm)], 'started in that order');
    is_deeply(\@looks, [ 'aaa/aaa-vm', 'zb/zb-vm' ], 'each boot server looked at once, the middle one after it was started');
    # the middle one fails to start: the last is not started, with no wait
    DrainFixture::reset_calls($f);
    $f->{ce}{rc}{'vm-start'} = [ 0, 1 ];
    @looks = ();
    $r = autostart($wl, bs_probe => sub { my ($w, $info) = @_; push @looks, $info->{key}; return { ready => 1, signal => 'x', detail => 'x' } });
    my %g = map { $_->{workload} => $_ } @{ $r->{guests} };
    is($g{zb}{result}, 'failed', 'the middle of the chain failed to start');
    is($g{ac}{result}, 'failed', 'so the last was not started');
    like($g{ac}{error}, qr/its boot server zb\/zb-vm is not ready \(it could not be started in this run/, 'and says why');
}

# a cycle: not started, issue opened, no endless loop, the rest go on
{
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    DrainFixture::make($f, $wl, 'plain', 3);
    for my $p ([ xa => 'xb' ], [ xb => 'xa' ]) {
        StorageFixture::write_def($f, dep_def(@$p));
        $wl->run('create', $p->[0]);
        $wl->run('start', $p->[0]);
    }
    DrainFixture::reset_calls($f);
    my $n = 0;
    my $r = autostart($wl, bs_probe => sub { $n++; return { ready => 1, signal => 'x', detail => 'x' } });
    is_deeply(order($r), [qw(plain xa xb)], 'the cycle comes last');
    is_deeply(starts($f), ['plain-vm'], 'only the unrelated guest is started');
    is($n, 0, 'nothing is waited for');
    is($r->{exit}, 1, 'exit 1');
    my %g = map { $_->{workload} => $_ } @{ $r->{guests} };
    like($g{xa}{error}, qr/the boot_server chain loops back to this guest/, 'the error says so');
    is(scalar(@{ open_issues($f) }), 2, 'an issue for each');
}

#--- a boot server that could not be started in this run is not waited for
{
    my ($f, $wl) = fleet();
    $f->{ce}{rc}{'vm-start'} = [ 0, 1 ];    # the plain guest's start works, the boot server's (the second) fails
    my $n = 0;
    my $r = autostart($wl, bs_probe => sub { $n++; return { ready => 1, signal => 'x', detail => 'x' } });
    is($n, 0, 'no look: it did not start');
    is($r->{exit}, 1, 'exit 1');
    my %g = map { $_->{workload} => $_ } @{ $r->{guests} };
    is($g{zips}{result}, 'failed', 'the boot server failed');
    like($g{anode}{error}, qr/its boot server zips\/zips-vm is not ready \(it could not be started in this run/, 'the dependents say why');
    is($g{plain}{result}, 'started', 'the unrelated guest started');
    is_deeply(\@sleeps, [], 'no waiting');
}

#--- a boot server this run does not start (recorded stopped) is still looked at: up already, no wait
{
    my ($f, $wl) = fleet();
    $wl->run('stop', 'zips');
    DrainFixture::reset_calls($f);
    my $n = 0;
    my $r = autostart($wl, bs_probe => sub { $n++; return { ready => 1, signal => 'node script', detail => 'IPS ready' } });
    is($r->{exit}, 0, 'ok');
    is_deeply(starts($f), [qw(plain-vm anode-vm bnode-vm)], 'the dependents and the others start, the stopped boot server is left');
    is($n, 1, 'the boot server was looked at once');
    is_deeply(\@sleeps, [], 'no wait');
}

#--- a dependent the node says is running is left alone and costs no wait
{
    my ($f, $wl) = fleet();
    $f->{ce}{state} = { 'anode-vm' => 'running', 'bnode-vm' => 'running' };
    my $n = 0;
    autostart($wl, bs_probe => sub { $n++; return { ready => 0, signal => 'x', detail => 'x' } });
    is($n, 0, 'no look at the boot server: nothing depends on it now');
}

#--- a boot server that cannot be found fails at once, without waiting
{
    my ($f, $wl) = fleet();
    StorageFixture::write_def($f, dep_def('cnode', 'nowhere'));
    $wl->run('create', 'cnode');
    $wl->run('start', 'cnode');
    DrainFixture::reset_calls($f);
    $f->{ce}{state} = { 'zips-vm' => 'running', 'plain-vm' => 'running', 'anode-vm' => 'running', 'bnode-vm' => 'running' };
    my $r = autostart($wl, bs_wait => 600);
    my ($g) = grep { $_->{workload} eq 'cnode' } @{ $r->{guests} };
    is($g->{result}, 'failed', 'not started');
    like($g->{error}, qr/boot server nowhere is not ready \(workload nowhere has no record/, 'names it and says why');
    is_deeply(\@sleeps, [], 'did not wait for a name that cannot come true');
}

#--- the probe itself: node script, older image, not a registered host
{
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    DrainFixture::make($f, $wl, 'zips', 4);
    my $MACK = '525400aabb01';
    $f->{reg}->host_set($MACK, 'TYPE', 'CNH');
    $f->{reg}->host_set($MACK, 'HOSTNAME', 'cnh-001');
    DrainFixture::set_rec($f, 'zips', sub { $_[0]{vms}{'zips-vm'}{macs} = ['52:54:00:aa:bb:01'] });
    sub started_at { my ($ago) = @_; DrainFixture::set_rec($f, 'zips', sub { $_[0]{vms}{'zips-vm'}{started_at} = strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($NOW - $ago)) }) }
    my $look = sub { my %o = @_; @sleeps = (); return HPS::Workload::BootServer::wait_ready($wl, 'zips', %clock, interval => 5, wait => 20, settle => 90, %o) };

    $f->{ce}{state}{'zips-vm'} = 'shut off';
    my $r = $look->();
    ok(!$r->{ready}, 'a guest the node says is shut off is not ready');
    like($r->{detail}, qr/the guest is 'shut off' on sch-001/, 'and says so');
    is($r->{waited}, 20, 'after waiting the bound');

    $f->{ce}{state}{'zips-vm'} = 'running';
    $f->{ce}{out}{'cnh-ips-status'} = "check unit: pass x\nIPS ready address=a\n";
    $r = $look->();
    ok($r->{ready}, 'the node script says IPS ready: ready');
    is($r->{signal}, 'node script', 'signal: the node script');
    is($r->{waited}, 0, 'no wait');
    like($r->{detail}, qr/^cnh-001: IPS ready address=/, 'names the host');
    my ($c) = grep { $_->{script} eq 'cnh-ips-status' } reverse $f->{ce}->calls;
    is($c->{mac}, $MACK, 'asked on the registered host, not the compute host');
    is_deeply($c->{args}, [], 'with no arguments');

    $f->{ce}{out}{'cnh-ips-status'} = "check dhcp: fail nothing listens\nIPS not ready: dhcp: nothing listens\n";
    $f->{ce}{rc}{'cnh-ips-status'} = 1;
    $r = $look->();
    ok(!$r->{ready}, 'the node script says not ready: not ready');
    is($r->{signal}, 'node script', 'signal: the node script');
    like($r->{detail}, qr/IPS not ready: dhcp/, 'the reason is carried');
    is($r->{waited}, 20, 'waited the bound');

    # waited is the time by the clock: the looks themselves take time (a node call), not only the sleeps
    {
        my ($t, $n, $slept) = (1000, 0, 0);
        my $w = HPS::Workload::BootServer::wait_ready($wl, 'zips', wait => 600, settle => 90, interval => 5,
            now => sub { $t }, sleep => sub { $t += $_[0]; $slept += $_[0] },
            probe => sub { $t += 12; return ++$n >= 3 ? { ready => 1, signal => 'node script', detail => 'x' } : { ready => 0, signal => 'none', detail => 'y' } });
        ok($w->{ready}, 'slow looks: ready at the third');
        is($slept, 10, 'two sleeps of 5 s between three looks');
        is($w->{waited}, 46, 'waited counts the three looks of 12 s and the 10 s slept, not the sleeps alone');
    }

    # an older image: ctrl-exec refuses the unknown script; the node answers ctrl-exec
    $f->{ce}{out}{'cnh-ips-status'} = '';
    $f->{ce}{err}{'cnh-ips-status'} = "script 'cnh-ips-status' is not allowed\n";
    started_at(4000);
    $r = $look->();
    ok($r->{ready}, 'script absent, ctrl-exec answers, the guest has run for long: ready on the settle signal');
    is($r->{signal}, 'settle', 'signal: settle');
    like($r->{detail}, qr/image has no node script cnh-ips-status/, 'says the script is absent (older image)');
    started_at(30);
    $r = $look->();
    ok(!$r->{ready}, 'script absent and the guest only 30 s old: not ready within a 20 s wait');
    is($r->{signal}, 'settle', 'signal: settle');
    started_at(30);
    $r = $look->(wait => 80);
    ok($r->{ready}, 'but ready when it has been up 90 s');
    cmp_ok($r->{waited}, '>=', 60, 'after waiting the rest of the settle time');
    cmp_ok($r->{waited}, '<=', 65, 'and no longer');
    # the node does not answer ctrl-exec at all
    $f->{ce}{pings}{$MACK} = 0;
    started_at(4000);
    $r = $look->();
    ok(!$r->{ready}, 'ctrl-exec does not answer: not ready, whatever the settle time');
    like($r->{detail}, qr/cnh-001 does not answer ctrl-exec yet/, 'says so');
    delete $f->{ce}{pings}{$MACK};
    delete $f->{ce}{err}{'cnh-ips-status'};
    delete $f->{ce}{rc}{'cnh-ips-status'};

    # not a registered host: guest running plus settle
    DrainFixture::set_rec($f, 'zips', sub { delete $_[0]{vms}{'zips-vm'}{macs} });
    started_at(4000);
    DrainFixture::reset_calls($f);
    $f->{ce}{state}{'zips-vm'} = 'running';
    $r = $look->();
    ok($r->{ready}, 'a plain VM boot server: ready on guest running + settle');
    is($r->{signal}, 'settle', 'signal: settle');
    like($r->{detail}, qr/zips\/zips-vm is not a registered host, so its boot services cannot be asked/, 'says why');
    ok(!grep({ $_->{script} eq 'cnh-ips-status' } $f->{ce}->calls), 'and asks no node script');
    started_at(10);
    $r = $look->(wait => 100);
    ok($r->{ready} && $r->{waited} >= 80, 'a fresh plain VM waits out the settle time');

    # the cluster keys, validated like the neighbouring keys
    is_deeply([ HPS::Workload::BootServer::wait_seconds(undef) ], [ 600, undef ], 'default wait 600');
    is_deeply([ HPS::Workload::BootServer::wait_seconds('0') ], [ 0, undef ], '0 checks once');
    like((HPS::Workload::BootServer::wait_seconds('9999'))[1], qr/boot_server_wait_seconds='9999' is not an integer 0\.\.3600; using 600/, 'out of range: warned, default used');
    is((HPS::Workload::BootServer::wait_seconds('x'))[0], 600, 'not a number: default');
    is_deeply([ HPS::Workload::BootServer::settle_seconds(undef) ], [ 90, undef ], 'default settle 90');
    like((HPS::Workload::BootServer::settle_seconds('601'))[1], qr/boot_server_settle_seconds='601' is not an integer 0\.\.600; using 90/, 'settle out of range: warned');
    $f->{reg}->cluster_set('lab', 'boot_server_wait_seconds', '7');
    $f->{reg}->cluster_set('lab', 'boot_server_settle_seconds', '3');
    my ($w, $s) = HPS::Workload::BootServer::settings($wl);
    is("$w/$s", '7/3', 'read from the cluster keys');
}

#--- start: the same wait (HPS::Workload::BootServer::gate), the refusal naming the boot server
{
    my ($f, $wl) = fleet();
    my $n = 0;
    my $g = HPS::Workload::BootServer::gate($wl, 'anode', undef, probe => sub { $n++; return $n < 3 ? { ready => 0, signal => 'node script', detail => 'cnh-001: IPS not ready: http' } : { ready => 1, signal => 'node script', detail => 'cnh-001: IPS ready' } }, %clock, wait => 60, settle => 90, interval => 5);
    ok($g->{ok}, 'start: ready after two looks: go ahead');
    is(scalar(@{ $g->{results} }), 1, 'one boot server');
    is($n, 3, 'looked three times');
    $n = 0;
    $g = HPS::Workload::BootServer::gate($wl, 'anode', undef, probe => sub { $n++; return { ready => 0, signal => 'node script', detail => 'cnh-001: IPS not ready: http' } }, %clock, wait => 10, settle => 90, interval => 5);
    ok(!$g->{ok}, 'start: not ready within the bound: refused');
    like($g->{message}, qr/^start anode refused: the boot server zips\/zips-vm of VM anode-vm is not ready after 10 s \(cnh-001: IPS not ready: http\)/, 'naming the boot server');
    like($g->{message}, qr/--no-boot-wait/, 'and the way round');
    is($n, 3, 'looked at 0, 5 and 10 s');
    $g = HPS::Workload::BootServer::gate($wl, 'plain', undef, probe => sub { die 'must not look' }, %clock);
    ok($g->{ok}, 'a workload with no boot_server is not gated by it');
    # a boot server that is a VM of the same workload starts in the same run: not waited for
    my $d = dep_def('duo', 'duo/duo-b');
    my %b = %{ dep_def('duo')->{vms}[0] };
    $b{name} = 'duo-b';
    push @{ $d->{vms} }, \%b;
    StorageFixture::write_def($f, $d);
    $g = HPS::Workload::BootServer::gate($wl, 'duo', undef, probe => sub { die 'must not look' }, %clock);
    ok($g->{ok}, 'a boot server of the same workload, started in the same run: not waited for');
    $g = HPS::Workload::BootServer::gate($wl, 'duo', 'duo-vm', probe => sub { { ready => 0, signal => 'x', detail => 'y' } }, %clock, wait => 0);
    ok(!$g->{ok}, '--vm of the dependent alone: the same-workload boot server is looked at');
}

#--- set --boot-server
{
    my ($f, $wl) = fleet();
    sub stored { my ($n) = @_; return JSON::PP->new->decode(do { open(my $fh, '<', $f->{reg}->workload_dir('lab') . "/$n.json") or die "$n: $!"; local $/; <$fh> }) }
    sub set { my ($n, @a) = @_; return HPS::Workload::Net::set_net($wl, $n, @a) }
    sub refused { my ($re, $what, $n, @a) = @_; my $r = eval { set($n, @a); 1 }; ok(!$r && ref $@ && $@->message =~ $re, $what) or diag($r ? 'accepted' : (ref $@ ? $@->message : $@)) }
    DrainFixture::reset_calls($f);
    my $before = JSON::PP->new->canonical->encode(stored('anode'));
    my $rec = JSON::PP->new->canonical->encode(DrainFixture::rec($f, 'anode'));
    my $r = set('anode', boot_server => 'none');
    is(scalar @{ $r->{changes} }, 1, 'none removes it');
    ok(!exists stored('anode')->{vms}[0]{boot_server}, 'gone from the definition');
    $r = set('anode', boot_server => 'zips');
    is($r->{changes}[0]{field}, 'boot_server of VM anode-vm', 'on: one change naming the VM');
    is(stored('anode')->{vms}[0]{boot_server}, 'zips', 'stored as written');
    is(JSON::PP->new->canonical->encode(stored('anode')), $before, 'nothing else of the definition changed');
    is(JSON::PP->new->canonical->encode(DrainFixture::rec($f, 'anode')), $rec, 'the record does not carry it and is unchanged');
    like(join("\n", @{ $r->{notes} }), qr/boot_server takes effect at the next autostart of the host and the next hps-workload start/, 'note: when it takes effect');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    is(scalar @{ set('anode', boot_server => 'zips')->{changes} }, 0, 'the same value is no change');
    $r = set('anode', vm => 'anode-vm', boot_server => 'zips:zips-vm');
    is(stored('anode')->{vms}[0]{boot_server}, 'zips/zips-vm', 'workload:vm is stored as workload/vm (the operator API passes no "/")');
    set('anode', boot_server => 'zips/zips-vm');
    is(scalar @{ set('anode', boot_server => 'zips:zips-vm')->{changes} }, 0, 'and is the same value');
    ok(eval { $wl->load('anode'); 1 }, 'the definition validates afterwards');
    # dry run
    my $snap = JSON::PP->new->canonical->encode(stored('anode'));
    $r = set('anode', boot_server => 'none', dry_run => 1);
    is(scalar @{ $r->{changes} }, 1, 'dry run reports the change');
    is(JSON::PP->new->canonical->encode(stored('anode')), $snap, 'and writes nothing');
    like(HPS::Workload::Net::render_set($r), qr/^Dry run: set anode; nothing is changed\.\n  boot_server of VM anode-vm: "zips\/zips-vm" -> none$/m, 'text form');
    # refusals
    refused(qr/--boot-server is a workload name, workload\/vm, or none/, 'bad value', 'anode', boot_server => 'Bad Name');
    refused(qr/--boot-server is a workload name, workload\/vm, or none/, 'empty', 'anode', boot_server => '');
    refused(qr/--boot-server is a workload name, workload\/vm, or none/, 'three parts', 'anode', boot_server => 'a/b/c');
    refused(qr/boot_server is only for a VM with "boot": "network"/, 'a disk-boot VM', 'plain', boot_server => 'zips');
    refused(qr/boot_server must not name the VM itself/, 'itself', 'anode', boot_server => 'anode');
    refused(qr/boot_server must not name the VM itself/, 'itself, workload/vm', 'anode', boot_server => 'anode/anode-vm');
    refused(qr/has no VM 'nope'/, 'an unknown VM', 'anode', vm => 'nope', boot_server => 'zips');
    refused(qr/--vm needs --provides-network, --priority, --boot-server or --boot-nic/, '--vm alone', 'anode', vm => 'anode-vm', flavour => 'x');
    is(JSON::PP->new->canonical->encode(stored('anode')), $snap, 'refusals changed nothing');
}

done_testing;
