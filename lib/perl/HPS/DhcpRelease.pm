package HPS::DhcpRelease;
# The DHCP reservation of a host follows the port it booted from (docs/SECURITY.md
# "One identity per machine"): the job dhcp-follow (bin/hps-dhcp-follow) moves the
# reservation from the previous port's MAC to the new one. dnsmasq will not give a
# reserved address that another client still holds a lease on (it logs "not using
# configured address ... because it is leased to <mac>" and offers a pool address),
# so the old port's lease has to end first. This module reads the IPS's lease file
# and sends the DHCPRELEASE that the old port would have sent, the same packet as
# dnsmasq's own dhcp_release tool, which the IPS image does not carry.
#
# Pure parts (unit-tested, no I/O): lease_rows, leases_of, build_release.
# I/O part: send_release (one UDP packet, bound to the DHCP interface like the
# DHCP guard's probe, so dnsmasq sees it arrive on that interface).
# Core Perl only.

use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Socket qw(AF_INET SOCK_DGRAM SOL_SOCKET SO_BROADCAST SO_REUSEADDR
    inet_aton pack_sockaddr_in INADDR_ANY);

use constant SO_BINDTODEVICE => 25;    # Linux value; core Socket does not export it

sub _mac_bytes ($mac) {
    (my $h = $mac) =~ s/[:\-]//g;
    die "not a MAC address: $mac\n" unless $h =~ /\A[0-9a-fA-F]{12}\z/;
    return pack('H12', $h);
}

# lease_rows($text): [{ expiry, mac (12 hex), ip, name, client_id }] of dnsmasq's
# lease file, "<expiry epoch> <mac> <ip> <name> <client id>" per line.
sub lease_rows ($text) {
    my @rows;
    for my $line (split /\n/, $text // '') {
        my ($exp, $mac, $ip, $name, $cid) = split ' ', $line;
        next unless defined $cid && $exp =~ /\A\d+\z/ && $ip =~ /\A\d+\.\d+\.\d+\.\d+\z/;
        (my $m = lc $mac) =~ s/[^0-9a-f]//g;
        next unless length $m == 12;
        push @rows, { expiry => $exp + 0, mac => $m, ip => $ip, name => $name, client_id => $cid };
    }
    return \@rows;
}

# leases_of($rows, $mac12, $ip): the rows that hold $ip for that MAC.
sub leases_of ($rows, $mac, $ip) {
    return [ grep { $_->{mac} eq lc $mac && $_->{ip} eq $ip } @$rows ];
}

# build_release(ip => A, mac => M, server => S, client_id => "01:aa:..." or "*"):
# a DHCPRELEASE (op 1, ciaddr the leased address, chaddr the MAC, option 53 = 7,
# option 54 the server, option 61 the client identifier the lease was made with).
sub build_release (%o) {
    my $mac = _mac_bytes($o{mac});
    my $pkt = pack('C4 N n n a4 a4 a4 a4 a16 a64 a128 a4',
        1, 1, 6, 0,
        $o{xid} // int(rand(0xFFFFFFFF)), 0, 0,
        inet_aton($o{ip}) // die("bad address $o{ip}\n"), "\0" x 4, "\0" x 4, "\0" x 4,
        $mac, '', '',
        "\x63\x82\x53\x63");
    $pkt .= pack('C3', 53, 1, 7);
    $pkt .= pack('C C a4', 54, 4, inet_aton($o{server}) // die("bad server $o{server}\n"));
    my $cid = $o{client_id} // '*';
    if ($cid ne '*' && $cid =~ /\A[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2})*\z/) {
        my $b = pack('H*', join '', split /:/, $cid);
        $pkt .= pack('C C', 61, length $b) . $b;
    }
    $pkt .= pack('C', 255);
    $pkt .= "\0" x (300 - length $pkt) if length $pkt < 300;
    return $pkt;
}

# send_release($packet, iface => IF, dest => IP, dest_port => 67, local_port => 68):
# 1 when the packet was sent, else (0, the reason).
sub send_release ($pkt, %o) {
    my $dest  = $o{dest} // '255.255.255.255';
    my $dport = $o{dest_port} // 67;
    my $lport = $o{local_port} // 68;
    my $sock;
    socket($sock, AF_INET, SOCK_DGRAM, 0) or return (0, "cannot open a UDP socket: $!");
    setsockopt($sock, SOL_SOCKET, SO_REUSEADDR, pack('i', 1)) or return (0, "SO_REUSEADDR: $!");
    setsockopt($sock, SOL_SOCKET, SO_BROADCAST, pack('i', 1)) or return (0, "SO_BROADCAST: $!");
    if (defined $o{iface} && length $o{iface}) {
        setsockopt($sock, SOL_SOCKET, SO_BINDTODEVICE, pack('Z*', $o{iface}))
            or return (0, "cannot bind to interface $o{iface}: $!");
    }
    bind($sock, pack_sockaddr_in($lport, INADDR_ANY)) or return (0, "cannot bind UDP $lport: $!");
    my $to = inet_aton($dest) or return (0, "bad destination $dest");
    defined send($sock, $pkt, 0, pack_sockaddr_in($dport, $to)) or return (0, "cannot send the DHCPRELEASE: $!");
    close $sock;
    return (1);
}

1;
