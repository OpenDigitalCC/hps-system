#!/usr/bin/env perl
# hps-bootstrap image-export and image-import: the layer image (bootstrap/<12 hex>/) and the boot server container archive
# (packages/cnh/hps-container-<id>.tar and .sha256) as the package sets packages/bsl-image/<version>/ and packages/ips-image/<id>/,
# and back on the boot server that receives them by carry-in. Fixtures: a fake published image of a few bytes per file and a fake
# archive; the "carry" is a copy of the two sets from one resources tree to the other.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use Digest::SHA qw(sha256_hex);
use JSON::PP;
use HPS::Registry;
use HPS::Bootstrap::ImageSet;
use HPS::CnhPublish;

my $root = tempdir('bimgset.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_BOOTSTRAP_NO_SYSLOG} = 1;
$ENV{HPS_NODE_NO_SYSLOG} = 1;
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');

sub spew { my ($f, $t) = @_; make_path($f =~ m{^(.*)/[^/]+$}); open(my $h, '>', $f) or die "$f: $!"; print {$h} $t; close $h }
sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or die "$f: $!"; local $/; my $t = <$h>; close $h; return $t }
sub ino { return (stat $_[0])[1] }

my $VER1 = 'a1b2c3d4e5f6';
my $VER2 = '0123456789ab';
my $ID1  = 'cafe0001';
my $ID2  = 'cafe0002';

# make_image($res, $version, $mtime): a published image of a few bytes per file
sub make_image {
    my ($res, $v, $mtime) = @_;
    my $d = "$res/bootstrap/$v";
    my %c = (vmlinuz => "kernel $v", initrd => "initrd $v", 'rootfs.squashfs' => "rootfs $v" . ('x' x 100), 'packages.list' => "pkg\t1\tamd64\n");
    spew("$d/$_", $c{$_}) for keys %c;
    my %files = map { ($_ => { size => length $c{$_}, sha256 => sha256_hex($c{$_}) }) } keys %c;
    my $m = JSON::PP->new->canonical->pretty->encode({ schema => 'hps-bootstrap/1', version => $v, files => \%files });
    spew("$d/manifest.json", $m);
    $c{'manifest.json'} = $m;
    spew("$d/SHA256SUMS", join('', map { sha256_hex($c{$_}) . "  $_\n" } qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json)));
    utime($mtime, $mtime, "$d/manifest.json");
    return $d;
}

sub make_archive {
    my ($res, $id, $mtime) = @_;
    my $body = "docker archive $id";
    my $f = "$res/packages/cnh/hps-container-$id.tar";
    spew($f, $body);
    spew("$f.sha256", sha256_hex($body) . "  hps-container-$id.tar\n");
    utime($mtime, $mtime, $f);
    return $f;
}

sub cli {
    my ($res, @a) = @_;
    local $ENV{HPS_RESOURCES} = $res;
    my $rc = system("$^X $Bin/../bin/hps-bootstrap @a > $root/out 2> $root/err < /dev/null");
    return ($rc >> 8, slurp("$root/out"), slurp("$root/err"));
}

my $outer = "$root/outer";
my $inner = "$root/inner";
make_path("$outer/bootstrap", "$outer/packages/cnh", "$inner");
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');

# ---- nothing published: not found
my ($rc, $out, $err) = cli($outer, 'image-export');
is($rc, 4, 'export with no published image is exit 4');
like($err, qr/no bootstrap image is published/, '... and says so');
make_image($outer, $VER1, 1000);
($rc, $out, $err) = cli($outer, 'image-export');
is($rc, 4, 'export with no archive is exit 4');
like($err, qr/no container image archive is published/, '... and says so');

# ---- usage
($rc) = cli($outer, 'image-export', '--image', 'nothex');
is($rc, 2, '--image that is not 12 hex digits is a usage error');
($rc) = cli($outer, 'image-export', '--archive', 'XYZ');
is($rc, 2, '--archive that is not hex is a usage error');
($rc) = cli($outer, 'image-export', 'extra');
is($rc, 2, 'an argument is a usage error');
($rc) = cli($outer, 'image-import', '--image', $VER1);
is($rc, 2, 'image-import takes only --apply');

