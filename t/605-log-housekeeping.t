#!/usr/bin/env perl
# Log housekeeping of the boot server (docs/LOGGING.md "Rotation and retention"), the parts
# added on top of t/253-log-rotate.t: retention per class by the date in the file name, the
# current day left alone, symbolic links never followed, a refused root, a dry run that
# changes nothing, a view rotated while rsyslog holds it open and read across the boundary,
# the freeze not stopping the pass, the priority, and `hps-log usage`. Small temp trees only.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use POSIX qw(tzset);
use Time::Local qw(timegm);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::LogRotate;
use HPS::Log;

$ENV{TZ} = 'UTC';
tzset();

my $base = tempdir(CLEANUP => 1);
sub spew { my ($f, $t) = @_; make_path($f =~ s{/[^/]+\z}{}r); open(my $fh, '>', $f) or die "$f: $!"; print {$fh} $t; close $fh }
sub slurp { open(my $fh, '<', $_[0]) or return undef; local $/; my $t = <$fh>; close $fh; return $t }
sub age { my ($f, $now, $secs) = @_; utime($now - $secs, $now - $secs, $f) or die "utime $f: $!" }
sub ls { my $d = shift; my @f; my $w; $w = sub { my $p = shift; opendir(my $dh, $p) or return; for my $n (sort grep { !/\A\.\.?\z/ } readdir $dh) { my $q = "$p/$n"; (-d $q && !-l $q) ? $w->($q) : push @f, $q =~ s{\A\Q$d\E/}{}r } }; $w->($d); return @f }
sub snapshot { my $d = shift; return join('|', map { my @s = lstat "$d/$_"; "$_:$s[7]:$s[9]" } ls($d)) }
sub fresh { my $n = shift; my $d = "$base/$n"; make_path($d); return $d }

my $now = timegm(0, 0, 3, 13, 10, 2026);    # 2026-11-13 03:00:00 UTC
my $old = 90000;                            # a day and an hour: quiet long enough

#--- retention per class, by the date in the name -----------------------------------------------------
# keep: events 365, metrics 30, audit 14, other 7. Names carry the date; the mtimes say the opposite.
my $d = fresh('classes');
my %f = (
    'events-2025-11-13.log.gz'              => 1,    # 365 days back: kept
    'events-2025-11-12.log.gz'              => 0,    # 366: deleted
    'metrics-2026-10-14.log.gz'             => 1,
    'metrics-2026-10-13.log.gz'             => 0,
    'audit-2026-10-30.log.gz'               => 1,
    'audit-2026-10-29.log.gz'               => 0,
    'ips/dnsmasq/2026-11-06.log.gz'         => 1,    # the DNS query log: day files, 7 days
    'ips/dnsmasq/2026-11-05.log.gz'         => 0,
    'ips/dnsmasq-dhcp/2026-11-05.log.gz'    => 0,
    'ips/2026-11-06.log'                    => 1,
    '10.0.0.5/2026-11-05.log'               => 0,
    'tenant/acme/web01/2026-11-06.log.gz'   => 1,
    'tenant/acme/web01/2026-11-05.log.gz'   => 0,
);
for my $n (sort keys %f) {
    spew("$d/$n", "x\n");
    # a kept file has an ancient mtime and a deleted one a fresh mtime: only the name may decide
    age("$d/$n", $now, $f{$n} ? 400 * 86400 : 5);
}
my ($p, $pe) = HPS::LogRotate->new(log_dir => $d, now => $now)->prune;
my %gone = map { (s{\A\Q$d\E/}{}r) => 1 } @$p;
is_deeply([ sort keys %gone ], [ sort grep { !$f{$_} } keys %f ], 'prune: every class by its own retention, decided by the date in the name and not the mtime');
is_deeply($pe, [], 'prune: no error');
ok(-e "$d/$_", "prune: $_ is kept") for grep { $f{$_} } sort keys %f;

