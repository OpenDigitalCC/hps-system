#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;

# A scripted BMC: statuses are consumed in order (the last one repeats); every
# call is recorded. after_force replaces the status list once a force-off is accepted.
package FakeBmc {
    sub new { my ($c, %o) = @_; return bless { status => $o{status} || ['off'], after_force => $o{after_force}, rc => $o{rc} || {}, calls => [], missing => $o{missing} }, $c }
    sub run {
        my ($s, $action, $host, @x) = @_;
        push @{ $s->{calls} }, join ' ', $action, $host, @x;
        return { rc => 127, stdout => '', stderr => '', missing => 1 } if $s->{missing};
        my $rc = $s->{rc}{$action} // 0;
        return { rc => $rc, stdout => '', stderr => '', missing => 0 } if $rc;
        if ($action eq 'status') {
            my $p = @{ $s->{status} } > 1 ? shift @{ $s->{status} } : $s->{status}[0];
            return { rc => 0, stdout => qq({"power":"$p"}\n), stderr => '', missing => 0 };
        }
        # an accepted force-off changes what the BMC reads next (after_force), as a real one does
        $s->{status} = [ @{ $s->{after_force} } ] if $action eq 'force-off' && $s->{after_force};
        return { rc => 0, stdout => '', stderr => '', missing => 0 };
    }
    sub calls { return @{ $_[0]{calls} } }
}

my $mac = $StorageFixture::MAC;
sub res { return JSON::PP::decode_json($_[0]{reg}->host_get($mac, "poweroff_last"))->{result} }

sub node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    # the host of these tests holds a pool, unless a test says it does not
    $f->{reg}->host_set($mac, 'storage_pool', 'lab') unless $o{nopool};
    my $bmc = $o{bmc} // FakeBmc->new;
    my $clock = 1_800_000_000;
    my @log;
    my $storage = $f->{mk}->();
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $storage, runner => $f->{ce},
        bmc => $bmc, logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $clock }, sleep => sub { $clock += $_[0] }, poll => 5);
    return ($n, $f, $bmc, \@log);
}

# --- clean path: storage down, node-poweroff, BMC says off
{
    my ($n, $f, $bmc, $log) = node(bmc => FakeBmc->new(status => [ 'on', 'on', 'off' ]));
    my $r = $n->power_off;
    is($r->{result}, 'off', 'clean path: off');
    is(join(',', $f->{ce}->scripts), 'node-poweroff', 'node-poweroff is called');
    is($f->{reg}->host_get($mac, 'storage_state'), 'down', 'storage down was run first (state recorded)');
    is(scalar(grep { /^force-off/ } $bmc->calls), 0, 'no force-off when the node goes off in time');
    is(scalar(grep { /^status sch-001 --json/ } $bmc->calls), 3, 'polled until off');
    is(res($f), 'off', 'outcome recorded');
    is($f->{reg}->host_get($mac, 'powered_off_at'), 1_800_000_000, 'powered_off_at is recorded (epoch of the verb)');
}

# --- without restart the node script is called with no arguments (nothing changes)
{
    my ($n, $f) = node(bmc => FakeBmc->new(status => ['off']));
    $n->power_off;
    is_deeply([ map { $_->{args} } $f->{ce}->calls ], [ [] ], 'power-off: node-poweroff gets no arguments');
}

# --- restart: the same orderly shutdown, node-poweroff --restart, no powered_off_at, no BMC, no wait
{
    my ($n, $f, $bmc, $log) = node(bmc => FakeBmc->new(status => ['on']));
    my $r = $n->power_off(restart => 1, force_after => 0);
    is($r->{result}, 'restart', 'restart: result restart');
    is($HPS::Node::CODE{ $r->{result} }, 0, 'restart: exit 0');
    is(join(',', $f->{ce}->scripts), 'node-poweroff', 'restart: the node script is called');
    is_deeply([ map { $_->{args} } $f->{ce}->calls ], [ ['--restart'] ], 'restart: with --restart');
    is($f->{reg}->host_get($mac, 'storage_state'), 'down', 'restart: storage down was run first');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'restart: the host is NOT marked powered off');
    is(scalar($bmc->calls), 0, 'restart: the BMC is neither read nor forced');
    is(res($f), 'restart', 'restart: outcome recorded as restart');
    like($r->{message}, qr/restart queued/, 'restart: says what happened');
}

