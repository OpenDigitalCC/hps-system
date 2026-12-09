#!/usr/bin/env perl
# A host whose agent answers that it has no nagios-check ("script not permitted: not in scripts.conf", lab 2026-12-08,
# the bootstrap-layer host bsltest-1) is reachable and NOT MONITORED, never UNREACHABLE: the reply parser, the host
# line, the throttle, the event marker, hps-metrics (last, series, the CLI text and JSON), the issue rules and the
# monitor's own run.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use POSIX qw(strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Monitor;
use HPS::Metrics;
use HPS::Event;
use HPS::IssueWatch;

my $PERMITTED = 'nagios-check is not permitted on this host';
my $INSTALLED = 'nagios-check is not installed on this host';

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} @l; close $fh }

#--- parse_reply: the wordings --------------------------------------------------------------
sub cejson { my ($r) = @_; return encode_json({ ok => JSON::PP::true, results => [$r] }) }

# the reply seen on the lab: ctrl-exec-cli's result with the agent's refusal as the error, exit -1
is_deeply(HPS::Monitor::parse_reply(0, cejson({ host => 'bsltest-1.lab.hps', exit => -1, error => 'script not permitted: not in scripts.conf' })),
    { not_monitored => $PERMITTED }, 'the lab reply (error of the result): not monitored, not permitted');
