#!/usr/bin/env perl
# hps-log source ADDR and hps-log sources (docs/LOGGING.md "A line from an address no host has"): rsyslog files every remote line under
# its source address, so the lines of a layer host that runs its own boot server (a host that is not in that cluster's registry) are
# kept under its address. `hps-log host HOST` does not find them; `hps-log sources` lists them as unknown and `hps-log source ADDR` reads
# them. A temp log tree and registry.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Log;

my $base = tempdir(CLEANUP => 1);
my $logd = "$base/log";
my $bin  = "$Bin/../bin/hps-log";
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->host_set('aabbccddee01', 'HOSTNAME', 'tch-001');
$reg->host_set('aabbccddee01', 'IP', '10.9.0.12');
$ENV{HPS_CONFIG_BASE}     = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";

sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} map { "$_\n" } @l; close $fh }
sub sl { my ($t, $ip, $h, $tag, $msg) = @_; return "Dec  9 $t $ip [$h] $tag: $msg" }

# a registered host, and a layer host (10.100.1.20) that this boot server does not list: the container's registry has no such host
make_path("$logd/10.9.0.12", "$logd/10.100.1.20", "$logd/ips", "$logd/not-an-address");
spew("$logd/10.9.0.12/2026-12-09.log", sl('20:00:00', '10.9.0.12', 'tch-001', 'kernel', 'booted'));
spew("$logd/10.100.1.20/2026-12-09.log",
    sl('20:49:52', '10.100.1.20', 'bsl1', 'hps-host-vm[4242]', 'vm-start: started ctrlexec-kvmhost-01'),
    sl('20:50:01', '10.100.1.20', 'bsl1', 'hps-host-vm[4242]', 'token=abcdef was set'));
spew("$logd/10.100.1.20/2026-12-08.log", sl('09:00:00', '10.100.1.20', 'bsl1', 'init[7]', 'done'));
spew("$logd/ips/2026-12-09.log", sl('20:00:00', '127.0.0.1', 'ips', 'hps', 'not a source address'));

my $log = HPS::Log->new(log_dir => $logd, registry => $reg);

# the host verb cannot find the layer host by name: the registry has no such host
{
    my $r = eval { $log->host_log('bsl1') };
    ok(!$r, 'host bsl1: the registry has no such host, so `hps-log host` finds nothing');
}

# sources
{
    my $s = $log->sources_list;
    is($s->{target}, 'sources', 'sources: target');
    is_deeply([ map { $_->{address} } @{ $s->{sources} } ], [ '10.100.1.20', '10.9.0.12' ], 'sources: only the directories named by an address, ips and the rest left out');
    my %by = map { $_->{address} => $_ } @{ $s->{sources} };
    ok($by{'10.9.0.12'}{known}, 'a registered host\'s address is known');
    is($by{'10.9.0.12'}{host}, 'tch-001', '... with its host name');
    ok(!$by{'10.100.1.20'}{known}, 'an address no host has is unknown');
    is($by{'10.100.1.20'}{newest}, '2026-12-09', '... with its newest day file');
    is($by{'10.100.1.20'}{files}, 2, '... and the number of day files');
    is($s->{unknown}, 1, 'one unknown source');
}

# source
{
    my $r = $log->source_log('10.100.1.20');
    is($r->{target}, 'source', 'source: target');
    ok(!$r->{known}, 'source: unknown');
    is($r->{count}, 3, 'source: the lines of every day file are read (kept, not dropped)');
    like(join("\n", map { $_->{message} } @{ $r->{lines} }), qr/vm-start: started ctrlexec-kvmhost-01/, 'source: the host VM line is there');
    is(scalar(grep { $_->{message} eq '[redacted]' } @{ $r->{lines} }), 1, 'source: redaction applies as for host');
    my $k = $log->source_log('10.9.0.12');
    ok($k->{known} && $k->{host} eq 'tch-001', 'source of a known address names its host');
    my $e = eval { $log->source_log('10.1.1.1'); 1 };
    ok(!$e && ref $@ && $@->kind eq 'notfound', 'source with no lines: notfound');
    $e = eval { $log->source_log('../etc'); 1 };
    ok(!$e && ref $@ && $@->kind eq 'usage', 'source with a path: usage');
    $e = eval { $log->source_log('10.1.1'); 1 };
    ok(!$e && ref $@ && $@->kind eq 'usage', 'source with a part of an address: usage');
}

# the CLI
{
    my $run = sub {
        my @args = @_;
        local $ENV{HPS_LOG} = $logd;
        my $out = "$base/out.$$";
        system("$^X $bin " . join(' ', map { "'$_'" } @args) . " > $out 2> $base/err.$$");
        open(my $fh, '<', $out) or die; local $/; my $t = <$fh>; close $fh;
        return ($? >> 8, $t);
    };
    my ($rc, $out) = $run->('sources');
    is($rc, 0, 'CLI sources: 0');
    like($out, qr/^# 2 source address\(es\), 1 unknown/m, 'CLI sources: the count of unknown ones is in the first line');
    like($out, qr/^10\.100\.1\.20\s+UNKNOWN\s+2026-12-09\s+2 day file/m, 'CLI sources: an unknown source is marked');
    like($out, qr/^10\.9\.0\.12\s+tch-001\s+/m, 'CLI sources: a known one names its host');
    ($rc, $out) = $run->('source', '10.100.1.20');
    is($rc, 0, 'CLI source: 0');
    like($out, qr/^# source 10\.100\.1\.20: UNKNOWN/m, 'CLI source: says unknown');
    like($out, qr/bsl1 hps-host-vm: vm-start: started ctrlexec-kvmhost-01/, 'CLI source: the line');
    ($rc) = $run->('source', '10.1.1.1');
    is($rc, 4, 'CLI source with no lines: 4');
    ($rc) = $run->('source');
    is($rc, 2, 'CLI source with no address: usage');
    ($rc) = $run->('sources', 'x');
    is($rc, 2, 'CLI sources with an argument: usage');
}

done_testing;
