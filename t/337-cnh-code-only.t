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
qx{perl "$BIN" --code-only --starter nixos/26.05 --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, '--code-only with --starter is usage (2)');
qx{perl "$BIN" --code-only --image X --resources "$res" --system "$sys" 2>&1};
is($? >> 8, 2, '--code-only with an --image name that breaks the catalogue rule is usage (2) (images: t/611-cnh-code-only-image.t)');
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

# --with-ctrl-exec: the ctrl-exec tarball this IPS serves, as a full publish lists it
{
    my $ce = "$base/ce-src";
    make_path("$ce/ctrl-exec-0.14.10", "$res/packages/ctrl-exec");
    spit("$ce/ctrl-exec-0.14.10/install.sh", "#!/bin/sh\n");
    spit("$ce/ctrl-exec-0.14.10/VERSION", "0.14.10\n");
    system('tar', '-czf', "$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz", '-C', $ce, 'ctrl-exec-0.14.10') == 0 or die;
    symlink('ctrl-exec-0.14.10.tar.gz', "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz") or die;
    spit("$res/packages/ctrl-exec/ctrl-exec-api-plugins-0.14.10.deb", "deb");
    symlink('ctrl-exec-api-plugins-0.14.10.deb', "$res/packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb") or die;
    my $o2 = qx{perl "$BIN" --code-only --with-ctrl-exec --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 0, '--code-only --with-ctrl-exec exits 0') or diag $o2;
    my ($s2, $u2, $n2) = $o2 =~ /^MANIFEST ([0-9a-f]{64}) (\S+) files=(\d+)$/m;
    is($n2, 2, 'two files');
    like((split /\n/, $o2)[-1], qr/^MANIFEST /, 'MANIFEST is still the last line');
    like($o2, qr/^CTRL-EXEC 0\.14\.10 packages\/ctrl-exec\/ctrl-exec-latest\.tar\.gz sha256=[0-9a-f]{64} bytes=\d+$/m, 'a CTRL-EXEC line names the version read from the tarball');
    my $d2 = decode_json(slurp("$res/$u2"));
    is_deeply([map { $_->{path} } @{ $d2->{files} }], ['hps-system.tar.gz', 'srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz'], 'the tree, then the ctrl-exec tarball under the name bring-up reads');
    my $ent = $d2->{files}[1];
    is($ent->{url}, 'packages/ctrl-exec/ctrl-exec-latest.tar.gz', 'fetched from the name the outer IPS serves');
    is($ent->{sha256}, sha_file("$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz"), 'the content of the file the latest link names (a regular file on the far side)');
    is($ent->{size}, -s "$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz", 'its size');
    is($d2->{source}{ctrl_exec_version}, '0.14.10', 'source names the version');
    ok($d2->{source}{code_only} && !@{ $d2->{source}{pins} }, 'still code-only, no pin');
    ok(!(grep { /\.deb$/ } map { $_->{path} } @{ $d2->{files} }), 'the api-plugins deb is not carried');
    is(slurp("$res/packages/cnh/latest"), "previous\n", 'latest is not moved');
    # the same entry a full publish lists for its default package
    my $m = HPS::CnhPublish->new(resources => $res, system => $sys);
    is_deeply($m->package_entry('packages/ctrl-exec/ctrl-exec-latest.tar.gz'), $ent, 'identical to the entry a full publish lists');
    # without the option the manifest is what it was
    my $o3 = qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1};
    my ($s3) = $o3 =~ /^MANIFEST ([0-9a-f]{64}) /m;
    is(scalar @{ decode_json(slurp("$res/packages/cnh/manifest-$s3.json"))->{files} }, 1, 'without --with-ctrl-exec: one file again');
    ok(!exists decode_json(slurp("$res/packages/cnh/manifest-$s3.json"))->{source}{ctrl_exec_version}, '... and no ctrl_exec_version');
    # the plan
    my $p = $m->code_only_plan(out => "$base/scratch2", with_ctrl_exec => 1);
    is($p->{ctrl_exec}{version}, '0.14.10', 'the plan names the version');
    is($p->{ctrl_exec}{entry}{size}, $ent->{size}, '... and the size');
    ok(!defined $m->code_only_plan(out => "$base/scratch3")->{ctrl_exec}, 'a plan without the option has none');
    # version reading
    is($m->ctrl_exec_version("$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz"), '0.14.10', 'version read through the link');
    spit("$ce/ctrl-exec-0.14.10/VERSION", "0.14.11\n");
    system('tar', '-czf', "$base/disagree.tar.gz", '-C', $ce, 'ctrl-exec-0.14.10') == 0 or die;
    ok(!defined $m->ctrl_exec_version("$base/disagree.tar.gz"), 'a VERSION file that disagrees with the directory name: unreadable');
    spit("$base/notatar.tar.gz", "ctrl-exec");
    ok(!defined $m->ctrl_exec_version("$base/notatar.tar.gz"), 'not a tarball: unreadable');
    make_path("$ce/other-1.2.3");
    system('tar', '-czf', "$base/wrongname.tar.gz", '-C', $ce, 'other-1.2.3') == 0 or die;
    ok(!defined $m->ctrl_exec_version("$base/wrongname.tar.gz"), 'a name that is not ctrl-exec-X.Y.Z: unreadable (never guessed)');
    # refusals
    rename("$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz", "$base/held.tar.gz") or die;
    qx{perl "$BIN" --code-only --with-ctrl-exec --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 3, 'a dangling latest link is refused (3)');
    unlink "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz";
    qx{perl "$BIN" --code-only --with-ctrl-exec --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 4, 'no ctrl-exec tarball: not found (4)');
    spit("$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz", "not a tarball");
    my $o4 = qx{perl "$BIN" --code-only --with-ctrl-exec --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 3, 'a tarball whose version cannot be read is refused (3)');
    like($o4, qr/version of .* cannot be read/, 'says why');
    qx{perl "$BIN" --with-ctrl-exec --pin p1 --resources "$res" --system "$sys" 2>&1};
    is($? >> 8, 2, '--with-ctrl-exec without --code-only is usage (2)');
    like(qx{perl "$BIN" --help 2>&1}, qr/--with-ctrl-exec/, '--help names it');
}

done_testing;
