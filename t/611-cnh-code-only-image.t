#!/usr/bin/env perl
# hps-cnh-publish --code-only --image NAME: a guest image of the catalogue (images/NAME.qcow2 and NAME.sha256)
# is listed in the code-only manifest beside the tarball (and --package sets). The image must be there with its
# .sha256 and the real sha256 must equal the recorded one (refused, exit 3, naming the file). --image without
# --code-only is the full publish's option as it was.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use Digest::SHA;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::CnhPublish;

my $BIN = "$Bin/../bin/hps-cnh-publish";
sub spit { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha_text { Digest::SHA::sha256_hex($_[0]) }
sub pub { my ($args) = @_; my $o = qx{perl "$BIN" $args --resources "$main::res" --system "$main::sys" 2>&1}; return ($o, $? >> 8) }

our $base = tempdir(CLEANUP => 1);
our ($res, $sys) = ("$base/res", "$base/sys");
make_path("$sys/scripts", "$res/packages/cnh", "$res/images");
spit("$sys/scripts/run-hps.sh", "#!/bin/bash\n");
my $disk = "QCOW" x 1000;
spit("$res/images/debian-13-test.qcow2", $disk);
spit("$res/images/debian-13-test.sha256", sha_text($disk) . "  debian-13-test.qcow2\n");

# --- the manifest lists the tarball, then the two files
my ($out, $rc) = pub('--code-only --image debian-13-test');
is($rc, 0, '--code-only --image exits 0') or diag $out;
my ($sha, $url, $n) = $out =~ /^MANIFEST ([0-9a-f]{64}) (\S+) files=(\d+)$/m;
is($n, 3, 'the tarball, the .qcow2 and the .sha256');
like($out, qr/^IMAGE debian-13-test files=2 bytes=\d+$/m, 'an IMAGE line counts the two files');
my $doc = decode_json(slurp("$res/$url"));
is_deeply([ map { $_->{path} } @{ $doc->{files} } ],
    [ 'hps-system.tar.gz', 'srv/hps-resources/images/debian-13-test.qcow2', 'srv/hps-resources/images/debian-13-test.sha256' ], 'the files in order');
is_deeply($doc->{source}{images}, ['debian-13-test'], 'the manifest names the image');
my ($q) = grep { $_->{path} =~ /qcow2$/ } @{ $doc->{files} };
is($q->{url}, 'images/debian-13-test.qcow2', 'url is the path under the IPS base');
is($q->{sha256}, sha_text($disk), 'sha256 of the image');
is($q->{size}, length $disk, 'size of the image');
for my $f (@{ $doc->{files} }) {
    like($f->{path}, qr{^(?:hps-system\.tar\.gz|srv/hps-resources/(?:nixos|packages|images)/[A-Za-z0-9_.+/-]+)$}, "path $f->{path} is in cnh-ips-bootstrap's path rule");
}
my ($again) = pub('--code-only --image debian-13-test');
like($again, qr/^reused:/m, 'the same files reuse the manifest');
my ($without) = pub('--code-only');
like($without, qr/files=1$/m, 'without --image the manifest is as it was');
unlike($without, qr/^IMAGE /m, '... and prints no IMAGE line');

# --- with a package set too
make_path("$res/packages/bsl-base/1");
spit("$res/packages/bsl-base/1/a.deb", "A" x 20);
system(qq{perl "$BIN" --index packages/bsl-base/1 --resources "$res" > /dev/null 2>&1}) == 0 or die 'index';
($out, $rc) = pub('--code-only --package bsl-base:1 --image debian-13-test');
is($rc, 0, '--package and --image together exit 0') or diag $out;
$doc = decode_json(slurp("$res/" . ($out =~ /^MANIFEST \S+ (\S+)/m)[0]));
is_deeply([ map { $_->{path} } @{ $doc->{files} } ],
    [ 'hps-system.tar.gz', 'srv/hps-resources/packages/bsl-base/1/a.deb', 'srv/hps-resources/packages/bsl-base/1/manifest.json',
      'srv/hps-resources/images/debian-13-test.qcow2', 'srv/hps-resources/images/debian-13-test.sha256' ], 'the set, then the image');

# --- refusals
($out, $rc) = pub('--code-only --image debian-13-none');
is($rc, 4, 'an image that is not there: not found (4)');
like($out, qr{images/debian-13-none\.qcow2 not found}, '... naming the file');

make_path("$res/images");
spit("$res/images/nosum.qcow2", "x");
($out, $rc) = pub('--code-only --image nosum');
is($rc, 4, 'a missing .sha256: not found (4)');
like($out, qr{images/nosum\.sha256 not found}, '... naming the file');

spit("$res/images/nodisk.sha256", sha_text('x') . "\n");
($out, $rc) = pub('--code-only --image nodisk');
is($rc, 4, 'a missing .qcow2: not found (4)');
like($out, qr{images/nodisk\.qcow2 not found}, '... naming the file');

spit("$res/images/bad.qcow2", "real content");
spit("$res/images/bad.sha256", sha_text('other content') . "  bad.qcow2\n");
($out, $rc) = pub('--code-only --image bad');
is($rc, 3, 'a wrong hash is refused (3)');
like($out, qr{image file images/bad\.qcow2 has sha256 [0-9a-f]{16}, images/bad\.sha256 records [0-9a-f]{16}}, '... naming the file');
unlike($out, qr/[0-9a-f]{64}/, '... and printing no full hash');

spit("$res/images/junk.qcow2", "x");
spit("$res/images/junk.sha256", "not a hash\n");
($out, $rc) = pub('--code-only --image junk');
is($rc, 3, 'a .sha256 that starts with no 64-hex word is refused (3)');
like($out, qr{images/junk\.sha256 does not start with a 64-hex sha256}, '... naming the file');

symlink("$res/images/debian-13-test.qcow2", "$res/images/link.qcow2") or die;
spit("$res/images/link.sha256", sha_text($disk) . "\n");
($out, $rc) = pub('--code-only --image link');
is($rc, 3, 'a symlinked image is refused (3)');
like($out, qr{images/link\.qcow2 is a symlink}, '... naming the file');

for my $name ('Bad', '../x', 'a/b', '-x', '.x', 'a..b', 'x' x 65) {
    ($out, $rc) = pub("--code-only --image '$name'");
    is($rc, 2, "--image '" . substr($name, 0, 12) . "' breaks the catalogue's name rule: usage error (2)");
}
($out, $rc) = pub('--code-only --image debian-13-test --image debian-13-test');
is($rc, 2, 'an image given twice is a usage error');
($out, $rc) = pub('--code-only --pin x --image debian-13-test');
is($rc, 2, '--code-only still takes no --pin');

# --- --image without --code-only is as it was
($out, $rc) = pub('--image debian-13-test');
is($rc, 2, '--image alone is a usage error');
like($out, qr/at least one --pin is required/, '... as before');
($out, $rc) = pub('--source-only --image debian-13-test');
is($rc, 2, '--source-only takes no --image');

# the full form still lists an image without comparing the hash (as it always did)
{
    my $m = HPS::CnhPublish->new(resources => $res, system => $sys, logger => sub { });
    my @e = $m->image_entries('bad');
    is(scalar @e, 2, 'image_entries without verify is as it was: two entries, no hash comparison');
}

done_testing;
