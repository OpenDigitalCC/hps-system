#!/usr/bin/env perl
# hps-node net-replug: the node script net-guest-replug on a host that is up, which puts the taps of
# running guests back on their bridge. The library on the fake runner, then the command line on the
# hps-run stand-in, whose exit status for the node script is the one in the run's own result.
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

my $OK = "NIC web vnet0 br-prov replugged off the bridge (was none)\nNIC db vnet1 br-prov ok\nNET-REPLUG sch-001 checked=2 replugged=1 failed=0\n";

sub s1 {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce}, no_ce => 1);
    my @log;
    my $clock = 1_800_000_000;
    my $tmp = tempdir(CLEANUP => 1);
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $f->{ce},
        logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $clock }, sleep => sub { $clock += $_[0] },
        lock_dir => $tmp, lock_wait => 3);
    return ($n, $f, \@log);
}

# --- done: one call, no arguments, one entry per NIC line, the summary read
{
    my ($n, $f, $log) = s1(ce => { out => { 'net-guest-replug' => $OK } });
    my $r = $n->net_replug;
    is($r->{result}, 'done', 'exit 0: done');
    is($r->{rc}, 0, 'rc 0');
    my @c = $f->{ce}->calls;
    is(scalar @c, 1, 'one node call');
    is($c[0]{script}, 'net-guest-replug', 'net-guest-replug');
    is_deeply($c[0]{args}, [], 'with no argument');
    is($c[0]{mac}, $mac, 'on the host');
    is_deeply($r->{nics}[0], { guest => 'web', tap => 'vnet0', bridge => 'br-prov', state => 'replugged', why => 'off the bridge (was none)' }, 'the replugged NIC');
    is($r->{nics}[1]{state}, 'ok', 'the NIC that was fine');
    is_deeply($r->{summary}, { host => 'sch-001', checked => 2, replugged => 1, failed => 0 }, 'the summary line is read');
    ok((grep { /HPS-ALERT.*kind=node.*net-replug by \S+ done, 1 replugged/ } @$log), 'one event line records the act (a warning when something was replugged)');
}
{
    my ($n, $f, $log) = s1(ce => { out => { 'net-guest-replug' => "NET-REPLUG sch-001 checked=0 replugged=0 failed=0\n" } });
    my $r = $n->net_replug;
    is($r->{result}, 'done', 'no guest: done');
    ok((grep { /HPS-EVENT.*kind=node.*state=done.*net-replug by \S+ done, 0 replugged/ } @$log), 'nothing replugged: a notice');
}

# --- a failed NIC: exit 1, the node's words kept
{
    my ($n) = s1(ce => { rc => { 'net-guest-replug' => 1 },
        out => { 'net-guest-replug' => "NIC web vnet0 br-prov failed no such tap device\nNET-REPLUG sch-001 checked=1 replugged=0 failed=1\n" } });
    my $r = $n->net_replug;
    is($r->{result}, 'failed', 'exit 1: failed');
    is($r->{nics}[0]{why}, 'no such tap device', 'the reason is kept');
    is($r->{summary}{failed}, 1, 'summary says one failed');
}

# --- a clean exit with no summary line is not a clean answer
{
    my ($n) = s1(ce => { out => { 'net-guest-replug' => "NIC web vnet0 br-prov ok\n" } });
    my $r = $n->net_replug;
    is($r->{result}, 'failed', 'no NET-REPLUG line: failed');
}

# --- a node that does not have the script
{
    my ($n) = s1(ce => { rc => { 'net-guest-replug' => 1 }, out => { 'net-guest-replug' => '' }, err => { 'net-guest-replug' => "script not permitted: net-guest-replug not in scripts.conf\n" } });
    my $r = $n->net_replug;
    is($r->{result}, 'failed', 'a script the agent does not allow: failed');
    ok($r->{absent}, 'and said so');
}

# --- a dry run calls nothing, locks nothing, logs no event
{
    my ($n, $f, $log) = s1();
    my $r = $n->net_replug(dry_run => 1);
    is($r->{result}, 'dry-run', 'dry-run');
    is(scalar($f->{ce}->calls), 0, 'no node call');
    ok(!grep({ /HPS-EVENT|HPS-ALERT/ } @$log), 'no event line');
}

