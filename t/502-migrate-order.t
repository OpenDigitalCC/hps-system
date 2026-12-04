#!/usr/bin/env perl
# The lab proof of 4 December 2026 (F12): `migrate --to tch-001` ended with "vm-define ... refused: --disk '/dev/md/<mirror>' does not
# exist" because the destination was told to define the guest before its mirror was assembled. The device of a mirror exists only while
# it is assembled on that host, so on the destination (and on the way back) every mirror is assembled before the guest is defined, in
# the plan (a dry run) and in the run. The simulated nodes refuse a vm-define whose --disk device is not assembled on that host, as the
# node script does.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use HPS::Workload::Migrate;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub fresh { my ($f, $wl, $sim) = MigrateFixture::setup(); MigrateFixture::running($wl, 'web'); $sim->reset; $sim->{log} = []; return ($f, $wl, $sim) }
sub idx { my ($l, $re) = @_; for my $i (0 .. $#$l) { return $i if $l->[$i] =~ $re } return -1 }

# the plan
{
    my ($f, $wl, $sim) = fresh();
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb', dry_run => 1);
    my @s = map { $_->{script} } @{ $r->{plan} };
    my ($asm, $def) = (idx(\@s, qr/\Amirror-assemble\z/), idx(\@s, qr/\Avm-define\z/));
    ok($asm >= 0 && $def >= 0, 'the plan assembles and defines');
    ok($asm < $def, 'the plan assembles the mirror BEFORE the define') or diag "@s";
}

# the run: the simulated node refuses a define whose mirror is not there
{
    my ($f, $wl, $sim) = fresh();
    my $cb = MoveFixture::mac($f, 'cb');
    my @calls = grep { $_->{mac} eq $cb } $sim->calls;
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb');
    ok($r->{migrated}, 'migrated: the define found its mirror');
    my @on = map { $_->{script} } grep { $_->{mac} eq $cb } $sim->calls;
    ok(idx(\@on, qr/\Amirror-assemble\z/) < idx(\@on, qr/\Avm-define\z/), 'on the destination: mirror-assemble, then vm-define');
}

# a define with no mirror under it is refused by the simulated node (so the tests can tell the two orders apart)
{
    my ($f, $wl, $sim) = fresh();
    my $cb = MoveFixture::mac($f, 'cb');
    my $a = $sim->call(mac => $cb, script => 'vm-define', args => [ 'web-vm', '--disk', '/dev/md/web-vm-root' ], input => undef);
    is($a->{rc}, 3, 'vm-define of a device that is not assembled: refused (3)');
    like($a->{stderr}, qr/--disk '\/dev\/md\/web-vm-root' does not exist/, 'with the node script\'s words');
    delete $sim->{mirror}{MoveFixture::mac($f, 'ca') . ' web-vm-root'};    # the source has let go of the array (the simulated node refuses an assemble in two places)
    $sim->call(mac => $cb, script => 'mirror-assemble', args => [ 'web-vm-root' ], input => undef);
    is($sim->call(mac => $cb, script => 'vm-define', args => [ 'web-vm', '--disk', '/dev/md/web-vm-root' ], input => undef)->{rc}, 0, 'and accepted once it is');
}

done_testing;