# compress: a past day, by name, in each class
$d = fresh('compress');
my @c = ('events-2026-11-12.log', 'ips/dnsmasq/2026-11-12.log', '10.0.0.5/2026-11-12.log', 'tenant/acme/web01/2026-11-12.log', 'audit-2026-11-12.log');
for my $n (@c) { spew("$d/$n", "line\n" x 20); age("$d/$n", $now, $old) }
spew("$d/ips/dnsmasq/2026-11-13.log", "today\n");    # today's day file
age("$d/ips/dnsmasq/2026-11-13.log", $now, $old);    # quiet for a day, still today's
my $rot = HPS::LogRotate->new(log_dir => $d, now => $now);
my ($done, $ce) = $rot->compress;
is(scalar @$done, scalar @c, 'compress: one file of a past day per class');
ok(-e "$d/$_.gz" && !-e "$d/$_", "compress: $_ is now compressed") for @c;
ok(-e "$d/ips/dnsmasq/2026-11-13.log" && !-e "$d/ips/dnsmasq/2026-11-13.log.gz", 'the current day\'s file is not compressed');
($p) = HPS::LogRotate->new(log_dir => $d, now => $now, keep => { other => 1 })->prune;
ok(-e "$d/ips/dnsmasq/2026-11-13.log", 'the current day\'s file is not deleted, even with a retention of one day');
cmp_ok($rot->freed, '>', 0, 'compress: the bytes released are counted');

#--- symbolic links are not followed ---------------------------------------------------------------------
$d = fresh('links');
my $out = fresh('links-outside');
spew("$out/2020-01-01.log", "outside the tree, old\n");
spew("$out/events-2020-01-01.log", "outside the tree, old\n");
age("$out/2020-01-01.log", $now, 400 * 86400);
age("$out/events-2020-01-01.log", $now, 400 * 86400);
make_path("$d/ips");
symlink($out, "$d/10.0.0.7") or die "symlink: $!";                      # a directory link in the tree
symlink($out, "$d/ips/dnsmasq") or die "symlink: $!";
symlink("$out/events-2020-01-01.log", "$d/events-2020-01-01.log") or die "symlink: $!";    # a file link
spew("$d/10.0.0.5/2020-01-01.log", "own old file\n");
my $before = snapshot($out);
my $u = HPS::LogRotate->new(log_dir => $d)->usage;
is($u->{total}{files}, 1, 'links: usage counts the one real file and not what a link leads to');
my $r = HPS::LogRotate->new(log_dir => $d, now => $now)->run_once;
is(snapshot($out), $before, 'links: nothing outside the tree is changed, compressed or deleted');
ok(-l "$d/10.0.0.7" && -l "$d/ips/dnsmasq" && -l "$d/events-2020-01-01.log", 'links: the links themselves are left');
ok(!-e "$d/10.0.0.5/2020-01-01.log" && !-e "$d/10.0.0.5/2020-01-01.log.gz", 'links: a real old file beside them is pruned');

#--- the root ------------------------------------------------------------------------------------------------
for my $bad ('/', '//', '', 'relative/dir', 'tmp') {
    ok(!eval { HPS::LogRotate->new(log_dir => $bad); 1 }, "root '$bad' is refused");
}
ok(eval { HPS::LogRotate->new(log_dir => "$base/classes/"); 1 }, 'a root with a trailing slash is taken as it is');
$r = HPS::LogRotate->new(log_dir => "$base/not-there", now => $now)->run_once(force => 1);
is_deeply([ @{ $r->{rotated} }, @{ $r->{compressed} }, @{ $r->{pruned} } ], [], 'a root that is missing: nothing done');
like($r->{errors}[0], qr/is not a directory/, 'a root that is missing: said');
ok(!-e "$base/not-there", 'a root that is missing is not created');

#--- a dry run changes nothing ---------------------------------------------------------------------------
$d = fresh('dry');
spew("$d/events.log", "live line\n");
spew("$d/events-2020-01-01.log.gz", "old\n");
spew("$d/10.0.0.5/2026-11-12.log", "yesterday\n");
spew("$d/audit-2026-11-12.log", "rotated\n");
age("$d/10.0.0.5/2026-11-12.log", $now, $old);
age("$d/audit-2026-11-12.log", $now, $old);
$before = snapshot($d);
$r = HPS::LogRotate->new(log_dir => $d, now => $now, dry_run => 1, hup => sub { die 'no HUP in a dry run' })->run_once;
is(snapshot($d), $before, 'dry run: the tree is as it was, byte for byte and mtime for mtime');
is(scalar @{ $r->{rotated} } + scalar @{ $r->{compressed} } + scalar @{ $r->{pruned} }, 4, 'dry run: it lists the rotation, two compressions and the deletion');
is($r->{freed}, 0, 'dry run: nothing is freed');

