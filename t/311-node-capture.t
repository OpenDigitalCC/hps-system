#!/usr/bin/env perl
# hps-node capture <host> <interface> <seconds> [dhcp|all] [--json]: the node's read-only
# net-capture script through the runner. Library on the fake runner; CLI on the hps-run
# stand-in. The interface, seconds and filter are checked on the IPS as the node script
# checks them (node-manager/nixos-26/scripts/net-capture); nothing is written to the registry.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;
use HPS::Keysafe;
use HPS::Log;

sub node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    my $storage = $f->{mk}->();
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $storage, runner => $f->{ce}, logger => sub { });
    return ($n, $f);
}
sub calls { my ($f) = @_; return [ map { join ' ', $_->{script}, @{ $_->{args} } } $f->{ce}->calls ] }
sub kind_of { my ($c) = @_; eval { $c->(); 1 } and return 'no error'; return ref $@ ? $@->kind : "plain: $@" }

# the node script's own limits, read from it
open(my $fh, '<', "$Bin/../node-manager/nixos-26/scripts/net-capture") or die;
my $script = do { local $/; <$fh> };
close $fh;
like($script, qr/\^\[A-Za-z0-9\]\[A-Za-z0-9\._-\]\{0,14\}\$/, 'the node script takes interface names of 1 to 15 characters');
like($script, qr/secs >= 1 && secs <= 120/, 'and 1 to 120 seconds');
like($script, qr/dhcp \| all/, 'and the filters dhcp and all');
like($script, qr/-c 200/, 'and prints at most 200 lines');
like($script, qr/Writes no file and changes nothing/, 'and is read-only');

# --- the call: one net-capture call, the arguments as given
{
    my ($n, $f) = node();
    my $r = $n->capture(interface => 'tap-ag1-ips', seconds => 120, filter => 'all');
    is($r->{rc}, 0, 'capture: 0');
    is_deeply(calls($f), ['net-capture tap-ag1-ips 120 all'], 'one call: net-capture <interface> <seconds> <filter>');
    ok(!$r->{absent}, 'a node that answers is not absent');
    is($r->{interface}, 'tap-ag1-ips', 'the interface is returned');
}
{
    my ($n, $f) = node();
    $n->capture(interface => 'br-prov', seconds => 5);
    is_deeply(calls($f), ['net-capture br-prov 5 dhcp'], 'the filter defaults to dhcp, as the node script does');
    $n->capture(interface => 'a', seconds => 1);
    $n->capture(interface => 'x' x 15, seconds => 120, filter => 'all');
    $n->capture(interface => 'br.0_a-b', seconds => 60);
    is(scalar(@{ calls($f) }), 4, 'the node script\'s allowed names, 1 and 120 seconds pass');
}

# --- what the node would refuse never leaves the IPS
for my $bad ('', '-i', '.x', '_x', 'a b', 'a;b', 'a/b', '../x', 'a`b`', 'a$b', "a\nb", 'a|b', 'x' x 16, 'é') {
    my ($n, $f) = node();
    is(kind_of(sub { $n->capture(interface => $bad, seconds => 5) }), 'usage', "interface '" . ($bad =~ s/\n/\\n/gr) . "' is refused as usage");
    is(scalar(@{ calls($f) }), 0, '... and no node call is made');
}
for my $bad (0, 121, 1000, -1, 'x', '1.5', '', '5 ', '0x10', '0005x') {
    my ($n, $f) = node();
    is(kind_of(sub { $n->capture(interface => 'br-prov', seconds => $bad) }), 'usage', "seconds '$bad' is refused as usage");
    is(scalar(@{ calls($f) }), 0, '... and no node call is made');
}
for my $bad ('tcp', 'ALL', '', 'all ', 'dhcp;all') {
    my ($n, $f) = node();
    is(kind_of(sub { $n->capture(interface => 'br-prov', seconds => 5, filter => $bad) }), 'usage', "filter '$bad' is refused as usage");
    is(scalar(@{ calls($f) }), 0, '... and no node call is made');
}
{
    my ($n) = node();
    is(kind_of(sub { $n->capture(seconds => 5) }), 'usage', 'no interface is usage');
    is(kind_of(sub { $n->capture(interface => 'br-prov') }), 'usage', 'no seconds is usage');
}

