#!/usr/bin/env perl
# hps-metrics usage (docs/MONITORING.md "Usage"): one answer for the whole cluster from a
# single scan of the log: guests with their workload, project and tenant, each host's own
# share, the totals, the nested machines counted once, a host with no total for a resource,
# an unreachable host, bucket alignment, the usage errors, the text output, and the size of
# the answer for 64 guests over 1440 buckets. A temp log tree and registry.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use POSIX qw(floor strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Metrics;

my $GIB = 1073741824;
my $base = tempdir(CLEANUP => 1);
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/clusters/lab/workloads", "$base/log", "$base/log64");
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'hps.test');
my %mac = (sch => 'aabbccddee01', t3 => 'aabbccddee03', t4 => 'aabbccddee04', cnh => 'aabbccddee05', t9 => 'aabbccddee09');
$reg->host_set($mac{sch}, 'HOSTNAME', 'sch-001');
$reg->host_set($mac{t3},  'HOSTNAME', 'tch-003');
$reg->host_set($mac{t4},  'HOSTNAME', 'tch-004');
$reg->host_set($mac{cnh}, 'HOSTNAME', 'cnh-001');
$reg->host_set($mac{t9},  'HOSTNAME', 'tch-009');
$reg->host_set($mac{sch}, 'TYPE', 'SCH');
$reg->host_set($mac{t3},  'TYPE', 'TCH');
$reg->host_set($mac{t4},  'TYPE', 'TCH');
$reg->host_set($mac{cnh}, 'TYPE', 'CNH');

# the workloads: a record names its VMs; the definition names the project; web-1's has none beyond that
$reg->cluster_set('lab', 'workload_aidev-build', { state => 'running', tenant => 'aidev', vms => { 'aidev-build' => { state => 'running', macs => ['52:54:00:aa:01:01'] } } });
$reg->cluster_set('lab', 'workload_web', { state => 'running', tenant => 'acme', vms => { 'web-1' => { state => 'running', macs => ['52:54:00:aa:01:02'] } } });
$reg->cluster_set('lab', 'workload_cnh-lab', { state => 'running', vms => { 'cnh-001' => { state => 'running', macs => ['aa:bb:cc:dd:ee:05'] } } });
for my $d ([ 'aidev-build', 'lazysite' ], [ 'web', 'shop' ]) {
    open(my $fh, '>', "$base/clusters/lab/workloads/$d->[0].json") or die;
    print {$fh} encode_json({ name => $d->[0], project => $d->[1] });
    close $fh;
}

my $T = floor(time / 60) * 60 - 300;    # a minute boundary five minutes back; the clock of the module is T + 30
my $NOW = $T + 30;
my @lines;
sub ev { my ($t, $msg) = @_; push @lines, [ $t, strftime('%Y-%m-%dT%H:%M:%S', gmtime $t) . ".1+00:00 metric ips hps: hps-monitor: $msg" ] }
sub run {
    my ($t, $host, @checks) = @_;
    ev($t, "host=$host.hps.test check=$_->[0] state=OK $_->[0] OK $_->[1]") for @checks;
    ev($t, "host=$host.hps.test checks=" . scalar(@checks) . ' worst=OK');
}
sub guest {
    my ($vm, $cpu, $rss, $mem, $vcpus, $rd, $wr, $rx, $tx) = @_;
    return "${vm}_cpu_pct=$cpu ${vm}_rss=$rss ${vm}_mem=$mem ${vm}_vcpus=$vcpus ${vm}_rd_Bps=$rd ${vm}_wr_Bps=$wr ${vm}_rx_Bps=$rx ${vm}_tx_Bps=$tx";
}
sub flush {
    my ($file) = @_;
    open(my $fh, '>', $file) or die;
    print {$fh} $_->[1], "\n" for sort { $a->[0] <=> $b->[0] } @lines;
    close $fh;
    @lines = ();
}

