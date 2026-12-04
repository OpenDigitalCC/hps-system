#!/usr/bin/env perl
# HPS::Segment create, remove, list and show on a fake cluster of three transit hosts: the layout entry,
# the VNI, the node calls (net-vxlan-ensure on create, net-vxlan-remove on remove), the allocation that
# changes with the layout (and is put back when the second write fails), a host that is not built or not
# cleaned (exit 4 in the tools), every remove refusal, a host whose bundle lacks the script, the event
# lines. A fake runner that can fail per host; no node.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use TenantFixture;
use SegmentFixture;
use HPS::Segment;
use HPS::Allocation;
use HPS::Log;

sub fixture {
    my ($f) = SegmentFixture::setup();
    my $ce = HostCE->new;
    my @log;
    my $seg = HPS::Segment->new(registry => $f->{reg}, runner => $ce, by => 'tester', logger => sub { push @log, "$_[0] $_[1]" });
    return ($f, $seg, $ce, \@log);
}

my $TRANSIT = $SegmentFixture::TRANSIT;

sub layout { my ($f) = @_; return $f->{reg}->cluster_get_json('lab', 'network_layout') }
sub alloc { my ($f, $t) = @_; return HPS::Allocation::get($f->{reg}, 'lab', $t) }
sub err { my ($code) = @_; return eval { $code->(); 1 } ? undef : $@ }
sub ensure_calls { my ($ce) = @_; return [ map { "$_->{mac} $_->{script} @{ $_->{args} }" } grep { $_->{script} eq 'net-vxlan-ensure' } $ce->calls ] }
sub remove_calls { my ($ce) = @_; return [ map { "$_->{mac} $_->{script} @{ $_->{args} }" } grep { $_->{script} eq 'net-vxlan-remove' } $ce->calls ] }
sub events { my ($log, $state) = @_; return grep { /HPS-(?:EVENT|ALERT) pri=\S+ kind=workload subject=segment:\S+ state=\Q$state\E / } @$log }

#=== create without a tenant =========================================================
{
    my ($f, $seg, $ce, $log) = fixture();
    my $r = $seg->create(name => 'lan');
    is($r->{name}, 'lan', 'create: the name');
    is($r->{vni}, 10000, 'the first number of the range');
    is($r->{bridge}, 'br-s10000', 'the bridge br-s<vni>');
    is($r->{over}, 'transit', 'over the one transit network');
    is($r->{not_built}, 0, 'built on every host');
    is_deeply([ map { $_->{host} } @{ $r->{hosts} } ], [qw(tch-001 tch-002 tch-003)], 'the three transit hosts');
    my $e = layout($f)->{lan};
    is_deeply({ %$e, segment => $e->{segment} ? 'true' : 'false' },
        { kind => 'vxlan', vni => 10000, over => 'transit', bridge => 'br-s10000', purpose => 'workload', segment => 'true' }, 'the layout entry: no cidr, no tenant');
    ok(!exists $e->{cidr} && !exists $e->{tenant}, 'no cidr and no tenant key');
    is_deeply(ensure_calls($ce), [
        '525400000003 net-vxlan-ensure 10000 br-s10000 --local 10.11.2.12 --peer 10.11.2.13 --peer 10.11.2.14 --mtu 8950',
        '525400000012 net-vxlan-ensure 10000 br-s10000 --local 10.11.2.13 --peer 10.11.2.12 --peer 10.11.2.14 --mtu 8950',
        '525400000013 net-vxlan-ensure 10000 br-s10000 --local 10.11.2.14 --peer 10.11.2.12 --peer 10.11.2.13 --mtu 8950',
    ], 'net-vxlan-ensure on every transit host, each with the others as peers');
    is(scalar(grep { $_->{script} ne 'net-vxlan-ensure' } $ce->calls), 0, 'nothing else is called');
    my @ev = events($log, 'created');
    is(scalar @ev, 1, 'one created event');
    like($ev[0], qr/^notice HPS-EVENT pri=notice kind=workload subject=segment:lan state=created segment lan created by tester: vni 10000 bridge br-s10000 over transit$/, 'the event names the acting user');
    ok(!HPS::Log::is_secret($ev[0]), 'hps-log does not withhold it');
    unlike($ev[0], qr/\b(?:refused|failed|denied|error)\b/i, 'and reads no severity word in it');

    my $r2 = $seg->create(name => 'two');
    is($r2->{vni}, 10001, 'the second number');
    like(err(sub { $seg->create(name => 'lan') })->message, qr/network 'lan' is already in the layout/, 'an existing segment name is refused');
    like(err(sub { $seg->create(name => 'mgmt') })->message, qr/network 'mgmt' is already in the layout/, 'a hand-written network name is refused');
    is(err(sub { $seg->create(name => 'Bad') })->kind, 'refused', 'a name that cannot be one is refused');
    is(err(sub { $seg->create(name => 'x' x 41) })->kind, 'refused', 'a name over 40 is refused');
    is(err(sub { $seg->create(name => 'lan', over => 'db') })->kind, 'refused', 'an existing name is refused before --over matters');
    like(err(sub { $seg->create(name => 'three', over => 'db') })->message, qr/'db' is not a transit network/, '--over a workload network is refused');
    ok(!exists layout($f)->{three}, 'nothing was written by a refusal');

    $seg->remove(name => 'lan');
    my $r3 = $seg->create(name => 'again');
    is($r3->{vni}, 10000, 'a freed number is reused');
    is(layout($f)->{client}{vni}, 1100, 'the hand-written network is untouched');
}

