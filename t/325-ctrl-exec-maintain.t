#!/usr/bin/env perl
# bin/hps-ctrl-exec-maintain (docs/LOGGING.md "ctrl-exec maintenance"): `once`
# returns the pass's status, `loop` waits first, runs the command, and survives a
# failing pass. A stub ctrl-exec-dispatcher on PATH; the real one is never run.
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
spew("$dir/logger", "#!/bin/sh\necho \"\$1 \$2\" >> \"$dir/log\"\n", 0755);

$ENV{PATH} = "$dir/bin:$ENV{PATH}";
$ENV{HPS_CTRL_EXEC_MAINTAIN_LOGGER} = "$dir/logger";
delete $ENV{CTRL_EXEC_DISPATCHER};

sub reset_state { unlink "$dir/calls", "$dir/log", "$dir/fail-calls" }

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

done_testing;