# tch-003: a compute host (12 cpus, 60 GiB) with a guest and a nested host (cnh-001)
for my $r ([ $T - 120, 100 ], [ $T + 10, 200 ]) {
    my ($t, $cpu) = @$r;
    run($t, 'tch-003',
        [ cpu    => '- 50.0% busy | busy=50.0%;80;90;0;100 cpus=12' ],
        [ mem    => '- 40% available (24.0 GiB of 60.0 GiB) | available=24576MB available_pct=40%' ],
        [ diskio => '| sda_rd_Bps=1000 sda_wr_Bps=2000 sda_busy=5%' ],
        [ net    => '| eth0_rx_Bps=500 eth0_tx_Bps=700' ],
        [ vms    => '| vms=2 ' . guest('aidev-build', $cpu, 8 * $GIB, 12 * $GIB, 6, 100, 900, 10, 20) . ' ' . guest('cnh-001', 100, 4 * $GIB, 8 * $GIB, 4, 0, 500, 100, 100) ]);
    # cnh-001: a host of its own, nested in tch-003, with a guest of its own and no diskio or net check
    run($t, 'cnh-001',
        [ cpu => '| busy=25.0%;80;90;0;100 cpus=4' ],
        [ mem => '| available=4096MB available_pct=50%' ],
        [ vms => '| vms=1 ' . guest('inner-web', 50, 1 * $GIB, 2 * $GIB, 2, 0, 0, 0, 0) ]);
    run($t, 'sch-001',
        [ cpu => '| busy=20.0%;80;90;0;100 cpus=4' ],
        [ mem => '| available=4096MB available_pct=25%' ]);
}
# tch-004: no memory total; two samples in one bucket (the max is kept); a guest that stopped; a guest no workload names
for my $r ([ $T - 120, 50, 1 ], [ $T - 100, 150, 1 ], [ $T + 10, 30, 0 ]) {
    my ($t, $cpu, $old) = @$r;
    run($t, 'tch-004',
        [ cpu    => '| busy=10.0%;80;90;0;100 cpus=8' ],
        [ mem    => '| available_pct=70%' ],
        [ diskio => '| sda_rd_Bps=300 sda_wr_Bps=700 sda_busy=1%' ],
        [ net    => '| eth0_rx_Bps=1000 eth0_tx_Bps=1000' ],
        [ vms    => '| vms=3 ' . guest('web-1', $cpu, 1 * $GIB, 2 * $GIB, 2, 100, 100, 100, 200) . ' ' . guest('ghost', 20, 2 * $GIB, 4 * $GIB, 1, 50, 50, 0, 0)
                   . ($old ? ' ' . guest('retired-1', 500, 1 * $GIB, 2 * $GIB, 1, 0, 0, 0, 0) : '') ]);
}
# tch-009 answered before and now does not
run($T - 120, 'tch-009', [ cpu => '| busy=90.0%;80;90;0;100 cpus=4' ]);
ev($T + 10, 'host=tch-009.hps.test state=UNREACHABLE no answer');
# a host of another cluster, forwarded: left out
ev($T + 10, 'host=zzz.other.test check=cpu state=OK CPU OK | busy=99.0% cpus=4');
flush("$base/log/metrics.log");

my $m = HPS::Metrics->new(log_dir => "$base/log", registry => $reg, now => $NOW, domain => 'hps.test');
my $u = $m->cluster_usage();

#--- the grid ---------------------------------------------------------------------------
is($u->{cluster}, 'lab', 'cluster');
is($u->{hours}, 1, 'default window: 1 h');
is($u->{step}, 60, 'default bucket: 60 s');
is(scalar @{ $u->{t} }, 60, '60 buckets');
is($u->{t}[59], $T, 'the last bucket holds now and starts on a step boundary');
is($u->{start}, $T - 59 * 60, 'start is the first bucket');
ok(!(grep { $_ % 60 } @{ $u->{t} }), 'every bucket start is a multiple of the step');
is($u->{generated_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $NOW), 'generated_at');

#--- hosts ------------------------------------------------------------------------------
my %host = map { $_->{name} => $_ } @{ $u->{hosts} };
is_deeply([ sort keys %host ], [qw(cnh-001 sch-001 tch-003 tch-004 tch-009)], 'hosts: own hosts only, the foreign one is left out');
is($host{'tch-003'}{cores}, 12, 'host cores from the cpu check');
is($host{'tch-003'}{mem_total_bytes}, 60 * $GIB, 'host memory total from the mem text');
is($host{'tch-003'}{type}, 'TCH', 'host type from the registry');
is($host{'tch-003'}{mac}, $mac{t3}, 'host mac');
is($host{'tch-003'}{state}, 'OK', 'host state');
is($host{'tch-003'}{sampled_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($T + 10)), 'host sampled_at is its newest line');
is($host{'sch-001'}{mem_total_bytes}, 16384 * 1048576, 'a total derived from available / available_pct when the text has none');
is($host{'tch-004'}{mem_total_bytes}, undef, 'a host with no memory total: null');
ok(exists $host{'tch-004'}{guest_cores} && !defined $host{'tch-004'}{guest_cores}, 'guest_cores is null (not recorded), the field stays');
ok(exists $host{'tch-004'}{guest_mem_max_bytes} && !defined $host{'tch-004'}{guest_mem_max_bytes}, 'guest_mem_max_bytes is null, the field stays');
is($host{'tch-009'}{state}, 'UNREACHABLE', 'an unreachable host is listed with its state');
is($host{'tch-009'}{sampled_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($T + 10)), 'its sampled_at is the line that said it did not answer');
is_deeply($u->{capacity}, { cpu_cores => 24, mem_bytes => undef, basis => 'outermost host totals', hosts => [qw(sch-001 tch-003 tch-004)] },
    'capacity: the outermost hosts\' cores; memory null because tch-004 has no total; the nested host and the unreachable one are not summed');

