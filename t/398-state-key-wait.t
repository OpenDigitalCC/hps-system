#!/usr/bin/env perl
# A new key is copied before it is used (docs/STATE.md, "A new key is copied before it is used"):
# HPS::Keysafe waits, through HPS::State::KeyWait, until every target holds a generation that has a new key file
# or a new stored secret, or refuses and names the target. Confirmed, refused, no targets, inside a job, a retry
# after a refusal, and the pool-create node call that is never made on an unconfirmed key.
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Keysafe;
use HPS::Jobs;
use HPS::State;
use HPS::State::KeyWait;
use HPS::Generation;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
delete $ENV{HPS_RUNNER_JOB};
delete $ENV{HPS_STATE_KEY_WAIT};

my $MAC = $StorageFixture::MAC;
my ($A, $B) = ('525400000011', '525400000012');
my $NOW = 1_800_000_000;

sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }
sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }

# A world: the storage fixture (host sch-001, keysafe, fake node-call runner), a job queue, and a way to
# stand in for the runner and the targets.
sub world {
    my (%o) = @_;
    my $f = StorageFixture::setup();
    my $reg = $f->{reg};
    my $base = $f->{base};
    unless ($o{no_targets}) {
        for my $m ([ $A, 'bsl-a' ], [ $B, 'bsl-b' ]) {
            $reg->host_set($m->[0], TYPE => 'BSL');
            $reg->host_set($m->[0], HOSTNAME => $m->[1]);
            $reg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
        }
    }
    my $jobs = HPS::Jobs->new(dir => "$base/clusters/lab/jobs", now => sub { $NOW });
    $jobs->ensure_dirs;
    $f->{jobs} = $jobs;
    $f->{sleeps} = 0;
    $f->{on_sleep} = sub { };
    $f->{opts} = { jobs => $jobs, now => sub { $NOW }, timeout => 30,
        sleep => sub { $f->{sleeps}++; $NOW += 1; $f->{on_sleep}->($f->{sleeps}) } };
    $f->{ks2} = sub { my (%x) = @_; return HPS::Keysafe->new(registry => $reg, state_sync_opts => { %{ $f->{opts} }, %{ $x{opts} // {} } }, %{ $x{ks} // {} }) };
    $f->{gen} = sub { HPS::Generation::current($base) };
    $f->{confirm} = sub {
        my (@macs) = @_;
        for my $mac (@macs) { HPS::State::record_put($reg, $mac, { generation => $f->{gen}->(), content_sha256 => 'a' x 64, confirmed_at => $NOW }) }
    };
    $f->{njobs} = sub { scalar(@{ [ glob("$base/clusters/lab/jobs/{new,run,done,failed}/*.json") ] }) };
    $f->{kfile} = "$base/clusters/lab/keysafe/$MAC/enc.key";
    return $f;
}

# --- no targets: nothing is waited for ---------------------------------------------------------------
{
    my $f = world(no_targets => 1);
    my $ks = $f->{ks2}->();
    my $g0 = $f->{gen}->();
    my $key = $ks->get_or_create_key($MAC, 'enc');
    is(length $key, 32, 'no target: the key is made');
    is($f->{sleeps}, 0, '... no wait');
    is($f->{njobs}->(), 0, '... no job is queued');
    ok(!-e "$f->{kfile}.pending", '... no marker');
    is(scalar(@{ $f->{log} }), 0, '... nothing is logged');
    is($f->{gen}->(), $g0 + 1, '... the counter moved once, as before');
    $ks->cluster_secret('opensvc-cluster', 16);
    $ks->put_secret('cred-a', 'pw');
    is($f->{sleeps} + $f->{njobs}->(), 0, 'a cluster secret and a stored secret wait for nothing either');
    # A host that is paired but not BSL, or BSL but not paired, is no target.
    $f->{reg}->host_set($A, TYPE => 'BSL');
    $f->{reg}->host_set($A, HOSTNAME => 'bsl-a');
    $f->{reg}->host_set($B, TYPE => 'SCH');
    $f->{reg}->host_set($B, ctrl_exec_paired_at => 1799999000);
    $ks->get_or_create_key($MAC, 'other');
    is($f->{sleeps} + $f->{njobs}->(), 0, 'an unpaired BSL host and a paired SCH host are not targets');
}

# --- confirmed ------------------------------------------------------------------------------------------------
{
    my $f = world();
    my $g_at_return;
    $f->{on_sleep} = sub { $f->{confirm}->($A, $B) if $_[0] == 2 };
    my $ks = $f->{ks2}->();
    my $g0 = $f->{gen}->();
    my $key = $ks->get_or_create_key($MAC, 'enc');
    is(length $key, 32, 'the targets confirm: the key is returned');
    cmp_ok($f->{sleeps}, '>=', 2, '... after it waited');
    is($f->{njobs}->(), 1, '... one state-push job was queued');
    my ($q) = $f->{jobs}->queued('state-push');
    ok($q, '... of the kind state-push');
    ok(!-e "$f->{kfile}.pending", '... the marker is gone');
    ok(-f $f->{kfile}, '... the key file is there');
    for my $mac ($A, $B) {
        cmp_ok(HPS::State::record_get($f->{reg}, $mac)->{generation}, '>=', $g0 + 1, "$mac holds a generation that has the key");
    }
    is($ks->get_or_create_key($MAC, 'enc'), $key, 'a second call returns the same key without a wait');
    my $s = $f->{sleeps};
    $ks->get_or_create_key($MAC, 'enc');
    is($f->{sleeps}, $s, '... and without sleeping');
}

# --- a stored secret and a cluster secret wait too; replacing and deleting do not ---------------------------------
{
    my $f = world();
    my $calls = 0;
    my $ks = HPS::Keysafe->new(registry => $f->{reg}, state_sync => sub { $calls++; return });
    $ks->put_secret('cred-a', 'pw');
    is($calls, 1, 'put_secret of a new secret waits');
    $ks->put_secret('cred-a', 'pw2');
    is($calls, 1, '... replacing it does not');
    $ks->cluster_secret('opensvc-cluster', 16);
    is($calls, 2, 'cluster_secret creating waits');
    $ks->cluster_secret('opensvc-cluster', 16);
    is($calls, 2, '... reading it does not');
    $ks->get_or_create_key($MAC, 'enc');
    is($calls, 3, 'a new key waits');
    $ks->delete_key($MAC, 'enc');
    $ks->delete_secret('cred-a');
    is($calls, 3, 'deleting does not');
    my ($seen_gen, $seen_marker);
    my $ks2 = HPS::Keysafe->new(registry => $f->{reg}, state_sync => sub { (undef, $seen_gen, $seen_marker) = @_; return });
    $ks2->get_or_create_key($MAC, 'again');
    is($seen_gen, $f->{gen}->(), 'the hook is given the generation read after the bump');
    like($seen_marker, qr{/525400000001/again\.key\.pending\z}, '... and the marker path');
    is(slurp("$f->{base}/clusters/lab/keysafe/$MAC/again.key") ne '' ? 1 : 0, 1, 'the key is there');
}

# --- joining a queued job; a running job is not joined ---------------------------------------------------------------
{
    my $f = world();
    my $pre = $f->{jobs}->submit('state-push');
    $f->{on_sleep} = sub { $f->{confirm}->($A, $B) };
    $f->{ks2}->()->get_or_create_key($MAC, 'enc');
    is($f->{njobs}->(), 1, 'a state-push job already queued is joined: no second one');

    my $g = world();
    my ($name) = do { $g->{jobs}->submit('state-push'); $g->{jobs}->queued('state-push') };
    my ($job) = $g->{jobs}->claim($name);    # the runner has taken it: it may have packed before the key
    $g->{on_sleep} = sub { $g->{confirm}->($A, $B) };
    $g->{ks2}->()->get_or_create_key($MAC, 'enc');
    is(scalar($g->{jobs}->queued('state-push')), 1, 'a job that is only running is not joined: a new one is queued');
}

# --- refused: a target never confirms -------------------------------------------------------------------------------------
{
    my $f = world();
    $f->{on_sleep} = sub { $f->{confirm}->($A) };    # bsl-b never does
    my $ks = $f->{ks2}->();
    my $g0 = $f->{gen}->();
    my $e = err_of(sub { $ks->get_or_create_key($MAC, 'enc') });
    ok(ref $e && $e->isa('HPS::Keysafe::Error'), 'a target that never confirms: the creation is refused');
    is($e->kind, 'refused', '... kind refused');
    like($e->message, qr/target bsl-b/, '... naming the target');
    unlike($e->message, qr/bsl-a/, '... and only the one');
    like($e->message, qr/created and is in the keysafe, but it was not confirmed on target bsl-b within 30 s/, '... saying the key exists and was not confirmed');
    like($e->message, qr/holds generation 0, generation \d+ has the key/, '... and the two generations');
    is($f->{sleeps}, 30, '... after waiting the limit');
    ok(-f $f->{kfile}, 'the key is left in the keysafe');
    ok($f->{ks}->has_key($MAC, 'enc'), '... and has_key says so');
    ok(-f "$f->{kfile}.pending", '... with its marker');
    like(slurp("$f->{kfile}.pending"), qr/\A\d+\n\z/, '... that holds a generation');
    unlike($e->message, qr/[0-9a-f]{32}/, 'the message carries no key bytes');
    my $key_before = slurp($f->{kfile});

    # Asking again does not turn a refused creation into a use.
    my $s = $f->{sleeps};
    my $e2 = err_of(sub { $ks->get_or_create_key($MAC, 'enc') });
    ok($e2 && $e2->kind eq 'refused', 'asking again while bsl-b is still behind: refused again');
    like($e2->message, qr/target bsl-b/, '... naming it');
    is(slurp($f->{kfile}), $key_before, '... the key is the same');
    # bsl-b confirms: the next call gives the key out and drops the marker.
    $f->{on_sleep} = sub { $f->{confirm}->($A, $B) };
    my $k = $ks->get_or_create_key($MAC, 'enc');
    is($k, $key_before, 'once bsl-b confirms, the same key is given out');
    ok(!-e "$f->{kfile}.pending", '... and the marker is gone');
    my $sl = $f->{sleeps};
    $ks->get_or_create_key($MAC, 'enc');
    is($f->{sleeps}, $sl, '... and the next call does not wait');
}

# --- the pool is never created on a key that one disk host holds -------------------------------------------------------------
{
    my $f = world();
    $f->{on_sleep} = sub { $f->{confirm}->($A) };
    my $ks = $f->{ks2}->();
    my $st = $f->{mk}->(keysafe => $ks);
    my $e = err_of(sub { $st->run('create', pool => 'lab', disks => [ 'ata-SSD1', 'ata-SSD2' ]) });
    ok($e && $e->kind eq 'refused', 'hps-storage create with a target that never confirms is refused');
    like($e->message, qr/target bsl-b/, '... naming the target');
    is_deeply([ $f->{ce}->scripts ], [], 'the pool-create node call was never made (no node call at all)');
    ok(!$f->{reg}->host_exists($MAC, 'storage_pool'), '... and nothing was recorded');
    $e = err_of(sub { $st->run('create', pool => 'lab', disks => [ 'ata-SSD1', 'ata-SSD2' ]) });
    ok($e && $e->kind eq 'refused', 'asking again: refused again');
    is_deeply([ $f->{ce}->scripts ], [], '... and still no node call');
    $f->{on_sleep} = sub { $f->{confirm}->($A, $B) };
    $st->run('create', pool => 'lab', disks => [ 'ata-SSD1', 'ata-SSD2' ]);
    is(scalar(grep { $_ eq 'storage-pool-create' } $f->{ce}->scripts), 1, 'with both targets confirming, the pool is created, once');
}

# --- inside the job runner: the push is made in this process ------------------------------------------------------------------
{
    my $f = world();
    my $pushes = 0;
    my $push = sub { $pushes++; $f->{confirm}->($A, $B); return { ok => 1 } };
    my $ks = $f->{ks2}->(opts => { in_job => 1, push => $push });
    $ks->get_or_create_key($MAC, 'enc');
    is($pushes, 1, 'inside a job: the push is made in process, once');
    is($f->{njobs}->(), 0, '... no job is queued (it would wait for itself)');
    is($f->{sleeps}, 0, '... and nothing is waited for');
    ok(!-e "$f->{kfile}.pending", '... the marker is gone');

    my $g = world();
    $pushes = 0;
    my $ks2 = $g->{ks2}->(opts => { in_job => 1, push => sub { $pushes++; $g->{confirm}->($A); return { ok => 0 } } });
    my $e = err_of(sub { $ks2->get_or_create_key($MAC, 'enc') });
    ok($e && $e->kind eq 'refused' && $e->message =~ /target bsl-b by the push made here/, 'inside a job, a target the push did not reach: refused, naming it');
    is($g->{sleeps} + $g->{njobs}->(), 0, '... with no wait and no job');
    ok(-f $g->{kfile}, '... the key is kept');

    # The runner names the job in the environment; that is how the keysafe knows.
    my $h = world();
    $pushes = 0;
    local $ENV{HPS_RUNNER_JOB} = 'ab12cd34';
    my $ks3 = $h->{ks2}->(opts => { push => sub { $pushes++; $h->{confirm}->($A, $B); return {} } });
    $ks3->get_or_create_key($MAC, 'enc');
    is($pushes, 1, 'HPS_RUNNER_JOB in the environment: the push is made in process');
    is($h->{njobs}->(), 0, '... and no job is queued');
}

# --- the time limit ------------------------------------------------------------------------------------------------------------------
{
    is(HPS::State::KeyWait::wait_seconds(), 120, 'the wait is 120 s by default');
    for my $ok (1, 7, 86400) { local $ENV{HPS_STATE_KEY_WAIT} = $ok; is(HPS::State::KeyWait::wait_seconds(), $ok, "HPS_STATE_KEY_WAIT=$ok is used") }
    for my $bad (0, 86401, 'x', '', '1.5', '-3', '10s') {
        local $ENV{HPS_STATE_KEY_WAIT} = $bad;
        is(HPS::State::KeyWait::wait_seconds(), 120, "HPS_STATE_KEY_WAIT='$bad' is not a limit: 120");
    }
    my $f = world();
    local $ENV{HPS_STATE_KEY_WAIT} = 5;
    my $ks = HPS::Keysafe->new(registry => $f->{reg}, state_sync_opts => { jobs => $f->{jobs}, now => sub { $NOW }, sleep => sub { $f->{sleeps}++; $NOW += 1 } });
    my $e = err_of(sub { $ks->get_or_create_key($MAC, 'enc') });
    like($e->message, qr/within 5 s/, 'without a limit in the options, HPS_STATE_KEY_WAIT sets it');
    is($f->{sleeps}, 5, '... and it waited that long');
}

# --- a job that ended without the targets confirming is queued again ---------------------------------------------------------
{
    my $f = world();
    $f->{on_sleep} = sub {
        my $n = shift;
        # the runner takes the job and fails it, and bsl-a confirms; bsl-b is down for the first 12 s
        for my $name ($f->{jobs}->queued('state-push')) { my ($j) = $f->{jobs}->claim($name); $f->{jobs}->finish($j, exit => 1, stdout => '', stderr => 'down') }
        $f->{confirm}->($A);
        $f->{confirm}->($B) if $n >= 12;
    };
    $f->{ks2}->()->get_or_create_key($MAC, 'enc');
    my @failed = glob("$f->{base}/clusters/lab/jobs/failed/*.json");
    cmp_ok(scalar(@failed), '>=', 2, 'while a target is behind and no job is queued or running, a new job is queued every 10 s');
}

# --- the marker is private from the first moment -------------------------------------------------------------------
{
    my $f = world();
    $f->{on_sleep} = sub { $f->{confirm}->($A) };
    my $old = umask(0);    # a permissive umask must not matter
    my $seen_mode;
    $f->{opts}{sleep} = sub { $f->{sleeps}++; $NOW += 1; $seen_mode //= sprintf('%04o', (stat "$f->{kfile}.pending")[2] & 07777); $f->{on_sleep}->($f->{sleeps}) };
    err_of(sub { $f->{ks2}->()->get_or_create_key($MAC, 'enc') });
    umask($old);
    is($seen_mode, '0600', 'the marker is 0600 while the wait runs, whatever the umask');
    is(sprintf('%04o', (stat "$f->{kfile}.pending")[2] & 07777), '0600', '... and after a refusal');
    my $src = do { open(my $fh, '<', "$Bin/../lib/perl/HPS/State/KeyWait.pm") or die; local $/; <$fh> };
    unlike($src, qr/^[^#\n]*\bchmod\b/m, 'KeyWait never chmods: the mode is the one the file is made with');
}

# --- the rule is not switched by an environment variable -----------------------------------------------------------------------
{
    my %env;
    for my $f (qw(lib/perl/HPS/Keysafe.pm lib/perl/HPS/State/KeyWait.pm lib/perl/HPS/State.pm)) {
        my $t = slurp("$Bin/../$f");
        $env{$_}++ for $t =~ /\$ENV\{([A-Z_]+)\}/g;
    }
    is_deeply([ sort keys %env ], [qw(HPS_RUNNER_JOB HPS_STATE_KEY_WAIT)], 'the only environment the key wait reads is the job it runs in and the length of the wait');
    ok(!HPS::State::in_set('hps-config/clusters/lab/keysafe/525400000001/enc.key.pending', 0), 'the marker of an unconfirmed key is not in the set that is sent');
    ok(HPS::State::in_set('hps-config/clusters/lab/keysafe/525400000001/enc.key', 0), '... and the key is');
}

done_testing;
