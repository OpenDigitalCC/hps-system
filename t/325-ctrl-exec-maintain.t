#!/usr/bin/env perl
# bin/hps-ctrl-exec-maintain (docs/LOGGING.md "ctrl-exec maintenance"): `once`
# returns the pass's status, `loop` waits first, runs the command, and survives a
# failing pass, and after each pass restarts the supervised agent when a renewed
# certificate is staged. Stubs of ctrl-exec-dispatcher, ctrl-exec-agent and
# supervisorctl on PATH, and after the pass the node step (list-agents, ping, run of
# agent-cert-adopt); the real ones are never run.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);

my $tool = "$Bin/../bin/hps-ctrl-exec-maintain";
my $dir  = tempdir(CLEANUP => 1);
mkdir "$dir/bin" or die "mkdir: $!";

sub spew { my ($f, $t, $mode) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $t; close $fh; chmod $mode, $f if $mode; return }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub lines { return grep { length } split /\n/, slurp($_[0]) }

# The stub logs "<epoch> <args>" per call and fails (exit 1, two failed phases)
# on the calls listed in $dir/fail-calls (space separated call numbers).
spew("$dir/bin/ctrl-exec-dispatcher", <<"STUB", 0755);
#!/bin/sh
# list-agents, ping and run (the staged-certificate step): canned answers, one log of the calls
case "\$1" in
  list-agents)
    echo "\$*" >> "$dir/list-calls"
    [ -f "$dir/list-fail" ] && { echo 'boom'; exit 1; }
    if [ -f "$dir/list.json" ]; then cat "$dir/list.json"; else echo 'No registered agents.'; fi
    exit 0 ;;
  ping)
    echo "\$*" >> "$dir/ping-calls"
    cat "$dir/ping.json"
    exit 0 ;;
  run)
    echo "\$*" >> "$dir/run-calls"
    [ -f "$dir/run-\$3.json" ] && { cat "$dir/run-\$3.json"; exit 1; }
    [ -f "$dir/run-\$3.dead" ] && exit 124
    echo "{\\"ok\\":1,\\"results\\":[{\\"host\\":\\"\$3\\",\\"script\\":\\"\$4\\",\\"exit\\":0,\\"stdout\\":\\"restart scheduled\\",\\"stderr\\":\\"\\"}]}"
    exit 0 ;;
esac
n=1
[ -f "$dir/calls" ] && n=\$(( \$(wc -l < "$dir/calls") + 1 ))
echo "\$(date +%s) \$*" >> "$dir/calls"
for f in \$(cat "$dir/fail-calls" 2>/dev/null); do
  if [ "\$f" = "\$n" ]; then
    echo '{"ok":0,"agents":3,"pinged":1,"failed":["ping","purge"]}'
    exit 1
  fi
done
if [ -f "$dir/maintain.json" ]; then cat "$dir/maintain.json"; exit \$(cat "$dir/maintain.exit" 2>/dev/null || echo 0); fi
echo '{"ok":1,"agents":3,"pinged":3,"failed":[]}'
exit 0
STUB
# ctrl-exec-agent cert-staged: exit 0 when $dir/staged exists, else 1; logs each call.
spew("$dir/bin/ctrl-exec-agent", <<"STUB", 0755);
#!/bin/sh
echo "\$*" >> "$dir/agent-calls"
[ "\$1" = cert-staged ] && [ -f "$dir/staged" ] && exit 0
exit 1
STUB
# supervisorctl: logs its arguments; exits 3 (with output) when $dir/sv-fail exists.
spew("$dir/bin/supervisorctl", <<"STUB", 0755);
#!/bin/sh
echo "\$*" >> "$dir/sv-calls"
if [ -f "$dir/sv-fail" ]; then echo "ERROR: no such process"; exit 3; fi
echo "ctrl-exec-agent: stopped"
exit 0
STUB
spew("$dir/logger", "#!/bin/sh\necho \"\$1 \$2\" >> \"$dir/log\"\n", 0755);

$ENV{PATH} = "$dir/bin:$ENV{PATH}";
$ENV{HPS_CTRL_EXEC_MAINTAIN_LOGGER} = "$dir/logger";
delete $ENV{CTRL_EXEC_DISPATCHER};
delete $ENV{CTRL_EXEC_AGENT};
delete $ENV{HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL};
$ENV{HPS_CONFIG_BASE} = "$dir/cfg";