#=== no transit network, two transit networks ========================================
{
    my ($f, $seg) = fixture();
    my $l = layout($f);
    my %no = %$l;
    delete $no{transit};
    delete $no{client};
    $f->{reg}->cluster_set('lab', 'network_layout', \%no);
    like(err(sub { $seg->create(name => 'lan') })->message, qr/no transit network/, 'no transit network: a plain message');
    $f->{reg}->cluster_set('lab', 'network_layout', { %$l, t2 => { %$TRANSIT, vlan => 113, bridge => 'br-t2', cidr => '10.11.3.0/24' } });
    like(err(sub { $seg->create(name => 'lan') })->message, qr/give --over NAME/, 'two transit networks: --over is required');
    my $r = $seg->create(name => 'lan', over => 't2');
    is($r->{over}, 't2', '--over t2');
    is(layout($f)->{lan}{over}, 't2', 'stored over t2');
}

#=== create with a tenant ====================================================================
{
    my ($f, $seg, $ce, $log) = fixture();
    my $e = err(sub { $seg->create(name => 'lan', tenant => 'acme') });
    like($e->message, qr/tenant acme has no allocation/, 'a tenant with no allocation: refused');
    ok(!exists layout($f)->{'acme-lan'}, 'nothing written');
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 1);
    my $r = $seg->create(name => 'lan', tenant => 'acme');
    is($r->{name}, 'acme-lan', 'the stored name is <tenant>-<short>');
    is($r->{tenant}, 'acme', 'the tenant');
    my $entry = layout($f)->{'acme-lan'};
    is($entry->{tenant}, 'acme', 'the layout entry carries the tenant');
    ok($entry->{segment}, 'and segment true');
    is_deeply(alloc($f, 'acme')->{nets}, [ 'acme-lan', 'mgmt' ], 'the allocation lists it');
    is(alloc($f, 'acme')->{set_by}, 'tester', 'the allocation records who changed it');
    like(($f->{reg}->cluster_get('lab', 'network_layout')), qr/"tenant"\s*:\s*"acme"/, 'stored in the layout key');
    like((events($log, 'created'))[0], qr/segment acme-lan created by tester: vni 10000 .* for tenant acme$/, 'the event names the tenant');

    # The operator is not capped by the segments figure (it is 1: one is made), but counts toward it.
    my $r2 = $seg->create(name => 'second', tenant => 'acme');
    is($r2->{name}, 'acme-second', 'the operator creates a second beyond the figure of 1');
    is(scalar(HPS::Vxlan::segments(layout($f), tenant => 'acme')), 2, 'both count');
    # The tenant's own create is capped.
    my $cap = err(sub { $seg->create(name => 'third', tenant => 'acme', as_tenant => 1) });
    is($cap->kind, 'refused', 'a tenant create beyond the cap is refused');
    like($cap->message, qr/tenant acme: segments would exceed the allocation: limit 1, in use 2, requested 1; 0 remain/, 'with the limit and the use');
    ok(!exists layout($f)->{'acme-third'}, 'nothing written');
    TenantFixture::alloc($f, 'acme', nets => [ 'mgmt', 'acme-lan', 'acme-second' ], segments => 3);
    my $r3 = $seg->create(name => 'third', tenant => 'acme', as_tenant => 1);
    is($r3->{name}, 'acme-third', 'within the cap the tenant creates');
    like(err(sub { $seg->create(name => 'third', tenant => 'acme', as_tenant => 1) })->message, qr/the segment acme-third exists already/, 'its own existing segment: said so');
    my $tl = TenantFixture::alloc($f, 'beta', nets => ['mgmt'], segments => 5);
    like(err(sub { $seg->create(name => 'lan', tenant => 'beta', as_tenant => 1); $seg->create(name => 'lan', tenant => 'beta', as_tenant => 1) })->message,
        qr/the segment beta-lan exists already/, 'a second create of the same short name');
    # a name that is another network's full name is "not available", with no hint whose
    $f->{reg}->cluster_set('lab', 'network_layout', { %{ layout($f) }, 'beta-x' => { cidr => '10.9.0.0/24', vlan => 9, bridge => 'br-bx', purpose => 'workload' } });
    like(err(sub { $seg->create(name => 'x', tenant => 'beta', as_tenant => 1) })->message, qr/^the name beta-x is not available$/, 'a hand-written network of that name: not available');
    like(err(sub { $seg->create(name => 'abcdefghijklmnopqrst', tenant => 'beta') })->message, qr/must match/, 'a short name over 16 is refused');
    my $long = 'acme' . ('x' x 28);
    like(err(sub { HPS::Segment::full_name($long, 'abcdefghi') })->message, qr/at most 40/, 'a whole name over 40 is refused');
}