# --- restart: the order and the refusals are those of power-off
{
    my ($n, $f) = node();
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/a', iqn => 'iqn.2026-11.hps.lab:a', initiator => 'iqn.2026-11.hps:x', portal => '192.0.2.5' } ]);
    $n->power_off(restart => 1);
    is(join(',', $f->{ce}->scripts), 'iscsi-unexport,node-poweroff', 'restart: storage down runs before the node script');
}
{
    my ($n, $f, $bmc) = node(ce => { rc => { 'iscsi-unexport' => 1 } });
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/a', iqn => 'iqn.2026-11.hps.lab:a', initiator => 'iqn.2026-11.hps:x', portal => '192.0.2.5' } ]);
    my $r = $n->power_off(restart => 1);
    is($r->{result}, 'failed', 'restart: storage down fails: failed');
    is(join(',', $f->{ce}->scripts), 'iscsi-unexport', 'restart: the node script is not called');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'restart: no mark after a storage failure');
}
{
    my ($n, $f) = node(ce => { rc => { 'node-poweroff' => 1 } });
    my $r = $n->power_off(restart => 1);
    is($r->{result}, 'failed', 'restart: node script failure: failed');
    like($r->{message}, qr/node-poweroff exited 1/, 'restart: says so');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'restart: no mark after a node failure');
    is(res($f), 'failed', 'restart: recorded as failed');
}

# --- a base host that holds no pool: storage down is skipped with one stated line, the power-off goes on
{
    my ($n, $f, $bmc, $log) = node(nopool => 1, bmc => FakeBmc->new(status => [ 'on', 'off' ]));
    my $r = $n->power_off;
    is($r->{result}, 'off', 'no pool: off');
    is(join(',', $f->{ce}->scripts), 'node-poweroff', 'no pool: only node-poweroff is called');
    ok(!$f->{reg}->host_exists($mac, 'storage_state'), 'no pool: no storage state is invented on the record');
    ok(!$f->{reg}->host_exists($mac, 'storage_last'), 'no pool: no storage operation is recorded');
    is(scalar(grep { /storage down skipped/ } @$log), 1, 'no pool: one line says storage down was skipped');
    like((grep { /storage down skipped/ } @$log)[0], qr/no storage pool recorded and none imported/, 'the line says why');
}

# --- no pool recorded but the registry says one is imported: storage down runs
{
    my ($n, $f) = node(nopool => 1);
    $f->{reg}->host_set($mac, 'storage_state', 'up');
    $n->power_off;
    is($f->{reg}->host_get($mac, 'storage_state'), 'down', 'storage_state up: storage down runs');
}

# --- no pool, no active cluster: the old path failed here ("No pool name and no active cluster"); the skip passes
{
    my ($n, $f) = node(nopool => 1);
    my $r = $n->power_off;
    is($r->{result}, 'off', 'no pool on a base host: off');
}

# --- a pool is recorded and its storage down fails: still refused, nothing powered off
{
    my ($n, $f, $bmc, $log) = node(ce => { rc => { 'iscsi-unexport' => 1 } });
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/a', iqn => 'iqn.2026-11.hps.lab:a', initiator => 'iqn.2026-11.hps:x', portal => '192.0.2.5' } ]);
    my $r = $n->power_off;
    is($r->{result}, 'failed', 'a pool is recorded and storage down fails: failed');
    ok(!(grep { /storage down skipped/ } @$log), 'no skip line when the host has a pool');
}