is_deeply(HPS::Monitor::parse_reply(0, cejson({ exit => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" })),
    { not_monitored => $PERMITTED }, 'the refusal on stderr of the result');
is_deeply(HPS::Monitor::parse_reply(0, encode_json({ ok => JSON::PP::false, error => 'script not permitted: nagios-check not in scripts.conf' })),
    { not_monitored => $PERMITTED }, 'the refusal as the error of the whole reply');
is_deeply(HPS::Monitor::parse_reply(1, '', "hps-run: script not permitted: not in scripts.conf\n"),
    { not_monitored => $PERMITTED }, 'the refusal on the runner\'s stderr');
for my $w ("ctrl-exec: script 'nagios-check' is not allowed", 'script nagios-check not allowlisted', 'unknown script nagios-check',
           'no such script nagios-check', "script 'nagios-check' not found") {
    is_deeply(HPS::Monitor::parse_reply(0, cejson({ exit => 1, stderr => $w })), { not_monitored => $PERMITTED }, "other runners' wording: $w");
}
is_deeply(HPS::Monitor::parse_reply(0, cejson({ exit => 3, stdout => '', stderr => "nagios-check: /run/hps/nagios-check is not there: the node's role step has not set up the monitoring checks\n" })),
    { not_monitored => $INSTALLED }, 'the bundle action\'s own "is not there": not installed');
is_deeply(HPS::Monitor::parse_reply(0, cejson({ exit => 127, stderr => 'nagios-check: No such file or directory' })),
    { not_monitored => $INSTALLED }, 'nagios-check: no such file: not installed');

# what stays unreachable
for my $case ([ 'a timeout', 124, '', '' ], [ 'no registered agent', 4, '', 'hps-run: no registered agent for x' ],
              [ 'a host that does not resolve', 1, '', 'hps-run: host not found' ]) {
    my ($name, $rc, $out, $err) = @$case;
    my $r = HPS::Monitor::parse_reply($rc, $out, $err);
    ok(defined $r->{unreachable} && !exists $r->{not_monitored}, "still unreachable: $name");
}
ok(defined HPS::Monitor::parse_reply(0, 'not json')->{unreachable}, 'still unreachable: an unreadable reply');
ok(defined HPS::Monitor::parse_reply(0, cejson({ exit => 1, stderr => 'connection refused' }))->{unreachable}, 'still unreachable: another error');
ok(ref HPS::Monitor::parse_reply(0, cejson({ exit => 0, stdout => encode_json({ checks => [] }) }))->{checks} eq 'ARRAY', 'a good reply is still checks');
is(HPS::Monitor::not_monitored_reason(undef), undef, 'no text: no reason');

#--- the host line ------------------------------------------------------------------------
my @l = HPS::Monitor::host_lines('bsltest-1.lab.hps', { not_monitored => $PERMITTED }, 1.2);
is_deeply(\@l, [ [ 'info', "hps-monitor: host=bsltest-1.lab.hps state=NOT_MONITORED $PERMITTED" ] ], 'host_lines: one info line');
is(HPS::Monitor::priority('NOT_MONITORED'), 'info', 'priority: info');
my $regraded = HPS::Monitor::regrade({ not_monitored => $PERMITTED }, 80, 90);
is($regraded->{not_monitored}, $PERMITTED, 'regrade leaves it alone');

#--- the event marker ---------------------------------------------------------------------
my $pair = HPS::Monitor::mark($l[0]);
is($pair->[0], 'info', 'mark: syslog level info');
is($pair->[1], "HPS-EVENT pri=info kind=monitor subject=bsltest-1.lab.hps state=not-monitored hps-monitor: host=bsltest-1.lab.hps state=NOT_MONITORED $PERMITTED",
    'mark: an info event, state not-monitored');
my $e = HPS::Event::parse($pair->[1]);
is_deeply([ @$e{qw(pri kind subject state class attention)} ], [ 'info', 'monitor', 'bsltest-1.lab.hps', 'not-monitored', 'clearing', 0 ],
    'the event is not an attention line and not a standing problem');
ok(!HPS::Event::needs_attention('info'), 'no HPS-ALERT');

#--- throttle: once, then at the slow repeat; the unreachable memo is cleared ---------------------
{
    my %memo;
    my $n = sub { my @r = HPS::Monitor::throttle(@_); scalar @r };
    my $nm = \@l;
    is($n->(\%memo, 'h', $nm, 1000), 1, 'first: logged');
    is($n->(\%memo, 'h', $nm, 1030), 0, '30 s later: not logged');
    is($n->(\%memo, 'h', $nm, 1599), 0, 'within 600 s: not logged');
    is($n->(\%memo, 'h', $nm, 1600), 1, 'at 600 s: logged again');
    is($n->(\%memo, 'h', $nm, 1630, 120), 0, 'the interval is the caller\'s (120 s: 30 s after is quiet)');
    is($n->(\%memo, 'h', $nm, 1721, 120), 1, 'and 121 s after the last log it is due');
    ok(!$memo{h}, 'it holds no unreachable memo');
    is(HPS::Monitor::skip_call(\%memo, 'h', 1730), 0, 'the host is called every tick');

    # unreachable, then not monitored: the memo is dropped, the issue is cleared by a REACHABLE line first
    my %m2;
    my $u = [ [ 'err', 'hps-monitor: host=h state=UNREACHABLE no route' ] ];
    HPS::Monitor::throttle(\%m2, 'h', $u, 1000);
    ok($m2{h}{since}, 'unreachable memo held');
    my @r = HPS::Monitor::throttle(\%m2, 'h', $nm, 1660);
    is(scalar @r, 2, 'then not monitored: REACHABLE, then the new state');
    is($r[0][1], 'hps-monitor: host=h state=REACHABLE after 660s unreachable', 'the REACHABLE line names the time');
    like($r[1][1], qr/state=NOT_MONITORED/, 'the not monitored line follows');
    ok(!$m2{h}, 'the unreachable memo is cleared');
    is(HPS::Monitor::skip_call(\%m2, 'h', 1661), 0, 'so the host is not skipped');

    # not monitored, then reachable with checks: the memo is forgotten, the lines pass unchanged
    my $ok = [ [ 'info', 'hps-monitor: host=h checks=1 worst=OK duration=0.1' ] ];
    is($n->(\%memo, 'h', $ok, 1800), 1, 'checks again: lines unchanged');
    ok(!exists $memo{'notmon:h'}, 'the not monitored memo is gone');
    is($n->(\%memo, 'h', $nm, 1810), 1, 'and a later not monitored is logged at once');

    # not monitored, then unreachable: logged as unreachable at once
    is($n->(\%memo, 'h', $u, 1820), 1, 'unreachable after not monitored: logged');
    ok($memo{h}{since}, 'and held as unreachable');
}

#--- hps-metrics: last, series, CLI --------------------------------------------------------
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
$reg->cluster_set('lab', 'monitor_ips_check_interval_seconds', '0');    # the self-check has its own test (t/570-monitor-ips-check.t)
$reg->host_set('525400bc034f', 'HOSTNAME', 'bsltest-1');
$reg->host_set('aabbccddee01', 'HOSTNAME', 'sch-001');
$reg->host_set('aabbccddee02', 'HOSTNAME', 'tch-001');

my $now = 1_800_000_000;
sub iso { strftime('%Y-%m-%dT%H:%M:%S', gmtime $_[0]) . '.123456+00:00' }
sub ev  { my ($t, $msg) = @_; return iso($t) . " metric ips hps: $msg\n" }
my $mark = sub { HPS::Monitor::mark([ 'info', $_[0] ])->[1] };

is_deeply(HPS::Metrics::parse_message('hps-monitor: host=a.hps.test state=NOT_MONITORED ' . $PERMITTED),
    { kind => 'not_monitored', host => 'a.hps.test', text => $PERMITTED }, 'parse_message: not monitored');
is(HPS::Metrics::parse_message($mark->("hps-monitor: host=a.hps.test state=NOT_MONITORED $PERMITTED"))->{kind}, 'not_monitored', 'parse_message: the marked line too');

my $logd = "$base/log";
make_path($logd);
spew("$logd/metrics.log",
    ev($now - 100, "hps-monitor: host=sch-001.hps.test check=cpu state=OK CPU OK | busy=10%"),
    ev($now - 100, "hps-monitor: host=sch-001.hps.test checks=1 worst=OK duration=1.0"),
    # bsltest-1: unreachable before (the old reading), then not monitored
    ev($now - 400, 'hps-monitor: host=bsltest-1.hps.test state=UNREACHABLE script not permitted: not in scripts.conf'),
    ev($now - 60, $mark->("hps-monitor: host=bsltest-1.hps.test state=NOT_MONITORED $PERMITTED")),
    # tch-001: not monitored, then it answers: its run wins
    ev($now - 300, "hps-monitor: host=tch-001.hps.test state=NOT_MONITORED $PERMITTED"),
    ev($now - 50, "hps-monitor: host=tch-001.hps.test check=cpu state=OK CPU OK | busy=5%"),
    ev($now - 50, "hps-monitor: host=tch-001.hps.test checks=1 worst=OK duration=1.0"));
my $mx = HPS::Metrics->new(log_dir => $logd, registry => $reg, now => $now, last_window => 900);
my %by = map { $_->{host} => $_ } @{ $mx->latest('all')->{hosts} };
my $b = $by{'bsltest-1.hps.test'};
is($b->{worst}, 'NOT_MONITORED', 'latest: worst NOT_MONITORED (the newer line beats the older UNREACHABLE)');
is($b->{not_monitored}, $PERMITTED, 'latest: the reason');
is($b->{not_monitored_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($now - 60)), 'latest: when');
ok(!exists $b->{unreachable} && !exists $b->{unreachable_at}, 'latest: no unreachable key (a reader of it reads the host as answering)');
is($b->{mac}, '525400bc034f', 'latest: its MAC');
is($b->{time}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($now - 60)), 'latest: its time');
is_deeply($b->{checks}, [], 'latest: no checks');
is($by{'tch-001.hps.test'}{worst}, 'OK', 'latest: a host that answered after it was not monitored is OK');
ok(!exists $by{'tch-001.hps.test'}{not_monitored}, 'latest: and carries no not_monitored');
ok(!exists $by{'sch-001.hps.test'}{not_monitored}, 'latest: a normal host carries none');

# the other way round: unreachable newer than not monitored
spew("$logd/metrics.log",
    ev($now - 300, "hps-monitor: host=bsltest-1.hps.test state=NOT_MONITORED $PERMITTED"),
    ev($now - 30, 'hps-monitor: host=bsltest-1.hps.test state=UNREACHABLE timed out'));
my $u = $mx->latest('bsltest-1')->{hosts}[0];
is($u->{worst}, 'UNREACHABLE', 'latest: a newer UNREACHABLE wins over an older not monitored');
ok(!exists $u->{not_monitored}, 'latest: and it is not both');

spew("$logd/metrics.log", ev($now - 3000, "hps-monitor: host=bsltest-1.hps.test state=NOT_MONITORED $PERMITTED"),
    ev($now - 60, "hps-monitor: host=bsltest-1.hps.test state=NOT_MONITORED $PERMITTED"));
my $step = 300;
my $s = $mx->series('bsltest-1', hours => 1, step => $step);
my @st = grep { defined } @{ $s->{state}{_host} };
is_deeply(\@st, [ ('NOT_MONITORED') x 2 ], 'series: the host state is NOT_MONITORED in each bucket that has the line');

{
    local $ENV{HPS_LOG} = $logd;
    local $ENV{HPS_CONFIG_BASE} = $base;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
    my $bin = "$Bin/../bin/hps-metrics";
    my $run = sub { my $out = qx{$^X $bin @_ 2>&1}; return ($? >> 8, $out) };
    # the CLI reads the real clock: write lines for it
    my $t = time;
    spew("$logd/metrics.log", ev($t - 60, "hps-monitor: host=bsltest-1.hps.test state=NOT_MONITORED $PERMITTED"));
    my ($rc, $out) = $run->('last', 'bsltest-1');
    is($rc, 0, 'cli: last exits 0');
    like($out, qr/^bsltest-1\.hps\.test \(525400bc034f\) \S+ NOT_MONITORED compound -%$/m, 'cli: the host line says NOT_MONITORED');
    like($out, qr/^  NOT MONITORED: \Q$PERMITTED\E$/m, 'cli: NOT MONITORED: nagios-check is not permitted on this host');
    unlike($out, qr/unreachable/i, 'cli: nothing says unreachable');
    ($rc, $out) = $run->('last', 'bsltest-1', '--json');
    my $d = eval { decode_json($out) };
    is($d->{hosts}[0]{worst}, 'NOT_MONITORED', 'cli json: worst');
    is($d->{hosts}[0]{not_monitored}, $PERMITTED, 'cli json: not_monitored');
    like($d->{hosts}[0]{not_monitored_at}, qr/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/, 'cli json: not_monitored_at');
    ok(!exists $d->{hosts}[0]{unreachable}, 'cli json: no unreachable');
}

#--- the issue rules ---------------------------------------------------------------------------
my $rules = HPS::IssueWatch::load_rules("$Bin/../lib/hps-issue-rules.conf");
my $rec = sub { return { host => 'ips.hps.test', tag => 'hps', message => $_[0] } };
my $act = sub { return [ map { join ' ', @{$_}{qw(action kind)}, $_->{fields}{host} } @_ ] };
my @m = HPS::IssueWatch::match($rules, $rec->($pair->[1]), 1);
is_deeply($act->(@m), ['resolve unreachable bsltest-1.lab.hps'], 'the not monitored line resolves unreachable and opens nothing');
@m = HPS::IssueWatch::match($rules, $rec->($pair->[1]));
is(scalar @m, 0, 'from a node\'s file: nothing');
@m = HPS::IssueWatch::match($rules, $rec->("hps-monitor: host=bsltest-1.lab.hps state=NOT_MONITORED $PERMITTED"), 1);
is(scalar @m, 0, 'the bare line (no marker) matches no rule');

#--- the monitor's own run ----------------------------------------------------------------------
{
    my $b2 = tempdir(CLEANUP => 1);
    my $r2 = HPS::Registry->new(config_base => $b2, system_registry => "$b2/system.db");
    make_path("$b2/clusters/lab/cluster.db", "$b2/clusters/lab/hosts", "$b2/replies", "$b2/res", "$b2/hpslog");
    $r2->system_set('ACTIVE_CLUSTER', 'lab');
    $r2->cluster_set('lab', 'network_dns_domain', 'lab.hps');
    $r2->cluster_set('lab', 'monitor_ips_check_interval_seconds', '0');    # the self-check has its own test (t/570-monitor-ips-check.t)
    $r2->host_set('525400bc034f', 'HOSTNAME', 'bsltest-1');
    local $ENV{HPS_CONFIG_BASE} = $b2;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$b2/system.db";
    spew("$b2/replies/bsltest-1.lab.hps", cejson({ host => 'bsltest-1.lab.hps', exit => -1, error => 'script not permitted: not in scripts.conf' }) . "\n");
    spew("$b2/hps-run.sh", "#!/bin/sh\nhost=\$2\ncat '$b2/replies/'\"\$host\"\nexit 0\n");
    spew("$b2/agents.sh", "#!/bin/sh\nprintf '%s\\n' bsltest-1.lab.hps\n");
    spew("$b2/logger.sh", "#!/bin/sh\necho \"\$1 \$2\" >> '$b2/log'\n");
    spew("$b2/df.sh", "#!/bin/sh\nprintf 'Filesystem 1-blocks Used Available Capacity Mounted\\n/dev/x 1000 400 600 40%% /srv\\n'\n");
    chmod 0755, "$b2/hps-run.sh", "$b2/agents.sh", "$b2/logger.sh", "$b2/df.sh";
    local $ENV{HPS_MONITOR_RUN}    = "$b2/hps-run.sh";
    local $ENV{HPS_MONITOR_AGENTS} = "$b2/agents.sh";
    local $ENV{HPS_MONITOR_LOGGER} = "$b2/logger.sh";
    local $ENV{HPS_MONITOR_DF}     = "$b2/df.sh";
    local $ENV{HPS_RESOURCES}      = "$b2/res";
    local $ENV{HPS_LOG}            = "$b2/hpslog";
    my $out = qx{$^X $Bin/../bin/hps-monitor run 2>/dev/null};
    is($? >> 8, 0, 'hps-monitor run exits 0');
    my @lines = split /\n/, $out;
    is($lines[0], "HPS-EVENT pri=info kind=monitor subject=bsltest-1.lab.hps state=not-monitored hps-monitor: host=bsltest-1.lab.hps state=NOT_MONITORED $PERMITTED",
        'run: the host\'s line is the not monitored event');
    unlike($out, qr/UNREACHABLE/, 'run: nothing says UNREACHABLE');
    like(slurp("$b2/log"), qr/\Ainfo HPS-EVENT pri=info kind=monitor subject=bsltest-1\.lab\.hps state=not-monitored /, 'run: logged at info');
    unlike(slurp("$b2/log"), qr/warning|err /, 'run: no warning or error line for the host');
}

done_testing;
