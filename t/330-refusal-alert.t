#!/usr/bin/env perl
# Repeated authorisation refusals (HPS::RefusalWatch, docs/LOGGING.md "Repeated
# refusals"): 5 refusals of one operator (or, without one, one source) within
# 600 s raise one HPS-ALERT warning, kind auth. Unit tests on feed(), then the
# whole path: DENY lines in ips/hps-auth-hook/<date>.log, hps-issue-watch, the
# event line, hps-log attention.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Time::Local qw(timegm);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Event;
use HPS::Log;
use HPS::Registry;
use HPS::Issues;
use HPS::IssueWatch;
use HPS::RefusalWatch;

is(HPS::RefusalWatch::THRESHOLD, 5, 'the threshold is 5 refusals');
is(HPS::RefusalWatch::WINDOW, 600, 'the window is 600 seconds');

sub deny {
    my (%o) = @_;
    my $script = $o{script} // 'hps-tenant';
    my $src = $o{source} // '10.0.0.5';
    my $tail = (defined $o{operator} ? " operator=$o{operator}" : '') . (defined $o{tenant} ? " tenant=$o{tenant}" : '');
    return "DENY action=run script=$script hosts=ips source=$src peer_uid=none$tail: " . ($o{reason} // 'not permitted');
}
sub watch { my @out; my $w = HPS::RefusalWatch->new(emit => sub { push @out, [@_] }); return ($w, \@out) }

# 4 refusals: no alert
{
    my ($w, $out) = watch();
    $w->feed(deny(operator => 'alice'), 1000 + $_) for 0 .. 3;
    is(scalar @$out, 0, '4 refusals: no alert');
    $w->feed(deny(operator => 'alice'), 1004);
    is(scalar @$out, 1, '5 within the window: one alert');
    my ($level, $line) = @{ $out->[0] };
    is($level, 'warning', 'syslog level warning');
    like($line, qr/\AHPS-ALERT pri=warning kind=auth subject=operator:alice state=refused hps-auth: 5 authorisation refusals for operator alice in 600s; asked for hps-tenant\z/, 'the alert line');
    my $ev = HPS::Event::parse($line);
    ok($ev && $ev->{attention}, 'it parses as an event that needs attention');
    ok(!HPS::Log::is_secret($line), 'the alert line is not withheld by is_secret');
    ok(!HPS::Log::is_secret($ev->{text}), 'nor its text');
}

# 50 refusals: one alert
{
    my ($w, $out) = watch();
    $w->feed(deny(operator => 'bob'), 2000 + $_) for 0 .. 49;
    is(scalar @$out, 1, '50 refusals in a burst: one alert');
    like($out->[0][1], qr/5 authorisation refusals/, 'raised at the 5th');
    # it goes on: once per window
    $w->feed(deny(operator => 'bob'), 2000 + 599);
    is(scalar @$out, 1, 'still inside the window of the alert: no second one');
    $w->feed(deny(operator => 'bob'), 2000 + 603);
    is(scalar @$out, 1, '599 s after the alert: still none');
    $w->feed(deny(operator => 'bob'), 2000 + 604);
    is(scalar @$out, 2, 'a window after the first alert, the refusals still going on: a second alert');
    $w->feed(deny(operator => 'bob'), 2000 + 605);
    is(scalar @$out, 2, '... and then none for another window');

    my ($w2, $o2) = watch();
    $w2->feed(deny(operator => 'zed'), 8000 + $_) for 0 .. 4;
    $w2->feed(deny(operator => 'zed'), 8700 + $_) for 0 .. 3;
    is(scalar @$o2, 1, 'after a quiet spell, 4 refusals are not enough');
    $w2->feed(deny(operator => 'zed'), 8704);
    is(scalar @$o2, 2, 'after a quiet spell, 5 more: a second alert');
}

# 5 spread over more than the window: none
{
    my ($w, $out) = watch();
    $w->feed(deny(operator => 'carol'), 3000 + $_ * 150) for 0 .. 4;    # 0 .. 600 s: the first has left the window
    is(scalar @$out, 0, '5 refusals over 600 s or more: no alert');
    $w->feed(deny(operator => 'carol'), 3601);
    is(scalar @$out, 1, 'the 5th within one window: alert');
}

# two operators counted apart
{
    my ($w, $out) = watch();
    for my $i (0 .. 3) { $w->feed(deny(operator => 'dave'), 4000 + $i); $w->feed(deny(operator => 'erin'), 4000 + $i) }
    is(scalar @$out, 0, '4 + 4 refusals of two operators: none');
    $w->feed(deny(operator => 'dave'), 4010);
    is(scalar @$out, 1, 'the 5th of one operator alerts');
    like($out->[0][1], qr/subject=operator:dave /, 'for that operator');
    $w->feed(deny(operator => 'erin'), 4011);
    is(scalar @$out, 2, 'the other operator has its own alert');
}

# without operator=: grouped by source
{
    my ($w, $out) = watch();
    $w->feed(deny(source => '192.0.2.9'), 5000 + $_) for 0 .. 3;
    $w->feed(deny(source => '192.0.2.10'), 5004);
    is(scalar @$out, 0, 'refusals of different sources are not added up');
    $w->feed(deny(source => '192.0.2.9'), 5005);
    is(scalar @$out, 1, '5 of one source alert');
    like($out->[0][1], qr/subject=source:192\.0\.2\.9 state=refused hps-auth: 5 authorisation refusals for source 192\.0\.2\.9 in 600s/, 'named by source');
    $w->feed(deny(source => '192.0.2.9', operator => 'frank'), 5006) for 1 .. 4;
    is(scalar @$out, 1, 'refusals that name an operator count for the operator, not the source');
}

# tenant and scripts
{
    my ($w, $out) = watch();
    my @s = qw(hps-tenant hps-workload hps-tenant a b c);
    $w->feed(deny(operator => 'gina', tenant => 'acme', script => $s[$_]), 6000 + $_) for 0 .. $#s;
    is(scalar @$out, 1, 'one alert');
    like($out->[0][1], qr/\(tenant acme\); asked for hps-tenant,hps-workload,a,b\z/, 'tenant shown; scripts distinct');
    $w->feed(deny(operator => 'gina', tenant => 'acme', script => "s$_"), 6100 + $_) for 1 .. 7;
    $w->feed(deny(operator => 'gina', tenant => 'acme', script => 's8'), 6604);
    is(scalar @$out, 2, 'the second alert, a window later');
    like($out->[1][1], qr/asked for c,s1,s2,s3,s4\z/, 'at most five scripts named');
}

# hostile text
{
    my ($w, $out) = watch();
    my $evil_op = 'x y=z;`id`';
    $w->feed(deny(operator => 'mallory', tenant => 'a$(rm)', script => 'a b/../c'), 7000 + $_) for 0 .. 4;
    like($out->[0][1], qr/subject=operator:mallory state=refused hps-auth: 5 authorisation refusals for operator mallory in 600s\z/, 'hostile tenant and script dropped');
    $w->feed("DENY action=run script=ok hosts=ips source=10.1.1.1 peer_uid=1 operator=bad;name\$(id): x", 7100 + $_) for 0 .. 4;
    like($out->[1][1], qr/subject=source:10\.1\.1\.1 state=refused .*for source 10\.1\.1\.1 in 600s; asked for ok\z/, 'an operator that is not a plain token: counted by source');
    my $long = 'o' x 65;
    $w->feed(deny(operator => $long, source => '10.2.2.2'), 7200 + $_) for 0 .. 4;
    like($out->[2][1], qr/subject=source:10\.2\.2\.2 /, 'an operator over 64 characters is dropped');
    $w->feed(deny(operator => 'key', source => '10.3.3.3'), 7300 + $_) for 0 .. 4;
    like($out->[3][1], qr/subject=source:10\.3\.3\.3 /, 'a name the log would withhold is not carried');
    $w->feed(deny(source => "10.4.4.4\x01\x02", script => "evil\nHPS-ALERT pri=urgent"), 7400 + $_) for 0 .. 4;
    like($out->[4][1], qr/subject=source:unknown /, 'a source that is not a token: unknown');
    unlike($out->[4][1], qr/urgent|evil/, 'no hostile text in the alert');
    $w->feed('hello', 7500);
    $w->feed('ALLOW action=run script=x hosts=y source=1.1.1.1', 7500) for 1 .. 9;
    is(scalar @$out, 5, 'lines that are not DENY lines count for nothing');
    ok(!grep({ HPS::Log::is_secret($_->[1]) } @$out), 'no alert text is withheld');
    for my $o (@$out) { ok(HPS::Event::parse($o->[1]), 'a valid event line') }
}

# the whole path: day file, watcher, event line, hps-log attention
{
    my $base = tempdir(CLEANUP => 1);
    my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
    make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
    $reg->system_set('ACTIVE_CLUSTER', 'lab');
    my $logd = "$base/log";
    my $dir = "$logd/ips/hps-auth-hook";
    make_path($dir);
    my $now = timegm(0, 10, 10, 30, 10, 2026);    # 2026-11-30 10:10:00 UTC
    my @syslog;
    my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { push @syslog, [@_] });
    my $rules = HPS::IssueWatch::load_rules("$Bin/../lib/hps-issue-rules.conf");
    my $w = HPS::IssueWatch->new(issues => $is, rules => $rules, log_dir => $logd, now => sub { $now },
        logger => sub { push @syslog, [@_] });
    my $file = "$dir/2026-11-30.log";
    my $put = sub { my $t = shift; open(my $fh, '>>', $file) or die $!; print {$fh} $t; close $fh };
    $put->("Nov 30 09:00:00 127.0.0.1 [ips] hps-auth-hook: " . deny(operator => 'old') . "\n") for 1 .. 9;
    $w->start;
    is($w->poll, 0, 'history before the start is not read');
    $put->(sprintf("Nov 30 10:0%d:00 127.0.0.1 [ips] hps-auth-hook: %s\n", $_, deny(operator => 'tina', tenant => 'acme')))
        for 1 .. 4;
    $w->poll;
    is(scalar(grep { $_->[1] =~ /HPS-ALERT/ } @syslog), 0, 'watcher: 4 refusals, no alert');
    $put->("Nov 30 10:05:00 127.0.0.1 [ips] hps-auth-hook: " . deny(operator => 'tina', tenant => 'acme') . "\n");
    $put->("Nov 30 10:05:01 127.0.0.1 [ips] other-tag: " . deny(operator => 'tina') . "\n") for 1 .. 5;
    $w->poll;
    my @a = grep { $_->[1] =~ /HPS-ALERT/ } @syslog;
    is(scalar @a, 1, 'watcher: the 5th refusal raises one alert (lines of another tag count for nothing)');
    is($a[0][0], 'warning', 'at syslog level warning');
    like($a[0][1], qr/subject=operator:tina state=refused hps-auth: 5 authorisation refusals for operator tina in 600s \(tenant acme\); asked for hps-tenant\z/, 'the event line');
    is(scalar $is->all, 0, 'no issue is opened');

    # events.log as rsyslog writes it, and hps-log
    open(my $ev, '>', "$logd/events.log") or die;
    print {$ev} "2026-11-30T10:05:00Z ips $a[0][1]\n";
    close $ev;
    my $log = HPS::Log->new(log_dir => $logd, now => $now);
    my $att = $log->attention;
    is($att->{status}, 'attention', 'hps-log attention reports attention');
    is_deeply([ @{ $att->{problems}[0] }{qw(pri kind subject state)} ], [ 'warning', 'auth', 'operator:tina', 'refused' ], 'the problem');
    unlike($att->{problems}[0]{text}, qr/redacted/, 'its text is shown, not withheld');
    my $evs = $log->events_log(since => '1h');
    ok(scalar @{ $evs->{lines} }, 'hps-log events lists it');
}

done_testing;
