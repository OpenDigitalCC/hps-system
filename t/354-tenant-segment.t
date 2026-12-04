#!/usr/bin/env perl
# hps-tenant <tenant> segment create, remove and list, and the allocation's segments figure
# (hps-tenant-admin set --segments, show, list, unset), hps-workload capacity's "N of M": the cap, the one
# refusal for a segment that is not the tenant's (another tenant's, a hand-written network, none: the same
# text and exit status), a tenant define that names its own new segment (accepted) or another tenant's
# (refused), a host not built (exit 4), unset refused while the tenant owns a segment, show flagging a net
# the layout no longer has. The refusals are tested harder than the successes.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use TenantFixture;
use SegmentFixture;
use HPS::Capacity;
use HPS::Segment;
use HPS::Vxlan;
use HPS::Allocation;

my ($f, $wl, $tmp, $env) = SegmentFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $reg = $f->{reg};
my $js = JSON::PP->new->canonical;

sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub admin { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) }
sub seg { return TenantFixture::run_cli($tmp, 'hps-segment', [@_]) }
sub tdefine { my ($t, $name, $def, @flags) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => $js->encode($def)) }
sub layout { return $reg->cluster_get_json('lab', 'network_layout') }
sub alloc { return HPS::Allocation::get($reg, 'lab', $_[0]) }
sub node_calls { return [ grep { /net-vxlan-(?:ensure|remove)/ } TenantFixture::calls($tmp) ] }
sub reset_calls { unlink "$tmp/args"; return }
sub norm { my ($t, $name) = @_; $t =~ s/\Q$name\E/<NAME>/g; return $t }

TenantFixture::alloc($f, 'acme', nets => ['mgmt'], host => 'sch-001', segments => 2);
TenantFixture::alloc($f, 'beta', nets => ['mgmt'], host => 'sch-001', segments => 1);
TenantFixture::alloc($f, 'nocap', nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'acme-evil', nets => ['mgmt'], host => 'sch-001', segments => 3);

#=== usage ============================================================================================
{
    my %case = (
        'segment alone'            => [ 'acme', 'segment' ],
        'an unknown sub-verb'      => [ 'acme', 'segment', 'show', 'lan' ],
        'create without a name'    => [ 'acme', 'segment', 'create' ],
        'create with two names'    => [ 'acme', 'segment', 'create', 'a', 'b' ],
        'remove without a name'    => [ 'acme', 'segment', 'remove' ],
        'list with a name'         => [ 'acme', 'segment', 'list', 'lan' ],
        '--forget'                 => [ 'acme', 'segment', 'remove', 'lan', '--forget' ],
        '--over'                   => [ 'acme', 'segment', 'create', 'lan', '--over', 'transit' ],
        '--tenant'                 => [ 'acme', 'segment', 'create', 'lan', '--tenant', 'beta' ],
    );
    reset_calls();
    for my $what (sort keys %case) {
        my ($rc) = tenant(@{ $case{$what} });
        is($rc, 2, "usage: $what exits 2");
    }
    is_deeply(node_calls(), [], 'no usage error called a node');
    is_deeply([ sort keys %{ layout() } ], [qw(client db mgmt transit)], 'and none changed the layout');
}

