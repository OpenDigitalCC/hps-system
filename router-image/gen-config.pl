#!/usr/bin/perl
# gen-config.pl PARAMS OUTDIR : the router's configuration files, generated from its parameters.
# One generator for every router: the two real ones and the proof ones differ only in PARAMS.
# The router's DNS upstream is the cluster's resolver (IPS-64), read at build from the cluster key
# network_dns_listen (DNS_RESOLVER_KEY_FILE): the address of that list that lies on the router's outside
# network. No address of a house or of a gateway is typed here or in PARAMS. Names of the machines behind
# a router come from its DHCP leases (dnsmasq domain and local), never from per-machine records.
# A router that is not under a cluster resolver says so: DNS_UPSTREAM=dhcp (the outside lease's DNS) or
# DNS_UPSTREAM=gateway (the outside gateway, WAN_GW, answers). It then has no dns_from_cluster_resolver rule and
# records the mode in its parameters (HPS_DNS_MODE). It is never the default: without a usable
# DNS_RESOLVER_KEY_FILE and without DNS_UPSTREAM the build is refused, and the refusal names the ways.
# The other parameters this generator validates: WAN_PROTO (static or dhcp, independent of the upstream),
# DNS_ALLOW_FROM (extra sources admitted for DNS on wan), DHCP_RESERVE (addresses kept by MAC or name),
# PLUGIN_REQUIRE_SCRIPTS (allowlist entries the image must hold; checked by inside-build.sh).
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
# a parameter this generator does not read is refused, not ignored: a misspelt name would otherwise lose its effect silently
my %known = map { $_ => 1 } qw(NAME WAN_IP WAN_GW WAN_PROTO LAN_IP LAN_PREFIX LAN_NAME POOL_START POOL_LIMIT LEASE MACHINE_IP FORWARDS DIAG
    TUNNEL_PEER_KEY TUNNEL_PEER_IP TUNNEL_NET TUNNEL_PORT MGMT_SRC_IP DISPATCHER PAIR_PORT AGENT_PORT CA_FPR RETRY PAIR_BIN
    DNS_KEY_FILE DNS_RESOLVER_KEY_FILE DNS_UPSTREAM DNS_ALLOW_FROM DHCP_RESERVE WEB_FROM SYSLOG_IP SYSLOG_PORT
    HOSTS EXTRA_NAMES AGENT_VERSION PLUGIN_VERSION PLUGIN_REQUIRE_SCRIPTS);
