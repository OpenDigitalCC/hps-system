#!/usr/bin/env perl
# hps-node bundle-refresh <host> [--wait SECONDS] [--json]: the node action bundle-refresh (no arguments)
# through the runner. Library on the fake runner; CLI on the hps-run stand-in. Nothing is written to the
# registry; one event line names the acting user.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;
use HPS::Event;

my $mac = $StorageFixture::MAC;

# A fake runner whose agent answers pings only after a few tries (as in t/199-net-up.t).
{
    package PingCE;
    our @ISA = ('FakeCE');
    sub ping { my ($s) = @_; $s->{pings}++; return $s->{pings} > ($s->{late} // 0) ? 1 : 0 }
}

sub node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    if ($o{late}) { $f->{ce} = PingCE->new(%{ $o{ce} || {} }); $f->{ce}{late} = $o{late}; }
    my @ev;
    my $now = 1_800_000_000;
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $f->{ce},
        logger => sub { push @ev, "$_[0] $_[1]" }, now => sub { $now }, sleep => sub { $now += $_[0] });
    return ($n, $f, \@ev, \$now);
}
sub calls { my ($f) = @_; return [ map { join ' ', $_->{script}, @{ $_->{args} } } $f->{ce}->calls ] }

# --- success: one call, no arguments; the output is kept
{
    local $ENV{ENVEXEC_CALLER_NAME} = 'alice';
    my ($n, $f, $ev) = node();
    my $r = $n->bundle_refresh;
    is($r->{rc}, 0, 'bundle_refresh: 0');
    is_deeply(calls($f), ['bundle-refresh status', 'bundle-refresh'], 'the bundle id is read first, then one call: bundle-refresh with no arguments');
    is($r->{stdout}, "out of bundle-refresh\n", 'the node output is kept');
    ok(!$r->{absent}, 'not absent');
    is($r->{reason}, '', 'no reason on success');
    my @e = grep { /HPS-(?:EVENT|ALERT)/ } @$ev;
    is(scalar(@e), 1, 'one event line for the act');
    like($e[0], qr/HPS-EVENT pri=notice kind=node subject=sch-001 state=done .*by alice/, 'it names the acting user');
    unlike($e[0], qr/refused|failed|denied|error/i, 'the success line has none of the severity words');
    ok(!HPS::Log::is_secret($e[0] =~ s/\A\S+ //r), 'the success line is not withheld by the log viewer');
}

# --- F14: the event line (what hps-log shows for the host) carries the counts of the node's summary
{
    local $ENV{ENVEXEC_CALLER_NAME} = 'alice';
    my ($n, $f, $ev) = node(ce => { err => { 'bundle-refresh' => "HPS-INIT-SUMMARY kept=1 installed=2\nHPS-INIT-PACKAGES kept=libvirt installed=jq,mdadm\n" } });
    $n->bundle_refresh;
    my @e = grep { /HPS-EVENT/ } @$ev;
    like($e[0], qr/state=done .*requested by alice: kept 1, installed 2/, 'the event line carries the counts');
    unlike($e[0], qr/libvirt|mdadm/, 'and not the names');
    ok(!HPS::Log::is_secret($e[0] =~ s/\A\S+ //r), 'it is not withheld by the log viewer');
}

# --- the event line's user falls back as acting_user does
{
    local $ENV{ENVEXEC_CALLER_NAME};
    delete $ENV{ENVEXEC_CALLER_NAME};
    local $ENV{SUDO_USER} = 'bob';
    my ($n, $f, $ev) = node();
    $n->bundle_refresh;
    like(join("\n", @$ev), qr/by bob/, 'without a caller name the chain of acting_user applies');
}

# --- node call nonzero
{
    my ($n, $f, $ev) = node(ce => { rc => { 'bundle-refresh' => 1 }, err => { 'bundle-refresh' => "fetch of bundle: connection timed out\nbootstrap exited 1\n" }, out => { 'bundle-refresh' => "fetching\n" } });
    my $r = $n->bundle_refresh;
    is($r->{rc}, 1, 'a node failure is rc 1');
    ok(!$r->{absent}, '... not absent');
    like($r->{reason}, qr/exited 1: bootstrap exited 1/, '... with the last stderr line as the reason');
    my @e = grep { /HPS-ALERT/ } @$ev;
    like($e[0] // '', qr/pri=warning kind=node subject=sch-001 state=failed /, 'the failure is an alert line, state failed');
    unlike($e[0] // '', qr/timed out|bootstrap/, 'the node text is not in the event line');
}

# --- the real host, 9 December 2026 (tch-003): the node restarts its agent and executor while the call runs, the call is cut with
# "executor closed before responding", and the refresh took effect. The verb ends ok, by a follow-up read of the bundle id, and raises no alert.
{
    my $cut = "executor closed before responding\n";
    # the node's old bundle does not know the word status (usage, 2); the refresh is cut; the agent is down for one read; then the new bundle answers
    my ($n, $f, $ev, $now) = node(ce => {
        rc  => { 'bundle-refresh' => [ 2, 1, 1, 0 ] },
        out => { 'bundle-refresh' => [ '', '', '', "BUNDLE id=acec911428dd2d30\n" ] },
        err => { 'bundle-refresh' => [ "Usage: bundle-refresh\n", $cut, "agent unreachable\n", '' ] } });
    my $t0 = $$now;
    my $r = $n->bundle_refresh;
    is($r->{rc}, 0, 'a call cut by the node\'s own agent restart ends rc 0 when the node runs the bundle');
    ok($r->{cut} && $r->{verified}, '... it says the call was cut and the id verified');
    is($r->{bundle_id}, 'acec911428dd2d30', '... and which bundle the node runs');
    is($r->{reason}, '', '... no reason');
    is_deeply(calls($f), ['bundle-refresh status', 'bundle-refresh', 'bundle-refresh status', 'bundle-refresh status'], 'one id read before, the call, then the id read twice');
    cmp_ok($$now - $t0, '<=', 90, '... within 90 seconds of waiting');
    is(scalar(grep { /HPS-ALERT/ } @$ev), 0, 'no alert line for the expected disconnect');
    my @e = grep { /HPS-EVENT/ } @$ev;
    like($e[0] // '', qr/pri=notice kind=node subject=sch-001 state=done .*cut by the node's agent restart, the node runs bundle acec911428dd2d30/, 'the done line says so');
}
{
    # an old node that never answers the id read: the cut stays a failure, after at most 90 s, with the alert
    my ($n, $f, $ev, $now) = node(ce => {
        rc  => { 'bundle-refresh' => [ 2, 1, (1) x 40 ] },
        err => { 'bundle-refresh' => [ "Usage: bundle-refresh\n", "executor closed before responding\n", ("agent unreachable\n") x 40 ] } });
    my $t0 = $$now;
    my $r = $n->bundle_refresh;
    is($r->{rc}, 1, 'a cut call whose node never reports a bundle id is a failure');
    like($r->{reason}, qr/closed before responding; the node did not report another bundle id within 90s/, '... with the reason');
    cmp_ok($$now - $t0, '>=', 85, 'it waited for the node');
    cmp_ok($$now - $t0, '<=', 95, '... for 90 seconds at most');
    ok(scalar(grep { $_ eq 'bundle-refresh status' } @{ calls($f) }) <= 20, '... in a bounded number of reads');
    is(scalar(grep { /HPS-ALERT pri=warning kind=node subject=sch-001 state=failed/ } @$ev), 1, 'the failure is the alert line');
}
{
    # a node that already told its id, and runs the same one after the cut: the refresh did not take effect
    my ($n, $f, $ev) = node(ce => {
        rc  => { 'bundle-refresh' => [ 0, 1, (0) x 40 ] },
        out => { 'bundle-refresh' => [ "BUNDLE id=1111111111111111\n", '', ("BUNDLE id=1111111111111111\n") x 40 ] },
        err => { 'bundle-refresh' => [ '', "executor closed before responding\n" ] } });
    my $r = $n->bundle_refresh;
    is($r->{rc}, 1, 'the same bundle id after the cut: failed');
    like($r->{reason}, qr/it runs 1111111111111111/, '... naming the id it runs');
}
{
    # the node told its id before, and another one after: ok
    my ($n, $f, $ev) = node(ce => {
        rc  => { 'bundle-refresh' => [ 0, 1, 0 ] },
        out => { 'bundle-refresh' => [ "BUNDLE id=1111111111111111\n", '', "BUNDLE id=2222222222222222\n" ] },
        err => { 'bundle-refresh' => [ '', "executor closed before responding\n" ] } });
    my $r = $n->bundle_refresh;
    is($r->{rc}, 0, 'another bundle id after the cut: ok');
    is($r->{bundle_id_before}, '1111111111111111', '... the id before is kept');
}
{
    # a failure that is not the close is not verified and not waited for
    my ($n, $f, $ev, $now) = node(ce => { rc => { 'bundle-refresh' => [ 2, 1 ] }, err => { 'bundle-refresh' => [ "Usage: x\n", "fetch of bundle: connection timed out\n" ] } });
    my $t0 = $$now;
    my $r = $n->bundle_refresh;
    is($r->{rc}, 1, 'another failure stays a failure');
    is($$now - $t0, 0, '... with no waiting');
    is_deeply(calls($f), ['bundle-refresh status', 'bundle-refresh'], '... and no further read');
    ok(!$r->{cut}, '... not marked cut');
}

# --- the action is absent in the bundle
{
    for my $err ("ctrl-exec: script 'bundle-refresh' is not allowed\n", "script not permitted: not in scripts.conf\n") {
        my ($n) = node(ce => { rc => { 'bundle-refresh' => 1 }, err => { 'bundle-refresh' => $err }, out => { 'bundle-refresh' => '' } });
        my $r = $n->bundle_refresh;
        ok($r->{absent}, "absent: " . ($err =~ s/\n//r));
        like($r->{reason}, qr/no bundle-refresh action/, '... named in the reason');
    }
    my ($n) = node(ce => { rc => { 'bundle-refresh' => 1 }, err => { 'bundle-refresh' => "script not permitted: not in scripts.conf\n" }, out => { 'bundle-refresh' => "partial\n" } });
    ok($n->bundle_refresh->{absent}, 'the agent reply is read in stdout or stderr alike');
}

# --- redaction, by the rule of hps-log, in output, stderr and the reason
{
    my $hex = 'ab' x 32;
    my ($n) = node(ce => { rc => { 'bundle-refresh' => 1 }, out => { 'bundle-refresh' => "fetching bundle\nsysadmin key $hex added\nplain line" },
        err => { 'bundle-refresh' => "init: password=hunter2\n" } });
    my $r = $n->bundle_refresh;
    is($r->{stdout}, "fetching bundle\n[redacted]\nplain line", 'a line with a withheld word or digits is [redacted]');
    is($r->{stderr}, "[redacted]\n", 'stderr passes the same rule');
    unlike($r->{reason}, qr/password/, 'and so does the reason');
    is($r->{redacted}, 2, 'the count');
}

# --- --wait pings first
{
    my ($n, $f) = node(late => 2);
    $n->bundle_refresh(wait => 60);
    is($f->{ce}{pings}, 3, 'the agent is pinged until it answers');
    is_deeply(calls($f), ['bundle-refresh status', 'bundle-refresh'], '... then the id read and the call');
}
{
    my ($n, $f) = node(late => 2);
    $n->bundle_refresh;
    is($f->{ce}{pings} // 0, 0, 'no ping without --wait');
}

# --- no TYPE restriction: a compute host takes it too
{
    my ($n, $f) = node();
    $f->{reg}->host_set($mac, 'TYPE', 'TCH');
    is($n->bundle_refresh->{rc}, 0, 'TYPE TCH: called');
    $f->{reg}->host_set($mac, 'TYPE', 'CNH');
    is($n->bundle_refresh->{rc}, 0, 'TYPE CNH: called');
}

# --- nothing is written
{
    my ($n, $f) = node();
    my @k0 = sort map { ref $_ ? $_->[0] : $_ } $f->{reg}->host_list($mac);
    $n->bundle_refresh;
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
    my ($rc, $out);
    ($rc) = $cli->('bundle-refresh');
    is($rc, 2, 'CLI: no host: usage');
    ($rc) = $cli->('bundle-refresh', 'sch-001', 'extra');
    is($rc, 2, 'CLI: two arguments: usage');
    ($rc) = $cli->('bundle-refresh', 'sch-001', '--wait', '901');
    is($rc, 2, 'CLI: --wait 901: usage');
    ($rc) = $cli->('bundle-refresh', 'sch-001', '--wait', '-1');
    is($rc, 2, 'CLI: negative --wait: usage');
    ($rc) = $cli->('bundle-refresh', 'sch-001', '--bogus');
    is($rc, 2, 'CLI: unknown option: usage');
    ($rc) = $cli->('bundle-refresh', 'nosuch');
    is($rc, 4, 'CLI: unknown host: not found');
    ($rc) = $cli->('nosuchverb', 'sch-001');
    is($rc, 2, 'CLI: an unknown operation is still usage');
    ($rc) = $cli->();
    is($rc, 2, 'CLI: no operation is usage');
    like(slurp("$tmp/stderr"), qr/hps-node bundle-refresh <host> \[--wait SECONDS\] \[--json\]/, 'the usage text lists the verb');

    unlink "$tmp/args";
    ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
    is($rc, 0, 'CLI: 0');
    is($out, "node says hi\nBUNDLE-REFRESH ok sch-001\n", 'CLI prints the node output, then the ok line');
    like(slurp("$tmp/args"), qr/--json \S+ bundle-refresh\s*$/m, 'CLI made the node call with no arguments');
    ($rc, $out) = $cli->('bundle-refresh', $mac, '--wait', '5');
    is($rc, 0, 'CLI: by MAC, with --wait: 0');
    like(slurp("$tmp/args"), qr/--ping \Q$mac\E/, '--wait pinged the agent first');

    ($rc, $out) = $cli->('bundle-refresh', 'sch-001', '--json');
    is($rc, 0, 'CLI --json: 0');
    my $j = decode_json($out);
    is($j->{host}, 'sch-001', 'CLI --json: host');
    ok($j->{ok}, 'CLI --json: ok');
    is($j->{rc}, 0, 'CLI --json: rc');
    is_deeply($j->{lines}, ['node says hi'], 'CLI --json: lines');
    is($j->{reason}, '', 'CLI --json: no reason');

    {
        # the lab, 4 December 2026: the summary of the refresh is in the answer, not only in the node's log
        local $ENV{FAKE_NODE_STDERR} = "[hps-init] kept libvirt: x\nHPS-INIT-SUMMARY kept=2 installed=1\nHPS-INIT-PACKAGES kept=libvirt,mdadm installed=jq\n";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        like($out, qr/BUNDLE-REFRESH ok sch-001: kept 2, installed 1 \(kept libvirt, mdadm\) \(installed jq\)\n\z/, 'CLI: the ok line carries the summary');
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001', '--json');
        $j = decode_json($out);
        is_deeply($j->{summary}, { kept => 2, installed => 1, kept_names => ['libvirt', 'mdadm'], installed_names => ['jq'] }, 'CLI --json: summary');
        # a names line that looks like a secret is withheld alone; the counts survive
        local $ENV{FAKE_NODE_STDERR} = "HPS-INIT-SUMMARY kept=0 installed=1\nHPS-INIT-PACKAGES kept= installed=jq token=abc\n";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        like($out, qr/BUNDLE-REFRESH ok sch-001: kept 0, installed 1\n\z/, 'CLI: counts remain when the names line is withheld');
    }
    {
        local $ENV{FAKE_NODE_STDERR} = "";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        is($out, "node says hi\nBUNDLE-REFRESH ok sch-001\n", 'CLI: a node with no summary prints the plain ok line');
    }
    {
        my $hex = 'ef' x 32;
        local $ENV{FAKE_BUNDLE_OUT} = "fine line\nkey $hex here\nsecret=1";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        is($out, "fine line\n[redacted]\n[redacted]\nBUNDLE-REFRESH ok sch-001\n", 'CLI text: withheld lines print as [redacted]');
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001', '--json');
        $j = decode_json($out);
        is_deeply($j->{lines}, ['fine line', '[redacted]', '[redacted]'], 'CLI --json: withheld lines are [redacted]');
        is($j->{redacted}, 2, 'CLI --json: the count');
        unlike($out, qr/\Q$hex\E/, 'CLI --json: the digits are not in the output');
    }
    {
        # the lab, 4 December 2026: the node's last line was the "adding the packages failed" of init; its own marked line says why
        local $ENV{FAKE_NODE_EXIT} = 1;
        local $ENV{FAKE_NODE_STDERR} = "[hps-init] pkg_add: x\nerror: file conflict at /nix/store/xx-qemu/bin/qemu-img\n[hps-init] error: adding the packages failed\nHPS-INIT-FAILED packages file conflict at /nix/store/xx-qemu/bin/qemu-img\n";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        like($out, qr/BUNDLE-REFRESH failed sch-001: the node call exited 1: packages file conflict at \/nix\/store\/xx-qemu\/bin\/qemu-img\n\z/, 'CLI: the reason is the marked line of init, not "adding the packages failed"');
        unlike($out, qr/BUNDLE-REFRESH failed.*adding the packages/, 'and not the line init ends with');
    }
    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        is($rc, 1, 'CLI: the node call failing is exit 1');
        like($out, qr/BUNDLE-REFRESH failed sch-001: the node call exited 1: node complains\n\z/, 'CLI: the last line says failed and why');
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001', '--json');
        is($rc, 1, 'CLI --json: 1');
        $j = decode_json($out);
        ok(!$j->{ok}, 'CLI --json: not ok');
        is($j->{rc}, 1, 'CLI --json: the node exit');
    }
    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        local $ENV{FAKE_NODE_STDERR} = "script not permitted: not in scripts.conf";
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        is($rc, 1, 'CLI: an action the bundle lacks is exit 1');
        like($out, qr/BUNDLE-REFRESH failed sch-001: the node bundle has no bundle-refresh action\n\z/, 'CLI: and says so');
    }
    {
        local $ENV{FAKE_RUN_RC} = 1;
        ($rc, $out) = $cli->('bundle-refresh', 'sch-001');
        is($rc, 1, 'CLI: a host that does not answer is exit 1');
        like($out, qr/BUNDLE-REFRESH failed sch-001: .*not a run result/, 'CLI: and says so');
    }
}

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }

done_testing;