sub reset_state { unlink "$dir/calls", "$dir/log", "$dir/fail-calls", "$dir/staged", "$dir/sv-fail", "$dir/agent-calls", "$dir/sv-calls", glob("$dir/list*"), "$dir/maintain.json", "$dir/maintain.exit", glob("$dir/ping*"), glob("$dir/run-*") }

sub run_tool {
    my @args = @_;
    my $out = qx{perl "$tool" @args 2>&1};
    return ($? >> 8, $out);
}

#--- once -------------------------------------------------------------------------------------
reset_state();
my ($st, $out) = run_tool('once');
is($st, 0, 'once: exit 0 when the pass is ok');
my @calls = lines("$dir/calls");
is(scalar @calls, 1, 'once: the dispatcher is run once');
like($calls[0], qr/ maintain --json\z/, 'once: it is run as "maintain --json"');
like($out, qr/pass ok \(3\/3 agents pinged\)/, 'once: the ok line');

reset_state();
spew("$dir/fail-calls", "1\n");
($st, $out) = run_tool('once');
is($st, 1, 'once: exit 1 (the command\'s status) when a phase failed');
like($out, qr/pass failed: exit status 1, failed phases: ping, purge/, 'once: the failure line names the status and the phases');
like(slurp("$dir/log"), qr/\Awarning .*HPS-ALERT pri=warning kind=service subject=hps-ctrl-exec-maintain state=failed /, 'once: the failure is a warning event');

#--- once with no dispatcher -----------------------------------------------------------------
{
    local $ENV{CTRL_EXEC_DISPATCHER} = "$dir/no-such-dispatcher";
    reset_state();
    ($st, $out) = run_tool('once');
    is($st, 127, 'once: 127 when the dispatcher cannot be run');
    like($out, qr/exit status 127/, 'once: and the line says so');
}

#--- usage -----------------------------------------------------------------------------------
reset_state();
($st) = run_tool();
is($st, 2, 'no command: usage, exit 2');
($st) = run_tool('purge');
is($st, 2, 'unknown command: exit 2');
($st) = run_tool('once', '--interval', '5');
is($st, 2, 'once takes no --interval');
($st) = run_tool('loop', '--interval', '0');
is($st, 2, 'loop: --interval below 1 is refused');
($st) = run_tool('loop', '--first-delay', '-1');
is($st, 2, 'loop: a negative --first-delay is refused');
is(scalar(lines("$dir/calls")), 0, 'usage errors run nothing');

#--- loop ------------------------------------------------------------------------------------
# Wait 2 s, then three passes 1 s apart; the first pass fails.
reset_state();
spew("$dir/fail-calls", "1\n");
my $t0 = time;
($st, $out) = run_tool('loop', '--first-delay', '2', '--interval', '1', '--max-ticks', '3');
my $t1 = time;
is($st, 0, 'loop: exits 0');
@calls = lines("$dir/calls");
is(scalar @calls, 3, 'loop: a failing first pass does not end it (three passes ran)');
my ($first) = $calls[0] =~ /\A(\d+) /;
cmp_ok($first, '>=', $t0 + 2, 'loop: the first pass comes only after the first delay');
my ($second) = $calls[1] =~ /\A(\d+) /;
cmp_ok($second - $first, '>=', 1, 'loop: passes are an interval apart');
cmp_ok($t1 - $t0, '>=', 4, 'loop: the whole run took delay plus two intervals');
is($out, '', 'loop: prints nothing itself');
my @log = lines("$dir/log");
is(scalar @log, 3, 'loop: one logged line per pass');
like($log[0], qr/state=failed .*exit status 1, failed phases: ping, purge/, 'loop: the failing pass is logged with its phases');
like($log[1], qr/state=ok .*pass ok/, 'loop: the next pass logs ok');

#--- loop with a first delay of 0 and a dispatcher that is missing ---------------------------
{
    local $ENV{CTRL_EXEC_DISPATCHER} = "$dir/no-such-dispatcher";
    reset_state();
    ($st, $out) = run_tool('loop', '--first-delay', '0', '--interval', '1', '--max-ticks', '2');
    is($st, 0, 'loop: a dispatcher that cannot be run does not end it');
    is(scalar(grep { /exit status 127/ } lines("$dir/log")), 2, 'loop: each pass logs the 127');
}

