#!/usr/bin/env perl
# The network_layout that `ips-seed --new-cluster` writes (scripts/cluster-bootstrap.sh --prov-network: one network, prov, the
# provisioning network on the boot bridge br-prov) and the repair of a cluster seeded before it, `hps-cluster-config apply -`
# through `hps-bootstrap ips-op HOST --input hps-cluster-config-apply`. The layout is checked by the product's validator, a
# `boot: network` workload on prov validates against it, a host takes the net, and the apply of the layout works on a cluster whose
# layout is unset and refuses what is not in the catalogue (a secret-named key included).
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
use HPS::ClusterConfig;
use HPS::Workload;

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
local $ENV{HPS_CLUSTER_CONFIG_NO_SYSLOG} = 1;
my $reg = HPS::Registry->new;
make_path("$base/clusters/bsltest/cluster.db", "$base/clusters/bsltest/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'bsltest');
my $mac = '52:54:00:00:00:07';
$reg->host_set($mac, 'STATE', 'INSTALLED');

sub run_cli {
    my ($stdin, @cmd) = @_;
    my $in = "$base/stdin.txt";
    open(my $fh, '>', $in) or die $!;
    print {$fh} $stdin // '';
    close $fh;
    my $line = join ' ', map { quotemeta } $^X, "-I$Bin/../lib/perl", @cmd;
    my $out = qx($line < $in 2>$base/stderr.txt);
    my $rc = $? >> 8;
    open($fh, '<', "$base/stderr.txt") or die $!;
    my $err = do { local $/; <$fh> };
    close $fh;
    return ($rc, $out, $err);
}
my $cc = "$Bin/../bin/hps-cluster-config";

# the layout the seed writes for a cluster network 10.77.0.0/24
my $text = '{"prov":{"bridge":"br-prov","cidr":"10.77.0.0/24","purpose":"provisioning","uplink":"boot"}}';
is(scalar HPS::ClusterConfig::validate_layout($text), undef, 'the seed\'s layout passes the validator of hps-cluster-config set network_layout');
my $layout = decode_json($text);

# a cluster whose layout is unset: a workload on prov is refused, the way the lab met it
my $def = {
    name => 'g1', project => 'lab',
    vms => [ { name => 'g1-node', memory_mib => 2048, vcpus => 2, boot => 'network', nets => ['prov'], compute_host => 'bsl-001' } ],
};
my $e = eval { HPS::Workload::validate($def, layout => {}); 1 } ? undef : $@;
like(ref $e ? $e->message : '', qr/net 'prov' is not in the cluster's network_layout/, 'with no layout the define is refused');
my $ok = eval { HPS::Workload::validate($def, layout => $layout) };
ok($ok, 'with the seed\'s layout a diskless boot: network VM on prov validates') or diag($@ && ref $@ ? $@->message : $@);
is($ok->{vms}[0]{nets}[0], 'prov', '... on the net prov') if $ok;

# the repair of a cluster seeded before: hps-cluster-config apply - with the layout line (what ips-op --input hps-cluster-config-apply runs)
my ($rc, $out, $err) = run_cli("network_layout = $text\n", $cc, 'apply', '-', '--dry-run');
is($rc, 0, 'apply --dry-run of the layout: exit 0') or diag($err);
ok(!$reg->cluster_exists('bsltest', 'network_layout'), '... and writes nothing');
($rc, $out, $err) = run_cli("network_layout = $text\n", $cc, 'apply', '-');
is($rc, 0, 'apply of the layout line: exit 0') or diag($err);
is_deeply($reg->cluster_get_json('bsltest', 'network_layout'), $layout, 'the layout is stored');
($rc, $out, $err) = run_cli('', $cc, 'show');
like($out, qr/^\s*network_layout\s+\{.*"prov".*\}$/m, 'show prints it (and no longer "(unset)")');
($rc, $out, $err) = run_cli("network_layout = $text\n", $cc, 'apply', '-');
is($rc, 0, 'a second apply is exit 0');
like($out, qr/Changed: none/, '... and changes nothing');

# the input carries no secret: a key named like one is not part of the format, and nothing outside the catalogue is written
for my $k (qw(sysadmin_key bmc_password ctrl_exec_token pairing_secret)) {
    ($rc, $out, $err) = run_cli("$k = hunter2-marker\n", $cc, 'apply', '-');
    is($rc, 3, "apply of $k is refused (exit 3)");
    unlike($out . $err, qr/hunter2-marker/, "... and the value is not echoed ($k)");
}
my @secretish = grep { HPS::ClusterConfig::secret_name_re() && $_->{key} =~ HPS::ClusterConfig::secret_name_re() } HPS::ClusterConfig::questions();
is_deeply([ map { $_->{key} } @secretish ], [], 'no key of the catalogue is named like a secret');

# a host of the cluster takes the net, as the create does for a workload (docs/WORKLOADS.md: the missing net is attached)
my $ob = HPS::Onboard->new(registry => $reg);
is_deeply($ob->attach_nets($mac, ['prov'])->{nets}, ['prov'], 'a host takes the net prov');
is_deeply($reg->host_get_json($mac, 'nets'), ['prov'], '... as its host key nets');
is($ob->nets($mac)->[0]{bridge}, 'br-prov', '... on the bridge br-prov, the boot bridge of a host');
is($ob->nets($mac)->[0]{uplink}, 'boot', '... with uplink boot');

done_testing;