#--- consumers ---------------------------------------------------------------------------
my %c = map { $_->{name} => $_ } @{ $u->{consumers} };
is_deeply([ sort keys %c ], [ sort 'aidev-build', 'cnh-001', 'cnh-001 (host itself)', 'ghost', 'inner-web', 'retired-1', 'sch-001 (host itself)',
    'tch-003 (host itself)', 'tch-004 (host itself)', 'web-1' ], 'consumers: guests and each answering host itself; none for the unreachable host');
my $ab = $c{'aidev-build'};
is($ab->{kind}, 'guest', 'guest kind');
is($ab->{host}, 'tch-003', 'guest host');
is($ab->{workload}, 'aidev-build', 'workload from the record');
is($ab->{project}, 'lazysite', 'project from the definition');
is($ab->{tenant}, 'aidev', 'tenant from the record');
is($ab->{vcpus}, 6, 'vcpus');
is($ab->{mem_bytes}, 12 * $GIB, 'the memory the guest is given');
is_deeply({ %{ $ab->{now} }, sampled_at => 0 }, { cpu_cores => 2, mem_bytes => 8 * $GIB, rd_Bps => 100, wr_Bps => 900, disk_Bps => 1000, rx_Bps => 10, tx_Bps => 20,
    net_Bps => 30, sampled_at => 0 }, 'guest now: cores = cpu_pct / 100, disk and net are sums');
is($ab->{now}{sampled_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($T + 10)), 'guest sampled_at');
is_deeply([ sort keys %{ $ab->{series} } ], [qw(cpu_cores disk_Bps mem_bytes net_Bps)], 'the four series');
is(scalar @{ $ab->{series}{cpu_cores} }, 60, 'one entry per bucket');
is($ab->{series}{cpu_cores}[57], 1, 'bucket 57 holds the first sample');
is($ab->{series}{cpu_cores}[59], 2, 'bucket 59 holds the second');
ok(!defined $ab->{series}{cpu_cores}[58] && !defined $ab->{series}{cpu_cores}[0], 'an empty bucket is null');
ok(!exists $ab->{nested}, 'not nested: no nested key');

my $w1 = $c{'web-1'};
is($w1->{workload}, 'web', 'second workload');
is($w1->{project}, 'shop', 'its project');
is($w1->{tenant}, 'acme', 'its tenant');
is($w1->{series}{cpu_cores}[57], 1.5, 'two samples in one bucket: the max (alignment)');
is($w1->{series}{cpu_cores}[59], 0.3, 'the later bucket');

my $gh = $c{ghost};
ok(exists $gh->{workload} && !defined $gh->{workload}, 'a guest no record names: workload null');
ok(!defined $gh->{project} && !defined $gh->{tenant}, 'and no project, no tenant');
is($gh->{now}{cpu_cores}, 0.2, 'it is still a consumer');

my $old = $c{'retired-1'};
is($old->{series}{cpu_cores}[57], 5, 'a guest that stopped keeps its samples');
ok(!defined $old->{series}{cpu_cores}[59], 'and has none after');
ok(!defined $old->{now}{cpu_cores} && !defined $old->{now}{net_Bps}, 'its figures now are null: the host\'s newest vms line does not name it');
is($old->{now}{sampled_at}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($T - 100)), 'its sampled_at is its last sample');

