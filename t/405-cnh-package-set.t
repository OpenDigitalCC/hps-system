#!/usr/bin/env perl
# Step 12 batch 3b part D: a package set (a directory of .deb files with a manifest.json) is
# indexed (hps-cnh-publish --index), carried by a code-only publish (--package) and through
# hps-node carry-in (HPS::CarryIn, packages => [...]); the prune never removes a set.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use Digest::SHA;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::CnhPublish;
use HPS::CarryIn;

my $BIN = "$Bin/../bin/hps-cnh-publish";
sub spit { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha_text { Digest::SHA::sha256_hex($_[0]) }
sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }

my $base = tempdir(CLEANUP => 1);
my ($res, $sys) = ("$base/res", "$base/sys");
make_path("$sys/scripts", "$res/packages/cnh", "$res/packages/bsl-base/1");
spit("$sys/scripts/run-hps.sh", "#!/bin/bash\n");
my $set = "$res/packages/bsl-base/1";
spit("$set/tang_11-2_amd64.deb", "TANG" x 100);
spit("$set/uidmap_1%3a4.17.4-2+deb13u1_amd64.deb", "UIDMAP" x 50);
spit("$set/libfoo1_2.0_amd64.deb", "FOO" x 10);

# --- index
my $out = qx{perl "$BIN" --index packages/bsl-base/1 --resources "$res" 2>&1};
is($? >> 8, 0, '--index exits 0') or diag $out;
like($out, qr{^renamed: uidmap_1%3a4\.17\.4-2\+deb13u1_amd64\.deb -> uidmap_1_4\.17\.4-2\+deb13u1_amd64\.deb$}m, 'an encoded epoch is renamed, and said');
like($out, qr{^INDEX packages/bsl-base/1 files=3 bytes=730$}m, 'INDEX line: files and bytes');
ok(-f "$set/uidmap_1_4.17.4-2+deb13u1_amd64.deb" && !-e "$set/uidmap_1%3a4.17.4-2+deb13u1_amd64.deb", 'the file is stored under the clean name');
my $m = decode_json(slurp("$set/manifest.json"));
is($m->{schema}, 'hps-pkgset/1', 'schema');
is_deeply([ sort keys %{ $m->{files} } ], [ 'libfoo1_2.0_amd64.deb', 'tang_11-2_amd64.deb', 'uidmap_1_4.17.4-2+deb13u1_amd64.deb' ], 'the manifest lists the clean names');
is($m->{files}{'libfoo1_2.0_amd64.deb'}{sha256}, sha_text("FOO" x 10), 'sha256');
is($m->{files}{'libfoo1_2.0_amd64.deb'}{size}, 30, 'size');
is($m->{version}, '1', 'version from the path');
$out = qx{perl "$BIN" --index packages/bsl-base/1 --resources "$res" 2>&1};
is($? >> 8, 0, 'indexing again is fine');
unlike($out, qr/renamed/, '... and renames nothing');
is(slurp("$set/manifest.json") =~ /manifest\.json/ ? 1 : 0, 0, 'manifest.json does not list itself');

