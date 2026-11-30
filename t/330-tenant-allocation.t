#!/usr/bin/env perl
# The allocation of a tenant (docs/TENANTS.md): HPS::Allocation and bin/hps-tenant-admin
# set, show, list and unset, with their validation and their refusals.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $reg = $f->{reg};

sub admin { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) }
my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt');
my @good = (@base, '--single-copy');

#--- the module: figures and nets
{
    ok(HPS::Allocation::valid_figure('mem_mib', 256), 'the smallest memory');
    ok(!HPS::Allocation::valid_figure('mem_mib', 255), 'one under it');
    ok(!HPS::Allocation::valid_figure('vcpus', 0), 'zero vcpus');
    ok(!HPS::Allocation::valid_figure('workloads', '01'), 'a leading zero');
    ok(!HPS::Allocation::valid_figure('disk_gib', '5G'), 'a unit');
    ok(!HPS::Allocation::valid_figure('disk_gib', -1), 'negative');
    ok(!HPS::Allocation::valid_figure('disk_gib', 1.5), 'fractional');
    ok(!HPS::Allocation::valid_figure('disk_gib', [5]), 'a list');
    ok(!HPS::Allocation::valid_figure('disk_gib', undef), 'undef');
    ok(!HPS::Allocation::valid_figure('nonsense', 5), 'an unknown figure');
    my $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => [ 'db', 'mgmt', 'db' ] }, layout => StorageFixture::layout());
    is_deeply($a->{nets}, [ 'db', 'mgmt' ], 'nets are sorted and unique');
    ok(!exists $a->{host}, 'no host: none stored');
    my $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['nope'] }, layout => StorageFixture::layout()); 1 } ? undef : $@;
    like($e && $e->message, qr/network 'nope' is not in the cluster's network_layout/, 'a net outside the layout is refused');
    $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => [] }) ; 1 } ? undef : $@;
    like($e && $e->message, qr/nets must be a non-empty list/, 'no nets is refused');
    $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['Bad Net'] }); 1 } ? undef : $@;
    like($e && $e->message, qr/not a network name/, 'a malformed net name is refused');
    my $fab = StorageFixture::layout();
    $fab->{sw} = { bridge => 'br-sw', kind => 'fabric' };
    $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['sw'] }, layout => $fab); 1 } ? undef : $@;
    like($e && $e->message, qr/fabric/, 'a fabric network cannot be given to a tenant');
    for my $h ('a b', "a\n", '-x', '', 'a/b', ('a' x 70)) {
        $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => $h }); 1 } ? undef : $@;
        ok($e, 'host ' . ($h =~ s/\n/\\n/r) . ' is refused');
    }
}

#--- set
{
    my ($rc, $out, $err) = admin('set', 'acme', @good, '--host', 'sch-001');
    is($rc, 0, 'set exits 0') or diag $err;
    like($out, qr/^set ok: allocation of tenant acme set$/m, 'set says so');
    like($out, qr/workloads\s+0 of 3 workloads/, 'and shows the use');
    like($out, qr/memory\s+0 of 4096 MiB/, 'memory');
    like($out, qr/disk\s+0 of 100 GiB \(every leg counted\)/, 'disk');
    like($out, qr/networks\s+mgmt/, 'networks');
    like($out, qr/host\s+sch-001/, 'host');
    my $rec = $reg->cluster_get_json('lab', 'tenant_allocation_acme');
    is_deeply([ @$rec{qw(mem_mib vcpus disk_gib workloads)} ], [ 4096, 4, 100, 3 ], 'the cluster key holds the figures as numbers');
    is_deeply($rec->{nets}, ['mgmt'], 'and the nets');
    is_deeply($rec->{hosts}, ['sch-001'], 'and the host, stored as a list of one');
    ok(!exists $rec->{host}, 'with no scalar host');
    is($rec->{set_by}, 'tester', 'and who set it');
    ok(defined $rec->{set_at}, 'and when');
    like(slurp_key($f, 'acme'), qr/"mem_mib"\s*:\s*4096/, 'plain JSON on disk');

    ($rc, $out) = admin('set', 'acme', '--mem-mib', 8192, '--vcpus', 8, '--disk-gib', 200, '--workloads', 6, '--net', 'mgmt', '--net', 'db', '--single-copy');
    is($rc, 0, 'set again replaces it');
    like($out, qr/allocation of tenant acme replaced/, 'says replaced');
    $rec = $reg->cluster_get_json('lab', 'tenant_allocation_acme');
    is_deeply([ $rec->{mem_mib}, $rec->{nets} ], [ 8192, [ 'db', 'mgmt' ] ], 'the whole allocation was replaced');
    ok(!exists $rec->{host}, 'a set without --host leaves none (it replaces, not merges)');
    admin('set', 'acme', @good, '--host', 'sch-001');

    ($rc, $out) = admin('set', 'beta', @good);
    is($rc, 0, 'a second tenant, no host');
    like($out, qr/host\s+none/, 'the host reads none');
}

