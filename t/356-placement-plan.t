#!/usr/bin/env perl
# The rules of HPS::Placement on plain data (docs/TENANTS.md, "Placement"): the order of choice
# (fewest of the tenant's machines, then most memory left, then name), several VMs of one workload,
# every reason a host is not a candidate, the kinds of "no candidate", and the two texts a tenant is told.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Placement;

# host(name, %o): a usable host of 10000 MiB with nothing on it
sub host {
    my ($name, %o) = @_;
    return { name => $name, usable => 1, limit => 10000, committed => 0, count => 0, carries => [], %o };
}
sub plan_of { my ($hosts, @vm) = @_; return HPS::Placement::plan(hosts => $hosts, vms => [ map { { name => $_->[0], mem_mib => $_->[1] } } @vm ]) }

#--- the order
{
    my $r = plan_of([ host('b'), host('a'), host('c') ], [ 'v', 1000 ]);
    ok($r->{ok}, 'a plan');
    is($r->{host}{v}, 'a', 'all equal: by name');

    $r = plan_of([ host('a', count => 2), host('b', count => 1), host('c', count => 1) ], [ 'v', 1000 ]);
    is($r->{host}{v}, 'b', 'the fewest of the tenant\'s machines wins, then the name');

    $r = plan_of([ host('a', count => 1, committed => 0), host('b', count => 0, committed => 9000) ], [ 'v', 500 ]);
    is($r->{host}{v}, 'b', 'spread comes before memory: the emptier host of the tenant wins although it has less memory left');

    $r = plan_of([ host('a', committed => 3000), host('b', committed => 1000), host('c', committed => 2000) ], [ 'v', 500 ]);
    is($r->{host}{v}, 'b', 'equal counts: the most memory left (limit minus committed)');

    $r = plan_of([ host('a', limit => 8000, committed => 1000), host('b', limit => 20000, committed => 14000) ], [ 'v', 500 ]);
    is($r->{host}{v}, 'a', 'memory left is limit minus committed, not the limit: a has 7000 left, b has 6000');

    $r = plan_of([ host('a', committed => 2000), host('b', committed => 2000) ], [ 'v', 500 ]);
    is($r->{host}{v}, 'a', 'equal memory left: by name');
    is_deeply([ map { $_->{name} } HPS::Placement::rank([ { name => 'z', count => 0, remaining => 5 }, { name => 'y', count => 0, remaining => 5 }, { name => 'x', count => 1, remaining => 9 } ]) ],
        [ 'y', 'z', 'x' ], 'rank: count, then remaining, then name');
}

#--- a workload of several VMs: each in turn, counting the ones just placed
{
    my $r = plan_of([ host('a'), host('b'), host('c') ], [ 'v1', 1000 ], [ 'v2', 1000 ], [ 'v3', 1000 ], [ 'v4', 1000 ]);
    is_deeply($r->{host}, { v1 => 'a', v2 => 'b', v3 => 'c', v4 => 'a' }, 'spread: one on each host, then round again');

    $r = plan_of([ host('a', count => 1), host('b') ], [ 'v1', 100 ], [ 'v2', 100 ], [ 'v3', 100 ]);
    is_deeply($r->{host}, { v1 => 'b', v2 => 'a', v3 => 'b' }, 'the machines already there count with the ones just placed');

    # memory placed in this define is committed for the next VM
    $r = plan_of([ host('a', limit => 3000), host('b', limit => 3000, committed => 1500) ], [ 'v1', 2000 ], [ 'v2', 1000 ]);
    is_deeply($r->{host}, { v1 => 'a', v2 => 'b' }, 'a VM placed in the same define uses the room the next one sees');
    $r = plan_of([ host('a', limit => 3000) ], [ 'v1', 2000 ], [ 'v2', 1500 ]);
    ok(!$r->{ok}, 'two VMs that do not fit one host together: the second finds no room');
    is($r->{vm}, 'v2', 'and it is the second that is named');
}

