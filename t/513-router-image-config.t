#!/usr/bin/env perl
# IPS-62 R5, IPS-65 D5, IPS-64 P4: the router image's configuration generator (router-image/gen-config.pl).
# The router's only DNS upstream is the cluster's resolver, read from the cluster key at build; names of
# the machines come from the DHCP leases (domain and local, no per-machine record); the firewall admits
# DNS from the cluster resolver's address; the plugin recognises the domain the image sets.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

my $gen = "$Bin/../router-image/gen-config.pl";
my $dir = tempdir(CLEANUP => 1);

sub write_file { my ($f, $text) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $text; close $fh }
sub read_file { my ($f) = @_; open(my $fh, '<', $f) or die "$f: $!"; local $/; my $t = <$fh>; close $fh; return $t }

# documentation addresses only (RFC 5737)
my %base = (
    NAME => 'edge-t', WAN_IP => '203.0.113.13', WAN_GW => '203.0.113.1', LAN_IP => '192.0.2.1', LAN_PREFIX => '192.0.2',
    POOL_START => 100, POOL_LIMIT => 100, LEASE => '1h', MACHINE_IP => 'none', FORWARDS => '', DIAG => 0,
    LAN_NAME => 'ten-lan', SYSLOG_IP => '198.51.100.1', SYSLOG_PORT => 5514,
    TUNNEL_PEER_KEY => 'AAAA', TUNNEL_PEER_IP => '172.31.0.1', TUNNEL_NET => '172.31.0', TUNNEL_PORT => 51819,
    MGMT_SRC_IP => '198.51.100.7', DISPATCHER => '172.31.0.1', PAIR_PORT => 7444, AGENT_PORT => 7443, CA_FPR => 'SHA256:x', RETRY => 60,
);
my $n = 0;
sub run_gen {
    my (%over) = @_;
    my $key = delete $over{_resolver_key};
    my $domkey = delete $over{_domain_key};
    $n++;
    my $o = "$dir/out$n";
    mkdir $o;
    write_file("$dir/domain$n.json", $domkey // "\"lab.example\"\n");
    my %p = (%base, DNS_KEY_FILE => "$dir/domain$n.json", %over);
    if (defined $key) { write_file("$dir/resolver$n.json", $key); $p{DNS_RESOLVER_KEY_FILE} = "$dir/resolver$n.json" }
    delete $p{$_} for grep { !defined $p{$_} } keys %p;
    write_file("$dir/p$n.conf", join('', map { "$_=$p{$_}\n" } sort keys %p));
    my $out = `$^X $gen $dir/p$n.conf $o 2>&1`;
    return ($? >> 8, $out, $o);
}

# --- the upstream is the cluster's resolver, read from the key
my ($rc, $out, $o) = run_gen(_resolver_key => "\"198.51.100.9 203.0.113.5\"\n");
is($rc, 0, 'a router is generated') or diag($out);
my $net = read_file("$o/network");
my ($wan) = $net =~ /(config interface 'wan'.*?)(?:\n\n|\z)/s;
like($wan, qr/\tlist dns '203\.0\.113\.5'(?:\n|\z)/, 'the outside leg\'s DNS is the cluster resolver address that lies on the router\'s outside network');
unlike($wan, qr/\tlist dns '203\.0\.113\.1'/, 'the gateway of the outside network is not a DNS server');
is(scalar(() = $wan =~ /\tlist dns /g), 1, 'one upstream and no other');
like(read_file("$o/hps-router.params"), qr/^HPS_RESOLVER_IP='203\.0\.113\.5'$/m, 'the router\'s own parameters record it');

# a different cluster key gives a different router: nothing is fixed in the generator
my ($rc2, undef, $o2) = run_gen(_resolver_key => "[\"203.0.113.77\"]\n");
is($rc2, 0, 'a key that is a JSON list is read too');
like(read_file("$o2/network"), qr/\tlist dns '203\.0\.113\.77'\n/, 'the upstream follows the key');
like(read_file("$o2/firewall"), qr/\toption src_ip '203\.0\.113\.77'\n/, 'and so does the firewall rule');

# --- the firewall admits DNS from the cluster resolver
my $fw = read_file("$o/firewall");
like($fw, qr/config rule\n\toption name 'dns_from_cluster_resolver'\n\toption src 'wan'\n\tlist proto 'tcp'\n\tlist proto 'udp'\n\toption dest_port '53'\n\toption src_ip '203\.0\.113\.5'\n\toption family 'ipv4'\n\toption target 'ACCEPT'\n/,
    'rule dns_from_cluster_resolver: wan, tcp and udp 53, from the resolver address');
unlike($fw, qr/dns_from_fw125/, 'no rule named for a house');

# --- names follow the DHCP leases
my $dhcp = read_file("$o/dhcp");
like($dhcp, qr/\toption domain 'ten-lan\.lab\.example'\n\toption local '\/ten-lan\.lab\.example\/'\n\toption ce_dns_domain 'ten-lan\.lab\.example'\n\toption expandhosts '1'/,
    'dnsmasq domain and local for the segment\'s domain, with the plugin\'s marker');
unlike($dhcp, qr/^config (?:host|domain)\b/m, 'no per-machine record: no host entry and no domain entry');
is(scalar(() = $dhcp =~ /^config dnsmasq\b/mg), 1, 'one dnsmasq instance');
like($dhcp, qr/^config dnsmasq 'dns_lan'$/m, 'and it is dns_lan');
unlike($dhcp, qr/dns_wan/, 'there is no second instance for the outside leg');
like($dhcp, qr/\tlist interface 'lan'\n\tlist interface 'wg_hps'\n\tlist notinterface 'wan'\n/, 'with no DNS_ALLOW_FROM it answers on lan and on the tunnel interface and not on wan');
unlike($dhcp, qr/ce_serve_/, 'and carries no serve state');
like($fw, qr/config rule\n\toption name 'Mgmt-dns-from-manager'\n\toption src 'mgmt'\n\tlist src_ip '172\.31\.0\.1'\n\tlist dest_ip '[0-9.]+'\n\toption proto 'tcp udp'\n\toption dest_port '53'\n\toption family 'ipv4'\n\toption target 'ACCEPT'\n/,
    'the management zone admits DNS from the tunnel peer (TUNNEL_PEER_IP)');
unlike($fw, qr/ceserve_wan/, 'with no DNS_ALLOW_FROM there is no serve rule on wan');
my ($rcH, $outH) = run_gen(_resolver_key => "\"203.0.113.5\"\n", HOSTS => 'a:192.0.2.10');
isnt($rcH, 0, 'HOSTS (a fixed record per machine) is refused');
like($outH, qr/per-machine fixed records; names follow the DHCP leases/, 'and the refusal says why');
my ($rcX, $outX) = run_gen(_resolver_key => "\"203.0.113.5\"\n", EXTRA_NAMES => 'x.a:192.0.2.10');
isnt($rcX, 0, 'EXTRA_NAMES is refused');

# --- the key is checked
my ($rcE, $outE) = run_gen(_resolver_key => "\"\"\n");
isnt($rcE, 0, 'an empty network_dns_listen refuses the build');
like($outE, qr/network_dns_listen is empty: the cluster has no resolver on a network this router reaches/, 'and says what is missing');
my ($rcN, $outN) = run_gen(_resolver_key => "\"198.51.100.9\"\n");
isnt($rcN, 0, 'no listen address on the router\'s outside network refuses the build');
like($outN, qr/network_dns_listen \(198\.51\.100\.9\) holds no address on the router's outside network 203\.0\.113\.0\/24/, 'and names the network');
my ($rcM) = run_gen();
isnt($rcM, 0, 'no DNS_RESOLVER_KEY_FILE in the parameters refuses the build');

# --- no fixed address in what is generated or in the generator
my $all = join('', map { read_file("$o/$_") } qw(network dhcp firewall hps-router.params system dropbear agent.bind));
unlike($all, qr/\b10\.125\.|192\.168\.125/, 'no address of the lab or of a house in the generated files');
my $src = read_file($gen);
my @lit = grep { !/^\s*#/ } grep { /\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/ } split /\n/, $src;
is_deeply([ grep { !/127\.0\.0\.1|255\.0\.0\.0|255\.255\.255\.0|0\.0\.0\.0|255\.255\.255\.255/ } @lit ], [], 'the generator names no address of its own');

done_testing;
