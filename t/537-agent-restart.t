#!/usr/bin/env perl
# hps-node agent-restart <host>: the node script agent-restart through the runner. The first call schedules the restart and
# says which agent runs (pid, version) and what is installed; the verb then asks "status" until the agent answers as another
# process, and reports the old and the new version. Library on the fake runner; CLI on the hps-run stand-in.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Node;

sub node {
    my (%o) = @_;
    my $f = StorageFixture::setup(ce => $o{ce});
    my @ev;
    my $now = 1_800_000_000;
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $f->{ce},
        logger => sub { push @ev, "$_[0] $_[1]" }, now => sub { $now }, sleep => sub { $now += $_[0] });
    return ($n, $f, \@ev);
}
sub calls { my ($f) = @_; return [ map { join ' ', $_->{script}, @{ $_->{args} } } $f->{ce}->calls ] }
sub line { my ($pid, $run, $inst) = @_; return "AGENT pid=$pid running=$run installed=$inst\n" }

# the agent restarts: the second status answers from a new process
{
    local $ENV{ENVEXEC_CALLER_NAME} = 'alice';
    my ($n, $f, $ev) = node(ce => { out => { 'agent-restart' => [
        line(100, '0.14.7', '0.14.8') . "restart scheduled\n", line(100, '0.14.7', '0.14.8'), line(231, '0.14.8', '0.14.8') ] } });
    my $r = $n->agent_restart;
    ok($r->{ok}, 'restarted');
    is($r->{old}, '0.14.7', 'the version that ran');
    is($r->{new}, '0.14.8', 'the version that runs now');
    is($r->{pid_old}, 100, 'the old pid'); is($r->{pid_new}, 231, 'the new pid');
    is_deeply(calls($f), ['agent-restart', 'agent-restart status', 'agent-restart status'], 'one restart call, then status until the pid changes');
    my @e = grep { /HPS-EVENT/ } @$ev;
    is(scalar(@e), 1, 'one event line');
    like($e[0], qr/state=done .*by alice.*0\.14\.7 to 0\.14\.8/, 'it names the user and the versions');
}

# the agent never answers from a new process
{
    my ($n, $f, $ev) = node(ce => { out => { 'agent-restart' => [ line(100, '0.14.7', '0.14.8') . "restart scheduled\n", (line(100, '0.14.7', '0.14.8')) x 100 ] } });
    my $r = $n->agent_restart(within => 10);
    ok(!$r->{ok}, 'not ok');
    like($r->{reason}, qr/did not answer from a new process within 10s \(it was pid 100, version 0\.14\.7\)/, 'the reason says what was waited for');
    ok($r->{rc}, 'a failing rc');
    my @e = grep { /HPS-ALERT/ } @$ev;
    like($e[0], qr/pri=warning .*state=failed/, 'a warning event');
}

# a status call that fails is tried again
{
    my ($n, $f) = node(ce => { rc => { 'agent-restart' => [ 0, 1, 0 ] }, out => { 'agent-restart' => [
        line(100, '0.14.7', '0.14.8') . "restart scheduled\n", "", line(5, '0.14.8', '0.14.8') ] } });
    my $r = $n->agent_restart;
    ok($r->{ok}, 'a failed status call while the agent is down is tried again');
}

# the node call fails, the action is absent, the node says nothing usable
{
    my ($n) = node(ce => { rc => { 'agent-restart' => 1 }, err => { 'agent-restart' => "agent-restart: systemd-run could not schedule the restart\n" } });
    my $r = $n->agent_restart;
    ok(!$r->{ok}, 'a node failure is not ok');
    like($r->{reason}, qr/the node call exited 1/, 'with the exit');
    ($n) = node(ce => { rc => { 'agent-restart' => 1 }, out => { 'agent-restart' => '' }, err => { 'agent-restart' => "script not permitted\n" } });
    $r = $n->agent_restart;
    like($r->{reason}, qr/no agent-restart action/, 'an older bundle: no such action');
    ($n) = node(ce => { out => { 'agent-restart' => "garbage\n" } });
    $r = $n->agent_restart;
    like($r->{reason}, qr/did not say what its agent runs/, 'no AGENT line: no claim');
}

# the program, on the hps-run stand-in
{
    my $dir = tempdir(CLEANUP => 1);
    my $f = StorageFixture::setup();
    my $shim = "$dir/hps-run.sh";
    open(my $sh, '>', $shim) or die;
    print {$sh} <<'SH';
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
n=$(wc -l < "$STUB_LOG")
if [[ $n -eq 1 ]]; then
  echo '{"results":[{"exit":0,"stdout":"AGENT pid=10 running=0.14.7 installed=0.14.8\nrestart scheduled\n","stderr":""}]}'
else
  echo '{"results":[{"exit":0,"stdout":"AGENT pid=44 running=0.14.8 installed=0.14.8\n","stderr":""}]}'
fi
SH
    close $sh;
    chmod 0755, $shim;
    local $ENV{HPS_RUN_CMD} = $shim;
    local $ENV{STUB_LOG} = "$dir/log";
    local $ENV{HPS_CONFIG_BASE} = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    my $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-node agent-restart sch-001 2>$dir/err`;
    is($? >> 8, 0, 'the verb exits 0');
    like($out, qr/^AGENT-RESTART ok sch-001 old=0\.14\.7 new=0\.14\.8 installed=0\.14\.8$/m, 'it prints the old and the new version');
    open(my $lf, '<', "$dir/log") or die;
    my @l = <$lf>;
    like($l[0], qr/^--json \S+ agent-restart$/, 'the first call has no argument');
    like($l[1], qr/^--json \S+ agent-restart status$/, 'the second asks for the status');
    $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-node agent-restart 2>&1`;
    is($? >> 8, 2, 'no host: usage');
    $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-node agent-restart sch-001 --within 1 2>&1`;
    is($? >> 8, 2, '--within below 5: usage');
}

done_testing;