#--- each reason a host is not a candidate, and the detail for the operator
{
    my $r = plan_of([ host('a', usable => 0, why => 'not paired'), host('b') ], [ 'v', 100 ]);
    is($r->{host}{v}, 'b', 'a host that is not paired is passed over');
    $r = plan_of([ host('a', usable => 0, why => 'not paired') ], [ 'v', 100 ]);
    ok(!$r->{ok} && $r->{kind} eq 'room', 'no usable host: no room');
    is_deeply($r->{detail}, ['a: not paired'], 'the detail says why');

    $r = plan_of([ host('a', usable => 0, why => 'powered off on purpose'), host('b', usable => 0, why => 'draining'), host('c', usable => 0, why => 'not a host in the registry') ], [ 'v', 100 ]);
    is_deeply($r->{detail}, [ 'a: powered off on purpose', 'b: draining', 'c: not a host in the registry' ], 'every reason, per host, in the allocation\'s order');

    $r = plan_of([ host('a', committed => 9500), host('b', committed => 9800) ], [ 'v', 600 ]);
    ok(!$r->{ok} && $r->{kind} eq 'room', 'no host has the memory: room');
    like($r->{detail}[0], qr/^a: memory 9500 MiB committed and 600 MiB requested exceed the 10000 MiB it gives guests$/, 'the figures are in the detail');
    $r = plan_of([ host('a', committed => 9500), host('b') ], [ 'v', 600 ]);
    is($r->{host}{v}, 'b', 'a host with no room for the machine is passed over');
    $r = plan_of([ host('a', committed => 9000) ], [ 'v', 1000 ]);
    ok($r->{ok}, 'a machine that exactly fills the host fits');

    $r = plan_of([ host('a', limit => undef, limit_why => 'the node did not answer'), host('b') ], [ 'v', 100 ]);
    is($r->{host}{v}, 'b', 'a host whose limit cannot be read is not a candidate');
    $r = plan_of([ host('a', limit => undef, limit_why => 'the node did not answer'), host('b', limit => undef, limit_why => 'host-resources exited 1') ], [ 'v', 100 ]);
    ok(!$r->{ok} && $r->{kind} eq 'unreadable', 'every limit unreadable: the strict kind');
    is_deeply($r->{detail}, [ 'a: the memory limit cannot be read (the node did not answer)', 'b: the memory limit cannot be read (host-resources exited 1)' ], 'with the detail');
    $r = plan_of([ host('a', limit => undef, limit_why => 'x'), host('b', committed => 9900) ], [ 'v', 500 ]);
    ok(!$r->{ok} && $r->{kind} eq 'room', 'one unreadable and the other without room: room, not the strict kind');
    $r = plan_of([ host('a', usable => 0, why => 'draining'), host('b', limit => undef, limit_why => 'x') ], [ 'v', 500 ]);
    ok(!$r->{ok} && $r->{kind} eq 'unreadable', 'every usable host unreadable (the others not usable): the strict kind');
}

#--- apart_from
{
    my $r = plan_of([ host('a', carries => ['db']), host('b') ], [ 'v', 100 ]);
    is($r->{host}{v}, 'b', 'a host that carries a VM of a named workload is not a candidate');
    $r = plan_of([ host('a', carries => ['db']), host('b', carries => ['cache']) ], [ 'v', 100 ]);
    ok(!$r->{ok} && $r->{kind} eq 'apart', 'every host carries one: apart');
    is_deeply($r->{detail}, [ 'a: carries a VM of db (apart_from)', 'b: carries a VM of cache (apart_from)' ], 'the detail names the workload');
    $r = plan_of([ host('a', carries => ['db']), host('b', committed => 9900) ], [ 'v', 500 ]);
    ok(!$r->{ok} && $r->{kind} eq 'apart', 'the one host with room carries a named workload: apart emptied the list');
    $r = plan_of([ host('a', carries => ['db'], committed => 9900), host('b', committed => 9900) ], [ 'v', 500 ]);
    ok(!$r->{ok} && $r->{kind} eq 'room', 'the list was empty before apart_from looked at it: room, not apart');
    $r = plan_of([ host('a', carries => ['db']), host('b') ], [ 'v1', 100 ], [ 'v2', 100 ], [ 'v3', 100 ]);
    is_deeply($r->{host}, { v1 => 'b', v2 => 'b', v3 => 'b' }, 'every VM of the workload keeps off the host');
}

#--- what the tenant is told
{
    is(HPS::Placement::message('room', undef), 'no room for the machine now; the HPS operator has the detail', 'room');
    is(HPS::Placement::message('apart', [ 'db', 'cache' ]), 'the machine cannot be kept apart from db, cache now; the HPS operator has the detail', 'apart names the tenant\'s own workloads');
    is(HPS::Placement::message('apart', ['db']), 'the machine cannot be kept apart from db now; the HPS operator has the detail', 'one name');
}

done_testing;
