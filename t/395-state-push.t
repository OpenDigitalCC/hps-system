#!/usr/bin/env perl
# The boot server sends its state to the other disk hosts (docs/STATE.md, "The boot server sends its
# state"): HPS::State::push_all against fake bootstrap layers (t/lib/StateNodes.pm, the receiver in
# process), and the verbs push, status and targets of bin/hps-state against real node scripts.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Copy qw(copy);
use Digest::SHA qw(sha256);
use Fcntl qw(:flock);
use JSON::PP qw(decode_json);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::State;
use HPS::State::Receive;
use StateNodes;
use StateCli;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP  = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
my $NOW  = 1_800_000_000;
my $clock = sub { $NOW };
my $no_sleep = sub { $NOW += 1 };

sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }
sub spit {
    my ($p, $t, $mode) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!";
    print {$fh} $t;
    close $fh;
    chmod $mode // 0664, $p;
}
sub noise { my ($n) = @_; my ($o, $d) = ('', 'seed'); while (length $o < $n) { $d = sha256($d); $o .= $d } return substr($o, 0, $n) }

# The boot server's state: a registry with two disk hosts and a thin one, and a file of 1.5 MiB so that a
# copy is several chunks.
my $src = "$TMP/src";
my $cfg = "$src/hps-config";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my ($A, $B, $C) = ('525400000011', '525400000012', '525400000013');
$reg->host_set($A, TYPE => 'BSL');
$reg->host_set($A, HOSTNAME => 'bsl-a');
$reg->host_set($A, ctrl_exec_paired_at => 1799999000);
$reg->host_set($B, TYPE => 'BSL');
$reg->host_set($B, HOSTNAME => 'bsl-b');
$reg->host_set($B, ctrl_exec_paired_at => 1799999000);
$reg->host_set($C, TYPE => 'SCH');
$reg->host_set($C, HOSTNAME => 'sch-001');
$reg->host_set($C, ctrl_exec_paired_at => 1799999000);
spit("$cfg/blob.bin", noise(1_500_000));

my $nodes = StateNodes->new(base => "$TMP/nodes");
sub gen { HPS::Generation::current($cfg) }
sub push_all {
    my (%o) = @_;
    return HPS::State::push_all(registry => $reg, runner => $nodes, root => $src, sender => 'ips-test', tmpdir => $TMP,
        now => $clock, sleep => $no_sleep, lock_wait => 2, %o);
}
sub state_of { my ($res, $name) = @_; my ($r) = grep { $_->{name} eq $name } @{ $res->{results} }; return $r }

# Count the packs of a run by watching make_pack.
my $packs = 0;
{
    no warnings 'redefine';
    my $orig = \&HPS::State::make_pack;
    *HPS::State::make_pack = sub { $packs++; return $orig->(@_) };
}

# --- one pack for two targets -----------------------------------------------------------------------------
my $g0 = gen();
cmp_ok($g0, '>', 0, 'the registry writes moved the counter');
my $res = push_all();
ok($res->{ok}, 'push to two targets: ok') or diag explain $res;
is($packs, 1, 'one pack serves both targets');
is_deeply([ map { "$_->{name}:$_->{state}" } @{ $res->{results} } ], [ 'bsl-a:sent', 'bsl-b:sent' ], 'both were sent, in host name order');
is($res->{generation}, $g0, 'the generation that was sent');
for my $mac ($A, $B) {
    my $st = HPS::State::Receive::status($nodes->root_of($mac));
    is($st->{current}{generation}, $g0, "$mac holds generation $g0 in replica/current");
    is($nodes->count_action($mac, 'begin'), 1, "$mac: one begin");
    cmp_ok($nodes->count_action($mac, 'chunk'), '>=', 3, "$mac: the copy came in several chunks");
    is($nodes->count_action($mac, 'commit'), 1, "$mac: one commit");
    my $r = HPS::State::record_get($reg, $mac);
    is($r->{generation}, $g0, "$mac: state_generation holds the generation");
    is($r->{content_sha256}, $st->{current}{content_sha256}, "$mac: ... and the content hash");
    is($r->{confirmed_at}, $NOW, "$mac: ... and when it was confirmed");
    ok(!exists $r->{last_error} && !exists $r->{failed_at}, "$mac: ... and no error");
}
is(scalar($nodes->calls_of($C)), 0, 'the thin host was not called');
is(gen(), $g0, 'the push did not move the generation counter (its own records are uncounted)');
cmp_ok($nodes->{largest}, '<=', 700_000, 'the largest input sent is under 700,000 bytes');
cmp_ok($nodes->{largest}, '<', $StateNodes::CE_LIMIT, '... and under what ctrl-exec accepts');

