#!/usr/bin/env perl
# hps-bootstrap ips-resources, the boot server's half: the manifest of the named sets (lib/ips-resource-sets.conf) made from a fixture
# hps-resources tree (HPS::Bootstrap::Resources), and the call the verb makes (HPS::Bootstrap::Deploy->ips_resources, with a stub runner).
# The "current" rule of each set, links as links, the checksums taken from what the resources record (and a cache for the rest), and the
# refusals. Every fixture file is a few bytes: nothing large is hashed.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use HPS::Registry;
use HPS::Starter ();
use HPS::Bootstrap::Resources;
use HPS::Bootstrap::Deploy;

my $root = tempdir('bres.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE}     = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
my $res = "$root/res";
$ENV{HPS_RESOURCES} = $res;
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", $res);

sub put {
    my ($rel, $text, $mt) = @_;
    my $f = "$res/$rel";
    make_path($f =~ s{/[^/]*\z}{}r);
    open(my $h, '>', $f) or die "$f: $!";
    print {$h} $text;
    close $h;
    utime($mt // 1000, $mt // 1000, $f);
    return sha256_hex($text);
}
sub link_to { my ($t, $rel) = @_; make_path("$res/$rel" =~ s{/[^/]*\z}{}r); symlink($t, "$res/$rel") or die "$rel: $!" }

my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'SCH' ], [ HOSTNAME => 'sch1' ], [ os_id => 'x86_64:nixos:26.04' ], [ system_pin => 'p2' ]);
$reg->host_set('525400aabb03', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);

# ---- core: the ctrl-exec release behind two latest links, and an older release that is not carried
put('packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz', "dispatcher 0.14.9\n");
put('packages/ctrl-exec/ctrl-exec-0.14.0.tar.gz', "dispatcher 0.14.0\n");
put('packages/ctrl-exec/ctrl-exec-api-plugins-0.14.9.deb', "plugins 0.14.9\n");
put('packages/ctrl-exec/ctrl-exec-latest.tar.gz.sha256', "x  ctrl-exec-latest.tar.gz\n");
link_to('ctrl-exec-0.14.9.tar.gz', 'packages/ctrl-exec/ctrl-exec-latest.tar.gz');
link_to('ctrl-exec-api-plugins-0.14.9.deb', 'packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb');
put('local/tool', "not served\n");

# ---- starter: nixos 26.05 (newest), 26.04 (a host names it), 25.11 (neither), alpine 3.24; each with its package repository
sub starter_set {
    my ($kind, $os, $ver, $files) = @_;
    my %m;
    for my $rel (sort keys %$files) {
        my $sha = put("$kind/$os/$ver/$rel", $files->{$rel}, 1000);
        $m{$rel} = { size => length $files->{$rel}, sha256 => $sha };
    }
    my $json = JSON::PP->new->canonical->encode({ schema => ($kind eq 'starter' ? 'hps-starter/1' : 'hps-repo/1'), os => $os, version => $ver, files => \%m });
    put("$kind/$os/$ver/manifest.json", $json, 2000);
}
use JSON::PP ();
starter_set('starter', 'nixos', $_, { bzImage => "kernel $_\n", initrd => "initrd $_\n" }) for qw(26.05 26.04 25.11);
starter_set('packages', 'nixos', $_, { 'nix-cache-info' => "StoreDir: /nix/store\n", 'a.narinfo' => "info $_\n", 'nar/a.nar.xz' => "nar $_\n" }) for qw(26.05 26.04 25.11);
starter_set('starter', 'alpine', '3.24', { 'vmlinuz-lts' => "alpine kernel\n", 'initramfs-lts' => "alpine initrd\n" });
starter_set('packages', 'alpine', '3.24', { 'main/x86_64/musl.apk' => "musl\n", 'main/x86_64/APKINDEX.tar.gz' => "index\n" });

