#!/usr/bin/env perl
# The loop that keeps the warm boot server instances ready (docs/adr/0013-the-boot-server-floats.md, piece 4): HPS::Float::Warm::once, with a fake
# of the library the verbs call (HPS::Bootstrap::Deploy) that records what it is asked. Nothing here reaches a host. A pass with no target, a frozen
# or stood down boot server does nothing; a target is sent only what it lacks or holds another version of, one transfer after the other; a failure
# for one target does not stop the others and backs that one off (doubled, at most 3600 seconds); the issue warm-not-ready follows state-lag.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Issues;
use HPS::Float::Warm;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
local $ENV{HPS_ISSUES_NO_SYSLOG} = 1;
my $TMP = tempdir(CLEANUP => 1);
my $NOW = 1_800_000_000;

# --- the interval and the back-off -----------------------------------------------------------------------------
{
    my $i = sub { my ($v) = @_; return [ HPS::Float::Warm::interval(sub { $v }) ] };
    is_deeply($i->(undef), [300], 'unset: 300');
    is_deeply($i->('30'), [30], '30 is the least');
    is_deeply($i->('86400'), [86400], '86400 is the most');
    is_deeply($i->(' 120 '), [120], 'surrounding space is ignored');
    for my $bad ('29', '86401', '0', '-5', 'x', '1.5') {
        my $r = $i->($bad);
        is($r->[0], 300, "'$bad': 300 is used");
        like($r->[1] // '', qr/ips_warm_sync_seconds='\Q$bad\E' is not a whole number of seconds from 30 to 86400; using 300/, '... with a warning');
    }
    is(HPS::Float::Warm::backoff(1, 300), 600, 'the first failure doubles the interval');
    is(HPS::Float::Warm::backoff(2, 300), 1200, 'the second doubles it again');
    is(HPS::Float::Warm::backoff(3, 300), 2400, '... and the third');
    is(HPS::Float::Warm::backoff(4, 300), 3600, '... the cap is 3600');
    is(HPS::Float::Warm::backoff(50, 300), 3600, '... for any number of failures');
    is(HPS::Float::Warm::backoff(1, 86400), 3600, 'an interval above the cap is capped');
}

# --- a fake of what the verbs call -----------------------------------------------------------------------------------
{
    package FakeDeploy;
    sub new { my ($c, %o) = @_; return bless { calls => [], reports => {}, fail => {}, archive => 'a1' x 32, code => 'c0de' x 4, res => 'd1' x 32, %o }, $c }
    sub log_call { my ($s, $what, $h) = @_; push @{ $s->{calls} }, "$what $h"; return { rc => 125, stdout => "+ last line\n", stderr => $s->{rcfail}{"$what $h"} } if $s->{rcfail}{"$what $h"}; die { code => 1, msg => "$what of $h refused" } if $s->{fail}{"$what $h"}; return { rc => 0, stdout => '', stderr => '' } }
    sub ips_float {
        my ($s, %o) = @_;
        push @{ $s->{calls} }, "ips-float $o{host}";
        my $r = $s->{reports}{ $o{host} } or return { rc => 1, stdout => '', stderr => "no answer from $o{host}" };
        return { rc => 0, stdout => JSON::PP->new->encode($r), stderr => '' };
    }
    sub archives { my $s = shift; return ([ 'x', '/p', $s->{archive}, 1 ]) }
    sub code_tarball { my $s = shift; push @{ $s->{calls} }, 'code_tarball'; die { code => 1, msg => 'no code' } if $s->{nocode}; return { id => $s->{code} } }
    sub resources_id { my $s = shift; push @{ $s->{calls} }, 'resources_id'; return $s->{res} }
    sub ips_image { my ($s, %o) = @_; return $s->log_call('ips-image', $o{host}) }
    sub ips_load { my ($s, %o) = @_; return $s->log_call('ips-load', $o{host}) }
    sub ips_seed { my ($s, %o) = @_; die 'not --code' unless $o{code} && $o{apply}; return $s->log_call('ips-seed-code', $o{host}) }
    sub ips_resources { my ($s, %o) = @_; die 'not --all' unless $o{all} && $o{apply}; return $s->log_call('ips-resources', $o{host}) }
}
sub report {
    my (%o) = @_;
    return { known => JSON::PP::true, stale => JSON::PP::false, role => $o{role} // 'warm', ready => $o{ready} ? 'yes' : 'no', held => $o{held} ? 'yes' : 'no',
        missing => [ map { +{ item => $_, why => "$_ is not there" } } @{ $o{missing} // [] } ], has => $o{has} // {} };
}

# --- the world -----------------------------------------------------------------------------------------------------------
my $base = "$TMP/srv/hps-config";
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my @log;
my $logger = sub { push @log, "$_[0] $_[1]" };
my $issues = HPS::Issues->new(registry => $reg, now => sub { $NOW }, logger => sub { });
sub once { my ($d, %o) = @_; return HPS::Float::Warm::once(registry => $reg, deploy => $d, issues => $issues, interval => 300, now => sub { $NOW }, logger => $logger, %o) }
sub issue_keys { return sort map { $_->{key} } $issues->list }
sub transfers { my ($d) = @_; return [ grep { !/\A(?:ips-float|code_tarball|resources_id)/ } @{ $d->{calls} } ] }

my $d = FakeDeploy->new;
my $mem = {};
my $r = once($d, mem => $mem);
is($r->{action}, 'none', 'no target: nothing is done');
is_deeply($d->{calls}, [], '... nothing is asked of anybody');
is(scalar(@log), 0, '... and nothing is logged');

my ($A, $B, $C) = ('525400000011', '525400000012', '525400000013');
for my $m ([ $A, 'bsl-a' ], [ $B, 'bsl-b' ], [ $C, 'bsl-c' ]) {
    $reg->host_set($m->[0], TYPE => 'BSL');
    $reg->host_set($m->[0], HOSTNAME => $m->[1]);
    $reg->host_set($m->[0], ctrl_exec_paired_at => 1799999000);
}
# a paired layer host that is not a float instance (ips_float unset, then off): a state target, never supplied
my $E = '525400000014';
$reg->host_set($E, TYPE => 'BSL');
$reg->host_set($E, HOSTNAME => 'bsl-e');
$reg->host_set($E, ctrl_exec_paired_at => 1799999000);
$d = FakeDeploy->new;
$r = once($d, mem => {});
is($r->{action}, 'none', 'paired layer hosts and no host with ips_float on: nothing to do');
is_deeply($d->{calls}, [], '... nothing is asked of anybody');
is(scalar(@log), 0, '... and nothing is logged');
$reg->host_set($_, ips_float => 'off') for ($A, $B, $C, $E);
$r = once($d, mem => {});
is($r->{action}, 'none', 'ips_float off everywhere: the same');
is(scalar(@log), 0, '... and nothing is logged');
$reg->host_set($_, ips_float => 'on') for ($A, $B, $C);
my %ok = (code => 'c0de' x 4, image => 'a1' x 32, resources => 'd1' x 32);

# --- every target is ready and holds the ids: nothing is sent -----------------------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-a bsl-b bsl-c);
$mem = {};
$r = once($d, mem => $mem);
is($r->{action}, 'passed', 'three targets: a pass was made');
is_deeply($r->{targets}, [qw(bsl-a bsl-b bsl-c)], '... for each of them');
is_deeply(transfers($d), [], 'ready and the same ids: nothing is transferred');
is_deeply($r->{done}, {}, '... and nothing is done');

# --- one lacks everything, one holds an old code, one an old image and resources ---------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, missing => [qw(code image resources)], has => {});
$d->{reports}{'bsl-b'} = report(ready => 1, has => { %ok, code => 'old1' x 4 });
$d->{reports}{'bsl-c'} = report(ready => 1, has => { %ok, image => 'b2' x 32, resources => 'e3' x 32 });
$mem = {};
$r = once($d, mem => $mem);
is_deeply(transfers($d), [
    'ips-image bsl-a', 'ips-load bsl-a', 'ips-seed-code bsl-a', 'ips-resources bsl-a',
    'ips-seed-code bsl-b',
    'ips-image bsl-c', 'ips-load bsl-c', 'ips-resources bsl-c',
], 'each target gets what it lacks or holds another version of, one after the other, the image, the code, then the resources');
is_deeply($r->{done}, { 'bsl-a' => [qw(image code resources)], 'bsl-b' => ['code'], 'bsl-c' => [qw(image resources)] }, '... and the pass says what was done');
is(scalar(grep { $_ eq 'code_tarball' } @{ $d->{calls} }), 1, 'the code is made once for the pass, not for each target');
is(scalar(grep { $_ eq 'resources_id' } @{ $d->{calls} }), 1, '... and the manifest once');

# --- a held target: its code is left alone, its image and resources still go -----------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, held => 1, missing => [qw(code image resources)], has => {});
$d->{reports}{'bsl-b'} = report(ready => 1, held => 1, has => { %ok, code => 'old1' x 4 });
$d->{reports}{'bsl-c'} = report(ready => 1, has => { %ok, code => 'old1' x 4 });
@log = ();
$r = once($d, mem => {});
is_deeply(transfers($d), [ 'ips-image bsl-a', 'ips-load bsl-a', 'ips-resources bsl-a', 'ips-seed-code bsl-c' ],
    'a held target gets its image and resources and no code; a target that is not held gets the code');
is_deeply($r->{done}, { 'bsl-a' => [qw(image resources)], 'bsl-c' => ['code'] }, '... and the pass says what was done');
is_deeply([ grep { /is held: its code is left as it is/ } @log ], [ 'info hps-ips-warm: bsl-a is held: its code is left as it is', 'info hps-ips-warm: bsl-b is held: its code is left as it is' ],
    'one info line for each held target, in the pass');
ok(!grep({ /secret|passw|token|credential|psk|private|\bkey\b|[0-9a-f]{64}/i } @log), '... with no word a log reader withholds');
@log = ();
$d = FakeDeploy->new;
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-a bsl-b bsl-c);
once($d, mem => {});
is(scalar(grep { /is held/ } @log), 0, 'a target that is not held is not named');
$d->{reports}{'bsl-a'} = report(ready => 1, held => 1, has => { %ok, code => 'old1' x 4 });
once($d, mem => {});
is_deeply(transfers($d), [], 'held with old code: nothing is sent');
$d->{calls} = [];
$d->{reports}{'bsl-a'} = report(ready => 1, held => 0, has => { %ok, code => 'old1' x 4 });
once($d, mem => {});
is_deeply(transfers($d), ['ips-seed-code bsl-a'], 'released (the hold gone): the code is sent at the next pass');

# --- an image named and not loaded: only the load -----------------------------------------------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{$_} = report(ready => 0, missing => ['image'], has => { %ok, image => undef }) for qw(bsl-a);
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-b bsl-c);
$r = once($d, mem => {});
is_deeply(transfers($d), [ 'ips-image bsl-a', 'ips-load bsl-a' ], 'an image the target does not hold: sent and loaded');
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, missing => ['image'], has => { %ok });
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-b bsl-c);
once($d, mem => {});
is_deeply(transfers($d), ['ips-load bsl-a'], 'the same image held but not in the store: only the load');

