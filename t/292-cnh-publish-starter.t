#!/usr/bin/env perl
# hps-cnh-publish --starter: the parent's synced starter and its package repository go
# into the bootstrap manifest, as the sets hps-starter verify checks (docs/STARTER.md,
# "A nested IPS with no upstream"). Without the option the manifest is unchanged.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::CnhPublish;
use HPS::Starter;

my $NOW = 1_800_000_000;
my $BIN = "$Bin/../bin/hps-cnh-publish";

sub spit { my ($f, $t) = @_; make_path(($f =~ m{^(.*)/}) [0]); open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha { Digest::SHA::sha256_hex($_[0]) }

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => "$base/cfg", system_registry => "$base/cfg/system.db");

# set_dir($dir, $schema, \%content): files and the manifest.json a sync leaves.
sub set_dir {
    my ($dir, $schema, $content) = @_;
    my %files;
    for my $rel (sort keys %$content) {
        spit("$dir/$rel", $content->{$rel});
        $files{$rel} = { size => length $content->{$rel}, sha256 => sha($content->{$rel}) };
    }
    spit("$dir/manifest.json", JSON::PP->new->canonical->pretty->encode({
        schema => $schema, os => 'nixos', version => '26.05', release => '26.05.1.abc', files => \%files,
        synced_at => '2026-11-17T17:16:00Z' }));
}

my %STARTER = (bzImage => 'kernel-bytes', initrd => 'initrd-bytes-0123', 'netboot.ipxe' => "#!ipxe\nkernel bzImage\n");
my %REPO    = ('nix-cache-info' => "StoreDir: /nix/store\n", 'aaaa.narinfo' => "StorePath: /nix/store/aaaa-x\n", 'nar/aaaa.nar.xz' => 'nar-bytes');

sub make_world {
    my ($with_starter) = @_;
    my $root = tempdir(DIR => $base);
    my ($res, $sys) = ("$root/res", "$root/sys");
    my $pin = 'nixos-26.05-20261111-0123456-abcdef0';
    my @sums;
    for my $p (qw(node-base)) {
        my %c = (bzImage => "kernel-$p", initrd => "initrd-$p");
        spit("$res/nixos/$pin/$p/$_", $c{$_}) for keys %c;
        spit("$res/nixos/$pin/$p/boot.json", JSON::PP->new->canonical->encode({ pin => $pin, profile => $p, init => '/x',
            built_at => '2026-11-11T00:00:00Z', sha256 => { map { $_ => sha($c{$_}) } keys %c }, size => { map { $_ => length $c{$_} } keys %c } }));
        push @sums, sha($c{bzImage}) . "  $p/bzImage\n", sha($c{initrd}) . "  $p/initrd\n";
    }
    spit("$res/nixos/$pin/SHA256SUMS", join('', @sums));
    spit("$res/nixos/latest", "$pin\n");
    spit("$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz", 'ctrl-exec-tarball');
    spit("$res/packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb", 'ce-api-plugins-deb');
    spit("$sys/scripts/run-hps.sh", "#!/bin/bash\necho run\n");
    chmod 0755, "$sys/scripts/run-hps.sh";
    if ($with_starter) {
        set_dir("$res/starter/nixos/26.05", 'hps-starter/1', \%STARTER);
        set_dir("$res/packages/nixos/26.05", 'hps-repo/1', \%REPO);
        spit("$res/starter/nixos/26.05/.bzImage.tmp-1", 'leftover');
        spit("$res/packages/nixos/26.05/stray.narinfo", 'not recorded');
    }
    return ($res, $sys, $pin);
}

sub publisher { my ($res, $sys) = @_; HPS::CnhPublish->new(resources => $res, system => $sys, registry => $reg, now => sub { $NOW }) }
sub files_of { my ($r) = @_; return @{ decode_json(slurp($r->{manifest}))->{files} } }
sub fails { my ($code) = @_; my $err; eval { $code->(); 1 } or $err = $@; return $err }