if (my @unknown = grep { !$known{$_} } sort keys %p) {
    die "$pf: parameter" . (@unknown > 1 ? 's' : '') . " not read by the generator: @unknown (a misspelling would lose its effect silently)\n";
}
for my $k (qw(NAME WAN_IP
 WAN_GW LAN_IP LAN_PREFIX POOL_START POOL_LIMIT LEASE MACHINE_IP FORWARDS DIAG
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
# How the outside leg gets its address, and where the router's DNS upstream comes from, are two separate
# choices (never one deciding the other):
#   WAN_PROTO   static (default: WAN_IP and WAN_GW are the leg's address and gateway) or dhcp (the address
#               and gateway come from a lease; WAN_IP then only names the router: its tunnel address, its
#               reservation at the cluster). Left out, it is static, except that DNS_UPSTREAM=dhcp (which
#               needs a lease) takes dhcp when WAN_PROTO is not stated.
#   upstream    the cluster's resolver (DNS_RESOLVER_KEY_FILE: the address of the cluster key
#               network_dns_listen on the router's outside network, read at build, never typed), or
#               DNS_UPSTREAM=dhcp (the outside lease's DNS), or DNS_UPSTREAM=gateway (the outside
#               gateway, WAN_GW, answers). Never a default: with none of them the build is refused.
my $resolver = '';
my $dns_mode;
my $wan_mode;
{
    my $up = $p{DNS_UPSTREAM};
    my $key = $p{DNS_RESOLVER_KEY_FILE};
    my $ways = "set DNS_RESOLVER_KEY_FILE to a readable file holding the cluster key network_dns_listen with an address on the router's outside network, or set DNS_UPSTREAM=dhcp (the outside lease's DNS) or DNS_UPSTREAM=gateway (the outside gateway answers) for a router that is not under a cluster resolver";
    my $wp = $p{WAN_PROTO};
    die "$pf: WAN_PROTO='$wp' is not a mode (static or dhcp)\n" if defined $wp && length $wp && $wp !~ /\A(?:static|dhcp)\z/;
    if (defined $up && length $up) {
        die "$pf: DNS_UPSTREAM='$up' is not a mode (dhcp or gateway)\n" unless $up =~ /\A(?:dhcp|gateway)\z/;
        die "$pf: DNS_UPSTREAM=$up and DNS_RESOLVER_KEY_FILE are both set: a router is under a cluster resolver or it is not; remove one\n" if defined $key && length $key;
        $dns_mode = $up;
        $wan_mode = (defined $wp && length $wp) ? $wp : ($up eq 'dhcp' ? 'dhcp' : 'static');
        die "$pf: DNS_UPSTREAM=dhcp takes its DNS from the outside lease, and WAN_PROTO=static has none: state WAN_PROTO=dhcp, or choose DNS_UPSTREAM=gateway\n" if $up eq 'dhcp' && $wan_mode ne 'dhcp';
        die "$pf: DNS_UPSTREAM=gateway asks the outside gateway (WAN_GW), which a WAN_PROTO=dhcp leg does not know: state WAN_PROTO=static, or choose DNS_UPSTREAM=dhcp\n" if $up eq 'gateway' && $wan_mode ne 'static';
        if ($up eq 'dhcp') {
            print "gen-config: DNS_UPSTREAM=dhcp: $p{NAME} is not under a cluster resolver; its DNS upstream comes from its outside DHCP lease and it has no dns_from_cluster_resolver rule\n";
        } else {
            print "gen-config: DNS_UPSTREAM=gateway: $p{NAME} is not under a cluster resolver; its DNS upstream is its outside gateway $p{WAN_GW} and it has no dns_from_cluster_resolver rule\n";
        }
    } else {
        die "$pf: no DNS upstream: $ways\n" unless defined $key && length $key;
        open(my $rf, '<', $key) or die "cluster key file $key: $!: $ways\n";
        my $raw = do { local $/; <$rf> }; close $rf;
        my $v = JSON::PP->new->allow_nonref->decode($raw);
        $v = join(' ', @$v) if ref $v eq 'ARRAY';
        my @addr = grep { length } split /[,\s]+/, ($v // '');
        die "network_dns_listen is empty: the cluster has no resolver on a network this router reaches (docs/NETWORKING-DNS.md): $ways\n" unless @addr;
        my ($net) = $p{WAN_IP} =~ /^(\d+\.\d+\.\d+)\.\d+$/ or die "bad WAN_IP\n";
        my @on = grep { /^\Q$net\E\.\d+$/ } @addr;
        die "network_dns_listen (@addr) holds no address on the router's outside network $net.0/24: $ways\n" unless @on;
        $resolver = $on[0];
        $dns_mode = 'cluster';
        $wan_mode = (defined $wp && length $wp) ? $wp : 'static';
    }
}

# Extra sources admitted for DNS on the outside zone: DNS_ALLOW_FROM, a comma list of IPv4 addresses or
# networks (a.b.c.d or a.b.c.d/n, n from 8 to 32, no host bits in a network). One rule each, named from
# the value (dns_from_10_0_0_1, dns_from_10_0_0_0_24). Never everyone: 0.0.0.0, a prefix shorter than /8 and a repeat are refused.
my @dns_allow;
{
    my %seen;
    for my $e (grep { length } split /\s*,\s*/, ($p{DNS_ALLOW_FROM} // '')) {
        my ($ip, $len) = $e =~ m{\A(\d{1,3}(?:\.\d{1,3}){3})(?:/(\d{1,2}))?\z}
            or die "$pf: DNS_ALLOW_FROM entry '$e' is not an IPv4 address or network (a.b.c.d or a.b.c.d/n)\n";
        my @o = split /\./, $ip;
        die "$pf: DNS_ALLOW_FROM entry '$e' has an octet above 255\n" if grep { $_ > 255 } @o;
        die "$pf: DNS_ALLOW_FROM entry '$e' is not an address a source can have (0.0.0.0 or broadcast)\n" if $ip eq '0.0.0.0' || $ip eq '255.255.255.255';
        if (defined $len) {
            die "$pf: DNS_ALLOW_FROM entry '$e' opens DNS to a range shorter than /8 (or longer than /32)\n" if $len < 8 || $len > 32;
            my $n = unpack('N', pack('C4', @o));
            my $mask = $len == 32 ? 0xFFFFFFFF : (0xFFFFFFFF << (32 - $len)) & 0xFFFFFFFF;
            die "$pf: DNS_ALLOW_FROM entry '$e' has host bits set (the network is " . join('.', unpack('C4', pack('N', $n & $mask))) . "/$len)\n" if ($n & $mask) != $n;
        }
        die "$pf: DNS_ALLOW_FROM lists '$e' twice\n" if $seen{$e}++;
        (my $rn = "dns_from_$e") =~ s/[^A-Za-z0-9]/_/g;
        push @dns_allow, { src => $e, rule => $rn };
    }
    my %names;
    for my $a (@dns_allow) { die "$pf: DNS_ALLOW_FROM entries give the same rule name $a->{rule}\n" if $names{$a->{rule}}++ }
}

# DHCP reservations: DHCP_RESERVE, a comma list of <mac>=<ip> or <name>=<ip>. A reservation keeps a machine's
# ADDRESS (by the MAC it has, or by the host name it sends with its DHCP request); it is not a name record.
# The names of the machines still come from their leases (domain and local). HOSTS and EXTRA_NAMES, which
# were fixed name records, stay refused. Each address must be on the segment, and not the router's own.
my @reserve;
{
    my (%ids, %ips);
    for my $e (grep { length } split /\s*,\s*/, ($p{DHCP_RESERVE} // '')) {
        my ($id, $ip) = $e =~ /\A([^=]+)=(\d{1,3}(?:\.\d{1,3}){3})\z/
            or die "$pf: DHCP_RESERVE entry '$e' is not <mac>=<ip> or <name>=<ip>\n";
        my $kind;
        if ($id =~ /\A[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}\z/) { $kind = 'mac'; $id = lc $id }
        elsif ($id =~ /\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/) { $kind = 'name' }
        else { die "$pf: DHCP_RESERVE entry '$e': '$id' is neither a MAC (aa:bb:cc:dd:ee:ff) nor a host name (letters, digits and hyphens)\n" }
        my @o = split /\./, $ip;
        die "$pf: DHCP_RESERVE entry '$e' has an octet above 255\n" if grep { $_ > 255 } @o;
        my $prefix = join('.', @o[0 .. 2]);
        die "$pf: DHCP_RESERVE entry '$e': $ip is not on the segment $p{LAN_PREFIX}.0/24\n" unless $prefix eq $p{LAN_PREFIX} && $o[3] >= 1 && $o[3] <= 254;
        die "$pf: DHCP_RESERVE entry '$e': $ip is the router's own address\n" if $ip eq $p{LAN_IP};
        die "$pf: DHCP_RESERVE lists '$id' twice\n" if $ids{lc $id}++;
        die "$pf: DHCP_RESERVE gives $ip to two machines\n" if $ips{$ip}++;
        push @reserve, { kind => $kind, id => $id, ip => $ip };
    }
}

# the plugin's allowlist: names the image must hold in scripts.conf once the plugin's own installer has run
my @plugin_require = grep { length } split /\s*,\s*/, ($p{PLUGIN_REQUIRE_SCRIPTS} // '');
for my $s (@plugin_require) { die "$pf: PLUGIN_REQUIRE_SCRIPTS entry '$s' is not a script name (letters, digits and hyphens, for example openwrt-dns-alias-change)\n" unless $s =~ /\A[a-z][a-z0-9-]*\z/ }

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

# The outside leg. WAN_PROTO static: WAN_IP, /24 and WAN_GW. WAN_PROTO dhcp: address and gateway from the lease.
# Its DNS: the cluster's resolver (cluster), the lease's DNS (dhcp) or the outside gateway (gateway).
my $wan_body = $wan_mode eq 'static'
    ? "\toption proto 'static'\n\toption ipaddr '$p{WAN_IP}'\n\toption netmask '255.255.255.0'\n\toption gateway '$p{WAN_GW}'\n"
    : "\toption proto 'dhcp'\n";
if    ($dns_mode eq 'cluster') { $wan_body .= ($wan_mode eq 'dhcp' ? "\toption peerdns '0'\n" : '') . "\tlist dns '$resolver'\n" }
elsif ($dns_mode eq 'gateway') { $wan_body .= "\tlist dns '$p{WAN_GW}'\n" }
else                           { $wan_body .= "\toption peerdns '1'\n" }
my $up_text = $dns_mode eq 'cluster' ? "the cluster's resolver $resolver"
            : $dns_mode eq 'gateway' ? "the outside gateway $p{WAN_GW}"
            :                          "the outside lease's DNS";
my $wan_dns_text = join('; ', ($dns_mode eq 'cluster' ? ("DNS from the cluster's resolver ($resolver)") : ()),
                              (map { "DNS from $_->{src}" } @dns_allow)) || 'no DNS from any source on wan';
# ---- network
w('network', <<"EOF");
# $p{NAME} edge router: network. Two cards.
#   eth0 = wan: the external network; the address is static or by lease (WAN_PROTO), the DNS upstream is
#          the cluster's resolver, the lease's DNS or the outside gateway (DNS_UPSTREAM; see HPS_DNS_MODE)
#   eth1 = lan: the tenant's segment; this router is its gateway, DHCP and DNS
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'

config interface 'wan'
	option device 'eth0'
${wan_body}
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
# The one dnsmasq instance answers on wan too, for the one source DNS_ALLOW_FROM names, in the state ctrl-exec's
# openwrt-dns-serve-change (plugins 0.3.26) leaves for `allow --zone wan --src-ip <source>/32`: the zone's network out of
# notinterface (recorded in ce_serve_cut_wan and ce_serve_nif_wan), into interface when that list is set (ce_serve_add_wan),
# ce_serve_src_wan the source, localservice untouched because the source lies inside the wan network (a static address and
# netmask), and the firewall rule ceserve_wan. One serve per zone: DNS_ALLOW_FROM names at most one source here.
die "$pf: DNS_ALLOW_FROM names more than one source; the one dnsmasq instance serves wan for one source (ctrl-exec allows one serve per zone)\n" if @dns_allow > 1;
my ($serve_src, $serve_text, $iface_opts) = (undef, '', '');
if (@dns_allow) {
    ($serve_src = $dns_allow[0]{src}) =~ s{\A([0-9.]+)\z}{$1/32};
    $serve_text = "It answers on the tunnel interface wg_hps for $p{TUNNEL_PEER_IP} only (the mgmt rule Mgmt-dns-from-manager). It answers on wan as well, for $serve_src only (the firewall rule ceserve_wan; ce_serve_* below are the state of openwrt-dns-serve-change allow --zone wan --src-ip $serve_src).";
    $iface_opts = "\tlist interface 'lan'\n\tlist interface 'wan'\n\tlist interface 'wg_hps'\n\toption ce_serve_src_wan '$serve_src'\n\tlist ce_serve_cut_wan 'wan'\n\tlist ce_serve_nif_wan 'wan'\n\tlist ce_serve_add_wan 'wan'\n";
} else {
    $serve_text = "It answers on the tunnel interface wg_hps for $p{TUNNEL_PEER_IP} only (the mgmt rule Mgmt-dns-from-manager). It does not answer on wan.";
    $iface_opts = "\tlist interface 'lan'\n\tlist interface 'wg_hps'\n\tlist notinterface 'wan'\n";
}

my $dhcp;
if (defined $p{DOMAIN}) {
    my $D = $p{DOMAIN};
    $dhcp = <<"EOF";
# $p{NAME} edge router: DHCP and DNS. One dnsmasq instance, dns_lan.
#   dns_lan: DHCP and DNS on lan (pool start $p{POOL_START} limit $p{POOL_LIMIT}); names of the machines come from their DHCP leases
#            (domain and local below, expandhosts); other names go to $up_text
#            $serve_text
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
$iface_opts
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
    # No per-machine name record: a name is the host name a machine gives with its DHCP request, answered
    # as <host>.<domain> from the lease. A fixed address or name for a machine (HOSTS, EXTRA_NAMES) is refused
    # here. A reservation (DHCP_RESERVE) only keeps a machine's ADDRESS, by its MAC or by the name it sends.
    die "$pf: HOSTS and EXTRA_NAMES are per-machine fixed records; names follow the DHCP leases (IPS-65 D5)\n"
        if @hosts || length($p{EXTRA_NAMES} // '');
    for my $r (@reserve) {
        $dhcp .= "\nconfig host\n\toption " . ($r->{kind} eq 'mac' ? 'mac' : 'name') . " '$r->{id}'\n\toption ip '$r->{ip}'\n";
    }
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
#          wan = eth0 (the external network, the /24 of $p{WAN_IP}), masquerade on
#          mgmt = wg_hps (the management tunnel, $p{TUNNEL_NET}.0/24): reaches the router itself only
# policy:  lan -> wan: allowed (the machine behind reaches out through NAT)
#          wan -> lan: ONLY the forwards below, to the one machine behind, $p{MACHINE_IP}
#          router itself: DHCP, DNS, ssh and ping from lan; ping from wan; $wan_dns_text; nothing else on wan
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
if (defined $serve_src) {
    $fw .= <<"EOF";

config rule 'ceserve_wan'
	option name 'ceserve_wan'
	option ce_managed 'openwrt-dns-serve'
	option src 'wan'
	list src_ip '$serve_src'
	option proto 'tcp udp'
	option dest_port '53'
	option family 'ipv4'
	option target 'ACCEPT'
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
	option name 'Mgmt-dns-from-manager'
	option src 'mgmt'
	list src_ip '$p{TUNNEL_PEER_IP}'
	list dest_ip '$tip'
	option proto 'tcp udp'
	option dest_port '53'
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
HPS_WAN_PROTO='$wan_mode'
HPS_DNS_ALLOW_FROM='@{[ join(',', map { $_->{src} } @dns_allow) ]}'
HPS_PLUGIN_REQUIRE_SCRIPTS='@{[ join(',', @plugin_require) ]}'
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
