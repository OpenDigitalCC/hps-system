#!/usr/bin/env perl
# The lab proof of 4 December 2026 (proof 12): `status` of a stopped machine exited 1 ("node shut off (a node call failed)", mirrors unknown) because
# mirror-status answers exit 3 "<mirror> is not a mirror on this node" for a mirror that is stopped, which is the normal state of a stopped machine.
# It is now said as such and the answer is ok. The same answer for a machine recorded running is still a failure.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload;

my ($f, $wl, $sim) = MoveFixture::setup();
MoveFixture::stopped($wl, 'web');
my $r = $wl->run('status', 'web');
ok($r->{ok}, 'status of a stopped machine: ok') or diag explain $r->{vms};
my ($v) = @{ $r->{vms} };
is($v->{state}, 'shut off', 'the node says shut off');
ok($v->{ok}, 'the VM has no failed call');
ok(scalar(@{ $v->{mirrors} }), 'it has mirrors');
is_deeply([ map { $_->{state} } @{ $v->{mirrors} } ], [ ('not assembled (the machine is stopped)') x scalar @{ $v->{mirrors} } ], 'each said to be not assembled, not unknown');

# a real failure is not hidden: the machine is recorded running and the node does not know its mirror
$wl->run('start', 'web');
$sim->{mirror} = {};
$r = $wl->run('status', 'web');
ok(!$r->{ok}, 'a running machine whose mirror the node does not know: still a failure');
ok(!$r->{vms}[0]{ok}, "the VM says a call failed (bin/hps-workload prints that)");

# a node that fails the call another way (exit 1) for a stopped machine is a failure too
$wl->run('stop', 'web');
$sim->fail_once(MoveFixture::mac($f, 'ca'), 'mirror-status', 1);
$r = $wl->run('status', 'web');
ok(!$r->{ok}, 'a stopped machine whose mirror-status fails (exit 1): a failure');
done_testing;