#--- a view rotated while rsyslog holds it open: no line lost, read across the boundary ---------------
$d = fresh('boundary');
my $clock = timegm(0, 0, 0, 13, 10, 2026) + 5;    # just after midnight of 2026-11-13
sub ev { my ($t, $s) = @_; return "$t ips HPS-EVENT pri=info kind=job subject=$s state=ended line\n" }
open(my $rs, '>>', "$d/events.log") or die;       # rsyslog's handle
$rs->autoflush(1);
print {$rs} ev('2026-11-12T23:59:58Z', 'before');
my $reopened = 0;
$rot = HPS::LogRotate->new(log_dir => $d, now => sub { $clock }, hup => sub {
    # between the rename and the HUP the receiver still writes to the open (renamed) file
    print {$rs} ev('2026-11-13T00:00:01Z', 'during');
    close $rs;
    open($rs, '>>', "$d/events.log") or return 0;    # the HUP: reopen by name
    $rs->autoflush(1);
    $reopened++;
    return 1;
});
$r = $rot->run_once;
is($reopened, 1, 'boundary: the receiver was told to reopen once');
is_deeply($r->{rotated}, [ 'events.log -> events-2026-11-12.log' ], 'boundary: the view is renamed, not copied and truncated');
print {$rs} ev('2026-11-13T00:00:02Z', 'after');
close $rs;
$clock += 700;    # quiet for ten minutes: now it is compressed
age("$d/events-2026-11-12.log", $clock, 700);
$r = HPS::LogRotate->new(log_dir => $d, now => sub { $clock })->run_once;
ok(-e "$d/events-2026-11-12.log.gz" && !-e "$d/events-2026-11-12.log", 'boundary: the rotated file is compressed after the quiet time');
my $ev = HPS::Log->new(log_dir => $d, now => $clock)->events_log(since => '1d', lines => 50);
is_deeply([ map { $_->{subject} } @{ $ev->{lines} } ], [ 'before', 'during', 'after' ], 'boundary: hps-log reads the compressed file and the new one, every line, in order');

#--- the keys ------------------------------------------------------------------------------------------------
my ($k, @bad) = HPS::LogRotate::keep_days(sub { { log_retention_days => 'abc', log_events_retention_days => '0', log_metrics_retention_days => '3651', log_audit_retention_days => '14.5' }->{ $_[0] } });
is_deeply($k, { events => 365, metrics => 30, audit => 14, other => 7 }, 'keys: every value outside 1..3650 gives the default');
is(scalar @bad, 4, 'keys: and each is named');
($k) = HPS::LogRotate::keep_days(sub { { log_retention_days => '3650', log_audit_retention_days => '1' }->{ $_[0] } });
is_deeply([ @$k{qw(other audit)} ], [ 3650, 1 ], 'keys: the ends of the range are accepted');

#--- the priority ----------------------------------------------------------------------------------------------
my $kid = fork();
die "fork: $!" unless defined $kid;
if (!$kid) { exit(HPS::LogRotate::lower_priority() == 19 ? 0 : 1) }
waitpid($kid, 0);
is($? >> 8, 0, 'priority: the housekeeping runs at nice 19');

#--- the CLI: the freeze does not stop it; a refused root; usage ---------------------------------------
my $rbin = "$Bin/../bin/hps-log-rotate";
my $lbin = "$Bin/../bin/hps-log";
$ENV{HPS_CONFIG_BASE} = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
$ENV{HPS_CE_RUNS_DIR} = "$base/no-runs";
$ENV{HPS_LOG_ROTATE_HUP} = '/bin/true';
my $logfile = "$base/logger.txt";
my $stub = "$base/logger-stub.sh";
spew($logfile, '');
spew($stub, "#!/bin/sh\necho \"\$1 \$2\" >> '$logfile'\n");
chmod 0755, $stub;
$ENV{HPS_LOG_ROTATE_LOGGER} = $stub;

