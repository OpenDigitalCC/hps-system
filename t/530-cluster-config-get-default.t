#!/usr/bin/env perl
# IPS-50 lab fault: `hps-cluster-config get KEY` of a key that is not set but has a default says it is the default and what it is, for EVERY
# cluster key the registry-key catalogue gives a default for; a set key prints its value; a key with no default and not set is still "not set" (exit 4).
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

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}     = $base;
local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
local $ENV{HPS_CLUSTER_CONFIG_NO_SYSLOG} = 1;
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');

sub get {
    my ($key) = @_;
    my $cmd = join ' ', map { quotemeta } $^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-cluster-config", 'get', $key;
    my $out = qx($cmd < /dev/null 2>$base/stderr.txt);
    my $rc = $? >> 8;
    open(my $fh, '<', "$base/stderr.txt") or die $!;
    my $err = do { local $/; <$fh> };
    close $fh;
    return ($rc, $out, $err);
}

# the key of the ceiling, the one the lab found
my ($rc, $out, $err) = get('host_memory_max_ratio');
is($rc, 0, 'an unset key with a default: exit 0 (the default is in force)');
is($out, "host_memory_max_ratio is not set (default 2.0)\n", 'it says it is not set and what the default is');

# every cluster key the table gives a default for, by the catalogue
my %cat = map { $_->{key} => $_ } HPS::ClusterConfig::questions();
my @with = grep { my $c = $cat{ $_->{name} }; $_->{scope} eq 'cluster' && $c && (defined $c->{default} || defined $c->{default_from}) } HPS::Registry::Keys::keys_table();
cmp_ok(scalar @with, '>', 20, 'the catalogue gives a default to many keys') or diag scalar @with;
for my $r (@with) {
    my $c = $cat{ $r->{name} };
    ($rc, $out) = get($r->{name});
    my $want = defined $c->{default}
        ? qr/\A\Q$r->{name}\E is not set \(default \Q@{[ $c->{default} eq '' ? 'empty' : $c->{default} ]}\E\)\n\z/
        : qr/\A\Q$r->{name}\E is not set \(default: the value of \Q$c->{default_from}\E, which is not set either\)\n\z/;
    ok($rc == 0 && $out =~ $want, "$r->{name}: not set, says its default") or diag "rc=$rc out=$out";
}

# every cluster key whose meaning in the table names a default has one in the catalogue (the two cannot disagree by omission)
my @prose = grep { $_->{scope} eq 'cluster' && $_->{meaning} =~ /\bdefault\b/i && !($cat{ $_->{name} } && (defined $cat{ $_->{name} }{default} || defined $cat{ $_->{name} }{default_from})) } HPS::Registry::Keys::keys_table();
is_deeply([ map { $_->{name} } @prose ], [], 'no cluster key is documented with a default that the catalogue lacks') or diag join ' ', map { $_->{name} } @prose;

# a derived default says what it follows
$reg->cluster_set('lab', 'network_dhcp_ip', '10.99.1.1');
($rc, $out) = get('network_syslog_server');
is($out, "network_syslog_server is not set (default: the value of network_dhcp_ip, 10.99.1.1 now)\n", 'a default taken from another key names it and its value');

# a set key prints its value; a key with no default is not set
$reg->cluster_set('lab', 'host_memory_max_ratio', '3.5');
($rc, $out) = get('host_memory_max_ratio');
is($out, "3.5\n", 'a set key: its value');
($rc, $out, $err) = get('network_dhcp_iface');
is($rc, 4, 'a key with no default and not set: exit 4 as before');
is($out, '', 'nothing on standard output');
like($err, qr/network_dhcp_iface is not set/, 'and says so');

done_testing;