# host itself: its figure less its guests, never below 0
my $h3 = $c{'tch-003 (host itself)'};
is($h3->{kind}, 'host', 'host kind');
is($h3->{host}, 'tch-003', 'host consumer host');
ok(!defined $h3->{workload} && !defined $h3->{vcpus}, 'a host has no workload or vcpus');
is($h3->{now}{cpu_cores}, 3, 'host itself cpu: 6 cores less 2 and 1');
is($h3->{now}{mem_bytes}, 24 * $GIB, 'host itself memory: 36 GiB in use less 8 and 4');
is($h3->{now}{disk_Bps}, 1500, 'host itself disk: (1000 + 2000) less (100 + 900) and (0 + 500)');
is($h3->{now}{net_Bps}, 970, 'host itself net: (500 + 700) less (10 + 20) and (100 + 100)');
is($h3->{series}{cpu_cores}[57], 4, 'host itself, earlier bucket: 6 less 1 and 1');
is($h3->{series}{cpu_cores}[59], 3, 'host itself, later bucket');
my $h4 = $c{'tch-004 (host itself)'};
is($h4->{series}{cpu_cores}[57], 0, 'never below 0');
is($h4->{now}{cpu_cores}, 0.3, 'host itself cpu, tch-004');
ok(exists $h4->{now}{mem_bytes} && !defined $h4->{now}{mem_bytes}, 'no memory total: null now');
ok(!(grep { defined } @{ $h4->{series}{mem_bytes} }), 'and a null series, never a guess');
is($h4->{now}{disk_Bps}, 700, 'tch-004 host itself disk: (300 + 700) less 200 and 100');
is($h4->{now}{net_Bps}, 1700, 'tch-004 host itself net');
my $hs = $c{'sch-001 (host itself)'};
is($hs->{now}{cpu_cores}, 0.8, 'a storage host: all of it');
is($hs->{now}{mem_bytes}, 12 * $GIB, 'its memory in use');
ok(!defined $hs->{now}{disk_Bps} && !defined $hs->{now}{net_Bps}, 'no diskio or net check: null');
ok(!(grep { defined } @{ $hs->{series}{disk_Bps} }, @{ $hs->{series}{net_Bps} }), 'and null series');
is_deeply($u->{resources_in_host_itself}, ['cpu_cores'], 'resources_in_host_itself: what every answering host gives');

#--- nested machines ----------------------------------------------------------------------
ok($c{'inner-web'}{nested}, 'a guest of a nested host carries nested');
ok($c{'cnh-001 (host itself)'}{nested}, 'the nested host itself carries nested');
ok(!exists $c{'cnh-001'}{nested}, 'the guest that is the nested host is the outer host\'s and is counted');
is($c{'cnh-001'}{kind}, 'guest', 'it is a guest of tch-003');
is($c{'cnh-001'}{workload}, 'cnh-lab', 'with its workload');
is($u->{totals}{now}{cpu_cores}, 7.6, 'totals count the nested machine once: 6 on tch-003, 0.8, 0.8 (nothing from inside cnh-001)');
is($u->{totals}{now}{mem_bytes}, 51 * $GIB, 'memory total: 36 GiB + (1 + 2) GiB + 12 GiB');
is($u->{totals}{now}{disk_Bps}, 3000 + 1000 - 0, 'disk total: tch-003 3000 + tch-004 1000 (sch-001 has none, the retired guest is not current)');
is($u->{totals}{now}{net_Bps}, 1200 + 2000, 'net total');
is(scalar @{ $u->{totals}{series}{cpu_cores} }, 60, 'totals series: one entry per bucket');
cmp_ok(abs($u->{totals}{series}{cpu_cores}[59] - 7.6), '<', 0.011, 'totals series, last bucket');
cmp_ok(abs($u->{totals}{series}{cpu_cores}[57] - 13.5), '<', 0.011, 'totals series, the bucket with the stopped guest');
ok(!defined $u->{totals}{series}{cpu_cores}[0], 'a bucket with no sample: null');

#--- notes and flags -----------------------------------------------------------------------
ok($u->{truncated} == 0, 'not truncated');
my $notes = join "\n", @{ $u->{notes} };
like($notes, qr/guest_cores and guest_mem_max_bytes are null/, 'note: the guest limits are not recorded');
like($notes, qr/capacity\.mem_bytes is null: the outermost host tch-004 has no memory total/, 'note: why capacity memory is null');
like($notes, qr/not the guest limit/, 'note: capacity is the hosts\' totals');
ok(exists $c{'cnh-001'}{is_host} && $c{'cnh-001'}{is_host} eq 'cnh-001', 'a guest that is a listed host carries is_host');
ok(!exists $c{'aidev-build'}{is_host} && !exists $c{'cnh-001 (host itself)'}{is_host}, 'no is_host on a plain guest or a host-itself row');
is($u->{leaf_totals}{now}{cpu_cores}, 7.6, 'leaf totals: every consumer without is_host (the nested ones included)');
is(scalar @{ $u->{leaf_totals}{series}{cpu_cores} }, 60, 'leaf totals series: one entry per bucket');
is_deeply([ sort keys %{ $u->{leaf_totals} } ], [qw(now series)], 'leaf_totals has the shape of totals');
like($notes, qr/tch-004: .*no total for mem_bytes/, 'note: a host with no total');
like($notes, qr/sch-001: .*no total for disk_Bps, net_Bps/, 'note: the storage host');
like($notes, qr/cnh-001 is a guest of tch-003/, 'note: the nested host');
like($notes, qr/tch-009 is UNREACHABLE/, 'note: the unreachable host');