#=== rollback: the allocation write fails =================================================
{
    my ($f, $seg, $ce, $log) = fixture();
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 2);
    my $before_layout = $f->{reg}->cluster_get('lab', 'network_layout');
    my $before_alloc = $f->{reg}->cluster_get('lab', 'tenant_allocation_acme');
    my $orig = \&HPS::Registry::cluster_set;
    my $e = do {
        no warnings 'redefine';
        local *HPS::Registry::cluster_set = sub {
            my ($s, $c, $k, @r) = @_;
            die "disk full\n" if $k eq 'tenant_allocation_acme';
            return $orig->($s, $c, $k, @r);
        };
        err(sub { $seg->create(name => 'lan', tenant => 'acme') });
    };
    is($e->kind, 'failed', 'the allocation write fails: create fails');
    like($e->message, qr/the allocation of tenant acme could not be written; nothing was changed/, 'and says nothing was changed');
    is($f->{reg}->cluster_get('lab', 'network_layout'), $before_layout, 'the layout is as it was, byte for byte');
    is($f->{reg}->cluster_get('lab', 'tenant_allocation_acme'), $before_alloc, 'the allocation is as it was');
    is(scalar(grep { $_->{script} eq 'net-vxlan-ensure' } $ce->calls), 0, 'no host was called');
    is(scalar(events($log, 'created')), 0, 'no created event');
    # and the next create works
    my $r = $seg->create(name => 'lan', tenant => 'acme');
    is($r->{vni}, 10000, 'the number was not used up');
}