#--- set: refusals and usage, and nothing stored
{
    my %case = (
        'no figure'                  => [ 'set', 'x1', '--net', 'mgmt' ],
        'no net'                     => [ 'set', 'x1', '--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3 ],
        'no memory'                  => [ 'set', 'x1', '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt' ],
        'no tenant'                  => [ 'set', @good ],
        'a bad tenant'               => [ 'set', 'Acme', @good ],
        'two tenants'                => [ 'set', 'x1', 'x2', @good ],
        'an unknown option'          => [ 'set', 'x1', @good, '--all' ],
        'an unknown verb'            => [ 'frobnicate', 'x1' ],
        'no verb'                    => [],
        'list with a tenant'         => [ 'list', 'x1' ],
        'show without a tenant'      => ['show'],
        'unset with a figure'        => [ 'unset', 'x1', '--vcpus', 4 ],
        'show with a figure'         => [ 'show', 'x1', '--mem-mib', 5 ],
    );
    for my $what (sort keys %case) {
        my ($rc, $out) = admin(@{ $case{$what} });
        is($rc, 2, "usage: $what -> 2");
        is($out, '', "usage: $what: nothing on stdout");
    }
    for my $bad (
        [ '--mem-mib', 255 ], [ '--mem-mib', 'lots' ], [ '--mem-mib', '4096M' ], [ '--mem-mib', 0 ], [ '--mem-mib', -5 ], [ '--mem-mib', '04096' ],
        [ '--vcpus', 0 ], [ '--vcpus', 5000 ], [ '--disk-gib', 0 ], [ '--disk-gib', '1.5' ], [ '--workloads', 0 ], [ '--workloads', 10001 ],
        [ '--net', 'nope' ], [ '--net', 'Mgmt' ], [ '--host', 'no-such-host' ], [ '--host', 'a b' ],
    ) {
        my %o = (mem => 4096, vcpus => 4, disk => 100, wl => 3);
        my @args = ('set', 'x1', '--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt');
        my ($k, $v) = @$bad;
        if ($k eq '--net' || $k eq '--host') { push @args, $k, $v }
        else {
            for my $i (0 .. $#args - 1) { if ($args[$i] eq $k) { $args[ $i + 1 ] = $v; last } }
        }
        my ($rc, $out, $err) = admin(@args);
        is($rc, 3, "set with $k $v: refused (3)") or diag $err;
        like($err, qr/^hps-tenant-admin: /, "set with $k $v: says why");
    }
    ok(!$reg->cluster_exists('lab', 'tenant_allocation_x1'), 'no refusal stored anything');
    my ($rc, $out, $err) = admin('set', 'x1', @good, '--net', 'nope');
    is($rc, 3, 'one bad net among good ones: refused');
    ok(!$reg->cluster_exists('lab', 'tenant_allocation_x1'), 'and nothing stored');
}

#--- show and list
{
    my ($rc, $out, $err) = admin('show', 'acme');
    is($rc, 0, 'show exits 0');
    like($out, qr/^tenant acme$/m, 'show: the tenant');
    ($rc, $out) = admin('show', 'acme', '--json');
    my $j = decode_json($out);
    is($j->{allocation}{mem_mib}, 4096, 'show --json: the allocation');
    is_deeply($j->{used}, { workloads => 0, mem_mib => 0, vcpus => 0, disk_gib => 0, segments => 0 }, 'show --json: nothing used yet');
    ($rc, $out, $err) = admin('show', 'nobody');
    is($rc, 4, 'show of a tenant without an allocation: not found (4)');
    like($err, qr/tenant nobody has no allocation/, 'says so');
    ($rc, $out) = admin('list');
    like($out, qr/^tenant acme$/m, 'list: acme');
    like($out, qr/^tenant beta$/m, 'list: beta');
    ($rc, $out) = admin('list', '--json');
    is_deeply([ map { $_->{tenant} } @{ decode_json($out)->{allocations} } ], [ 'acme', 'beta' ], 'list --json: sorted');
    # the use shows
    $wl->define('web', TenantFixture::js(TenantFixture::odef('web', 'acme', mem => 1024)));
    ($rc, $out) = admin('show', 'acme', '--json');
    is_deeply(decode_json($out)->{used}, { workloads => 1, mem_mib => 1024, vcpus => 1, disk_gib => 10, segments => 0 }, 'show: the use of a defined workload');
    ($rc, $out) = admin('show', 'acme');
    like($out, qr/memory\s+1024 of 4096 MiB/, 'show: memory use');
    like($out, qr/disk\s+10 of 100 GiB/, 'show: disk use');
}

#--- unset
{
    my ($rc, $out, $err) = admin('unset', 'acme');
    is($rc, 3, 'unset is refused while the tenant owns a workload');
    like($err, qr/tenant acme owns 1 workload \(web\)/, 'naming it');
    ok($reg->cluster_exists('lab', 'tenant_allocation_acme'), 'and the allocation stays');
    # a record alone (no definition) is owned too
    unlink $wl->definition_path('web');
    StorageFixture::write_def($f, TenantFixture::odef('web2', 'beta'));
    $wl->run('create', 'web2');
    unlink $wl->definition_path('web2');
    ($rc, $out, $err) = admin('unset', 'beta');
    is($rc, 3, 'a record that carries the tenant counts, with no definition');
    StorageFixture::write_def($f, TenantFixture::odef('web2', 'beta'));
    $wl->run('destroy', 'web2', forget => 1);
    ($rc, $out, $err) = admin('unset', 'acme');
    is($rc, 0, 'unset exits 0 when the tenant owns nothing') or diag $err;
    like($out, qr/^unset ok: allocation of tenant acme removed$/, 'says so');
    ok(!$reg->cluster_exists('lab', 'tenant_allocation_acme'), 'the key is gone');
    ($rc, $out, $err) = admin('unset', 'acme');
    is($rc, 4, 'unset again: not found');
    ($rc, $out, $err) = admin('unset', 'Acme');
    is($rc, 2, 'unset of a bad tenant: usage');
    # a tenant that is a prefix is not the owner
    StorageFixture::write_def($f, TenantFixture::odef('long', 'beta-two'));
    ($rc) = admin('unset', 'beta');
    is($rc, 0, 'a tenant named beta-two does not hold beta\'s allocation');
}

#--- an allocation that is stored and not well formed
{
    $reg->cluster_set('lab', 'tenant_allocation_odd', { mem_mib => 'many', vcpus => 4, disk_gib => 10, workloads => 1, nets => ['mgmt'] });
    my $e = eval { HPS::Allocation::get($reg, 'lab', 'odd'); 1 } ? undef : $@;
    like($e && $e->message, qr/the allocation of tenant odd is not readable/, 'get refuses it, never reads it as none');
    $reg->cluster_set('lab', 'tenant_allocation_odd2', 'a string');
    $e = eval { HPS::Allocation::get($reg, 'lab', 'odd2'); 1 } ? undef : $@;
    like($e && $e->message, qr/not readable \(not an object\)/, 'a string is not an allocation');
    my ($rc, $out, $err) = admin('show', 'odd');
    is($rc, 3, 'show of it: refused, not "no allocation"');
    ($rc, $out, $err) = admin('unset', 'odd');
    is($rc, 0, 'but the operator can remove it') or diag $err;
}

#--- where the disks go: two disk hosts (mirrored) or one with single copy, said outright
{
    my ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 0, 'set with two disk hosts exits 0') or diag $err;
    like($out, qr/^  disks\s+mirrored: copies on sch-001 and sch-002$/m, 'set says the disks are mirrored, and across which hosts');
    my $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    is_deeply($rec->{disk_hosts}, [ 'sch-001', 'sch-002' ], 'the stored allocation holds the disk hosts');
    ok(!exists $rec->{single_copy}, 'and no single_copy');
    is_deeply(HPS::Allocation::placement($rec), { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'placement: mirrored, across both hosts');
    ($rc, $out) = admin('show', 'mir', '--json');
    is_deeply(decode_json($out)->{placement}, { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'show --json: the placement');
    ($rc, $out) = admin('list');
    like($out, qr/mirrored: copies on sch-001 and sch-002/, 'list: the mode');

    # two storage hosts and a thin compute host: both copies remote
    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'tch-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 0, 'a thin compute host with two storage hosts') or diag $err;
    like($out, qr/mirrored: copies on sch-001 and sch-002/, 'mirrored');

    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--single-copy');
    is($rc, 0, 'one disk host with --single-copy exits 0 and replaces') or diag $err;
    like($out, qr/^  disks\s+single copy on sch-001$/m, 'set says single copy');
    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--single-copy');
    is($rc, 0, '--single-copy alone: the one copy is on the compute host') or diag $err;
    $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    is_deeply($rec->{disk_hosts}, ['sch-001'], 'stored as the one disk host');
    ok($rec->{single_copy} == 1, 'and single_copy');
    is_deeply(HPS::Allocation::placement($rec), { mode => 'single-copy', hosts => ['sch-001'] }, 'placement: single-copy');
    ($rc, $out) = admin('show', 'mir');
    like($out, qr/disks\s+single copy on sch-001/, 'show: single copy');

    my %refused = (
        'neither disk hosts nor --single-copy'  => [ 'set', 'mir', @base, '--host', 'sch-001' ],
        'neither, and no host'                  => [ 'set', 'mir', @base ],
        'two disk hosts and --single-copy'      => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002', '--single-copy' ],
        'one disk host without --single-copy'   => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-002' ],
        'the same disk host twice'              => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-002', '--disk-host', 'sch-002' ],
        'the same host by MAC'                  => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-002', '--disk-host', $TenantFixture::MAC2 ],
        'three disk hosts'                      => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'a1', '--disk-host', 'a2', '--disk-host', 'a3' ],
        'disk hosts without a compute host'     => [ 'set', 'mir', @base, '--disk-host', 'sch-001', '--disk-host', 'sch-002' ],
        'an unknown disk host'                  => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'no-such-host' ],
        'a malformed disk host'                 => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'a b' ],
        'a single copy on a thin compute host'  => [ 'set', 'mir', @base, '--host', 'tch-001', '--single-copy' ],
        'a single remote copy on a thin host'   => [ 'set', 'mir', @base, '--host', 'tch-001', '--disk-host', 'sch-001', '--single-copy' ],
        'a thin disk host (no pool)'            => [ 'set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'tch-001' ],
    );
    my %why = (
        'neither disk hosts nor --single-copy'  => qr/say where the copies of the disks go \(two disk hosts to mirror\) or that there is one copy \(single copy\)/,
        'neither, and no host'                  => qr/say where the copies/,
        'two disk hosts and --single-copy'      => qr/two disk hosts are a mirror/,
        'one disk host without --single-copy'   => qr/one disk host is a single copy: say so with single copy/,
        'the same disk host twice'              => qr/is given twice/,
        'the same host by MAC'                  => qr/are the same host/,
        'three disk hosts'                      => qr/one or two storage hosts/,
        'disk hosts without a compute host'     => qr/need the compute host/,
        'an unknown disk host'                  => qr/not a host in the registry/,
        'a malformed disk host'                 => qr/disk host must be a host name or MAC/,
        'a single copy on a thin compute host'  => qr/compute host 'tch-001' has no storage pool of its own \(a thin compute host holds no copy\)/,
        'a single remote copy on a thin host'   => qr/a single copy cannot be a remote leg \(.*a disk with one leg needs a local \{host,pool\} leg\)/,
        'a thin disk host (no pool)'            => qr/has no storage pool/,
    );
    for my $what (sort keys %refused) {
        ($rc, $out, $err) = admin(@{ $refused{$what} });
        is($rc, 3, "set with $what: refused (3)") or diag $err;
        like($err, $why{$what}, "set with $what: says why");
    }
    $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    ok($rec->{single_copy} == 1 && @{ $rec->{disk_hosts} } == 1, 'no refusal changed the stored allocation');
    for my $opt (['--disk-host', 'sch-002'], ['--single-copy']) {
        ($rc) = admin('show', 'mir', @$opt);
        is($rc, 2, "show with $opt->[0]: usage");
    }

    # a host with no pool recorded cannot hold a copy
    $reg->host_unset($TenantFixture::MAC2, 'storage_pool');
    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 3, 'a disk host with neither storage_pool nor storage_state: refused');
    like($err, qr/no storage pool recorded \(neither storage_pool nor storage_state\)/, 'with what is checked');
    $reg->host_set($TenantFixture::MAC2, 'storage_state', 'up');
    ($rc) = admin('set', 'mir', @base, '--host', 'sch-001', '--disk-host', 'sch-001', '--disk-host', 'sch-002');
    is($rc, 0, 'storage_state alone is a pool recorded');
    $reg->host_unset($TenantFixture::MAC2, 'storage_state');
    $reg->host_set($TenantFixture::MAC2, 'storage_pool', 'lab');

    # an allocation stored before the choice existed is read as it is: neither answer
    $reg->cluster_set('lab', 'tenant_allocation_old', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001' });
    my $old = HPS::Allocation::get($reg, 'lab', 'old');
    is_deeply(HPS::Allocation::placement($old), { mode => 'unchosen', hosts => [] }, 'an older allocation: unchosen, neither mirrored nor single-copy');
    ($rc, $out) = admin('show', 'old');
    like($out, qr/disks\s+NOT CHOSEN/, 'show says it is not chosen');
    ($rc, $out) = admin('show', 'old', '--json');
    is(decode_json($out)->{placement}{mode}, 'unchosen', 'show --json: unchosen');
    my $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'sch-001', single_copy => 1, disk_hosts => [ 'sch-001', 'sch-002' ] }); 1 } ? undef : $@;
    like($e && $e->message, qr/two disk hosts are a mirror/, 'the module refuses both as well');
    $reg->cluster_set('lab', 'tenant_allocation_both', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001', single_copy => 1, disk_hosts => [ 'sch-001', 'sch-002' ] });
    $e = eval { HPS::Allocation::get($reg, 'lab', 'both'); 1 } ? undef : $@;
    like($e && $e->message, qr/not readable/, 'a stored allocation that holds both is not readable');
    admin('unset', $_) for qw(mir old both);
}

sub slurp_key { my ($fx, $t) = @_; return TenantFixture::slurp("$fx->{base}/clusters/lab/cluster.db/tenant_allocation_$t.json") }

done_testing;
