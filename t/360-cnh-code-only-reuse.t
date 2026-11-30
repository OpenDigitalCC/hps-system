#!/usr/bin/env perl
# A repeat code-only publish of identical content reuses the newest code-only manifest: same id, no new
# file, a line saying so; a one-byte change gives a new manifest and tarball; the prune still runs.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::CnhPublish;

my $BIN = "$Bin/../bin/hps-cnh-publish";

sub spit { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }

my $base = tempdir(CLEANUP => 1);
my ($res, $sys) = ("$base/res", "$base/sys");
make_path("$sys/scripts", "$sys/bin", "$res/packages/cnh");
spit("$sys/scripts/run-hps.sh", "#!/bin/bash\n");
spit("$sys/bin/tool", "one\n");

sub manifests { return sort map { s{.*/}{}r } glob("$res/packages/cnh/manifest-*.json") }
sub trees     { return sort map { s{.*/}{}r } glob("$res/packages/cnh/hps-system-*.tar.gz") }
sub all_files { return join ',', sort map { s{.*/}{}r } glob("$res/packages/cnh/*") }
sub publish   { return qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1} }

my $o1 = publish();
is($? >> 8, 0, 'first publish ok') or diag $o1;
my ($s1) = $o1 =~ /^MANIFEST ([0-9a-f]{64}) /m;
unlike($o1, qr/^reused:/m, 'the first publish is not a reuse');
my $before = all_files();

# the manifest is older than the clock tick that would change created_at
my $old = time - 3600;
utime($old, $old, "$res/packages/cnh/manifest-$s1.json");
sleep 1;

my $o2 = publish();
is($? >> 8, 0, 'repeat publish ok') or diag $o2;
my ($s2) = $o2 =~ /^MANIFEST ([0-9a-f]{64}) /m;
is($s2, $s1, 'same manifest id');
like($o2, qr/^reused: the files are identical to the newest code-only manifest \(published \d{4}-\d\d-\d\dT[\d:]+Z\); no new manifest or tarball was written$/m, 'a line says it was reused');
unlike($o2, qr/\b(?:failed|refused|denied|error)\b/i, 'the reuse line carries no severity word');
is(scalar(my @m = manifests()), 1, 'one manifest');
is(scalar(my @t = trees()), 1, 'one tarball');
is(all_files(), $before, 'no new file written');
ok((stat "$res/packages/cnh/manifest-$s1.json")[9] > $old + 1800, 'the reused manifest is renewed so the prune keeps it');
like((split /\n/, $o2)[-1], qr/^MANIFEST $s1 packages\/cnh\/manifest-$s1\.json files=1$/, 'MANIFEST is still the last line');

# the module result
my $r = HPS::CnhPublish->new(resources => $res, system => $sys)->publish_code_only(no_prune => 1);
ok($r->{reused}, 'the module reports reused');
is($r->{sha256}, $s1, 'with the same id');

# a one-byte change: a new manifest and tarball
spit("$sys/bin/tool", "onf\n");
my $o3 = publish();
my ($s3) = $o3 =~ /^MANIFEST ([0-9a-f]{64}) /m;
isnt($s3, $s1, 'a one-byte change gives a new manifest');
unlike($o3, qr/^reused:/m, '... not reused');
is(scalar(my @m3 = manifests()), 2, 'two manifests');
is(scalar(my @t3 = trees()), 2, 'two tarballs');

# the newest is the one compared: going back to the old content is a new publish, not a reuse of the older manifest
spit("$sys/bin/tool", "one\n");
my $o4 = publish();
my ($s4) = $o4 =~ /^MANIFEST ([0-9a-f]{64}) /m;
unlike($o4, qr/^reused:/m, 'only the newest code-only manifest is compared');
is(scalar(my @t4 = trees()), 2, 'the old tarball is found again and not rewritten under a new name');

# repeat of that: reuse again
my $o5 = publish();
my ($s5) = $o5 =~ /^MANIFEST ([0-9a-f]{64}) /m;
is($s5, $s4, 'and a repeat of it is reused');

# a manifest whose bytes do not hash to its name is not trusted
{
    my $name = "manifest-$s5.json";
    my $text = slurp("$res/packages/cnh/$name");
    spit("$res/packages/cnh/$name", $text . ' ');
    sleep 1;    # created_at moves, so the new manifest has another name
    my $o6 = publish();
    my ($s6) = $o6 =~ /^MANIFEST ([0-9a-f]{64}) /m;
    isnt($s6, $s5, 'a tampered manifest is not reused');
    unlike($o6, qr/^reused:/m, '... and no reuse line');
}

# ctrl-exec carried: the same ctrl-exec tarball reuses, a different one does not
{
    my $ce = "$base/ce-src";
    make_path("$ce/ctrl-exec-0.14.10", "$res/packages/ctrl-exec");
    spit("$ce/ctrl-exec-0.14.10/install.sh", "#!/bin/sh\n");
    spit("$ce/ctrl-exec-0.14.10/VERSION", "0.14.10\n");
    system('tar', '-czf', "$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz", '-C', $ce, 'ctrl-exec-0.14.10') == 0 or die;
    symlink('ctrl-exec-0.14.10.tar.gz', "$res/packages/ctrl-exec/ctrl-exec-latest.tar.gz") or die;
    my $w = sub { qx{perl "$BIN" --code-only --with-ctrl-exec --resources "$res" --system "$sys" 2>&1} };
    my $a = $w->();
    my ($sa) = $a =~ /^MANIFEST ([0-9a-f]{64}) \S+ files=2$/m;
    ok($sa, 'with ctrl-exec: a manifest of two files');
    unlike($a, qr/^reused:/m, 'not reused: the newest code-only manifest held one file');
    my $b = $w->();
    my ($sb) = $b =~ /^MANIFEST ([0-9a-f]{64}) /m;
    is($sb, $sa, 'the same with ctrl-exec: reused');
    like($b, qr/^reused: /m, '... with its line');
    like($b, qr/^CTRL-EXEC 0\.14\.10 /m, 'the CTRL-EXEC line is still printed');
    spit("$ce/ctrl-exec-0.14.10/install.sh", "#!/bin/sh\necho x\n");
    system('tar', '-czf', "$res/packages/ctrl-exec/ctrl-exec-0.14.10.tar.gz", '-C', $ce, 'ctrl-exec-0.14.10') == 0 or die;
    my $c = $w->();
    my ($sc) = $c =~ /^MANIFEST ([0-9a-f]{64}) /m;
    isnt($sc, $sa, 'a changed ctrl-exec tarball gives a new manifest');
}

# the prune still ends a reused publish
{
    my $o = qx{perl "$BIN" --code-only --resources "$res" --system "$sys" 2>&1};
    like($o, qr/^prune: /m, 'the prune line is printed');
}

done_testing;
