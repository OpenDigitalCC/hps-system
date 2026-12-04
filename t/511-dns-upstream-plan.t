#!/usr/bin/env perl
# IPS-64 P3: the resolver configuration generated from the registry alone. Every segment's domain is
# forwarded to the machine that declares provides_network on it, by its leased or reserved address
# outside the segments; the rest goes to the upstreams; who may ask is the own networks, the routers'
# addresses and the permitted list. A segment with no router gets no forward, and the plan says so.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::DnsUpstream;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db");
sub put { $reg->cluster_set('lab', $_[0], $_[1]) }
sub leases { open(my $lf, '>', "$base/leases") or die; print {$lf} $_[0]; close $lf }

put(network_dns_domain => 'lab.example');
put(network_dhcp_ip    => '10.100.1.1');
put(network_cidr       => '10.100.1.1/24');
put(network_layout     => {
    prov => { cidr => '10.100.1.0/24', vlan => undef, bridge => 'br-prov', purpose => 'provisioning' },
    ext  => { cidr => '203.0.113.0/24', vlan => 202, bridge => 'br-ext', purpose => 'workload' },
    'ten-lan'  => { kind => 'vxlan', vni => 10001, over => 'tr', bridge => 'br-s10001', purpose => 'workload', segment => JSON::PP::true, tenant => 'ten' },
    'ten-bare' => { kind => 'vxlan', vni => 10002, over => 'tr', bridge => 'br-s10002', purpose => 'workload', segment => JSON::PP::true, tenant => 'ten' },
    'ten-down' => { kind => 'vxlan', vni => 10003, over => 'tr', bridge => 'br-s10003', purpose => 'workload', segment => JSON::PP::true, tenant => 'ten' },
});
# a router on ten-lan (its outside leg on ext), a router on ten-down with no address, a plain machine on ten-bare
put(workload_rt => { state => 'running', vms => {
    'ten-edge' => { provides_network => JSON::PP::true, macs => ['52:54:00:aa:00:01', '52:54:00:aa:00:02'], define => ['--net', 'br-ext', '--net', 'br-s10001'] },
} });
put(workload_rt2 => { state => 'running', vms => {
    'ten-edge2' => { provides_network => JSON::PP::true, macs => ['52:54:00:bb:00:01', '52:54:00:bb:00:02'], define => ['--net', 'br-ext', '--net', 'br-s10003'] },
} });
put(workload_app => { state => 'running', vms => {
    'ten-app' => { macs => ['52:54:00:cc:00:01'], define => ['--net', 'br-s10002'] },
} });
leases("2000000000 52:54:00:aa:00:01 203.0.113.13 ten-edge *\n2000000000 52:54:00:aa:00:02 192.0.2.99 ten-edge *\n2000000000 52:54:00:cc:00:01 192.168.62.100 ten-app *\n");
my %lease = (leases_file => "$base/leases", now => 1_800_000_000);

sub planned { return HPS::DnsUpstream::plan(HPS::DnsUpstream::gather($reg, 'lab', %lease)) }

# --- the forward follows the registry: nothing is typed by hand
my $p = planned();
is_deeply([ map { "$_->{domain}>$_->{address}" } @{ $p->{forwards} } ], ['ten-lan.lab.example>203.0.113.13'],
    'ten-lan.lab.example is forwarded to the router\'s address on ext (not its leg on the segment)');
like($p->{forwards}[0]{reason}, qr/ten-edge of rt declares provides_network with a leg on ten-lan; its address on ext is 203\.0\.113\.13, its lease/, 'the reason is stated');
my %nf = map { $_->{segment} => $_->{reason} } @{ $p->{noforward} };
like($nf{'ten-bare'}, qr/no machine declares provides_network with a leg on ten-bare/, 'a segment with no router has no forward, and says why');
like($nf{'ten-down'}, qr/ten-edge2 of rt2 declares provides_network on ten-down but has no leased or reserved address/, 'a router with no address has no forward, and says why');

# --- the address changes: the next generation follows it
leases("2000000000 52:54:00:aa:00:01 203.0.113.77 ten-edge *\n");
is(planned()->{forwards}[0]{address}, '203.0.113.77', 'a new lease gives a new forward');
leases('');
is(planned()->{noforward}[0]{segment}, 'ten-bare', 'no lease and no reservation: no forward for ten-lan');
is(scalar @{ planned()->{forwards} }, 0, 'no forwards at all');
put(workloadnet_rt => { 'ten-edge' => [ { nic => 0, net => 'ext', mac => '52:54:00:aa:00:01', ip => '203.0.113.20', since => 'x' } ] });
$p = planned();
is($p->{forwards}[0]{address}, '203.0.113.20', 'a reservation stands in for a lease');
like($p->{forwards}[0]{reason}, qr/its reservation \(no lease now\)/, 'and the reason says so');
leases("2000000000 52:54:00:aa:00:01 203.0.113.20 ten-edge *\n");
like(planned()->{forwards}[0]{reason}, qr/its reserved lease/, 'a lease equal to the reservation is a reserved lease');