#--- a staged certificate: the supervised agent is restarted after the pass -------------------
reset_state();
($st, $out) = run_tool('once');
is($st, 0, 'staged: none staged, once exits 0');
is(scalar(lines("$dir/agent-calls")), 1, 'staged: cert-staged is asked once');
is(slurp("$dir/agent-calls"), "cert-staged\n", 'staged: it is asked as "cert-staged"');
ok(!-e "$dir/sv-calls", 'staged: none staged, supervisorctl is not run');
is(scalar(grep { /adopted|did not restart/ } lines("$dir/log")), 0, 'staged: none staged, nothing is logged about it');

reset_state();
spew("$dir/staged", "1\n");
($st, $out) = run_tool('once');
is($st, 0, 'staged: once exits 0 after the restart');
is(slurp("$dir/sv-calls"), "-c $dir/cfg/services/supervisord.conf restart ctrl-exec-agent\n", 'staged: the agent is restarted with the cluster supervisord config');
my @adopt = grep { /adopted/ } lines("$dir/log");
is(scalar @adopt, 1, 'staged: one event says a staged certificate was adopted');
like($adopt[0], qr/\Ainfo .*HPS-EVENT pri=info kind=service subject=hps-ctrl-exec-maintain state=done /, 'staged: it is an info service event');
unlike($out, qr/supervisorctl|no such process/, 'staged: supervisorctl output does not reach the tool output');

# The restart comes after the pass.
my @order = grep { /pass ok|adopted/ } lines("$dir/log");
like($order[0], qr/pass ok/, 'staged: the pass is logged first');
like($order[1], qr/adopted/, 'staged: the adoption after it');

# A pass that failed still lets the staged certificate be adopted, and the status stays the pass's.
reset_state();
spew("$dir/fail-calls", "1\n");
spew("$dir/staged", "1\n");
($st, $out) = run_tool('once');
is($st, 1, 'staged: a failed pass keeps its status 1');
ok(-e "$dir/sv-calls", 'staged: a failed pass is still followed by the restart');

# A failed restart is one warning and does not change once's status.
reset_state();
spew("$dir/staged", "1\n");
spew("$dir/sv-fail", "1\n");
($st, $out) = run_tool('once');
is($st, 0, 'staged: a failed restart leaves once at the pass status 0');
my @warn = grep { /did not restart/ } lines("$dir/log");
is(scalar @warn, 1, 'staged: a failed restart is one line');
like($warn[0], qr/\Awarning .*HPS-ALERT pri=warning kind=service subject=hps-ctrl-exec-maintain state=failed .*supervisorctl exit status 3/, 'staged: it is a warning with the exit status');
is(scalar(grep { /adopted/ } lines("$dir/log")), 0, 'staged: no adoption is claimed');

# Commands overridable by environment.
{
    reset_state();
    spew("$dir/staged", "1\n");
    spew("$dir/my-agent", "#!/bin/sh\necho \"\$*\" >> \"$dir/my-agent-calls\"\nexit 0\n", 0755);
    spew("$dir/my-sv", "#!/bin/sh\necho \"\$*\" >> \"$dir/my-sv-calls\"\nexit 0\n", 0755);
    local $ENV{CTRL_EXEC_AGENT} = "$dir/my-agent";
    local $ENV{HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL} = "$dir/my-sv";
    ($st) = run_tool('once');
    is(slurp("$dir/my-agent-calls"), "cert-staged\n", 'env: CTRL_EXEC_AGENT names the agent command');
    like(slurp("$dir/my-sv-calls"), qr/ restart ctrl-exec-agent\n\z/, 'env: HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL names the supervisorctl command');
    ok(!-e "$dir/agent-calls" && !-e "$dir/sv-calls", 'env: the stubs on PATH are not used');
}