# What the sender records is no part of the copy.
{
    my $m = HPS::State::manifest(root => $src);
    unlike($m, qr/state_generation/, 'the MANIFEST of the copy does not list state_generation');
    my $content = HPS::State::Receive::parse_manifest($m)->{content};
    is($content, HPS::State::Receive::status($nodes->root_of($A))->{current}{content_sha256}, 'the copy of this generation has the content that was sent');
}

# --- in step: nothing is packed or sent ---------------------------------------------------------------------------
$nodes->reset_calls;
$NOW += 30;
my $before = $packs;
$res = push_all();
ok($res->{ok}, 'a second push, in step: ok');
is($packs, $before, '... no pack is made');
is_deeply([ map { $_->{state} } @{ $res->{results} } ], [ 'held', 'held' ], '... both are held');
is($nodes->count_action($A, 'begin') + $nodes->count_action($B, 'begin'), 0, '... no begin is sent');
is(scalar($nodes->calls_of($A, 'ips-state-status')), 1, '... each target is asked its status once');
is(HPS::State::record_get($reg, $A)->{confirmed_at}, $NOW, '... and its confirmation is renewed');

# --- the generation moves: both again; one pack ---------------------------------------------------------------------
$reg->cluster_set('lab', 'K1', 'v');
my $g1 = gen();
cmp_ok($g1, '>', $g0, 'a registry write moved the counter');
$nodes->reset_calls;
$before = $packs;
$res = push_all();
ok($res->{ok}, 'after a change: ok');
is($packs - $before, 1, '... one pack');
is(HPS::State::Receive::status($nodes->root_of($B))->{current}{generation}, $g1, '... the target holds the new generation');

