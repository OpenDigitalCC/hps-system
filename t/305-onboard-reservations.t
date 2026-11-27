#!/usr/bin/env perl
# hps-onboard reservations: the DHCP reservations the boot server generated, host by
# host, and whether the file agrees with the registry. Read only.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/clusters/lab/services");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my $file = "$base/clusters/lab/services/dhcp_addresses";

# two NICs, last booted from the second; one NIC; a host with no address; a host whose file line is stale
my ($a1, $a2) = ('525400000a01', '525400000a02');
my ($b1) = ('525400000b01');
my ($c1) = ('525400000c01');
my ($d1) = ('525400000d01');
$reg->host_set($a1, 'STATE', 'INSTALLED');
$reg->host_set($a1, 'HOSTNAME', 'sch-001.lab.example');
$reg->host_set($a1, 'IP', '10.9.0.11');
$reg->host_set($a1, 'macs', encode_json([ { mac => '52:54:00:00:0a:01' }, { mac => '52:54:00:00:0a:02' } ]));
$reg->host_set($a1, 'boot_mac_last', '52:54:00:00:0a:02');
$reg->host_set($b1, 'STATE', 'INSTALLED');
$reg->host_set($b1, 'HOSTNAME', 'tch-001');
$reg->host_set($b1, 'IP', '10.9.0.12');
$reg->host_set($c1, 'STATE', 'HELD');
$reg->host_set($d1, 'STATE', 'INSTALLED');
$reg->host_set($d1, 'HOSTNAME', 'tch-002');
$reg->host_set($d1, 'IP', '10.9.0.14');
$reg->host_set($d1, 'boot_mac_last', 'aa:bb:cc:dd:ee:ff');    # not a MAC of the host: ignored

my $ob = HPS::Onboard->new(registry => $reg);

# no file yet
my $r = $ob->reservations;
is($r->{file_present}, 0, 'no file: said so');
is_deeply([ map { $_->{status} } @{ $r->{hosts} } ], [ 'no-file', 'no-file', 'no-address', 'no-file' ], 'every host with an address is no-file');

# a file as the generator writes it: a1 reserved on its SECOND mac, b1 right, d1 stale (other mac), and a workload line
open(my $fh, '>', $file) or die;
print {$fh} "52:54:00:00:0a:02,10.9.0.11,sch-001\n52:54:00:00:0b:01,10.9.0.12,tch-001\n52:54:00:00:ff:01,10.9.0.14,tch-002\n52:54:00:00:ee:01,10.9.0.99,wl-nic\n";
close $fh;
my $before = do { local (@ARGV, $/) = ($file); <> };
$r = $ob->reservations;
is($r->{file_present}, 1, 'file present');
my %h = map { $_->{mac} => $_ } @{ $r->{hosts} };
is($h{$a1}{reserved_mac}, '52:54:00:00:0a:02', 'a host that last booted from its second MAC: that MAC is reserved');
is_deeply($h{$a1}{other_macs}, ['52:54:00:00:0a:01'], '... and the other MAC is listed (a pool address)');
is($h{$a1}{expected}, '52:54:00:00:0a:02,10.9.0.11,sch-001', 'the line the registry gives (label without the domain)');
is($h{$a1}{status}, 'ok', 'the file agrees');
is($h{$a1}{file_mac}, '52:54:00:00:0a:02', 'file_mac: the MAC the file holds the address for');
is($h{$b1}{reserved_mac}, '52:54:00:00:0b:01', 'one NIC: the host key MAC');
is($h{$b1}{status}, 'ok', 'agrees');
is($h{$c1}{status}, 'no-address', 'a host without HOSTNAME and IP makes no line');
is($h{$d1}{reserved_mac}, '52:54:00:00:0d:01', 'a boot_mac_last that is not a MAC of the host is ignored');
is($h{$d1}{status}, 'differs', 'the file holds the address for another MAC: stale, visible');
is($h{$d1}{file_mac}, '52:54:00:00:ff:01', '... and says which');
is($r->{other_lines}, 1, 'a line no host owns (a workload NIC) is counted');

# the host moves to its first MAC; the file still has the second: differs
$reg->host_set($a1, 'boot_mac_last', '52:54:00:00:0a:01');
$r = $ob->reservations;
%h = map { $_->{mac} => $_ } @{ $r->{hosts} };
is($h{$a1}{status}, 'differs', 'the registry moved the reservation, the file did not: differs');
$reg->host_unset($b1, 'IP');
$reg->host_set($b1, 'IP', '10.9.0.77');
$r = $ob->reservations;
%h = map { $_->{mac} => $_ } @{ $r->{hosts} };
is($h{$b1}{status}, 'differs', 'a changed address with the same MAC: differs');
$reg->host_set($b1, 'HOSTNAME', 'tch-009');
$reg->host_set($b1, 'IP', '10.9.0.88');
$reg->host_set($c1, 'HOSTNAME', 'tch-003');
$reg->host_set($c1, 'IP', '10.9.0.13');
%h = map { $_->{mac} => $_ } @{ $ob->reservations->{hosts} };
is($h{$c1}{status}, 'missing', 'an address with no line in the file: missing');

is(do { local (@ARGV, $/) = ($file); <> }, $before, 'the file was not touched');

# CLI
sub run_cli {
    my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-onboard", @_);
    my $out = qx(@cmd 2>&1);
    return ($? >> 8, $out);
}
my ($rc, $out) = run_cli('reservations');
is($rc, 1, 'CLI: exit 1 while a host differs or is missing') or diag $out;
like($out, qr/^sch-001\.lab\.example  10\.9\.0\.11  differs$/m, 'CLI names host, address and status');
like($out, qr/^  reserved MAC  52:54:00:00:0a:01$/m, 'CLI shows the reserved MAC');
like($out, qr/^  other MACs    52:54:00:00:0a:02 \(pool addresses\)$/m, 'CLI shows the other MACs');
like($out, qr/^  the registry gives  52:54:00:00:0a:01,10\.9\.0\.11,sch-001$/m, 'CLI shows the line the registry gives when it differs');
($rc, $out) = run_cli('reservations', '--json');
my $j = eval { decode_json($out) };
is(ref $j->{hosts}, 'ARRAY', 'CLI --json: hosts') or diag $out;
is($j->{file_present}, 1, 'CLI --json: file_present');
($rc, $out) = run_cli('reservations', 'extra');
is($rc, 2, 'CLI: an argument is a usage error');
($rc, $out) = run_cli('reservations', '--dry-run');
is($rc, 2, 'CLI: --dry-run is refused (nothing to preview)');
like($out, qr/--dry-run is not supported by this verb; nothing was changed/, '... as a verb that does not take it');
is(do { local (@ARGV, $/) = ($file); <> }, $before, 'the CLI did not touch the file');

# all agree: exit 0
open($fh, '>', $file) or die;
print {$fh} "52:54:00:00:0a:01,10.9.0.11,sch-001\n52:54:00:00:0b:01,10.9.0.88,tch-009\n52:54:00:00:0c:01,10.9.0.13,tch-003\n52:54:00:00:0d:01,10.9.0.14,tch-002\n";
close $fh;
($rc, $out) = run_cli('reservations');
is($rc, 0, 'CLI: exit 0 when every file line agrees') or diag $out;

done_testing;
