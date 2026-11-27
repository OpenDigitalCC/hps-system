#!/usr/bin/env perl
# The DHCP reservation follows the port a host booted from: the job kind dhcp-follow
# (allowlist, fast lane, command), the DHCPRELEASE that ends the previous port's lease
# (HPS::DhcpRelease), and bin/hps-dhcp-follow end to end with a stub regeneration.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Socket qw(AF_INET SOCK_DGRAM inet_aton pack_sockaddr_in unpack_sockaddr_in INADDR_LOOPBACK);
use IO::Select;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Jobs;
use HPS::DhcpRelease;

my $FOLLOW = "$Bin/../bin/hps-dhcp-follow";

sub spit  { open(my $fh, '>:raw', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh; chmod 0755, $_[0] if $_[2] }
sub slurp { open(my $fh, '<:raw', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

# --- the job kind -----------------------------------------------------------------
is(HPS::Jobs::validate('dhcp-follow', '525400000001', '38eaa73603d8'), undef, 'two 12-hex MACs are allowed');
like(HPS::Jobs::validate('dhcp-follow', '525400000001'), qr/needs <host mac>/, 'one argument is refused');
like(HPS::Jobs::validate('dhcp-follow', '52:54:00:00:00:01', '38eaa73603d8'), qr/12 lowercase hex/, 'a MAC with colons is refused');
like(HPS::Jobs::validate('dhcp-follow', '525400000001', '38eaa73603d8', 'x'), qr/needs <host mac>/, 'a third argument is refused');
is(HPS::Jobs::lane_of('dhcp-follow'), 'pairing', 'it runs in the fast lane, never behind a storage-up');
is(HPS::Jobs::lane_of('dhcp-bogus'), 'work', 'an unknown dhcp- name is not a kind');
is_deeply([ HPS::Jobs::command('dhcp-follow', [ '525400000001', '38eaa73603d8' ], dhcp => '/x/hps-dhcp-follow') ],
    [ '/x/hps-dhcp-follow', '525400000001', '38eaa73603d8' ], 'the command is the program and the two MACs');

# --- the lease file and the packet ---------------------------------------------------
my $text = "1795790000 52:54:00:00:00:01 10.100.1.10 sch-001 01:52:54:00:00:00:01\n"
    . "1795790000 38:ea:a7:36:03:d8 10.100.1.150 * *\n"
    . "garbage line\n";
my $rows = HPS::DhcpRelease::lease_rows($text);
is(scalar @$rows, 2, 'two lease rows are read, the garbage line is not');
is_deeply(HPS::DhcpRelease::leases_of($rows, '525400000001', '10.100.1.10'), [ $rows->[0] ], 'the lease of that MAC on that address');
is_deeply(HPS::DhcpRelease::leases_of($rows, '525400000001', '10.100.1.11'), [], 'none on another address');
is_deeply(HPS::DhcpRelease::leases_of($rows, '38eaa73603d8', '10.100.1.10'), [], 'none for another MAC');

my $pkt = HPS::DhcpRelease::build_release(ip => '10.100.1.10', mac => '52:54:00:00:00:01', server => '10.100.1.1',
    client_id => '01:52:54:00:00:00:01', xid => 7);
is(length $pkt, 300, 'the packet is padded to 300 bytes');
is(unpack('C', $pkt), 1, 'op BOOTREQUEST');
is(unpack('H*', substr($pkt, 12, 4)), '0a64010a', 'ciaddr is the leased address');
is(unpack('H*', substr($pkt, 28, 6)), '525400000001', 'chaddr is the previous port');
is(unpack('H*', substr($pkt, 236, 4)), '63825363', 'magic cookie');
my $opts = substr($pkt, 240);
is(substr(unpack('H*', $opts), 0, 38), '350107' . '36040a640101' . '3d0701525400000001' . 'ff', 'options: 53=7, 54=server, 61=client id, end');
my $star = HPS::DhcpRelease::build_release(ip => '10.100.1.10', mac => '525400000001', server => '10.100.1.1', client_id => '*');
unlike(unpack('H*', substr($star, 240)), qr/3d/, 'a lease with no client id sends none');
ok(!eval { HPS::DhcpRelease::build_release(ip => '10.100.1.10', mac => 'nope', server => '10.100.1.1'); 1 }, 'a bad MAC dies');

# --- sending it ------------------------------------------------------------------------
socket(my $rx, AF_INET, SOCK_DGRAM, 0) or die;
bind($rx, pack_sockaddr_in(0, INADDR_LOOPBACK)) or die;
my ($port) = unpack_sockaddr_in(getsockname($rx));
my ($ok, $why) = HPS::DhcpRelease::send_release($pkt, dest => '127.0.0.1', dest_port => $port, local_port => 0);
ok($ok, 'the packet is sent') or diag $why;
ok(IO::Select->new($rx)->can_read(2), 'and arrives');
recv($rx, my $got, 1500, 0);
is($got, $pkt, 'unchanged');

# --- the program, end to end --------------------------------------------------------------
my $f = StorageFixture::setup();
$f->{reg}->host_set('525400000001', 'IP', '10.100.1.10');
my $dir = tempdir(CLEANUP => 1);
spit("$dir/leases", "1795790000 52:54:00:00:00:02 10.100.1.10 sch-001 01:52:54:00:00:00:02\n"
    . "1795790000 52:54:00:00:00:03 10.100.1.12 other *\n");
spit("$dir/regen", "#!/bin/bash\necho \"regen \$*\" >> $dir/calls.log\nexit \${REGEN_EXIT:-0}\n", 1);
my %env = (
    HPS_CONFIG_BASE => $f->{base}, HPS_SYSTEM_REGISTRY => "$f->{base}/system.db",
    HPS_DNSMASQ_LEASES => "$dir/leases", HPS_DHCP_REGEN_CMD => "$dir/regen",
    HPS_DHCP_RELEASE_DEST => '127.0.0.1', HPS_DHCP_RELEASE_PORT => $port, HPS_DHCP_RELEASE_LPORT => 0,
);
{
    local @ENV{ keys %env } = values %env;
    my $out = qx{$FOLLOW 525400000001 525400000002 2>&1};
    is($? >> 8, 0, 'hps-dhcp-follow exits 0') or diag $out;
    like($out, qr/released 10\.100\.1\.10 held by 525400000002/, 'it says the previous port was released');
    like(slurp("$dir/calls.log"), qr/^regen dns-dhcp$/m, 'and regenerated the DHCP files through the existing program, once');
    is(scalar(() = slurp("$dir/calls.log") =~ /regen/g), 1, 'exactly once');
    ok(IO::Select->new($rx)->can_read(2), 'a DHCPRELEASE reached the socket');
    recv($rx, my $rel, 1500, 0);
    is(unpack('H*', substr($rel, 28, 6)), '525400000002', 'for the previous port, not the new one');
    like(unpack('H*', substr($rel, 240)), qr/3d0701525400000002/, 'with the client id its lease was made with');

    unlink "$dir/calls.log";
    $out = qx{$FOLLOW 525400000001 525400000009 2>&1};
    is($? >> 8, 0, 'a previous port with no lease is not a failure');
    like($out, qr/no lease of 525400000009 on 10\.100\.1\.10/, 'and is said');
    ok(!IO::Select->new($rx)->can_read(0.3), 'nothing is sent');
    like(slurp("$dir/calls.log"), qr/regen dns-dhcp/, 'the files are still regenerated');

    local $ENV{REGEN_EXIT} = 3;
    $out = qx{$FOLLOW 525400000001 525400000009 2>&1};
    is($? >> 8, 1, 'a failed regeneration is exit 1');
    like($out, qr/not regenerated/, 'and is said');

    $out = qx{$FOLLOW nonsense 525400000009 2>&1};
    is($? >> 8, 2, 'a bad argument is a usage error');
}

done_testing;
