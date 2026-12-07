#!/usr/bin/env perl
# The parameters a router image needs beyond the cluster-resolver case (router-image/gen-config.pl):
#   WAN_PROTO         how the outside leg gets its address (static or dhcp), apart from the DNS upstream
#   DNS_UPSTREAM      dhcp (the lease's DNS) or gateway (the outside gateway answers); never a default
#   DNS_ALLOW_FROM    the one source admitted for DNS on the outside zone (the one dnsmasq instance serves wan for it)
#   DHCP_RESERVE      addresses kept by MAC or by host name; not a name record (HOSTS stays refused)
#   PLUGIN_REQUIRE_SCRIPTS  allowlist entries the image must hold (checked by check-allowlist.sh)
# Documentation addresses only (RFC 5737).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

my $gen = "$Bin/../router-image/gen-config.pl";
my $dir = tempdir(CLEANUP => 1);

sub write_file { my ($f, $text) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $text; close $fh }
sub read_file { my ($f) = @_; open(my $fh, '<', $f) or die "$f: $!"; local $/; my $t = <$fh>; close $fh; return $t }

my %base = (
    NAME => 'edge-t', WAN_IP => '203.0.113.13', WAN_GW => '203.0.113.1', LAN_IP => '192.0.2.1', LAN_PREFIX => '192.0.2',
    POOL_START => 100, POOL_LIMIT => 100, LEASE => '1h', MACHINE_IP => 'none', FORWARDS => '', DIAG => 0,
    LAN_NAME => 'ten-lan', SYSLOG_IP => '198.51.100.1', SYSLOG_PORT => 5514,
    TUNNEL_PEER_KEY => 'AAAA', TUNNEL_PEER_IP => '172.31.0.1', TUNNEL_NET => '172.31.0', TUNNEL_PORT => 51819,
    MGMT_SRC_IP => '198.51.100.7', DISPATCHER => '172.31.0.1', PAIR_PORT => 7444, AGENT_PORT => 7443, CA_FPR => 'SHA256:x', RETRY => 60,
    DNS_UPSTREAM => 'gateway',
);
my $n = 0;
sub run_gen {
    my (%over) = @_;
    my $key = delete $over{_resolver_key};
    $n++;
    my $o = "$dir/out$n";
    mkdir $o;
    write_file("$dir/domain$n.json", "\"lab.example\"\n");
    my %p = (%base, DNS_KEY_FILE => "$dir/domain$n.json", %over);
    if (defined $key) { write_file("$dir/resolver$n.json", $key); $p{DNS_RESOLVER_KEY_FILE} = "$dir/resolver$n.json"; delete $p{DNS_UPSTREAM} unless exists $over{DNS_UPSTREAM} }
    delete $p{$_} for grep { !defined $p{$_} } keys %p;
    write_file("$dir/p$n.conf", join('', map { "$_=$p{$_}\n" } sort keys %p));
    my $out = `$^X $gen $dir/p$n.conf $o 2>&1`;
    return ($? >> 8, $out, $o);
}
sub wan_of { my ($o) = @_; my ($w) = read_file("$o/network") =~ /(config interface 'wan'.*?)(?:\n\n|\z)/s; return $w }

# --- DNS_UPSTREAM=gateway: the outside gateway answers, on a STATIC leg
my ($rc, $out, $o) = run_gen();
is($rc, 0, 'DNS_UPSTREAM=gateway builds') or diag($out);
like($out, qr/^gen-config: DNS_UPSTREAM=gateway: edge-t is not under a cluster resolver; its DNS upstream is its outside gateway 203\.0\.113\.1/m, 'and prints one line saying so');
my $wan = wan_of($o);
like($wan, qr/option proto 'static'\n\toption ipaddr '203\.0\.113\.13'\n\toption netmask '255\.255\.255\.0'\n\toption gateway '203\.0\.113\.1'\n\tlist dns '203\.0\.113\.1'/, 'static leg with the gateway as its DNS');
unlike($wan, qr/peerdns/, 'no lease option on a static leg');
unlike(read_file("$o/firewall"), qr/dns_from_cluster_resolver/, 'no cluster resolver rule');
like(read_file("$o/hps-router.params"), qr/^HPS_DNS_MODE='gateway'\nHPS_WAN_PROTO='static'$/m, 'the image records both choices');