#=== a host that is not built: the segment stays =============================================
{
    my ($f, $seg, $ce, $log) = fixture();
    $ce->{fail}{'525400000012 net-vxlan-ensure'} = [ 1, "hps-run: no registered agent for 525400000012\n" ];
    $ce->{fail}{'525400000013 net-vxlan-ensure'} = [ 3, "[net-vxlan-ensure] refused: local address 10.11.2.14 is not on this host\n" ];
    my $r = $seg->create(name => 'lan');
    is($r->{not_built}, 2, 'two hosts not built');
    my %h = map { $_->{host} => $_ } @{ $r->{hosts} };
    ok($h{'tch-001'}{ok}, 'tch-001 built');
    ok(!$h{'tch-002'}{ok} && $h{'tch-002'}{error} =~ /no registered agent/, 'tch-002: unreachable, one line');
    ok(!$h{'tch-003'}{ok} && $h{'tch-003'}{error} =~ /local address 10.11.2.14 is not on this host/, 'tch-003: refused, its own words');
    ok(exists layout($f)->{lan}, 'the segment stays created');
    my @w = events($log, 'failed');
    is(scalar @w, 2, 'one warning line per host');
    like($w[0], qr/pri=warning .*segment lan is not built on host tch-002: /, 'naming the host');
    # a transit host with no address cannot be built
    $f->{reg}->host_unset('525400000013', 'IP');
    $ce->reset;
    $ce->{fail} = {};
    my $r2 = $seg->create(name => 'two');
    is($r2->{not_built}, 1, 'a host with no provisioning address is not built');
    like((grep { !$_->{ok} } @{ $r2->{hosts} })[0]{error}, qr/no address on the transit network/, 'with its reason');
    is(scalar(@{ ensure_calls($ce) }), 2, 'and is not called');
    # a call that dies is a line too
    {
        no warnings 'redefine';
        local *HostCE::call = sub { die "socket closed\n" };
        my $r3 = $seg->create(name => 'three');
        is($r3->{not_built}, 3, 'a runner that dies: every host not built, the segment created');
    }
    ok(exists layout($f)->{three}, 'and kept');
}

#=== remove refusals ==============================================================================
{
    my ($f, $seg, $ce, $log) = fixture();
    $seg->create(name => 'lan');
    $seg->create(name => 'lan2');
    $ce->reset;
    my %case = (
        'a hand-written vxlan network' => [ 'client', qr/network 'client' is not a segment: a network written by hand is never removed/ ],
        'a VLAN network'               => [ 'mgmt', qr/no segment 'mgmt'/ ],
        'the transit network'          => [ 'transit', qr/no segment 'transit'/ ],
        'a name that is not there'     => [ 'nosuch', qr/no segment 'nosuch'/ ],
        'a name that cannot be one'    => [ 'No Such', qr/no segment 'No\?Such'/ ],
    );
    for my $what (sort keys %case) {
        my ($name, $re) = @{ $case{$what} };
        my $e = err(sub { $seg->remove(name => $name) });
        ok($e && $e->kind eq 'refused' && $e->message =~ $re, "refused: $what") or diag($e ? $e->message : 'no error');
    }
    # a stored definition names it
    StorageFixture::write_def($f, TenantFixture::odef('web', undef, nets => ['lan']));
    StorageFixture::write_def($f, TenantFixture::odef('web2', undef, nets => [ 'mgmt', 'lan' ]));
    my $e = err(sub { $seg->remove(name => 'lan') });
    is($e->kind, 'refused', 'a definition names the segment: refused');
    like($e->message, qr/segment lan is named by 2 stored definitions \(web, web2\)/, 'the workloads are listed');
    # an allocation of another tenant lists it
    unlink $f->{reg}->workload_dir('lab') . "/$_.json" for qw(web web2);
    TenantFixture::alloc($f, 'beta', nets => [ 'mgmt', 'lan2' ]);
    TenantFixture::alloc($f, 'gamma', nets => [ 'lan2', 'db' ]);
    $e = err(sub { $seg->remove(name => 'lan2') });
    like($e->message, qr/segment lan2 is in the allocation of tenants beta, gamma: take it out of those allocations first/, 'allocations of other tenants: listed');
    # the owner's only network
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 1);
    $seg->create(name => 'only', tenant => 'acme');
    TenantFixture::alloc($f, 'acme', nets => ['acme-only'], segments => 1);
    $e = err(sub { $seg->remove(name => 'acme-only') });
    like($e->message, qr/is the only network in the allocation of tenant acme: an allocation keeps at least one network/, 'the only net of its owner: refused');
    # an unreadable allocation: failed closed
    $f->{reg}->cluster_set('lab', 'tenant_allocation_junk', { mem_mib => 'x' });
    $e = err(sub { $seg->remove(name => 'lan') });
    like($e->message, qr/allocation of tenant junk is not readable/, 'an allocation that cannot be read: refused, never read as none');
    $f->{reg}->cluster_unset('lab', 'tenant_allocation_junk');
    is(scalar(grep { $_->{script} eq 'net-vxlan-remove' } $ce->calls), 0, 'no refusal called a node');
    ok(exists layout($f)->{lan} && exists layout($f)->{lan2} && exists layout($f)->{'acme-only'}, 'every refused segment is still in the layout');
    is(scalar(events($log, 'destroyed')), 0, 'no destroyed event');
}

