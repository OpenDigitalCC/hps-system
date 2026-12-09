#!/usr/bin/env perl
# hps-onboard assign sets boot_bridge for a type that runs guests when the cluster's network_layout has
# a network with uplink boot, and says so; an explicit --host-key wins; other layouts and types change nothing.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->os_set('x86_64:nixos:26.05', 'kernel', 'bzImage');
my $ob = HPS::Onboard->new(registry => $reg);

my $n = 0;
sub held { my $m = sprintf '52:54:00:00:04:%02x', ++$n; $reg->host_set($m, 'STATE', 'HELD'); return $m }
sub assign { my ($m, $type, @hk) = @_;
    return $ob->assign($m, { type => $type, profile => 'STARTER', os => 'x86_64:nixos:26.05', host_keys => [@hk] }) }

# no layout at all
my $m = held();
my $r = assign($m, 'TCH');
ok(!$reg->host_exists($m, 'boot_bridge'), 'no layout: no key written');
like($r->{notes}[0], qr/no network with uplink boot/, 'no layout: a one-line note') or diag explain $r;
is(scalar @{ $r->{notes} }, 1, 'exactly one line');

# a layout without an uplink-boot network
$reg->cluster_set('lab', 'network_layout', { client => { cidr => '10.1.0.0/24', vlan => 110, bridge => 'br-client', purpose => 'tenant' } });
$m = held();
$r = assign($m, 'TCH');
ok(!$reg->host_exists($m, 'boot_bridge'), 'layout without uplink boot: no key written');
like($r->{notes}[0], qr/no network with uplink boot/, 'layout without uplink boot: the note');

# a layout with one
$reg->cluster_set('lab', 'network_layout', {
    client => { cidr => '10.1.0.0/24', vlan => 110, bridge => 'br-client', purpose => 'tenant' },
    prov   => { cidr => '10.99.0.0/24', bridge => 'br-prov', purpose => 'provisioning', uplink => 'boot' },
});
for my $type ("TCH", "BASE", "SCH,TCH", "TCH,SCH") {
    $m = held();
    $r = assign($m, $type);
    is($reg->host_get($m, 'boot_bridge'), 'br-prov', "$type: boot_bridge set from the uplink-boot network");
    is(scalar @{ $r->{notes} }, 1, "$type: one line");
    like($r->{notes}[0], qr/boot_bridge set to br-prov/, "$type: the line says so");
}

# an explicit key wins
$m = held();
$r = assign($m, 'TCH', 'boot_bridge=br-other');
is($reg->host_get($m, 'boot_bridge'), 'br-other', 'explicit --host-key boot_bridge wins');
is_deeply($r->{notes}, [], 'and nothing is said');

# types that run no guests are untouched
for my $type (qw(SCH DRH CNH BLD)) {
    $m = held();
    $r = assign($m, $type);
    ok(!$reg->host_exists($m, 'boot_bridge'), "$type: no key written");
    is_deeply($r->{notes}, [], "$type: no note");
}

# a host that already carries the key keeps it
$m = held();
$reg->host_set($m, 'boot_bridge', 'br-keep');
assign($m, 'TCH');
is($reg->host_get($m, 'boot_bridge'), 'br-keep', 'an existing key is kept');

# two uplink-boot networks: ambiguous, nothing set
$reg->cluster_set('lab', 'network_layout', {
    a => { cidr => '10.99.0.0/24', bridge => 'br-a', purpose => 'provisioning', uplink => 'boot' },
    b => { cidr => '10.98.0.0/24', bridge => 'br-b', purpose => 'provisioning', uplink => 'boot' },
});
$m = held();
$r = assign($m, 'TCH');
ok(!$reg->host_exists($m, 'boot_bridge'), 'two uplink-boot networks: nothing set');
like($r->{notes}[0], qr/2 networks with uplink boot \(a, b\)/, 'and the note names them');

# the CLI prints the line
$reg->cluster_set('lab', 'network_layout', { prov => { cidr => '10.99.0.0/24', bridge => 'br-prov', purpose => 'provisioning', uplink => 'boot' } });
$m = held();
(my $flat = $m) =~ s/://g;
local $ENV{HPS_ONBOARD_PERL_LIB} = "$Bin/../lib/perl";
my $out = qx{perl -I"$Bin/../lib/perl" "$Bin/../bin/hps-onboard" assign $flat --type TCH --profile STARTER --os x86_64:nixos:26.05 2>&1};
like($out, qr/^Assigned \Q$flat\E: state now NETWORK_BOOT\n  Note: boot_bridge set to br-prov /m, 'hps-onboard assign prints the line');
is($reg->host_get($m, 'boot_bridge'), 'br-prov', 'and the CLI wrote the key');

done_testing;
