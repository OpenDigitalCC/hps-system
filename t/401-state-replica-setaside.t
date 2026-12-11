#!/usr/bin/env perl
# hps-state replica-setaside (docs/STATE.md, "A replica that is ahead"): HPS::State::replica_setaside against fake bootstrap layers
# (t/lib/StateNodes.pm, the receiver in process), and the receiver action setaside itself. A layer host holds a replica of a higher
# generation than the boot server that now serves; the verb moves it into archive/ so that the next push is a first copy.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::Issues;
use HPS::State;
use HPS::State::Receive;
use HPS::Float::Archive;
use StateNodes;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $NOW = 1_800_000_000;
my $clock = sub { $NOW };

sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }
sub spit {
    my ($p, $t) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!";
    print {$fh} $t;
    close $fh;
}

my $src = "$TMP/src";
my $cfg = "$src/hps-config";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my ($A, $B, $C) = ('525400000011', '525400000012', '525400000013');
for my $h ([ $A, 'BSL', 'bsl-a' ], [ $B, 'BSL', 'bsl-b' ], [ $C, 'SCH', 'sch-001' ]) {
    $reg->host_set($h->[0], TYPE => $h->[1]);
    $reg->host_set($h->[0], HOSTNAME => $h->[2]);
    $reg->host_set($h->[0], ctrl_exec_paired_at => 1799999000);
}
spit("$cfg/some.conf", "a=1\n");
my $nodes = StateNodes->new(base => "$TMP/nodes");
my @log;
my $logger = sub { push @log, "$_[0] $_[1]" };
sub gen { HPS::Generation::current($cfg) }
sub push_to {
    my (@names) = @_;
    return HPS::State::push_all(registry => $reg, runner => $nodes, root => $src, sender => 'ips-test', tmpdir => $TMP,
        now => $clock, sleep => sub { }, lock_wait => 2, names => [@names]);
}
sub setaside {
    my (%o) = @_;
    return HPS::State::replica_setaside(registry => $reg, runner => $nodes, root => $src, now => $clock, logger => $logger, by => 'tester', %o);
}
sub held_by { my ($mac) = @_; my $s = HPS::State::Receive::status($nodes->root_of($mac)); return $s->{current} ? $s->{current}{generation} : undef }
sub setaside_calls { my ($mac) = @_; return scalar grep { $_->{script} eq 'ips-state-receive' && $_->{args}[0] eq 'setaside' } $nodes->calls_of($mac) }

# B holds the generation g0; A holds g0+2 (before) and g0+3 (current), pushed by "the other boot server"; this boot server is at g0.
my $g0 = gen();
ok(push_to('bsl-b')->{ok}, 'B is pushed at the boot server generation');
HPS::Generation::bump($cfg) for 1 .. 2;
ok(push_to('bsl-a')->{ok}, 'A is pushed at g0+2');
HPS::Generation::bump($cfg);
ok(push_to('bsl-a')->{ok}, 'A is pushed at g0+3');
is(held_by($A), $g0 + 3, 'A holds g0+3');
spit("$cfg/GENERATION", "$g0\n");
is(gen(), $g0, 'this boot server is at g0 again (the way back)');
$nodes->reset_calls;

# --- refused: not a target ---------------------------------------------------------------------------------
for my $n ('sch-001', 'nonesuch', $C) {
    my $r = setaside(name => $n, apply => 1);
    is($r->{exit}, 3, "$n is not a state target: exit 3");
    like($r->{lines}[0], qr/not a state target.*nothing changed/, "$n: the line says so");
}
is(scalar($nodes->calls), 0, 'a refusal for a non-target calls no node');
is(held_by($A), $g0 + 3, 'nothing changed');