#=== create ===============================================================================================
{
    reset_calls();
    my ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'lan');
    is($rc, 0, 'create exits 0') or diag $err;
    is($out, "segment create ok: acme-lan\n", 'one line, the full name');
    is($err, '', 'nothing on stderr');
    is(scalar(@{ node_calls() }), 3, 'built on every transit host');
    my $e = layout()->{'acme-lan'};
    is($e->{tenant}, 'acme', 'the layout entry has the tenant');
    is_deeply(alloc('acme')->{nets}, [ 'acme-lan', 'mgmt' ], 'the allocation lists it');
    unlike($out . $err, qr/vni|br-s|transit|tch-|10\.11/i, 'the tenant is told nothing of numbers, bridges or hosts');

    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'lan');
    is($rc, 3, 'the same short name again: refused');
    is($err, "hps-tenant: segment create lan: the segment acme-lan exists already\n", 'told it exists');
    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'second', '--json');
    is($rc, 0, 'a second, with --json');
    is_deeply(decode_json($out), { segment => 'acme-second', tenant => 'acme', verb => 'segment create', ok => JSON::PP::true, pending_hosts => 0 }, 'its JSON');
    is(layout()->{'acme-second'}{vni}, 10001, 'the next number');

    # the cap: 2 of 2
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'third');
    is($rc, 3, 'beyond the cap: refused (3)');
    is($err, "hps-tenant: segment create third: tenant acme: segments would exceed the allocation: limit 2, in use 2, requested 1; 0 remain\n", 'a plain message with the figures');
    ok(!exists layout()->{'acme-third'}, 'nothing written');
    is_deeply(node_calls(), [], 'no node called');

    # a tenant with the default cap of 0
    ($rc, $out, $err) = tenant('nocap', 'segment', 'create', 'lan');
    is($rc, 3, 'the default figure is 0: the tenant cannot create');
    like($err, qr/limit 0, in use 0, requested 1; 0 remain/, 'says limit 0');
    # a tenant with no allocation
    ($rc, $out, $err) = tenant('stranger', 'segment', 'create', 'lan');
    is($rc, 3, 'a tenant with no allocation: refused');
    like($err, qr/tenant stranger has no allocation/, 'says so');
    # names
    for my $bad ('Lan', '1lan', 'a_b', 'a' x 17, 'lan.x') {
        ($rc) = tenant('beta', 'segment', 'create', $bad);
        is($rc, 3, "a short name of '$bad': refused") or next;
    }
    ok(!grep({ /^beta-/ } keys %{ layout() }), 'none of them was written');
    # the operator's create is not capped, but counts
    ($rc, $out, $err) = seg('create', 'ops', '--tenant', 'acme');
    is($rc, 0, 'the operator creates beyond the cap') or diag $err;
    is(scalar(HPS::Vxlan::segments(layout(), tenant => 'acme')), 3, 'and it counts: 3 segments');
    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'more');
    like($err, qr/limit 2, in use 3, requested 1; 0 remain/, 'the tenant is then over the figure');
}

#=== list ==================================================================================================
{
    my ($rc, $out, $err) = tenant('acme', 'segment', 'list');
    is($rc, 0, 'list exits 0');
    like($out, qr/^segments: 3 of 2$/m, 'the use against the cap (over, by the operator\'s own act)');
    like($out, qr/^NAME\s+MTU\s+WORKLOADS$/m, 'the columns');
    like($out, qr/^acme-lan\s+8950\s+0$/m, 'a segment by its full name');
    unlike($out, qr/vni|br-s|transit|client|mgmt/i, 'no number, bridge or other network');
    ($rc, $out) = tenant('beta', 'segment', 'list');
    like($out, qr/^segments: 0 of 1$/m, "another tenant's list: none of acme's");
    unlike($out, qr/acme/, 'no name of acme');
    ($rc, $out) = tenant('stranger', 'segment', 'list');
    is($rc, 0, 'a tenant with no allocation lists nothing');
    like($out, qr/^segments: 0 of 0$/m, 'of 0');
    ($rc, $out) = tenant('acme', 'segment', 'list', '--json');
    my $j = decode_json($out);
    is_deeply([ map { $_->{name} } @{ $j->{segments} } ], [qw(acme-lan acme-ops acme-second)], 'list --json');
    is_deeply([ @$j{qw(tenant used limit)} ], [ 'acme', 3, 2 ], 'with the figures');
}

