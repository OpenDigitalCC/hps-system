#!/usr/bin/env perl
# A tenant's define the allocation cannot hold (IPS-50, lab proof): refused with the tenant's own figures (asked, in use,
# allocation) for memory, vCPUs and disk, and never with the host-room text, when no host has room either (each case below has none). A define
# that fits the allocation but not the host keeps the host-room text.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Placement;
use HPS::Workload::Tenant;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my %LIMIT;
my ($f, undef, $tmp, $env) = TenantFixture::setup();
TenantFixture::add_compute($f, 'ca', 'cb');
%LIMIT = (ca => 500, cb => 500, 'sch-001' => 1, 'sch-002' => 1);
my %name = reverse %{ $f->{macs} };
$name{$StorageFixture::MAC} = 'sch-001';
$name{$TenantFixture::MAC2} = 'sch-002';
my $wl = $f->{wl}->(limits_probe => sub { my $n = $name{ $_[0] } // 'unknown'; return defined $LIMIT{$n} ? ({ mem_mib => $LIMIT{$n}, cpus => 8 }, undef) : (undef, 'no') },
    pool_probe => sub { (102400, undef) });
TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], mem_mib => 2048, vcpus => 2, disk_gib => 30, workloads => 5, disk_hosts => [ 'sch-001', 'sch-002' ]);
sub prep { my ($name, %o) = @_; return HPS::Workload::Tenant::prepare($wl, 'acme', $name, JSON::PP->new->canonical->encode(TenantFixture::tdef($name, %o))) }
sub err_of { my ($c) = @_; my $ok = eval { $c->(); 1 }; return $ok ? '' : (ref $@ ? $@->message : "$@") }

my $e = err_of(sub { prep('big', mem => 40000) });
like($e, qr/^tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 0 MiB, requested 40000 MiB; 2048 MiB remain$/, 'memory: asked, in use and allocation');
unlike($e, qr/no room|operator has the detail|\bca\b|\bcb\b|3000/, 'and nothing of a host');
$e = err_of(sub { prep('cpu', vcpus => 8) });
like($e, qr/^tenant acme: vcpus would exceed the allocation: limit 2 vcpus, in use 0 vcpus, requested 8 vcpus; 2 vcpus remain$/, 'vCPUs: the same');
$e = err_of(sub { prep('dsk', disk => '60G') });
like($e, qr/^tenant acme: disk would exceed the allocation: limit 30 GiB, in use 0 GiB, requested 120 GiB; 30 GiB remain$/, 'disk: the same, in GiB (a disk counts its copies: 60 GiB twice)');
unlike($e, qr/no room|operator has the detail/, 'not the host text either');
# what fits the allocation and not the host keeps the host-room text
%LIMIT = (ca => 1000, cb => 1000, 'sch-001' => 1, 'sch-002' => 1);
$e = err_of(sub { prep('fits', mem => 1500) });
is($e, 'no room for the machine now; the HPS operator has the detail', 'inside the allocation but above every host: the host-room refusal as before');
%LIMIT = (ca => 3000, cb => 3000, 'sch-001' => 1, 'sch-002' => 1);
ok(eval { prep('small', mem => 512); 1 }, 'a definition that fits both is prepared') or diag $@;
done_testing;