# --- order: storage down (iscsi-unexport) before node-poweroff
{
    my ($n, $f) = node();
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/a', iqn => 'iqn.2026-11.hps.lab:a', initiator => 'iqn.2026-11.hps:x', portal => '192.0.2.5' } ]);
    $n->power_off;
    is(join(',', $f->{ce}->scripts), 'iscsi-unexport,node-poweroff', 'storage down runs before the node script');
}

# --- storage down fails: nothing is powered off
{
    my ($n, $f, $bmc, $log) = node(ce => { rc => { 'iscsi-unexport' => 1 } });
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/a', iqn => 'iqn.2026-11.hps.lab:a', initiator => 'iqn.2026-11.hps:x', portal => '192.0.2.5' } ]);
    my $r = $n->power_off;
    is($r->{result}, 'failed', 'storage failure: failed');
    like($r->{message}, qr/storage down failed/, 'says which step');
    is(join(',', $f->{ce}->scripts), 'iscsi-unexport', 'node-poweroff not called');
    is(scalar($bmc->calls), 0, 'the BMC is not touched');
    is(res($f), 'failed', 'recorded as failed');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'storage failure: the node was not powered off, no flag');
}

# --- node-poweroff fails
{
    my ($n, $f, $bmc) = node(ce => { rc => { 'node-poweroff' => 1 } });
    my $r = $n->power_off;
    is($r->{result}, 'failed', 'node script failure: failed');
    like($r->{message}, qr/node-poweroff exited 1/, 'says so');
    is(scalar($bmc->calls), 0, 'no BMC call, no force');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'node script failure: the flag is removed again');
}