# --- without the option the manifest is what it was: a synced starter on disk changes nothing
{
    my ($res0, $sys0, $pin0) = make_world(0);
    my ($res1, $sys1, $pin1) = make_world(1);
    my $r0 = publisher($res0, $sys0)->publish(pins => [$pin0]);
    my $r1 = publisher($res1, $sys1)->publish(pins => [$pin1]);
    is($r1->{sha256}, $r0->{sha256}, 'no --starter: the manifest is byte for byte the same with or without a synced starter on disk');
    my $m = decode_json(slurp($r1->{manifest}));
    ok(!exists $m->{source}{starters}, 'no --starter: source has no starters key');
    ok(!(grep { $_->{path} =~ m{/(starter|packages/nixos)/} } @{ $m->{files} }), 'no --starter: no starter or repository path listed');
    my $r2 = publisher($res1, $sys1)->publish(pins => [$pin1], starters => []);
    is($r2->{sha256}, $r0->{sha256}, 'an empty starters list is the same manifest');
}

# --- with the option: the exact file set
{
    my ($res, $sys, $pin) = make_world(1);
    my $r = publisher($res, $sys)->publish(pins => [$pin], starters => ['nixos/26.05']);
    my @f = files_of($r);
    my %byp = map { $_->{path} => $_ } @f;
    my $m = decode_json(slurp($r->{manifest}));
    is_deeply($m->{source}{starters}, ['nixos/26.05'], 'source names the starter');
    my @sp = grep { m{^srv/hps-resources/(starter|packages/nixos)/} } map { $_->{path} } @f;
    my @want = (
        (map { "srv/hps-resources/starter/nixos/26.05/$_" } sort(keys %STARTER), 'manifest.json'),
        (map { "srv/hps-resources/packages/nixos/26.05/$_" } sort(keys %REPO), 'manifest.json'),
    );
    is_deeply(\@sp, \@want, 'exactly the recorded files of both sets, each set closed by its manifest.json');
    for my $e (grep { $_->{path} =~ m{/(?:starter|packages/nixos)/} } @f) {
        my ($rel) = $e->{path} =~ m{^srv/hps-resources/(.*)\z};
        is($e->{url}, $rel, "url of $rel is its path under the base");
        is($e->{sha256}, sha(slurp("$res/$rel")), "sha256 of $rel");
        is($e->{size}, -s "$res/$rel", "size of $rel");
    }
    ok(!$byp{'srv/hps-resources/starter/nixos/26.05/.bzImage.tmp-1'}, 'a leftover the manifest does not record is not carried');
    ok(!$byp{'srv/hps-resources/packages/nixos/26.05/stray.narinfo'}, 'an unrecorded narinfo is not carried');
    is($f[0]{path}, 'hps-system.tar.gz', 'the tarball is still first');
    is($r->{files}, scalar @f, 'files count');
    # The carried files are what verify reads: a copy of just those verifies clean.
    my $copy = tempdir(DIR => $base);
    for my $e (grep { $_->{path} =~ m{/(?:starter|packages/nixos)/} } @f) {
        my ($rel) = $e->{path} =~ m{^srv/hps-resources/(.*)\z};
        spit("$copy/$rel", slurp("$res/$rel"));
    }
    my $v = HPS::Starter->new(resources => $copy)->verify('nixos', '26.05');
    is(scalar @$v, 2, 'the carried files hold both sets');
    is_deeply([ map { scalar @{ $_->{bad} } } @$v ], [ 0, 0 ], 'hps-starter verify of the carried files is clean');
}

