#!/usr/bin/env perl
# The freeze of the IPS state (docs/STATE.md, "The freeze"; docs/BOOTSTRAP.md, "The single-host cutover"). While
# FREEZE is in the config tree every entry point that changes the state refuses with one line naming the freeze, and
# the test of completeness is that the generation and the checksum of the config tree are the same after each one.
# Reads work, the push still runs and the replica reaches the frozen generation, `hps-state status` says frozen,
# since when, by whom and whether each target is level, and a freeze is in the copy.
use strict;
use warnings;
use Test::More;
use Digest::SHA ();
use File::Find ();
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Freeze;
use HPS::Generation;
use HPS::Issues;
use HPS::IssueHeal;
use HPS::Jobs;
use HPS::State;
use HPS::State::Receive;
use HPS::SysadminKey;
use HPS::Workload::Autostart;
use StateNodes;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
local $ENV{SUDO_USER} = 'tester';
my $FROZEN = qr/the state is frozen since \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ by \S+ \(reason cutover\): hps-state thaw ends the freeze/;

# --- the plain module ----------------------------------------------------------------------------------------------
{
    my $d = tempdir(CLEANUP => 1);
    is(HPS::Freeze::info($d), undef, 'not frozen: no info');
    is(HPS::Freeze::refusal($d), undef, '... and no refusal');
    ok(eval { HPS::Freeze::check($d); 1 }, '... and the check passes');
    my ($what, $i) = HPS::Freeze::freeze($d, by => 'alice', reason => 'cutover', now => 1_800_000_000);
    is($what, 'frozen', 'freeze');
    is($i->{since}, 1_800_000_000, '... since is the time given');
    is(HPS::Generation::current($d), 1, '... and moved the generation once');
    is(HPS::Freeze::refusal($d), 'refused: the state is frozen since 2027-01-15T08:00:00Z by alice (reason cutover): hps-state thaw ends the freeze', 'the refusal is one line');
    is((HPS::Freeze::freeze($d, by => 'bob'))[0], 'already', 'a second freeze says already');
    is(HPS::Generation::current($d), 1, '... and moves nothing');
    is(HPS::Freeze::info($d)->{by}, 'alice', '... and keeps the first');
    ok(!eval { HPS::Freeze::freeze("$d/nowhere", by => 'a b'); 1 }, 'a name that is not plain is refused');
    is(HPS::Generation::current($d), 1, '... and moves nothing');
    is(HPS::Freeze::thaw($d), 'thawed', 'thaw');
    is(HPS::Generation::current($d), 2, '... moved the generation once');
    is(HPS::Freeze::thaw($d), 'not frozen', 'a second thaw says not frozen');
    is(HPS::Generation::current($d), 2, '... and moves nothing');
    open(my $fh, '>', "$d/FREEZE") or die;
    print {$fh} "garbage\n";
    close $fh;
    like(HPS::Freeze::refusal($d), qr/frozen since 1970-01-01T00:00:00Z by unknown/, 'a damaged FREEZE file still means frozen');
    ok(HPS::State::in_set('hps-config/FREEZE', 0), 'FREEZE is in the state set: the replica carries it');
}

# --- the world: the entry points ---------------------------------------------------------------------------------------
my $f = StorageFixture::setup_workload();
my ($base, $reg, $ks) = @$f{qw(base reg ks)};
my $NOW = 1_800_000_000;
my $is = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => sub { });
my ($issue) = $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a'], summary => 'x');
my $kso = HPS::Keysafe->new(registry => $reg, cluster => 'lab', state_sync => sub { });
my $mac1 = '525400000001';
my $mac2 = '525400000002';
$kso->get_or_create_key($mac1, 'enc');
$kso->put_secret('cred1', 'secret-value');
$reg->host_set($mac2, STATE => 'NETWORK_BOOT');
$reg->os_set('x86_64:test:1', 'k', 'v');
my $sk = HPS::SysadminKey->new(config_base => $base);
my $wl = $f->{wl}->();
my $jobs = HPS::Jobs->new(dir => "$base/clusters/lab/jobs", config_base => $base);
$jobs->ensure_dirs;
my $queued = $jobs->submit('net-up', $mac1);
my $heal_calls = 0;
my $runner = bless {}, 'CountingRunner';
{
    no warnings 'once';
    *CountingRunner::call = sub { $heal_calls++; return { rc => 1, stdout => '', stderr => 'no' } };
}
my $heal = HPS::IssueHeal->new(issues => $is, runner => $runner, now => sub { $NOW });
# a mirror-leg issue the healer will act on once its first delay has passed
$is->open_issue(kind => 'mirror-leg', key_fields => [qw(host mirror)], fields => { host => 'sch-001', mirror => 't0-app-root' });
$heal->tick;    # sets its first attempt time