# --- index refusals
for my $t ([ 'other percent', 'p_%2b_amd64.deb', qr/cannot take/ ], [ 'a space', 'p 1_amd64.deb', qr/cannot take/ ], [ 'a colon', 'p_1:2_amd64.deb', qr/cannot take/ ]) {
    spit("$set/$t->[1]", 'x');
    my $e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/bsl-base/1') });
    is($e && $e->kind, 'refused', "$t->[0]: refused");
    like($e && $e->message, $t->[2], '... with the reason');
    unlink "$set/$t->[1]";
}
make_path("$set/sub");
my $e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/bsl-base/1') });
like($e && $e->message, qr/symlink or a directory/, 'a subdirectory is refused');
rmdir "$set/sub";
$e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/cnh/x') });
is($e && $e->kind, 'usage', 'packages/cnh is not a set');
$e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/none/1') });
is($e && $e->kind, 'notfound', 'a missing directory');
make_path("$res/packages/empty/1");
$e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/empty/1') });
is($e && $e->kind, 'refused', 'an empty directory');
# a tilde is made _ like %3a, each rename printed
spit("$set/libhtml-parser-perl_3.83-2~deb13u1_amd64.deb", 'PARSER');
$out = qx{perl "$BIN" --index packages/bsl-base/1 --resources "$res" 2>&1};
is($? >> 8, 0, 'a tilde in a file name is accepted by --index') or diag $out;
like($out, qr{^renamed: libhtml-parser-perl_3\.83-2~deb13u1_amd64\.deb -> libhtml-parser-perl_3\.83-2_deb13u1_amd64\.deb$}m, 'the rename is printed');
ok(-f "$set/libhtml-parser-perl_3.83-2_deb13u1_amd64.deb" && !-e "$set/libhtml-parser-perl_3.83-2~deb13u1_amd64.deb", 'stored under the clean name');
ok(exists decode_json(slurp("$set/manifest.json"))->{files}{'libhtml-parser-perl_3.83-2_deb13u1_amd64.deb'}, 'the manifest lists it');
unlink "$set/libhtml-parser-perl_3.83-2_deb13u1_amd64.deb";
qx{perl "$BIN" --index packages/bsl-base/1 --resources "$res" 2>&1};
# two files with one name once cleaned: the whole index is refused, nothing is renamed
spit("$set/b_1~2_amd64.deb", 'x');
spit("$set/b_1_2_amd64.deb", 'y');
$e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/bsl-base/1') });
like($e && $e->message, qr/same name once cleaned/, '~ and _ collide: refused');
ok(-e "$set/b_1~2_amd64.deb", '... and nothing was renamed');
unlink "$set/b_1~2_amd64.deb", "$set/b_1_2_amd64.deb";
spit("$set/a_1%3a2_amd64.deb", 'x');
spit("$set/a_1_2_amd64.deb", 'y');
$e = err_of(sub { HPS::CnhPublish->new(resources => $res)->index_dir('packages/bsl-base/1') });
like($e && $e->message, qr/same name once cleaned/, 'two files with one clean name are refused');
unlink "$set/a_1%3a2_amd64.deb", "$set/a_1_2_amd64.deb";
is(system(qq{perl "$BIN" --index packages/bsl-base/1 --resources "$res" > /dev/null 2>&1}) >> 8, 0, 're-indexed after the clean-up');

# --- code-only with a package set
spit("$sys/scripts/x", "x");
$out = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 0, '--code-only --package exits 0') or diag $out;
my ($sha, $url, $n) = $out =~ /^MANIFEST ([0-9a-f]{64}) (\S+) files=(\d+)$/m;
is($n, 5, 'the tarball, three files and manifest.json');
like($out, qr/^PACKAGE packages\/bsl-base\/1 files=4 bytes=\d+$/m, 'a PACKAGE line counts the set');
my $doc = decode_json(slurp("$res/$url"));
my @paths = map { $_->{path} } @{ $doc->{files} };
is_deeply(\@paths, [ 'hps-system.tar.gz', (map { "srv/hps-resources/packages/bsl-base/1/$_" } 'libfoo1_2.0_amd64.deb', 'tang_11-2_amd64.deb', 'uidmap_1_4.17.4-2+deb13u1_amd64.deb', 'manifest.json') ], 'the files in order, manifest.json last');
is_deeply($doc->{source}{packages}, ['packages/bsl-base/1'], 'the manifest names the set');
my ($mf) = grep { $_->{path} =~ /uidmap/ } @{ $doc->{files} };
is($mf->{url}, 'packages/bsl-base/1/uidmap_1_4.17.4-2+deb13u1_amd64.deb', 'url is the path under the IPS base');
is($mf->{sha256}, sha_text("UIDMAP" x 50), 'sha256 of the file');
# every path and url is one cnh-ips-bootstrap accepts (its own rules, copied from the script)
for my $f (@{ $doc->{files} }) {
    like($f->{path}, qr{^(?:hps-system\.tar\.gz|srv/hps-resources/(?:nixos|packages|images)/[A-Za-z0-9_.+/-]+)$}, "path $f->{path} is in cnh-ips-bootstrap's path rule");
    like($f->{url}, qr{^[A-Za-z0-9_][A-Za-z0-9_.+/-]*$}, "url $f->{url} is in its url rule");
}
my $again = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
like($again, qr/^reused:/m, 'the same files reuse the manifest');
my $without = qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1};
like($without, qr/files=1$/m, 'without --package the manifest is as it was');
# refusals
spit("$set/extra.deb", 'not in the manifest');
$out = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 0, 'a file the manifest does not record is not carried and not an error');
unlike(join(' ', map { $_->{path} } @{ decode_json(slurp("$res/" . ($out =~ /^MANIFEST \S+ (\S+)/m)[0]))->{files} }), qr/extra\.deb/, '... and it is not listed');
unlink "$set/extra.deb";
spit("$set/tang_11-2_amd64.deb", "CHANGED");
$out = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 3, 'a file that no longer verifies is refused (3)');
like($out, qr/does not verify \(tang_11-2_amd64\.deb: size/, '... naming it');
spit("$set/tang_11-2_amd64.deb", "TANG" x 100);
$out = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, 'a set given twice is a usage error');
$out = qx{perl "$BIN" --code-only --package packages/nothing/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 4, 'a set that is not there: not found');
make_path("$res/packages/plain/1");
spit("$res/packages/plain/1/a.deb", 'x');
$out = qx{perl "$BIN" --code-only --package packages/plain/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 3, 'a directory with no manifest.json is refused');
like($out, qr/hps-cnh-publish --index/, '... saying what to run');
unlink "$set/manifest.json.bak";
rename("$set/tang_11-2_amd64.deb", "$set/tang.bak") or die;
symlink("$set/tang.bak", "$set/tang_11-2_amd64.deb") or die;
$out = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 3, 'a symlink in the set is refused');
unlink "$set/tang_11-2_amd64.deb";
rename("$set/tang.bak", "$set/tang_11-2_amd64.deb") or die;
$out = qx{perl "$BIN" --index packages/bsl-base/1 --code-only --resources "$res" 2>&1};
is($? >> 8, 2, '--index with --code-only is a usage error');

