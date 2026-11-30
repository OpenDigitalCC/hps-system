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
    is($rec->{host}, 'sch-001', 'and the host');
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
    is_deeply($j->{used}, { workloads => 0, mem_mib => 0, vcpus => 0, disk_gib => 0 }, 'show --json: nothing used yet');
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
    is_deeply(decode_json($out)->{used}, { workloads => 1, mem_mib => 1024, vcpus => 1, disk_gib => 10 }, 'show: the use of a defined workload');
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

#--- where the disks go: a mirror host, or single copy said outright (the second copy of every disk)
{
    my ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--mirror-host', 'sch-002');
    is($rc, 0, 'set with a mirror host exits 0') or diag $err;
    like($out, qr/^  disks\s+mirrored: first copy on sch-001, second copy on sch-002$/m, 'set says the disks are mirrored, and across which hosts');
    my $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    is($rec->{mirror_host}, 'sch-002', 'the stored allocation holds the mirror host');
    ok(!exists $rec->{single_copy}, 'and no single_copy');
    is_deeply(HPS::Allocation::placement($rec), { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'placement: mirrored, across both hosts');
    ($rc, $out) = admin('show', 'mir', '--json');
    my $j = decode_json($out);
    is_deeply($j->{placement}, { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'show --json: the placement');
    ($rc, $out) = admin('list');
    like($out, qr/mirrored: first copy on sch-001, second copy on sch-002/, 'list: the mode');

    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--single-copy');
    is($rc, 0, 'set with --single-copy exits 0 and replaces') or diag $err;
    like($out, qr/^  disks\s+single-copy: one copy on sch-001$/m, 'set says single-copy');
    $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    ok(!exists $rec->{mirror_host} && $rec->{single_copy} == 1, 'the replacement holds single_copy and no mirror host');
    is_deeply(HPS::Allocation::placement($rec), { mode => 'single-copy', hosts => ['sch-001'] }, 'placement: single-copy');
    ($rc, $out) = admin('show', 'mir');
    like($out, qr/disks\s+single-copy/, 'show: single-copy');

    my %refused = (
        'neither a mirror host nor --single-copy'  => [ 'set', 'mir', @base, '--host', 'sch-001' ],
        'neither, and no host'                     => [ 'set', 'mir', @base ],
        'both'                                     => [ 'set', 'mir', @base, '--host', 'sch-001', '--mirror-host', 'sch-002', '--single-copy' ],
        'the mirror host equal to the compute host' => [ 'set', 'mir', @base, '--host', 'sch-001', '--mirror-host', 'sch-001' ],
        'a mirror host without a compute host'     => [ 'set', 'mir', @base, '--mirror-host', 'sch-002' ],
        'an unknown mirror host'                   => [ 'set', 'mir', @base, '--host', 'sch-001', '--mirror-host', 'no-such-host' ],
        'a malformed mirror host'                  => [ 'set', 'mir', @base, '--host', 'sch-001', '--mirror-host', 'a b' ],
    );
    my %why = (
        'neither a mirror host nor --single-copy'  => qr/say where the second copy .* \(a mirror host\) or .* \(single copy\)/,
        'neither, and no host'                     => qr/say where the second copy/,
        'both'                                     => qr/not both/,
        'the mirror host equal to the compute host' => qr/must differ from the compute host/,
        'a mirror host without a compute host'     => qr/needs the compute host/,
        'an unknown mirror host'                   => qr/not a host in the registry/,
        'a malformed mirror host'                  => qr/mirror host must be a host name or MAC/,
    );
    for my $what (sort keys %refused) {
        ($rc, $out, $err) = admin(@{ $refused{$what} });
        is($rc, 3, "set with $what: refused (3)") or diag $err;
        like($err, $why{$what}, "set with $what: says why");
    }
    $rec = $reg->cluster_get_json('lab', 'tenant_allocation_mir');
    ok($rec->{single_copy} == 1 && !exists $rec->{mirror_host}, 'no refusal changed the stored allocation');
    for my $opt ('--mirror-host', '--single-copy') {
        ($rc) = admin('show', 'mir', $opt, ($opt eq '--mirror-host' ? 'sch-002' : ()));
        is($rc, 2, "show with $opt: usage");
    }

    # the same machine named by its MAC is the same host
    ($rc, $out, $err) = admin('set', 'mir', @base, '--host', 'sch-001', '--mirror-host', $StorageFixture::MAC);
    is($rc, 3, 'the compute host named by its MAC is still the compute host') or diag $err;
    like($err, qr/is the compute host/, 'with the reason');

    # an allocation stored before the choice existed is read as it is: neither answer
    $reg->cluster_set('lab', 'tenant_allocation_old', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001' });
    my $old = HPS::Allocation::get($reg, 'lab', 'old');
    is_deeply(HPS::Allocation::placement($old), { mode => 'unchosen', hosts => [] }, 'an older allocation: unchosen, neither mirrored nor single-copy');
    ($rc, $out) = admin('show', 'old');
    like($out, qr/disks\s+NOT CHOSEN/, 'show says it is not chosen');
    ($rc, $out) = admin('show', 'old', '--json');
    is(decode_json($out)->{placement}{mode}, 'unchosen', 'show --json: unchosen');
    my $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'sch-001', single_copy => 1, mirror_host => 'sch-002' }); 1 } ? undef : $@;
    like($e && $e->message, qr/not both/, 'the module refuses both as well');
    $reg->cluster_set('lab', 'tenant_allocation_both', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001', single_copy => 1, mirror_host => 'sch-002' });
    $e = eval { HPS::Allocation::get($reg, 'lab', 'both'); 1 } ? undef : $@;
    like($e && $e->message, qr/not readable/, 'a stored allocation that holds both is not readable');
    admin('unset', $_) for qw(mir old both);
}

sub slurp_key { my ($fx, $t) = @_; return TenantFixture::slurp("$fx->{base}/clusters/lab/cluster.db/tenant_allocation_$t.json") }

done_testing;