# ---- export: the newest of two images and of two archives is the default
make_image($outer, $VER2, 2000);
make_archive($outer, $ID1, 1000);
make_archive($outer, $ID2, 2000);
($rc, $out, $err) = cli($outer, 'image-export');
is($rc, 0, 'export dry run exits 0') or diag $err;
like($out, qr/^set bsl-image:\Q$VER2\E packages\/bsl-image\/\Q$VER2\E files=6 bytes=\d+ \(would create\)$/m, 'the newest image is the default, six files');
like($out, qr/^set ips-image:\Q$ID2\E packages\/ips-image\/\Q$ID2\E files=2 bytes=\d+ \(would create\)$/m, 'the newest archive is the default, two files');
like($out, qr/^carry bsl-image:\Q$VER2\E ips-image:\Q$ID2\E$/m, 'the two tokens to carry are printed');
like($out, qr/^hps-cnh-publish --code-only --package bsl-image:\Q$VER2\E --package ips-image:\Q$ID2\E$/m, 'and the publish command');
like($out, qr/^  image-manifest\.json\b/m, 'the image\'s manifest.json travels as image-manifest.json');
like($out, qr/dry run: nothing was written/, 'a dry run says so');
ok(!-e "$outer/packages/bsl-image" && !-e "$outer/packages/ips-image", 'a dry run writes nothing');

# ---- export: --image and --archive
($rc, $out) = cli($outer, 'image-export', '--image', $VER1, '--archive', $ID1);
like($out, qr/^carry bsl-image:\Q$VER1\E ips-image:\Q$ID1\E$/m, '--image and --archive choose the sets');
($rc, $out, $err) = cli($outer, 'image-export', '--image', 'ffffffffffff');
is($rc, 4, 'an image that is not published is exit 4');
($rc, $out, $err) = cli($outer, 'image-export', '--archive', 'beef');
is($rc, 4, 'an archive that is not published is exit 4');

# ---- export --apply
($rc, $out, $err) = cli($outer, 'image-export', '--apply');
is($rc, 0, 'export --apply exits 0') or diag $err;
like($out, qr/\(created\)/, 'the sets are created');
unlike($out, qr/dry run/, 'and it is not called a dry run');
my $s1 = "$outer/packages/bsl-image/$VER2";
my $s2 = "$outer/packages/ips-image/$ID2";
ok(-f "$s1/manifest.json" && -f "$s2/manifest.json", 'each set has a manifest.json');
for my $f (qw(vmlinuz initrd rootfs.squashfs packages.list SHA256SUMS)) {
    is(slurp("$s1/$f"), slurp("$outer/bootstrap/$VER2/$f"), "bsl-image: $f is the image's, byte for byte");
}
is(slurp("$s1/image-manifest.json"), slurp("$outer/bootstrap/$VER2/manifest.json"), 'bsl-image: image-manifest.json is the image\'s manifest.json');
is(ino("$s1/rootfs.squashfs"), ino("$outer/bootstrap/$VER2/rootfs.squashfs"), 'the files are hard links where the filesystem allows');
is(ino("$s2/hps-container-$ID2.tar"), ino("$outer/packages/cnh/hps-container-$ID2.tar"), '... for the archive too');
my $m = decode_json(slurp("$s1/manifest.json"));
is($m->{schema}, 'hps-pkgset/1', 'the manifest is a package set record');
is_deeply([ sort keys %{ $m->{files} } ], [ sort qw(vmlinuz initrd rootfs.squashfs packages.list SHA256SUMS image-manifest.json) ], 'it records every file under its own name');
is($m->{files}{vmlinuz}{sha256}, sha256_hex("kernel $VER2"), '... with its sha256');
$m = decode_json(slurp("$s2/manifest.json"));
is_deeply([ sort keys %{ $m->{files} } ], [ "hps-container-$ID2.tar", "hps-container-$ID2.tar.sha256" ], 'the archive set records the archive and its .sha256');
{
    my $pub = HPS::CnhPublish->new(resources => $outer);
    my @e = $pub->set_entries("packages/bsl-image/$VER2");
    is(scalar @e, 7, 'hps-cnh-publish --package takes the image set: six files and manifest.json');
    @e = $pub->package_entries("ips-image:$ID2");
    is(scalar @e, 3, '... and the archive set: two files and manifest.json');
}

# ---- export again: unchanged
($rc, $out) = cli($outer, 'image-export', '--apply');
is($rc, 0, 'a second export exits 0');
my @u = $out =~ /\(unchanged\)/g;
is(scalar @u, 2, 'both sets are unchanged');
($rc, $out) = cli($outer, 'image-export');
@u = $out =~ /\(unchanged\)/g;
is(scalar @u, 2, 'and a dry run says unchanged too');