# ---- bootstrap: two layer images (the newer by the mtime of its manifest.json) and the held debs, which are not served
for my $v ([ 'aaaaaaaaaaaa', 1500 ], [ 'bbbbbbbbbbbb', 1600 ]) {
    my ($ver, $mt) = @$v;
    my %sum;
    for my $f (qw(vmlinuz initrd rootfs.squashfs packages.list)) { $sum{$f} = put("bootstrap/$ver/$f", "$f of $ver\n", 1000) }
    put("bootstrap/$ver/manifest.json", "{\"version\":\"$ver\"}\n", $mt);
    $sum{'manifest.json'} = sha256_hex("{\"version\":\"$ver\"}\n");
    put("bootstrap/$ver/SHA256SUMS", join('', map { "$sum{$_}  $_\n" } sort keys %sum), 2000);
}
put('bootstrap/debs/bash_5.deb', "deb\n");
put('bootstrap/sets/20260101/x', "set\n");

# ---- nixos pins: p1 is latest, p2 a host's system_pin, p0 nobody names; the firmware layer is shared by p1 and p2
my $layer_sha = put('nixos/firmware/abc.cpio', "firmware layer\n", 1000);
sub pin {
    my ($pin) = @_;
    my $b = put("nixos/$pin/audit/bzImage", "bz $pin\n");
    my $i = put("nixos/$pin/audit/initrd", "rd $pin\n");
    put("nixos/$pin/audit/boot.json", JSON::PP->new->canonical->encode({ pin => $pin, built_at => '2026-01-01T00:00:00Z',
        extra_initrds => [ { path => 'firmware/abc.cpio', sha256 => $layer_sha, size => length "firmware layer\n" } ] }));
    my $e = put("nixos/$pin/ipxe/snponly.efi", "efi $pin\n");
    put("nixos/$pin/ipxe/ipxe.json", "{\"version\":\"1\"}\n");
    put("nixos/$pin/SHA256SUMS", "$b  audit/bzImage\n$i  audit/initrd\n$e  ipxe/snponly.efi\n$layer_sha  ../firmware/abc.cpio\n", 2000);
}
pin($_) for qw(p0 p1 p2);
put('nixos/latest', "p1\n");

# ---- images: one catalogue image, one with no checksum beside it
my $img_sha = put('images/debian-13.qcow2', "qcow2 bytes\n");
put('images/debian-13.sha256', "$img_sha  debian-13.qcow2\n", 2000);
put('images/orphan.qcow2', "no sum\n");

# ---- nix-cache: one narinfo and the nar it names, with the FileHash in Nix base 32
my $nar_sha = put('nix-cache/nar/abc.nar.xz', "nar bytes\n");
my $nix32 = HPS::Starter::nix32(pack 'H*', $nar_sha);
put('nix-cache/nix-cache-info', "StoreDir: /nix/store\n");
put('nix-cache/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo', "StorePath: /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-x\nURL: nar/abc.nar.xz\nFileHash: sha256:$nix32\nFileSize: " . length("nar bytes\n") . "\n");
put('nix-cache/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo', "StorePath: /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-y\nURL: nar/missing.nar.xz\nFileHash: sha256:$nix32\n");

# ---- ips-image: two published archives (the newer by mtime), one with no .sha256, and the code tarball the boot server makes at need
my $arch_old = put('packages/cnh/hps-container-aaaa1111.tar', "old image\n", 1000);
put('packages/cnh/hps-container-aaaa1111.tar.sha256', "$arch_old  hps-container-aaaa1111.tar\n", 1000);
my $arch_new = put('packages/cnh/hps-container-bbbb2222.tar', "new image\n", 1500);
put('packages/cnh/hps-container-bbbb2222.tar.sha256', "$arch_new  hps-container-bbbb2222.tar\n", 1500);
put('packages/cnh/hps-container-cccc3333.tar', "unpublished image\n", 3000);
put('packages/cnh/hps-system-0123456789abcdef.tar.gz', "code\n", 3000);

