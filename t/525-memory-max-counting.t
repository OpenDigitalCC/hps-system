#!/usr/bin/env perl
# IPS-50, the owner's ruling of 4 December 2026: a tenant's allocation and a host's room count the figure a machine has NOW, never its
# maximum, so the sum of maximums on a host may exceed the host's memory; the one ceiling on that overcommit is the cluster key
# host_memory_max_ratio (default 2.0, 0: none), checked at define and at placement with the figures stated.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Capacity;
use HPS::ClusterConfig;
use HPS::Workload::Tenant;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my %LIMIT = (ca => 10000, cb => 10000, 'sch-001' => 10000, 'sch-002' => 10000);
sub fresh {
    my ($f, undef, $tmp, $env) = TenantFixture::setup();
    TenantFixture::add_compute($f, 'ca', 'cb');
    my %name = reverse %{ $f->{macs} };
    $name{$StorageFixture::MAC} = 'sch-001';
    $name{$TenantFixture::MAC2} = 'sch-002';
    my $wl = $f->{wl}->(limits_probe => sub { my $n = $name{ $_[0] } // 'unknown'; return defined $LIMIT{$n} ? ({ mem_mib => $LIMIT{$n}, cpus => 8 }, undef) : (undef, 'no') },
        pool_probe => sub { (102400, undef) });
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, disk_hosts => [ 'sch-001', 'sch-002' ]);
    return ($f, $wl);
}
sub def { my ($wl, $name, %o) = @_; my $d = TenantFixture::tdef($name, mem => $o{mem} // 1024, vcpus => $o{vcpus} // 1);
    $d->{vms}[0]{memory_max_mib} = $o{max} if defined $o{max}; $d->{vms}[0]{vcpus_max} = $o{vmax} if defined $o{vmax};
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', $name, JSON::PP->new->encode($d)); $wl->define($name, $text, as_tenant => 'acme'); return }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub events { my ($f, $re) = @_; return grep { /$re/ } @{ $f->{log} } }

# the allocation counts the figure now
{
    my ($f, $wl) = fresh();
    def($wl, 'w1', mem => 1024, max => 8192, vcpus => 1, vmax => 4);
    my $u = HPS::Capacity::usage(HPS::Capacity::definitions($wl), 'acme');
    is($u->{mem_mib}, 1024, 'the allocation counts the start figure, not the maximum');
    is($u->{vcpus}, 1, 'and the CPUs it has now');
    my ($d) = grep { $_->{name} eq 'w1' } @{ HPS::Capacity::definitions($wl) };
    is($d->{vms}[0]{mem_max_mib}, 8192, 'the summary knows the maximum, for the ceiling alone');
    is($d->{mem_mib}, 1024, 'the workload counts 1024');
}

# the host's room counts the figure now: three machines of 4000 on a host of 10000 would be 12000, so two fit and the third goes elsewhere
{
    my ($f, $wl) = fresh();
    def($wl, "m$_", mem => 4000, max => 6000) for 1 .. 4;    # 2 on each host: 8000 of 10000 now, 12000 of maximums (ceiling 20000)
    pass('four machines of 4000 (maximum 6000) on two hosts of 10000: accepted, the maximums are not counted as room');
    my $e = err_of(sub { def($wl, 'm5', mem => 4000, max => 6000) });
    ok($e, 'the fifth is refused: no room for 4000 more now') or diag 'accepted';
}

# the ceiling: ratio 2.0 of 10000 is 20000 of maximums on a host
{
    my ($f, $wl) = fresh();
    def($wl, "x$_", mem => 1024, max => 8192) for 1 .. 4;    # 2 per host: 16384 of maximums on each
    my $e = err_of(sub { def($wl, 'x5', mem => 1024, max => 8192) });    # 24576 > 20000 on either host
    ok($e, 'a fifth machine whose maximum would put a host over 2.0 times its memory: refused');
    like($e && ref $e ? $e->message : "$e", qr/no host can take|cannot be placed|could not be placed|no room|no host/i, 'the tenant is told no host can take it');
    my @ev = events($f, qr/memory maximums \d+ MiB committed and \d+ MiB requested exceed the \d+ MiB ceiling \(cluster key host_memory_max_ratio\)/);
    ok(scalar(@ev), 'and the operator log states the figures') or diag join "\n", @{ $f->{log} };
    $f->{reg}->cluster_set('lab', 'host_memory_max_ratio', '0');
    is(err_of(sub { def($wl, 'x5', mem => 1024, max => 8192) }), undef, 'ratio 0: no ceiling, accepted');
    $f->{reg}->cluster_set('lab', 'host_memory_max_ratio', '4');
    is(err_of(sub { def($wl, 'x6', mem => 1024, max => 8192) }), undef, 'ratio 4: room for more maximums');
}

# the operator's define with a host named: check_room states the figures
{
    my ($f, $wl) = fresh();
    my $sum = sub { my ($max) = @_; return { vms => [ { name => 'v', host => 'ca', mem_mib => 1000, mem_max_mib => $max } ] } };
    is(err_of(sub { HPS::Capacity::check_room($wl, 'op', $sum->(20000)) }), undef, 'a maximum of exactly 2.0 times: accepted');
    my $e = err_of(sub { HPS::Capacity::check_room($wl, 'op', $sum->(20001)) });
    like($e && ref $e ? $e->message : "$e", qr/compute host \S+: memory maximums 0 MiB committed and 20001 MiB requested exceed 2 times the 10000 MiB it gives guests \(20000 MiB; cluster key host_memory_max_ratio\)/, 'one MiB over: refused with the figures');
}

# the key
{
    my %q = map { $_->{key} => $_ } HPS::ClusterConfig::questions();
    is($q{host_memory_max_ratio}{default}, '2.0', 'host_memory_max_ratio defaults to 2.0');
    my $v = sub { HPS::ClusterConfig::validate_value($q{host_memory_max_ratio}, $_[0]) };
    ok(!defined $v->($_), "$_ accepted") for qw(0 1 1.5 2.0 4 16.25);
    ok(defined $v->($_), "$_ refused") for ('-1', 'abc', '1.555', '0.5');
}
# move: the destination's room counts what the machine has now, and its ceiling the maximum
{
    require EditFixture; require HPS::Workload::Move;
    my ($f, $wl, $sim) = EditFixture::setup();
    EditFixture::running($wl, 'web');
    $wl->run('stop', 'web');
    $sim->reset if $sim->can('reset');
    EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_max_mib} = 15000 });
    { no warnings "once"; $MoveFixture::LIMIT{cb} = 4000; }
    my $e = err_of(sub { HPS::Workload::Move::move($wl, 'web', to => 'cb') });
    like($e && ref $e ? $e->message : "$e", qr/host 'cb' has no room: memory maximums 0 MiB committed and 15000 MiB requested exceed 2 times the 4000 MiB it gives guests/, 'move to a host the maximum would overcommit past the ceiling: refused with the figures');
    EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_max_mib} = 2048 });
    $e = err_of(sub { HPS::Workload::Move::move($wl, 'web', to => 'cb') });
    unlike(!$e ? "" : ref $e ? $e->message : "$e", qr/maximums/, 'a maximum within the ceiling: the ceiling does not refuse it');
}

done_testing;
