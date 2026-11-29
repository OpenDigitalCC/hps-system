#!/usr/bin/env perl
# HPS::RunRecords and its use in bin/hps-log-rotate (docs/LOGGING.md "Run records"):
# retention of the ctrl-exec dispatcher's run records by mtime, the cluster key
# run_records_keep_days, symlinks and strangers left alone, one log line per pass.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::RunRecords;
use HPS::ClusterConfig;

my $base = tempdir(CLEANUP => 1);
sub spew { my ($f, $t) = @_; make_path($f =~ s{/[^/]+\z}{}r); open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<', $_[0]) or return undef; local $/; my $t = <$fh>; close $fh; return $t }
sub age { my ($f, $now, $days) = @_; my $t = $now - $days * 86400; utime($t, $t, $f) or die "utime $f: $!" }

#--- keep_days ------------------------------------------------------------------------------
my ($d, @w) = HPS::RunRecords::keep_days(sub { undef });
is($d, 7, 'keep_days: unset is 7');
is(scalar @w, 0, 'keep_days: unset is silent');
is(scalar(() = HPS::RunRecords::keep_days(sub { '30' })), 1, 'keep_days: a valid value has no warning');
($d) = HPS::RunRecords::keep_days(sub { ' 30 ' });
is($d, 30, 'keep_days: 30');
($d, @w) = HPS::RunRecords::keep_days(sub { '0' });
is($d, 0, 'keep_days: 0 keeps for ever');
is(scalar @w, 0, 'keep_days: 0 is silent');
for my $bad ('-1', '1.5', 'week', '3651', '00x') {
    ($d, @w) = HPS::RunRecords::keep_days(sub { $bad });
    is($d, 7, "keep_days: '$bad' gives 7");
    like($w[0], qr/run_records_keep_days='\Q$bad\E' is not 0 or 1\.\.3650; using 7/, "keep_days: '$bad' is named");
}
($d) = HPS::RunRecords::keep_days(sub { die "no registry\n" });
is($d, 7, 'keep_days: an unreadable registry gives 7');

#--- the cluster key ------------------------------------------------------------------------------
{
    my %q = map { $_->{key} => $_ } HPS::ClusterConfig::questions();
    my $q = $q{run_records_keep_days};
    ok($q, 'the key is in the catalogue');
    is($q->{default}, '7', 'default 7');
    is(scalar HPS::ClusterConfig::validate_value($q, $_), undef, "accepts $_") for qw(0 1 7 3650);
    ok(defined HPS::ClusterConfig::validate_value($q, $_), "refuses $_") for ('-1', '3651', 'x', '1.5');
}

#--- prune ----------------------------------------------------------------------------------------
my $now = 1_800_000_000;
my $runs = "$base/runs";
spew("$runs/aaaa.json", '{}');
spew("$runs/bbbb.json", '{}');
spew("$runs/cccc.json", '{}');
spew("$runs/notes.txt", 'stranger');
spew("$runs/sub/dddd.json", '{}');
spew("$base/outside.json", 'outside');
symlink("$base/outside.json", "$runs/link.json") or die;
age("$runs/aaaa.json", $now, 8);
age("$runs/bbbb.json", $now, 6.9);
age("$runs/cccc.json", $now, 0);
age("$runs/notes.txt", $now, 100);
age("$runs/sub/dddd.json", $now, 100);
age("$base/outside.json", $now, 100);
my $r = HPS::RunRecords::prune(dir => $runs, days => 7, now => $now, dry_run => 1);
is($r->{removed}, 1, 'dry run counts one old record');
ok(-e "$runs/aaaa.json", 'dry run removes nothing');
$r = HPS::RunRecords::prune(dir => $runs, days => 7, now => $now);
is($r->{removed}, 1, 'prune: one record older than 7 days removed');
is($r->{remaining}, 2, 'prune: two remain');
ok(!-e "$runs/aaaa.json", 'prune: the 8-day-old record is gone');
ok(-e "$runs/bbbb.json" && -e "$runs/cccc.json", 'prune: younger records stay');
ok(-e "$runs/notes.txt", 'prune: a file that is not <id>.json stays');
ok(-e "$runs/sub/dddd.json", 'prune: a subdirectory is not entered');
ok(-l "$runs/link.json" && -e "$base/outside.json", 'prune: a symlink and its target stay');
is_deeply($r->{errors}, [], 'prune: no error');
$r = HPS::RunRecords::prune(dir => $runs, days => 0, now => $now + 1000 * 86400);
is($r->{removed}, 0, 'days 0 removes nothing');
is($r->{remaining}, 2, 'days 0: all counted');
$r = HPS::RunRecords::prune(dir => $runs, days => 1, now => $now + 3 * 86400);
is($r->{removed}, 2, 'a later pass with 1 day removes the rest');
ok(-d $runs, 'the directory itself stays');
$r = HPS::RunRecords::prune(dir => "$base/none", days => 7, now => $now);
is_deeply([ @$r{qw(removed remaining)} ], [ 0, 0 ], 'a missing directory is not an error');
symlink($runs, "$base/runs-link") or die;
spew("$runs/eeee.json", '{}');
age("$runs/eeee.json", $now, 50);
$r = HPS::RunRecords::prune(dir => "$base/runs-link", days => 7, now => $now);
is($r->{removed}, 0, 'a directory that is a symlink is left alone');
ok(-e "$runs/eeee.json", '... and its records stay');

#--- the CLI --------------------------------------------------------------------------------------
my $bin = "$Bin/../bin/hps-log-rotate";
my $log = "$base/log";
make_path($log);
my $lg = "$base/cli-logger.txt";
spew($lg, '');
my $stub = "$base/logger-stub.sh";
spew($stub, "#!/bin/sh\necho \"\$1 \$2\" >> '$lg'\n");
chmod 0755, $stub;
my $hupstub = "$base/hup-stub.sh";
spew($hupstub, "#!/bin/sh\ntrue\n");
chmod 0755, $hupstub;
$ENV{HPS_LOG} = $log;
$ENV{HPS_LOG_ROTATE_LOGGER} = $stub;
$ENV{HPS_LOG_ROTATE_HUP} = $hupstub;
$ENV{HPS_CONFIG_BASE} = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
$ENV{HPS_CE_RUNS_DIR} = "$base/cli-runs";
my $t = time;
spew("$base/cli-runs/old1.json", '{}');
spew("$base/cli-runs/old2.json", '{}');
spew("$base/cli-runs/new1.json", '{}');
utime($t - 9 * 86400, $t - 9 * 86400, "$base/cli-runs/old1.json", "$base/cli-runs/old2.json") or die;
my $out = `$^X $bin run --dry-run`;
is($? >> 8, 0, 'cli: run --dry-run exits 0');
like($out, qr/would delete 2 run record\(s\), 1 would remain/, 'cli: dry run counts the records');
ok(-e "$base/cli-runs/old1.json", 'cli: dry run removes nothing');
$out = `$^X $bin run`;
is($? >> 8, 0, 'cli: run exits 0');
ok(!-e "$base/cli-runs/old1.json" && !-e "$base/cli-runs/old2.json" && -e "$base/cli-runs/new1.json", 'cli: the old records are removed, the new one stays');
like(slurp($lg), qr/hps-log-rotate: removed 2 run record\(s\) older than the retention; 1 remain\n/, 'cli: one line says how many were removed and remain');
my $lines = slurp($lg) =~ tr/\n//;
$out = `$^X $bin run --force`;
is(slurp($lg) =~ tr/\n//, $lines, 'cli: a pass that removed none logs nothing about records');

done_testing;