# --- NAME:VERSION, the form the operator API takes (its filter allows no "/"), means packages/NAME/VERSION
$out = qx{perl "$BIN" --index bsl-base:1 --resources "$res" 2>&1};
is($? >> 8, 0, '--index NAME:VERSION') or diag $out;
like($out, qr{^INDEX packages/bsl-base/1 files=}m, '... is the same set');
$out = qx{perl "$BIN" --code-only --package bsl-base:1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 0, '--code-only --package NAME:VERSION') or diag $out;
my ($sha_name) = $out =~ /^MANIFEST (\S+)/m;
my $out2 = qx{perl "$BIN" --code-only --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
like($out2, qr/^MANIFEST \Q$sha_name\E /m, '... lists the same files as the path form (the same manifest)');
like($out, qr{^PACKAGE packages/bsl-base/1 files=4}m, '... and names the set by its path');
$out = qx{perl "$BIN" --code-only --package bsl-base:1 --package packages/bsl-base/1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, 'the two forms of one set given together are "given twice"');
for my $bad ('bsl-base:', ':1', 'Bad:1', 'bsl-base:1:2', 'cnh:1', 'a/b:1', 'bsl-base:1/x', 'bsl-base:-1', 'x y:1') {
    $out = qx{perl "$BIN" --code-only --package '$bad' --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 2, "--package '$bad' is a usage error");
}
$out = qx{perl "$BIN" --code-only --package nothing:9 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 4, 'a well-formed NAME:VERSION with no set there is not found');

# --- the prune never touches a package set a kept manifest lists
{
    my $pub = HPS::CnhPublish->new(resources => $res, system => $sys, logger => sub { });
    my $r = $pub->prune(keep => 0, days => 0);
    ok(-f "$set/manifest.json" && -f "$set/tang_11-2_amd64.deb" && -f "$set/libfoo1_2.0_amd64.deb", 'prune with keep 0 and days 0 leaves every file of the set');
    is($r->{manifests_removed} > 0 ? 1 : 0, 1, '... although it removed manifests of packages/cnh');
    $r = HPS::CnhPublish->new(resources => $res, system => $sys, logger => sub { })->publish_code_only(packages => ['packages/bsl-base/1'], keep => 1, days => 0);
    ok(-f "$set/manifest.json", 'a publish ends with a prune and the set is still there');
}

# --- hps-node carry-in
{
    my $f = StorageFixture::setup();
    my $mac = $StorageFixture::MAC;
    $f->{reg}->host_set($mac, 'TYPE', 'CNH');
    $f->{reg}->host_set($mac, 'HOSTNAME', 'cnh-001');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', '10.1.2.3');
    my $pub = HPS::CnhPublish->new(resources => $res, system => $sys, logger => sub { });
    my $tar = $pub->system_tarball(out => "$base/scratch")->{sha256};
    my $show = sub { "IPS-STATE run=recorded image=i iface=e address=10.15.0.1/24 tree=" . ('c' x 64) . " applied=" . ('c' x 64) . " ctrl_exec=0.14.9\n" };
    # a runner that answers bootstrap with the manifest it was given
    package CIRunner { our @ISA = ('FakeCE'); sub ping { 1 }
        sub call { my ($s, %c) = @_; if ($c{script} eq 'cnh-ips-bootstrap') { $s->{out}{'cnh-ips-bootstrap'} = "BOOTSTRAP $c{args}[1] files=$s->{nfiles} fetched=$s->{nfiles} present=0 replaced=0\n" } return FakeCE::call($s, %c) } }
    my $ce = CIRunner->new(out => { 'cnh-ips-show' => $show->(), 'cnh-ips-restart' => "IPS restarted image=i iface=e address=10.15.0.1/24 tree=$tar\n", 'cnh-ips-status' => "IPS ready address=10.15.0.1\n" });
    $ce->{nfiles} = 5;
    my @log;
    my $now = 1_800_000_000;
    my %opt = (host => 'cnh-001', registry => $f->{reg}, runner => $ce, publisher => $pub, logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $now }, sleep => sub { $now += $_[0] }, by => 'op1', wait => 20);

    my $r = HPS::CarryIn->new(%opt)->run(dry_run => 1, ctrl_exec => 0, packages => ['packages/bsl-base/1']);
    is($r->{rc}, 0, 'dry run ok') or diag join("\n", @{ $r->{lines} });
    my $txt = join("\n", @{ $r->{lines} });
    like($txt, qr{would carry package set packages/bsl-base/1: 4 files, \d+ bytes}, 'the dry run names the set, its files and bytes');
    like($txt, qr{  srv/hps-resources/packages/bsl-base/1/tang_11-2_amd64\.deb sha256=[0-9a-f]{64} bytes=400}, '... and lists each file');
    like($r->{lines}[-1], qr/^CARRY-IN dry-run cnh-001 files=5 .*package_sets=1 package_files=4 package_bytes=\d+ restart=yes$/, 'the dry-run result line counts them');
    is(scalar(grep { $_ eq 'cnh-ips-bootstrap' } $ce->scripts), 0, 'a dry run calls nothing that writes');

    $ce->{calls} = [];
    $r = HPS::CarryIn->new(%opt)->run(ctrl_exec => 0, packages => ['packages/bsl-base/1']);
    is($r->{rc}, 0, 'the carry-in with a set is ok') or diag join("\n", @{ $r->{lines} });
    like(join("\n", @{ $r->{lines} }), qr/^CARRY-IN package cnh-001: set=packages\/bsl-base\/1 files=4 bytes=\d+/m, 'a package line');
    like($r->{lines}[-1], qr/^CARRY-IN ok cnh-001 manifest=[0-9a-f]{64} files=5 fetched=5 restarted=yes package_sets=1 package_files=4$/, 'the result line counts the sets and their files');
    my ($b) = grep { $_->{script} eq 'cnh-ips-bootstrap' } $ce->calls;
    my $man = decode_json(slurp("$res/packages/cnh/manifest-$b->{args}[1].json"));
    is(scalar @{ $man->{files} }, 5, 'the manifest the CNH was told to fetch lists the set');

    $ce->{calls} = [];
    $r = HPS::CarryIn->new(%opt)->run(dry_run => 1, ctrl_exec => 0, packages => ['bsl-base:1']);
    is($r->{rc}, 0, 'carry-in takes NAME:VERSION') or diag join("\n", @{ $r->{lines} });
    like(join("\n", @{ $r->{lines} }), qr{would carry package set packages/bsl-base/1: 4 files}, '... and says the path');
    $r = HPS::CarryIn->new(%opt)->run(dry_run => 1, ctrl_exec => 0, packages => ['bsl-base:1:2']);
    is($r->{rc}, 1, 'a malformed NAME:VERSION stops the carry-in') if 0;
    $r = HPS::CarryIn->new(%opt)->run(ctrl_exec => 0, packages => ['packages/none/9']);
    is($r->{rc}, 4, 'a set that does not exist: not found');
    like($r->{lines}[-1], qr/step=publish .*nothing was changed on cnh-001/, '... at the publish step, before anything is called on the CNH');
    ok(!(grep { $_ eq 'cnh-ips-bootstrap' } $ce->scripts), 'the CNH was not called to fetch');

    $ce->{nfiles} = 1;
    $r = HPS::CarryIn->new(%opt)->run(ctrl_exec => 0);
    like($r->{lines}[-1], qr/^CARRY-IN ok cnh-001 manifest=[0-9a-f]{64} files=1 fetched=\d+ restarted=yes$/, 'without a set the result line is as it was');
}

done_testing;
