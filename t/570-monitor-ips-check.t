#!/usr/bin/env perl
# The IPS self-check (bin/hps-ips-check) as checks of the monitor (docs/IPS-CHECK.md, docs/ISSUES.md):
# the results become host=ips.<domain> check=ipscheck_<name> lines, a FAIL opens one issue keyed by
# host and check, the check passing resolves it, a self-check that cannot run is an issue, WARN opens
# nothing, and a frozen state is not written.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Monitor;
use HPS::ClusterConfig;
use HPS::Issues;
use HPS::IssueWatch;
use HPS::Freeze;

#--- the key -------------------------------------------------------------------------------------
is_deeply([ HPS::Monitor::ips_check_interval(undef) ], [ 600, undef ], 'unset: 600, no warning');
is_deeply([ HPS::Monitor::ips_check_interval('') ], [ 600, undef ], 'empty: 600');
is_deeply([ HPS::Monitor::ips_check_interval('0') ], [ 0, undef ], '0 disables');
is_deeply([ HPS::Monitor::ips_check_interval('60') ], [ 60, undef ], '60 is the least');
is_deeply([ HPS::Monitor::ips_check_interval(' 900 ') ], [ 900, undef ], 'spaces trimmed');
is_deeply([ HPS::Monitor::ips_check_interval('86400') ], [ 86400, undef ], '86400 is the most');
for my $bad (qw(59 86401 x -5 007)) {
    my ($v, $w) = HPS::Monitor::ips_check_interval($bad);
    is($v, 600, "$bad: the default");
    like($w, qr/monitor_ips_check_interval_seconds='\Q$bad\E' is not 0 or 60\.\.86400; using 600/, '... and a warning naming the key');
}
my $q = HPS::ClusterConfig::question('monitor_ips_check_interval_seconds');
ok($q, 'the key is in the catalogue');
is($q->{rule}, 'int0:60..86400', 'rule');
is($q->{default}, '600', 'default 600 (ten minutes)');
unlike('monitor_ips_check_interval_seconds', HPS::ClusterConfig::secret_name_re(), 'not a secret name');
is(scalar HPS::ClusterConfig::validate_value($q, $_), undef, "valid: $_") for qw(0 60 600 86400);
isnt(scalar HPS::ClusterConfig::validate_value($q, $_), undef, "refused: $_") for qw(1 59 86401 -1 x);

#--- the results as checks -----------------------------------------------------------------------
is(HPS::Monitor::ips_check_slug('ctrl-exec api health'), 'ctrl_exec_api_health', 'slug: spaces and dashes');
is(HPS::Monitor::ips_check_slug('boot_manager POST log_message'), 'boot_manager_post_log_message', 'slug: lower case');
is(HPS::Monitor::ips_check_slug('  '), 'unnamed', 'slug: nothing left');

sub result {
    my (@c) = @_;
    # the real format of `hps-ips-check --json --no-logger`: a "summary:" line, then the pretty-printed object
    my $doc = JSON::PP->new->canonical->pretty->indent_length(2)->encode({ timestamp => '2026-12-10T06:50:00Z', cluster => 'lab',
        summary => { pass => 1, warn => 0, fail => 0 },
        checks => [ map { { name => $_->[0], status => $_->[1], reason => $_->[2] } } @c ] });
    return "summary: 1 PASS, 0 WARN, 0 FAIL\n$doc";
}
my %by = map { $_->{name} => $_ } HPS::Monitor::ips_check_results(1, result(
    [ 'chrony',                'FAIL', 'chronyd is not running; supervisor: gave up: chronyd entered FATAL state' ],
    [ 'ipxe',                  'WARN', 'serving the image iPXE' ],
    [ 'dns ips',               'PASS', '192.0.2.1 answers ips.lab.test' ],
    [ 'disk resources',        'FAIL', '/srv/hps-resources 97% used' ],
    [ 'ctrl-exec api health',  'PASS', 'ok' ],
), '');
is_deeply([ sort keys %by ], [qw(ipscheck_chrony ipscheck_ctrl_exec_api_health ipscheck_dns_ips ipscheck_ipxe ipscheck_run)],
    'one check per result, named ipscheck_<slug>, and ipscheck_run; the disk checks are left out (the monitor grades its own)');