# --- redaction: the rule of hps-log, applied on the IPS to every line
{
    my $hex = 'ab' x 32;
    my $raw = join "\n", '12:00:00.1 52:54:00:aa:bb:cc > 52:54:00:dd:ee:ff, ethertype IPv4, 10.9.0.12.4000 > 10.9.0.1.514: UDP',
        "payload key $hex", 'api_key=abc', 'CAPTURE br-prov seconds=5 frames=3';
    my ($n) = node(ce => { out => { 'net-capture' => $raw } });
    my $r = $n->capture(interface => 'br-prov', seconds => 5);
    my @l = split /\n/, $r->{stdout};
    is($l[0] =~ /ethertype IPv4/ ? 1 : 0, 1, 'a header line is kept');
    is_deeply([ @l[1, 2] ], [ '[redacted]', '[redacted]' ], 'a line with a long hex run or a secret name is hidden');
    is($l[3], 'CAPTURE br-prov seconds=5 frames=3', 'the count line is kept');
    is($r->{redacted}, 2, 'the count of hidden lines is returned');
    unlike($r->{stdout}, qr/\Q$hex\E|api_key/, 'no hidden text is in the output');
}

# --- the node script's failure and a missing script
{
    my ($n) = node(ce => { rc => { 'net-capture' => 3 }, err => { 'net-capture' => "[net-capture] eth0 is not a bridge, bridge port or VLAN interface\n" }, out => { 'net-capture' => '' } });
    my $r = $n->capture(interface => 'eth0', seconds => 5);
    is($r->{rc}, 3, 'the node script refusing the interface is rc 3');
    ok(!$r->{absent}, '... and is not "absent"');
}
{
    my ($n) = node(ce => { rc => { 'net-capture' => 1 }, err => { 'net-capture' => "ctrl-exec: script 'net-capture' is not allowed\n" }, out => { 'net-capture' => '' } });
    my $r = $n->capture(interface => 'br-prov', seconds => 5);
    ok($r->{absent}, 'a refused script is "absent": the image has no net-capture');
}

# --- nothing is written
{
    my ($n, $f) = node();
    my $mac = $StorageFixture::MAC;
    my @k0 = sort map { ref $_ ? $_->[0] : $_ } $f->{reg}->host_list($mac);
    $n->capture(interface => 'br-prov', seconds => 5);
    my @k1 = sort map { ref $_ ? $_->[0] : $_ } $f->{reg}->host_list($mac);
    is_deeply(\@k1, \@k0, 'no registry key of the host changed');
}

# --- the CLI, on the hps-run stand-in
{
    my $f   = StorageFixture::setup();
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RUN_CMD}         = "$tmp/hps-run";
    local $ENV{HPS_NODE_NO_SYSLOG}  = 1;
    local $ENV{SHIM_DIR}            = $tmp;
    my $cli = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @_);
        my $out = qx(@cmd 2>$tmp/stderr);
        return ($? >> 8, $out);
    };
    my ($rc, $out) = $cli->('capture');
    is($rc, 2, 'CLI: no host: usage');
    ($rc) = $cli->('capture', 'sch-001');
    is($rc, 2, 'CLI: no interface: usage');
    ($rc) = $cli->('capture', 'sch-001', 'br-prov');
    is($rc, 2, 'CLI: no seconds: usage');
    ($rc) = $cli->('capture', 'sch-001', 'br-prov', '5', 'all', 'extra');
    is($rc, 2, 'CLI: a fifth argument: usage');
    ($rc) = $cli->('capture', 'sch-001', 'br-prov', '121');
    is($rc, 2, 'CLI: 121 seconds: usage');
    ($rc) = $cli->('capture', 'sch-001', '-i', '5');
    is($rc, 2, 'CLI: an interface that looks like an option: usage');
    ($rc) = $cli->('capture', 'sch-001', 'br-prov', '5', 'tcp');
    is($rc, 2, 'CLI: a filter the node would refuse: usage');
    ($rc) = $cli->('capture', 'nosuch', 'br-prov', '5');
    is($rc, 4, 'CLI: unknown host: not found');
    unlink "$tmp/args";
    ($rc, $out) = $cli->('capture', 'sch-001', 'tap-ag1-ips', '30', 'all');
    is($rc, 0, 'CLI: 0');
    is($out, "node says hi\n", 'CLI prints the node output');
    like(slurp("$tmp/args"), qr/net-capture tap-ag1-ips 30 all/, 'CLI made the node call');
    ($rc, $out) = $cli->('capture', 'sch-001', 'br-prov', '5', '--json');
    is($rc, 0, 'CLI --json: 0');
    my $j = decode_json($out);
    is($j->{interface}, 'br-prov', 'CLI --json: interface');
    is($j->{filter}, 'dhcp', 'CLI --json: the default filter');
    is($j->{seconds}, 5, 'CLI --json: seconds');
    is_deeply($j->{lines}, ['node says hi'], 'CLI --json: lines');
    local $ENV{FAKE_NODE_EXIT} = 3;
    ($rc) = $cli->('capture', 'sch-001', 'eth0', '5');
    is($rc, 3, 'CLI: the node script refusing the interface is exit 3');
    local $ENV{FAKE_RUN_RC} = 1;
    ($rc) = $cli->('capture', 'sch-001', 'br-prov', '5');
    is($rc, 1, 'CLI: a host that does not answer is exit 1');
}

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

done_testing;