# Neither command can be run: nothing is logged, the status is the pass's.
{
    reset_state();
    local $ENV{CTRL_EXEC_AGENT} = "$dir/no-such-agent";
    ($st, $out) = run_tool('once');
    is($st, 0, 'staged: an agent command that cannot be run leaves once at 0');
    is(scalar(grep { /adopted|did not restart/ } lines("$dir/log")), 0, 'staged: and logs nothing about it');
}
{
    reset_state();
    spew("$dir/staged", "1\n");
    local $ENV{HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL} = "$dir/no-such-supervisorctl";
    ($st, $out) = run_tool('once');
    is($st, 0, 'staged: a supervisorctl that cannot be run leaves once at 0');
    like(join("\n", lines("$dir/log")), qr/did not restart.*exit status 127/, 'staged: and is the one warning');
}

# loop: the check follows every pass, and a failed restart does not end it.
reset_state();
spew("$dir/staged", "1\n");
spew("$dir/sv-fail", "1\n");
($st, $out) = run_tool('loop', '--first-delay', '0', '--interval', '1', '--max-ticks', '2');
is($st, 0, 'loop: exits 0 although the restart fails');
is(scalar(lines("$dir/calls")), 2, 'loop: both passes ran');
is(scalar(lines("$dir/agent-calls")), 2, 'loop: cert-staged is asked after each pass');
is(scalar(grep { /did not restart/ } lines("$dir/log")), 2, 'loop: each failed restart is one warning');
is($out, '', 'loop: prints nothing itself');

reset_state();
spew("$dir/staged", "1\n");
($st, $out) = run_tool('loop', '--first-delay', '0', '--interval', '1', '--max-ticks', '2');
is(scalar(lines("$dir/sv-calls")), 2, 'loop: the agent is restarted after each pass that finds a certificate staged');
is(scalar(grep { /adopted/ } lines("$dir/log")), 2, 'loop: one adoption event each');

reset_state();
($st, $out) = run_tool('loop', '--first-delay', '0', '--interval', '1', '--max-ticks', '2');
is(scalar(lines("$dir/agent-calls")), 2, 'loop: nothing staged, the check still runs after each pass');
ok(!-e "$dir/sv-calls", 'loop: nothing staged, no restart');
is(scalar(lines("$dir/log")), 2, 'loop: nothing staged, only the two pass lines are logged');

#--- the other nodes: agents that report a staged certificate are asked to restart their agent --
# list-agents names six agents; ping reports n1, n3, n4 and n5 staged (n2 not, ips is the boot
# server's own, stale-old is expired). n3 has no such action, n4 fails it, n5 does not answer.
sub spew_agents {
    my @a = (
        { hostname => 'ips.lab.example', ip => '127.0.0.1' },
        { hostname => 'n1.lab.example',  ip => '10.0.0.11' },
        { hostname => 'n2.lab.example',  ip => '10.0.0.12' },
        { hostname => 'n3.lab.example',  ip => '10.0.0.13' },
        { hostname => 'n4.lab.example',  ip => '10.0.0.14' },
        { hostname => 'n5.lab.example',  ip => '10.0.0.15' },
        { hostname => 'stale-old',       ip => '10.0.0.99' },
    );
    my $j = join ',', map { qq({"hostname":"$_->{hostname}","ip":"$_->{ip}","port":7443}) } @a;
    spew("$dir/list.json", "[$j]\n");
    my %staged = map { ("$_.lab.example" => 1) } qw(n1 n3 n4 n5);
    my @r = map { sprintf('{"host":"%s","status":"ok","staged":%s}', $_, $staged{$_} ? 'true' : 'false') }
        map { "$_.lab.example" } qw(n1 n2 n3 n4 n5);
    push @r, '{"host":"n6.lab.example","status":"error","error":"connection refused"}';
    spew("$dir/ping.json", '{"ok":1,"results":[' . join(',', @r) . "]}\n");
}

reset_state();
spew_agents();
spew("$dir/run-n3.lab.example.json", '{"ok":1,"results":[{"host":"n3.lab.example","exit":-1,"error":"script not permitted: not in scripts.conf"}]}' . "\n");
spew("$dir/run-n4.lab.example.json", '{"ok":1,"results":[{"host":"n4.lab.example","exit":1,"stdout":"","stderr":"agent-cert-adopt: systemd-run could not schedule the restart\n"}]}' . "\n");
spew("$dir/run-n5.lab.example.dead", "1\n");
($st, $out) = run_tool('once');
is($st, 0, 'nodes: once exits with the pass status 0 although two requests failed');
is(slurp("$dir/list-calls"), "list-agents --json\n", 'nodes: the agents are listed once, as "list-agents --json"');
is(slurp("$dir/ping-calls"), "ping --json n1.lab.example n2.lab.example n3.lab.example n4.lab.example n5.lab.example\n",
    'nodes: one ping of every agent but the boot server\'s own (loopback) and the stale one');