if (defined $ENV{HPS_USAGE_SAMPLE}) {    # a trimmed sample answer for the reader of the contract: two consumers
    my %s = %$u;
    $s{consumers} = [ grep { $_->{name} eq 'aidev-build' || $_->{name} eq 'tch-003 (host itself)' } @{ $u->{consumers} } ];
    (my $p2 = $ENV{HPS_USAGE_SAMPLE}) =~ s/\.json\z/-2level.json/;
    open(my $sf, '>', $p2) or die "sample: $!";
    print {$sf} JSON::PP->new->canonical->pretty->encode(\%s);
    close $sf;
}

#--- the usage errors ----------------------------------------------------------------------
for my $bad ([ hours => 0 ], [ hours => 169 ], [ hours => 'x' ], [ step => 29 ], [ step => 86401 ], [ hours => 24, step => 30 ], [ hours => 168, step => 60 ]) {
    eval { $m->cluster_usage(@$bad) };
    my $e = $@;
    ok(ref $e && $e->isa('HPS::Metrics::Error') && $e->kind eq 'usage', "usage error for @$bad");
}
eval { $m->cluster_usage(hours => 24, step => 60) };
is($@, '', '24 h at 60 s is 1440 buckets, the most');
eval { $m->cluster_usage(hours => 24, step => 59) };
like($@->message, qr/more than 1440 buckets/, 'one over: usage, naming 1440');

#--- bucket alignment of a coarser step --------------------------------------------------
my $u5 = $m->cluster_usage(hours => 1, step => 300);
is(scalar @{ $u5->{t} }, 12, '1 h at 300 s: 12 buckets');
ok(!(grep { $_ % 300 } @{ $u5->{t} }), 'bucket starts are multiples of 300');
my $web5 = (grep { $_->{name} eq 'web-1' } @{ $u5->{consumers} })[0];
my @have = grep { defined } @{ $web5->{series}{cpu_cores} };
ok(scalar @have >= 1 && $have[0] == 1.5, 'the max within a wider bucket');