# --- nothing to set aside --------------------------------------------------------------------------------------
my $r = setaside(name => 'bsl-b', apply => 1);
is($r->{exit}, 0, 'B holds the generation of this boot server: exit 0');
like($r->{lines}[0], qr/is not ahead, nothing to set aside/, 'the plain line');
is(setaside_calls($B), 0, 'no setaside call for B');
spit("$cfg/GENERATION", ($g0 + 10) . "\n");
$r = setaside(name => 'bsl-a', apply => 1);
is($r->{exit}, 0, 'A holds a lower generation than this boot server: exit 0');
like($r->{lines}[0], qr/is not ahead, nothing to set aside/, 'the plain line for a lower one');
is(setaside_calls($A), 0, 'no setaside call for A');
spit("$cfg/GENERATION", "$g0\n");

# --- dry run -----------------------------------------------------------------------------------------------------
$r = setaside(name => 'bsl-a');
is($r->{exit}, 0, 'dry run: exit 0');
like(join("\n", @{ $r->{lines} }), qr/holds generation \Q@{[$g0 + 3]}\E, this boot server is at generation \Q$g0\E: dry run.*--apply/s, 'the dry run says what it would do');
is(held_by($A), $g0 + 3, 'dry run: the replica is where it was');
is(setaside_calls($A), 0, 'dry run: no setaside call');
ok(!-e $nodes->root_of($A) . '/archive', 'dry run: no archive made');

# --- holder -----------------------------------------------------------------------------------------------------------
spit($nodes->root_of($A) . '/live.holder', "host=bsl-a\n");
$r = setaside(name => 'bsl-a', apply => 1);
is($r->{exit}, 3, 'a host that holds the boot server: exit 3');
like($r->{lines}[0], qr/holds the boot server.*nothing changed/, 'the line says so');
unlink $nodes->root_of($A) . '/live.holder';

# --- frozen -------------------------------------------------------------------------------------------------------------
spit("$cfg/FREEZE", "since=1800000000\nby=tester\nreason=cutover\n");
$r = setaside(name => 'bsl-a');
is($r->{exit}, 0, 'frozen: the dry run is open');
$r = setaside(name => 'bsl-a', apply => 1);
is($r->{exit}, 3, 'frozen: --apply is refused');
like($r->{lines}[0], qr/the state is frozen.*nothing changed/, 'the freeze line');
is(held_by($A), $g0 + 3, 'frozen: nothing moved');
unlink "$cfg/FREEZE";

