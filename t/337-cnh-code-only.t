#!/usr/bin/env perl
# hps-cnh-publish --code-only: a manifest of the hps-system tree alone (no pin, package, image or
# starter), what it holds, that `latest` is left alone, and the plan form that writes nothing under
# the served directory.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use Digest::SHA;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::CnhPublish;

my $BIN = "$Bin/../bin/hps-cnh-publish";

sub spit { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha_file { my $d = Digest::SHA->new(256); $d->addfile($_[0], 'b'); $d->hexdigest }

my $base = tempdir(CLEANUP => 1);
my ($res, $sys) = ("$base/res", "$base/sys");
make_path("$sys/scripts", "$sys/bin", "$res/packages/cnh");
spit("$sys/scripts/run-hps.sh", "#!/bin/bash\n");
spit("$sys/bin/tool", "one\n");
spit("$res/packages/cnh/latest", "previous\n");
# a resources tree with NO nixos/, no packages/ctrl-exec, no images, no starter: nothing but the cnh dir

my $out = qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 0, '--code-only exits 0 with no pin, package, image or starter on the IPS') or diag $out;
my ($sha, $url, $n) = $out =~ /^MANIFEST ([0-9a-f]{64}) (\S+) files=(\d+)$/m;
ok($sha, 'the last line is MANIFEST <sha256> <url> files=<n>');
is($n, 1, 'one file');
is($url, "packages/cnh/manifest-$sha.json", 'the url names the manifest by its sha256');
my $mf = "$res/$url";
is(sha_file($mf), $sha, 'the manifest file hashes to the sha256 printed');
my $doc = decode_json(slurp($mf));
is($doc->{schema}, 'hps-cnh-manifest/1', 'schema cnh-ips-bootstrap checks');
is(scalar @{ $doc->{files} }, 1, 'the files list holds one entry');
my $e = $doc->{files}[0];
is($e->{path}, 'hps-system.tar.gz', 'it is the tree tarball');
like($e->{url}, qr{^packages/cnh/hps-system-[0-9a-f]{16}\.tar\.gz$}, 'served from packages/cnh');
is($e->{sha256}, sha_file("$res/$e->{url}"), 'its hash is the tarball on disk');
is($e->{size}, -s "$res/$e->{url}", 'its size is the tarball on disk');
is_deeply($doc->{source}{pins}, [], 'source.pins is empty');
ok($doc->{source}{code_only}, 'source.code_only is true');
ok(!exists $doc->{source}{starters}, 'no starters');
is(join(',', sort keys %$doc), 'created_at,files,schema,source', 'no other top-level field');
is(slurp("$res/packages/cnh/latest"), "previous\n", 'latest is not moved: it names the newest full manifest');
my @tar = sort grep { /^\.\/(?:scripts\/run-hps\.sh|bin\/tool)$/ } split /\n/, qx{tar -tzf "$res/$e->{url}"};
is_deeply(\@tar, ['./bin/tool', './scripts/run-hps.sh'], 'the tarball holds the tree');
is(scalar(() = glob("$res/nixos/* $res/images/* $res/starter/*")), 0, 'nothing but packages/cnh was written under resources');

# the same tree gives the same tarball (reproducible), so a repeat fetches nothing
my $again = qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1};
my $m2 = HPS::CnhPublish->new(resources => $res, system => $sys);
is(sha_file("$res/$e->{url}"), $e->{sha256}, 'the same tree gives the same tarball');

# usage
qx{perl "$BIN" --code-only --pin p1 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, '--code-only with --pin is usage (2)');
qx{perl "$BIN" --code-only --image x --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, '--code-only with --image is usage (2)');
qx{perl "$BIN" --code-only --source-only --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, '--code-only with --source-only is usage (2)');
qx{perl "$BIN" --code-only --resources "$res" --system "$base/none" 2>&1};
is($? >> 8, 4, 'a tree without scripts/run-hps.sh is not found (4)');
like(qx{perl "$BIN" --help 2>&1}, qr/--code-only/, '--help names --code-only');

# the plan: nothing under the served directory
{
    my $before = join ',', sort map { s{^\Q$res\E/}{}r } glob("$res/packages/cnh/*");
    my $scratch = "$base/scratch";
    my $plan = $m2->code_only_plan(out => $scratch);
    is($plan->{tarball}{sha256}, $e->{sha256}, 'the plan names the tarball publish would write');
    ok(-f "$scratch/" . ($plan->{tarball}{url} =~ s{.*/}{}r), 'it was built in the scratch directory');
    is(join(',', sort map { s{^\Q$res\E/}{}r } glob("$res/packages/cnh/*")), $before, 'the served directory is unchanged');
    eval { $m2->code_only_plan };
    like($@->message, qr/scratch directory/, 'a plan with no scratch directory is refused');
}

done_testing;