#=== remove ===========================================================================================
{
    my ($f, $seg, $ce, $log) = fixture();
    $seg->create(name => 'lan');
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 2);
    $seg->create(name => 'web', tenant => 'acme');
    $seg->create(name => 'db', tenant => 'acme');
    is_deeply(alloc($f, 'acme')->{nets}, [ 'acme-db', 'acme-web', 'mgmt' ], 'two segments in the allocation');
    $ce->reset;
    my $r = $seg->remove(name => 'lan');
    is($r->{name}, 'lan', 'remove: the name');
    is($r->{not_cleaned}, 0, 'cleaned on every host');
    is_deeply(remove_calls($ce), [ map { "$_ net-vxlan-remove 10000 br-s10000" } qw(525400000003 525400000012 525400000013) ], 'net-vxlan-remove <vni> <bridge> on every transit host');
    ok(!exists layout($f)->{lan}, 'the layout entry is gone');
    my ($d) = events($log, 'destroyed');
    like($d, qr/segment lan removed by tester: cleaned on 3 of 3 host\(s\)$/, 'the event');
    ok(!HPS::Log::is_secret($d) && $d !~ /\b(?:refused|failed|denied|error)\b/i, 'which hps-log reads as plain');

    # a tenant's segment: the owner's allocation loses it
    $r = $seg->remove(name => 'acme-web');
    is_deeply(alloc($f, 'acme')->{nets}, [ 'acme-db', 'mgmt' ], "the owner's allocation loses it");
    like((events($log, 'destroyed'))[-1], qr/segment acme-web removed by tester \(tenant acme\)/, 'the event names the tenant');
    ok(exists layout($f)->{'acme-db'}, 'the other segment stays');
    is($r->{vni}, 10001, 'the number is reported');
    # as the tenant: the short name works; the full name works; another's does not
    my $e = err(sub { $seg->remove(name => 'db', as_tenant => 'beta') });
    is($e->kind, 'notfound', "another tenant's segment: the one refusal");
    is($e->message, 'no segment db of tenant beta', 'its text');
    my $e2 = err(sub { $seg->remove(name => 'nothing', as_tenant => 'beta') });
    is($e2->message, 'no segment nothing of tenant beta', 'a name that is not there: the same text');
    my $e3 = err(sub { $seg->remove(name => 'mgmt', as_tenant => 'acme') });
    is($e3->kind, 'notfound', 'a hand-written network is not its segment');
    ok(exists layout($f)->{'acme-db'}, 'nothing changed');
    $r = $seg->remove(name => 'db', as_tenant => 'acme');
    is($r->{name}, 'acme-db', 'the tenant removes by the short name');
    is_deeply(alloc($f, 'acme')->{nets}, ['mgmt'], 'and its allocation keeps mgmt');
    # operator removal of a segment whose owner's allocation is gone
    $seg->create(name => 'x', tenant => 'acme');
    HPS::Allocation::unset($f->{reg}, 'lab', 'acme');
    $r = $seg->remove(name => 'acme-x');
    ok(!exists layout($f)->{'acme-x'}, 'removed although its owner has no allocation any more');
}