# --- the receiver action, refused ------------------------------------------------------------------------------------
my $root_a = $nodes->root_of($A);
my $x = HPS::State::Receive::receive($root_a, 'setaside', [ $g0 + 2, $g0 ], '');
ok(!$x->{ok} && $x->{text} =~ /holds generation \d+, not \d+/, 'the receiver: the held generation named is not the current one') or diag explain $x;
$x = HPS::State::Receive::receive($root_a, 'setaside', [ $g0 + 3, $g0 + 3 ], '');
ok(!$x->{ok} && $x->{text} =~ /not higher than the boot server's/, 'the receiver: not higher is refused') or diag explain $x;
$x = HPS::State::Receive::receive($root_a, 'setaside', [5], '');
ok(!$x->{ok}, 'the receiver: one argument is refused');
is(held_by($A), $g0 + 3, 'refusals leave the replica as it was');

# --- apply ---------------------------------------------------------------------------------------------------------------
@log = ();
$r = setaside(name => 'bsl-a', apply => 1);
is($r->{exit}, 0, 'apply: exit 0') or diag explain $r;
is(setaside_calls($A), 1, 'one setaside call');
is(held_by($A), undef, 'replica/current is gone');
my @arch = HPS::Float::Archive::list($root_a);
is(scalar @arch, 2, 'two archives: the current and the one before, both above the boot server generation');
my %by_gen = map { $_->{generation} => $_ } @arch;
ok($by_gen{ $g0 + 3 } && $by_gen{ $g0 + 2 }, 'the listing shows both generations') or diag explain \@arch;
like($by_gen{ $g0 + 3 }{name}, qr/\A[0-9]{8}T[0-9]{6}Z-gen\Q@{[$g0 + 3]}\E-setaside\z/, 'the name carries the time and the generation');
ok($by_gen{ $g0 + 3 }{ours}, 'the archive has a .meta, so the float code lists and prunes it');
ok(defined $by_gen{ $g0 + 3 }{size} && $by_gen{ $g0 + 3 }{size} > 0, 'the listing has a size');
my $chk = eval { HPS::State::Receive::check_tree("$root_a/archive/$by_gen{ $g0 + 3 }{name}") };
ok($chk && $chk->{generation} == $g0 + 3, 'the archived replica still verifies against its MANIFEST') or diag $@;
ok(!-e "$root_a/replica/gen-" . ($g0 + 3) && !-e "$root_a/replica/gen-" . ($g0 + 2), 'nothing is left in replica/');
my $text = join("\n", @{ $r->{lines} });
like($text, qr/archive\/\d{8}T\d{6}Z-gen\d+-setaside/, 'the answer names the archive');
like($text, qr/hps-state push --target bsl-a/, 'the next step is named');

my ($ev) = grep { /replica-setaside: host=bsl-a/ } @log;
ok($ev, 'one event line') or diag explain \@log;
like($ev // '', qr/generation_held=\Q@{[$g0 + 3]}\E generation_own=\Q$g0\E archive=\S+-setaside by=tester/, 'the event line names the host, both generations, the archive and who asked');
my $is = HPS::Issues->new(registry => $reg, logger => $logger, now => $clock);
my @open = grep { $_->{kind} eq 'state-setaside' } $is->list;
is(scalar @open, 1, 'one issue state-setaside') or diag explain \@open;
is($open[0]{severity}, 'warning', 'a warning');
like($open[0]{key}, qr/\Astate-setaside:bsl-a:\d{8}T\d{6}Z-gen\d+-setaside\z/, 'keyed by host and archive');
like($open[0]{summary}, qr/bsl-a.*generation \Q@{[$g0 + 3]}\E.*generation \Q$g0\E.*tester/, 'the summary names the host, both generations and who asked');
is($open[0]{state}, 'open', 'it is open and nothing resolves it');
my $words = join("\n", @log, @{ $r->{lines} }, map { $_->{summary} } @open);
unlike($words, qr/secret|passw|token|credential|psk|private|\bkey\b|\b[0-9a-f]{64}\b/i, 'no word or 64-hex string a log must not carry');

# --- the next push is a first copy ----------------------------------------------------------------------------------
my $p = push_to('bsl-a');
ok($p->{ok}, 'the next push is accepted') or diag explain $p;
cmp_ok(gen(), '>', $g0, 'the issue moved the counter of this boot server');
is(held_by($A), gen(), 'A now holds the generation of this boot server');
is($nodes->count_action($A, 'begin'), 1, 'one begin');
$chk = eval { HPS::State::Receive::check_tree("$root_a/archive/$by_gen{ $g0 + 3 }{name}") };
ok($chk, 'the archive is untouched by the push');

# --- again: nothing to do -----------------------------------------------------------------------------------------------
$r = setaside(name => 'bsl-a', apply => 1);
is($r->{exit}, 0, 'a second run: exit 0');
like($r->{lines}[0], qr/nothing to set aside/, 'nothing to set aside');

# --- no replica at all -------------------------------------------------------------------------------------------------
my $none = HPS::State::Receive::receive("$TMP/empty-root", 'setaside', [ 5, 1 ], '');
ok(!$none->{ok} && $none->{text} =~ /no replica is held/, 'the receiver with no replica refuses');

# --- the archive pruning removes the .meta with the directory --------------------------------------------------------------
my @gone = HPS::Float::Archive::prune($root_a, keep => 1);
is(scalar @gone, 1, 'prune removes the oldest');
ok(!-e "$root_a/archive/$gone[0].meta", 'its .meta went with it');

done_testing;
