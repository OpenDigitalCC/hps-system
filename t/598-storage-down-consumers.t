#!/usr/bin/env perl
# hps-storage <host> down: the check of the running consumers before anything is unexported
# (HPS::Storage consumer_findings, HPS::Storage::Consumers), and power-off stopping on its refusal.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;

{
    package PingCE;
    our @ISA = ('FakeCE');
    sub ping { return $_[0]{silent}{ $_[1] } ? 0 : 1 }
}
{
    package NoBmc;
    sub new { return bless { calls => [] }, shift }
    sub run { my ($s, @a) = @_; push @{ $s->{calls} }, join ' ', @a; return { rc => 0, stdout => '', stderr => '', missing => 0 } }
}

my $mac   = $StorageFixture::MAC;    # sch-001, the host that goes down
my $mac2  = '525400000002';          # sch-002, the other storage host
my $mac3  = '525400000003';          # tch-001, the compute host
my $IQN_A = 'iqn.2026-11.example.lab:t0';
my $IQN_B = 'iqn.2026-11.example.lab:t1';
my $SPEC_A = "iscsi:192.0.2.10:$IQN_A";
my $SPEC_B = "iscsi:192.0.2.11:$IQN_B";

sub mirror_out {
    my ($state_b, $state_a, $mirror) = @_;
    return "LEG $SPEC_A kind=remote dev=/dev/sdb write_mostly=false\nLEG $SPEC_B kind=remote dev=/dev/sdc write_mostly=false\n"
        . "ARRAY $mirror array_state=clean\n"
        . "LEGSTATE $SPEC_A session=logged-in device=running member=" . ($state_a // 'in-sync') . "\n"
        . "LEGSTATE $SPEC_B session=logged-in device=running member=" . ($state_b // 'in-sync') . "\n"
        . "MIRROR $mirror clean\n";
}

# world(%o): sch-001 exports $IQN_A; guest app1 of workload app runs on tch-001 and has a leg on sch-001 and one on sch-002.
#   vm_state: recorded state; single: the disk has the one leg on sch-001; other: member state of the leg on sch-002;
#   here: member state of the leg on sch-001; ce: FakeCE overrides; nocompute: tch-001 is not in the registry
sub world {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    bless $f->{ce}, 'PingCE';
    my $reg = $f->{reg};
    $reg->host_set($mac2, 'HOSTNAME', 'sch-002');
    $reg->host_set($mac2, 'TYPE', 'SCH');
    unless ($o{nocompute}) {
        $reg->host_set($mac3, 'HOSTNAME', 'tch-001');
        $reg->host_set($mac3, 'TYPE', 'TCH');
    }
    $reg->host_set($mac, 'storage_pool', 'lab');
    $reg->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/vm/app-app1-root', iqn => $IQN_A,
        initiator => 'iqn.2026-11.example.lab:ips', portal => '192.0.2.10' } ]);
    my @remote = ({ host => 'sch-001', iqn => $IQN_A, portal => '192.0.2.10', mirror => 'app1-root' });
    push @remote, { host => 'sch-002', iqn => $IQN_B, portal => '192.0.2.11', mirror => 'app1-root' } unless $o{single};
    $reg->cluster_set('lab', 'workload_app', { state => 'running', vms => { app1 => {
        host => 'tch-001', state => $o{vm_state} // 'running',
        disks => { root => { md => '/dev/md/app1-root', legs => [ $o{single} ? ($SPEC_A) : ($SPEC_A, $SPEC_B) ], remote => \@remote } } } } });
    $f->{ce}{out}{'vm-status'} //= "VM app1 running\n";
    $f->{ce}{out}{'mirror-status'} //= mirror_out($o{other}, $o{here}, 'app1-root');
    $f->{st} = $f->{mk}->();
    return $f;
}

sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }
sub calls_of { my ($f) = @_; return join ',', $f->{ce}->scripts }
sub unchanged { my ($f) = @_; return !$f->{reg}->host_exists($mac, 'storage_state') && !grep({ $_ eq 'iscsi-unexport' } $f->{ce}->scripts) }

# --- no consumers: as today
{
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($mac, 'storage_exports', [ { zvol => 'lab/enc/t0', iqn => $IQN_A, initiator => 'iqn.2026-11.example.lab:ips', portal => '192.0.2.10' } ]);
    $f->{st} = $f->{mk}->();
    my $r = $f->{st}->run('down');
    is(calls_of($f), 'iscsi-unexport', 'no consumers: the unexport runs, nothing else is asked');
    is_deeply($r->{consumers}{degraded}, [], 'no degraded line');
    is($f->{reg}->host_get($mac, 'storage_state'), 'down', 'state recorded');
}