sub gen { HPS::Generation::current($base) }

# tree(): every path of the config tree with its kind and, for a file, its sha256 (jobs and the generated services are
# not state, and are left out as the state set leaves them out; a lock directory or a temporary file is counted).
sub tree {
    my @l;
    File::Find::find({ no_chdir => 1, wanted => sub {
        my $p = $File::Find::name;
        (my $rel = $p) =~ s/\A\Q$base\E//;
        return if $rel =~ m{/(?:jobs|services)(?:/|\z)};
        my @st = lstat $p or return;
        my $k = -l _ ? 'l' : -d _ ? 'd' : 'f';
        my $sha = '-';
        if ($k eq 'f') { open(my $fh, '<:raw', $p) or return; local $/; $sha = Digest::SHA::sha256_hex(<$fh>) }
        push @l, "$rel $k $sha";
    } }, $base);
    return Digest::SHA::sha256_hex(join("\n", sort @l));
}

my %entry;    # name => code: every entry point that changes the state
%entry = (
    'registry: system_set'        => sub { $reg->system_set('NEWKEY', 'x') },
    'registry: system_unset'      => sub { $reg->system_unset('ACTIVE_CLUSTER') },
    'registry: cluster_set (a cluster configuration write)' => sub { $reg->cluster_set('lab', 'network_dhcp_ip', '192.0.2.9') },
    'registry: cluster_unset'     => sub { $reg->cluster_unset('lab', 'network_dhcp_ip') },
    'registry: host_set (a new host)' => sub { $reg->host_set('525400000099', STATE => 'HELD') },
    'registry: host_set (a key of a known host)' => sub { $reg->host_set($mac2, STATE => 'INSTALLED') },
    'registry: host_unset'        => sub { $reg->host_unset($mac2, 'STATE') },
    'registry: host_remove'       => sub { $reg->host_remove($mac2) },
    'registry: os_set'            => sub { $reg->os_set('x86_64:test:2', 'k', 'v') },
    'registry: os_unset'          => sub { $reg->os_unset('x86_64:test:1', 'k') },
    'keysafe: a new key'          => sub { $kso->get_or_create_key($mac2, 'enc') },
    'keysafe: put_secret'         => sub { $kso->put_secret('cred2', 'another') },
    'keysafe: delete_secret'      => sub { $kso->delete_secret('cred1') },
    'keysafe: copy_key'           => sub { $kso->copy_key($mac1, $mac2, 'enc') },
    'keysafe: delete_key'         => sub { $kso->delete_key($mac1, 'enc') },
    'keysafe: repair_permissions' => sub { $kso->repair_permissions },
    'issues: open'                => sub { $is->open_issue(kind => 'test', fields => { a => 'c' }, key_fields => ['a'], summary => 'y') },
    'issues: a repeat sighting'   => sub { $is->open_issue(kind => 'test', fields => { a => 'b' }, key_fields => ['a'], summary => 'x') },
    'issues: note'                => sub { $is->note($issue->{id}, 'a note') },
    'issues: resolve'             => sub { $is->resolve($issue->{id}, 'tester') },
    'sysadmin keys: add'          => sub { $sk->add('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@example') },
    'workload: define'            => sub { $wl->define('t9', JSON::PP->new->canonical->encode({ %{ $f->{def} }, name => 't9' })) },
    'workload: forget_definition' => sub { $wl->forget_definition('t0') },
    'jobs: submit net-up'         => sub { $jobs->submit('net-up', $mac1) },
    'jobs: submit workload-start' => sub { $jobs->submit('workload-start', 't0') },
    'jobs: submit pairing-approve' => sub { $jobs->submit('pairing-approve', 'abc123') },
);

# before the freeze each of them is a write that works (a positive control for those that can be run twice over)
for my $n ('registry: system_set', 'registry: cluster_set (a cluster configuration write)', 'issues: note', 'workload: define') {
    my $g = gen();
    ok(eval { $entry{$n}->(); 1 }, "not frozen: $n works") or diag $@;
    cmp_ok(gen(), '>', $g, '... and moves the generation');
}
{
    my $g = gen();
    $reg->cluster_set('lab', 'network_dhcp_ip', '192.0.2.1');
    $reg->system_unset('NEWKEY');
    $wl->forget_definition('t9');
    cmp_ok(gen(), '>', $g, 'the cleanup of the controls');
}

my ($what) = HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => $NOW);
is($what, 'frozen', 'frozen');
my ($g0, $t0) = (gen(), tree());
for my $n (sort keys %entry) {
    my $ok = eval { $entry{$n}->(); 1 };
    my $e = $@;
    $e = $e->message if ref $e && $e->can('message');
    ok(!$ok, "frozen: $n refuses");
    like($e, $FROZEN, '... with the one line that names the freeze');
    is(gen(), $g0, '... the generation did not move');
    is(tree(), $t0, '... and the checksum of the config tree is the same');
}