# --- force path: never reports off; force-off only after force_after
{
    my ($n, $f, $bmc, $log) = node(bmc => FakeBmc->new(status => ['on'], after_force => [ 'on', 'on', 'off' ]));
    my $r = $n->power_off(force_after => 20, settle => 60);
    is($r->{result}, 'forced', 'force path: forced');
    my @c = $bmc->calls;
    is((grep { /^force-off sch-001$/ } @c), 1, 'force-off sent once');
    my $fi = (grep { $c[$_] =~ /^force-off/ } 0 .. $#c)[0];
    my @status_before = grep { /^status/ } @c[ 0 .. $fi - 1 ];
    cmp_ok(scalar(@status_before), '>=', 4, 'it waited (polling at 5 s up to 20 s) before forcing');
    my @status_after = grep { /^status/ } @c[ $fi + 1 .. $#c ];
    is(scalar(@status_after), 3, 'after the accepted force-off the BMC is polled until it reads off (on, on, off)');
    is($r->{message}, 'not off after 20 s: forced off through the BMC, BMC reads off after 10 s (fault)', 'the message gives the seconds the BMC took');
    ok((grep { /^error .*FAULT .*forcing/ } @$log), 'the force is logged as a fault');
    ok((grep { /^error FAULT power-off sch-001: forced; BMC reads off after 10 s$/ } @$log), 'the settled state is logged');
    is(res($f), 'forced', 'recorded as forced');
    ok($f->{reg}->host_exists($mac, 'powered_off_at'), 'forced off: the flag stays');
    is(scalar(() = glob("$f->{base}/clusters/lab/issues/*.json")), 0, 'a settled force-off raises no issue');
}

# --- force-off accepted, the BMC never reads off within the settle limit: its own fault, issue raised
{
    my ($n, $f, $bmc, $log) = node(bmc => FakeBmc->new(status => ['on']));
    my $r = $n->power_off(force_after => 20, settle => 30);
    is($r->{result}, 'not-done', 'force never carried out: not-done');
    is($r->{message}, 'not off after 20 s: the BMC accepted the force-off but did not carry it out, it still reads on after 30 s (fault)', 'the message says the BMC did not carry it out');
    ok((grep { /^error FAULT power-off sch-001: the BMC accepted the force-off but did not carry it out: it still reads on after 30 s$/ } @$log), 'logged as a fault');
    my @c = $bmc->calls;
    my $fi = (grep { $c[$_] =~ /^force-off/ } 0 .. $#c)[0];
    my @status_after = grep { /^status/ } @c[ $fi + 1 .. $#c ];
    is(scalar(@status_after), 7, 'polled at 5 s over the 30 s settle limit (7 reads), not once');
    is(res($f), 'not-done', 'recorded as not-done');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'the host is still on: the powered-off flag is removed');
    my @issues = glob("$f->{base}/clusters/lab/issues/*.json");
    is(scalar(@issues), 1, 'an issue is raised');
    my $rec = JSON::PP::decode_json(do { open my $h, '<', $issues[0] or die; local $/; <$h> });
    is($rec->{key}, 'power-off-not-done:sch-001', 'issue key: kind and host');
    is($rec->{severity}, 'urgent', 'urgent');
    like($rec->{summary}, qr/still reads on after 30 s/, 'summary says what was seen');
    is($HPS::Node::CODE{'not-done'}, 8, 'its own exit code, 8');
}

# --- the settle limit is the cluster key bmc_power_settle_seconds (default 60)
{
    my ($n, $f, $bmc) = node(bmc => FakeBmc->new(status => ['on']));
    $f->{reg}->cluster_set('lab', 'bmc_power_settle_seconds', 15);
    my $r = $n->power_off(force_after => 5);
    like($r->{message}, qr/still reads on after 15 s/, 'the cluster key sets the limit');
    ($n, $f, $bmc) = node(bmc => FakeBmc->new(status => ['on']));
    $r = $n->power_off(force_after => 5);
    like($r->{message}, qr/still reads on after 60 s/, 'default 60 s');
}

# --- force-off fails
{
    my ($n, $f, $bmc) = node(bmc => FakeBmc->new(status => ['on'], rc => { 'force-off' => 4 }));
    my $r = $n->power_off(force_after => 5);
    is($r->{result}, 'failed', 'force-off failure: failed');
    like($r->{message}, qr/force-off failed/, 'says so');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'force-off failure: the flag is removed again');
}

# --- BMC unreachable at status: polled as unknown, then forced after the wait
{
    my ($n, $f, $bmc) = node(bmc => FakeBmc->new(rc => { status => 4 }));
    my $r = $n->power_off(force_after => 10, settle => 10);
    is($r->{result}, 'forced', 'unreachable BMC is not the no-BMC path: waits, then tries force-off');
    like($r->{message}, qr/could not be read afterwards \(not confirmed\)/, 'a BMC that cannot be read after the force is not claimed as not-done');
}

# --- no BMC: command missing, and exit 5
for my $case ([ 'command missing', FakeBmc->new(missing => 1) ], [ 'exit 5', FakeBmc->new(rc => { status => 5 }) ]) {
    my ($label, $bmc) = @$case;
    my ($n, $f, undef, $log) = node(bmc => $bmc);
    my $r = $n->power_off;
    is($r->{result}, 'no-bmc', "no BMC driver ($label): stops after the node script");
    like($r->{message}, qr/not confirmed/, 'reports that power state is not confirmed');
    is(join(',', $f->{ce}->scripts), 'node-poweroff', 'node script was still called');
    is(scalar(grep { /^force-off/ } $bmc->calls), 0, 'never forces without a driver');
    is(res($f), 'no-bmc', 'recorded');
}

# --- no BMC: the verb waits until the host is observably down (parent's VM state, else agent and address silent)
package PingCE {
    # the fake runner plus a scripted agent ping (1 answers, 0 silent; the last value repeats) and a call count
    sub new { my ($c, $ce, @seq) = @_; return bless { ce => $ce, seq => [ @seq ], pings => 0 }, $c }
    sub call { my $s = shift; return $s->{ce}->call(@_) }
    sub ping { my $s = shift; $s->{pings}++; return @{ $s->{seq} } > 1 ? shift @{ $s->{seq} } : $s->{seq}[0] }
}

my $PARENT = '525400000009';
sub vm_node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => { out => { 'host-vm-status' => $o{status} || [] } });
    my $ce = PingCE->new($f->{ce}, @{ $o{agent} || [1] });
    my @net = @{ $o{net} || [1] };
    $f->{reg}->host_set($mac, 'IP', '192.0.2.10') unless $o{noip};
    if ($o{parent}) {
        $f->{reg}->host_set($PARENT, 'TYPE', 'BSL');
        $f->{reg}->host_set($PARENT, 'host_vms', [ { name => 'vm1', registry_mac => $mac, nic_mac => $mac } ]);
        $f->{reg}->host_set($mac, 'bootstrap_host', $PARENT);
    }
    my $clock = 1_800_000_000;
    my (@log, @pinged);
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $ce,
        bmc => FakeBmc->new(missing => 1), logger => sub { push @log, "$_[0] $_[1]" },
        now => sub { $clock }, sleep => sub { $clock += $_[0] }, poll => 5,
        pinger => sub { push @pinged, $_[0]; return @net > 1 ? shift @net : $net[0] });
    return ($n, $f, $ce, \@log, \@pinged, sub { $clock - 1_800_000_000 });
}
sub hv { return "HOST-VM name=vm1 order=1 unit=active vm=$_[0] disks=1/1\nHOST-VM-STATUS vms=1 active=1\n" }