#=== remove: the one refusal ======================================================================================
{
    TenantFixture::alloc($f, 'beta', nets => ['mgmt'], host => 'sch-001', segments => 1);
    my ($rc) = tenant('beta', 'segment', 'create', 'priv');
    is($rc, 0, 'beta has a segment of its own');
    seg('create', 'plain');    # a segment of no tenant
    reset_calls();
    my $before = $reg->cluster_get('lab', 'network_layout');
    my $a_before = $reg->cluster_get('lab', 'tenant_allocation_acme');
    my %line;
    for my $n ('beta-priv', 'priv', 'plain', 'client', 'mgmt', 'transit', 'nosuch', 'acme-nosuch', 'Bad-Name', 'beta-lan', 'x' x 60) {
        my ($rc, $out, $err) = tenant('acme', 'segment', 'remove', $n);
        is($rc, 3, "remove $n: exit 3");
        is($out, '', "remove $n: no stdout");
        like($err, qr/^hps-tenant: no segment \S+ of tenant acme\n\z/, "remove $n: the one line");
        my $shown = $n =~ s/[^A-Za-z0-9._-]/?/gr;
        $shown = substr($shown, 0, 48) . '...' if length $shown > 48;
        $line{ norm($err, $shown) } = 1;
    }
    is(scalar(keys %line), 1, 'the refusal is the same line whichever the name (another tenant\'s, none\'s, hand-written, missing)') or diag(join "\n", keys %line);
    is_deeply(node_calls(), [], 'no node was called');
    is($reg->cluster_get('lab', 'network_layout'), $before, 'the layout is unchanged');
    is($reg->cluster_get('lab', 'tenant_allocation_acme'), $a_before, 'the allocation is unchanged');
    # the same by the full name of its own segment, wrong tenant spelled
    ($rc, my $out, my $err) = tenant('acme-evil', 'segment', 'remove', 'acme-lan');
    is($rc, 3, "a tenant whose name starts the same does not own acme's segment");
    like($err, qr/^hps-tenant: no segment acme-lan of tenant acme-evil$/, 'the same line');
    ok(exists layout()->{'acme-lan'}, 'still there');
}

#=== remove: its own ==================================================================================================
{
    reset_calls();
    my ($rc, $out, $err) = tenant('acme', 'segment', 'remove', 'lan');
    is($rc, 0, 'remove by the short name') or diag $err;
    is($out, "segment remove ok: acme-lan\n", 'one line, the full name');
    is(scalar(@{ node_calls() }), 3, 'net-vxlan-remove on every transit host');
    ok(!exists layout()->{'acme-lan'}, 'gone from the layout');
    ok(!grep({ $_ eq 'acme-lan' } @{ alloc('acme')->{nets} }), 'and from the allocation');
    ($rc, $out, $err) = tenant('acme', 'segment', 'remove', 'acme-second', '--json');
    is($rc, 0, 'remove by the full name, --json');
    is(decode_json($out)->{segment}, 'acme-second', 'its JSON');
    ($rc, $out, $err) = tenant('acme', 'segment', 'remove', 'lan');
    is($rc, 3, 'a second remove: the one refusal');
    is($err, "hps-tenant: no segment lan of tenant acme\n", 'its text');
    # a hand-written network is never removed, whatever the tenant types
    ($rc) = tenant('acme', 'segment', 'remove', 'mgmt');
    is($rc, 3, 'mgmt: refused');
    ok(exists layout()->{mgmt}, 'mgmt is there');
}

