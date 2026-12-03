#!/usr/bin/env perl
# A disk of a definition may say "keep": true (docs/WORKLOADS.md "A disk that outlives its machine"): define accepts it on a later disk
# of a VM and refuses it on the first disk of a VM that boots from its disk, on a memory disk and on a host_disk, and a tenant's
# definition may carry it. A definition without "keep" behaves as it always did: no preflight look at a volume, no record of what is
# kept, destroy removes every disk and says nothing of kept disks.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use KeepFixture;

my $js = JSON::PP->new->canonical;
sub refused_def { my ($wl, $label, $def, $re) = @_; my $e = KeepFixture::err_of(sub { $wl->define($def->{name}, $js->encode($def)) });
    is(KeepFixture::kind($e), 'refused', "$label: refused (exit 3)"); like(KeepFixture::msg($e), $re, "$label: says why"); ok(!-e $wl->definition_path($def->{name}), "$label: nothing is written"); return }

#--- define accepts keep on a later disk, true or false, and stores it
{
    my ($f, $wl) = KeepFixture::setup();
    my $r = $wl->define('k1', $js->encode(KeepFixture::kdef('k1')));
    ok($r->{written}, 'a definition with a kept second disk is accepted');
    my $d = $wl->load('k1');
    ok($d->{vms}[0]{disks}[1]{keep}, 'the loaded definition keeps the flag on the data disk');
    ok(!exists $d->{vms}[0]{disks}[0]{keep}, 'and none on the root disk');
    my $x = KeepFixture::kdef('k6'); $x->{vms}[0]{disks}[1]{keep} = JSON::PP::false;
    $wl->define('k6', $js->encode($x));
    ok(!$wl->load('k6')->{vms}[0]{disks}[1]{keep}, '"keep": false is accepted and means not kept');
}

#--- every refusal
{
    my ($f, $wl) = KeepFixture::setup();
    my $m = KeepFixture::kdef('k2'); $m->{vms}[0]{disks}[1] = { name => 'data', memory => '512M', keep => JSON::PP::true };
    refused_def($wl, 'a memory disk', $m, qr/disk 'data': a disk held in memory cannot be kept/);
    my $h = KeepFixture::kdef('k3'); $h->{vms}[0]{disks}[1] = { name => 'data', host_disk => 1, keep => JSON::PP::true };
    refused_def($wl, 'a host_disk', $h, qr/disk 'data': a whole disk of the host cannot be kept/);
    my $r = KeepFixture::kdef('k4'); $r->{vms}[0]{disks}[0]{keep} = JSON::PP::true;
    refused_def($wl, 'the first disk of a VM that boots from its disk', $r, qr/vm 'k4-vm': the first disk of a VM that boots from its disk gets the image, so it cannot be kept/);
    my $s = KeepFixture::kdef('k5'); $s->{vms}[0]{disks}[1]{keep} = 'yes';
    refused_def($wl, 'a keep that is not true or false', $s, qr/keep must be true or false/);
}

#--- a definition without keep: exactly as before
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('p1', keep => 0));
    $wl->run('create', 'p1');
    my @c = KeepFixture::scripts($f);
    is(scalar(grep { $_ eq 'storage-zvol-list' } @c), 0, 'create of a definition without keep asks no node about a volume');
    is(scalar(grep { $_ eq 'storage-zvol-create' } @c), 2, 'and creates both zvols');
    ok(!defined KeepFixture::kept_rec($f, 'p1'), 'no record of kept disks is written');
    my $st = $wl->run('status', 'p1');
    ok(!exists $st->{vms}[0]{kept_disks}, 'status has no kept_disks');
    KeepFixture::reset_calls($f);
    my $d = $wl->run('destroy', 'p1');
    ok(!exists $d->{kept}, 'destroy returns no kept list');
    is(scalar(grep { $_ eq 'storage-zvol-destroy' } KeepFixture::scripts($f)), 2, 'destroy removes both zvols');
    is_deeply([ grep { /kept/ } @{ $d->{notes} // [] } ], [], 'and says nothing of kept disks');
    ok(!defined KeepFixture::kept_rec($f, 'p1'), 'still no record of kept disks');
    my $fg = $wl->forget_definition('p1');
    ok($fg, 'forget works as before');
}

done_testing;