# ---- export: a set that differs is refused, and so is a source that does not verify
{
    my $f = "$s1/vmlinuz";
    my $keep = slurp($f);
    unlink $f;
    spew($f, 'other kernel');
    ($rc, $out, $err) = cli($outer, 'image-export', '--apply');
    is($rc, 3, 'a set whose file differs from the image is refused');
    like($err, qr/vmlinuz differs/, '... naming the file');
    unlink $f;
    link("$outer/bootstrap/$VER2/vmlinuz", $f) or die;
    ($rc) = cli($outer, 'image-export', '--apply');
    is($rc, 0, 'restored, it is unchanged again');
    spew("$s1/stray.txt", 'x');
    ($rc, $out, $err) = cli($outer, 'image-export', '--apply');
    is($rc, 3, 'a file in the set that is not part of the image is refused');
    like($err, qr/stray\.txt/, '... naming it');
    unlink "$s1/stray.txt";
}
{
    my $f = "$outer/bootstrap/$VER1/rootfs.squashfs";
    my $keep = slurp($f);
    unlink $f;
    spew($f, 'tampered' . ('y' x 100));
    ($rc, $out, $err) = cli($outer, 'image-export', '--image', $VER1, '--apply');
    is($rc, 3, 'an image that does not verify is refused');
    like($err, qr/bootstrap\/\Q$VER1\E does not verify/, '... naming it');
    ok(!-e "$outer/packages/bsl-image/$VER1", 'and no set is made');
    unlink $f;
    spew($f, $keep);
}
{
    my $f = "$outer/packages/cnh/hps-container-$ID1.tar";
    my $keep = slurp($f);
    unlink $f;
    spew($f, 'not the archive');
    ($rc, $out, $err) = cli($outer, 'image-export', '--archive', $ID1);
    is($rc, 3, 'an archive that differs from its .sha256 is refused');
    like($err, qr/sha256 differs from its \.sha256/, '... saying so');
    unlink $f;
    spew($f, $keep);
}

# the names index_dir keeps
ok(HPS::Bootstrap::ImageSet::_name_kept($_), "$_ is kept by hps-cnh-publish --index") for qw(vmlinuz initrd rootfs.squashfs packages.list SHA256SUMS image-manifest.json hps-container-cafe0002.tar hps-container-cafe0002.tar.sha256);
ok(!HPS::Bootstrap::ImageSet::_name_kept($_), "$_ would be renamed or refused by it") for ('manifest.json', 'a~b', 'a%3ab', 'a b', 'x.part');

# ---- the carry: the two sets as hps-node carry-in leaves them under the inner boot server's resources
make_path("$inner/packages/bsl-image", "$inner/packages/ips-image");
system('cp', '-R', $s1, "$inner/packages/bsl-image/$VER2") == 0 or die;
system('cp', '-R', $s2, "$inner/packages/ips-image/$ID2") == 0 or die;

# ---- import: dry run, apply, unchanged
($rc, $out, $err) = cli($inner, 'image-import');
is($rc, 0, 'import dry run exits 0') or diag $err;
like($out, qr/^bootstrap\/\Q$VER2\E\/ files=6 bytes=\d+ from packages\/bsl-image\/\Q$VER2\E \(would place\)$/m, 'it would place the image');
like($out, qr/^packages\/cnh\/hps-container-\Q$ID2\E\.tar files=2 bytes=\d+ from packages\/ips-image\/\Q$ID2\E \(would place\)$/m, 'and the archive');
like($out, qr/dry run: nothing was placed/, 'a dry run says so');
ok(!-e "$inner/bootstrap" && !-e "$inner/packages/cnh", 'a dry run places nothing');

($rc, $out, $err) = cli($inner, 'image-import', '--apply');
is($rc, 0, 'import --apply exits 0') or diag $err;
like($out, qr/\(placed\)/, 'both are placed');
for my $f (qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json SHA256SUMS)) {
    is(slurp("$inner/bootstrap/$VER2/$f"), slurp("$outer/bootstrap/$VER2/$f"), "bootstrap/$VER2/$f is the image's, byte for byte");
}
is(ino("$inner/bootstrap/$VER2/rootfs.squashfs"), ino("$inner/packages/bsl-image/$VER2/rootfs.squashfs"), 'the placed image is hard linked to the set');
ok(!-e "$inner/bootstrap/$VER2/image-manifest.json", 'image-manifest.json is manifest.json in place');
is_deeply([ sort map { s{.*/}{}r } glob("$inner/bootstrap/$VER2/*") ], [ sort qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json SHA256SUMS) ], 'the directory holds the six files of an image and nothing else');
is_deeply([ grep { /^\./ } map { s{.*/}{}r } glob("$inner/bootstrap/.[a-z]*") ], [], 'no temporary directory is left');
is(slurp("$inner/packages/cnh/hps-container-$ID2.tar"), slurp("$outer/packages/cnh/hps-container-$ID2.tar"), 'the archive is in packages/cnh');
is(slurp("$inner/packages/cnh/hps-container-$ID2.tar.sha256"), slurp("$outer/packages/cnh/hps-container-$ID2.tar.sha256"), 'with its .sha256');
{
    # the way the layer reads them: the newest published image, and the archive with a sha256
    require HPS::Bootstrap::Deploy;
    my $d = HPS::Bootstrap::Deploy->new(resources => $inner, registry => 1, runner => 1);
    is($d->published(undef), $VER2, 'deploy would use the imported image');
    my @a = $d->archives;
    is($a[0][0], $ID2, 'ips-image finds the imported archive');
    is($a[0][2], sha256_hex("docker archive $ID2"), '... with its sha256');
}
($rc, $out) = cli($inner, 'image-list', '--json');
is($rc, 0, 'image-list exits 0');
is(decode_json($out)->{images}[0]{id}, $VER2, 'image-list shows an imported image as any other');
($rc, $out) = cli($inner, 'image-import', '--apply');
is($rc, 0, 'a second import exits 0');
my @un = $out =~ /\(unchanged\)/g;
is(scalar @un, 2, 'both are unchanged');

