#!/usr/bin/env perl
# HPS::DhcpGuard::find_holder (docs/DHCP-GUARD.md, "The holder check"): does another machine
# answer ARP for an address. The ARP table text, the host's own addresses, the sender and the
# entry remover are injected: no network is touched.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::DhcpGuard;

my $G = 'HPS::DhcpGuard';
my $HDR = "IP address       HW type     Flags       HW address            Mask     Device\n";
sub row { my ($ip, $flags, $mac, $dev) = @_; return "$ip 0x1 $flags $mac * $dev\n" }
my %fast = (pause => 0, step => 0, polls => 2);

# free: the table never gains an entry; every try sends
{
    my $sent = 0;
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => ['10.0.0.10'], %fast,
        arp => sub { $HDR . row('10.0.0.1', '0x2', '02:00:00:00:00:01', 'br-prov') }, send => sub { $sent++; 1 }, del => sub { 1 });
    is($r->{state}, 'free', 'free: nothing answers');
    is($sent, 2, 'free: two tries by default');
    $sent = 0;
    HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], tries => 4, %fast, arp => sub { $HDR }, send => sub { $sent++; 1 });
    is($sent, 4, 'free: --tries is honoured');
}

# an incomplete entry (flags 0x0) is no answer
{
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $HDR . row('10.0.0.5', '0x0', '00:00:00:00:00:00', 'br-prov') }, send => sub { 1 }, del => sub { 1 });
    is($r->{state}, 'free', 'an incomplete entry is not an answer');
}

# held by another MAC: the entry appears after the datagram; a late answer (second try) counts
{
    my $sent = 0;
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $sent >= 2 ? $HDR . row('10.0.0.5', '0x2', '02:AA:BB:CC:DD:EE', 'br-prov') : $HDR },
        send => sub { $sent++; 1 }, del => sub { 1 });
    is($r->{state}, 'held', 'held: an entry appeared');
    is($r->{mac}, '02:aa:bb:cc:dd:ee', 'held: the MAC is named, lower case');
    is($sent, 2, 'held: found on the second try');
}

# an entry on another interface is not ours
{
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'enp3s0') }, send => sub { 1 }, del => sub { 1 });
    is($r->{state}, 'free', 'an entry on another interface is ignored');
}

# held here: one of this host's own addresses; nothing is sent
{
    my $sent = 0;
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => sub { ['10.0.0.1', '10.0.0.5'] }, %fast,
        arp => sub { $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov') }, send => sub { $sent++; 1 });
    is($r->{state}, 'here', 'held here: an own address');
    is($sent, 0, 'held here: nothing is sent');
}

# stale entry: complete before, removed, not confirmed -> free
{
    my $deleted = 0;
    my $table = $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov');
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $table }, send => sub { 1 }, del => sub { $deleted++; $table = $HDR; 1 });
    is($r->{state}, 'free', 'stale: an entry from before that is removed and not confirmed is no answer');
    is($deleted, 1, 'stale: removed once (gone after the first removal)');
}

# stale entry removed, then confirmed again -> held
{
    my $table = $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov');
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $table }, send => sub { $table = $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov'); 1 },
        del => sub { $table = $HDR; 1 });
    is($r->{state}, 'held', 'stale: removed, then resolved again, is held');
}

# stale entry that cannot be removed and never changes -> could not run (not held, not free)
{
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov') }, send => sub { 1 }, del => sub { 0 });
    is($r->{state}, 'error', 'stale, not removable, unchanged: not proved either way');
    like($r->{error}, qr/02:aa:bb:cc:dd:ee.*not removed|could not be removed/, 'and says why');
}

# stale entry not removable but the MAC changed: that is an answer
{
    my $n = 0;
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast,
        arp => sub { $n++ < 1 ? $HDR . row('10.0.0.5', '0x2', '02:aa:bb:cc:dd:ee', 'br-prov') : $HDR . row('10.0.0.5', '0x2', '02:11:22:33:44:55', 'br-prov') },
        send => sub { 1 }, del => sub { 0 });
    is($r->{state}, 'held', 'stale, not removable, MAC changed: held by the new MAC');
    is($r->{mac}, '02:11:22:33:44:55', 'with the new MAC');
}

# could not run
{
    my $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => [], %fast, arp => sub { $HDR }, send => sub { (undef, 'Network is unreachable') });
    is($r->{state}, 'error', 'could not run: the sender failed');
    like($r->{error}, qr/unreachable/, 'with the reason');
    $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', iface => 'br-prov', own => sub { undef }, %fast);
    is($r->{state}, 'error', 'could not run: own addresses unreadable');
    $r = HPS::DhcpGuard::find_holder(ip => 'not-an-ip', iface => 'br-prov', own => [], %fast);
    is($r->{state}, 'error', 'could not run: a bad address');
    $r = HPS::DhcpGuard::find_holder(ip => '10.0.0.5', own => [], %fast);
    is($r->{state}, 'error', 'could not run: no interface');
}

# own address parsing
is_deeply($G->can('own_addresses_from_text')->("1: lo    inet 127.0.0.1/8 scope host lo\n7: br-prov    inet 10.0.0.1/24 brd 10.0.0.255 scope global br-prov\n"),
    [ '127.0.0.1', '10.0.0.1' ], 'own addresses are read from ip -o -4 addr show');

done_testing;