is($by{ipscheck_chrony}{state}, 'CRITICAL', 'FAIL is CRITICAL');
is($by{ipscheck_ipxe}{state}, 'WARNING', 'WARN is WARNING');
is($by{ipscheck_dns_ips}{state}, 'OK', 'PASS is OK');
is($by{ipscheck_run}{state}, 'OK', 'the run itself is OK when it gave results');
is($by{ipscheck_chrony}{summary}, 'IPS-CHECK CRITICAL - chrony: chronyd is not running; supervisor: gave up: chronyd entered FATAL state', 'the summary carries the reason');

for my $none ([ 2, '', "usage: hps-ips-check\n" ], [ 1, 'not json', '' ], [ 0, '{"checks":[]}', '' ], [ 127, '', 'cannot run timeout: No such file' ]) {
    my @c = HPS::Monitor::ips_check_results(@$none);
    is(scalar @c, 1, 'no result: one check');
    is($c[0]{name}, 'ipscheck_run', '... ipscheck_run');
    is($c[0]{state}, 'UNKNOWN', '... UNKNOWN: never "no problems"');
    like($c[0]{summary}, qr/\AIPS-CHECK UNKNOWN - hps-ips-check gave no result \(exit \Q$none->[0]\E\): .*read \d+ bytes/, '... saying so with the exit code and what was read');
}
my @dup = HPS::Monitor::ips_check_results(1, result([ 'dns ips', 'PASS', 'a' ], [ 'dns ips', 'FAIL', 'b' ], [ 'dns ips', 'PASS', 'c' ]), '');
is_deeply([ map { "$_->{name}=$_->{state}" } @dup ], [ 'ipscheck_run=OK', 'ipscheck_dns_ips=CRITICAL' ], 'two results of one name: the worst stands');

# what was read is in the text: bytes and the first 80 characters
my ($rd) = HPS::Monitor::ips_check_results(0, "summary: 19 PASS, 0 WARN, 0 FAIL\nnot an object\n" . ('x' x 200), '');
like($rd->{summary}, qr/\(exit 0\): read 247 bytes, first 80 characters: summary: 19 PASS, 0 WARN, 0 FAIL not an object x{33}\z/, 'the text says how many bytes and the first 80 characters');
# the real shape: the summary line first, then the pretty-printed object (several lines)
my @real = HPS::Monitor::ips_check_results(0, "summary: 2 PASS, 0 WARN, 0 FAIL\n{\n  \"checks\": [\n    {\n      \"name\": \"boot_manager POST log_message\",\n      \"reason\": \"ok\",\n      \"status\": \"PASS\"\n    }\n  ],\n  \"cluster\": \"lab\"\n}\n", '');
is_deeply([ map { "$_->{name}=$_->{state}" } @real ], [ 'ipscheck_run=OK', 'ipscheck_boot_manager_post_log_message=OK' ], 'a summary line before multi-line JSON is read');

#--- the schedule ----------------------------------------------------------------------------------
ok(HPS::Monitor::ips_check_due(undef, 1000, 600), 'a one-off run always runs it');
ok(!HPS::Monitor::ips_check_due(undef, 1000, 0), '... unless the key is 0');
my %memo;
ok(HPS::Monitor::ips_check_due(\%memo, 1000, 600), 'the loop: first tick runs it');
HPS::Monitor::ips_check_remember(\%memo, 1000, [ values %by ]);
ok(!HPS::Monitor::ips_check_due(\%memo, 1030, 600), 'the next tick (30 s later): not due');
ok(!HPS::Monitor::ips_check_due(\%memo, 1599, 600), '599 s later: not due');
ok(HPS::Monitor::ips_check_due(\%memo, 1600, 600), '600 s later: due');
ok(!HPS::Monitor::ips_check_due(\%memo, 1600, 0), 'key 0: never');
is_deeply([ sort map { $_->{name} } HPS::Monitor::ips_check_standing(\%memo) ], [qw(ipscheck_chrony ipscheck_ipxe)],
    'between runs the standing (not OK) checks stay in every tick: the host\'s worst state does not flap');