# what the boot server records about its own copying is no state and still works
{
    ok(eval { $reg->host_set_uncounted($mac1, 'state_generation', { generation => 1 }); 1 }, 'the record of its own push (host_set_uncounted) is let through') or diag $@;
    is(gen(), $g0, '... and moves no generation');
    $t0 = tree();    # the record is a file of the host (outside the state set); the checksum is taken again
}

# reads work
{
    is($reg->system_get('ACTIVE_CLUSTER'), 'lab', 'frozen: a registry read works');
    ok($reg->host_exists($mac2), '... and a host read');
    is(scalar(my @l = $is->list), 2, '... and the issues are read');
    ok(defined $kso->get_secret('cred1'), '... and a secret is read');
    is(tree() eq $t0 ? 1 : 0, 1, '... and nothing changed by reading');
}

# the job kinds that run while frozen: the push of the state and the reads
{
    my ($g, $t) = (gen(), tree());
    ok(eval { $jobs->submit('state-push'); 1 }, 'frozen: a state-push job is queued') or diag $@;
    ok(eval { $jobs->submit('storage-status', $mac1); 1 }, '... and a status read') or diag $@;
    is(gen(), $g, '... no generation moved');
    is(tree(), $t, '... and no state file changed');
}

# the runner takes a job that was queued before the freeze and refuses it, it does not run it
{
    my ($g, $t) = (gen(), tree());
    local $ENV{HPS_CONFIG_BASE} = $base;
    local $ENV{HPS_NODE_CMD} = '/bin/false';
    my $out = qx{$^X -I$Bin/../lib/perl $Bin/../bin/hps-jobs --once --dir $base/clusters/lab/jobs 2>&1};
    like($out, qr/job \Q$queued\E: refused: refused: the state is frozen/, 'the runner refuses a job queued before the freeze');
    my $res = "$base/clusters/lab/jobs/failed/$queued.result.json";
    ok(-f $res, '... it is in failed/');
    my $r = -f $res ? JSON::PP::decode_json(do { open(my $fh, '<', $res) or die; local $/; <$fh> }) : {};
    is($r->{exit}, 2, '... exit 2');
    like($r->{stderr} // '', $FROZEN, '... naming the freeze');
    is(gen(), $g, '... the generation did not move');
    is(tree(), $t, '... and nothing of the state changed');
}

# the healer and the autostart
{
    my ($g, $t) = (gen(), tree());
    $NOW += 100_000;
    is($heal->tick, 0, 'frozen: the healer does nothing');
    is($heal_calls, 0, '... and calls no node');
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'frozen', 'frozen: autostart starts nothing');
    like($r->{reason}, $FROZEN, '... and says the freeze');
    is($r->{exit}, 1, '... exit 1');
    my $rr = HPS::Workload::Autostart::retry($wl, 'sch-001');
    is($rr->{outcome}, 'frozen', 'frozen: autostart-retry queues nothing');
    is(gen(), $g, '... the generation did not move');
    is(tree(), $t, '... and nothing of the state changed');
}

# thaw: everything works again, and the healer acts
{
    is(HPS::Freeze::thaw($base), 'thawed', 'thaw');
    my $g = gen();
    ok(eval { $reg->system_set('NEWKEY', 'x'); 1 }, 'thawed: a write works');
    cmp_ok(gen(), '>', $g, '... and moves the generation');
    ok(eval { $jobs->submit('net-up', $mac1); 1 }, 'thawed: a job is queued');
    $heal->tick;
    cmp_ok($heal_calls, '>', 0, 'thawed: the same healer, the same time, now acts on the node (the freeze is what held it back)');
}

