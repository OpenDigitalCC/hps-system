#!/usr/bin/env perl
# IPS-64 P2: the cluster keys of the DNS upstream (network_dns_mode, network_dns_upstream,
# network_dns_permit, network_dns_listen): their rules, their cross-field refusals (each names the
# field), and that no default opens resolution to everyone.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::ClusterConfig;
use HPS::Registry::Keys;

$ENV{HPS_CLUSTER_CONFIG_NO_SYSLOG} = 1;
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db");
my $cc = HPS::ClusterConfig->new(registry => $reg, cluster => 'lab', logger => sub { });

my %q = map { $_->{key} => $_ } HPS::ClusterConfig::questions();
sub bad  { my ($k, $v, $re, $label) = @_; my $m = HPS::ClusterConfig::validate_value($q{$k}, $v); like($m // '', $re, "$k rejects $label") }
sub good { my ($k, $v, $label) = @_; is(scalar HPS::ClusterConfig::validate_value($q{$k}, $v), undef, "$k accepts $label") }

# --- the catalogue and the key table carry the four keys
for my $k (qw(network_dns_mode network_dns_upstream network_dns_permit network_dns_listen)) {
    ok($q{$k}, "$k is in the catalogue");
    ok(HPS::Registry::Keys::lookup('cluster', $k), "$k is in the registry key table");
}

# --- no default opens resolution to everyone
is($q{network_dns_permit}{default}, '', 'the permitted list is empty by default (the cluster\'s own networks only)');
is($q{network_dns_upstream}{default}, '', 'no upstream by default');
is($q{network_dns_listen}{default}, '', 'no extra listen address by default');
is($q{network_dns_mode}{default}, 'root', 'root is the default mode');
ok(!$q{$_}{required}, "$_ is optional") for qw(network_dns_mode network_dns_upstream network_dns_permit network_dns_listen);

# --- rules
good('network_dns_mode', 'root', 'root');
good('network_dns_mode', 'forward', 'forward');
bad('network_dns_mode', 'recursive', qr/must be one of root, forward/, 'another word');
good('network_dns_upstream', '', 'empty');
good('network_dns_upstream', '192.0.2.53 192.0.2.54', 'two addresses');
bad('network_dns_upstream', 'dns.example.org', qr/not an IPv4 address/, 'a name');
good('network_dns_permit', '', 'empty');
good('network_dns_permit', '192.0.2.0/24, 198.51.100.7/32', 'a network and a host');
bad('network_dns_permit', '192.0.2.0', qr/not an IPv4 network/, 'an address with no prefix');
bad('network_dns_permit', '192.0.2.0/33', qr/not an IPv4 network/, 'prefix 33');
bad('network_dns_permit', '0.0.0.0/0', qr/shorter than \/8/, 'the whole of IPv4');
bad('network_dns_permit', '10.0.0.0/7', qr/shorter than \/8/, '/7');
good('network_dns_permit', '10.0.0.0/8', '/8');
bad('network_dns_permit', '192.0.2.5/24', qr/host bits set \(the network is 192\.0\.2\.0\/24\)/, 'host bits');
bad('network_dns_permit', '192.0.2.0/24 192.0.2.0/24', qr/named twice/, 'a repeat');
bad('network_dns_permit', join(' ', map { "10.$_.0.0/16" } 1 .. 33), qr/more than 32/, 'thirty-three entries');

# --- cross-field refusals name the field
sub refusal {
    my ($entries) = @_;
    my $p = $cc->plan([ map { +{ key => $_->[0], value => $_->[1], line => 0 } } @$entries ]);
    return join(' | ', map { "$_->{key}: $_->{message}" } @{ $p->{errors} });
}
like(refusal([ [ network_dns_mode => 'forward' ] ]), qr/^network_dns_(?:mode|upstream): network_dns_mode forward needs exactly one address in network_dns_upstream \(it has 0\)/, 'forward with no upstream is refused, naming the field');
like(refusal([ [ network_dns_mode => 'forward' ], [ network_dns_upstream => '192.0.2.53 192.0.2.54' ] ]), qr/network_dns_mode forward needs exactly one address .* \(it has 2\)/, 'forward with two upstreams is refused');
is(refusal([ [ network_dns_mode => 'forward' ], [ network_dns_upstream => '192.0.2.53' ] ]), '', 'forward with one upstream is accepted');
is(refusal([ [ network_dns_mode => 'root' ] ]), '', 'root with no upstream is accepted (the cluster answers its own names)');
is(refusal([ [ network_dns_mode => 'root' ], [ network_dns_upstream => '192.0.2.1 192.0.2.2 192.0.2.3 192.0.2.4' ] ]), '', 'root with four upstreams is accepted');
like(refusal([ [ network_dns_upstream => '192.0.2.1 192.0.2.2 192.0.2.3 192.0.2.4 192.0.2.5' ] ]), qr/^network_dns_upstream: more than 4 upstream servers/, 'five upstreams');
like(refusal([ [ network_dns_upstream => '127.0.0.1' ] ]), qr/^network_dns_upstream: not an address a resolver can ask \(loopback/, 'a loopback upstream');
like(refusal([ [ network_dns_upstream => '0.0.0.0' ] ]), qr/^network_dns_upstream: not an address a resolver can ask/, '0.0.0.0 as upstream');
like(refusal([ [ network_dns_upstream => '192.0.2.1 192.0.2.1' ] ]), qr/^network_dns_upstream: an address is named twice/, 'a repeated upstream');
like(refusal([ [ network_dns_listen => '127.0.0.1' ] ]), qr/^network_dns_listen: not an address the resolver can answer on/, 'a loopback listen address');
like(refusal([ [ network_dns_permit => '0.0.0.0/0' ] ]), qr/^network_dns_permit: '0\.0\.0\.0\/0' opens the resolver to a range shorter than \/8/, 'permit of everyone is refused naming the field');

# a stored forward mode is held to its rule when the upstream is later emptied
$cc->apply([ { key => 'network_dns_mode', value => 'forward', line => 0 }, { key => 'network_dns_upstream', value => '192.0.2.53', line => 0 } ]);
like(refusal([ [ network_dns_upstream => '' ] ]), qr/network_dns_mode forward needs exactly one address/, 'emptying the upstream of a forward cluster is refused');

done_testing;