#--- the CLI -------------------------------------------------------------------------------
local $ENV{HPS_LOG} = "$base/log";
local $ENV{HPS_CONFIG_BASE} = $base;
local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
my $bin = "$Bin/../bin/hps-metrics";
my $run = sub { my $out = qx{$^X $bin @_ 2>&1}; return ($? >> 8, $out) };
my ($rc, $out) = $run->('usage', '--json');
is($rc, 0, 'usage --json exits 0');
my $j = decode_json($out);
is($j->{cluster}, 'lab', 'the CLI answers for the cluster');
ok(scalar @{ $j->{consumers} } == 10, 'the CLI sees the ten consumers');
($rc, $out) = $run->('usage');
is($rc, 0, 'text exits 0');
like($out, qr/^cpu \(cores in use\): cluster total 7\.60 cores of 24\.00 cores, leaf total 7\.60 cores$/m, 'text: cpu total, capacity and leaf total');
like($out, qr/^memory \(resident\): cluster total 51\.0 GiB, leaf total /m, 'text: memory total');
unlike($out, qr/^\s+\S+ cores  cnh-001  /m, 'text: a guest that is a host is not ranked');
like($out, qr/^disk I\/O \(read \+ write\): cluster total 3\.9 KiB\/s, leaf total 3\.4 KiB\/s$/m, 'text: disk total');
like($out, qr/^network \(rx \+ tx\): cluster total 3\.1 KiB\/s, leaf total 2\.9 KiB\/s$/m, 'text: network total');
my ($cpu_block) = $out =~ /^cpu \(cores in use\).*?\n((?:  .*\n)+)/m;
my @cpu = split /\n/, $cpu_block;
like($cpu[0], qr/^\s+3\.00 cores  tch-003 \(host itself\)\s+tch-003$/, 'text: largest first');
like($out, qr/aidev-build\s+tch-003 lazysite aidev/, 'text: host, project, tenant on the line');
like($out, qr/inner-web\s+cnh-001\*$/m, 'text: a nested consumer has * after its host');
unlike($out, qr/not in the total/, 'text: no per-row suffix');
like($out, qr/^# \d+ of \d+ listed leaves run on nested hosts/m, 'text: the header line');
like($out, qr/^# host tch-009 UNREACHABLE/m, 'text: the unreachable host');
like($out, qr/^# note: /m, 'text: notes');
($rc, $out) = $run->('usage', 'tch-003');
is($rc, 2, 'usage with a host is a usage error');
($rc, $out) = $run->('usage', '--guest', 'web-1');
is($rc, 2, 'usage --guest is a usage error');
($rc, $out) = $run->('usage', '--hours', '169');
is($rc, 2, 'usage --hours 169 is a usage error');
($rc, $out) = $run->('usage', '--hours', '24', '--step', '30');
is($rc, 2, 'usage over 1440 buckets is a usage error');
like($out, qr/1440 buckets/, 'which says 1440');
($rc, $out) = $run->('last', 'all', '--guest', 'web-1');
is($rc, 2, 'last still takes no --guest');

#--- a host with no hps-monitor lines at all ------------------------------------------------
make_path("$base/empty");
open(my $e0, '>', "$base/empty/metrics.log") or die;
close $e0;
my $none = HPS::Metrics->new(log_dir => "$base/empty", registry => $reg, now => $NOW, domain => 'hps.test')->cluster_usage;
is_deeply($none->{consumers}, [], 'an empty log: no consumers');
is_deeply($none->{resources_in_host_itself}, [], 'and nothing in the host itself');
like(join("\n", @{ $none->{notes} }), qr/no hps-monitor lines/, 'and a note');

#--- three levels: a physical host, its guests that are the compute and storage hosts, the real guest ---
{
    my @l;
    my $tt = $T + 10;
    my $pre = sub { return strftime('%Y-%m-%dT%H:%M:%S', gmtime $tt) . ".1+00:00 metric ips hps: hps-monitor: host=$_[0].hps.test" };
    my $chk = sub { my ($h, $c, $body) = @_; push @l, $pre->($h) . " check=$c state=OK $c OK $body" };
    $chk->('phys-001', 'cpu', '| busy=50.0%;80;90;0;100 cpus=32');
    $chk->('phys-001', 'mem', '- 50% available (64.0 GiB of 128.0 GiB) | available=65536MB available_pct=50%');
    $chk->('phys-001', 'vms', '| vms=2 ' . guest('tch-010', 600, 20 * $GIB, 24 * $GIB, 8, 0, 0, 0, 0) . ' ' . guest('sch-010', 200, 8 * $GIB, 8 * $GIB, 4, 0, 0, 0, 0));
    push @l, $pre->('phys-001') . ' checks=3 worst=OK';
    $chk->('tch-010', 'cpu', '| busy=50.0%;80;90;0;100 cpus=8');
    $chk->('tch-010', 'mem', '- 66% available (8.0 GiB of 24.0 GiB) | available=8192MB available_pct=33%');
    $chk->('tch-010', 'vms', '| vms=1 ' . guest('app-1', 300, 10 * $GIB, 12 * $GIB, 4, 0, 0, 0, 0));
    push @l, $pre->('tch-010') . ' checks=3 worst=OK';
    $chk->('sch-010', 'cpu', '| busy=40.0%;80;90;0;100 cpus=4');
    $chk->('sch-010', 'mem', '- 50% available (4.0 GiB of 8.0 GiB) | available=4096MB available_pct=50%');
    $chk->('sch-010', 'net', '| eth0_rx_Bps=1000 eth0_tx_Bps=1000');
    push @l, $pre->('sch-010') . ' checks=3 worst=OK';
    # the boot server: only disk checks and its self-check, no cpu check
    $chk->('ips', 'disk_resources', '| used_pct=40%');
    $chk->('ips', 'disk_log', '| used_pct=10%');
    push @l, $pre->('ips') . ' checks=2 worst=OK';
    make_path("$base/log3");
    open(my $fh, '>', "$base/log3/metrics.log") or die;
    print {$fh} "$_\n" for @l;
    close $fh;
    my $v = HPS::Metrics->new(log_dir => "$base/log3", registry => $reg, now => $NOW, domain => 'hps.test')->cluster_usage;
    my %k = map { $_->{name} => $_ } @{ $v->{consumers} };
    is_deeply([ sort keys %k ], [ 'app-1', 'phys-001 (host itself)', 'sch-010', 'sch-010 (host itself)', 'tch-010', 'tch-010 (host itself)' ], 'three levels: the consumers');
    is($k{'tch-010'}{is_host}, 'tch-010', 'three levels: the compute host as a guest of the physical host names itself');
    is($k{'sch-010'}{is_host}, 'sch-010', 'three levels: and the storage host');
    ok(!exists $k{'tch-010'}{nested} && !exists $k{'phys-001 (host itself)'}{nested}, 'three levels: the outermost host\'s consumers are not nested');
    ok($k{'app-1'}{nested} && $k{'tch-010 (host itself)'}{nested} && $k{'sch-010 (host itself)'}{nested}, 'three levels: everything on the inner hosts is nested');
    ok(!exists $k{'app-1'}{is_host}, 'three levels: the real guest is not a host');
    is($k{'phys-001 (host itself)'}{now}{cpu_cores}, 8, 'three levels: the physical host itself: 16 cores less 6 and 2');
    is($k{'tch-010 (host itself)'}{now}{cpu_cores}, 1, 'three levels: the compute host itself: 4 less 3');
    is($v->{totals}{now}{cpu_cores}, 16, 'three levels: totals are what the physical host sees (6 + 2 + 8)');
    is($v->{totals}{now}{mem_bytes}, 64 * $GIB, 'three levels: memory in totals');
    is($v->{leaf_totals}{now}{cpu_cores}, 13.6, 'three levels: leaf totals: app-1 3, tch-010 itself 1, sch-010 itself 1.6, phys-001 itself 8');
    is($v->{leaf_totals}{now}{mem_bytes}, 56 * $GIB, 'three levels: leaf memory: 10 + 6 + 4 + 36 GiB');
    is_deeply($v->{capacity}, { cpu_cores => 32, mem_bytes => 128 * $GIB, basis => 'outermost host totals', hosts => ['phys-001'] }, 'three levels: capacity is the physical host\'s cores and memory, the boot server left out');
    my %vh = map { $_->{name} => $_ } @{ $v->{hosts} };
    is($vh{ips}{role}, 'ips', 'the boot server is listed in hosts with role ips');
    ok(!exists $vh{'phys-001'}{role}, 'and no other host has a role');
    ok(!(grep { $_->{host} eq 'ips' } @{ $v->{consumers} }), 'the boot server has no consumer');
    is_deeply($v->{resources_in_host_itself}, [qw(cpu_cores mem_bytes)], 'the boot server does not empty resources_in_host_itself');
    like(join("\n", @{ $v->{notes} }), qr/^ips is the boot server, not a machine that runs workloads \(no cpu check\): left out of capacity and the consumers$/m, 'one note says so');
    ok($k{'sch-010 (host itself)'}{internal_net} && $k{'tch-010 (host itself)'}{internal_net}, 'host-itself rows of nested hosts carry internal_net');
    ok(!exists $k{'phys-001 (host itself)'}{internal_net} && !exists $k{'app-1'}{internal_net} && !exists $k{'tch-010'}{internal_net}, 'and no other row does');
    is($v->{leaf_totals}{now}{net_Bps}, 2000, 'the net leaf total counts the nested storage host\'s traffic (no change to the arithmetic)');
    like(join("\n", @{ $v->{notes} }), qr/internal_net.*once per end, so it exceeds what the outermost host sees/, 'a note says the net leaf total exceeds what the outermost host sees');
    cmp_ok($v->{totals}{now}{cpu_cores}, '!=', $v->{leaf_totals}{now}{cpu_cores}, 'three levels: the two readings differ (overhead, sampling time)');
    if (defined $ENV{HPS_USAGE_SAMPLE}) {
        my %s = %$v;
        $s{consumers} = [ grep { $_->{name} eq 'tch-010' || $_->{name} eq 'app-1' } @{ $v->{consumers} } ];
        open(my $sf, '>', $ENV{HPS_USAGE_SAMPLE}) or die "sample: $!";
        print {$sf} JSON::PP->new->canonical->pretty->encode(\%s);
        close $sf;
    }
    local $ENV{HPS_LOG} = "$base/log3";
    my ($rc, $out) = $run->('usage');
    is($rc, 0, 'three levels: text exits 0');
    like($out, qr/^cpu \(cores in use\): cluster total 16\.00 cores of 32\.00 cores, leaf total 13\.60 cores$/m, 'three levels: text prints both totals');
    unlike($out, qr/^\s+\S+ cores  tch-010  /m, 'three levels: the host seen as a guest is not ranked');
    like($out, qr/^# 3 of 4 listed leaves run on nested hosts /m, 'three levels: one header line counts the nested leaves');
    like($out, qr/^\s+3\.00 cores  app-1\s+tch-010\*$/m, 'three levels: a nested row has one * after the host name');
    unlike($out, qr/not in the total/, 'three levels: no per-row nested suffix');
    like($out, qr/^\s+8\.00 cores  phys-001 \(host itself\)/m, 'three levels: the leaves are ranked');
}

#--- an outermost host with no cpu check is left out of capacity; one with a cpu check but no figure makes it null ---
{
    my @l;
    my $pre = sub { return strftime('%Y-%m-%dT%H:%M:%S', gmtime($T + 10)) . ".1+00:00 metric ips hps: hps-monitor: host=$_[0].hps.test" };
    push @l, $pre->('aaa-001') . ' check=cpu state=OK CPU OK | busy=10.0%;80;90;0;100 cpus=4';
    push @l, $pre->('aaa-001') . ' check=mem state=OK MEM OK - 50% available (2.0 GiB of 4.0 GiB) | available=2048MB available_pct=50%';
    push @l, $pre->('aaa-001') . ' checks=2 worst=OK';
    push @l, $pre->('bbb-001') . ' check=disk_root state=OK DISK OK | used_pct=10%';
    push @l, $pre->('bbb-001') . ' checks=1 worst=OK';
    make_path("$base/log4");
    open(my $fh, '>', "$base/log4/metrics.log") or die;
    print {$fh} "$_\n" for @l;
    close $fh;
    my $v = HPS::Metrics->new(log_dir => "$base/log4", registry => $reg, now => $NOW, domain => 'hps.test')->cluster_usage;
    is_deeply($v->{capacity}, { cpu_cores => 4, mem_bytes => 4 * $GIB, basis => 'outermost host totals', hosts => ['aaa-001'] }, 'a host with no cpu check is not counted in capacity');
    like(join("\n", @{ $v->{notes} }), qr/^bbb-001 has no cpu check: left out of capacity$/m, 'and is named in a note');
    ok(!(grep { exists $_->{role} } @{ $v->{hosts} }), 'it has no role: only the boot server does');
    push @l, $pre->('ccc-001') . ' check=cpu state=OK CPU OK | busy=10.0%;80;90;0;100';
    push @l, $pre->('ccc-001') . ' checks=1 worst=OK';
    open($fh, '>', "$base/log4/metrics.log") or die;
    print {$fh} "$_\n" for @l;
    close $fh;
    $v = HPS::Metrics->new(log_dir => "$base/log4", registry => $reg, now => $NOW, domain => 'hps.test')->cluster_usage;
    ok(!defined $v->{capacity}{cpu_cores} && !defined $v->{capacity}{mem_bytes}, 'a cpu check without a figure makes capacity null');
    like(join("\n", @{ $v->{notes} }), qr/capacity\.cpu_cores is null: the outermost host ccc-001 has no cores count/, 'with the note');
}

#--- the size of the answer: 64 guests over 1440 buckets -----------------------------------
{
    my @l;
    my $t0 = $T - 1440 * 60 + 60;
    for my $i (0 .. 1439) {
        my $t = $t0 + $i * 60;
        my $pre = strftime('%Y-%m-%dT%H:%M:%S', gmtime $t) . '.1+00:00 metric ips hps: hps-monitor: host=big.hps.test';
        my @g = map { my $n = sprintf('g%02d', $_); guest($n, 100 + ($i * 7 + $_) % 400, (1 + $_ % 8) * $GIB + $i * 4096, 8 * $GIB, 4, 1000 + $i * 13 + $_, 250000 + $i * 977 + $_ * 31, 5000 + $i + $_, 7000 + $i * 3 + $_) } 0 .. 63;
        push @l, "$pre check=cpu state=OK CPU OK | busy=80.0%;80;90;0;100 cpus=96";
        push @l, "$pre check=vms state=OK VMS OK | vms=64 " . join(' ', @g);
        push @l, "$pre checks=2 worst=OK";
    }
    open(my $fh, '>', "$base/log64/metrics.log") or die;
    print {$fh} "$_\n" for @l;
    close $fh;
    my $big = HPS::Metrics->new(log_dir => "$base/log64", registry => $reg, now => $NOW, domain => 'hps.test')->cluster_usage(hours => 24, step => 60);
    my $text = JSON::PP->new->canonical->encode($big);
    is(scalar(grep { $_->{kind} eq 'guest' } @{ $big->{consumers} }), 64, 'size case: 64 guests');
    is(scalar @{ $big->{t} }, 1440, 'size case: 1440 buckets');
    is(scalar @{ $big->{consumers}[0]{series}{cpu_cores} }, 1440, 'size case: every series has 1440 entries');
    diag(sprintf('size of the answer, 64 guests + the host itself, 1440 buckets, every bucket filled: %d bytes (%.1f MiB)', length $text, length($text) / 1048576));
    cmp_ok(length $text, '<', 12 * 1048576, 'size case: under 12 MiB');
    local $ENV{HPS_LOG} = "$base/log64";
    my ($rc, $out) = $run->('usage', '--hours', '24');
    is($rc, 0, 'size case: the text output exits 0');
    for my $title ('cpu \(cores in use\)', 'memory \(resident\)', 'disk I\/O \(read \+ write\)', 'network \(rx \+ tx\)') {
        my ($blk) = $out =~ /^$title.*?\n((?:  .*\n)+)/m;
        is(scalar(() = ($blk // '') =~ /\n/g), 10, "size case: ten consumers under $title");
    }
}

done_testing;
