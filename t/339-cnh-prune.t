#!/usr/bin/env perl
# HPS::CnhPublish::prune and the prune that ends every publish: what is kept, what is removed, what is
# never touched, the dry run, the automatic run and that its failure does not fail the publish.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::CnhPublish;
use HPS::Log;

$ENV{HPS_NODE_NO_SYSLOG} = 1;
my $BIN = "$Bin/../bin/hps-cnh-publish";
my $DAY = 86400;
my $NOW = time;

sub spit { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub listing { my $d = shift; opendir(my $dh, $d) or die; my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh; closedir $dh; return join ',', @n }

my $seq = 0;
sub hex64 { return sprintf('%064x', ++$seq) }
sub hex16 { return sprintf('%016x', ++$seq) }

# fixture: a resources tree with pins and an image outside packages/cnh that manifests list
sub fixture {
    my $base = tempdir(CLEANUP => 1);
    my $res = "$base/res";
    make_path("$res/packages/cnh", "$res/nixos/pin1/node-base", "$res/images", "$res/starter/nixos/26.05");
    spit("$res/nixos/pin1/node-base/bzImage", 'kernel');
    spit("$res/images/probe.qcow2", 'image');
    spit("$res/starter/nixos/26.05/manifest.json", '{}');
    return ($base, $res, "$res/packages/cnh");
}

# tree($dir, $age_days, $content): hps-system-<16 hex>.tar.gz of that age; returns its name
sub tree {
    my ($dir, $age, $content) = @_;
    my $n = 'hps-system-' . hex16() . '.tar.gz';
    spit("$dir/$n", $content // ('t' x 100));
    utime($NOW - $age * $DAY, $NOW - $age * $DAY, "$dir/$n") or die;
    return $n;
}

# manifest($dir, $age_days, @trees): manifest-<64 hex>.json listing the trees and files outside packages/cnh
sub manifest {
    my ($dir, $age, @trees) = @_;
    my $sha = hex64();
    my $doc = { schema => 'hps-cnh-manifest/1', created_at => 'x', source => { pins => [] },
        files => [ (map { { path => 'hps-system.tar.gz', url => "packages/cnh/$_", sha256 => 'a' x 64, size => 1 } } @trees),
            { path => 'srv/hps-resources/nixos/pin1/node-base/bzImage', url => 'nixos/pin1/node-base/bzImage', sha256 => 'b' x 64, size => 6 },
            { path => 'srv/hps-resources/images/probe.qcow2', url => 'images/probe.qcow2', sha256 => 'c' x 64, size => 5 },
            { path => 'srv/hps-resources/starter/nixos/26.05/manifest.json', url => 'starter/nixos/26.05/manifest.json', sha256 => 'd' x 64, size => 2 } ] };
    my $n = "manifest-$sha.json";
    spit("$dir/$n", encode_json($doc));
    utime($NOW - $age * $DAY, $NOW - $age * $DAY, "$dir/$n") or die;
    return $n;
}


# --- the full scenario
my ($base, $res, $dir) = fixture();
my @log;
my $p = HPS::CnhPublish->new(resources => $res, now => sub { $NOW }, logger => sub { push @log, "$_[0] $_[1]" });
my %n;
$n{t_latest}  = tree($dir, 60);              # listed by latest, which is old
$n{m_latest}  = manifest($dir, 60, $n{t_latest});
spit("$dir/latest", substr($n{m_latest}, 9, 64) . "\n");
$n{t_a}       = tree($dir, 10);
$n{t_a_old}   = tree($dir, 40);              # old, listed by a kept manifest only
$n{m_a}       = manifest($dir, 10, $n{t_a}, $n{t_a_old});
$n{t_young}   = tree($dir, 1);               # young, listed by nothing
$n{t_y}       = tree($dir, 2);
$n{m_young}   = manifest($dir, 1, $n{t_y});
$n{t_b}       = tree($dir, 11);              # old enough, listed only by a manifest that goes
$n{m_b}       = manifest($dir, 11, $n{t_b});
$n{t_x}       = tree($dir, 20);
$n{m_x}       = manifest($dir, 20, $n{t_x});
$n{t_orphan}  = tree($dir, 30);              # listed by nothing
$n{t_unr}     = tree($dir, 30);              # listed only by an unreadable manifest
$n{m_unr}     = 'manifest-' . hex64() . '.json';
spit("$dir/$n{m_unr}", "this is not json {");
utime($NOW - 50 * $DAY, $NOW - 50 * $DAY, "$dir/$n{m_unr}");
my $m_notschema = 'manifest-' . hex64() . '.json';
spit("$dir/$m_notschema", '{"hello":1}');
utime($NOW - 50 * $DAY, $NOW - 50 * $DAY, "$dir/$m_notschema");
# image archives, never pruned
for my $f ('hps-container-abc123.tar', 'hps-container-abc123.tar.sha256') { spit("$dir/$f", 'img'); utime($NOW - 90 * $DAY, $NOW - 90 * $DAY, "$dir/$f") }
# names it does not recognise
for my $f ('notes.txt', 'manifest-short.json', 'hps-system-ZZZ.tar.gz', 'hps-system-' . ('a' x 17) . '.tar.gz', 'manifest-' . ('A' x 64) . '.json', 'manifest-' . ('a' x 64) . '.json.tmp-123') {
    spit("$dir/$f", 'x'); utime($NOW - 90 * $DAY, $NOW - 90 * $DAY, "$dir/$f");
}
make_path("$dir/subdir"); spit("$dir/subdir/hps-system-" . ('b' x 16) . '.tar.gz', 'nested');
# symlinks with candidate names: neither followed nor removed
spit("$base/outside-tree", 'outside');
utime($NOW - 90 * $DAY, $NOW - 90 * $DAY, "$base/outside-tree");
my $link_tree = 'hps-system-' . hex16() . '.tar.gz';
symlink("$base/outside-tree", "$dir/$link_tree") or die;
my $link_man = 'manifest-' . hex64() . '.json';
symlink("$base/outside-tree", "$dir/$link_man") or die;
my $before = listing($dir);
my $expect_bytes = 0;
$expect_bytes += -s "$dir/$n{$_}" for qw(m_b m_x t_b t_x t_orphan t_unr);

my $dry = $p->prune(keep => 2, days => 7, dry_run => 1);
is(listing($dir), $before, 'dry run: nothing is removed');
my $r = $p->prune(keep => 2, days => 7);
# removed: manifests m_b (11 days, outside the newest 2) and m_x; trees t_b, t_x, t_orphan, t_unr
is($r->{manifests_removed}, 2, 'two manifests removed');
is($r->{trees_removed}, 4, 'four trees removed');
is_deeply([sort @{ $r->{removed} }], [sort @n{qw(m_b m_x t_b t_x t_orphan t_unr)}], 'exactly those');
is($r->{bytes}, $expect_bytes, 'the bytes freed are the sizes of the files removed');
for my $k (qw(manifests_removed trees_removed bytes kept_manifests kept_trees unreadable images not_ours)) {
    is($dry->{$k}, $r->{$k}, "the dry run prints the same count: $k");
}
is_deeply([sort @{ $dry->{removed} }], [sort @{ $r->{removed} }], '... and names the same files');
ok($dry->{dry_run} && !$r->{dry_run}, 'the dry run says it is one');
ok(-e "$dir/$n{m_latest}" && -e "$dir/$n{t_latest}", 'latest and what it lists are kept though 60 days old');
ok(-e "$dir/$n{m_a}" && -e "$dir/$n{m_young}", 'the newest N manifests are kept');
ok(-e "$dir/$n{t_a}" && -e "$dir/$n{t_a_old}", 'a tree a kept manifest lists survives though old');
ok(-e "$dir/$n{t_young}" && -e "$dir/$n{t_y}", 'young trees are kept, listed or not');
ok(!-e "$dir/$n{m_b}" && !-e "$dir/$n{m_x}", 'an old manifest outside the newest N is removed');
ok(!-e "$dir/$n{t_b}" && !-e "$dir/$n{t_x}" && !-e "$dir/$n{t_orphan}", 'old trees no kept manifest lists are removed');
ok(-e "$dir/$n{t_unr}" ? 0 : 1, 'a tree only an unreadable manifest lists is not kept by it');
ok(-e "$dir/$n{m_unr}" && -e "$dir/$m_notschema", 'an unreadable manifest is left alone');
is($r->{unreadable}, 2, 'both counted');
ok((grep { /cannot be read/ } @{ $r->{notes} }) == 2, '... with a note each');
ok(-e "$dir/hps-container-abc123.tar" && -e "$dir/hps-container-abc123.tar.sha256", 'image archives and their sha256 are untouched');
is($r->{images}, 2, '... counted');
ok(-e "$dir/latest", 'latest is untouched');
for my $f ('notes.txt', 'manifest-short.json', 'hps-system-ZZZ.tar.gz', 'hps-system-' . ('a' x 17) . '.tar.gz', 'manifest-' . ('A' x 64) . '.json', 'manifest-' . ('a' x 64) . '.json.tmp-123', 'subdir/hps-system-' . ('b' x 16) . '.tar.gz') {
    ok(-e "$dir/$f", "unknown name left alone: $f");
}

ok(-l "$dir/$link_tree" && -l "$dir/$link_man" && slurp("$base/outside-tree") eq 'outside', 'symlinks are neither followed nor removed');
ok($r->{not_ours} >= 8, 'the names it does not recognise are counted as not ours');
ok(-e "$res/nixos/pin1/node-base/bzImage" && -e "$res/images/probe.qcow2" && -e "$res/starter/nixos/26.05/manifest.json", 'files a manifest lists outside packages/cnh are never touched');
my @ev = grep { /HPS-EVENT/ } @log;
is(scalar @ev, 1, 'one event line, for the real run only');
like($ev[0], qr/^info HPS-EVENT pri=info kind=log subject=cnh-publish state=done .*pruned packages\/cnh: manifests=2 trees=4 bytes=\d+$/, 'count and bytes');
ok(!(grep { HPS::Log::is_secret($_) } @log), 'no log line is withheld as a secret');
ok(!(grep { /[0-9a-f]{64}/ } @log), 'no 64-hex run in a log line');
like(HPS::CnhPublish::prune_line($r), qr/^prune: removed 2 manifests and 4 trees, \d+ bytes freed \(kept \d+ manifests, \d+ trees; not ours \d+; unreadable manifests left alone 2\)$/, 'the line');
like(HPS::CnhPublish::prune_line($dry), qr/^prune \(dry run\): would remove 2 manifests and 4 trees, /, 'the dry run line');
my $again = $p->prune(keep => 2, days => 7);
is($again->{manifests_removed} + $again->{trees_removed}, 0, 'a second run has nothing due');
like(HPS::CnhPublish::prune_line($again), qr/^prune: nothing due \(/, 'and says so');

# --- keep 0 and days 0: only latest and what it lists (and what is not ours) remain
{
    my ($b2, $res2, $d2) = fixture();
    my $p2 = HPS::CnhPublish->new(resources => $res2, now => sub { $NOW }, logger => sub { });
    my $t1 = tree($d2, 0); my $m1 = manifest($d2, 0, $t1);
    my $t2 = tree($d2, 1); my $m2 = manifest($d2, 1, $t2);
    spit("$d2/latest", substr($m2, 9, 64) . "\n");
    my $r2 = $p2->prune(keep => 0, days => 0);
    is(listing($d2), join(',', sort ($m2, $t2, 'latest')), 'keep 0, days 0: latest and its tree only');
}

# --- the defaults: newest 5 and 7 days
{
    my ($b2, $res2, $d2) = fixture();
    my $p2 = HPS::CnhPublish->new(resources => $res2, now => sub { $NOW }, logger => sub { });
    my @m = map { my $t = tree($d2, 10 + $_); manifest($d2, 10 + $_, $t) } 0 .. 6;    # 10..16 days old
    my $r2 = $p2->prune;
    is($r2->{manifests_removed}, 2, 'default: the newest 5 of 7 old manifests are kept');
    ok(!-e "$d2/$m[5]" && !-e "$d2/$m[6]" && -e "$d2/$m[4]", '... the two oldest are removed');
    is($r2->{trees_removed}, 2, '... and their trees');
    # younger than 7 days is kept by age alone
    my $t = tree($d2, 6); my $y = manifest($d2, 6, $t);
    my @many = map { manifest($d2, 20 + $_, tree($d2, 20 + $_)) } 0 .. 9;
    my $r3 = $p2->prune;
    ok(-e "$d2/$y" && -e "$d2/$t", 'a manifest and tree 6 days old are kept by the age rule');
}

# --- refusals and usage
{
    my ($b2, $res2, $d2) = fixture();
    my $p2 = HPS::CnhPublish->new(resources => $res2, now => sub { $NOW }, logger => sub { });
    eval { $p2->prune(keep => 'abc') };
    is($@->kind, 'usage', 'keep must be a number');
    eval { $p2->prune(days => '-1') };
    is($@->kind, 'usage', 'days must be a number');
    spit("$d2/latest", "garbage\n");
    my $t = tree($d2, 30); my $m = manifest($d2, 30, $t);
    eval { $p2->prune };
    is($@->kind, 'failed', 'a latest that names no manifest stops the prune');
    ok(-e "$d2/$t" && -e "$d2/$m", '... and nothing was removed');
    my $b3 = tempdir(CLEANUP => 1);
    make_path("$b3/elsewhere", "$b3/res/packages");
    spit("$b3/elsewhere/manifest-" . ('1' x 64) . '.json', '{}');
    symlink("$b3/elsewhere", "$b3/res/packages/cnh") or die;
    eval { HPS::CnhPublish->new(resources => "$b3/res", now => sub { $NOW }, logger => sub { })->prune };
    is($@->kind, 'refused', 'packages/cnh as a symlink is refused');
    ok(-e "$b3/elsewhere/manifest-" . ('1' x 64) . '.json', '... and nothing behind it is touched');
    my $none = HPS::CnhPublish->new(resources => "$b3/nothing", now => sub { $NOW }, logger => sub { })->prune;
    is($none->{manifests_removed} + $none->{trees_removed}, 0, 'no packages/cnh yet: nothing due');
}

# --- the automatic run after a publish (code-only through the tool), --no-prune, and a failing prune
{
    my ($b2, $res2, $d2) = fixture();
    my $sys = "$b2/sys";
    make_path("$sys/scripts");
    spit("$sys/scripts/run-hps.sh", "#!/bin/bash\n");
    my $t = tree($d2, 30); my $m = manifest($d2, 30, $t);
    my $keep_t = tree($d2, 30);
    my $out = qx{perl "$BIN" --code-only --keep 0 --days 7 --resources "$res2" --system "$sys" 2>&1};
    is($? >> 8, 0, 'the publish succeeds') or diag $out;
    like($out, qr/^prune: removed 1 manifests and 2 trees, \d+ bytes freed /m, 'the publish prints one prune line');
    my @lines = split /\n/, $out;
    like($lines[-1], qr/^MANIFEST [0-9a-f]{64} /, 'MANIFEST is still the last line');
    ok(!-e "$d2/$m" && !-e "$d2/$t" && !-e "$d2/$keep_t", 'the old manifest and the old unlisted trees went');
    my ($new) = $out =~ /^MANIFEST ([0-9a-f]{64}) /m;
    ok(-e "$d2/manifest-$new.json", 'the manifest just published is kept');
    # nothing due
    my $out2 = qx{perl "$BIN" --code-only --resources "$res2" --system "$sys" 2>&1};
    like($out2, qr/^prune: nothing due /m, 'nothing due says so');
    # --no-prune
    my $t3 = tree($d2, 30); my $m3 = manifest($d2, 30, $t3);
    my $out3 = qx{perl "$BIN" --code-only --no-prune --resources "$res2" --system "$sys" 2>&1};
    is($? >> 8, 0, '--no-prune: ok');
    unlike($out3, qr/^prune/m, '... no prune line');
    ok(-e "$d2/$m3" && -e "$d2/$t3", '... nothing removed');
    # a prune that fails does not fail the publish
    spit("$d2/latest", "garbage\n");
    my $out4 = qx{perl "$BIN" --code-only --resources "$res2" --system "$sys" 2>&1};
    is($? >> 8, 0, 'a prune failure: the publish still exits 0') or diag $out4;
    like($out4, qr/^prune: not done: .*latest.*\(the publish is not affected\)$/m, '... and says so');
    like($out4, qr/hps-cnh-publish: prune: .*the publish is not affected/, '... and logs it (stderr here)');
    like((split /\n/, $out4)[-1], qr/^MANIFEST /, 'MANIFEST still last');
    # the module: the warning is logged at warning, with hashes cut
    my @wl;
    my $pw = HPS::CnhPublish->new(resources => $res2, system => $sys, logger => sub { push @wl, "$_[0] $_[1]" });
    my $pr = $pw->publish_code_only;
    ok($pr->{sha256}, 'publish_code_only returns the manifest although the prune failed');
    ok($pr->{prune}{error}, '... with the prune error');
    like($wl[0], qr/^warning hps-cnh-publish: prune: /, 'logged at warning');
    ok(!(grep { /[0-9a-f]{64}/ } @wl), 'no 64-hex in the log text');
    # --prune standalone, with the dry run
    unlink "$d2/latest";
    my $t4 = tree($d2, 40); my $m4 = manifest($d2, 40, $t4);
    my $d = qx{perl "$BIN" --prune --dry-run --keep 1 --resources "$res2" 2>&1};
    is($? >> 8, 0, '--prune --dry-run: ok');
    like($d, qr/^would remove manifest-/m, 'lists what it would remove');
    like($d, qr/^prune \(dry run\): would remove /m, 'the counts');
    ok(-e "$d2/$m4" && -e "$d2/$t4", 'the dry run removed nothing');
    my $e = qx{perl "$BIN" --prune --keep 1 --resources "$res2" 2>&1};
    is($? >> 8, 0, '--prune: ok');
    ok(!-e "$d2/$m4" && !-e "$d2/$t4", 'it removed them');
    qx{perl "$BIN" --prune --code-only --resources "$res2" 2>&1};
    is($? >> 8, 2, '--prune with --code-only is usage');
    qx{perl "$BIN" --dry-run --code-only --resources "$res2" 2>&1};
    is($? >> 8, 2, '--dry-run without --prune is usage');
    qx{perl "$BIN" --prune --keep x --resources "$res2" 2>&1};
    is($? >> 8, 2, 'a bad --keep is usage');
    like(qx{perl "$BIN" --help 2>&1}, qr/--prune \[--keep N\] \[--days D\] \[--dry-run\]/, '--help names it');
}

done_testing;