# ---- prune: removing the image leaves the set whole (hard links are names of the same bytes), and a re-import puts it back
($rc, $out, $err) = cli($outer, 'image-export', '--image', $VER1, '--archive', $ID2, '--apply');
is($rc, 0, 'the older image is exported') or diag $err;
system('cp', '-R', "$outer/packages/bsl-image/$VER1", "$inner/packages/bsl-image/$VER1") == 0 or die;
($rc, $out, $err) = cli($inner, 'image-import', '--apply');
is($rc, 0, 'a second image is imported') or diag $err;
utime(1000, 1000, "$inner/bootstrap/$VER1/manifest.json");
utime(2000, 2000, "$inner/bootstrap/$VER2/manifest.json");
my $before = slurp("$inner/packages/bsl-image/$VER1/rootfs.squashfs");
($rc, $out, $err) = cli($inner, 'image-prune', '--keep', 0, '--apply');
is($rc, 0, 'image-prune --apply exits 0') or diag $err;
like($out, qr/deleted\s+\Q$VER1\E/, 'the older image is pruned');
ok(!-e "$inner/bootstrap/$VER1", 'bootstrap/<old> is gone');
is(slurp("$inner/packages/bsl-image/$VER1/rootfs.squashfs"), $before, 'the set file that was hard linked to it is whole');
{
    my $bad = HPS::Starter->new(resources => $inner)->check_files("$inner/packages/bsl-image/$VER1", decode_json(slurp("$inner/packages/bsl-image/$VER1/manifest.json"))->{files});
    is_deeply($bad, [], 'and the set still verifies against its manifest.json');
}
($rc, $out) = cli($inner, 'image-import', '--apply');
like($out, qr/^bootstrap\/\Q$VER1\E\/ .*\(placed\)$/m, 'a pruned image is placed again from its set');
like($out, qr/^bootstrap\/\Q$VER2\E\/ .*\(unchanged\)$/m, 'the one in place is unchanged');