# --- the copy: the push runs while frozen, status says frozen, the replica reaches the frozen generation --------------------
my $TMP = tempdir(CLEANUP => 1);
my $src = "$TMP/srv";
my $cfg = "$src/hps-config";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts", "$src/ctrl-exec/conf", "$src/ctrl-exec/state/agents");
my $sreg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$sreg->system_set('ACTIVE_CLUSTER', 'lab');
for my $m (['525400000011', 'bsl-a'], ['525400000012', 'bsl-b']) {
    $sreg->host_set($m->[0], TYPE => 'BSL');
    $sreg->host_set($m->[0], HOSTNAME => $m->[1]);
    $sreg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
}
open(my $cf, '>', "$src/ctrl-exec/conf/ctrl-exec.conf") or die;
print {$cf} "a=1\n";
close $cf;
my $nodes = StateNodes->new(base => "$TMP/nodes");
sub push_now { return HPS::State::push_all(registry => $sreg, runner => $nodes, root => $src, now => sub { 1_800_000_100 }, sleep => sub { }) }
sub cli {
    my @c = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-state", @_, '--root', $src);
    my $q = join ' ', map { "'$_'" } @c;
    my $out = qx($q 2>&1);
    return ($? >> 8, $out);
}
{
    my $r0 = push_now();
    ok($r0->{ok}, 'before the freeze: the push reaches both targets');
    my ($rc, $out) = cli('freeze', '--reason', 'cutover');
    is($rc, 0, 'hps-state freeze exits 0');
    like($out, qr/\Ahps-state: frozen since \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ by \S+ \(reason cutover\); generation \d+\n\z/, '... and prints one line: since, by, reason, generation');
    my $gf = HPS::Generation::current($cfg);
    ($rc, $out) = cli('freeze');
    is($rc, 0, 'a second freeze exits 0');
    like($out, qr/\Ahps-state: already frozen since /, '... and says already');
    is(HPS::Generation::current($cfg), $gf, '... and moves nothing');

    my $rep = HPS::State::report(registry => $sreg, root => $src, now => sub { 1_800_000_100 });
    ok($rep->{frozen}, 'status: frozen');
    like($rep->{frozen}{since_iso}, qr/\A\d{4}-\d\d-\d\dT/, '... since when');
    ok(length $rep->{frozen}{by}, '... by whom');
    is($rep->{frozen}{reason}, 'cutover', '... and why');
    is($rep->{level}, 0, '... the targets are not level before the push of the frozen generation');
    my $text = HPS::State::report_text($rep);
    like($text, qr/^frozen: since \S+ by \S+ \(reason cutover\); not every target holds the frozen generation$/m, 'the text says frozen and not level');
    like($text, qr/not level with the frozen generation/, '... for each target');

    my $r1 = push_now();
    ok($r1->{ok}, 'frozen: the push still runs and reaches both targets');
    is($r1->{generation}, $gf, '... at the frozen generation');
    is(HPS::Generation::current($cfg), $gf, '... the push did not move the generation');
    for my $m (qw(525400000011 525400000012)) {
        my $s = HPS::State::Receive::status($nodes->root_of($m));
        is($s->{current}{generation}, $gf, "$m: the replica holds the frozen generation");
        ok(-f $nodes->root_of($m) . '/replica/current/hps-config/FREEZE', "$m: ... and the copy carries FREEZE");
    }
    my $rep2 = HPS::State::report(registry => $sreg, root => $src, now => sub { 1_800_000_100 });
    is($rep2->{level}, 1, 'status: every target is level');
    like(HPS::State::report_text($rep2), qr/^frozen: .*; every target holds the frozen generation$/m, '... and the text says so');
    like(HPS::State::report_text($rep2), qr/level with the frozen generation/, '... for each target');

    ($rc, $out) = cli('thaw');
    is($rc, 0, 'hps-state thaw exits 0');
    like($out, qr/\Ahps-state: thawed; generation \d+\n\z/, '... and prints one line');
    ($rc, $out) = cli('thaw');
    like($out, qr/\Ahps-state: not frozen\n\z/, 'a second thaw says not frozen');
    my $rep3 = HPS::State::report(registry => $sreg, root => $src, now => sub { 1_800_000_100 });
    ok(!$rep3->{frozen}, 'status: not frozen after the thaw');
    unlike(HPS::State::report_text($rep3), qr/frozen/, '... and the text does not say it');
    my $r2 = push_now();
    ok($r2->{ok}, 'after the thaw: the push carries the thawed state');
    ok(!-e $nodes->root_of('525400000011') . '/replica/current/hps-config/FREEZE', '... and the replica has no FREEZE');
}

# the cluster configuration verb of the command line refuses while frozen, writing nothing
{
    HPS::Freeze::freeze($cfg, by => 'tester', reason => 'cutover', now => $NOW);
    my ($g, $t) = (HPS::Generation::current($cfg), do { my $b = $base; $base = $cfg; my $x = tree(); $base = $b; $x });
    local $ENV{HPS_CONFIG_BASE} = $cfg;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$cfg/system.db";
    my $out = qx($^X -I$Bin/../lib/perl $Bin/../bin/hps-cluster-config set workload_autostart off 2>&1);
    my $rc = $? >> 8;
    isnt($rc, 0, 'hps-cluster-config set refuses while frozen');
    like($out, qr/the state is frozen/, '... naming the freeze');
    is(HPS::Generation::current($cfg), $g, '... the generation did not move');
    my $t1 = do { my $b = $base; $base = $cfg; my $x = tree(); $base = $b; $x };
    is($t1, $t, '... and the tree is the same');
    $out = qx($^X -I$Bin/../lib/perl $Bin/../bin/hps-cluster-config show 2>&1);
    is($? >> 8, 0, 'hps-cluster-config show (a read) works while frozen');
}

done_testing;
