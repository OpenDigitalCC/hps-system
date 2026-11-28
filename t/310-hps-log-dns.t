#!/usr/bin/env perl
# hps-log dns (docs/LOGGING.md): the DNS query log of the IPS, ips/dnsmasq/<date>.log.
# The filters, --outside (names outside the cluster's own domain), the redaction and
# the exit codes. A temp log tree; the module takes the domain, the CLI reads none
# from a bare registry (so --outside there says it cannot tell).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Log;

my $base = tempdir(CLEANUP => 1);
my $logd = "$base/log";
my $bin  = "$Bin/../bin/hps-log";
$ENV{HPS_CONFIG_BASE}     = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";

sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} map { "$_\n" } @l; close $fh }
sub dl { my ($t, $msg) = @_; return "Nov 28 $t 127.0.0.1 [ips] dnsmasq[41]: $msg" }

#--- the name and the domain test ---------------------------------------------------------
is(scalar HPS::Log::dns_name('query[A] example.org from 10.15.0.12'), 'example.org', 'dns_name: a query');
is(scalar HPS::Log::dns_name('reply Example.ORG. is NXDOMAIN'), 'example.org', 'dns_name: an answer, lower case, no final dot');
is(scalar HPS::Log::dns_name('config ag1-sch-001.ag1.hps is 10.15.0.10'), 'ag1-sch-001.ag1.hps', 'dns_name: a config line');
is(scalar HPS::Log::dns_name('started, version 2.90 cachesize 150'), undef, 'dns_name: a line with no name');
is(scalar HPS::Log::dns_name('read /srv/hps/addn-hosts - 4 names'), undef, 'dns_name: a read line');

my $d = 'ag1.hps';
ok(!HPS::Log::dns_outside('ag1.hps', $d), 'the domain itself is inside');
ok(!HPS::Log::dns_outside('ips.ag1.hps', $d), 'a name in the domain is inside');
ok(!HPS::Log::dns_outside('ips', $d), 'a name of one label is inside');
ok(HPS::Log::dns_outside('example.org', $d), 'another domain is outside');
ok(HPS::Log::dns_outside('ips.ag1.hps.example.org', $d), 'the domain inside another name is outside');
ok(HPS::Log::dns_outside('xag1.hps', $d), 'a name that only ends in the same letters is outside');
ok(!HPS::Log::dns_outside('12.0.15.10.in-addr.arpa', $d), 'the reverse name of a 10/8 address is inside');
ok(!HPS::Log::dns_outside('5.1.168.192.in-addr.arpa', $d), 'the reverse name of a 192.168/16 address is inside');
ok(!HPS::Log::dns_outside('9.20.172.in-addr.arpa', $d), 'a 172.20 reverse zone is inside');
ok(HPS::Log::dns_outside('8.8.8.8.in-addr.arpa', $d), 'the reverse name of a public address is outside');
ok(HPS::Log::dns_outside('9.32.172.in-addr.arpa', $d), '172.32 is not private');
ok(HPS::Log::dns_outside('control.example.invalid', ''), 'with no domain set every dotted name is outside');
ok(HPS::Log::dns_outside('ips.ag1.hps', undef), 'with no domain known a dotted name is outside');

#--- a log tree ----------------------------------------------------------------------------
make_path("$logd/ips/dnsmasq");
spew("$logd/ips/dnsmasq/2026-11-27.log",
    'Nov 27 23:00:00 127.0.0.1 [ips] dnsmasq[41]: query[A] old.example.org from 10.15.0.20',
);
spew("$logd/ips/dnsmasq/2026-11-28.log",
    dl('08:00:00', 'started, version 2.90 cachesize 150'),
    dl('08:00:01', 'query[A] ag1-sch-001.ag1.hps from 10.15.0.10'),
    dl('08:00:01', 'config ag1-sch-001.ag1.hps is 10.15.0.10'),
    dl('08:00:02', 'query[A] ips from 10.15.0.10'),
    dl('08:00:03', 'query[PTR] 10.0.15.10.in-addr.arpa from 10.15.0.10'),
    dl('08:01:00', 'query[A] control.example.invalid from 10.15.0.12'),
    dl('08:01:00', 'reply control.example.invalid is NXDOMAIN'),
    dl('08:02:00', 'query[AAAA] pool.ntp.org from 10.15.0.11'),
    dl('08:02:00', 'reply pool.ntp.org is <REFUSED>'),
    dl('08:03:00', 'query[A] key.example.net from 10.15.0.12'),
    dl('08:04:00', 'query[PTR] 8.8.8.8.in-addr.arpa from 10.15.0.12'),
);