is(join(',', map { (split ' ')[2] } lines("$dir/run-calls")), 'n1.lab.example,n3.lab.example,n4.lab.example,n5.lab.example',
    'nodes: the action is run on the agents that report a staged certificate, and on no other');
is(scalar(grep { /\Arun --json \S+ agent-cert-adopt\z/ } lines("$dir/run-calls")), 4, 'nodes: it is run as "run --json <agent> agent-cert-adopt", no arguments');
my @req = grep { /restart of its agent was requested/ } lines("$dir/log");
is(scalar @req, 1, 'nodes: one event, for the node that scheduled a restart');
like($req[0], qr/\Ainfo .*HPS-EVENT pri=info kind=service subject=hps-ctrl-exec-maintain state=requested .*n1\.lab\.example/, 'nodes: an info service event naming the node');
my @nw = grep { /could not be asked to restart/ } lines("$dir/log");
is(scalar @nw, 2, 'nodes: one warning for each node where the request failed (n4, n5)');
like(join("\n", @nw), qr/n4\.lab\.example .*exit status 1: agent-cert-adopt: systemd-run could not schedule the restart/, 'nodes: the warning gives the action\'s exit status and its error');
like(join("\n", @nw), qr/n5\.lab\.example .*dispatcher exit status 124|n5\.lab\.example .*no answer in time/, 'nodes: and a node that gives no answer is a warning too');
like(join("\n", @nw), qr/\Awarning .*HPS-ALERT pri=warning kind=service subject=hps-ctrl-exec-maintain state=failed /, 'nodes: the warnings are warning events');
is(scalar(grep { /n3\.lab\.example/ } lines("$dir/log")), 0, 'nodes: a node without the action (not in scripts.conf) is skipped without a line');
is(scalar(grep { /n2\.lab\.example|ips\.lab/ } lines("$dir/log")), 0, 'nodes: nothing is logged for a node with nothing staged or for the boot server');
my @order2 = grep { /pass ok|requested|could not be asked/ } lines("$dir/log");
like($order2[0], qr/pass ok/, 'nodes: the pass is logged first');

# no agent has a certificate staged: nothing is asked and nothing logged
reset_state();
spew_agents();
spew("$dir/ping.json", '{"ok":1,"results":[{"host":"n1.lab.example","status":"ok","staged":false}]}' . "\n");
($st, $out) = run_tool('once');
ok(!-e "$dir/run-calls", 'nodes: none staged, the action is not run');
is(scalar(lines("$dir/log")), 1, 'nodes: none staged, only the pass line is logged');

# the boot server's own agent alone: no ping at all
reset_state();
spew("$dir/list.json", '[{"hostname":"ips.lab.example","ip":"127.0.0.1"}]' . "\n");
($st, $out) = run_tool('once');
ok(!-e "$dir/ping-calls" && !-e "$dir/run-calls", 'nodes: only the boot server\'s own agent registered, nothing is pinged or asked');

# the action finds the certificate gone (adopted meanwhile): no event, no warning
reset_state();
spew_agents();
for my $n (qw(n1 n3 n4 n5)) {
    spew("$dir/run-$n.lab.example.json", qq({"ok":1,"results":[{"host":"$n.lab.example","exit":0,"stdout":"nothing staged\\n"}]}\n));
}
($st, $out) = run_tool('once');
is(scalar(lines("$dir/log")), 1, 'nodes: "nothing staged" from the action is neither an event nor a warning');

# the agents cannot be listed: one warning, once still exits with the pass status
reset_state();
spew("$dir/list-fail", "1\n");
($st, $out) = run_tool('once');
is($st, 0, 'nodes: a list-agents that fails leaves once at 0');
is(scalar(grep { /cannot list the agents.*exit status 1/ } lines("$dir/log")), 1, 'nodes: and is one warning');
ok(!-e "$dir/ping-calls", 'nodes: and nothing is pinged');