#=== remove: hosts that fail, are unreachable, or lack the script =====================================
{
    my ($f, $seg, $ce, $log) = fixture();
    $seg->create(name => 'lan');
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 1);
    $seg->create(name => 'web', tenant => 'acme');
    $ce->reset;
    $ce->{fail}{'525400000003 net-vxlan-remove'} = [ 1, "[net-vxlan-remove] failed: bridge br-s10000 still has a port other than vxlan10000 (vnet7): a guest is attached\n" ];
    $ce->{fail}{'525400000012 net-vxlan-remove'} = [ 1, "script not permitted: not in scripts.conf\n" ];
    $ce->{fail}{'525400000013 net-vxlan-remove'} = [ 1, "hps-run: no registered agent for 525400000013\n" ];
    my $r = $seg->remove(name => 'lan');
    is($r->{not_cleaned}, 3, 'three hosts not cleaned');
    ok(!exists layout($f)->{lan}, 'the removal still went through');
    my %h = map { $_->{host} => $_->{error} } @{ $r->{hosts} };
    like($h{'tch-001'}, qr/a guest is attached/, 'a guest still attached: its words');
    like($h{'tch-002'}, qr/no net-vxlan-remove \(an older bundle\)/, 'a host with the script not permitted: said to be an older bundle');
    like($h{'tch-003'}, qr/no registered agent/, 'an unreachable host: its words');
    is(scalar(events($log, 'failed')), 3, 'one warning line per host');
    my ($ok) = events($log, 'destroyed');
    like($ok, qr/cleaned on 0 of 3 host\(s\)/, 'the event counts the hosts cleaned');
    # absent by the other spelling the agent uses
    $ce->{fail} = { '525400000012 net-vxlan-remove' => [ 1, "net-vxlan-remove: script not allowed\n" ] };
    $r = $seg->remove(name => 'acme-web');
    is($r->{not_cleaned}, 1, 'one host not cleaned');
    like((grep { !$_->{ok} } @{ $r->{hosts} })[0]{error}, qr/script not allowed|older bundle|net-vxlan-remove/, 'its line');
    ok(!exists layout($f)->{'acme-web'}, 'removed');
}

#=== list and show ===================================================================================
{
    my ($f, $seg) = fixture();
    TenantFixture::alloc($f, 'acme', nets => ['mgmt'], segments => 2);
    $seg->create(name => 'lan');
    $seg->create(name => 'web', tenant => 'acme');
    StorageFixture::write_def($f, TenantFixture::odef('w1', undef, nets => [ 'mgmt', 'acme-web' ]));
    StorageFixture::write_def($f, TenantFixture::odef('w2', undef, nets => ['acme-web']));
    my $rows = $seg->list;
    is_deeply([ map { $_->{name} } @$rows ], [ 'acme-web', 'lan' ], 'list: sorted, segments only (not client, not mgmt)');
    is_deeply([ map { $_->{workloads} } @$rows ], [ 2, 0 ], 'WORKLOADS: the count of definitions naming it');
    is_deeply([ map { $_->{tenant} // '-' } @$rows ], [ 'acme', '-' ], 'TENANT');
    is_deeply([ map { "$_->{vni} $_->{bridge} $_->{over}" } @$rows ], [ '10001 br-s10001 transit', '10000 br-s10000 transit' ], 'VNI, BRIDGE and OVER');
    is_deeply([ map { $_->{name} } @{ $seg->list(tenant => 'acme') } ], ['acme-web'], 'list --tenant');
    is_deeply($seg->list(tenant => 'beta'), [], 'a tenant with none');
    my $one = $seg->show('acme-web');
    is_deeply($one->{workload_names}, [qw(w1 w2)], 'show: the workloads');
    is(err(sub { $seg->show('client') })->kind, 'refused', 'show of a hand-written network: refused');
}

done_testing;