# --- the upstreams, the rest of the names
put(network_dns_upstream => '192.0.2.53 192.0.2.54');
$p = planned();
is_deeply($p->{upstream}, ['192.0.2.53', '192.0.2.54'], 'the upstreams are read from network_dns_upstream');
is(HPS::DnsUpstream::servers_file($p),
    "# written by hps-dns-upstream from the registry; do not edit\n# a segment's domain goes to the router that declares provides_network on it; the rest to network_dns_upstream\n"
    . "server=/ten-lan.lab.example/203.0.113.20\nserver=192.0.2.53\nserver=192.0.2.54\n", 'the servers file');
like($p->{rest}, qr/forwarded to 192\.0\.2\.53, 192\.0\.2\.54/, 'the rest goes to the upstreams');
put(network_dns_upstream => '');
$p = planned();
is(HPS::DnsUpstream::servers_file($p) =~ /^server=[0-9]/m ? 1 : 0, 0, 'no upstream: no plain server line');
like($p->{rest}, qr/the cluster answers its own names only/, 'and the plan says the cluster answers its own names only');

# --- who may ask
is_deeply([ map { "$_->{cidr} $_->{kind}" } @{ planned()->{permit} } ], ['10.100.1.0/24 own', '203.0.113.20/32 router'],
    'empty permitted list: the provisioning network and the router only; ext is not assumed to be the cluster\'s own');
put(network_dns_permit => '198.51.100.0/24 192.0.2.0/24');
is_deeply([ map { "$_->{cidr} $_->{kind}" } @{ planned()->{permit} } ],
    ['10.100.1.0/24 own', '203.0.113.20/32 router', '198.51.100.0/24 configured', '192.0.2.0/24 configured'], 'the configured list is added');
my $nft = HPS::DnsUpstream::nft_file(planned());
like($nft, qr/elements = \{ 10\.100\.1\.0\/24, 203\.0\.113\.20\/32, 198\.51\.100\.0\/24, 192\.0\.2\.0\/24 \}/, 'nft set carries the permitted sources');
like($nft, qr/ip daddr \{ 10\.100\.1\.1 \} udp dport 53 ip saddr != \@permitted drop/, 'udp 53 to the resolver from any other source is dropped');
like($nft, qr/ip daddr \{ 10\.100\.1\.1 \} tcp dport 53 ip saddr != \@permitted drop/, 'and tcp');
unlike($nft, qr/0\.0\.0\.0\/0/, 'never everyone');
put(network_dns_listen => '203.0.113.5');
$nft = HPS::DnsUpstream::nft_file(planned());
like($nft, qr/ip daddr \{ 10\.100\.1\.1, 203\.0\.113\.5 \} udp dport 53/, 'the extra listen address is covered by the same drop');
like($nft, qr/ip daddr \{ 10\.100\.1\.1, 203\.0\.113\.5 \} udp dport \{ 67, 69 \} drop/, 'DHCP and TFTP are not offered on the resolver addresses to anyone');
like($nft, qr/^table inet hps_dns_permit$/m, 'the rules are their own table');
is(scalar(() = $nft =~ /^delete table /mg), 1, 'one delete, of that table only');
unlike($nft, qr/flush|ruleset|\bip6?\s+filter\b|inet filter/, 'nothing else of the host firewall is flushed or named');
unlike($nft, qr/accept\n\t\t/, 'the chain only drops (policy accept leaves every other address and port as it is)');
like($nft, qr/policy accept;/, 'the chain policy is accept');
# --- serving: what show says of each extra address
{
    my $pp = planned();
    is_deeply([ map { $_->{text} } @{ HPS::DnsUpstream::serving($pp, { loaded => 0, addresses => [], cause => 'nft is not installed in the boot server' }) } ],
        ['not serving on 203.0.113.5: the permit rules are not loaded (nft is not installed in the boot server)'], 'rules not loaded: not serving, with the cause');
    is_deeply([ map { $_->{text} } @{ HPS::DnsUpstream::serving($pp, { loaded => 1, addresses => ['203.0.113.5'], cause => '' }) } ],
        ['serving on 203.0.113.5: the permit rules are loaded'], 'rules loaded for it: serving');
    like(HPS::DnsUpstream::serving($pp, { loaded => 1, addresses => ['198.51.100.9'], cause => '' })->[0]{text},
        qr/^not serving on 203\.0\.113\.5: the permit rules are not loaded/, 'rules loaded for other addresses only: not serving');
    my $s = HPS::DnsUpstream::read_state("$base/no-such-dir");
    is($s->{loaded}, 0, 'no state file is "not loaded"');
    my $sd = "$base/state"; make_path($sd);
    open(my $sf, '>', "$sd/dns_permit.state") or die; print {$sf} "loaded 203.0.113.5 198.51.100.9\n"; close $sf;
    is_deeply(HPS::DnsUpstream::read_state($sd), { loaded => 1, addresses => ['203.0.113.5', '198.51.100.9'], cause => '' }, 'a loaded state is read');
    open($sf, '>', "$sd/dns_permit.state") or die; print {$sf} "not-loaded nft -f failed: boom\n"; close $sf;
    is_deeply(HPS::DnsUpstream::read_state($sd), { loaded => 0, addresses => [], cause => 'nft -f failed: boom' }, 'a not-loaded state carries its cause');
}