my $n = 0;
sub rs { my %o = @_; $n++; return HPS::Bootstrap::Resources->new(resources => $res, registry => $reg, cache_file => "$root/cache-$n.tsv", %o) }
sub paths { my ($m, $set, $kind) = @_; return sort map { $_->{path} } grep { $_->{set} eq $set && (!$kind || $_->{kind} eq $kind) } @{ $m->{entries} } }
sub ent { my ($m, $path) = @_; my ($e) = grep { $_->{path} eq $path } @{ $m->{entries} }; return $e }
sub refused {
    my ($code, $re, $what, $sub) = @_;
    my $ok = eval { $sub->(); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH', "refused: $what");
    is($e->{code}, $code, "$what: exit $code") if ref $e eq 'HASH';
    like($e->{msg}, $re, "$what: the message names it") if ref $e eq 'HASH';
}

# ---- the declared sets
my $r = rs();
is(join(',', $r->set_names), 'core,starter,bootstrap,nixos-pins,images,nix-cache,ips-image', 'the sets are declared in one file, in this order');
{
    open(my $fh, '<', "$Bin/../bootstrap/scripts/disk-show") or die;
    my $t = do { local $/; <$fh> };
    my ($names) = $t =~ /local -a names=\(([^)]*)\)/;
    is($names, join(' ', $r->set_names), 'disk-show names the same sets in the same order');
}

# ---- core
my $m = rs()->manifest(sets => ['core']);
is(join(' ', paths($m, 'core', 'L')), 'packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb packages/ctrl-exec/ctrl-exec-latest.tar.gz', 'core: the two latest links are carried as links');
is(ent($m, 'packages/ctrl-exec/ctrl-exec-latest.tar.gz')->{target}, 'ctrl-exec-0.14.9.tar.gz', 'core: a link keeps its relative target');
is(join(' ', paths($m, 'core', 'F')), 'packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz packages/ctrl-exec/ctrl-exec-api-plugins-0.14.9.deb packages/ctrl-exec/ctrl-exec-latest.tar.gz.sha256',
    'core: the files the links name and the .sha256 beside a link; the older release is not there');
is(join(' ', paths($m, 'core', 'D')), join(' ', sort qw(distros packages nixos starter bootstrap nix-cache images vendor)), 'core: the trees the web server serves are made empty');
is(ent($m, 'packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz')->{sha}, sha256_hex("dispatcher 0.14.9\n"), 'core: the sha256 is the file\'s');
is(ent($m, 'packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz')->{mode}, '0644', 'core: a plain file is 0644');

# ---- starter
$m = rs()->manifest(sets => ['starter']);
my @st = paths($m, 'starter', 'F');
ok((grep { m{\Astarter/nixos/26\.05/bzImage\z} } @st) && (grep { m{\Apackages/nixos/26\.05/nar/a\.nar\.xz\z} } @st), 'starter: the newest NixOS starter and its repository');
ok((grep { m{\Astarter/nixos/26\.04/initrd\z} } @st), 'starter: the version a host names (os_id) is carried too');
ok(!(grep { m{25\.11} } @st), 'starter: a version nothing names and that is not the newest is not');
ok((grep { m{\Astarter/alpine/3\.24/vmlinuz-lts\z} } @st) && (grep { m{\Apackages/alpine/3\.24/main/x86_64/musl\.apk\z} } @st), 'starter: Alpine, kernel set and repository');
ok((grep { $_ eq 'starter/nixos/26.05/manifest.json' } @st), 'starter: the manifest.json of a set is carried with it');
is($m->{stats}{hashed}, 6, 'starter: only the six manifest.json files were hashed; every other sum is the manifest\'s own');
ok($m->{stats}{recorded} > 6, 'starter: the sums of the files came from the manifests');
ok((grep { /26\.04/ && /named by a host/ } @{ $m->{notes} }) && (grep { /26\.05/ && /newest/ } @{ $m->{notes} }), 'starter: the notes say why each version is there');

# ---- bootstrap
$m = rs()->manifest(sets => ['bootstrap']);
is(join(' ', map { s{\Abootstrap/bbbbbbbbbbbb/}{}r } paths($m, 'bootstrap', 'F')), 'SHA256SUMS initrd manifest.json packages.list rootfs.squashfs vmlinuz', 'bootstrap: the newest image only, no debs, no sets');
ok(!(grep { m{aaaaaaaaaaaa|debs|sets} } paths($m, 'bootstrap')), 'bootstrap: the older image and the held debs are not in it');
is($m->{stats}{hashed}, 1, 'bootstrap: only SHA256SUMS itself was hashed');

