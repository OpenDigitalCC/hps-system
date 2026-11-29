#!/usr/bin/perl
# A resolve line (or a settled resolve) for a key with no open issue: HPS::Issues::resolve_key
# returns nothing, which in list context is an empty list, not one undef. IssueWatch::_resolved
# has a signature, so passing that result straight to it died "Too few arguments" (found live
# on 29 November 2026). The resolve call sites say scalar: nothing open is a quiet no-op and
# on_resolve is not called; with an open issue it resolves and on_resolve is called once.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Issues;
use HPS::IssueWatch;

my $rules = HPS::IssueWatch::load_rules("$Bin/../lib/hps-issue-rules.conf");
my $base  = tempdir(CLEANUP => 1);
my $reg   = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/log");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->host_set('525400000012', 'HOSTNAME', 'tch-002');
$reg->host_set('525400000012', 'IP',       '10.9.0.12');

my $now = 1_794_470_400;    # 2026-11-12T08:00:00Z
my @log;
my @resolved;
my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
my $w  = HPS::IssueWatch->new(
    issues     => $is, rules => $rules, log_dir => "$base/log", now => sub { $now },
    logger     => sub { push @log, "$_[0] $_[1]" },
    on_resolve => sub { push @resolved, $_[0]{key} },
);

my $open    = 'Nov 12 08:00:02 10.9.0.12 [tch-002] hps-issue: HPS-ISSUE open kind=mirror-leg host=tch-002 mirror=m1 event=Fail';
my $resolve = 'Nov 12 08:00:11 10.9.0.12 [tch-002] hps-issue: HPS-ISSUE resolve kind=mirror-leg host=tch-002 mirror=m1 event=RebuildFinished';

# no open issue for the key: no die, no on_resolve, nothing logged as ignored
@log = ();
ok(eval { $w->line($resolve); 1 }, 'a resolve line for a key with no open issue does not die') or diag $@;
is(scalar @resolved, 0, 'and on_resolve is not called');
ok(!(grep { /ignored a line|Too few/ } @log), 'and nothing is logged as an ignored line');

# the same call, on its own: resolve_key returns one undef under scalar
my $none = $is->resolve_key('mirror-leg:tch-002:nothing', 'x');
is($none, undef, 'resolve_key with nothing open: undef in scalar context');

# an open issue: resolved, on_resolve called with the record
$w->line($open);
ok($is->find_open('mirror-leg:tch-002:m1'), 'the open marker opened the issue');
ok(eval { $w->line($resolve); 1 }, 'the resolve line for it does not die') or diag $@;
is(scalar @resolved, 1, 'on_resolve called once');
is($resolved[0], 'mirror-leg:tch-002:m1', 'with the resolved record');
ok(!$is->find_open('mirror-leg:tch-002:m1'), 'and the issue is resolved');

# settle(): a held-back resolve whose issue was resolved meanwhile does not die either
@resolved = ();
$w->{pending}{'mirror-leg:tch-002:gone'} = { due => $now, detail => 'd', resolution => { by => 'log', result => 'r' } };
ok(eval { $w->settle; 1 }, 'settle with a pending resolve for a key with nothing open does not die') or diag $@;
is(scalar @resolved, 0, 'and on_resolve is not called');
ok(!(grep { /resolve of .* failed/ } @log), 'and no failure is logged');

done_testing;