# parent says shut off: off, exit 0, the line names the parent; it waited for it
{
    my ($n, $f, $ce, $log, $pinged, $took) = vm_node(parent => 1, status => [ hv('running'), hv('running'), hv('shut_off') ]);
    my $r = $n->power_off;
    is($r->{result}, 'off', 'no BMC, parent reports shut off: off');
    is($r->{message}, 'node is off (its parent reports the VM shut off)', 'the line names the parent');
    is($HPS::Node::CODE{ $r->{result} }, 0, 'exit 0');
    is($took->(), 10, 'it waited at the 5 s poll until the parent said shut off (3 looks)');
    is(scalar(grep { $_ eq 'host-vm-status' } $f->{ce}->scripts), 3, 'the parent was asked at each look');
    is(scalar(@$pinged), 0, 'a parent that answers decides alone: no ping of the host');
    is($ce->{pings}, 0, 'no agent ping either');
    is(res($f), 'off', 'recorded as off');
    ok($f->{reg}->host_exists($mac, 'powered_off_at'), 'the powered-off flag stays');
}

# the parent keeps saying running while the host is silent: not inferred, 7 at the limit
{
    my ($n, $f, $ce, $log, $pinged, $took) = vm_node(parent => 1, status => [ (hv('running')) x 20 ], agent => [0], net => [0]);
    my $r = $n->power_off(force_after => 30);
    is($r->{result}, 'no-bmc', 'parent says running: not off at the limit');
    is($HPS::Node::CODE{ $r->{result} }, 7, 'exit 7');
    is($took->(), 30, 'the wait stopped at the limit');
    like($r->{message}, qr/not observed down within 30 s.*not confirmed/, 'the line says the wait ran out');
}

# no parent: agent and address silent at two looks in a row: inferred, exit 0, said to be inferred
{
    my ($n, $f, $ce, $log, $pinged, $took) = vm_node(agent => [ 1, 0, 0 ], net => [ 1, 0, 0 ]);
    my $r = $n->power_off;
    is($r->{result}, 'inferred', 'no BMC, no parent, agent and ping gone: inferred');
    is($r->{message}, 'node no longer answers; no BMC, so off is inferred, not confirmed', 'the line says inferred, not confirmed');
    is($HPS::Node::CODE{ $r->{result} }, 0, 'exit 0');
    is($took->(), 10, 'two silent looks after one answered look');
    is($pinged->[0], '192.0.2.10', 'the address of the record is pinged');
    is(res($f), 'inferred', 'recorded as inferred');
}

