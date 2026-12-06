#!/usr/bin/env perl
# HPS::Vendor and bin/hps-vendor: a vendor tool is added only with the checksum the vendor
# publishes, sits under <resources>/vendor/<vendor>/ with <file>.sha256 beside it, and a file
# without a checksum is never found. Each refusal is tried both ways. The "package" here is a
# few bytes made by the test; no byte of any vendor's file is used.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Digest::SHA qw(sha256_hex);
use lib "$Bin/../lib/perl";
use HPS::Vendor;

my $tmp = tempdir(CLEANUP => 1);
my $res = "$tmp/res";
mkdir $res;
my $bytes = "pretend package bytes\n";
my $sum = sha256_hex($bytes);
my $src = "$tmp/ssacli-6.60-8.0_amd64.deb";
open(my $fh, '>', $src) or die; print $fh $bytes; close $fh;

sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }
my $v = HPS::Vendor->new(resources => $res);

# --- add
my $e = err_of(sub { $v->add('hpe', $src) });
like($e->message, qr/needs --sha256/, 'add without a checksum is refused');
$e = err_of(sub { $v->add('hpe', $src, sha256 => 'ab' x 10) });
like($e->message, qr/64 hex/, 'a short checksum is refused');
$e = err_of(sub { $v->add('hpe', $src, sha256 => 'b' x 64) });
is($e->kind, 'refused', 'a checksum the bytes do not give is refused');
ok(!-e "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb", '... and nothing was written');
$e = err_of(sub { $v->add('HPE', $src, sha256 => $sum) });
like($e->message, qr/vendor name/, 'a vendor name that is not plain is refused');
my $r = $v->add('hpe', $src, sha256 => uc $sum);
is($r->{sha256}, $sum, 'the right checksum (any case) adds the file');
ok(-f "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb", 'the file is there');
open($fh, '<', "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256") or die; my $line = <$fh>; close $fh;
is($line, "$sum  ssacli-6.60-8.0_amd64.deb\n", 'the .sha256 file is in the form sha256sum writes');
$r = $v->add('hpe', $src, sha256 => $sum);
is($r->{sha256}, $sum, 'adding the same file again is accepted');
open($fh, '>', "$tmp/other") or die; print $fh "other"; close $fh;
mkdir "$tmp/o";
rename "$tmp/other", "$tmp/o/ssacli-6.60-8.0_amd64.deb";
$e = err_of(sub { $v->add('hpe', "$tmp/o/ssacli-6.60-8.0_amd64.deb", sha256 => sha256_hex('other')) });
like($e->message, qr/exists with other bytes/, 'a file of the same name with other bytes is never replaced');

# --- find and check
my $f = $v->find('hpe', qr/\Assacli-[0-9.-]+_amd64\.deb\z/);
is($f->{sha256}, $sum, 'find: the verified file and its checksum');
is($f->{name}, 'ssacli-6.60-8.0_amd64.deb', 'find: its name');
unlink "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256";
$e = err_of(sub { $v->find('hpe', qr/\Assacli-/) });
like($e->message, qr/no checksum file/, 'find: a file without a checksum file is refused');
open($fh, '>', "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256") or die; print $fh ('0' x 64) . "  x\n"; close $fh;
$e = err_of(sub { $v->find('hpe', qr/\Assacli-/) });
like($e->message, qr/differs/, 'find: bytes that do not match the checksum file are refused');
open($fh, '>', "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256") or die; print $fh "not a sum\n"; close $fh;
$e = err_of(sub { $v->find('hpe', qr/\Assacli-/) });
like($e->message, qr/64-hex/, 'find: a checksum file that is not a checksum is refused');
open($fh, '>', "$res/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256") or die; print $fh "$sum  x\n"; close $fh;
is($v->find('hpe', qr/\Assacli-/)->{sha256}, $sum, 'find: put right, it is found again');
$e = err_of(sub { $v->find('hpe', qr/\Anothing/) });
like($e->message, qr/no file matching/, 'find: no match is refused');
$e = err_of(sub { $v->find('other', qr/./) });
like($e->message, qr/not on this boot server/, 'find: a vendor with no directory is refused');
open($fh, '>', "$tmp/ssacli-6.61-1.0_amd64.deb") or die; print $fh "newer"; close $fh;
$v->add('hpe', "$tmp/ssacli-6.61-1.0_amd64.deb", sha256 => sha256_hex('newer'));
$e = err_of(sub { $v->find('hpe', qr/\Assacli-[0-9.-]+_amd64\.deb\z/) });
like($e->message, qr/more than one file/, 'find: two matches are refused, not guessed between');
my $rows = $v->check('hpe');
is(scalar(grep { $_->{ok} } @$rows), 2, 'check: both files are good');
open($fh, '>', "$res/vendor/hpe/stray.bin") or die; print $fh "x"; close $fh;
$rows = $v->check('hpe');
my ($bad) = grep { !$_->{ok} } @$rows;
is($bad->{name}, 'stray.bin', 'check: a stray file without a checksum is reported');
like($bad->{problem}, qr/no checksum file/, '... with the reason');

# --- the verb
my $bin = "$Bin/../bin/hps-vendor";
sub verb { my @c = ($^X, $bin, @_); my $out = `@c 2>&1`; return ($? >> 8, $out) }
my ($rc, $out) = verb('check', 'hpe', '--resources', $res);
is($rc, 3, 'hps-vendor check: exit 3 with a stray file');
like($out, qr/BAD stray\.bin/, '... naming it');
like($out, qr/VENDOR-CHECK hpe files=3 bad=1\n\z/, '... and the last line');
unlink "$res/vendor/hpe/stray.bin";
($rc, $out) = verb('check', 'hpe', '--resources', $res);
is($rc, 0, 'check: exit 0 when all are good');
($rc, $out) = verb('add', 'hpe', $src, '--resources', $res);
is($rc, 2, 'hps-vendor add without --sha256: usage');
($rc, $out) = verb('add', 'hpe', $src, '--sha256', 'c' x 64, '--resources', $res);
is($rc, 3, 'hps-vendor add with a wrong checksum: exit 3');
($rc, $out) = verb('add', 'hpe', $src, '--sha256', $sum, '--resources', $res);
is($rc, 0, 'hps-vendor add: ok');
is($out, "VENDOR-ADDED hpe ssacli-6.60-8.0_amd64.deb $sum\n", '... the last line');
($rc, $out) = verb('check', 'nope', '--resources', $res);
is($rc, 4, 'a vendor with no directory: exit 4');
($rc, $out) = verb('frobnicate', 'hpe');
is($rc, 2, 'an unknown verb: usage');

done_testing;