# --- a failure for one target does not stop the others; the back-off ------------------------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, missing => ['code'], has => { %ok, code => undef });
$d->{reports}{'bsl-b'} = report(ready => 0, missing => ['resources'], has => { %ok, resources => undef });
$d->{reports}{'bsl-c'} = report(ready => 0, missing => ['code'], has => { %ok, code => undef });
$d->{fail}{'ips-seed-code bsl-a'} = 1;
$mem = {};
@log = ();
$r = once($d, mem => $mem);
is_deeply(transfers($d), [ 'ips-seed-code bsl-a', 'ips-resources bsl-b', 'ips-seed-code bsl-c' ], 'bsl-a failed; bsl-b and bsl-c were still served');
is_deeply([ sort keys %{ $r->{failed} } ], ['bsl-a'], '... the failure is named');
ok((grep { /\Awarning hps-ips-warm: bsl-a: .*ips-seed-code of bsl-a refused.*failure 1; not tried again for 600 s/ } @log), '... and logged with the back-off');
$NOW += 300;
$d->{calls} = [];
$r = once($d, mem => $mem);
is_deeply(transfers($d), [ 'ips-resources bsl-b', 'ips-seed-code bsl-c' ], 'the next pass, an interval later: bsl-a is still backed off (600 s)');
$d->{calls} = [];
$NOW += 300;
$r = once($d, mem => $mem);
ok((grep { $_ eq 'ips-seed-code bsl-a' } @{ transfers($d) }), 'after 600 s it is tried again');
is($mem->{$A}{failures}, 2, '... and failed again: two in a row');
is($mem->{$A}{next_try}, $NOW + 1200, '... the wait is doubled');
$d->{fail} = {};
$NOW += 1200;
$d->{calls} = [];
$r = once($d, mem => $mem);
is($mem->{$A}{failures}, 0, 'a pass that works clears the failures');
ok(!exists $mem->{$A}{next_try}, '... and the back-off');