# --- the two choices are separate
($rc, $out, $o) = run_gen(DNS_UPSTREAM => 'dhcp');
is($rc, 0, 'DNS_UPSTREAM=dhcp with WAN_PROTO left out still takes a lease (as before)');
like(wan_of($o), qr/option proto 'dhcp'\n\toption peerdns '1'/, 'a dhcp leg with the lease\'s DNS');
($rc, $out) = run_gen(DNS_UPSTREAM => 'dhcp', WAN_PROTO => 'static');
isnt($rc, 0, 'DNS_UPSTREAM=dhcp on a static leg is refused (there is no lease)');
like($out, qr/WAN_PROTO=static has none: state WAN_PROTO=dhcp, or choose DNS_UPSTREAM=gateway/, 'and says what to choose');
($rc, $out) = run_gen(DNS_UPSTREAM => 'gateway', WAN_PROTO => 'dhcp');
isnt($rc, 0, 'DNS_UPSTREAM=gateway on a dhcp leg is refused (the gateway is not known)');
like($out, qr/WAN_PROTO=static, or choose DNS_UPSTREAM=dhcp/, 'and says what to choose');
($rc, $out, $o) = run_gen(_resolver_key => "\"203.0.113.5\"\n", WAN_PROTO => 'dhcp');
is($rc, 0, 'the cluster resolver on a dhcp leg builds') or diag($out);
like(wan_of($o), qr/option proto 'dhcp'\n\toption peerdns '0'\n\tlist dns '203\.0\.113\.5'/, 'the leg takes its address by lease and its DNS from the cluster, not the lease');
($rc, $out, $o) = run_gen(_resolver_key => "\"203.0.113.5\"\n");
like(wan_of($o), qr/option proto 'static'/, 'the cluster resolver with WAN_PROTO left out is a static leg');
($rc, $out) = run_gen(WAN_PROTO => 'pppoe');
isnt($rc, 0, 'WAN_PROTO=pppoe is refused');
like($out, qr/not a mode \(static or dhcp\)/, 'naming the modes');
($rc, $out) = run_gen(DNS_UPSTREAM => 'google');
like($out, qr/not a mode \(dhcp or gateway\)/, 'an upstream that is not a mode is refused naming the modes');