$d = fresh('cli');
spew("$base/FREEZE", "since=1\nby=test\nreason=test\n");    # the state is frozen
spew("$d/10.0.0.5/2020-01-01.log.gz", "old old\n");
$ENV{HPS_LOG} = $d;
system("$^X $rbin run > /dev/null 2>&1");
is($? >> 8, 0, 'frozen state: the pass runs');
ok(!-e "$d/10.0.0.5/2020-01-01.log.gz", 'frozen state: and prunes, the logs are not in the state set');
like(slurp($logfile), qr/deleted 1 file\(s\), freed 8 byte\(s\)\n\z/, 'the event line: counts and bytes freed');
unlink "$base/FREEZE";

for my $root ('/', "$base/absent") {
    $ENV{HPS_LOG} = $root;
    my $o = `$^X $rbin run --dry-run 2>&1`;
    is($? >> 8, 1, "cli: root '$root' is refused, exit 1");
    like($o, qr/not an absolute path other than \/|is not a directory/, "cli: root '$root': the reason is said");
}
ok(!-e "$base/absent", 'cli: the missing root is not created');

# usage on a fixture
$d = fresh('usage');
spew("$d/events.log", "live line\n");                          # 10
spew("$d/events-2026-11-12.log.gz", "abc");                    # 3
spew("$d/metrics.log", "m\n");                                 # 2
spew("$d/audit-2026-11-01.log", "aaaa");                       # 4
spew("$d/ips/2026-11-05.log", "ips\n");                        # 4
spew("$d/ips/hps/2026-11-06.log", "hps\n");                    # 4
spew("$d/ips/dnsmasq/2026-11-04.log", "dns query\n");          # 10
spew("$d/10.0.0.5/2026-11-03.log", "node\n");                  # 5
spew("$d/tenant/acme/web01/2026-11-02.log", "tenant\n");       # 7
spew("$d/supervisord.log", "sup\n");                           # 4
symlink($out, "$d/10.0.0.9") or die "symlink: $!";
$ENV{HPS_LOG} = $d;
my $js = `$^X $lbin usage --json`;
is($? >> 8, 0, 'usage: exit 0');
my $j = decode_json($js);
my %cl = map { $_->{class} => $_ } @{ $j->{classes} };
is_deeply([ map { $_->{class} } @{ $j->{classes} } ], [qw(events metrics audit ips dns hosts tenant other)], 'usage: the classes, in order');
is_deeply([ map { "$_=$cl{$_}{files}/$cl{$_}{bytes}" } qw(events metrics audit ips dns hosts tenant other) ],
    [ 'events=2/13', 'metrics=1/2', 'audit=1/4', 'ips=2/8', 'dns=1/10', 'hosts=1/5', 'tenant=1/7', 'other=1/4' ], 'usage: files and bytes per class');
is($cl{events}{oldest}, '2026-11-12', 'usage: the oldest date is the one in the name');
is($cl{dns}{oldest}, '2026-11-04', 'usage: the DNS query log is its own class');
is_deeply([ @{ $cl{events} }{qw(key keep_days)}, @{ $cl{dns} }{qw(key keep_days)} ], [ 'log_events_retention_days', 365, 'log_retention_days', 7 ], 'usage: the retention in force');
ok(!defined $cl{other}{keep_days}, 'usage: other has none');
is_deeply($j->{total}, { files => 10, bytes => 53 }, 'usage: the total, and the link is not counted');
my $txt = `$^X $lbin usage`;
like($txt, qr/\A# log tree \Q$d\E: 10 file\(s\), 53 byte\(s\)\nclass +files +bytes +oldest +keep\nevents +2 +13 2026-11-12 +365 days \(log_events_retention_days\)\n/, 'usage: the text form');
like($txt, qr/^other +1 +4 +- +not rotated here$/m, 'usage: other is said not to be rotated here');
system("$^X $lbin usage x > /dev/null 2>&1");
is($? >> 8, 2, 'usage: an argument is usage (2)');
system("$^X $lbin usage --lines 5 > /dev/null 2>&1");
is($? >> 8, 2, 'usage: another option is usage (2)');
$ENV{HPS_LOG} = "$base/absent";
system("$^X $lbin usage > /dev/null 2>&1");
is($? >> 8, 1, 'usage: a root that is not there is exit 1');

done_testing;