#=== remove: refused while a workload names it; hosts ====================================================================
{
    TenantFixture::alloc($f, 'beta', nets => [ 'mgmt', 'beta-priv' ], host => 'sch-001', segments => 3);
    my ($rc, $out, $err) = tenant('beta', 'segment', 'create', 'web');
    is($rc, 0, 'beta makes beta-web');
    ($rc, $out, $err) = tdefine('beta', 'app', TenantFixture::tdef('app', nets => [ 'mgmt', 'beta-web' ]));
    is($rc, 0, 'a tenant define naming its new segment is accepted') or diag $err;
    is(decode_json(TenantFixture::slurp($wl->definition_path('app')))->{vms}[0]{nets}[1], 'beta-web', 'and stored with it');
    reset_calls();
    ($rc, $out, $err) = tenant('beta', 'segment', 'remove', 'web');
    is($rc, 3, 'remove while a workload names it: refused');
    is($err, "hps-tenant: segment remove web: the segment beta-web is used by a workload of yours (app): destroy it, or define it without the segment, first\n", 'in plain words, naming the tenant\'s own workload (a stored definition with no machine too)');
    # a holder of another owner is counted, never named
    StorageFixture::write_def($f, TenantFixture::odef('opx', 'acme', nets => [ 'mgmt', 'beta-web' ]));
    ($rc, $out, $err) = tenant('beta', 'segment', 'remove', 'web');
    is($err, "hps-tenant: segment remove web: the segment beta-web is used by a workload of yours (app) and 1 of another owner: destroy it, or define it without the segment, first\n", 'another owner\'s workload is only counted');
    unlike($err, qr/opx/, 'its name is not shown');
    unlink $wl->definition_path('opx');
    ($rc, $out, $err) = tenant('beta', 'segment', 'remove', 'web');
    like($err, qr/workload of yours \(app\):/, 'and gone again');
    is_deeply(node_calls(), [], 'no node called');
    ok(exists layout()->{'beta-web'}, 'still there');
    # destroy the definition: removable
    ($rc) = tenant('beta', 'destroy', 'app', '--forget');
    is($rc, 0, 'beta forgets the workload');
    # another tenant's segment in a definition
    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'mine');
    is($rc, 0, 'acme makes acme-mine');
    ($rc, $out, $err) = tdefine('beta', 'app2', TenantFixture::tdef('app2', nets => [ 'mgmt', 'acme-mine' ]));
    is($rc, 3, "a tenant define naming another tenant's segment is refused");
    like($err, qr/network 'acme-mine' is not in the allocation/, 'because it is not in the allocation');
    ok(!-e $wl->definition_path('app2'), 'nothing stored');
    ($rc, $out, $err) = tdefine('beta', 'app3', TenantFixture::tdef('app3', nets => [ 'mgmt', 'plain' ]));
    is($rc, 3, 'a segment of no tenant is refused too');
    # an operator define naming it is not held (the operator's own act)
    # the host that is not built: exit 4
    TenantFixture::alloc($f, 'acme', nets => [ 'mgmt', 'acme-mine', 'acme-ops' ], host => 'sch-001', segments => 5);
    local $ENV{FAKE_NODE_EXIT} = 1;
    local $ENV{FAKE_NODE_STDERR} = 'no registered agent';
    ($rc, $out, $err) = tenant('acme', 'segment', 'create', 'late');
    is($rc, 4, 'created, but not built on the hosts: exit 4');
    like($out, qr/^segment create ok: acme-late\n  3 host\(s\) not built yet; the HPS operator has the detail\n\z/, 'two lines, no host named');
    ok(exists layout()->{'acme-late'}, 'the segment stays created');
    ($rc, $out, $err) = tenant('acme', 'segment', 'remove', 'late');
    is($rc, 4, 'removed, but not cleaned on the hosts: exit 4');
    like($out, qr/^segment remove ok: acme-late\n  3 host\(s\) not cleaned yet; the HPS operator has the detail\n\z/, 'two lines');
    ok(!exists layout()->{'acme-late'}, 'removed all the same');
}

