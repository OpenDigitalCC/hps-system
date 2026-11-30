#!/usr/bin/env perl
# Segments, the layout side (HPS::ClusterConfig validate_layout, HPS::Vxlan, HPS::Segment helpers): the
# new fields segment and tenant, the network name length (40 for a vxlan network, 16 for every other
# kind, existing layouts still valid), the VNI numbers (the lowest free one of 10000 to 19999, a freed
# number reused, exhaustion), the transit network choice, the tenant-short name and the allocation's
# segments figure. No node, no registry.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::ClusterConfig;
use HPS::Vxlan;
use HPS::Segment;
use HPS::Allocation;
use HPS::Keysafe;

sub verr { return HPS::ClusterConfig::validate_layout(JSON::PP->new->canonical->encode($_[0])) }

my $TRANSIT = { cidr => '10.11.2.0/24', vlan => 112, bridge => 'br-transit', purpose => 'transit' };
my $SEG = sub { my (%o) = @_; return { kind => 'vxlan', vni => 10000, over => 'transit', bridge => 'br-s10000', purpose => 'workload', segment => JSON::PP::true, %o } };
my $T = JSON::PP::true;

#=== the new fields =======================================================================
is(verr({ transit => $TRANSIT, 'acme-lan' => $SEG->(tenant => 'acme') }), undef, 'a segment with its tenant');
is(verr({ transit => $TRANSIT, lan => $SEG->() }), undef, 'a segment with no tenant');
is(verr({ transit => $TRANSIT, lan => { %{ $SEG->() }, segment => undef } }), undef, 'segment left out (null) is an ordinary vxlan network');
like(verr({ transit => $TRANSIT, lan => $SEG->(segment => JSON::PP::false) }) // '', qr/segment must be true/, 'segment false is refused');
like(verr({ transit => $TRANSIT, lan => $SEG->(segment => 1) }) // '', qr/segment must be true/, 'segment 1 (not a JSON true) is refused');
like(verr({ transit => $TRANSIT, lan => $SEG->(segment => 'true') }) // '', qr/segment must be true/, 'segment "true" (a string) is refused');
like(verr({ transit => $TRANSIT, lan => $SEG->(tenant => 'Acme') }) // '', qr/tenant must be a tenant name/, 'a tenant that is not a tenant name');
like(verr({ transit => $TRANSIT, lan => $SEG->(tenant => ['acme']) }) // '', qr/tenant must be a tenant name/, 'a tenant that is a list');
like(verr({ transit => $TRANSIT, lan => $SEG->(segment => undef, tenant => 'acme') }) // '', qr/tenant is only for a segment/, 'tenant without segment');
like(verr({ transit => { %$TRANSIT, segment => $T } }) // '', qr/segment is only for a vxlan network/, 'segment on a VLAN network');
like(verr({ transit => { %$TRANSIT, tenant => 'acme' } }) // '', qr/tenant is only for a vxlan network/, 'tenant on a VLAN network');
like(verr({ fab => { kind => 'fabric', purpose => 'emulated-switch', bridge => 'br-fab', segment => $T } }) // '', qr/segment is only for a vxlan network/, 'segment on a fabric');
like(verr({ transit => $TRANSIT, lan => $SEG->(cidr => '10.9.0.0/24') }) // '', qr/takes no cidr/, 'a segment has no cidr: HPS gives it no addresses');

#=== name length ===========================================================================
my $n40 = 'a' . ('b' x 39);
my $n41 = 'a' . ('b' x 40);
my $n16 = 'a' . ('b' x 15);
my $n17 = 'a' . ('b' x 16);
is(verr({ transit => $TRANSIT, $n40 => $SEG->() }), undef, 'a vxlan network name of 40 characters');
like(verr({ transit => $TRANSIT, $n41 => $SEG->() }) // '', qr/network name '$n41' must match \^\[a-z\]\[a-z0-9-\]\{0,39\}/, 'a vxlan network name of 41 is refused');
is(verr({ transit => $TRANSIT, $n16 => { cidr => '10.9.0.0/24', vlan => 9, bridge => 'br-a', purpose => 'workload' } }), undef, 'a VLAN network name of 16 characters');
like(verr({ transit => $TRANSIT, $n17 => { cidr => '10.9.0.0/24', vlan => 9, bridge => 'br-a', purpose => 'workload' } }) // '', qr/network name '$n17' must match \^\[a-z\]\[a-z0-9-\]\{0,15\}/, 'a VLAN network name of 17 is refused');
like(verr({ $n17 => $TRANSIT }) // '', qr/\{0,15\}/, 'a transit network name keeps 16');
like(verr({ transit => $TRANSIT, $n17 => { kind => 'fabric', purpose => 'emulated-switch', bridge => 'br-f' } }) // '', qr/\{0,15\}/, 'a fabric network name keeps 16');
like(verr({ transit => $TRANSIT, $n17 => 'x' }) // '', qr/\{0,15\}/, 'a name too long is named before the entry is read');
like(verr({ transit => $TRANSIT, 'Bad' => $SEG->() }) // '', qr/network name 'Bad' must match/, 'a vxlan name still starts with a lower-case letter');
# Existing layouts stay valid: a hand-written vxlan network keeps whatever number it has, in or out of the reserved range.
is(verr({ transit => $TRANSIT, client => { kind => 'vxlan', vni => 1100, over => 'transit', bridge => 'br-client', purpose => 'workload' },
    inrange => { kind => 'vxlan', vni => 12345, over => 'transit', bridge => 'br-inrange', purpose => 'workload' } }), undef,
    'hand-written vxlan networks: 1100 and 12345 (inside the reserved range) are not refused');

#=== VNI numbers =============================================================================
{
    my $L = { transit => $TRANSIT };
    is(HPS::Segment::next_vni($L), 10000, 'the first segment gets 10000');
    $L->{a} = $SEG->(vni => 10000, bridge => 'br-s10000');
    $L->{b} = $SEG->(vni => 10001, bridge => 'br-s10001');
    $L->{c} = $SEG->(vni => 10002, bridge => 'br-s10002');
    is(HPS::Segment::next_vni($L), 10003, 'the next is the lowest not used');
    delete $L->{b};
    is(HPS::Segment::next_vni($L), 10001, 'a freed number is reused');
    $L->{hand} = { kind => 'vxlan', vni => 10001, over => 'transit', bridge => 'br-hand', purpose => 'workload' };
    is(HPS::Segment::next_vni($L), 10003, 'a number a hand-written network uses is not handed out');
    delete $L->{hand};
    $L->{low} = { kind => 'vxlan', vni => 5, over => 'transit', bridge => 'br-low', purpose => 'workload' };
    is(HPS::Segment::next_vni($L), 10001, 'a number outside the range does not matter');
    # exhaustion
    my %full = (transit => $TRANSIT);
    for my $v (10000 .. 19999) { $full{"s$v"} = $SEG->(vni => $v, bridge => "br-s$v") }
    my $e = eval { HPS::Segment::next_vni(\%full); 1 } ? undef : $@;
    ok($e && $e->isa('HPS::Keysafe::Error') && $e->kind eq 'refused', 'range exhausted: refused');
    like($e->message, qr/no VXLAN number is free in 10000 to 19999/, 'says so');
    delete $full{s15000};
    is(HPS::Segment::next_vni(\%full), 15000, 'one free number in a full range is found');
    is(verr(\%full), undef, 'a layout with 10000 segments is valid (names, bridges and numbers unique)');
}

#=== names ===================================================================================
is(HPS::Segment::full_name('acme', 'lan'), 'acme-lan', 'the stored name is <tenant>-<short>');
for my $bad ('Lan', '1lan', 'a_b', '', 'a' x 17) {
    my $e = eval { HPS::Segment::full_name('acme', $bad); 1 } ? undef : $@;
    ok($e && $e->kind eq 'refused', "short name '$bad' is refused");
}
is(HPS::Segment::full_name('acme', 'a' . ('b' x 15)), 'acme-' . 'a' . ('b' x 15), 'a short name of 16 characters');
{
    my $t32 = 't' . ('x' x 31);
    my $e = eval { HPS::Segment::full_name($t32, 'abcdefgh'); 1 } ? undef : $@;
    ok($e && $e->kind eq 'refused', 'a name over 40 characters (tenant + dash + short) is refused');
    like($e->message, qr/has 41 characters; a segment name has at most 40/, 'and says how long it is');
    is(HPS::Segment::full_name($t32, 'abcdefg'), "$t32-abcdefg", 'exactly 40 is allowed');
}

#=== the transit network ============================================================================
{
    my $e = eval { HPS::Segment::transit_for({ lan => $SEG->() }, undef); 1 } ? undef : $@;
    like($e->message, qr/no transit network/, 'no transit network: a plain message');
    my $L = { transit => $TRANSIT, t2 => { %$TRANSIT, vlan => 113, bridge => 'br-t2', cidr => '10.11.3.0/24' }, lan => $SEG->() };
    $e = eval { HPS::Segment::transit_for($L, undef); 1 } ? undef : $@;
    like($e->message, qr/more than one transit network \(t2, transit\): give --over NAME/, 'two transit networks: --over is required');
    is(HPS::Segment::transit_for($L, 't2'), 't2', '--over names one');
    $e = eval { HPS::Segment::transit_for($L, 'lan'); 1 } ? undef : $@;
    like($e->message, qr/'lan' is not a transit network/, '--over a network that is not a transit network');
    $e = eval { HPS::Segment::transit_for($L, 'nosuch'); 1 } ? undef : $@;
    like($e->message, qr/'nosuch' is not a transit network/, '--over a network that is not there');
    is(HPS::Segment::transit_for({ transit => $TRANSIT }, undef), 'transit', 'one transit network: it is the one');
}

#=== HPS::Vxlan helpers ==========================================================================
{
    my $L = { transit => $TRANSIT, a => $SEG->(tenant => 'acme'), b => $SEG->(vni => 10001, bridge => 'br-s10001', tenant => 'beta'),
        c => $SEG->(vni => 10002, bridge => 'br-s10002'),
        hand => { kind => 'vxlan', vni => 1100, over => 'transit', bridge => 'br-hand', purpose => 'workload' } };
    is_deeply([ HPS::Vxlan::segments($L) ], [qw(a b c)], 'segments: the segments, not the hand-written network');
    is_deeply([ HPS::Vxlan::segments($L, tenant => 'acme') ], ['a'], 'segments of one tenant');
    is_deeply([ HPS::Vxlan::segments($L, tenant => 'nobody') ], [], 'segments of a tenant with none');
    ok(HPS::Vxlan::is_segment($L, 'a') && !HPS::Vxlan::is_segment($L, 'hand') && !HPS::Vxlan::is_segment($L, 'transit') && !HPS::Vxlan::is_segment($L, 'zz'), 'is_segment');
    is_deeply([ HPS::Vxlan::segments(undef) ], [], 'no layout: no segments');
}

#=== resolve: the tenant's own name for a segment ====================================================
{
    my $L = { transit => $TRANSIT, 'acme-lan' => $SEG->(tenant => 'acme'), 'acme-acme-x' => $SEG->(vni => 10001, bridge => 'br-s10001', tenant => 'acme'),
        'acme-x' => $SEG->(vni => 10002, bridge => 'br-s10002', tenant => 'acme'),
        'beta-lan' => $SEG->(vni => 10003, bridge => 'br-s10003', tenant => 'beta'),
        loose => $SEG->(vni => 10004, bridge => 'br-s10004'),
        hand => { kind => 'vxlan', vni => 1100, over => 'transit', bridge => 'br-hand', purpose => 'workload' } };
    is(HPS::Segment::resolve($L, 'acme', 'lan'), 'acme-lan', 'the short name');
    is(HPS::Segment::resolve($L, 'acme', 'acme-lan'), 'acme-lan', 'the full name');
    is(HPS::Segment::resolve($L, 'acme', 'acme-x'), 'acme-x', 'a name that is both a full name and a short name: the full name');
    is(HPS::Segment::resolve($L, 'acme', 'x'), 'acme-x', 'the short name x');
    is(HPS::Segment::resolve($L, 'acme', 'beta-lan'), undef, "another tenant's segment");
    is(HPS::Segment::resolve($L, 'acme', 'loose'), undef, 'a segment of no tenant');
    is(HPS::Segment::resolve($L, 'acme', 'hand'), undef, 'a hand-written network');
    is(HPS::Segment::resolve($L, 'acme', 'nosuch'), undef, 'a name that is not there');
    is(HPS::Segment::resolve($L, 'acme', 'Bad Name'), undef, 'a name that cannot be one');
    is(HPS::Segment::resolve($L, 'acme', undef), undef, 'no name');
}

#=== the allocation's segments figure ============================================================
{
    my %base = (mem_mib => 1024, vcpus => 1, disk_gib => 10, workloads => 1, nets => ['mgmt']);
    is(HPS::Allocation::normalise({%base})->{segments}, 0, 'segments defaults to 0');
    is(HPS::Allocation::normalise({ %base, segments => 3 })->{segments}, 3, 'segments 3');
    is(HPS::Allocation::normalise({ %base, segments => '0' })->{segments}, 0, 'segments 0 is a value');
    for my $bad (-1, 'x', '1.5', 1001, '03', [3]) {
        my $e = eval { HPS::Allocation::normalise({ %base, segments => $bad }); 1 } ? undef : $@;
        ok($e && $e->kind eq 'refused' && $e->message =~ /segments .* must be a whole number 0 to 1000/, 'segments ' . (ref $bad ? 'a list' : $bad) . ' is refused');
    }
    my $long = 'acme-' . ('x' x 35);
    is_deeply(HPS::Allocation::normalise({ %base, nets => [ 'mgmt', $long ] })->{nets}, [ $long, 'mgmt' ], 'nets accept a name of 40 characters');
    my $e = eval { HPS::Allocation::normalise({ %base, nets => [ 'a' . ('x' x 40) ] }); 1 } ? undef : $@;
    like($e->message, qr/not a network name/, 'nets refuse 41');
}

done_testing;