# --- DNS_ALLOW_FROM
# One dnsmasq instance answers on wan for the one source named, in the state openwrt-dns-serve-change leaves
($rc, $out, $o) = run_gen(DNS_ALLOW_FROM => '198.51.100.64/26');
is($rc, 0, 'DNS_ALLOW_FROM builds') or diag($out);
my $fw = read_file("$o/firewall");
like($fw, qr/config rule 'ceserve_wan'\n\toption name 'ceserve_wan'\n\toption ce_managed 'openwrt-dns-serve'\n\toption src 'wan'\n\tlist src_ip '198\.51\.100\.64\/26'\n\toption proto 'tcp udp'\n\toption dest_port '53'\n\toption family 'ipv4'\n\toption target 'ACCEPT'/, 'one rule for the source: UDP and TCP 53 on wan from it, named as the serve plugin names it');
is(scalar(() = $fw =~ /option name 'ceserve_wan'/g), 1, 'exactly one such rule');
unlike($fw, qr/dns_from_\d/, 'and no rule named from the value');
my $dhcp = read_file("$o/dhcp");
is(scalar(() = $dhcp =~ /^config dnsmasq\b/mg), 1, 'one dnsmasq instance with the source allowed');
unlike($dhcp, qr/dns_wan/, 'no second instance');
like($dhcp, qr/\tlist interface 'lan'\n\tlist interface 'wan'\n\tlist interface 'wg_hps'\n\toption ce_serve_src_wan '198\.51\.100\.64\/26'\n\tlist ce_serve_cut_wan 'wan'\n\tlist ce_serve_nif_wan 'wan'\n\tlist ce_serve_add_wan 'wan'\n/, 'it listens on lan, wan and the tunnel interface, with the serve state for the source');
unlike($dhcp, qr/notinterface/, 'and excludes no interface');
like(read_file("$o/hps-router.params"), qr/^HPS_DNS_ALLOW_FROM='198\.51\.100\.64\/26'$/m, 'recorded in the image');
($rc, $out, $o) = run_gen(DNS_ALLOW_FROM => '198.51.100.1');
is($rc, 0, 'a single address builds');
like(read_file("$o/firewall"), qr/list src_ip '198\.51\.100\.1\/32'\n\toption proto 'tcp udp'/, 'an address is allowed as a /32');
like(read_file("$o/dhcp"), qr/option ce_serve_src_wan '198\.51\.100\.1\/32'/, 'and so recorded');
($rc, $out) = run_gen(DNS_ALLOW_FROM => '198.51.100.1,198.51.100.64/26');
isnt($rc, 0, 'two sources are refused: one dnsmasq instance serves wan for one source');
like($out, qr/DNS_ALLOW_FROM names more than one source/, '  naming the entry and why');
($rc, $out, $o) = run_gen();
unlike(read_file("$o/firewall"), qr/ceserve_wan|dns_from_\d/, 'no DNS_ALLOW_FROM, no extra rule');
unlike(read_file("$o/dhcp"), qr/ce_serve_|dns_wan/, 'and no serve state');
for my $bad (
    [ '0.0.0.0/0'          => qr/0\.0\.0\.0 or broadcast/ ],
    [ '10.0.0.0/7'         => qr/shorter than \/8/ ],
    [ '198.51.100.1/33'    => qr/shorter than \/8 \(or longer than \/32\)/ ],
    [ '198.51.100.5/24'    => qr/host bits set \(the network is 198\.51\.100\.0\/24\)/ ],
    [ '0.0.0.0'            => qr/0\.0\.0\.0 or broadcast/ ],
    [ '255.255.255.255'    => qr/0\.0\.0\.0 or broadcast/ ],
    [ '198.51.100.256'     => qr/octet above 255/ ],
    [ 'gateway.example'    => qr/not an IPv4 address or network/ ],
    [ '198.51.100.1,198.51.100.1' => qr/lists '198\.51\.100\.1' twice/ ],
) {
    my ($v, $re) = @$bad;
    ($rc, $out) = run_gen(DNS_ALLOW_FROM => $v);
    isnt($rc, 0, "DNS_ALLOW_FROM=$v is refused");
    like($out, $re, '  naming the entry and why');
}

# --- the management rules and the web rules are kept
($rc, $out, $o) = run_gen(WEB_FROM => '198.51.100.0/24');
$fw = read_file("$o/firewall");
like($fw, qr/option name 'dns_from_lan125'\n.*?option src_ip '198\.51\.100\.0\/24'/s, 'WEB_FROM still admits DNS from the management network');
like($fw, qr/option name 'web_to_segment'\n\toption src 'wan'\n\toption dest 'lan'\n\tlist proto 'tcp'\n\tlist dest_port '80'\n\tlist dest_port '443'\n\toption src_ip '198\.51\.100\.0\/24'\n\toption dest_ip '192\.0\.2\.0\/24'/, 'and 80 and 443 to the segment');
like($fw, qr/option name 'Wan-wg-hps-from-manager-host'\n.*?list src_ip '198\.51\.100\.7'\n\toption proto 'udp'\n\toption dest_port '51819'/s, 'and the tunnel from the manager host (MGMT_SRC_IP)');