# the staged state cannot be read: one warning
reset_state();
spew_agents();
spew("$dir/ping.json", "not json\n");
($st, $out) = run_tool('once');
is(scalar(grep { /cannot read the agents' staged certificates/ } lines("$dir/log")), 1, 'nodes: a ping that gives no JSON is one warning');
ok(!-e "$dir/run-calls", 'nodes: and nothing is run');

# no dispatcher: the pass says so, the node step adds nothing
{
    local $ENV{CTRL_EXEC_DISPATCHER} = "$dir/no-such-dispatcher";
    reset_state();
    ($st, $out) = run_tool('once');
    is(scalar(lines("$dir/log")), 1, 'nodes: a dispatcher that cannot be run is one line (the pass\'s)');
}

# loop: a failing request does not end it, and each pass asks again
reset_state();
spew_agents();
for my $n (qw(n3 n4 n5)) {
    spew("$dir/run-$n.lab.example.json", qq({"ok":1,"results":[{"host":"$n.lab.example","exit":1,"stderr":"x"}]}\n));
}
($st, $out) = run_tool('loop', '--first-delay', '0', '--interval', '1', '--max-ticks', '2');
is($st, 0, 'nodes: loop exits 0 although requests fail');
is(scalar(lines("$dir/run-calls")), 8, 'nodes: loop: four nodes are asked after each of the two passes');
is(scalar(grep { /could not be asked/ } lines("$dir/log")), 6, 'nodes: loop: three warnings per pass');
is(scalar(grep { /was requested/ } lines("$dir/log")), 2, 'nodes: loop: one event per pass');
is($out, '', 'nodes: loop prints nothing itself');

#--- the adoption summary line ----------------------------------------------------------------
# A maintain JSON without the 0.14.9 fields (ctrl-exec 0.14.7 and 0.14.8) gives the pass line no renewal
# or rotation counts; the line after the pass says what the adoption step did.
reset_state();
($st, $out) = run_tool('once');
my @pl = lines("$dir/log");
is(scalar @pl, 1, 'summary: a quiet pass is one line');
like($pl[0], qr/pass ok \(3\/3 agents pinged\)\z/, 'summary: the pass line carries the agent counts');
is(scalar(grep { /certificate adoption/ } @pl), 0, 'summary: a quiet pass has no adoption line');

# n1 accepted, n3 not permitted, n4 failed, n5 no answer; the boot server's own agent restarted
reset_state();
spew_agents();
spew("$dir/staged", "1\n");
spew("$dir/run-n3.lab.example.json", '{"ok":1,"results":[{"host":"n3.lab.example","exit":-1,"error":"script not permitted: not in scripts.conf"}]}' . "\n");
spew("$dir/run-n4.lab.example.json", '{"ok":1,"results":[{"host":"n4.lab.example","exit":1,"stdout":"","stderr":"x"}]}' . "\n");
spew("$dir/run-n5.lab.example.dead", "1\n");
($st, $out) = run_tool('once');
is($st, 0, 'summary: once keeps the pass status');
my @sum = grep { /certificate adoption/ } lines("$dir/log");
is(scalar @sum, 1, 'summary: one adoption line');
like($sum[0], qr/\Awarning .*HPS-ALERT pri=warning kind=service subject=hps-ctrl-exec-maintain state=failed hps-ctrl-exec-maintain: certificate adoption: 4 nodes asked, 1 accepted, 1 skipped as not permitted, 2 failed, boot server agent restarted\z/,
    'summary: counts are right and a failed node makes it a warning');
my @all = lines("$dir/log");
like($all[-1], qr/certificate adoption/, 'summary: it is the last line');

# everything accepted: info, state=ok
reset_state();
spew_agents();
for my $n (qw(n3 n4 n5)) { spew("$dir/run-$n.lab.example.json", qq({"ok":1,"results":[{"host":"$n.lab.example","exit":0,"stdout":"restart scheduled"}]}\n)) }
($st, $out) = run_tool('once');
@sum = grep { /certificate adoption/ } lines("$dir/log");
like($sum[0], qr/\Ainfo .*HPS-EVENT pri=info kind=service subject=hps-ctrl-exec-maintain state=ok hps-ctrl-exec-maintain: certificate adoption: 4 nodes asked, 4 accepted, 0 skipped as not permitted, 0 failed\z/,
    'summary: all accepted is an info event with no boot server phrase');

# only the boot server's own agent staged
reset_state();
spew("$dir/staged", "1\n");
($st, $out) = run_tool('once');
@sum = grep { /certificate adoption/ } lines("$dir/log");
like($sum[0], qr/state=ok .*0 nodes asked, 0 accepted, 0 skipped as not permitted, 0 failed, boot server agent restarted\z/, 'summary: the own-agent restart alone is reported');

# own restart fails
reset_state();
spew("$dir/staged", "1\n");
spew("$dir/sv-fail", "1\n");
($st, $out) = run_tool('once');
@sum = grep { /certificate adoption/ } lines("$dir/log");
like($sum[0], qr/\Awarning .*state=failed .*boot server agent restart failed\z/, 'summary: a failed own restart is a warning line');

# a node with nothing staged by the time the action runs adds no summary
reset_state();
spew_agents();
for my $n (qw(n1 n3 n4 n5)) { spew("$dir/run-$n.lab.example.json", qq({"ok":1,"results":[{"host":"$n.lab.example","exit":0,"stdout":"nothing staged\\n"}]}\n)) }
($st, $out) = run_tool('once');
is(scalar(grep { /certificate adoption/ } lines("$dir/log")), 0, 'summary: nothing adopted, no line');

#--- ctrl-exec 0.14.9: the counts of renewals, rotation and the rest -----------------------------
sub pass_line { my ($json) = @_; reset_state(); spew("$dir/maintain.json", "$json\n"); my ($s, $o) = run_tool('once'); my @l = lines("$dir/log"); return ($s, $l[0] // '', scalar @l) }

my $ln;
($st, $ln) = pass_line('{"ok":1,"agents":5,"pinged":5,"failed":[],"renewed":["a","b"],"renew_failed":[],"rotate":{"rotated":1,"serial":"AB12"},"expired":0,"retired":0,"purged":0}');
is($st, 0, '0.14.9: a good pass exits 0');
like($ln, qr/\Ainfo .*HPS-EVENT pri=info kind=service subject=hps-ctrl-exec-maintain state=ok hps-ctrl-exec-maintain: pass ok \(5\/5 agents pinged, 2 renewed, 0 renewal failures, dispatcher certificate rotated\)\z/,
    '0.14.9: renewed, no failures, rotation: info, state ok, the exact line');
unlike($ln, qr/expired|retired|purged/, '0.14.9: zero expired, retired and purged are not mentioned');

($st, $ln) = pass_line('{"ok":1,"agents":5,"pinged":5,"failed":[],"renewed":[],"renew_failed":[],"rotate":{"rotated":0},"expired":1,"retired":2,"purged":30}');
like($ln, qr/pass ok \(5\/5 agents pinged, 0 renewed, 0 renewal failures, 1 expired, 2 retired, 30 purged\)\z/, '0.14.9: no rotation phrase when not rotated; non-zero counts shown');
like($ln, qr/\Ainfo /, '0.14.9: still info');

($st, $ln) = pass_line('{"ok":0,"agents":5,"pinged":5,"failed":[],"renewed":["a"],"renew_failed":[{"agent":"n1.lab.example","error":"timeout"},{"agent":"n2","error":"x"}],"rotate":{"rotated":0}}');
is($st, 0, '0.14.9: renewal failures leave the exit status as the dispatcher gave it');
like($ln, qr/\Awarning .*HPS-ALERT pri=warning kind=service subject=hps-ctrl-exec-maintain state=failed hps-ctrl-exec-maintain: pass with problems \(5\/5 agents pinged, 1 renewed, 2 renewal failures \(n1\.lab\.example, n2\)\)\z/,
    '0.14.9: renewal failures: a warning naming the agents');

# more than five failures: five named, the rest counted
my $many = join ',', map { qq({"agent":"n$_","error":"e"}) } 1 .. 8;
($st, $ln) = pass_line(qq({"ok":0,"agents":9,"pinged":9,"failed":[],"renewed":[],"renew_failed":[$many],"rotate":{"rotated":0}}));
like($ln, qr/8 renewal failures \(n1, n2, n3, n4, n5, and 3 more\)\)\z/, '0.14.9: at most five agents are named');

# a rotation error: warning with the cleaned, bounded text
($st, $ln) = pass_line('{"ok":0,"agents":2,"pinged":2,"failed":[],"renewed":[],"renew_failed":[],"rotate":{"rotated":0,"error":"no certificate configured"}}');
like($ln, qr/\Awarning .*state=failed .*pass with problems \(2\/2 agents pinged, 0 renewed, 0 renewal failures, dispatcher certificate rotation check failed: no certificate configured\)\z/, '0.14.9: a rotation error is a warning with its text');

my $hostile = 'bad<script>"quote"`id`$(x)' . "\n" . 'second line ' . ('z' x 400) . ' the private key file';
my $hj = JSON::PP->new->canonical->encode({ ok => 0, agents => 2, pinged => 2, failed => [], renewed => [],
    renew_failed => [ { agent => "evil\nHPS-ALERT pri=urgent;rm -rf", error => 'x' }, { agent => 'ok-agent', error => 'y' } ],
    rotate => { rotated => 0, error => $hostile } });
($st, $ln) = pass_line($hj);
is(scalar(my @x = lines("$dir/log")), 1, '0.14.9: hostile names and text stay one line');
unlike($ln, qr/[<>"`\$;]/, '0.14.9: hostile characters are cleaned from names and the error');
like($ln, qr/2 renewal failures \(evil\?HPS-ALERT\?pri\?urgent\?rm\?-rf, ok-agent\)/, '0.14.9: the agent name is cleaned to plain characters');
unlike($ln, qr/\b(?:private|key)\b/i, '0.14.9: a word the log rule would withhold the line for is replaced');
cmp_ok(length($ln), '<', 600, '0.14.9: the line is bounded');
like($ln, qr/\.\.\.\)\z/, '0.14.9: a long error is cut');

# wrong types are ignored, never died on
for my $case (
    '{"ok":1,"agents":2,"pinged":2,"failed":[],"renewed":"a","renew_failed":"x","rotate":"yes","expired":"many","retired":[1],"purged":{"a":1}}',
    '{"ok":1,"agents":2,"pinged":2,"failed":[],"renewed":{"a":1},"renew_failed":7,"rotate":[1],"expired":null,"retired":-3,"purged":1.5}',
    '{"ok":1,"agents":2,"pinged":2,"failed":[],"renewed":[[1],{"a":1},null],"renew_failed":[1,"x",null,["q"],{"agent":[1]}],"rotate":{"rotated":[1],"error":{"a":1}}}',
) {
    ($st, $ln) = pass_line($case);
    is($st, 0, '0.14.9: wrong types: exit status unchanged');
    like($ln, qr/\Ainfo .*pass ok \(2\/2 agents pinged(?:, 0 renewed)?(?:, \d+ renewal failures)?\)\z/, '0.14.9: wrong types: ignored, no error') or diag $ln;
}
unlike($ln, qr/Use of uninitialized|at .* line/, '0.14.9: no perl warning');

# a failed pass keeps its line and adds the detail
reset_state();
spew("$dir/maintain.json", '{"ok":0,"agents":3,"pinged":1,"failed":["ping","purge"],"renewed":[],"renew_failed":[{"agent":"n1","error":"x"}],"rotate":{"rotated":0}}' . "\n");
spew("$dir/maintain.exit", "1\n");
($st, $out) = run_tool('once');
my @fl = lines("$dir/log");
is($st, 1, '0.14.9: a phase that failed keeps exit status 1');
like($fl[0], qr/\Awarning .*pass failed: exit status 1, failed phases: ping, purge \(0 renewed, 1 renewal failures \(n1\)\)\z/, '0.14.9: the failure line carries the detail in brackets');

# the fields absent (0.14.7 and 0.14.8): exactly the old line
($st, $ln) = pass_line('{"ok":1,"agents":3,"pinged":3,"failed":[]}');
like($ln, qr/\Ainfo .*state=ok hps-ctrl-exec-maintain: pass ok \(3\/3 agents pinged\)\z/, '0.14.8: no new fields, the line is as it was');

done_testing;