is_deeply([ HPS::Monitor::ips_check_standing(undef) ], [], 'no memo: none');

#--- the lines through the issue rules -------------------------------------------------------------
my $rules = HPS::IssueWatch::load_rules("$Bin/../lib/hps-issue-rules.conf");
sub rec { my ($tag, $msg) = @_; return { host => 'ips', tag => $tag, message => $msg } }
my $act = sub { return [ map { join ' ', @{$_}{qw(action kind)}, ($_->{severity} // '-'), $_->{fields}{host}, ($_->{fields}{check} // ()) } @_ ] };
sub line { my ($c) = @_; return rec('hps', HPS::Monitor::check_line('ips.lab.hps', $c)->[1]) }
my @m = HPS::IssueWatch::match($rules, line($by{ipscheck_chrony}), 1);
is_deeply($act->(@m), ['open ips-check urgent ips.lab.hps ipscheck_chrony'], 'FAIL: open ips-check, urgent, keyed by host and check');
@m = HPS::IssueWatch::match($rules, line($by{ipscheck_ipxe}), 1);
is_deeply($act->(@m), ['resolve ips-check - ips.lab.hps ipscheck_ipxe'], 'WARN: opens nothing (it resolves a FAIL that has become a WARN)');
@m = HPS::IssueWatch::match($rules, line($by{ipscheck_dns_ips}), 1);
is_deeply($act->(@m), ['resolve ips-check - ips.lab.hps ipscheck_dns_ips'], 'PASS: resolves');
@m = HPS::IssueWatch::match($rules, line((HPS::Monitor::ips_check_results(2, '', 'x'))[0]), 1);
is_deeply($act->(@m), ['open ips-check warning ips.lab.hps ipscheck_run'], 'the self-check that cannot run: open ips-check, warning, ipscheck_run');
@m = HPS::IssueWatch::match($rules, line($by{ipscheck_run}), 1);
is_deeply($act->(@m), ['resolve ips-check - ips.lab.hps ipscheck_run'], 'it running again resolves it');
@m = HPS::IssueWatch::match($rules, line($by{ipscheck_chrony}));
is(scalar @m, 0, 'the same line from a node\'s file: nothing');
@m = HPS::IssueWatch::match($rules, rec('hps', 'hps-monitor: host=sch-001.lab.hps check=ipscheck_chrony state=CRITICAL x'), 1);
is_deeply($act->(@m), ['open ips-check urgent sch-001.lab.hps ipscheck_chrony'], 'the rule is the monitor line\'s (host as logged); the watcher drops hosts of no cluster');

#--- end to end: bin/hps-monitor run ----------------------------------------------------------------
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/res", "$base/log");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
sub spew { open(my $fh, '>', $_[0]) or die $!; print {$fh} $_[1]; close $fh }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
spew("$base/agents.sh", "#!/bin/sh\n");
spew("$base/run.sh", "#!/bin/sh\nexit 1\n");
spew("$base/logger.sh", "#!/bin/sh\necho \"\$1 \$2\" >> '$base/logged'\n");
spew("$base/df.sh", <<'SH');
#!/bin/sh
case "$*" in
  *-i*) printf 'Filesystem Inodes IUsed IFree IUse%% Mounted on\n/dev/x 100 10 90 10%% /srv\n' ;;
  *) printf 'Filesystem 1-blocks Used Available Capacity Mounted on\n/dev/x 100 50 50 50%% /srv\n' ;;
esac
SH
my $json = result([ 'chrony', 'FAIL', 'chronyd is not running' ], [ 'ipxe', 'WARN', 'image iPXE' ], [ 'dns ips', 'PASS', 'answers' ]);
spew("$base/selfcheck-result.json", $json);
spew("$base/selfcheck.sh", "#!/bin/sh\necho \"\$*\" >> '$base/selfcheck.args'\ncat '$base/selfcheck-result.json'\nexit 1\n");
chmod 0755, map { "$base/$_" } qw(agents.sh run.sh logger.sh df.sh selfcheck.sh);
local $ENV{HPS_CONFIG_BASE}     = $base;
local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
local $ENV{HPS_MONITOR_RUN}     = "$base/run.sh";
local $ENV{HPS_MONITOR_AGENTS}  = "$base/agents.sh";
local $ENV{HPS_MONITOR_LOGGER}  = "$base/logger.sh";
local $ENV{HPS_MONITOR_DF}      = "$base/df.sh";
local $ENV{HPS_MONITOR_IPS_CHECK} = "$base/selfcheck.sh";
local $ENV{HPS_RESOURCES}       = "$base/res";
local $ENV{HPS_LOG}             = "$base/log";

my $out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
like($out, qr/^hps-monitor: host=ips\.hps\.test check=ipscheck_chrony state=CRITICAL IPS-CHECK CRITICAL - chrony: chronyd is not running$/m, 'a FAIL is a CRITICAL check of the IPS');
like($out, qr/^hps-monitor: host=ips\.hps\.test check=ipscheck_ipxe state=WARNING /m, 'a WARN is a WARNING check');
like($out, qr/^hps-monitor: host=ips\.hps\.test check=ipscheck_dns_ips state=OK /m, 'a PASS is an OK check');
like($out, qr/^hps-monitor: host=ips\.hps\.test check=ipscheck_run state=OK /m, 'the run is a check');
like($out, qr/^hps-monitor: host=ips\.hps\.test checks=6 worst=CRITICAL /m, 'the IPS summary line: two disks, the run and three results; CRITICAL');
is(slurp("$base/selfcheck.args"), "--json --no-logger\n", 'called with --json --no-logger and nothing else');
like(slurp("$base/logged"), qr/^err hps-monitor: host=ips\.hps\.test check=ipscheck_chrony state=CRITICAL /m, 'CRITICAL goes to syslog at err');

# it cannot run: an issue, not "no problems"
unlink "$base/selfcheck.args";
spew("$base/selfcheck.sh", "#!/bin/sh\necho 'hps-ips-check: function library not found' >&2\nexit 1\n");
$out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
like($out, qr/^hps-monitor: host=ips\.hps\.test check=ipscheck_run state=UNKNOWN IPS-CHECK UNKNOWN - hps-ips-check gave no result \(exit 1\): hps-ips-check: function library not found; read 0 bytes$/m, 'no result: ipscheck_run UNKNOWN with the reason and what was read');
unlike($out, qr/check=ipscheck_chrony/, '... and no other self-check line');
spew("$base/selfcheck.sh", "#!/bin/sh\nexit 127\n");
$out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
like($out, qr/check=ipscheck_run state=UNKNOWN .*exit 127\): read 0 bytes/, 'an empty answer is UNKNOWN too');
$ENV{HPS_MONITOR_IPS_CHECK} = "$base/does-not-exist";
$out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
like($out, qr/check=ipscheck_run state=UNKNOWN /, 'a self-check that is not there is UNKNOWN too');
$ENV{HPS_MONITOR_IPS_CHECK} = "$base/selfcheck.sh";
spew("$base/selfcheck.sh", "#!/bin/sh\necho \"\$*\" >> '$base/selfcheck.args'\ncat '$base/selfcheck-result.json'\n");

# a run of one named host does not run it; the key 0 turns it off; a bad value is a warning and the default
$out = `$^X $Bin/../bin/hps-monitor run --host cnh-001.hps.test 2>/dev/null`;
unlike($out, qr/ipscheck_/, 'run --host: not run');
unlink "$base/selfcheck.args";
$reg->cluster_set('lab', 'monitor_ips_check_interval_seconds', '0');
$out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
unlike($out, qr/ipscheck_/, 'key 0: not run');
ok(!-e "$base/selfcheck.args", '... and not called');
like($out, qr/^hps-monitor: host=ips\.hps\.test checks=2 worst=OK /m, '... the IPS has its two disk checks only');
$reg->cluster_set('lab', 'monitor_ips_check_interval_seconds', '30');
$out = `$^X $Bin/../bin/hps-monitor run 2>/dev/null`;
like($out, qr/^hps-monitor: monitor_ips_check_interval_seconds='30' is not 0 or 60\.\.86400; using 600$/m, 'a bad value is a warning line');
like($out, qr/check=ipscheck_chrony state=CRITICAL/, '... and the default interval runs it');

#--- the issues: opened by a FAIL, resolved when it passes, the freeze kept ---------------------------
my $logd = "$base/logs";
make_path("$logd/ips/hps");
my $now = 1_794_470_400;
my @log;
my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
my $w = HPS::IssueWatch->new(issues => $is, rules => $rules, log_dir => $logd, now => sub { $now });
my $ipsf = "$logd/ips/hps/2026-11-13.log";
sub append { my ($f, $text) = @_; open(my $fh, '>>', $f) or die "$f: $!"; print {$fh} $text; close $fh }
sub mline { my ($c) = @_; return "Nov 13 01:00:00 127.0.0.1 [ips] hps: " . HPS::Monitor::check_line('ips.hps.test', $c)->[1] . "\n" }
append($ipsf, "Nov 13 00:00:00 127.0.0.1 [ips] hps: hps-monitor: tick\n");
$w->start;
append($ipsf, mline($by{ipscheck_chrony}));
$w->poll;
my @open = grep { $_->{kind} eq 'ips-check' } $is->list;
is(scalar @open, 1, 'a FAIL line opened one ips-check issue');
is($open[0]{severity}, 'urgent', 'urgent');
like($open[0]{key}, qr/\Aips-check:ips:ipscheck_chrony\z/, 'keyed by the host and the check name');
append($ipsf, mline($by{ipscheck_chrony}));
$w->poll;
is(scalar(grep { $_->{kind} eq 'ips-check' } $is->list(all => 1)), 1, 'the same FAIL on the next run: still one issue');
append($ipsf, mline($by{ipscheck_ipxe}) . mline($by{ipscheck_dns_ips}));
$w->poll;
is(scalar(grep { $_->{kind} eq 'ips-check' } $is->list), 1, 'a WARN and a PASS of other checks open nothing and resolve nothing else');
my $id = $open[0]{id};
append($ipsf, mline({ %{ $by{ipscheck_chrony} }, state => 'OK', summary => 'IPS-CHECK OK - chrony: running, synchronised (stratum 3)' }));
$w->poll;
is($is->get($id)->{state}, 'resolved', 'the check passing resolves it');
is($is->get($id)->{resolution}{by}, 'monitor', 'by monitor');
append($ipsf, mline($by{ipscheck_chrony}));
$w->poll;
my $again = $is->find_open('ips-check:ips:ipscheck_chrony');
ok($again, 'a FAIL again opens it again');
append($ipsf, mline({ %{ $by{ipscheck_chrony} }, state => 'WARNING', summary => 'IPS-CHECK WARNING - chrony: answering NTP; chronyc cannot reach its command socket' }));
$w->poll;
is($is->get($again->{id})->{state}, 'resolved', 'a FAIL that has become a WARN is resolved');
my ($norun) = HPS::Monitor::ips_check_results(1, '', 'cannot run');
append($ipsf, mline($norun));
$w->poll;
my $nr = $is->find_open('ips-check:ips:ipscheck_run');
ok($nr, 'a self-check that cannot run is an open issue');
is($nr->{severity}, 'warning', 'warning');
append($ipsf, mline($by{ipscheck_run}));
$w->poll;
is($is->get($nr->{id})->{state}, 'resolved', 'it running again resolves it');

# frozen: the watcher writes no issue and says so; the lines wait for the thaw
my ($what) = HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => $now);
is($what, 'frozen', 'freeze');
ok(defined $w->frozen_line, 'the watcher sees the freeze');
append($ipsf, mline($by{ipscheck_chrony}));
my $before = scalar $is->list(all => 1);
my $r = eval { $w->poll; 1 };
is(scalar $is->list(all => 1), $before, 'frozen: no issue written for a FAIL line') or diag $@;
ok(!$is->find_open('ips-check:ips:ipscheck_chrony'), '... none open');
HPS::Freeze::thaw($base);

done_testing;