# --- a host with no exports is not looked at, whatever the records say
{
    my $f = world(single => 1);
    $f->{reg}->host_unset($mac, 'storage_exports');
    $f->{st}->run('down');
    is(calls_of($f), '', 'no exports: no node call at all');
}

# --- a consumer that keeps an in-sync leg elsewhere: goes on, one degraded line
{
    my $f = world();
    my $r = $f->{st}->run('down');
    is(calls_of($f), 'vm-status,mirror-status,iscsi-unexport', 'only the guest with a leg here is asked; then the unexport');
    is_deeply($r->{consumers}{degraded}, ['app1 on tch-001: root runs on its leg on sch-002 until sch-001 is back'], 'the degraded line');
    is($f->{reg}->host_get($mac, 'storage_state'), 'down', 'down went through');
    my @c = $f->{ce}->calls;
    is_deeply($c[0]{args}, ['app1'], 'vm-status asks for the guest');
    is($c[0]{mac}, $mac3, 'on its compute host');
    is_deeply($c[1]{args}, ['app1-root'], 'mirror-status asks for the mirror');
}

# --- the other leg is failed: refused, nothing run
for my $bad (qw(faulty rebuilding:40% not-a-member)) {
    my $f = world(other => $bad);
    my $e = err_of(sub { $f->{st}->run('down') });
    is($e->kind, 'refused', "other leg $bad: refused (exit 3 in the CLI)");
    like($e->message, qr/app1 on tch-001: disk root would lose its last in-sync leg: the leg on sch-002 is not in sync/, "other leg $bad: names guest, compute host, disk");
    like($e->message, qr/Stop the guest or its compute host first, or bring the other leg back/, 'says what to do');
    ok(unchanged($f), "other leg $bad: nothing was unexported or recorded");
}

# --- the other storage host is down in the registry, or silent
{
    my $f = world();
    $f->{reg}->host_set($mac2, 'storage_state', 'down');
    my $e = err_of(sub { $f->{st}->run('down') });
    is($e->kind, 'refused', 'the other storage host is down: refused');
    like($e->message, qr/its storage host sch-002 is down/, 'says so');
    ok(unchanged($f), 'nothing changed');
    my $g = world();
    $g->{ce}{silent}{$mac2} = 1;
    my $e2 = err_of(sub { $g->{st}->run('down') });
    like($e2->message, qr/its storage host sch-002 does not answer/, 'a silent other storage host is named');
    ok(unchanged($g), 'nothing changed');
}

# --- a single-leg disk
{
    my $f = world(single => 1);
    my $e = err_of(sub { $f->{st}->run('down') });
    is($e->kind, 'refused', 'single-leg disk: refused');
    like($e->message, qr/app1 on tch-001: disk root has its one leg on sch-001/, 'names it');
    is(calls_of($f), 'vm-status', 'no mirror-status for a disk without a mirror');
    ok(unchanged($f), 'nothing changed');
}

# --- the state cannot be read
{
    my $f = world(ce => { rc => { 'vm-status' => [1] } });
    my $e = err_of(sub { $f->{st}->run('down') });
    is($e->kind, 'refused', 'vm-status fails: refused');
    like($e->message, qr/app1 on tch-001: vm-status exited 1 .*the state of the guest is unknown/, 'says which read failed');
    ok(unchanged($f), 'nothing changed');
    my $g = world(ce => { rc => { 'mirror-status' => [1] } });
    my $e2 = err_of(sub { $g->{st}->run('down') });
    like($e2->message, qr/app1 on tch-001: mirror-status app1-root exited 1 .*the state of disk root is unknown/, 'mirror-status fails: named');
    ok(unchanged($g), 'nothing changed');
    my $h = world();
    $h->{ce}{silent}{$mac3} = 1;
    my $e3 = err_of(sub { $h->{st}->run('down') });
    like($e3->message, qr/app1 on tch-001: its compute host does not answer/, 'a silent compute host is named');
    is(calls_of($h), '', 'no call to a silent compute host');
    my $i = world(nocompute => 1);
    like(err_of(sub { $i->{st}->run('down') })->message, qr/its compute host is not in the registry/, 'a compute host that is not in the registry is named');
}