# --- a failed image load does not stop the code and the resources; the log line keeps the cause at the top of the output ----------------------
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, missing => [qw(code image resources)], has => {});
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-b bsl-c);
$d->{rcfail}{'ips-load bsl-a'} = join("\n", 'FIRST-LINE the real cause', (map { "middle line $_ of the list of formats tried" } 1 .. 20), 'LAST-LINE not a directory') . "\n";
@log = ();
$r = once($d, mem => {});
is_deeply(transfers($d), [ 'ips-image bsl-a', 'ips-load bsl-a', 'ips-seed-code bsl-a', 'ips-resources bsl-a' ], 'the image load failed: the code and the resources were still sent');
is_deeply([ sort keys %{ $r->{failed} } ], ['bsl-a'], '... the target is a failure, to be tried again after its back-off');
my ($wl) = grep { /\Awarning hps-ips-warm: bsl-a: / } @log;
like($wl // '', qr/loading the image failed \(exit 125\): FIRST-LINE the real cause/, 'the log line holds the first line of a multi-line failure');
like($wl // '', qr/LAST-LINE not a directory\s+\+ last line/, '... and the last lines');
like($wl // '', qr/ \.\.\. /, '... with the cut marked');
cmp_ok(length(($wl // '') =~ s/ \(failure .*\z//sr) - length('warning hps-ips-warm: bsl-a: loading the image failed (exit 125): '), '<=', 300, '... within the 300 characters of the output');
$d->{rcfail} = {};
$d->{fail}{'ips-seed-code bsl-a'} = 1;
@log = ();
$r = once($d, mem => {});
ok((grep { /ips-seed-code of bsl-a refused/ } @log), 'two steps failing: the second failure is in the line too') or diag explain \@log;

# --- a target that does not answer is a failure for that target ---------------------------------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{'bsl-b'} = report(ready => 1, has => {%ok});
$d->{reports}{'bsl-c'} = report(ready => 1, has => {%ok});
$mem = {};
$r = once($d, mem => $mem);
like($r->{failed}{'bsl-a'} // '', qr/the float report of bsl-a cannot be read \(exit 1\): no answer from bsl-a/, 'a host with no answer: the failure names it');
is_deeply(transfers($d), [], '... and the others are not asked for anything');

# --- frozen and stood down ---------------------------------------------------------------------------------------------------------------
$d = FakeDeploy->new;
$d->{reports}{$_} = report(ready => 0, missing => ['code'], has => {}) for qw(bsl-a bsl-b bsl-c);
{
    open(my $fh, '>', "$base/FREEZE") or die;
    print {$fh} "since=1799999000\nby=test\n";
    close $fh;
    $r = once($d, mem => {});
    is($r->{action}, 'frozen', 'frozen: nothing is done');
    is_deeply($d->{calls}, [], '... nothing is asked of any target');
    unlink "$base/FREEZE";
    open($fh, '>', "$base/STANDDOWN") or die;
    print {$fh} "since=1799999000\nby=test\n";
    close $fh;
    $r = once($d, mem => {});
    is($r->{action}, 'stood-down', 'stood down: nothing is done');
    is_deeply($d->{calls}, [], '... nothing is asked of any target');
    unlink "$base/STANDDOWN";
}

# --- the issue warm-not-ready ---------------------------------------------------------------------------------------------------------------
my $clean = FakeDeploy->new;
$clean->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-a bsl-b bsl-c);
once($clean, mem => {});    # the earlier scenarios left issues open: a pass that finds every target ready resolves them
is_deeply([ issue_keys() ], [], 'no issue is open before this one starts');
$d = FakeDeploy->new;
$d->{reports}{'bsl-a'} = report(ready => 0, missing => [qw(image resources)], has => { %ok, image => undef, resources => undef });
$d->{reports}{'bsl-b'} = report(ready => 1, has => {%ok});
$d->{reports}{'bsl-c'} = report(ready => 1, has => {%ok});
$mem = {};
$r = once($d, mem => $mem);
is_deeply([ issue_keys() ], [], 'not ready for the first time: no issue yet');
$NOW += 3 * 300;
$r = once($d, mem => $mem);
is_deeply([ issue_keys() ], [], 'not ready for three intervals exactly: no issue (more than three)');
$NOW += 1;
$r = once($d, mem => $mem);
is_deeply([ issue_keys() ], ['warm-not-ready:bsl-a'], 'more than three intervals: the issue is opened, keyed by the host');
is_deeply($r->{opened}, ['bsl-a'], '... by this pass');
my ($is) = $issues->list;
like(join(" ", map { $_->{detail} // "" } @{ $is->{trail} // [] }), qr/Missing: image: image is not there; resources: resources is not there/, '... and it names what is missing');
$r = once($d, mem => $mem);
is_deeply($r->{opened}, [], 'a later pass does not open it again');
is(scalar(() = issue_keys()), 1, '... one issue');
$d->{reports}{'bsl-a'} = report(ready => 1, has => {%ok});
$r = once($d, mem => $mem);
is_deeply($r->{resolved}, ['bsl-a'], 'when the target is ready the issue is resolved');
is_deeply([ issue_keys() ], [], '... and none is open');
ok(!exists $mem->{$A}{not_ready_since}, '... and the clock starts again');

# --- a layer host that is not a float instance: the state push only ------------------------------------------------------------------------
# bsl-e is a paired BSL host, never ready, with no report at all; ips_float is off. It is not asked, not sent anything, and gets no issue.
$NOW += 10 * 300;
$d = FakeDeploy->new;
$d->{reports}{$_} = report(ready => 1, has => {%ok}) for qw(bsl-a bsl-b bsl-c);
$mem = {};
@log = ();
$r = once($d, mem => $mem);
is_deeply($r->{targets}, [qw(bsl-a bsl-b bsl-c)], 'a host with ips_float off is not a target of the warm loop');
ok(!(grep { /bsl-e/ } @{ $d->{calls} }), '... it is not asked for its report and gets no transfer');
$NOW += 10 * 300;
$r = once($d, mem => $mem);
is_deeply([ issue_keys() ], [], '... and no warm-not-ready issue is raised for it, however long it is not ready');
is(scalar(@log), 0, '... nothing is logged');
$reg->host_set($E, ips_float => 'on');
$d->{reports}{'bsl-e'} = report(ready => 0, missing => ['image'], has => {});
$r = once($d, mem => $mem);
is_deeply($r->{targets}, [qw(bsl-a bsl-b bsl-c bsl-e)], 'with ips_float on it is a target');
is_deeply($r->{done}{'bsl-e'}, [qw(image code resources)], '... and is supplied');
$reg->host_unset($E, 'ips_float');
$r = once($d, mem => $mem);
is_deeply($r->{targets}, [qw(bsl-a bsl-b bsl-c)], 'with the key removed it is not a target again');

# --- the library function the loop adds to the verbs ----------------------------------------------------------------------------------------
{
    package FakeRunner;
    sub new { return bless { calls => [] }, shift }
    sub call { my ($s, %a) = @_; push @{ $s->{calls} }, [ $a{mac}, $a{script}, @{ $a{args} } ]; return { rc => 0, stdout => "", stderr => "" } }
}
require HPS::Bootstrap::Deploy;
my $run = FakeRunner->new;
my $dep = HPS::Bootstrap::Deploy->new(registry => $reg, runner => $run, resources => "$TMP/none");
$dep->ips_load(host => "bsl-b");
$dep->ips_load(host => "bsl-b", apply => 1);
is_deeply($run->{calls}, [ [ $B, "bootstrap-ips-load" ], [ $B, "bootstrap-ips-load", "--apply" ] ], "Deploy::ips_load calls the layer script, a dry run unless apply");

# --- the host key ips_float: written by --enable --apply and --disable --apply, after the layer script succeeded --------------------------------
{
    package FailRunner;
    sub new { return bless { calls => [] }, shift }
    sub call { my ($s, %a) = @_; push @{ $s->{calls} }, [ $a{mac}, $a{script}, @{ $a{args} } ]; return { rc => 1, stdout => "", stderr => "refused" } }
}
$reg->host_unset($B, 'ips_float');
$dep->ips_float(host => 'bsl-b', enable => 1);
ok(!defined eval { $reg->host_get($B, 'ips_float') }, '--enable as a dry run writes no host key');
my $res = $dep->ips_float(host => 'bsl-b', enable => 1, apply => 1);
is($reg->host_get($B, 'ips_float'), 'on', '--enable --apply: ips_float on');
is($res->{rc}, 0, '... and the result is the layer script\'s');
$dep->ips_float(host => 'bsl-b', disable => 1, apply => 1);
is($reg->host_get($B, 'ips_float'), 'off', '--disable --apply: ips_float off');
$dep->ips_float(host => 'bsl-b', rank => 7, apply => 1);
is($reg->host_get($B, 'ips_float'), 'off', '--rank --apply leaves it alone');
my $bad = HPS::Bootstrap::Deploy->new(registry => $reg, runner => FailRunner->new, resources => "$TMP/none");
$res = $bad->ips_float(host => 'bsl-b', enable => 1, apply => 1);
is($res->{rc}, 1, 'a layer script that failed: its exit code is passed on');
is($reg->host_get($B, 'ips_float'), 'off', '... and the host key is not written');

done_testing;