# --- one net-up, net-apply or net-replug per host
{
    my ($n, $f) = s1();
    my $held = $n->_net_lock($mac);
    my $e = eval { $n->net_replug; 1 } ? undef : $@;
    ok($e && $e->kind eq 'failed', 'a second one fails');
    like($e ? $e->message : '', qr/another net-up, net-apply or net-replug for this host is still running/, 'says why');
    is(scalar($f->{ce}->calls), 0, 'and calls nothing');
    close $held;
}

# --- the command line
{
    my $tmp = tempdir(CLEANUP => 1);
    my $c = StorageFixture::setup();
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

    my ($rc, $out, $err) = $cli->('net-replug');
    is($rc, 2, 'no host: usage');
    ($rc) = $cli->('net-replug', 'sch-001', 'extra');
    is($rc, 2, 'two hosts: usage');
    ($rc) = $cli->('net-replug', 'sch-001', '--wait', '901');
    is($rc, 2, '--wait over 900: usage');
    ($rc) = $cli->('net-replug', 'sch-001', '--bogus');
    is($rc, 2, 'an unknown option: usage');
    ($rc) = $cli->('net-replug', 'no-such-host');
    is($rc, 4, 'an unknown host: not found (4)');
    is($ncalls->(), 0, 'usage and not found call nothing');

    ($rc, $out, $err) = $cli->('net-replug', 'sch-001', '--dry-run');
    is($rc, 0, 'dry run: 0');
    like($out, qr/^sch-001: dry run: net-guest-replug would be run; nothing is called$/m, 'dry run: the line');
    is($ncalls->(), 0, 'dry run: nothing called');

    {
        local $ENV{FAKE_REPLUG_OUT} = $OK;
        ($rc, $out, $err) = $cli->('net-replug', 'sch-001');
        is($rc, 0, 'done: exit 0') or diag $err;
        is($ncalls->(), 1, 'one node call');
        like($out, qr/^NIC web vnet0 br-prov replugged off the bridge \(was none\)$/m, 'the node lines are shown');
        like($out, qr/^NET-REPLUG sch-001 checked=2 replugged=1 failed=0$/m, 'the summary line is shown');
        like($out, qr/^sch-001: net-replug done \(exit 0\)$/m, 'the verb last line');
        open(my $h, '<', "$tmp/args") or die;
        my $line = <$h>;
        close $h;
        like($line, qr/--json \Q$mac\E net-guest-replug\s*$/, 'run with --json, with no argument');

        ($rc, $out, $err) = $cli->('net-replug', 'sch-001', '--json');
        is($rc, 0, '--json done: 0');
        my $j = decode_json($out);
        is($j->{result}, 'done', 'json result');
        ok($j->{ok}, 'json ok');
        is($j->{nics}[0]{guest}, 'web', 'json nics');
        is($j->{summary}{replugged}, 1, 'json summary');
    }
    {
        local $ENV{FAKE_NODE_EXIT_net_guest_replug} = 1;
        local $ENV{FAKE_REPLUG_OUT} = "NIC web vnet0 br-prov failed no such tap device\nNET-REPLUG sch-001 checked=1 replugged=0 failed=1\n";
        ($rc, $out, $err) = $cli->('net-replug', 'sch-001');
        is($rc, 1, 'a failed NIC: exit 1');
        like($out, qr/^sch-001: net-replug failed \(exit 1\)$/m, 'last line says failed');
        ($rc, $out) = $cli->('net-replug', 'sch-001', '--json');
        is($rc, 1, '--json: exit 1');
        ok(!decode_json($out)->{ok}, 'json is not ok');
    }
    {
        # the client itself failing (no agent) is a failure, never a pass
        local $ENV{FAKE_RUN_RC} = 3;
        ($rc, $out, $err) = $cli->('net-replug', 'sch-001');
        is($rc, 1, 'no answer from the dispatcher: failed (1)');
    }
}

done_testing;