# --- a compute host that HPS powered off cleanly runs no guests; stale marks never replace asking a host that answers
{
    my $at = 1_800_000_000;
    my $off = sub { my ($f, $result) = @_; $f->{reg}->host_set($mac3, 'powered_off_at', $at); $f->{reg}->host_set($mac3, 'poweroff_last', { result => $result, at => $at, detail => 'x' }) };
    for my $res (qw(off inferred forced)) {
        my $f = world(single => 1);
        $f->{ce}{silent}{$mac3} = 1;
        $off->($f, $res);
        my $r = $f->{st}->run('down');
        is(calls_of($f), 'iscsi-unexport', "powered-off compute host ($res), silent: nobody asked, down proceeds");
        is_deeply($r->{consumers}{notes}, ['app1 on tch-001: not asked, tch-001 was powered off at 2027-01-15 08:00:00 UTC'], "the line says so ($res)");
    }
    my $g = world(single => 1);
    $g->{ce}{silent}{$mac3} = 1;
    like(err_of(sub { $g->{st}->run('down') })->message, qr/its compute host does not answer/, 'silent without marks: refused');
    my $h = world(single => 1);
    $h->{ce}{silent}{$mac3} = 1;
    $h->{reg}->host_set($mac3, 'powered_off_at', $at);
    like(err_of(sub { $h->{st}->run('down') })->message, qr/its compute host does not answer/, 'powered_off_at alone: refused');
    my $k = world(single => 1);
    $k->{ce}{silent}{$mac3} = 1;
    $off->($k, 'failed');
    like(err_of(sub { $k->{st}->run('down') })->message, qr/its compute host does not answer/, 'a failed power-off: refused');
    my $s = world(single => 1);
    $off->($s, 'off');
    my $e = err_of(sub { $s->{st}->run('down') });
    like($e->message, qr/app1 on tch-001: disk root has its one leg on sch-001/, 'stale marks, host answers: asked, and refused for its last leg');
    ok(unchanged($s), 'nothing changed');
}

# --- stopped guests are not consumers
for my $st (qw(stopped suspended defined)) {
    my $f = world(vm_state => $st, single => 1);
    $f->{st}->run('down');
    is(calls_of($f), 'iscsi-unexport', "a guest recorded $st with a leg here is not a consumer: no node call");
}
{
    my $f = world(single => 1, ce => { out => { 'vm-status' => "VM app1 shut off\n" } });
    $f->{st}->run('down');
    is(calls_of($f), 'vm-status,iscsi-unexport', 'a guest the node says is shut off is not a consumer');
}

# --- --no-consumer-check
{
    my $f = world(single => 1);
    my $r = $f->{st}->run('down', no_consumer_check => 1);
    is(calls_of($f), 'iscsi-unexport', 'the override asks nobody and goes on');
    ok($r->{consumers}{bypassed}, 'the result says the check was skipped');
    my @ev = grep { /HPS-EVENT pri=notice kind=storage subject=sch-001 state=down .*--no-consumer-check/ } @{ $f->{log} };
    is(scalar @ev, 1, 'the event line records it');
    is($f->{reg}->host_get_json($mac, 'storage_last')->{consumer_check}, 'skipped (--no-consumer-check)', 'storage_last records it');
}

# --- dry run: findings and the refusal, nothing changed
{
    my $f = world(other => 'faulty');
    my $r = $f->{st}->run('down', dry_run => 1);
    ok($r->{dry_run} && @{ $r->{consumers}{refusals} } == 1, 'the dry run carries the refusal');
    ok(unchanged($f), 'the dry run unexported nothing');
    my $g = world();
    my $r2 = $g->{st}->run('down', dry_run => 1);
    is(scalar @{ $r2->{consumers}{degraded} }, 1, 'the dry run carries the degraded line');
    ok(unchanged($g), 'nothing changed');
}

# --- power-off of a storage host stops on the refusal, before node-poweroff
{
    my $f = world(other => 'faulty');
    my $bmc = NoBmc->new;
    my @log;
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{st}, runner => $f->{ce},
        bmc => $bmc, logger => sub { push @log, "$_[0] $_[1]" }, now => sub { 1_800_000_000 }, sleep => sub { }, poll => 5);
    my $r = $n->power_off;
    is($r->{result}, 'failed', 'power-off: failed');
    is($r->{code}, 3, 'with the exit code of the storage verb');
    like($r->{message}, qr/\Adown refused for sch-001: .*app1 on tch-001: disk root would lose its last in-sync leg/s, "with the storage verb's message");
    ok(!grep({ $_ eq 'node-poweroff' || $_ eq 'iscsi-unexport' } $f->{ce}->scripts), 'node-poweroff and the unexport were not called');
    is(scalar @{ $bmc->{calls} }, 0, 'the BMC is not touched');
    ok(!$f->{reg}->host_exists($mac, 'powered_off_at'), 'the node was not flagged');
}

done_testing;
