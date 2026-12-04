#!/usr/bin/env perl
# IPS-64 item 3: hps-dns-upstream show is read-only and prints what would be generated and why;
# generate --dry-run writes nothing; generate writes the two files and exits 10 when they changed, 0 when not.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db");
sub put { $reg->cluster_set('lab', $_[0], $_[1]) }
put(network_dns_domain => 'lab.example');
put(network_dhcp_ip    => '10.100.1.1');
put(network_cidr       => '10.100.1.1/24');
put(network_layout     => {
    ext => { cidr => '203.0.113.0/24', vlan => 202, bridge => 'br-ext', purpose => 'workload' },
    'ten-lan' => { kind => 'vxlan', vni => 10001, over => 'tr', bridge => 'br-s10001', purpose => 'workload', segment => JSON::PP::true, tenant => 'ten' },
    'ten-x'   => { kind => 'vxlan', vni => 10002, over => 'tr', bridge => 'br-s10002', purpose => 'workload', segment => JSON::PP::true, tenant => 'ten' },
});
put(workload_rt => { vms => { 'ten-edge' => { provides_network => JSON::PP::true, macs => ['52:54:00:aa:00:01', '52:54:00:aa:00:02'], define => ['--net', 'br-ext', '--net', 'br-s10001'] } } });
open(my $lf, '>', "$base/leases") or die;
print {$lf} "2000000000 52:54:00:aa:00:01 203.0.113.13 ten-edge *\n";
close $lf;
$ENV{HPS_CONFIG_BASE} = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
$ENV{HPS_DNSMASQ_LEASES} = "$base/leases";
my $bin = "$Bin/../bin/hps-dns-upstream";
my $dir = "$base/clusters/lab/services";

sub run {
    my @cmd = ($^X, $bin, @_);
    open(my $ph, '-|', "@cmd 2>&1") or die;
    my $out = do { local $/; <$ph> };
    close $ph;
    return ($? >> 8, $out);
}

my ($rc, $out) = run('show', '--cluster', 'lab');
is($rc, 0, 'show exits 0');
like($out, qr/ten-lan\.lab\.example -> 203\.0\.113\.13\n    why: ten-edge of rt declares provides_network with a leg on ten-lan/, 'show prints the forward and why');
like($out, qr/ten-x\.lab\.example: no machine declares provides_network/, 'show prints the segment that has no forward');
like($out, qr/10\.100\.1\.0\/24 \(own\)/, 'show prints who may ask');
ok(!-e "$dir/dns_servers" && !-e "$dir/dns_permit.nft", 'show wrote nothing');
($rc, $out) = run('show', '--dry-run', '--cluster', 'lab');
is($rc, 2, 'show --dry-run is a usage error (show is already read-only)');
($rc, $out) = run('generate', '--dry-run', '--cluster', 'lab');
is($rc, 0, 'generate --dry-run exits 0');
like($out, qr/dry run: nothing written/, 'and says nothing was written');
ok(!-e "$dir/dns_servers", 'generate --dry-run wrote nothing');
($rc, $out) = run('generate', '--cluster', 'lab');
is($rc, 10, 'generate exits 10 when it changed a file');
like($out, qr/written: dns_permit\.nft, dns_servers/, 'and names them');
open(my $fh, '<', "$dir/dns_servers") or die; my $srv = do { local $/; <$fh> }; close $fh;
like($srv, qr/^server=\/ten-lan\.lab\.example\/203\.0\.113\.13$/m, 'the servers file has the forward');
($rc, $out) = run('generate', '--cluster', 'lab');
is($rc, 0, 'generate exits 0 when nothing changed');
($rc, $out) = run('generate', '--json', '--cluster', 'lab');
like($out, qr/"forwards"\s*:\s*\[/, '--json prints the plan');
($rc, $out) = run('bogus');
is($rc, 2, 'an unknown verb is a usage error');
put(network_dns_listen => '203.0.113.5');
($rc, $out) = run('show', '--cluster', 'lab');
like($out, qr/not serving on 203\.0\.113\.5: the permit rules are not loaded/, 'show: an extra listen address with no loaded rules is not served');
open(my $sf, '>', "$dir/dns_permit.state") or die; print {$sf} "not-loaded nft is not installed in the boot server\n"; close $sf;
($rc, $out) = run('show', '--cluster', 'lab');
like($out, qr/not serving on 203\.0\.113\.5: the permit rules are not loaded \(nft is not installed in the boot server\)/, 'show: and the cause');
open($sf, '>', "$dir/dns_permit.state") or die; print {$sf} "loaded 203.0.113.5\n"; close $sf;
($rc, $out) = run('show', '--cluster', 'lab');
like($out, qr/serving on 203\.0\.113\.5: the permit rules are loaded/, 'show: loaded rules, serving');
($rc, $out) = run('show', '--json', '--cluster', 'lab');
like($out, qr/"serving"\s*:\s*\[\s*\{[^}]*"address"\s*:\s*"203\.0\.113\.5"/s, 'show --json carries it');
unlink "$dir/dns_permit.state";
put(network_dns_listen => '');
put(network_dns_domain => '');
($rc, $out) = run('show', '--cluster', 'lab');
is($rc, 1, 'no cluster domain: exit 1');
like($out, qr/network_dns_domain is not set/, 'and it names the key');

done_testing;