# one silent look is not enough: the count restarts when the host answers again
{
    my ($n, $f, $ce, $log, $pinged, $took) = vm_node(agent => [ 0, 1, 0, 0 ], net => [ 0, 0, 0, 0 ]);
    my $r = $n->power_off;
    is($r->{result}, 'inferred', 'silent, answering, silent, silent: inferred');
    is($took->(), 15, 'the answered look reset the count (4 looks)');
}

# the agent is gone but the address still answers: shutting down, waited for until the limit
{
    my ($n, $f, $ce, $log, $pinged, $took) = vm_node(agent => [0], net => [1]);
    my $r = $n->power_off(force_after => 20);
    is($r->{result}, 'no-bmc', 'agent silent, address answering: not off at the limit');
    is($took->(), 20, 'bounded by the limit');
}

# no address on the record and no parent: nothing to infer from, 7 at the limit (never forced)
{
    my ($n, $f, $ce, $log, $pinged) = vm_node(agent => [0], noip => 1);
    my $r = $n->power_off(force_after => 10);
    is($r->{result}, 'no-bmc', 'no address recorded: cannot infer');
    is(scalar(@$pinged), 0, 'no ping without an address');
}

# a parent that cannot be asked falls back to the agent and the address
{
    my ($n, $f) = vm_node(parent => 1, agent => [0], net => [0]);
    $f->{ce}{rc}{'host-vm-status'} = 1;
    my $r = $n->power_off;
    is($r->{result}, 'inferred', 'parent unreadable: inferred from the agent and the address');
}

is_deeply({ %HPS::Node::CODE }, { off => 0, inferred => 0, restart => 0, failed => 1, forced => 6, "no-bmc" => 7, "not-done" => 8 }, "exit codes: a confirmed or inferred off is 0; no-bmc (wait ran out) is its own code");