my $log = HPS::Log->new(log_dir => $logd, domain => $d, now => 1795900000);    # a time after the lines: --since is not used
my $r = $log->dns_log(lines => 100);
is($r->{target}, 'dns', 'dns: the target');
is($r->{count}, 12, 'dns: every line of both days, newest last');
is($r->{lines}[0]{message}, 'query[A] old.example.org from 10.15.0.20', 'dns: the older day comes first');
is($r->{lines}[-1]{message}, 'query[PTR] 8.8.8.8.in-addr.arpa from 10.15.0.12', 'dns: the newest line comes last');
is_deeply($r->{sources}, ['ips/dnsmasq'], 'dns: one source');
ok(!$r->{outside}, 'dns: outside is false without the option');
is($r->{lines}[1]{tag}, 'dnsmasq', 'dns: the tag is dnsmasq');

my $o = $log->dns_log(lines => 100, outside => 1);
ok($o->{outside}, 'outside: flagged');
is($o->{domain}, $d, 'outside: names the domain it used');
is_deeply([ map { $_->{message} } @{ $o->{lines} } ], [
    'query[A] old.example.org from 10.15.0.20',
    'query[A] control.example.invalid from 10.15.0.12',
    'reply control.example.invalid is NXDOMAIN',
    'query[AAAA] pool.ntp.org from 10.15.0.11',
    'reply pool.ntp.org is <REFUSED>',
    '[redacted]',
    'query[PTR] 8.8.8.8.in-addr.arpa from 10.15.0.12',
], 'outside: the queries and answers for names outside ag1.hps, nothing of the cluster, a withheld line shown as redacted');
is($o->{redacted}, 1, 'outside: the withheld line (the word key) is counted');
is($o->{lines}[4]{level}, 'error', 'outside: a refused answer reads as an error');

my $g = $log->dns_log(lines => 100, outside => 1, grep => '10.15.0.12');
is($g->{count}, 2, 'outside with --grep: the client address is in the query lines (its answers carry none, and the withheld line shows no address)');
my $e = $log->dns_log(lines => 100, outside => 1, min_level => 'error');
is_deeply([ map { $_->{message} } @{ $e->{lines} } ], ['reply pool.ntp.org is <REFUSED>'], 'outside with --min-level error: the refused answer');
my $n = $log->dns_log(lines => 2);
is($n->{count}, 2, 'dns --lines: the newest two');
is($n->{lines}[1]{message}, 'query[PTR] 8.8.8.8.in-addr.arpa from 10.15.0.12', 'dns --lines: the newest is last');

my $none = HPS::Log->new(log_dir => "$base/empty", domain => $d)->dns_log(outside => 1);
is($none->{count}, 0, 'no dnsmasq directory: no lines');
is_deeply($none->{sources}, [], 'no dnsmasq directory: no source');

my $unk = HPS::Log->new(log_dir => $logd, domain => undef);
my $ok = eval { $unk->dns_log(outside => 1); 1 };
my $ex = $@;
ok(!$ok && ref $ex && $ex->kind eq 'failed', '--outside with no readable domain fails, never lists everything or nothing');
like(ref $ex ? $ex->message : '', qr/cannot be read/, '... and says why');
ok(eval { $unk->dns_log(lines => 5); 1 }, 'without --outside the domain is not needed');

#--- the CLI -------------------------------------------------------------------------------
sub run {
    my @args = @_;
    local $ENV{HPS_LOG} = $logd;
    my $out = "$base/out.$$";
    my $err = "$base/err.$$";
    system("$^X $bin " . join(' ', map { "'$_'" } @args) . " > $out 2> $err");
    my $rc = $? >> 8;
    my ($o, $er) = map { open(my $fh, '<', $_) or return ''; local $/; my $t = <$fh>; $t } ($out, $err);
    return ($rc, $o, $er);
}

my ($rc, $out, $err) = run('dns', '--lines', '3');
is($rc, 0, 'cli dns: exit 0');
like($out, qr/dnsmasq: query\[PTR\] 8\.8\.8\.8\.in-addr\.arpa from 10\.15\.0\.12\n\z/, 'cli dns: the lines in the common form');
unlike($out, qr/old\.example/, 'cli dns --lines 3: only the newest');

($rc, $out) = run('dns', '--json', '--grep', 'pool.ntp.org');
is($rc, 0, 'cli dns --json: exit 0');
my $j = decode_json($out);
is($j->{count}, 2, 'cli dns --json: the two lines of one name');
is($j->{grep}, 'pool.ntp.org', 'cli dns --json: the filter is echoed');

($rc, $out, $err) = run('dns', '--outside');
is($rc, 1, 'cli dns --outside with no registry domain: exit 1');
like($err, qr/cluster DNS domain cannot be read|names outside it/, 'cli dns --outside: says it cannot tell');

($rc, $out, $err) = run('ips', '--outside');
is($rc, 2, 'cli: --outside belongs to dns only (usage)');
like($err, qr/--outside is an option of dns only/, 'cli: ... and says so');
($rc) = run('dns', 'extra');
is($rc, 2, 'cli dns with an argument: usage');
($rc) = run('dns', '--grep', 'two words');
is($rc, 2, 'cli dns --grep with a space: usage');

done_testing;
