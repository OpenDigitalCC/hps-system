#!/usr/bin/env perl
# HPS::FileHash (docs/DEVELOPER.md "Hashing a file"): the byte count against the size, one repeat on a
# mismatch, a warning naming both passes, and a refusal with the figures when the repeat does not agree.
# The reader is replaced (HPS::FileHash::$PASS) to give a short read, which a plain file never does.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::FileHash;
use HPS::Pins;

my $base = tempdir(CLEANUP => 1);
sub spew { my ($f, $t) = @_; open(my $fh, '>:raw', $f) or die "$f: $!"; print {$fh} $t; close $fh }
my $content = join('', map { "line $_\n" } 1 .. 5000);
my $sha = Digest::SHA::sha256_hex($content);
my $size = length $content;
my $f = "$base/data.bin";
spew($f, $content);
my @warn;
my $cb = sub { push @warn, $_[0] };

# A reader that gives the listed results one per call, then the real one.
sub scripted {
    my @q = @_;
    return sub { my $file = shift; return @q ? shift @q : HPS::FileHash::_real_pass($file) };
}
sub short_pass { my ($bytes) = @_; my $part = substr($content, 0, $bytes);
    return { hex => Digest::SHA::sha256_hex($part), raw => Digest::SHA::sha256($part), bytes => $bytes, size_before => $size, size_after => $size, error => undef } }

#--- sha256 -----------------------------------------------------------------------------------
my ($hex, $raw) = HPS::FileHash::sha256($f, warn => $cb);
is($hex, $sha, 'sha256: the digest of a whole read');
is(unpack('H*', $raw), $sha, 'sha256: and the raw form');
is(scalar @warn, 0, 'sha256: no warning when the count matches the size');
is(scalar(() = HPS::FileHash::sha256("$base/missing", warn => $cb)), 0, 'sha256: an unreadable file gives an empty list');
spew("$base/empty", '');
is((HPS::FileHash::sha256("$base/empty", warn => $cb))[0], Digest::SHA::sha256_hex(''), 'sha256: an empty file is consistent');

{
    local $HPS::FileHash::PASS = scripted(short_pass(1000));
    ($hex) = HPS::FileHash::sha256($f, warn => $cb);
    is($hex, $sha, 'sha256: a short read is repeated and the second pass used');
    is(scalar @warn, 1, 'sha256: one warning');
    like($warn[0], qr/\Q$f\E: first pass gave sha256 [0-9a-f]{64} \(hashed 1000 of $size bytes\); second pass gave $sha \(hashed $size of $size bytes\)/, 'sha256: the warning names the file, both hashes and both byte counts');
}
{
    local $HPS::FileHash::PASS = scripted(short_pass(1000), short_pass(2000));
    my $ok = eval { HPS::FileHash::sha256($f, warn => $cb); 1 };
    ok(!$ok, 'sha256: a short read that persists dies');
    like($@, qr/\Q$f\E: sha256 [0-9a-f]{64} is not trustworthy, hashed 2000 of $size bytes; the first pass gave [0-9a-f]{64} \(hashed 1000 of $size bytes\)/, 'sha256: the message gives file, hash, bytes and size');
}
@warn = ();
{
    my $grow = { %{ short_pass(500) }, size_after => $size + 10 };    # the size moved while it was read
    local $HPS::FileHash::PASS = scripted($grow);
    HPS::FileHash::sha256($f, warn => $cb);
    is(scalar @warn, 1, 'sha256: a size that changed during the pass is a mismatch too');
}
{
    local $HPS::FileHash::PASS = scripted({ %{ short_pass($size) }, error => 'read error: Input/output error' });
    @warn = ();
    HPS::FileHash::sha256($f, warn => $cb);
    like($warn[0], qr/read error: Input\/output error/, 'sha256: a read error is reported in the warning');
}

#--- check ------------------------------------------------------------------------------------
@warn = ();
my $c = HPS::FileHash::check($f, $sha, warn => $cb);
ok($c->{ok}, 'check: a good file passes');
is($c->{bytes}, $size, 'check: bytes hashed');
is(scalar @warn, 0, 'check: silently');
{
    local $HPS::FileHash::PASS = scripted(short_pass(1000));
    $c = HPS::FileHash::check($f, $sha, warn => $cb);
    ok($c->{ok}, 'check: a short first pass whose repeat agrees passes');
    is(scalar @warn, 1, 'check: with a warning');
    like($warn[0], qr/\Q$f\E: first pass gave sha256 [0-9a-f]{64} \(hashed 1000 of $size bytes\), expected $sha; second pass gave $sha \(hashed $size of $size bytes\); passed on the second/, 'check: it names the file, both hashes and both byte counts');
}
{
    local $HPS::FileHash::PASS = scripted(short_pass(1000), short_pass(1500));
    $c = HPS::FileHash::check($f, $sha, warn => $cb);
    ok(!$c->{ok}, 'check: a repeat that still differs fails');
    is($c->{bytes}, 1500, 'check: bytes hashed of the last pass');
    is($c->{size}, $size, 'check: file size');
    like($c->{message}, qr/\Asha256 [0-9a-f]{64}, expected $sha; hashed 1500 of $size bytes\z/, 'check: the message has found, expected, bytes and size');
}
@warn = ();
$c = HPS::FileHash::check($f, 'a' x 64, warn => $cb);
ok(!$c->{ok}, 'check: a whole read with another hash fails');
like($c->{message}, qr/\Asha256 $sha, expected a{64}; hashed $size of $size bytes\z/, 'check: the real hash is named');
is(scalar @warn, 0, 'check: a genuine mismatch is repeated but not warned about');
$c = HPS::FileHash::check("$base/missing", $sha, warn => $cb);
ok(!$c->{ok} && $c->{message} eq 'unreadable', 'check: an unreadable file');

#--- the callers ----------------------------------------------------------------------------------
{
    my @fail;
    HPS::Pins::_check_path($f, 'x/file', $sha, $size, \@fail);
    is(scalar @fail, 0, 'Pins::_check_path: a good file');
    local $HPS::FileHash::PASS = scripted(short_pass(10), short_pass(20));
    HPS::Pins::_check_path($f, 'x/file', $sha, $size, \@fail);
    is(scalar @fail, 1, 'Pins::_check_path: a persistent short read is a failure');
    like($fail[0]{reason}, qr/\Asha256 [0-9a-f]{64}, expected $sha; hashed 20 of $size bytes\z/, 'Pins::_check_path: the reason has the figures');
}
{
    local $SIG{__WARN__} = sub { push @warn, @_ };
    @warn = ();
    my @fail;
    local $HPS::FileHash::PASS = scripted(short_pass(10));
    HPS::Pins::_check_path($f, 'x/file', $sha, $size, \@fail);
    is(scalar @fail, 0, 'Pins::_check_path: a short read cured by the repeat passes');
    like($warn[0] // '', qr/passed on the second/, 'Pins::_check_path: and warns on STDERR by default');
}

done_testing;