# ---- nixos pins
$m = rs()->manifest(sets => ['nixos-pins']);
my @pf = paths($m, 'nixos-pins', 'F');
ok((grep { m{\Anixos/p1/audit/bzImage\z} } @pf) && (grep { m{\Anixos/p2/audit/initrd\z} } @pf), 'nixos-pins: latest and the pin of a host');
ok(!(grep { m{\Anixos/p0/} } @pf), 'nixos-pins: a pin nothing names is not');
is(scalar(grep { $_ eq 'nixos/firmware/abc.cpio' } @pf), 1, 'nixos-pins: the firmware layer two pins name is carried once');
ok((grep { $_ eq 'nixos/latest' } @pf), 'nixos-pins: the latest file is carried');
is(ent($m, 'nixos/firmware/abc.cpio')->{sha}, $layer_sha, 'nixos-pins: the layer\'s sha256 is the one boot.json records');
is($m->{stats}{hashed}, 2 * 3 + 1, 'nixos-pins: SHA256SUMS, boot.json and ipxe.json of two pins and the latest file were hashed, no pin file and no layer');

# ---- images
$m = rs()->manifest(sets => ['images']);
is(join(' ', paths($m, 'images', 'F')), 'images/debian-13.qcow2 images/debian-13.sha256', 'images: the catalogue image and its checksum file; one with no .sha256 is not');
is(ent($m, 'images/debian-13.qcow2')->{sha}, $img_sha, 'images: the sha256 is the .sha256 file\'s');
ok((grep { /orphan/ } @{ $m->{notes} }), 'images: the note names the image left out');

# ---- nix-cache
$m = rs()->manifest(sets => ['nix-cache']);
is(join(' ', paths($m, 'nix-cache', 'F')), 'nix-cache/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo nix-cache/nar/abc.nar.xz nix-cache/nix-cache-info', 'nix-cache: a narinfo, the nar it names and nix-cache-info; a narinfo whose nar is missing is not');
is(ent($m, 'nix-cache/nar/abc.nar.xz')->{sha}, $nar_sha, 'nix-cache: the sha256 is the narinfo\'s FileHash, read from base 32');
is(HPS::Bootstrap::Resources::nix32_hex($nix32), $nar_sha, 'nix32_hex is the inverse of the Nix base 32 of HPS::Starter');
ok((grep { /1 narinfo/ } @{ $m->{notes} }), 'nix-cache: the note counts the narinfo left out');

# ---- ips-image
$m = rs()->manifest(sets => ['ips-image']);
is(join(' ', paths($m, 'ips-image', 'F')), 'packages/cnh/hps-container-bbbb2222.tar packages/cnh/hps-container-bbbb2222.tar.sha256',
    'ips-image: the newest published archive and its .sha256; not an older one, not one with no .sha256, not the code tarball');
is(ent($m, 'packages/cnh/hps-container-bbbb2222.tar')->{sha}, $arch_new, 'ips-image: the sha256 is the one its .sha256 records');
is((HPS::Bootstrap::Deploy::archives({ resources => $res }))[0][0], 'bbbb2222', 'ips-image: the same pick as `ips-image HOST` with no --archive');
ok((grep { /ips-image: archive bbbb2222, the newest of 2 published/ } @{ $m->{notes} }), 'ips-image: the note names the archive');