# --- a forward to the resolver's own address would loop
put(network_dns_listen => '203.0.113.20');
$p = planned();
is(scalar @{ $p->{forwards} }, 0, 'a router address that is the resolver\'s own is not forwarded to');
like((map { $_->{reason} } grep { $_->{segment} eq 'ten-lan' } @{ $p->{noforward} })[0] // '', qr/would loop/, 'and the reason says so');
put(network_dns_listen => '');

# --- show is the same plan, and writes nothing; generate writes and reports a change once
my $text = HPS::DnsUpstream::render(planned());
like($text, qr/ten-lan\.lab\.example -> 203\.0\.113\.20\n    why: ten-edge of rt/, 'render: the forward and why');
like($text, qr/No forward .*\n  ten-bare\.lab\.example: no machine declares/, 'render: the segment with no forward');
like($text, qr/203\.0\.113\.20\/32 \(router\): outside address of ten-edge/, 'render: why the router may ask');
my $dir = "$base/clusters/lab/services";
my @c1 = HPS::DnsUpstream::write_files(planned(), $dir);
is_deeply(\@c1, [ 'dns_permit.nft', 'dns_servers' ], 'first write: both files');
is_deeply([ HPS::DnsUpstream::write_files(planned(), $dir) ], [], 'second write: nothing changed');
leases("2000000000 52:54:00:aa:00:01 203.0.113.21 ten-edge *\n");
put(workloadnet_rt => { 'ten-edge' => [ { nic => 0, net => 'ext', mac => '52:54:00:aa:00:01', ip => '203.0.113.21', since => 'x' } ] });
is_deeply([ HPS::DnsUpstream::write_files(planned(), $dir) ], [ 'dns_permit.nft', 'dns_servers' ], 'a changed address changes both files');

# --- a router with legs on two segments and on ext: the outside leg is the one forwarded to, whatever the NIC order
my $base2 = tempdir(CLEANUP => 1);
my $reg2  = HPS::Registry->new(config_base => $base2, system_registry => "$base2/system.db");
make_path("$base2/clusters/lab/cluster.db");
$reg2->cluster_set('lab', network_dns_domain => 'lab.example');
$reg2->cluster_set('lab', network_dhcp_ip => '10.100.1.1');
$reg2->cluster_set('lab', network_layout => {
    ext => { cidr => '203.0.113.0/24', vlan => 202, bridge => 'br-ext', purpose => 'workload' },
    'ten-a' => { kind => 'vxlan', vni => 10004, over => 'tr', bridge => 'br-s10004', purpose => 'workload', segment => JSON::PP::true },
    'ten-b' => { kind => 'vxlan', vni => 10005, over => 'tr', bridge => 'br-s10005', purpose => 'workload', segment => JSON::PP::true },
});
$reg2->cluster_set('lab', workload_rt4 => { vms => { 'ten-edge4' => { provides_network => JSON::PP::true,
    macs => ['52:54:00:dd:00:01', '52:54:00:dd:00:02', '52:54:00:dd:00:03'], define => ['--net', 'br-s10005', '--net', 'br-s10004', '--net', 'br-ext'] } } });
open(my $l2, '>', "$base2/leases") or die;
print {$l2} "2000000000 52:54:00:dd:00:01 192.168.5.1 x *\n2000000000 52:54:00:dd:00:02 192.168.4.1 x *\n2000000000 52:54:00:dd:00:03 203.0.113.40 x *\n";
close $l2;
my $p2 = HPS::DnsUpstream::plan(HPS::DnsUpstream::gather($reg2, 'lab', leases_file => "$base2/leases", now => 1_800_000_000));
is_deeply([ map { "$_->{domain}>$_->{address}" } @{ $p2->{forwards} } ], [ 'ten-a.lab.example>203.0.113.40', 'ten-b.lab.example>203.0.113.40' ],
    'both segments go to the router\'s address on ext, not to its leg on the other segment');
is_deeply([ map { $_->{cidr} } @{ $p2->{permit} } ], ['203.0.113.40/32'], 'no provisioning network key: only the router may ask; the segment legs never do');


done_testing;
