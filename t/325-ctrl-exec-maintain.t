#!/usr/bin/env perl
# bin/hps-ctrl-exec-maintain (docs/LOGGING.md "ctrl-exec maintenance"): `once`
# returns the pass's status, `loop` waits first, runs the command, and survives a
# failing pass, and after each pass restarts the supervised agent when a renewed
# certificate is staged. Stubs of ctrl-exec-dispatcher, ctrl-exec-agent and
# supervisorctl on PATH; the real ones are never run.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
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
n=1
[ -f "$dir/calls" ] && n=\$(( \$(wc -l < "$dir/calls") + 1 ))
echo "\$(date +%s) \$*" >> "$dir/calls"
for f in \$(cat "$dir/fail-calls" 2>/dev/null); do
  if [ "\$f" = "\$n" ]; then
    echo '{"ok":0,"agents":3,"pinged":1,"failed":["ping","purge"]}'
    exit 1
  fi
done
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

sub reset_state { unlink "$dir/calls", "$dir/log", "$dir/fail-calls", "$dir/staged", "$dir/sv-fail", "$dir/agent-calls", "$dir/sv-calls" }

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

done_testing;
