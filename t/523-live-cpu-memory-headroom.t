#!/usr/bin/env perl
# Live change of vCPUs and memory: vm-define defines every guest with a maximum equal to what it has (<memory> = <currentMemory>,
# <vcpu> with no current), so libvirt has no headroom and the edit of a running machine stays NEXT START, with the reason.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

# the dry run of a memory or vcpu edit of a running machine says why it waits and what the machine is defined with (no headroom today)
{
    my ($f4, $wl4) = EditFixture::setup();
    EditFixture::running($wl4, 'web');
    my $r = EditFixture::edit($wl4, 'web', sub { $_[0]{vms}[0]{memory_mib} += 512; $_[0]{vms}[0]{vcpus} += 1 }, dry_run => 1);
    my %c = map { $_->{field} => $_ } @{ $r->{edit}{changes} };
    is($c{'vm web-vm memory_mib'}{class}, 'NEXT START', 'memory: NEXT START');
    like($c{'vm web-vm memory_mib'}{why}, qr/maximum equal to its memory.*no room above it/, 'with the reason: no headroom above the memory it has');
    like($c{'vm web-vm vcpus'}{why}, qr/no <current>.*no CPU can be added live/, 'vcpus: the same, and a removal is not offered either');
}

done_testing;
