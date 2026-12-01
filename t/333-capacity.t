#!/usr/bin/env perl
# The cluster capacity report (hps-workload capacity, HPS::Capacity): per compute host, per
# pool and per tenant, against a fixture with known numbers; a host or pool that cannot be
# read (named, no total, non-zero exit); the JSON shape; and the parsing of what the nodes
# say. Committed and used come from the stored definitions alone.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

#--- what the nodes say
{
    my $r = HPS::Capacity::parse_reserve("RESERVE roles=none cpus=16 host_cpus=0-1 guest_cpus=2-15 mem_total_mib=65536 host_mem_mib=6553 arc_max_mib=- guest_mem_max_mib=58000 min_free_mib=-\n");
    is_deeply($r, { mem_mib => 58000, cpus => 14 }, 'a range of guest CPUs is counted');
    $r = HPS::Capacity::parse_reserve("x\nRESERVE cpus=8 guest_cpus=2,4-5,9 guest_mem_max_mib=100\n");
    is_deeply($r, { mem_mib => 100, cpus => 4 }, 'a list with ranges and singles');
    $r = HPS::Capacity::parse_reserve("RESERVE cpus=8 guest_cpus=- guest_mem_max_mib=100\n");
    is_deeply($r, { mem_mib => 100, cpus => 8 }, 'guest_cpus - : every CPU is a guest CPU');
    $r = HPS::Capacity::parse_reserve("RESERVE cpus=8 guest_cpus=2-7 guest_mem_max_mib=-\n");
    is_deeply($r, { cpus => 6 }, 'a memory limit of - is no limit');
    ok(!defined HPS::Capacity::parse_reserve("RESERVE none (host-reserve-apply has not run this boot)\n") || !defined HPS::Capacity::parse_reserve("RESERVE none (host-reserve-apply has not run this boot)\n")->{mem_mib}, 'RESERVE none: nothing');
    ok(!defined HPS::Capacity::parse_reserve("node says hi\n"), 'no RESERVE line: nothing');
    ok(!defined HPS::Capacity::parse_reserve(undef), 'no output: nothing');
    $r = HPS::Capacity::parse_reserve("RESERVE cpus=8 guest_cpus=7-2 guest_mem_max_mib=5\n");
    ok(!exists $r->{cpus}, 'a backwards range is no count');
    $r = HPS::Capacity::parse_reserve("RESERVE cpus=8 guest_cpus=2-x guest_mem_max_mib=5\n");
    ok(!exists $r->{cpus}, 'a garbled list is no count');
    is(HPS::Capacity::pool_mib('3.62T'), int(3.62 * 1048576), '3.62T in MiB');
    is(HPS::Capacity::pool_mib('952G'), 952 * 1024, '952G');
    is(HPS::Capacity::pool_mib('512M'), 512, '512M');
    is(HPS::Capacity::pool_mib('1.5P'), int(1.5 * 1024**3), '1.5P');
    ok(!defined HPS::Capacity::pool_mib($_), "pool size '" . ($_ // 'undef') . "' is none") for ('-', '', 'big', '3.6TB', '-5G', '0', '0M', undef);
    is(HPS::Capacity::size_mib('20G'), 20480, '20G');
    is(HPS::Capacity::size_mib('2T'), 2097152, '2T');
    ok(!defined HPS::Capacity::size_mib($_), "size '" . ($_ // 'undef') . "' is none") for ('20', '20g', '0G', '-1G', '1.5G', '20GB', '', undef, [1]);
}

#--- the fixture: two compute hosts, three workloads
sub fixture {
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 8, disk_gib => 100, workloads => 3, nets => [ 'mgmt', 'db' ], host => 'sch-001');
    # w1: acme, 1024 MiB, 2 vcpus, 10G on sch-001
    StorageFixture::write_def($f, TenantFixture::odef('w1', 'acme', mem => 1024, vcpus => 2, disk => '10G'));
    # w2: acme, 2048 MiB, 4 vcpus on sch-002: a 20G disk of two legs, one local on sch-002, one remote on sch-001
    my $w2 = TenantFixture::odef('w2', 'acme', mem => 2048, vcpus => 4, disk => '20G',
        legs => [ { host => 'sch-002', pool => 'lab' }, { host => 'sch-001', iqn => 'iqn.2026-01.lab.sch-001:w2-root', portal => '192.0.2.50' } ]);
    StorageFixture::write_def($f, $w2);
    # w3: no tenant, 512 MiB, 1 vcpu, 10G on sch-001
    StorageFixture::write_def($f, TenantFixture::odef('w3', undef, mem => 512, vcpus => 1, disk => '10G'));
    return ($f, $wl, $tmp, $env);
}
my %LIM = (sch001 => { mem_mib => 8192, cpus => 4 }, sch002 => { mem_mib => 4096, cpus => 2 });
sub probes {
    my ($f, %bad) = @_;
    return (
        limits_probe => sub { my ($mac) = @_; return (undef, 'the node did not answer') if $bad{$mac}; return ($mac eq $StorageFixture::MAC ? $LIM{sch001} : $LIM{sch002}, undef) },
        pool_probe => sub { my ($mac, $pool) = @_; return (undef, 'storage-pool-inspect exited 1') if $bad{"pool:$mac"}; return ($mac eq $StorageFixture::MAC ? 102400 : 51200, undef) },
    );
}

#--- the report
{
    my ($f) = fixture();
    my $wl = $f->{wl}->(probes($f));
    my $r = HPS::Capacity::report($wl);
    ok($r->{ok}, 'ok');
    is_deeply($r->{errors}, [], 'no errors');
    my %h = map { $_->{host} => $_ } @{ $r->{hosts} };
    is_deeply([ sort keys %h ], [ 'sch-001', 'sch-002' ], 'both compute hosts');
    is_deeply($h{'sch-001'}{mem_mib}, { committed => 1536, limit => 8192, remaining => 6656 }, 'sch-001 memory: w1 and w3 committed');
    is_deeply($h{'sch-002'}{mem_mib}, { committed => 2048, limit => 4096, remaining => 2048 }, 'sch-002 memory: w2 committed');
    is_deeply($h{'sch-001'}{vcpus}, { committed => 3, guest_cpus => 4, ratio => 0.75 }, 'sch-001 vcpus and ratio');
    is_deeply($h{'sch-002'}{vcpus}, { committed => 4, guest_cpus => 2, ratio => 2 }, 'sch-002 vcpus: over-committed, ratio 2');
    is($h{'sch-001'}{workloads}, 2, 'sch-001 has two workloads');
    is_deeply($r->{total}, { complete => 1, mem_mib => { committed => 3584, limit => 12288, remaining => 8704 },
        vcpus => { committed => 7, guest_cpus => 6, ratio => 1.17 } }, 'the total');
    my %p = map { ("$_->{host}/$_->{pool}" => $_) } @{ $r->{pools} };
    is_deeply([ sort keys %p ], [ 'sch-001/lab', 'sch-002/lab' ], 'both pools');
    is($p{'sch-002/lab'}{committed_mib}, 20480, 'sch-002/lab: the local leg of the 20G disk');
    is($p{'sch-001/lab'}{committed_mib}, 10240 + 10240 + 20480, 'sch-001/lab: w1, w3 and the remote leg of w2: every leg counted');
    is_deeply([ @{ $p{'sch-001/lab'} }{qw(size_mib remaining_mib)} ], [ 102400, 102400 - 40960 ], 'sch-001/lab: size and what remains');
    is_deeply([ @{ $p{'sch-002/lab'} }{qw(size_mib remaining_mib)} ], [ 51200, 51200 - 20480 ], 'sch-002/lab: size and what remains');
    my %t = map { $_->{tenant} => $_ } @{ $r->{tenants} };
    is_deeply([ sort keys %t ], ['acme'], 'the one tenant');
    is_deeply($t{acme}{used}, { workloads => 2, mem_mib => 3072, vcpus => 6, disk_mib => 10240 + 40960, segments => 0 }, 'acme: w1 and w2, the mirror counted twice');
    is($t{acme}{allocation}{mem_mib}, 4096, 'acme: its allocation');
    is_deeply($t{acme}{exceeds}, [], 'acme: within it');
    my $text = HPS::Capacity::render($r);
    like($text, qr/^  sch-001\s+2\s+8192\s+1536\s+6656\s+4\s+3\s+0\.75$/m, 'text: the sch-001 row');
    like($text, qr/^  TOTAL\s+12288\s+3584\s+8704\s+6\s+7\s+1\.17$/m, 'text: the total row');
    like($text, qr/^  sch-001\s+lab\s+102400\s+40960\s+61440$/m, 'text: a pool row');
    like($text, qr/^  acme\s+2 of 3\s+3072 of 4096\s+6 of 8\s+50 of 100\s+0 of 0\s+db,mgmt\s+sch-001\s+single-copy\s+-$/m, 'text: the tenant row, with its disks single-copy');
    is_deeply($t{acme}{placement}, { mode => 'single-copy', hosts => ['sch-001'] }, 'acme: the placement is single-copy');
    unlike($text, qr/NOT OK|UNREADABLE/, 'text: no complaint');
    # no node call for what is committed: with no probe a host that is not answering shows only the committed part
    my $dead = $f->{wl}->(probes($f, $StorageFixture::MAC2 => 1));
    $r = HPS::Capacity::report($dead);
    ok(!$r->{ok}, 'a host that cannot be read: not ok');
    is(scalar(@{ $r->{errors} }), 1, 'one error') or diag explain $r->{errors};
    like($r->{errors}[0], qr/^compute host sch-002: the node did not answer$/, 'naming the host and why');
    %h = map { $_->{host} => $_ } @{ $r->{hosts} };
    ok($h{'sch-001'}{ok} && !$h{'sch-002'}{ok}, 'the other host is still reported');
    is($h{'sch-002'}{mem_mib}{committed}, 2048, 'the unreadable host still shows what is committed (the stored definitions)');
    ok(!exists $h{'sch-002'}{mem_mib}{limit} && !exists $h{'sch-002'}{mem_mib}{remaining}, 'but no limit and no remaining');
    ok(!$r->{total}{complete}, 'the total is not complete');
    ok(!exists $r->{total}{mem_mib}{limit} && !exists $r->{total}{mem_mib}{remaining} && !exists $r->{total}{vcpus}{ratio}, 'and gives no limit, remaining or ratio: not a wrong total');
    is($r->{total}{mem_mib}{committed}, 3584, 'only what is committed, which is known');
    $text = HPS::Capacity::render($r);
    like($text, qr/sch-002 \(UNREADABLE\)/, 'text: the host is marked');
    like($text, qr/the limits of the total are not given: a host could not be read/, 'text: says the total has no limits');
    like($text, qr/NOT OK:\n  compute host sch-002: the node did not answer/, 'text: the complaint at the end');
    # a pool that cannot be read
    $dead = $f->{wl}->(probes($f, "pool:$StorageFixture::MAC" => 1));
    $r = HPS::Capacity::report($dead);
    ok(!$r->{ok}, 'a pool that cannot be read: not ok');
    like($r->{errors}[0], qr/^storage pool sch-001\/lab: storage-pool-inspect exited 1$/, 'naming the pool');
    my ($bad) = grep { !$_->{ok} } @{ $r->{pools} };
    ok(!exists $bad->{size_mib} && !exists $bad->{remaining_mib}, 'with no size and no remaining');
    is($bad->{committed_mib}, 40960, 'and what is committed');
    # a host in a definition that the registry does not know
    my $odd = TenantFixture::odef('w4', undef, mem => 256);
    $odd->{vms}[0]{disks}[0]{legs} = [ { host => 'ghost-host', pool => 'lab' } ];
    StorageFixture::write_def($f, $odd);
    $r = HPS::Capacity::report($wl);
    ok(!$r->{ok}, 'a host the registry does not know: not ok');
    ok((grep { /compute host ghost-host: not in the registry/ } @{ $r->{errors} }) && (grep { /storage host ghost-host/ } @{ $r->{errors} }), 'named as a compute host and as a storage host');
    unlink $wl->definition_path('w4');
    # a limit with no CPU count
    my $nocpu = $f->{wl}->(limits_probe => sub { ({ mem_mib => 100 }, undef) }, pool_probe => sub { (1000, undef) });
    $r = HPS::Capacity::report($nocpu);
    ok(!$r->{ok}, 'a host with a memory limit and no CPU count: not ok');
    like($r->{errors}[0], qr/no guest CPU count/, 'says so');
    # a definition that cannot be counted: the report dies, it does not guess
    open(my $h, '>', $wl->definition_path('junk')) or die;
    print {$h} '{"name":"junk"';
    close $h;
    my $e = eval { HPS::Capacity::report($wl); 1 } ? undef : $@;
    like($e && $e->message, qr/workload junk: its definition is not JSON/, 'an uncountable definition: an error, never a zero');
    unlink $wl->definition_path('junk');
    # an empty cluster
    my ($f0) = TenantFixture::setup();
    my $r0 = HPS::Capacity::report($f0->{wl}->(probes($f0)));
    ok($r0->{ok} && !@{ $r0->{hosts} } && !@{ $r0->{pools} } && !@{ $r0->{tenants} }, 'no workload: nothing to report, ok');
    like(HPS::Capacity::render($r0), qr/no workload is defined/, 'and says so');
    # over-use: an allocation lowered under the use
    TenantFixture::alloc($f, 'acme', mem_mib => 3000, vcpus => 8, disk_gib => 40, workloads => 1);
    $r = HPS::Capacity::report($wl);
    is_deeply($r->{tenants}[0]{exceeds}, [ 'workloads', 'memory', 'disk' ], 'a tenant over its allocation is listed with the figures');
    like(HPS::Capacity::render($r), qr/workloads,memory,disk/, 'and in the text');
    # a tenant with workloads and no allocation
    unlink $f->{base} . '/clusters/lab/cluster.db/tenant_allocation_acme.json';
    $r = HPS::Capacity::report($wl);
    is($r->{tenants}[0]{allocation}, undef, 'no allocation: null');
    like(HPS::Capacity::render($r), qr/no allocation/, 'and the text says so');
    # an allocation that cannot be read is an error of the report
    $f->{reg}->cluster_set('lab', 'tenant_allocation_acme', { mem_mib => 'x' });
    $r = HPS::Capacity::report($wl);
    ok(!$r->{ok} && (grep { /tenant acme: the allocation of tenant acme is not readable/ } @{ $r->{errors} }), 'an unreadable allocation: reported, not ok');
}

#--- the mode of each tenant: mirrored (across which hosts), single-copy, or not chosen
{
    my ($f) = fixture();
    TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 8, disk_gib => 100, workloads => 3, nets => [ 'mgmt', 'db' ], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    $f->{reg}->cluster_set('lab', 'tenant_allocation_old', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001' });
    TenantFixture::alloc($f, 'solo', host => 'sch-002');
    my $wl = $f->{wl}->(probes($f));
    my $r = HPS::Capacity::report($wl);
    my %t = map { $_->{tenant} => $_ } @{ $r->{tenants} };
    is_deeply($t{acme}{placement}, { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'acme: mirrored across both hosts');
    is_deeply($t{old}{placement}, { mode => 'unchosen', hosts => [] }, 'an older allocation: unchosen');
    is_deeply($t{solo}{placement}, { mode => 'single-copy', hosts => ['sch-002'] }, 'solo: single-copy');
    my $text = HPS::Capacity::render($r);
    like($text, qr/^  acme\s+.*\s+sch-001\s+mirrored sch-001\+sch-002\s+-$/m, 'text: the mirrored tenant names its hosts');
    like($text, qr/^  old\s+.*\s+sch-001\s+NOT CHOSEN\s+-$/m, 'text: the older allocation says not chosen');
    like($text, qr/^  solo\s+.*\s+sch-002\s+single-copy\s+-$/m, 'text: the single-copy tenant');
    like($text, qr/disk counts every leg, so a mirrored tenant's disk use is twice its disk size/, 'text: says how mirrored disks count');
}

#--- the command line: exit status and JSON shape
{
    my ($f, $wl, $tmp, $env) = fixture();
    local @ENV{ keys %$env } = values %$env;
    local $ENV{FAKE_HOST_RESOURCES} = "RESERVE cpus=8 guest_cpus=- guest_mem_max_mib=8192\n";
    local $ENV{FAKE_POOL_INSPECT} = "lab\tsize\t100G\t-\n";
    my $cap = sub { TenantFixture::run_cli($tmp, 'hps-workload', [ 'capacity', @_ ]) };
    my ($rc, $out, $err) = $cap->();
    is($rc, 0, 'capacity exits 0') or diag $err;
    like($out, qr/^Compute hosts/m, 'text: the heading');
    like($out, qr/^  sch-001\s+2\s+8192\s+1536\s+6656\s+8\s+3\s+0\.38$/m, 'text: the node figures reach the report through the node call');
    like($out, qr/^  sch-001\s+lab\s+102400\s+40960\s+61440$/m, 'text: the pool size from storage-pool-inspect, 100G');
    ($rc, $out, $err) = $cap->('--json');
    my $j = decode_json($out);
    is_deeply([ sort keys %$j ], [qw(base errors hosts ok pools tenants total)], 'json: the keys (base: the hosts of TYPE BASE, listed apart)');
    ok($j->{ok}, 'json: ok');
    is_deeply([ sort keys %{ $j->{hosts}[0] } ], [qw(host id labels mem_mib ok vcpus workloads)], 'json: a host row');
    is_deeply([ sort keys %{ $j->{hosts}[0]{mem_mib} } ], [qw(committed limit remaining)], 'json: host memory');
    is_deeply([ sort keys %{ $j->{hosts}[0]{vcpus} } ], [qw(committed guest_cpus ratio)], 'json: host vcpus');
    is_deeply([ sort keys %{ $j->{pools}[0] } ], [qw(committed_mib host ok pool remaining_mib size_mib)], 'json: a pool row');
    is_deeply([ sort keys %{ $j->{tenants}[0] } ], [qw(allocation exceeds placement tenant used)], 'json: a tenant row');
    is($j->{total}{mem_mib}{committed}, 3584, 'json: the total');
    # a host that cannot be read: exit 1, the report still printed
    {
        local $ENV{"FAKE_HOST_RESOURCES_$StorageFixture::MAC2"} = "node says hi\n";
        ($rc, $out, $err) = $cap->();
        is($rc, 1, 'an unreadable host: exit 1');
        like($out, qr/sch-002 \(UNREADABLE\)/, 'the host is named in the text');
        like($out, qr/NOT OK:/, 'with the complaint');
        ($rc, $out) = $cap->('--json');
        is($rc, 1, 'json: exit 1 too');
        my $jj = decode_json($out);
        ok(!$jj->{ok} && !$jj->{total}{complete}, 'json: not ok, total not complete');
        ok(!exists $jj->{total}{mem_mib}{limit}, 'json: no limit in the total');
    }
    {
        local $ENV{FAKE_POOL_INSPECT} = "node says hi\n";
        ($rc, $out, $err) = $cap->();
        is($rc, 1, 'a pool whose size the node does not give: exit 1');
        like($out, qr/storage pool sch-001\/lab: the node reports no pool size/, 'named');
    }
    {
        local $ENV{FAKE_RUN_RC} = 1;
        ($rc, $out, $err) = $cap->();
        is($rc, 1, 'no node answers: exit 1');
        like($out, qr/the node did not answer|host-resources exited|not a run result/, 'the reason is given') or diag $out;
    }
    ($rc, $out, $err) = $cap->('extra');
    is($rc, 2, 'an argument: usage');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-workload', [ 'capacity', '--dry-run' ]);
    is($rc, 2, '--dry-run: usage');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-workload', [ 'capacity', '--tenant', 'acme' ]);
    is($rc, 2, '--tenant: usage');
    # read-only: nothing written, nothing but the read calls sent
    my @sent = grep { !/\b(?:host-resources|storage-pool-inspect)\b/ } TenantFixture::calls($tmp);
    is(scalar(@sent), 0, 'no node call but the two read-only ones');
}

done_testing;
