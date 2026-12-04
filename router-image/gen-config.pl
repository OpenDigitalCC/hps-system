#!/usr/bin/perl
# gen-config.pl PARAMS OUTDIR : the router's configuration files, generated from its parameters.
# One generator for every router: the two real ones and the proof ones differ only in PARAMS.
# The router's DNS upstream is the cluster's resolver (IPS-64), read at build from the cluster key
# network_dns_listen (DNS_RESOLVER_KEY_FILE): the address of that list that lies on the router's outside
# network. No address of a house or of a gateway is typed here or in PARAMS. Names of the machines behind
# a router come from its DHCP leases (dnsmasq domain and local), never from per-machine records.
# A router that is not under a cluster resolver (a test or bench router) says so: DNS_UPSTREAM=dhcp. It then takes
# its upstream from its outside DHCP lease, has no dns_from_cluster_resolver rule, and records the mode in its
# parameters (HPS_DNS_MODE). It is never the default: without a usable DNS_RESOLVER_KEY_FILE and without
# DNS_UPSTREAM the build is refused, and the refusal names both ways.
# Writes into OUTDIR: network dhcp firewall system dropbear hps-router.params agent.bind
use strict;
use warnings;

my ($pf, $out) = @ARGV;
die "usage: gen-config.pl PARAMS OUTDIR\n" unless $pf && $out;
my %p;
open(my $fh, '<', $pf) or die "$pf: $!";
while (<$fh>) {
    chomp;
    next if /^\s*(#|$)/;
    my ($k, $v) = /^([A-Z_0-9]+)=(.*)$/ or die "bad line in $pf: $_\n";
    $p{$k} = $v;
}
close $fh;
for my $k (qw(NAME WAN_IP WAN_GW LAN_IP LAN_PREFIX POOL_START POOL_LIMIT LEASE MACHINE_IP FORWARDS DIAG
              TUNNEL_PEER_KEY TUNNEL_PEER_IP TUNNEL_NET TUNNEL_PORT MGMT_SRC_IP DISPATCHER PAIR_PORT AGENT_PORT CA_FPR RETRY)) {
    die "$pf: $k missing\n" unless defined $p{$k};
}
use JSON::PP;
my $cd;
if (defined $p{DNS_KEY_FILE} && length $p{DNS_KEY_FILE}) {
    open(my $kf, '<', $p{DNS_KEY_FILE}) or die "cluster key file $p{DNS_KEY_FILE}: $!\n";
    my $raw = do { local $/; <$kf> }; close $kf;
    $cd = JSON::PP->new->allow_nonref->decode($raw);
    die "network_dns_domain is empty\n" unless defined $cd && length $cd;
    die "LAN_NAME missing\n" unless length($p{LAN_NAME} // '');
    $p{DOMAIN} = "$p{LAN_NAME}.$cd";
}
# The cluster's resolver: the address in the cluster key network_dns_listen that is on the router's outside
# network (the /24 of WAN_IP, the netmask the image gives the outside leg). Read at build, never typed.
my $resolver = '';
my $dns_mode;
{
    my $up = $p{DNS_UPSTREAM};
    my $key = $p{DNS_RESOLVER_KEY_FILE};
    my $both = "set DNS_RESOLVER_KEY_FILE to a readable file holding the cluster key network_dns_listen with an address on the router's outside network, or, for a router that is not under a cluster resolver, set DNS_UPSTREAM=dhcp";
    if (defined $up && length $up) {
        die "$pf: DNS_UPSTREAM='$up' is not a mode (the only one is dhcp)\n" unless $up eq 'dhcp';
        die "$pf: DNS_UPSTREAM=dhcp and DNS_RESOLVER_KEY_FILE are both set: a router is under a cluster resolver or it is not; remove one\n" if defined $key && length $key;
        $dns_mode = 'dhcp';
        print "gen-config: DNS_UPSTREAM=dhcp: $p{NAME} is not under a cluster resolver; its DNS upstream comes from its outside DHCP lease and it has no dns_from_cluster_resolver rule\n";
    } else {
        die "$pf: no DNS upstream: $both\n" unless defined $key && length $key;
        open(my $rf, '<', $key) or die "cluster key file $key: $!: $both\n";
        my $raw = do { local $/; <$rf> }; close $rf;
        my $v = JSON::PP->new->allow_nonref->decode($raw);
        $v = join(' ', @$v) if ref $v eq 'ARRAY';
        my @addr = grep { length } split /[,\s]+/, ($v // '');
        die "network_dns_listen is empty: the cluster has no resolver on a network this router reaches (docs/NETWORKING-DNS.md): $both\n" unless @addr;
        my ($net) = $p{WAN_IP} =~ /^(\d+\.\d+\.\d+)\.\d+$/ or die "bad WAN_IP\n";
        my @on = grep { /^\Q$net\E\.\d+$/ } @addr;
        die "network_dns_listen (@addr) holds no address on the router's outside network $net.0/24: $both\n" unless @on;
        $resolver = $on[0];
        $dns_mode = 'cluster';
    }
}

my ($last) = $p{WAN_IP} =~ /\.(\d+)$/ or die "bad WAN_IP\n";
my $tip = "$p{TUNNEL_NET}.$last";    # TUNNEL_NET is the first three octets, for example 172.31.199 (a tunnel network)
my @fwd = grep { length } split /,/, $p{FORWARDS};
my @hosts = grep { length } split /,/, ($p{HOSTS} // '');
$p{PAIR_BIN} = '/usr/bin/ctrl-exec-agent' unless defined $p{PAIR_BIN} && length $p{PAIR_BIN};   # the program that asks for pairing; only a proof router names another

sub w {
    my ($name, $text) = @_;
    open(my $o, '>', "$out/$name") or die "$out/$name: $!";
    print $o $text;
    close $o or die;
}

my $fwlist = join(', ', map { my ($n, $s, $d) = split /:/; "$s -> $d" } @fwd);

# The outside leg: static with the cluster's resolver as its only DNS server, or (a router not under a
# cluster resolver) a DHCP client whose address, gateway and DNS come from its outside lease. WAN_IP then
# only names the router (its tunnel address, its reservation at the cluster).
my $wan_proto = $dns_mode eq 'dhcp'
    ? "\toption proto 'dhcp'\n\toption peerdns '1'\n"
    : "\toption proto 'static'\n\toption ipaddr '$p{WAN_IP}'\n\toption netmask '255.255.255.0'\n\toption gateway '$p{WAN_GW}'\n\tlist dns '$resolver'\n";
# ---- network
w('network', <<"EOF");
# $p{NAME} edge router: network. Two cards.
#   eth0 = wan: the lab's external network (ext, VLAN 202), static address
#          from the range HPS gives out, the owner's router as gateway; DNS is the cluster's resolver ONLY
#   eth1 = lan: the tenant's segment; this router is its gateway, DHCP and DNS
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'

config interface 'wan'
	option device 'eth0'
${wan_proto}
config interface 'lan'
	option device 'eth1'
	option proto 'static'
	option ipaddr '$p{LAN_IP}'
	option netmask '255.255.255.0'

# --- management tunnel (HPS initial configuration, handed to the tenant) ---
# WireGuard interface wg_hps: UDP $p{TUNNEL_PORT}, address $tip/24, one peer (the tenant's manager).
# The private key is not here in the image. The router makes it at its first boot
# (/etc/uci-defaults/95-hps-router-key) and keeps it in this file as option private_key.
config interface 'wg_hps'
	option proto 'wireguard'
	option listen_port '$p{TUNNEL_PORT}'
	list addresses '$tip/24'

config wireguard_wg_hps
	option description 'tenant manager'
	option public_key '$p{TUNNEL_PEER_KEY}'
	list allowed_ips '$p{TUNNEL_PEER_IP}/32'
	option route_allowed_ips '0'
EOF

# ---- dhcp
my $dhcp;
if (defined $p{DOMAIN}) {
    my $D = $p{DOMAIN};
    $dhcp = <<"EOF";
# $p{NAME} edge router: DHCP and DNS. Two dnsmasq instances.
#   dns_lan: DHCP and DNS on lan (pool start $p{POOL_START} limit $p{POOL_LIMIT}); names of the machines come from their DHCP leases
#            (domain and local below, expandhosts); other names go to the cluster's resolver $resolver
#   dns_wan: DNS on wan only, for $D only; no upstream, so any other name is refused
# domain $D = <LAN_NAME>.<cluster key network_dns_domain>, read from the cluster key at build ($cd)
# ce_dns_domain is the marker of the openwrt plugin (openwrt-dns-domain-change): with domain and local equal to it
# the plugin sees the domain as its own and can change or clear it; without it the plugin refuses (IPS-62 R5)
config dnsmasq 'dns_lan'
	option domainneeded '1'
	option boguspriv '1'
	option localise_queries '1'
	option leasefile '/tmp/dhcp.leases'
	option resolvfile '/tmp/resolv.conf.d/resolv.conf.auto'
	option nonwildcard '1'
	option localservice '1'
	option authoritative '1'
	option sequential_ip '1'
	option domain '$D'
	option local '/$D/'
	option ce_dns_domain '$D'
	option expandhosts '1'
	list interface 'lan'
	list notinterface 'wan'

config dnsmasq 'dns_wan'
	option domainneeded '1'
	option boguspriv '1'
	option noresolv '1'
	option nonwildcard '1'
	option localservice '0'
	option leasefile '/tmp/dhcp.leases.wan'
	option domain '$D'
	option local '/$D/'
	option expandhosts '1'
	list interface 'wan'
	list notinterface 'lan'
	list notinterface 'loopback'

config dhcp 'lan'
	option interface 'lan'
	option instance 'dns_lan'
	option start '$p{POOL_START}'
	option limit '$p{POOL_LIMIT}'
	option leasetime '$p{LEASE}'
	option dhcpv4 'server'
	list dhcp_option '26,1450'

config dhcp 'wan'
	option interface 'wan'
	option ignore '1'

config odhcpd 'odhcpd'
	option maindhcp '0'
EOF
    # No per-machine record: a name is the host name a machine gives with its DHCP request, answered
    # as <host>.<domain> from the lease. A fixed address or name for a machine is refused here.
    die "$pf: HOSTS and EXTRA_NAMES are per-machine fixed records; names follow the DHCP leases (IPS-65 D5)\n"
        if @hosts || length($p{EXTRA_NAMES} // '');
} else {
$dhcp = <<"EOF";
# $p{NAME} edge router: DHCP and DNS on lan only. The pool is twenty addresses (start $p{POOL_START},
# limit $p{POOL_LIMIT}), handed out in order (sequential_ip), so the first machine on the segment
# takes $p{MACHINE_IP}, which is where the
# forwards point. No DHCP on wan.
config dnsmasq
	option domainneeded '1'
	option boguspriv '1'
	option localise_queries '1'
	option leasefile '/tmp/dhcp.leases'
	option resolvfile '/tmp/resolv.conf.d/resolv.conf.auto'
	option nonwildcard '1'
	option localservice '1'
	option authoritative '1'
	option sequential_ip '1'
	list interface 'lan'
	list notinterface 'wan'

config dhcp 'lan'
	option interface 'lan'
	option start '$p{POOL_START}'
	option limit '$p{POOL_LIMIT}'
	option leasetime '$p{LEASE}'
	option dhcpv4 'server'
	list dhcp_option '26,1450'

config dhcp 'wan'
	option interface 'wan'
	option ignore '1'

config odhcpd 'odhcpd'
	option maindhcp '0'
EOF
for my $h (@hosts) {
    my ($hn, $hip) = split /:/, $h;
    $dhcp .= "\nconfig host\n\toption name '$hn'\n\toption ip '$hip'\n";
}
}
w('dhcp', $dhcp);

# ---- firewall
my $fw = <<"EOF";
# $p{NAME} edge router: firewall (fw4).
#
# zones:   lan = eth1 (the tenant's segment, $p{LAN_PREFIX}.0/24)
#          wan = eth0 (the external network the cluster gives it, $p{WAN_IP}/24), masquerade on
#          mgmt = wg_hps (the management tunnel, $p{TUNNEL_NET}.0/24): reaches the router itself only
# policy:  lan -> wan: allowed (the machine behind reaches out through NAT)
#          wan -> lan: ONLY the forwards below, to the one machine behind, $p{MACHINE_IP}
#          router itself: DHCP, DNS, ssh and ping from lan; ping from wan; DNS from the cluster's resolver ($resolver) on wan; nothing else on wan
#          wan: UDP $p{TUNNEL_PORT} (the management tunnel) from $p{MGMT_SRC_IP} only
#          mgmt: the agent (TCP $p{AGENT_PORT}) and ping from $p{TUNNEL_PEER_IP} only, as input to the router
#          mgmt <-> lan: forwarded only between $p{TUNNEL_PEER_IP} and $p{LAN_PREFIX}.0/24, with no address translation
#          mgmt <-> wan and any dial-in: nothing forwarded, in either direction
#          UDP 51820 is left free for the tenant's client dial-in (not configured by HPS)
#
# forwards (wan tcp -> $p{MACHINE_IP}): $fwlist
config defaults
	option syn_flood '1'
	option input 'REJECT'
	option output 'ACCEPT'
	option forward 'REJECT'
	option flow_offloading '0'

config zone
	option name 'lan'
	list network 'lan'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'REJECT'

config zone
	option name 'wan'
	list network 'wan'
	option input 'REJECT'
	option output 'ACCEPT'
	option forward 'REJECT'
	option masq '1'
	option mtu_fix '1'

config forwarding
	option src 'lan'
	option dest 'wan'

config rule
	option name 'Wan-ping-to-router'
	option src 'wan'
	option proto 'icmp'
	option icmp_type 'echo-request'
	option family 'ipv4'
	option target 'ACCEPT'
EOF
for my $f (@fwd) {
    my ($n, $s, $d) = split /:/, $f;
    $fw .= <<"EOF";

config redirect
	option name '$n'
	option src 'wan'
	option dest 'lan'
	option proto 'tcp'
	option src_dport '$s'
	option dest_ip '$p{MACHINE_IP}'
	option dest_port '$d'
	option target 'DNAT'
EOF
}
$fw .= <<"EOF" if $dns_mode eq 'cluster';

config rule
	option name 'dns_from_cluster_resolver'
	option src 'wan'
	list proto 'tcp'
	list proto 'udp'
	option dest_port '53'
	option src_ip '$resolver'
	option family 'ipv4'
	option target 'ACCEPT'
EOF

$fw .= <<"EOF" if defined $p{WEB_FROM};

config rule
	option name 'dns_from_lan125'
	option src 'wan'
	list proto 'tcp'
	list proto 'udp'
	option dest_port '53'
	option src_ip '$p{WEB_FROM}'
	option family 'ipv4'
	option target 'ACCEPT'

config rule
	option name 'web_to_segment'
	option src 'wan'
	option dest 'lan'
	list proto 'tcp'
	list dest_port '80'
	list dest_port '443'
	option src_ip '$p{WEB_FROM}'
	option dest_ip '$p{LAN_PREFIX}.0/24'
	option family 'ipv4'
	option target 'ACCEPT'
EOF
$fw .= <<"EOF";

# --- management tunnel (HPS initial configuration, handed to the tenant) ---
config zone
	option name 'mgmt'
	list network 'wg_hps'
	option input 'REJECT'
	option output 'ACCEPT'
	option forward 'REJECT'

config rule
	option name 'Wan-wg-hps-from-manager-host'
	option src 'wan'
	list src_ip '$p{MGMT_SRC_IP}'
	option proto 'udp'
	option dest_port '$p{TUNNEL_PORT}'
	option family 'ipv4'
	option target 'ACCEPT'

config rule
	option name 'Mgmt-agent-from-manager'
	option src 'mgmt'
	list src_ip '$p{TUNNEL_PEER_IP}'
	list dest_ip '$tip'
	option proto 'tcp'
	option dest_port '$p{AGENT_PORT}'
	option family 'ipv4'
	option target 'ACCEPT'

config rule
	option name 'Mgmt-ping-from-manager'
	option src 'mgmt'
	list src_ip '$p{TUNNEL_PEER_IP}'
	list dest_ip '$tip'
	option proto 'icmp'
	option icmp_type 'echo-request'
	option family 'ipv4'
	option target 'ACCEPT'

config rule
	option name 'Mgmt-to-segment'
	option src 'mgmt'
	option dest 'lan'
	option proto 'all'
	list src_ip '$p{TUNNEL_PEER_IP}'
	list dest_ip '$p{LAN_PREFIX}.0/24'
	option family 'ipv4'
	option target 'ACCEPT'

config rule
	option name 'Segment-to-mgmt'
	option src 'lan'
	option dest 'mgmt'
	option proto 'all'
	list src_ip '$p{LAN_PREFIX}.0/24'
	list dest_ip '$p{TUNNEL_PEER_IP}'
	option family 'ipv4'
	option target 'ACCEPT'
EOF
w('firewall', $fw);

# ---- system, dropbear (as today's images)
my $sl = defined $p{SYSLOG_IP} ? "\toption log_ip '$p{SYSLOG_IP}'\n\toption log_port '$p{SYSLOG_PORT}'\n\toption log_proto 'udp'\n" : '';
w('system', <<"EOF" . $sl);
config system
	option hostname '$p{NAME}'
	option timezone 'UTC'
	option ttylogin '0'
	option log_size '64'
	option urandom_seed '0'
EOF
w('dropbear', <<"EOF");
# Key-only ssh, reachable from lan only (the firewall rejects it on wan).
config dropbear 'main'
	option enable '1'
	option PasswordAuth 'off'
	option RootPasswordAuth 'off'
	option Port '22'
EOF

# ---- the router's own parameters (sourced by its scripts; no secret)
w('hps-router.params', <<"EOF");
# Written by the image build from the router's parameters. Public values only.
HPS_NAME='$p{NAME}'
HPS_WAN_IP='$p{WAN_IP}'
HPS_RESOLVER_IP='$resolver'
HPS_DNS_MODE='$dns_mode'
HPS_TUNNEL_IF='wg_hps'
HPS_TUNNEL_IP='$tip'
HPS_TUNNEL_PORT='$p{TUNNEL_PORT}'
HPS_PEER_KEY='$p{TUNNEL_PEER_KEY}'
HPS_PEER_IP='$p{TUNNEL_PEER_IP}'
HPS_DISPATCHER='$p{DISPATCHER}'
HPS_PAIR_PORT='$p{PAIR_PORT}'
HPS_AGENT_PORT='$p{AGENT_PORT}'
HPS_CA_FPR='$p{CA_FPR}'
HPS_RETRY='$p{RETRY}'
HPS_DIAG='$p{DIAG}'
HPS_PAIR_BIN='$p{PAIR_BIN}'
EOF

# the agent's bind line
w('agent.bind', "$tip\n");
print "generated for $p{NAME}: tunnel $tip\n";