# --- the real BMC command wrapper: missing command, and a shim
{
    my $tmp = tempdir(CLEANUP => 1);
    my $b = HPS::Node::Bmc->new(cmd => "$tmp/nope");
    my $r = $b->run('status', 'h', '--json');
    ok($r->{missing}, 'a command that does not exist is reported missing');
    open(my $s, '>', "$tmp/bmc") or die;
    print {$s} qq(#!/bin/sh\necho "\$*" >> "$tmp/log"\necho '{"power":"off"}'\nexit 0\n);
    close $s;
    chmod 0755, "$tmp/bmc";
    $r = HPS::Node::Bmc->new(cmd => "$tmp/bmc")->run('status', 'h', '--json');
    is($r->{rc}, 0, 'shim runs');
    like($r->{stdout}, qr/"power":"off"/, 'stdout captured');
}

# --- the CLI end to end: hps-run shim, hps-bmc shim (HPS_BMC_CMD)
{
    my $fx  = StorageFixture::setup();
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    open(my $s, '>', "$tmp/bmc") or die;
    print {$s} <<'BMC';
#!/usr/bin/env bash
echo "$*" >> "$SHIM_DIR/bmc"
case "$1" in
  status) [[ "${FAKE_BMC_RC:-0}" -eq 0 ]] || exit "$FAKE_BMC_RC"; echo "{\"power\":\"${FAKE_POWER:-off}\"}" ;;
esac
exit 0
BMC
    close $s;
    chmod 0755, "$tmp/bmc";
    $fx->{reg}->cluster_set('lab', 'bmc_power_settle_seconds', 0);    # a CLI run has a real clock: no settle polling
    local $ENV{HPS_CONFIG_BASE}     = $fx->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$fx->{base}/system.db";
    local $ENV{HPS_RUN_CMD}         = "$tmp/hps-run";
    local $ENV{HPS_BMC_CMD}         = "$tmp/bmc";
    local $ENV{HPS_NODE_NO_SYSLOG}  = 1;
    local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
    local $ENV{HPS_NODE_POLL}       = 0;
    local $ENV{SHIM_DIR}            = $tmp;
    my $run = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @_);
        my $out = qx(@cmd 2>&1);
        return ($? >> 8, $out);
    };
    my ($rc, $out) = $run->();
    is($rc, 2, 'cli: no arguments: usage');
    ($rc, $out) = $run->('reboot', 'sch-001');
    is($rc, 2, 'cli: unknown operation: usage');
    ($rc, $out) = $run->('power-off', 'sch-001', '--force-after', '-3');
    is($rc, 2, 'cli: negative --force-after: usage');
    ($rc, $out) = $run->('power-off', 'no-such-host');
    is($rc, 4, 'cli: unknown host: not found');
    ($rc, $out) = $run->('power-off', 'sch-001');
    is($rc, 0, 'cli: power-off, BMC reports off: 0');
    like($out, qr/node is off/, 'cli: says off');
    open(my $a, '<', "$tmp/args") or die;
    my @args = <$a>;
    like(join('', @args), qr/node-poweroff/, 'cli: node-poweroff went through hps-run');
    local $ENV{FAKE_POWER} = 'on';
    ($rc, $out) = $run->('power-off', 'sch-001', '--force-after', '0');
    is($rc, 8, 'cli: force-off accepted but the BMC never reads off: exit 8');
    like($out, qr/did not carry it out/, 'cli: says the BMC did not carry it out');
    like($out, qr/FAULT/, 'cli: fault is logged');
    open(my $b, '<', "$tmp/bmc") or die;
    like(join('', <$b>), qr/^force-off sch-001$/m, 'cli: force-off sent to the BMC command');
    local $ENV{HPS_BMC_CMD} = "$tmp/no-such-bmc";
    ($rc, $out) = $run->('power-off', 'sch-001', '--force-after', '0');
    is($rc, 7, 'cli: no BMC driver and the host still answers at the limit: 7, requested and not confirmed (never 0)');
    like($out, qr/not confirmed/, 'cli: says power state not confirmed');
    local $ENV{FAKE_NODE_EXIT} = 1;
    ($rc, $out) = $run->('power-off', 'sch-001');
    is($rc, 1, 'cli: node script fails: 1');
    delete $ENV{FAKE_NODE_EXIT};
    ($rc, $out) = $run->('power-off', 'sch-001', '--bogus');
    is($rc, 2, 'cli: an unknown option is a usage error');
    unlink "$tmp/args";
    local $ENV{FAKE_POWER} = 'on';    # a restart does not wait for the BMC to read off
    ($rc, $out) = $run->('power-off', 'sch-001', '--restart');
    is($rc, 0, 'cli: power-off --restart: 0 at once, the host still reads on');
    like($out, qr/restart queued/, 'cli: says the restart is queued');
    open(my $r, '<', "$tmp/args") or die;
    like(join('', <$r>), qr/node-poweroff --restart/, 'cli: --restart reached the node script');
    ($rc, $out) = $run->('power-off', '--restart', 'sch-001', '--force-after', '5');
    is($rc, 0, 'cli: --restart with --force-after is accepted, in any order');
}

# --- default BMC command: the hps-bmc beside the tool, PATH only as fallback
{
    local $ENV{HPS_BMC_CMD};
    delete $ENV{HPS_BMC_CMD};
    local $FindBin::RealBin = "$Bin/../bin";
    like(HPS::Node::Bmc->new->{cmd}, qr{/bin/hps-bmc$}, 'default BMC command is bin/hps-bmc beside the tool');
    my $none = tempdir(CLEANUP => 1);
    local $FindBin::RealBin = $none;
    is(HPS::Node::Bmc->new->{cmd}, 'hps-bmc', 'no hps-bmc beside the tool: hps-bmc on PATH');
}

done_testing;