# ---- import: refusals
{
    my $r2 = "$root/inner2";
    make_path($r2);
    ($rc, $out, $err) = cli($r2, 'image-import');
    is($rc, 4, 'no set held is exit 4');
    like($err, qr/no package set/, '... and says so');

    # a set whose file was changed after the carry
    make_path("$r2/packages/bsl-image", "$r2/packages/ips-image");
    system('cp', '-R', $s1, "$r2/packages/bsl-image/$VER2") == 0 or die;
    system('cp', '-R', $s2, "$r2/packages/ips-image/$ID2") == 0 or die;
    unlink "$r2/packages/bsl-image/$VER2/initrd";
    spew("$r2/packages/bsl-image/$VER2/initrd", "initrd $VER2");    # the same size, the same bytes: restored
    ($rc) = cli($r2, 'image-import');
    is($rc, 0, 'a set restored to the same bytes verifies');
    unlink "$r2/packages/bsl-image/$VER2/initrd";
    spew("$r2/packages/bsl-image/$VER2/initrd", "XXXXXX $VER2");
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'a set with a changed file is refused');
    like($err, qr/initrd: sha256 differs from the manifest/, '... by the checker of the manifest');
    ok(!-e "$r2/bootstrap" && !-e "$r2/packages/cnh", 'and nothing is placed, not even the good archive');
    unlink "$r2/packages/bsl-image/$VER2/initrd";
    spew("$r2/packages/bsl-image/$VER2/initrd", "initrd $VER2");

    # an incomplete set: no manifest.json
    rename("$r2/packages/ips-image/$ID2/manifest.json", "$r2/manifest.json.aside") or die;
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'a set with no manifest.json is refused');
    like($err, qr/has no manifest\.json/, '... saying so');
    ok(!-e "$r2/bootstrap", 'nothing is placed');
    rename("$r2/manifest.json.aside", "$r2/packages/ips-image/$ID2/manifest.json") or die;

    # a stray file
    spew("$r2/packages/ips-image/$ID2/extra.txt", 'x');
    ($rc, $out, $err) = cli($r2, 'image-import');
    is($rc, 3, 'a file the manifest does not record is refused');
    like($err, qr/extra\.txt/, '... naming it');
    unlink "$r2/packages/ips-image/$ID2/extra.txt";

    # a version in place with other content
    spew("$r2/bootstrap/$VER2/rootfs.squashfs", 'a different image');
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'a version in place that is incomplete or differs is refused');
    like($err, qr/bootstrap\/\Q$VER2\E/, '... naming it');
    ok(!-e "$r2/packages/cnh", 'and the archive is not placed either');
    remove_tree("$r2/bootstrap");
    make_image($r2, $VER2, 1000);
    spew("$r2/bootstrap/$VER2/vmlinuz", 'a different kernel');
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'a complete image of the same version with other bytes is refused');
    like($err, qr/vmlinuz differs.*not replaced/, '... as other content');
    remove_tree("$r2/bootstrap");

    # an archive in place with other content
    make_archive($r2, $ID2, 1000);
    spew("$r2/packages/cnh/hps-container-$ID2.tar", 'other archive');
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'an archive in place with other content is refused');
    ok(!-e "$r2/bootstrap", 'and the image is not placed');
    remove_tree("$r2/packages/cnh");

    # the archive's .sha256 must be the archive's: a set whose .sha256 is of other bytes, with a manifest that matches both files
    my $d = "$r2/packages/ips-image/$ID2";
    unlink "$d/manifest.json";
    unlink "$d/hps-container-$ID2.tar.sha256";
    spew("$d/hps-container-$ID2.tar.sha256", sha256_hex('something else') . "  hps-container-$ID2.tar\n");
    HPS::CnhPublish->new(resources => $r2)->index_dir("ips-image:$ID2");
    ($rc, $out, $err) = cli($r2, 'image-import', '--apply');
    is($rc, 3, 'an archive that differs from its .sha256 is refused');
    like($err, qr/sha256 differs from its \.sha256/, '... saying so');

    # a set of another name or version in its manifest
    my $b = "$r2/packages/bsl-image/$VER2";
    my $mm = decode_json(slurp("$b/manifest.json"));
    $mm->{version} = '111111111111';
    unlink "$b/manifest.json";
    spew("$b/manifest.json", encode_json($mm));
    ($rc, $out, $err) = cli($r2, 'image-import');
    is($rc, 3, 'a manifest.json of another version is refused');
    like($err, qr/not bsl-image:\Q$VER2\E/, '... saying so');
}
{
    # a set directory that is not an image version
    my $r3 = "$root/inner3";
    make_path("$r3/packages/bsl-image/notaversion");
    ($rc, $out, $err) = cli($r3, 'image-import');
    is($rc, 3, 'a set named other than 12 hex digits is refused');
    like($err, qr/12 hex digit image version/, '... saying so');
}

# ---- the copy fallback where a hard link cannot be made
{
    my $src = "$root/copy-src";
    spew($src, 'bytes');
    my $dst = "$root/copy-dst";
    my $how = HPS::Bootstrap::ImageSet::_place($src, $dst);
    is($how, 'link', 'in one filesystem a file is linked');
    unlink $dst;
    SKIP: {
        my @a = stat $root;
        my @b = stat '/dev/shm';
        skip 'no second filesystem to test a copy across', 3 unless @b && $a[0] != $b[0] && -d '/dev/shm';
        my $far = "/dev/shm/bimgset-$$";
        # a directory that is writable by this user, not only one that looks so (a read-only mount gives EROFS)
        my $probe = open(my $ph, '>', $far) ? 1 : 0;
        close $ph if $probe;
        unlink $far;
        skip 'the second filesystem is not writable here', 3 unless $probe;
        my $h = eval { HPS::Bootstrap::ImageSet::_place($src, $far) };
        is($h, 'copy', 'across filesystems a file is copied') or diag $@;
        is(eval { slurp($far) }, 'bytes', '... with its bytes');
        is(((stat $far)[2] // 0) & 07777, 0644, '... and mode 0644');
        unlink $far;
    }
}

done_testing;