# --- DHCP_RESERVE: addresses kept, names still from the leases
($rc, $out, $o) = run_gen(DHCP_RESERVE => 'aa:bb:cc:dd:ee:01=192.0.2.10,Host-One=192.0.2.11,AA:BB:CC:DD:EE:02=192.0.2.12');
is($rc, 0, 'DHCP_RESERVE builds') or diag($out);
$dhcp = read_file("$o/dhcp");
like($dhcp, qr/config host\n\toption mac 'aa:bb:cc:dd:ee:01'\n\toption ip '192\.0\.2\.10'\n/, 'a reservation by MAC');
like($dhcp, qr/config host\n\toption name 'Host-One'\n\toption ip '192\.0\.2\.11'\n/, 'and one by the host name the machine sends');
like($dhcp, qr/option mac 'aa:bb:cc:dd:ee:02'/, 'a MAC is written in lower case');
unlike($dhcp, qr/config domain/, 'no name record is written for a reservation');
like($dhcp, qr/option domain 'ten-lan\.lab\.example'\n\toption local '\/ten-lan\.lab\.example\/'/, 'the names still come from the leases: domain and local');
($rc, $out) = run_gen(HOSTS => 'one:192.0.2.10');
isnt($rc, 0, 'HOSTS (a fixed name record) is still refused');
like($out, qr/HOSTS and EXTRA_NAMES are per-machine fixed records/, 'with its reason');
($rc, $out) = run_gen(EXTRA_NAMES => 'x:192.0.2.10');
isnt($rc, 0, 'EXTRA_NAMES is still refused');
for my $bad (
    [ 'one:192.0.2.10'                 => qr/is not <mac>=<ip> or <name>=<ip>/ ],
    [ 'one=192.0.3.10'                 => qr/not on the segment 192\.0\.2\.0\/24/ ],
    [ 'one=192.0.2.1'                  => qr/router's own address/ ],
    [ 'one=192.0.2.0'                  => qr/not on the segment/ ],
    [ 'one=192.0.2.255'                => qr/not on the segment/ ],
    [ 'one=192.0.2.300'                => qr/octet above 255/ ],
    [ 'bad_name=192.0.2.10'            => qr/neither a MAC .* nor a host name/ ],
    [ 'aa:bb:cc:dd:ee=192.0.2.10'      => qr/neither a MAC/ ],
    [ 'one=192.0.2.10,ONE=192.0.2.11'  => qr/lists 'ONE' twice|lists 'one' twice/ ],
    [ 'one=192.0.2.10,two=192.0.2.10'  => qr/gives 192\.0\.2\.10 to two machines/ ],
) {
    my ($v, $re) = @$bad;
    ($rc, $out) = run_gen(DHCP_RESERVE => $v);
    isnt($rc, 0, "DHCP_RESERVE=$v is refused");
    like($out, $re, '  naming the entry and why');
}

# --- PLUGIN_REQUIRE_SCRIPTS
($rc, $out, $o) = run_gen(PLUGIN_REQUIRE_SCRIPTS => 'openwrt-dns-alias-change,openwrt-dns-domain-change');
is($rc, 0, 'PLUGIN_REQUIRE_SCRIPTS builds');
like(read_file("$o/hps-router.params"), qr/^HPS_PLUGIN_REQUIRE_SCRIPTS='openwrt-dns-alias-change,openwrt-dns-domain-change'$/m, 'and the image records what it must hold');
($rc, $out) = run_gen(PLUGIN_REQUIRE_SCRIPTS => 'openwrt dns');
isnt($rc, 0, 'a name that is not a script name is refused');
like($out, qr/PLUGIN_REQUIRE_SCRIPTS entry 'openwrt dns' is not a script name/, 'naming it');

# --- nothing of a house or of a site in the repository's builder or its document
{
    local $/;
    for my $f (qw(router-image/gen-config.pl router-image/inside-build.sh router-image/build-router.sh router-image/check-allowlist.sh docs/ROUTER-IMAGE.md)) {
        my $t = read_file("$Bin/../$f");
        unlike($t, qr/\b10\.125\.|\b192\.168\.(?:62|125)\./, "$f names no address of the lab or of a house");
    }
}

# --- a misspelt parameter is refused, not ignored
($rc, $out) = run_gen(DNS_ALOW_FROM => '198.51.100.1');
isnt($rc, 0, 'a misspelt parameter is refused');
like($out, qr/not read by the generator: DNS_ALOW_FROM/, 'naming it');

done_testing;
