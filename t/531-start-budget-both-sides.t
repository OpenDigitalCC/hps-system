#!/usr/bin/env perl
# IPS-50: the boot server's side of the table of cases the node's vm-start budget is tested against (t/data/start-budget-cases.json, read by
# scripts/tests/test_p3_250_resource_limits.bats too). A host gives guests 3000 MiB; the ceiling host_memory_max_ratio is 2.0. By the owner's ruling the
# room counts the figure a machine has now, never its maximum; the ceiling is the one check on maximums, made here and not on the node. So: fits by the
# figure now and the ceiling: both admit; fits by the figure now but over the ceiling: the node admits, the server refuses and names the ceiling; over
# by the figure now: both refuse.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Capacity;
use HPS::Workload::Tenant;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $table = do { local $/; open my $h, '<', "$Bin/data/start-budget-cases.json" or die $!; JSON::PP->new->decode(<$h>) };
my %LIMIT = (ca => $table->{budget_mib}, 'sch-001' => 10000, 'sch-002' => 10000);
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }

for my $c (@{ $table->{cases} }) {
    my ($f, undef) = TenantFixture::setup();
    TenantFixture::add_compute($f, 'ca');
    my %name = reverse %{ $f->{macs} };
    $name{$StorageFixture::MAC} = 'sch-001';
    $name{$TenantFixture::MAC2} = 'sch-002';
    my $wl = $f->{wl}->(limits_probe => sub { my $n = $name{ $_[0] } // 'unknown'; return defined $LIMIT{$n} ? ({ mem_mib => $LIMIT{$n}, cpus => 8 }, undef) : (undef, 'no') },
        pool_probe => sub { (102400, undef) });
    TenantFixture::alloc($f, 'acme', hosts => ['ca'], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, disk_hosts => [ 'sch-001', 'sch-002' ]);
    $f->{reg}->cluster_set('lab', 'host_memory_max_ratio', $table->{ratio});
    # the machines already on the host: defined at the figure now with their maximum (placement puts them on ca, the only host)
    my $k = 0;
    my $placed_ok = 1;
    for my $r (@{ $c->{running} }) {
        my $d = TenantFixture::tdef('r' . $k++, mem => $r->{now}, vcpus => 1);
        $d->{vms}[0]{memory_max_mib} = $r->{max} if $r->{max} > $r->{now};
        my $e = err_of(sub { $wl->define($d->{name} // "r$k", HPS::Workload::Tenant::prepare($wl, 'acme', "r" . ($k - 1), JSON::PP->new->encode($d)), as_tenant => 'acme') });
        $placed_ok = 0 if $e;
    }
    ok($placed_ok, "$c->{name}: the machines already on the host are accepted") or next;
    my $new = { vms => [ { name => 'new', host => 'ca', mem_mib => $c->{start}{now}, mem_max_mib => $c->{start}{max} } ] };
    my $e = err_of(sub { HPS::Capacity::check_room($wl, 'op', $new) });
    if ($c->{server} eq 'admit') { is($e, undef, "$c->{name}: the boot server admits it") or diag msg($e) }
    else {
        ok($e, "$c->{name}: the boot server refuses it");
        if ($c->{by_ceiling}) { like(msg($e), qr/memory maximums \d+ MiB committed and \d+ MiB requested exceed \S+ times the \d+ MiB it gives guests .*host_memory_max_ratio/, 'by the ceiling, with the figures') }
        else { like(msg($e), qr/memory \d+ MiB committed and \d+ MiB requested exceed the \d+ MiB it gives guests/, 'by the figure now, with the figures') }
    }
}

done_testing;