#=== the allocation: hps-tenant-admin ===========================================================================
{
    my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--single-copy', '--host', 'sch-001');
    my ($rc, $out, $err) = admin('set', 'gamma', @base, '--segments', 4);
    is($rc, 0, 'set --segments 4') or diag $err;
    like($out, qr/^  segments   0 of 4 segments$/m, 'show: segments, used of limit');
    is(alloc('gamma')->{segments}, 4, 'stored');
    ($rc, $out) = admin('set', 'gamma', @base);
    is(alloc('gamma')->{segments}, 0, 'without --segments the figure is 0 (set replaces the whole allocation)');
    for my $bad ('x', '-1', '1001', '1.5', '') {
        ($rc, $out, $err) = admin('set', 'gamma', @base, '--segments', $bad);
        is($rc, 3, "--segments '$bad': refused") or diag $out;
    }
    ($rc, $out, $err) = admin('show', 'acme', '--json');
    my $j = decode_json($out);
    is($j->{allocation}{segments}, 5, 'show --json: the figure');
    is($j->{used}{segments}, 2, 'and the use (acme-mine and acme-ops)');
    is_deeply($j->{segments}, [qw(acme-mine acme-ops)], 'and the names');
    ($rc, $out) = admin('show', 'acme');
    like($out, qr/^  segments   2 of 5 segments \(acme-mine, acme-ops\)$/m, 'show: the text');
    ($rc, $out) = admin('list');
    like($out, qr/^tenant acme\n(?:.*\n)*?  segments   2 of 5 segments/m, 'list shows it');
    like($out, qr/^tenant nocap\n(?:.*\n)*?  segments   0 of 0 segments/m, 'and a tenant with the default');

    # set may not leave out a segment the tenant owns
    ($rc, $out, $err) = admin('set', 'acme', '--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--single-copy', '--host', 'sch-001', '--segments', 2);
    is($rc, 3, 'set without the tenant\'s own segments in --net: refused');
    like($err, qr/tenant acme owns segments acme-mine, acme-ops: give them with --net as well, or remove them first/, 'says which');
    is_deeply(alloc('acme')->{nets}, [ 'acme-mine', 'acme-ops', 'mgmt' ], 'the allocation is unchanged');
    ($rc, $out, $err) = admin('set', 'acme', '--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--net', 'acme-mine', '--net', 'acme-ops', '--single-copy', '--host', 'sch-001', '--segments', 1);
    is($rc, 0, 'with them: accepted') or diag $err;
    like($out, qr/note: the tenant already uses more than the allocation in: segments/, 'and a figure below the use is noted');
    ($rc, $out) = admin('set', 'acme', '--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--net', 'acme-mine', '--net', 'acme-ops', '--single-copy', '--host', 'sch-001', '--segments', 2);

    # unset is refused while the tenant owns segments
    ($rc, $out, $err) = admin('unset', 'acme');
    is($rc, 3, 'unset while the tenant owns segments: refused');
    like($err, qr/tenant acme owns 2 segments \(acme-mine, acme-ops\); remove them first \(hps-segment remove\)/, 'the segments are listed');
    ok(alloc('acme'), 'the allocation stays');
    seg('remove', 'acme-mine');
    seg('remove', 'acme-ops');
    ($rc, $out, $err) = admin('unset', 'acme');
    is($rc, 0, 'unset once they are gone') or diag $err;

    # show flags a listed net that is no longer in the layout
    my $l = layout();
    my %gone = %$l;
    delete $gone{db};
    TenantFixture::alloc($f, 'delta', nets => [ 'mgmt', 'db' ], host => 'sch-001');
    $reg->cluster_set('lab', 'network_layout', \%gone);
    ($rc, $out) = admin('show', 'delta');
    like($out, qr/^  networks   db \(NOT IN THE LAYOUT\), mgmt$/m, 'a net the layout no longer has is flagged');
    ($rc, $out) = admin('show', 'delta', '--json');
    is_deeply(decode_json($out)->{missing_nets}, ['db'], 'and named in the JSON');
    ($rc, $out) = admin('show', 'gamma');
    unlike($out, qr/NOT IN THE LAYOUT/, 'a tenant whose nets are all there: no flag');
    $reg->cluster_set('lab', 'network_layout', $l);
}

#=== capacity: N of M ==========================================================================================================
{
    my $w = $f->{wl}->(limits_probe => sub { return ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { return (102400, undef) });
    TenantFixture::alloc($f, 'epsilon', nets => ['mgmt'], host => 'sch-001', segments => 3);
    my $s = HPS::Segment->new(registry => $reg, runner => HostCE->new, by => 'tester', logger => sub { });
    $s->create(name => 'a', tenant => 'epsilon');
    $s->create(name => 'b', tenant => 'epsilon');
    my $r = HPS::Capacity::report($w);
    my %t = map { $_->{tenant} => $_ } @{ $r->{tenants} };
    is($t{epsilon}{used}{segments}, 2, 'capacity: the segments in use');
    is($t{epsilon}{allocation}{segments}, 3, 'and the figure');
    is_deeply($t{epsilon}{exceeds}, [], 'within it');
    like(HPS::Capacity::render($r), qr/^  epsilon\s+0 of 5\s+0 of 4096\s+0 of 4\s+0 of 100\s+2 of 3\s+epsilon-a,epsilon-b,mgmt\s+sch-001\s+single-copy\s+-$/m, 'text: SEGMENTS shows "2 of 3"');
    like(HPS::Capacity::render($r), qr/^  TENANT\s+WORKLOADS\s+MEM-MIB\s+VCPUS\s+DISK-GIB\s+SEGMENTS\s+NETS\s+HOST\s+DISKS\s+OVER$/m, 'the header');
    TenantFixture::alloc($f, 'epsilon', nets => [ 'mgmt', 'epsilon-a', 'epsilon-b' ], host => 'sch-001', segments => 1);
    $r = HPS::Capacity::report($w);
    %t = map { $_->{tenant} => $_ } @{ $r->{tenants} };
    is_deeply($t{epsilon}{exceeds}, ['segments'], 'a figure below the use is listed as exceeded');
}

done_testing;
