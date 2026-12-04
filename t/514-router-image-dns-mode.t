#!/usr/bin/env perl
# A router that is not under a cluster resolver (a test or bench router) is built only when it says so:
# DNS_UPSTREAM=dhcp. It takes its upstream from its outside DHCP lease, has no dns_from_cluster_resolver
# rule, and records the mode (HPS_DNS_MODE). It is never the default: with neither a usable key file nor
# the parameter the build is refused and the refusal names both ways (router-image/gen-config.pl).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

my $gen = "$Bin/../router-image/gen-config.pl";
my $inside = "$Bin/../router-image/inside-build.sh";
my $dir = tempdir(CLEANUP => 1);

sub write_file { my ($f, $text) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $text; close $fh }
sub read_file { my ($f) = @_; open(my $fh, '<', $f) or die "$f: $!"; local $/; my $t = <$fh>; close $fh; return $t }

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
    $n++;
    my $o = "$dir/out$n";
    mkdir $o;
    write_file("$dir/domain$n.json", "\"lab.example\"\n");
    my %p = (%base, DNS_KEY_FILE => "$dir/domain$n.json", %over);
    if (defined $key) { write_file("$dir/resolver$n.json", $key); $p{DNS_RESOLVER_KEY_FILE} = "$dir/resolver$n.json" }
    delete $p{$_} for grep { !defined $p{$_} } keys %p;
    write_file("$dir/p$n.conf", join('', map { "$_=$p{$_}\n" } sort keys %p));
    my $out = `$^X $gen $dir/p$n.conf $o 2>&1`;
    return ($? >> 8, $out, $o);
}

# --- the stated parameter
my ($rc, $out, $o) = run_gen(DNS_UPSTREAM => 'dhcp');
is($rc, 0, 'DNS_UPSTREAM=dhcp builds a router with no key file') or diag($out);
like($out, qr/^gen-config: DNS_UPSTREAM=dhcp: edge-t is not under a cluster resolver; .*DHCP lease/m, 'and prints one line saying so');
is(scalar(() = $out =~ /DNS_UPSTREAM=dhcp/g), 1, 'one line');
my $net = read_file("$o/network");
my ($wan) = $net =~ /(config interface 'wan'.*?)(?:\n\n|\z)/s;
like($wan, qr/option proto 'dhcp'/, 'the outside leg is a DHCP client');
like($wan, qr/option peerdns '1'/, 'whose DNS is the lease\'s');
unlike($wan, qr/list dns|option gateway|option ipaddr/, 'no static DNS, address or gateway');
unlike(read_file("$o/firewall"), qr/dns_from_cluster_resolver/, 'no rule admits a cluster resolver');
my $params = read_file("$o/hps-router.params");
like($params, qr/^HPS_DNS_MODE='dhcp'$/m, 'the image\'s parameters record the mode');
like($params, qr/^HPS_RESOLVER_IP=''$/m, 'and no resolver address');

# --- the cluster mode is as before and records its mode
($rc, $out, $o) = run_gen(_resolver_key => "\"203.0.113.5\"\n");
is($rc, 0, 'with a usable key file the router is under the cluster resolver');
like(read_file("$o/hps-router.params"), qr/^HPS_DNS_MODE='cluster'$/m, 'and the parameters say cluster');
like(read_file("$o/firewall"), qr/dns_from_cluster_resolver/, 'with its rule');
unlike($out, qr/DNS_UPSTREAM=dhcp/, 'and no dhcp line');

# --- never the default: refused, and the refusal names both ways
for my $case (
    [ 'neither a key file nor the parameter', {} ],
    [ 'a key file that is unreadable', { DNS_RESOLVER_KEY_FILE => "$dir/no-such-file" } ],
    [ 'a key file with no address on the outside network', { _resolver_key => "\"198.51.100.9\"\n" } ],
    [ 'a key file that is empty', { _resolver_key => "\"\"\n" } ],
) {
    my ($name, $over) = @$case;
    ($rc, $out, $o) = run_gen(%$over);
    isnt($rc, 0, "refused: $name");
    like($out, qr/DNS_RESOLVER_KEY_FILE/, '  the refusal names the key file');
    like($out, qr/DNS_UPSTREAM=dhcp/, '  and the parameter');
}

# --- the parameter is exact, and not combined with a key file
($rc, $out) = run_gen(DNS_UPSTREAM => 'yes');
isnt($rc, 0, 'DNS_UPSTREAM=yes is refused');
like($out, qr/not a mode \(the only one is dhcp\)/, 'and the only mode is named');
($rc, $out) = run_gen(DNS_UPSTREAM => '', _resolver_key => "\"203.0.113.5\"\n");
is($rc, 0, 'an empty DNS_UPSTREAM is no parameter: the key file stands');
($rc, $out) = run_gen(DNS_UPSTREAM => 'dhcp', _resolver_key => "\"203.0.113.5\"\n");
isnt($rc, 0, 'dhcp and a key file together are refused');
like($out, qr/both set/, 'saying so');

# --- the image records which mode it was built with (a banner line, from the parameters)
my $ib = read_file($inside);
like($ib, qr/HPS_DNS_MODE/, 'inside-build reads the mode');
like($ib, qr{echo " DNS: from the outside DHCP lease .*>> "\$R/etc/banner"}, 'and writes a banner line for dhcp');
like($ib, qr{echo " DNS: the cluster's resolver .*>> "\$R/etc/banner"}, 'and for cluster');
like($ib, qr/records no HPS_DNS_MODE/, 'and refuses a parameters file with no mode');

done_testing;
