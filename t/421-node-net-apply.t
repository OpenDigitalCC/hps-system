#!/usr/bin/env perl
# hps-node net-apply: net-bridge-ensure on a host that is up, for the networks its nets key lists. The
# library on the fake runner, then the command line on the hps-run stand-in, whose exit status for the
# node script is the one in the run's own result (the exit of the script, not the client's 1).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;

$StorageFixture::NOW = time;
my $mac = $StorageFixture::MAC;

package PingCE {
    our @ISA = ('FakeCE');
    sub ping { my ($s) = @_; $s->{pings}++; return $s->{pings} > ($s->{late} // 0) ? 1 : 0 }
}

sub layout {
    return {
        prov => { cidr => '10.100.1.0/24', bridge => 'br-prov', purpose => 'provisioning', uplink => 'boot', vlan => 110, untagged => 'drop' },
        odoo => { cidr => '10.40.0.0/24', vlan => 40, bridge => 'br-odoo', purpose => 'workload' },
    };
}

sub s1 {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce}, no_ce => 1);
    $f->{ce} = ($o{ping} ? PingCE->new(%{ $o{ce} || {} }) : $f->{ce});
    $f->{ce}{late} = $o{late} if defined $o{late};
    my $reg = $f->{reg};
    $reg->host_set($mac, 'nets', $o{nets} // ['prov', 'odoo']) unless $o{no_nets};
    $reg->cluster_set('lab', 'network_layout', $o{layout} // layout());
    my @log;
    my $clock = 1_800_000_000;
    my $tmp = tempdir(CLEANUP => 1);
    my $n = HPS::Node->new(host => 'sch-001', registry => $reg, storage => $f->{mk}->(), runner => $f->{ce},
        logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $clock }, sleep => sub { $clock += $_[0] },
        lock_dir => $tmp, lock_wait => 3);
    return ($n, $f, \@log);
}

# --- done: one call, no arguments, a line per network
{
    my ($n, $f, $log) = s1(ce => { out => { 'net-bridge-ensure' => "network prov: bridge br-prov ready (boot NIC bridge, made by hps-net; tagged vlan 110 on eth0)\nnetwork odoo: bridge br-odoo ready (vlan 40 on eth0)\n" } });
    my $r = $n->net_apply;
    is($r->{result}, 'done', 'exit 0: done');
    is($r->{rc}, 0, 'rc 0');
    my @c = $f->{ce}->calls;
    is(scalar @c, 1, 'one node call');
    is($c[0]{script}, 'net-bridge-ensure', 'net-bridge-ensure');
    is_deeply($c[0]{args}, [], 'with no argument: the node reads its nets and the layout itself');
    is($c[0]{mac}, $mac, 'on the host');
    is(scalar @{ $r->{networks} }, 2, 'a network per name in nets');
    is($r->{networks}[0]{name}, 'prov', 'in the order of nets');
    like($r->{networks}[0]{line}, qr/^bridge br-prov ready .*tagged vlan 110/, "prov's line");
    like($r->{networks}[1]{line}, qr/^bridge br-odoo ready \(vlan 40 on eth0\)/, "odoo's line");
    is_deeply($r->{other}, [], 'no line left over');
    ok((grep { /HPS-EVENT.*kind=node.*state=done.*net-apply by \S+ done/ } @$log), 'one event line records the act');
}

# --- the exit status: 5 held, 3 refused, anything else failed; the node's words are kept
for my $case ([ 5, 'held', 'network prov: untagged DROP REFUSED: provisioning still arrives untagged; eth0 stays in br-prov, nothing changed' ],
              [ 3, 'refused', 'network odoo: refused by the check' ],
              [ 1, 'failed', 'network odoo: not built' ],
              [ 2, 'failed', 'usage' ],
              [ 137, 'failed', 'killed' ]) {
    my ($rc, $want, $line) = @$case;
    my ($n, $f, $log) = s1(ce => { rc => { 'net-bridge-ensure' => $rc }, out => { 'net-bridge-ensure' => "$line\n" }, err => { 'net-bridge-ensure' => "[net-bridge-ensure] why\n" } });
    my $r = $n->net_apply;
    is($r->{result}, $want, "exit $rc: $want");
    is($r->{rc}, $rc, "exit $rc: the script's status is kept");
    is($r->{stderr}, "[net-bridge-ensure] why\n", "exit $rc: the node's stderr is kept");
    ok((grep { /HPS-ALERT.*kind=node.*net-apply by \S+ exit $rc/ } @$log), "exit $rc: an alert line, with the status");
}
{
    my ($n) = s1(ce => { rc => { 'net-bridge-ensure' => 5 }, out => { 'net-bridge-ensure' => "network prov: untagged DROP REFUSED: why; eth0 stays in br-prov, nothing changed\nnetwork odoo: bridge br-odoo ready\n" } });
    my $r = $n->net_apply;
    like($r->{networks}[0]{line}, qr/^untagged DROP REFUSED: why/, 'held: the refused drop is on the network it names');
    like($r->{networks}[1]{line}, qr/^bridge br-odoo ready/, 'held: the rest is applied and shown');
}

# --- a line that names no listed network is shown, not lost; a listed network with no line is said
{
    my ($n) = s1(nets => ['odoo'], ce => { out => { 'net-bridge-ensure' => "network odoo: bridge br-odoo ready\nnetwork tagged port removed: eth0.110 is out of br-prov and deleted\nnetwork ghost: x\n" } });
    my $r = $n->net_apply;
    is_deeply($r->{other}, [ 'network tagged port removed: eth0.110 is out of br-prov and deleted', 'network ghost: x' ], 'lines of other networks are kept apart');
    my ($n2) = s1(nets => ['odoo'], ce => { out => { 'net-bridge-ensure' => "" } });
    ok(!defined $n2->net_apply->{networks}[0]{line}, 'a network the node said nothing about has no line');
}

# --- refused here: a name the layout does not hold; nothing is called
{
    my ($n, $f, $log) = s1(nets => [ 'odoo', 'nonet' ]);
    my $r = $n->net_apply;
    is($r->{result}, 'refused', 'a name the layout does not hold: refused');
    like($r->{networks}[1]{refused}, qr/network 'nonet' is not in the cluster's network_layout/, 'names it');
    is(scalar($f->{ce}->calls), 0, 'no node call');
    ok(!defined $r->{rc}, 'no status: nothing ran');
}
{
    my ($n, $f) = s1(layout => {}, nets => ['odoo']);
    is($n->net_apply->{result}, 'refused', 'no layout at all: refused');
    is(scalar($f->{ce}->calls), 0, 'no node call');
}

# --- no nets: the node is asked, and says there is nothing
{
    my ($n, $f) = s1(no_nets => 1, ce => { out => { 'net-bridge-ensure' => "" } });
    my $r = $n->net_apply;
    is($r->{result}, 'done', 'no nets key: done');
    is_deeply($r->{networks}, [], 'no network');
    is(scalar($f->{ce}->calls), 1, 'the node was asked');
}

# --- a dry run calls nothing, locks nothing, logs no event
{
    my ($n, $f, $log) = s1();
    my $r = $n->net_apply(dry_run => 1);
    is($r->{result}, 'dry-run', 'dry-run');
    is(scalar($f->{ce}->calls), 0, 'no node call');
    is($r->{networks}[0]{bridge}, 'br-prov', 'the layout facts are shown');
    is($r->{networks}[0]{untagged}, 'drop', 'including the untagged setting');
    ok(!grep({ /HPS-EVENT|HPS-ALERT/ } @$log), 'no event line');
}

# --- the agent is pinged first when wait is given
{
    my ($n, $f) = s1(ping => 1, late => 1);
    $n->net_apply(wait => 30);
    ok($f->{ce}{pings} >= 2, 'the agent was pinged until it answered');
    is(scalar($f->{ce}->calls), 1, 'then called');
    my ($n2, $f2) = s1(ping => 1);
    $n2->net_apply;
    ok(!$f2->{ce}{pings}, 'no ping without wait');
}

# --- one net-up or net-apply per host
{
    my ($n, $f) = s1();
    my $held = $n->_net_lock($mac);
    ok($held, 'the lock is taken');
    my $e = eval { $n->net_apply; 1 } ? undef : $@;
    ok($e && $e->kind eq 'failed', 'a second one fails');
    like($e ? $e->message : '', qr/another net-up or net-apply for this host is still running/, 'says why');
    is(scalar($f->{ce}->calls), 0, 'and calls nothing');
}

# --- a node that does not have the script
{
    my ($n) = s1(ce => { rc => { 'net-bridge-ensure' => 1 }, out => { 'net-bridge-ensure' => '' }, err => { 'net-bridge-ensure' => "script not permitted: net-bridge-ensure not in scripts.conf\n" } });
    my $r = $n->net_apply;
    is($r->{result}, 'failed', 'a script the agent does not allow: failed');
    ok($r->{absent}, 'and said so');
}

# --- a secret in the node's text is not passed on
{
    my ($n) = s1(nets => ['odoo'], ce => { out => { 'net-bridge-ensure' => "network odoo: bridge br-odoo ready\npassword=hunter2\n" } });
    my $r = $n->net_apply;
    ok(!grep({ /hunter2/ } @{ $r->{lines} }, @{ $r->{other} }), 'a line that carries a secret is redacted');
}

# --- the command line
{
    my $tmp = tempdir(CLEANUP => 1);
    my $c = StorageFixture::setup();
    $c->{reg}->host_set($mac, 'nets', ['prov', 'odoo']);
    $c->{reg}->cluster_set('lab', 'network_layout', layout());
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}       = $c->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}   = "$c->{base}/system.db";
    local $ENV{HPS_RUN_CMD}           = "$tmp/hps-run";
    local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
    local $ENV{HPS_NODE_NO_SYSLOG}    = 1;
    local $ENV{HPS_NODE_LOCK_WAIT}    = 1;
    local $ENV{SHIM_DIR}              = $tmp;
    local $ENV{SUDO_USER}             = 'tester';
    my $cli = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @_);
        my $out = qx(@cmd 2>$tmp/stderr);
        my $rc = $? >> 8;
        open(my $e, '<', "$tmp/stderr") or die;
        local $/;
        my $err = <$e>;
        return ($rc, $out, $err);
    };
    my $ncalls = sub { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; scalar @l } : 0 };

    my ($rc, $out, $err) = $cli->('net-apply');
    is($rc, 2, 'no host: usage');
    ($rc) = $cli->('net-apply', 'sch-001', 'extra');
    is($rc, 2, 'two hosts: usage');
    ($rc) = $cli->('net-apply', 'sch-001', '--wait', '901');
    is($rc, 2, '--wait over 900: usage');
    ($rc) = $cli->('net-apply', 'sch-001', '--bogus');
    is($rc, 2, 'an unknown option: usage');
    ($rc) = $cli->('net-apply', 'no-such-host');
    is($rc, 4, 'an unknown host: not found (4)');
    is($ncalls->(), 0, 'usage and not found call nothing');

    ($rc, $out, $err) = $cli->('net-apply', 'sch-001', '--dry-run');
    is($rc, 0, 'dry run: 0');
    like($out, qr/^prov: would be built by net-bridge-ensure \(bridge br-prov, vlan 110, uplink boot, untagged drop\)$/m, 'dry run: the network and what the layout says');
    like($out, qr/^sch-001: dry run: net-bridge-ensure would be run, 2 network\(s\) listed in nets; nothing is called$/m, 'dry run: the last line');
    is($ncalls->(), 0, 'dry run: nothing called');

    ($rc, $out, $err) = $cli->('net-apply', $mac);
    is($rc, 0, 'done: exit 0') or diag $err;
    is($ncalls->(), 1, 'one node call');
    like($out, qr/^\Q$mac\E: net-apply done \(exit 0\), 2 network\(s\)$/m, 'last line (the host as it was named)');
    like($out, qr/^prov: no line from the node$/m, 'a network the node did not report is said, not hidden');
    like($out, qr/^node: node says hi$/m, 'the node text is shown');
    open(my $h, '<', "$tmp/args") or die;
    my $line = <$h>;
    close $h;
    like($line, qr/--json \Q$mac\E net-bridge-ensure\s*$/, 'the call is run with --json, so the script status comes from the result, with no argument');

    ($rc, $out, $err) = $cli->('net-apply', 'sch-001', '--json');
    is($rc, 0, '--json done: 0');
    my $j = decode_json($out);
    is($j->{result}, 'done', 'json result');
    is($j->{rc}, 0, 'json rc');
    ok($j->{ok}, 'json ok');
    is($j->{networks}[0]{name}, 'prov', 'json networks');

    for my $case ([ 5, 'held', 5 ], [ 3, 'refused', 3 ], [ 1, 'failed', 1 ], [ 2, 'failed', 1 ]) {
        my ($node_rc, $word, $want) = @$case;
        local $ENV{FAKE_NODE_EXIT_net_bridge_ensure} = $node_rc;
        ($rc, $out, $err) = $cli->('net-apply', 'sch-001');
        is($rc, $want, "node exit $node_rc: the verb exits $want") or diag $err;
        like($out, qr/^sch-001: net-apply \Q$word\E \(exit $node_rc\), 2 network\(s\)$/m, "node exit $node_rc: last line says $word");
        ($rc, $out, $err) = $cli->('net-apply', 'sch-001', '--json');
        is($rc, $want, "node exit $node_rc: --json exits $want");
        $j = decode_json($out);
        is($j->{result}, $word, "node exit $node_rc: json result");
        ok(!$j->{ok}, "node exit $node_rc: json is not ok");
    }
    {
        local $ENV{FAKE_NODE_EXIT_net_bridge_ensure} = 5;
        ($rc, $out, $err) = $cli->('net-apply', 'sch-001');
        like($err, qr/held: the untagged drop of the provisioning port was refused; the host is as it was/, 'held: says so on stderr');
    }
    {
        # the client itself failing (no agent) is a failure, never a pass
        local $ENV{FAKE_RUN_RC} = 3;
        ($rc, $out, $err) = $cli->('net-apply', 'sch-001');
        is($rc, 1, 'no answer from the dispatcher: failed (1)');
        like($out, qr/net-apply failed \(exit 1\)/, 'and says failed');
    }

    $c->{reg}->host_set($mac, 'nets', [ 'prov', 'nonet' ]);
    my $before = $ncalls->();
    ($rc, $out, $err) = $cli->('net-apply', 'sch-001');
    is($rc, 3, 'a name the layout does not hold: refused (3)');
    like($out, qr/^nonet: refused: network 'nonet' is not in the cluster's network_layout$/m, 'names it');
    is($ncalls->(), $before, 'nothing called');
}

done_testing;
