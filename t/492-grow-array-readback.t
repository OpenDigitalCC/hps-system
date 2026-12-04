#!/usr/bin/env perl
# grow-disk records a new size only when the node reports the array (and the guest's disk) AT it. The lab proof of 3 December 2026
# (G1, G5, G6): mirror-grow answered grown=no exit 0 with the array at the old size, and HPS recorded the new size. Here the
# simulated mirror-grow does exactly that (md_stuck): the run fails, the machine's record, the tenant's count and the kept record's
# grown_to are untouched, the kept disk stays at growing_to, and a second run (the array able to grow) finishes. The same for the
# stopped machine (and its mirror is stopped again) and for the guest's disk that did not take the size.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use GrowFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my ($W, $VM) = ('web', 'web-vm');
my $MIRROR = 'web-vm-root';
sub grow { my ($wl, $size, $disk) = @_; return $wl->run('grow-disk', $W, vm => $VM, disk => $disk // 'root', size => $size) }
sub ca { my ($f) = @_; return MoveFixture::mac($f, 'ca') }

for my $mode (qw(running stopped)) {
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W, stopped => $mode eq 'stopped');
    my $before = GrowFixture::disk_mib($wl, 'acme');
    $sim->{md_stuck} = 1;
    my $e = MoveFixture::err_of(sub { grow($wl, '12G') });
    is(MoveFixture::kind($e), 'failed', "$mode: grown=no with the array at the old size is a failure");
    like(MoveFixture::msg($e), qr/mirror-grow \Q$MIRROR\E: the array uses \d+ KiB, not the 12G asked \(grown=no\).*the size is not recorded.*run grow-disk web web-vm root 12G again/s, "$mode: it names the array's size and how to finish");
    ok(!defined GrowFixture::grown_to($f, $W, $VM, 'root'), "$mode: the machine's record has no new size");
    is(GrowFixture::disk_mib($wl, 'acme'), $before, "$mode: the tenant is not counted the new size");
    is($sim->arr_of(ca($f), $MIRROR), 10240, "$mode: the array is still 10G");
    is($sim->{mirror}{ ca($f) . " $MIRROR" }, undef, "$mode: the mirror the run assembled is stopped again") if $mode eq 'stopped';
    is(scalar(@{ $sim->{vmres} }), 0, "$mode: the guest was not resized") if $mode eq 'running';
    $sim->{md_stuck} = 0;
    $sim->reset;
    ok(grow($wl, '12G')->{ok}, "$mode: a second run finishes");
    is($sim->arr_of(ca($f), $MIRROR), 12288, "$mode: the array is 12G");
    is(GrowFixture::grown_to($f, $W, $VM, 'root'), '12G', "$mode: and only now the record says 12G");
    is(GrowFixture::disk_mib($wl, 'acme'), 2 * 12288, "$mode: the tenant is counted 12G on each leg");
}

# a node on an older bundle prints no used_kib: not a size HPS can take
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    $sim->{no_used_kib} = 1;
    my $e = MoveFixture::err_of(sub { grow($wl, '12G') });
    is(MoveFixture::kind($e), 'failed', 'a mirror-grow that reports no size is a failure');
    like(MoveFixture::msg($e), qr/did not report the size of the array/, 'and says so');
    ok(!defined GrowFixture::grown_to($f, $W, $VM, 'root'), 'nothing recorded');
}

# the guest's disk did not take the size after md grew: not recorded, the second run finishes
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    $sim->{guest_stale} = 1;
    my $e = MoveFixture::err_of(sub { grow($wl, '12G') });
    is(MoveFixture::kind($e), 'failed', 'a guest disk that stays small is a failure');
    like(MoveFixture::msg($e), qr/vm-disk-resize web-vm: the guest's disk is 2147483648 bytes, not the 12G asked/, 'it names the size the node read back');
    ok(!defined GrowFixture::grown_to($f, $W, $VM, 'root'), 'the machine\'s record has no new size');
    $sim->{guest_stale} = 0;
    $sim->reset;
    ok(grow($wl, '12G')->{ok}, 'a second run finishes (md already at the size, the guest resized)');
    is(GrowFixture::grown_to($f, $W, $VM, 'root'), '12G', 'and records 12G');
}

# a kept mirrored disk: growing_to stays until the array is at the size; grown_to is never written early
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W, data => '2G', keep => 1);
    $sim->{md_stuck} = 1;
    my $e = MoveFixture::err_of(sub { grow($wl, '3G', 'data') });
    is(MoveFixture::kind($e), 'failed', 'kept disk: the stuck array is a failure');
    my $k = (grep { $_->{disk} eq 'data' } @{ $wl->kept_record($W)->{disks} })[0];
    is($k->{growing_to}, '3G', 'kept disk: the record stays at growing_to');
    ok(!defined $k->{grown_to}, 'kept disk: no grown_to');
    $sim->{md_stuck} = 0;
    ok(grow($wl, '3G', 'data')->{ok}, 'kept disk: a second run finishes');
    $k = (grep { $_->{disk} eq 'data' } @{ $wl->kept_record($W)->{disks} })[0];
    is($k->{grown_to}, '3G', 'kept disk: grown_to is 3G now');
    ok(!defined $k->{growing_to}, 'kept disk: growing_to is gone');
}

done_testing;