# --- a target that holds the copy already (no record of it) --------------------------------------------------------------
{
    my $other = StateNodes->new(base => "$TMP/nodes");    # the same receivers, no record kept by this boot server
    $reg->host_unset($A, 'state_generation');             # (a plain unset: it moves the counter, so repack)
    my $g2 = gen();
    my $first = HPS::State::push(root => $src, sender => 'ips-test', tmpdir => $TMP, send => sub {
        my ($action, $args, $input) = @_;
        my $r = $other->call(mac => $A, script => 'ips-state-receive', args => [ $action, @$args ], input => length $input ? $input : '.');
        return { ok => $r->{rc} == 0, text => $r->{stdout} =~ s/\s+\z//r };
    });
    ok($first->{ok}, 'set up: target A is given generation ' . $g2 . ' by another sender') or diag explain $first;
    $nodes->reset_calls;
    $res = push_all(names => ['bsl-a']);
    ok($res->{ok}, 'a target that already holds the generation: ok');
    is(state_of($res, 'bsl-a')->{state}, 'held', '... held');
    is($nodes->count_action($A, 'chunk'), 0, '... no chunk is sent');
    is(HPS::State::record_get($reg, $A)->{generation}, $g2, '... and its record says so');
}

# --- a target that refuses at commit leaves the other good -------------------------------------------------------------
$reg->cluster_set('lab', 'K2', 'v');
my $g3 = gen();
$nodes->reset_calls;
$nodes->refuse($A, 'commit', 'refused: the stream does not unpack (damaged)', 1);
$NOW += 60;
$res = push_all();
ok(!$res->{ok}, 'one target refuses at commit: the run is not ok');
is(state_of($res, 'bsl-a')->{state}, 'failed', '... bsl-a failed');
like(state_of($res, 'bsl-a')->{text}, qr/does not unpack/, '... with the receiver\'s words');
is(state_of($res, 'bsl-b')->{state}, 'sent', '... bsl-b was sent');
is(HPS::State::Receive::status($nodes->root_of($B))->{current}{generation}, $g3, '... and holds the new generation');
{
    my $ra = HPS::State::record_get($reg, $A);
    like($ra->{last_error}, qr/does not unpack/, 'bsl-a: the record keeps the error');
    is($ra->{failed_at}, $NOW, '... and when');
    cmp_ok($ra->{generation}, '<', $g3, '... and the generation it last confirmed');
    ok(defined $ra->{confirmed_at}, '... and when that was');
    my $rb = HPS::State::record_get($reg, $B);
    is($rb->{generation}, $g3, 'bsl-b: confirmed');
    ok(!exists $rb->{last_error}, '... no error');
}
$nodes->allow($A, 'commit');
$NOW += 60;
$res = push_all();
ok($res->{ok}, 'the target is fixed: the next push is ok');
{
    my $ra = HPS::State::record_get($reg, $A);
    is($ra->{generation}, $g3, 'bsl-a is confirmed');
    ok(!exists $ra->{last_error} && !exists $ra->{failed_at}, '... the error is cleared');
}

# --- other ways a target fails ----------------------------------------------------------------------------------------------
{
    $reg->cluster_set('lab', 'K3', 'v');
    $nodes->{unmounted}{$B} = 1;
    $nodes->{down}{$A} = 1;
    $nodes->reset_calls;
    $res = push_all();
    ok(!$res->{ok}, 'one target down, one with no state volume: not ok');
    like(state_of($res, 'bsl-a')->{text}, qr/exited 1.*no registered agent/, 'a node call that fails says why');
    like(state_of($res, 'bsl-b')->{text}, qr/state volume is not mounted/, 'a target whose volume is not mounted says so');
    is(scalar($nodes->calls_of($B, 'ips-state-receive')), 0, '... and nothing is sent to it');
    delete $nodes->{down}{$A};
    delete $nodes->{unmounted}{$B};
    $nodes->{junk}{$A} = 1;
    $reg->cluster_set('lab', 'K4', 'v');
    $res = push_all(names => ['bsl-a']);
    like(state_of($res, 'bsl-a')->{text}, qr/no JSON/, 'an answer that is not JSON is a failure');
    delete $nodes->{junk}{$A};
    $nodes->refuse($B, 'begin', 'refused: generation 1 is held and the two states have the same generation and differ (a split)', 1);
    $res = push_all(names => ['525400000012']);
    like(state_of($res, 'bsl-b')->{text}, qr/a split/, 'a target that refuses begin: its line is the text (a target is named by MAC too)');
    $nodes->allow($B, 'begin');
    $NOW += 600;    # the refusals set a back-off
    $res = push_all();
    ok($res->{ok}, 'all well again');
}

# --- targets by name --------------------------------------------------------------------------------------------------------------
{
    $reg->cluster_set('lab', 'K5', 'v');
    $nodes->reset_calls;
    $res = push_all(names => ['bsl-b']);
    is_deeply([ map { $_->{name} } @{ $res->{results} } ], ['bsl-b'], 'push --target names one');
    is(scalar($nodes->calls_of($A)), 0, '... the other is not called');
    $res = push_all(names => ['nonesuch']);
    ok(!$res->{ok} && $res->{text} =~ /no target named nonesuch/, 'an unknown name is refused');
    is(scalar(@{ $res->{results} }), 0, '... and nothing was sent');
    $res = push_all(names => [ 'bsl-b', 'bsl-b', $B ]);
    is(scalar(@{ $res->{results} }), 1, 'a target named twice is sent once');
}

# --- no target -----------------------------------------------------------------------------------------------------------------------------
{
    my $empty = tempdir(CLEANUP => 1);
    make_path("$empty/hps-config/clusters/lab/hosts");
    my $r2 = HPS::Registry->new(config_base => "$empty/hps-config", system_registry => "$empty/hps-config/system.db");
    $r2->system_set('ACTIVE_CLUSTER', 'lab');
    my $o = HPS::State::push_all(registry => $r2, runner => $nodes, root => $empty);
    ok($o->{ok} && $o->{text} =~ /no target/, 'no target: nothing to do, ok');
}

# --- one push at a time -----------------------------------------------------------------------------------------------------------------------
{
    open(my $lk, '>>', "$cfg/.state-push.lock") or die;
    flock($lk, LOCK_EX) or die;
    my $slept = 0;
    $reg->cluster_set('lab', 'K6', 'v');
    $nodes->reset_calls;
    $res = push_all(lock_wait => 1, sleep => sub { $slept++; select(undef, undef, undef, 0.3) });
    ok(!$res->{ok} && $res->{text} =~ /another push is running/, 'a second push says another is running when it cannot get the lock in time');
    cmp_ok($slept, '>', 0, '... after waiting for it');
    is(scalar($nodes->calls), 0, '... and sent nothing');
    close $lk;
    $res = push_all();
    ok($res->{ok}, 'with the lock free the push runs');
}

# --- a file the process cannot read -------------------------------------------------------------------------------------------------------------
SKIP: {
    skip 'running as root: no file is unreadable', 4 if $> == 0;
    spit("$cfg/clusters/lab/keysafe/secret.key", 'x' x 32, 0600);
    chmod 0000, "$cfg/clusters/lab/keysafe/secret.key";
    my $rec_a = HPS::State::record_get($reg, $A);
    $nodes->reset_calls;
    $res = push_all();
    ok(!$res->{ok}, 'a file of the set that cannot be read: not ok');
    like($res->{text}, qr{cannot read hps-config/clusters/lab/keysafe/secret\.key: hps-state push runs as .*root}, '... one plain line that names it');
    is(scalar($nodes->calls), 0, '... and no node is called');
    is_deeply(HPS::State::record_get($reg, $A), $rec_a, 'the records are untouched');
    chmod 0600, "$cfg/clusters/lab/keysafe/secret.key";
    unlink "$cfg/clusters/lab/keysafe/secret.key";
}

# --- the report ---------------------------------------------------------------------------------------------------------------------------------------
{
    $res = push_all();
    my $rep = HPS::State::report(registry => $reg, root => $src, now => sub { $NOW + 100 });
    is($rep->{generation}, gen(), 'report: the generation now');
    is_deeply([ map { $_->{name} } @{ $rep->{targets} } ], [ 'bsl-a', 'bsl-b' ], '... each target');
    is($rep->{targets}[0]{behind}, 0, '... in step');
    is($rep->{targets}[0]{age}, 100 + ($NOW - HPS::State::record_get($reg, $A)->{confirmed_at}), '... the age of its last confirmed push');
    $reg->cluster_set('lab', 'K7', 'v');
    $nodes->refuse($A, 'status', 'ips-state-status: boom', 1);
    $res = push_all();
    $rep = HPS::State::report(registry => $reg, root => $src, now => sub { $NOW + 10 });
    cmp_ok($rep->{targets}[0]{behind}, '>', 0, 'a target that failed is behind');
    like($rep->{targets}[0]{last_error}, qr/boom/, '... with its last error');
    my $text = HPS::State::report_text($rep);
    like($text, qr/^generation: \d+$/m, 'the text names the generation');
    like($text, qr/bsl-a \(525400000011\): holds generation \d+, \d+ behind; last confirmed/, '... and each target');
    like($text, qr/last error \(10 s ago\): .*boom/, '... and its last error');
    $nodes->allow($A, 'status');

    # a host whose key ips_state_target is off is no target: the status leaves it out of the targets and says so in one line
    $reg->host_set($B, 'ips_state_target', 'off');
    $rep = HPS::State::report(registry => $reg, root => $src, now => sub { $NOW + 10 });
    is_deeply([ map { $_->{name} } @{ $rep->{targets} } ], ['bsl-a'], 'ips_state_target off: the host is not among the targets');
    is_deeply($rep->{not_targets}, [ { name => 'bsl-b', mac => $B } ], '... and is named as not a target');
    $text = HPS::State::report_text($rep);
    like($text, qr/^bsl-b \(\Q$B\E\): not a state target \(ips_state_target off\)$/m, '... one line in the text');
    unlike($text, qr/^bsl-b .*holds generation/m, '... and no generation for it');
    $reg->host_unset($B, 'ips_state_target');
    unlike(HPS::State::report_text(HPS::State::report(registry => $reg, root => $src, now => sub { $NOW })), qr/not a state target/, 'no key: no such line');
}

# --- the first status of a boot server that has pushed to nobody ---------------------------------------------------------------------------------------
{
    my $rep = { generation => 40, targets => [
        { name => 'bsl-n', mac => '525400000099', generation => 0, behind => 40, confirmed_at => undef, failed_at => undef, age => undef },
        { name => 'bsl-f', mac => '525400000098', generation => 0, behind => 40, confirmed_at => undef, failed_at => 1, age => undef, last_error => 'boom', error_age => 5 },
    ] };
    my $text = HPS::State::report_text($rep);
    like($text, qr/^bsl-n \(525400000099\): not yet confirmed by this boot server \(no push has been made from it; it is at generation 40\)$/m,
        'no record: "not yet confirmed by this boot server", not "generation 0, N behind"');
    unlike($text, qr/bsl-n .*holds generation 0/, '... and no generation 0');
    like($text, qr/^bsl-f \(525400000098\): holds generation 0, 40 behind; last confirmed never$/m, 'a target that failed a push keeps the old text');
}

# --- the command line, with the real node scripts ------------------------------------------------------------------------------------------------------
{
    my $cli = "$TMP/cli";
    my $sc = StateCli::setup($cli);
    my $hps = sub {
        my ($in, @cmd) = @_;
        my $f = "$TMP/cli.$$.io";
        my $pid = fork() // die;
        if (!$pid) {
            open(STDIN, '<', '/dev/null');
            open(STDOUT, '>', "$f.out");
            open(STDERR, '>', "$f.err");
            %ENV = (PATH => $ENV{PATH}, %{ $sc->{env} }, %{ $in // {} });
            exec($^X, "$ROOT/bin/hps-state", @cmd) or exit 127;
        }
        waitpid($pid, 0);
        return ($? >> 8, slurp("$f.out") // '', slurp("$f.err") // '');
    };
    my ($rc, $out, $err) = $hps->(undef, 'targets', '--root', $src);
    is($rc, 0, 'hps-state targets');
    is($out, "bsl-a $A\nbsl-b $B\n", '... lists the targets by name');
    ($rc, $out) = $hps->(undef, 'targets', '--json', '--root', $src);
    is_deeply(decode_json($out), [ { name => 'bsl-a', mac => $A }, { name => 'bsl-b', mac => $B } ], 'targets --json');

    my $gnow = gen();
    ($rc, $out, $err) = $hps->(undef, 'push', '--root', $src, '--chunk-size', 100000);
    is($rc, 0, 'hps-state push: exit 0 when every target holds the generation') or diag "$out\n$err";
    like($out, qr/^bsl-a: sent \(generation $gnow\): commit: generation $gnow is now replica\/current/m, '... one line for each target');
    like($out, qr/^bsl-b: sent/m, '... both');
    like($out, qr/every target holds the generation/, '... and the verdict');
    ok(-l "$cli/nodes/$A/state/replica/current", 'the real script put the copy under its state root');
    is(HPS::State::Receive::status("$cli/nodes/$B/state")->{current}{generation}, $gnow, '... generation ' . $gnow);

    ($rc, $out) = $hps->(undef, 'push', '--root', $src);
    is($rc, 0, 'a second push: exit 0');
    like($out, qr/^bsl-a: held \(generation $gnow\): already holds generation $gnow/m, '... both are held, found by the status alone');

    ($rc, $out, $err) = $hps->(undef, 'status', '--root', $src);
    ($rc, $out, $err) = $hps->({ HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db" }, 'status');
    is($rc, 0, 'hps-state status without --root');
    like($out, qr/^generation: $gnow$/m, '... the generation now');
    like($out, qr/^bsl-a \($A\): holds generation $gnow, in step; last confirmed /m, '... each target, in step');
    ($rc, $out) = $hps->({ HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db" }, 'status', '--json');
    my $j = decode_json($out);
    is($j->{generation}, $gnow, 'status --json: the generation');
    is($j->{targets}[1]{name}, 'bsl-b', '... the targets');
    is($j->{targets}[1]{behind}, 0, '... and how far behind each is');
    ($rc, $out) = $hps->(undef, 'status', '--root', "$cli/nodes/$A/state");
    is($rc, 0, 'status --root DIR is still the receiver\'s');
    like($out, qr/^replica current: generation $gnow, received 20/m, '... its text');

    ($rc, $out, $err) = $hps->(undef, 'push', '--root', $src, '--target', 'nonesuch');
    is($rc, 1, 'push --target of an unknown host: exit 1');
    like($out, qr/no target named nonesuch/, '... says so');
    $reg->cluster_set('lab', 'K8', 'v');
    ($rc, $out, $err) = $hps->(undef, 'push', '--root', $src, '--chunk-size', 700001);
    is($rc, 1, 'a chunk size over the limit: every target fails, exit 1');
    like($out, qr/pack failed: chunk_size must be 1 to 700000 bytes/, '... with the reason');
    ($rc, $out, $err) = $hps->(undef, 'push', '--bogus');
    is($rc, 2, 'an unknown option is a usage error (2)');
    ($rc, $out, $err) = $hps->(undef, 'targets', '--target', 'x');
    is($rc, 2, 'targets takes no --target (2)');
}

done_testing;