# ---- a set with nothing to carry: fails when named, is skipped with skip_empty (--all)
{
    my $bare = tempdir('bare.XXXXXX', DIR => $root, CLEANUP => 1);
    my $b = sub { HPS::Bootstrap::Resources->new(resources => $bare, registry => $reg, cache_file => "$root/cache-bare.tsv", sets_file => "$Bin/../lib/ips-resource-sets.conf", @_) };
    refused(4, qr/no container image archive is published/, 'a named ips-image set with no archive', sub { $b->()->manifest(sets => ['ips-image']) });
    refused(4, qr/nix-cache holds no narinfo file/, 'a named nix-cache set with nothing', sub { $b->()->manifest(sets => ['nix-cache']) });
    make_path("$bare/images");
    open(my $ih, '>', "$bare/images/x.qcow2") or die; print {$ih} "q\n"; close $ih;
    open($ih, '>', "$bare/images/x.sha256") or die; print {$ih} sha256_hex("q\n") . "  x.qcow2\n"; close $ih;
    refused(4, qr/nothing to supply for any set/, 'skip_empty with every set empty', sub { $b->()->manifest(sets => [ 'ips-image', 'nix-cache' ], skip_empty => 1) });
    my $s = $b->()->manifest(sets => [ 'ips-image', 'images', 'nix-cache' ], skip_empty => 1);
    is(join(',', @{ $s->{order} }), 'images', 'skip_empty: only the set with something is in the manifest');
    is(join(',', map { $_->[0] } @{ $s->{skipped} }), 'nix-cache,ips-image', 'skip_empty: the empty sets are named');
    ok((grep { /\Aips-image: skipped, nothing to supply \(no container image archive/ } @{ $s->{notes} }), 'skip_empty: one line says the set and why');
    unlike($s->{text}, qr/ips-image|nix-cache/, 'skip_empty: the manifest and so the delivery record do not name an empty set');
}

# ---- the manifest text and the checksum cache
my $all = rs()->manifest(sets => [ rs()->set_names ]);
my @lines = split /\n/, $all->{text};
is($lines[0], '# hps ips-resources manifest 1', 'the manifest starts with its format line');
like($all->{text}, qr/^# set core files 3 links 2 dirs 8 bytes \d+$/m, 'a header line per set says its files, links, directories and bytes');
like($all->{text}, qr{^L\tcore\tpackages/ctrl-exec/ctrl-exec-latest\.tar\.gz\tctrl-exec-0\.14\.9\.tar\.gz$}m, 'a link line: kind, set, path, target');
like($all->{text}, qr{^F\tstarter\tstarter/nixos/26\.05/bzImage\t\d+\t[0-9a-f]{64}\t0644$}m, 'a file line: kind, set, path, size, sha256, mode');
is($all->{sha256}, sha256_hex($all->{text}), 'the manifest\'s sha256 is the hash of its text');
my $again = rs()->manifest(sets => [ rs()->set_names ]);
is($again->{sha256}, $all->{sha256}, 'the same resources give the same manifest');
{
    my $c = "$root/cache-shared.tsv";
    my $first = HPS::Bootstrap::Resources->new(resources => $res, registry => $reg, cache_file => $c)->manifest(sets => ['core', 'nixos-pins']);
    ok($first->{stats}{hashed} > 0, 'cache: the first call hashes what no record carries');
    ok(-s $c, 'cache: and writes the cache');
    my $second = HPS::Bootstrap::Resources->new(resources => $res, registry => $reg, cache_file => $c)->manifest(sets => ['core', 'nixos-pins']);
    is($second->{stats}{hashed}, 0, 'cache: the second call hashes nothing');
    is($second->{stats}{cached}, $first->{stats}{hashed}, 'cache: it reads what the first call hashed');
    put('packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz', "dispatcher 0.14.9 changed\n", 1234);
    my $third = HPS::Bootstrap::Resources->new(resources => $res, registry => $reg, cache_file => $c)->manifest(sets => ['core']);
    is($third->{stats}{hashed}, 1, 'cache: a file whose size and mtime changed is hashed again, and only that one') or diag explain $third->{stats};
    is(ent($third, 'packages/ctrl-exec/ctrl-exec-0.14.9.tar.gz')->{sha}, sha256_hex("dispatcher 0.14.9 changed\n"), 'cache: with its new sha256');
}
{
    # a record older than the file it records is not trusted: the file is hashed
    my ($v) = ('bbbbbbbbbbbb');
    utime(3000, 3000, "$res/bootstrap/$v/vmlinuz");
    my $x = rs()->manifest(sets => ['bootstrap']);
    is($x->{stats}{hashed}, 2, 'a SHA256SUMS older than the file is not trusted for it (the file and SHA256SUMS were hashed)');
    utime(1000, 1000, "$res/bootstrap/$v/vmlinuz");
}

# ---- the hashing runs at the lowest priority
{
    my $pid = fork() // die;
    if (!$pid) { my $p = rs()->low_priority; exit(defined $p && $p == 19 ? 0 : 1) }
    waitpid($pid, 0);
    is($? >> 8, 0, 'hashing runs at nice 19');
}

# ---- refusals
refused(2, qr/'nope' is not a set/, 'an unknown set', sub { rs()->manifest(sets => ['nope']) });
refused(2, qr/no set named/, 'no set', sub { rs()->manifest(sets => []) });
{
    my $f = "$root/sets-bad.conf";
    my $mk = sub { open(my $h, '>', $f) or die; print {$h} $_[0]; close $h; return rs(sets_file => $f) };
    refused(3, qr{local/tool is not under a tree the web server serves}, 'a path in a tree the web server does not serve', sub { $mk->("x|links|local/tool||t\n")->manifest(sets => ['x']) });
    refused(3, qr{bootstrap/debs/bash_5\.deb is denied by the web server}, 'a held deb', sub { $mk->("x|links|bootstrap/debs/bash_5.deb||t\n")->manifest(sets => ['x']) });
    refused(3, qr{packages/ctrl-exec/ctrl-exec-0\.14\.1\.tar\.gz is not on this boot server}, 'a named path that is not there', sub { $mk->("x|links|packages/ctrl-exec/ctrl-exec-0.14.1.tar.gz||t\n")->manifest(sets => ['x']) });
    refused(1, qr/not valid/, 'a selector that is not one', sub { $mk->("x|nothing|a||t\n")->sets });
    refused(3, qr/climbs out of hps-resources/, 'a link that leaves hps-resources', sub {
        link_to('../../../etc/passwd', 'packages/bad/escape');
        $mk->("x|links|packages/bad/escape||t\n")->manifest(sets => ['x']);
    });
    refused(3, qr/not a relative target of plain names/, 'an absolute link', sub {
        link_to('/etc/passwd', 'packages/bad/abs');
        $mk->("x|links|packages/bad/abs||t\n")->manifest(sets => ['x']);
    });
    refused(3, qr/has a character or form the transfer does not carry/, 'a name with a tilde', sub {
        put('packages/odd/a~b.deb', "x\n");
        $mk->("x|links|packages/odd/a~b.deb||t\n")->manifest(sets => ['x']);
    });
    refused(3, qr{starter/nixos/26\.05/bzImage is \d+ bytes on this boot server and its record says 3}, 'a starter file that is not what its manifest records', sub {
        my $f = "$res/starter/nixos/26.05/manifest.json";
        open(my $h, '<', $f) or die; my $j = do { local $/; <$h> }; close $h;
        my $d = JSON::PP::decode_json($j);
        $d->{files}{bzImage}{size} = 3;
        open($h, '>', $f) or die; print {$h} JSON::PP->new->canonical->encode($d); close $h;
        rs()->manifest(sets => ['starter']);
    });
}

# ---- the verb's call
my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => 0, stdout => "IPS-RESOURCES dry\n", stderr => '' } }
}
starter_set('starter', 'nixos', '26.05', { bzImage => "kernel 26.05\n", initrd => "initrd 26.05\n" });    # the record is made right again
my $d = HPS::Bootstrap::Deploy->new(resources => $res, registry => $reg, runner => FakeRunner->new);
my $v = $d->ips_resources(host => 'bsl1', sets => ['core', 'images']);
is($calls[0]{script}, 'bootstrap-ips-resources', 'the verb runs the node script bootstrap-ips-resources');
my @a = @{ $calls[0]{args} };
is("@a[0,1]", '--base-url http://192.0.2.5', 'the base URL is the boot server\'s address');
like("@a", qr{--manifest-url http://192\.0\.2\.5/packages/ips-resources/manifest-([0-9a-f]{64})\.tsv --manifest-sha256 \1 --manifest-size \d+ --set core --set images\z}, 'a dry run: the manifest URL, its sha256 and size, the sets; no --apply');
my ($msha) = "@a" =~ /manifest-sha256 ([0-9a-f]{64})/;
my ($mfile) = "$res/$v->{manifest}";
ok(-f $mfile, 'the manifest is published under packages/ips-resources/');
open(my $mh, '<', $mfile) or die; my $mtext = do { local $/; <$mh> }; close $mh;
is(sha256_hex($mtext), $msha, 'and is the one the call names');
ok((grep { /checksums: \d+ recorded, \d+ cached, \d+ hashed/ } @{ $v->{notes} }), 'the notes say how the checksums were found');
$d->ips_resources(host => '525400aabb01', all => 1, prune => 1, recheck => 1, apply => 1);
@a = @{ $calls[1]{args} };
like("@a", qr/--set core --set starter --set bootstrap --set nixos-pins --set images --set nix-cache --set ips-image --prune --recheck --apply\z/, '--all names every set in the declared order; --prune, --recheck and --apply are passed');
{
    # --all on a boot server with an empty nix cache and no image archive: those sets are skipped with a line, the rest are supplied
    my $bare = tempdir('bare2.XXXXXX', DIR => $root, CLEANUP => 1);
    make_path("$bare/images", "$bare/nix-cache");
    open(my $ih, '>', "$bare/images/x.qcow2") or die; print {$ih} "q\n"; close $ih;
    open($ih, '>', "$bare/images/x.sha256") or die; print {$ih} sha256_hex("q\n") . "  x.qcow2\n"; close $ih;
    my $sets_three = "$root/sets-three.conf";
    open(my $sf, '>', $sets_three) or die;
    print {$sf} "images|images|images||i\nnix-cache|nix-cache|nix-cache||n\nips-image|ips-image|packages/cnh||a\n";
    close $sf;
    my $bd = HPS::Bootstrap::Deploy->new(resources => $bare, registry => $reg, runner => FakeRunner->new, resources_opts => { sets_file => $sets_three });
    refused(4, qr/nix-cache holds no narinfo file/, 'a named empty set still fails (exit 4)', sub { $bd->ips_resources(host => 'bsl1', sets => ['nix-cache']) });
    refused(4, qr/no container image archive is published/, 'the named ips-image set with no archive fails (exit 4)', sub { $bd->ips_resources(host => 'bsl1', sets => ['ips-image']) });
    my $v3 = $bd->ips_resources(host => 'bsl1', all => 1, apply => 1);
    is(join(',', @{ $v3->{sets} }), 'images', '--all supplies the set with something');
    is(join(',', @{ $v3->{skipped} }), 'nix-cache,ips-image', '--all names the skipped sets');
    ok((grep { /nix-cache: skipped, nothing to supply \(nix-cache holds no narinfo file\)/ } @{ $v3->{notes} }), '--all: one plain line names the empty set and says why');
    like("@{ $calls[-1]{args} }", qr/--set images --apply\z/, '--all: the host is sent only the sets supplied');
    is($v3->{rc}, 0, '--all: the exit status is that of the sets supplied');
    is($bd->resources_id, $v3->{manifest} =~ /manifest-([0-9a-f]{64})/ ? $1 : '', 'resources_id (what the warm loop compares) skips in the same way, so it equals the manifest sent');
}
{
    my $old = "$res/packages/ips-resources/manifest-" . ('0' x 64) . '.tsv';
    put('packages/ips-resources/manifest-' . ('0' x 64) . '.tsv', "old\n", time - 3 * 86400);
    $d->ips_resources(host => 'bsl1', sets => ['core']);
    ok(!-e $old, 'a manifest older than a day is removed when a new one is written');
}
my $c0 = @calls;
refused(2, qr/name a set with --set NAME/, 'no set and no --all', sub { $d->ips_resources(host => 'bsl1') });
refused(2, qr/--all and --set do not go together/, '--all with --set', sub { $d->ips_resources(host => 'bsl1', all => 1, sets => ['core']) });
refused(2, qr/--set 'x' is not a set/, 'an unknown set name', sub { $d->ips_resources(host => 'bsl1', sets => ['x']) });
refused(2, qr/--dry-run and --apply do not go together/, '--dry-run with --apply', sub { $d->ips_resources(host => 'bsl1', sets => ['core'], dry_run => 1, apply => 1) });
refused(3, qr/not a bootstrap layer host/, 'a host that is not of TYPE BSL', sub { $d->ips_resources(host => 'tch1', sets => ['core']) });
refused(4, qr/no host named nobody/, 'no such host', sub { $d->ips_resources(host => 'nobody', sets => ['core']) });
is(scalar @calls, $c0, 'no refusal reached the host');

done_testing;