# --- refused when the parent's own verify is not clean
{
    my @cases = (
        [ 'a starter file differs', sub { spit("$_[0]/starter/nixos/26.05/initrd", 'tampered!!!!!!!!!!') }, 'refused', qr/starter does not verify.*initrd/ ],
        [ 'a repository file differs', sub { spit("$_[0]/packages/nixos/26.05/nar/aaaa.nar.xz", 'tampered') }, 'refused', qr/repository does not verify.*nar\/aaaa/ ],
        [ 'a repository file is missing', sub { unlink "$_[0]/packages/nixos/26.05/aaaa.narinfo" }, 'refused', qr/missing/ ],
        [ 'the repository is not synced', sub { unlink "$_[0]/packages/nixos/26.05/manifest.json" }, 'refused', qr/repository is not synced/ ],
        [ 'the starter is not synced', sub { unlink "$_[0]/starter/nixos/26.05/manifest.json" }, 'refused', qr/starter is not synced/ ],
        [ 'nothing is synced for that release', sub { }, 'notfound', qr/nothing synced/, 'nixos/25.11' ],
    );
    for my $c (@cases) {
        my ($what, $break, $kind, $re, $spec) = @$c;
        my ($res, $sys, $pin) = make_world(1);
        $break->($res);
        my $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], starters => [ $spec // 'nixos/26.05' ]) });
        ok(ref $err && $err->kind eq $kind, "$what: $kind") or diag(ref $err ? $err->message : $err);
        like(ref $err ? $err->message : '', $re, "$what: the reason is named");
        ok(!-e "$res/packages/cnh/latest", "$what: nothing is written");
    }
    my ($res, $sys, $pin) = make_world(1);
    unlink "$res/starter/nixos/26.05/initrd";
    symlink("$res/starter/nixos/26.05/bzImage", "$res/starter/nixos/26.05/initrd") or die;
    my $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], starters => ['nixos/26.05']) });
    ok(ref $err && $err->kind eq 'refused', 'a symlink in a set is refused (it does not verify either)');
}

# --- a symlinked file that does verify is still refused
{
    my ($res, $sys, $pin) = make_world(1);
    my $d = "$res/starter/nixos/26.05";
    rename "$d/initrd", "$res/initrd.real" or die;
    symlink("$res/initrd.real", "$d/initrd") or die;
    my $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], starters => ['nixos/26.05']) });
    ok(ref $err && $err->kind eq 'refused' && $err->message =~ /symlink/, 'a symlink that reads back correctly is still refused');
}

# --- usage
{
    my ($res, $sys, $pin) = make_world(1);
    for my $bad ('nixos', 'nixos/', '../x/26.05', 'Nixos/26.05', 'nixos/26.05/x', 'nixos/../etc') {
        my $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], starters => [$bad]) });
        ok(ref $err && $err->kind eq 'usage', "starter '$bad' is a usage error");
    }
    my $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], starters => [ 'nixos/26.05', 'nixos/26.05' ]) });
    ok(ref $err && $err->kind eq 'usage', 'a starter given twice is a usage error');
    $err = fails(sub { publisher($res, $sys)->publish(pins => [$pin], packages => ['packages/nixos/26.05/manifest.json'], starters => ['nixos/26.05']) });
    ok(ref $err && $err->kind eq 'usage' && $err->message =~ /also listed/, 'a path also named by --package is refused, not listed twice');
}

# --- the CLI
{
    my ($res, $sys, $pin) = make_world(1);
    local $ENV{HPS_CONFIG_BASE} = "$base/cfg";
    local $ENV{HPS_PINS_NO_SYSLOG} = 1;
    my $out = qx{"$^X" "$BIN" --resources "$res" --system "$sys" --pin "$pin" --starter nixos/26.05 2>&1};
    is($? >> 8, 0, 'cli: --starter exits 0');
    like($out, qr/^MANIFEST [0-9a-f]{64} packages\/cnh\/manifest-[0-9a-f]{64}\.json files=\d+$/m, 'cli: MANIFEST line');
    my ($sha) = $out =~ /^MANIFEST ([0-9a-f]{64})/m;
    like(slurp("$res/packages/cnh/manifest-$sha.json"), qr{"srv/hps-resources/starter/nixos/26.05/bzImage"}, 'cli: the starter is in the manifest');
    spit("$res/starter/nixos/26.05/bzImage", 'tampered');
    qx{"$^X" "$BIN" --resources "$res" --system "$sys" --pin "$pin" --starter nixos/26.05 2>&1};
    is($? >> 8, 3, 'cli: a set that does not verify exits 3');
    qx{"$^X" "$BIN" --resources "$res" --system "$sys" --pin "$pin" --starter nixos/25.11 2>&1};
    is($? >> 8, 4, 'cli: nothing synced for the release exits 4');
    qx{"$^X" "$BIN" --resources "$res" --system "$sys" --pin "$pin" --starter bogus 2>&1};
    is($? >> 8, 2, 'cli: a malformed --starter is a usage error');
    qx{"$^X" "$BIN" --source-only --starter nixos/26.05 --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 2, 'cli: --source-only takes no --starter');
}

done_testing;
