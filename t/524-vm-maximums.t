#!/usr/bin/env perl
# IPS-50: the optional maximums of a machine, memory_max_mib and vcpus_max. Validation (each refusal names its field), absent means
# today's definition, the vm-define arguments carry them only when they differ from the start figure, a storage host and a machine
# with a disk held in memory are refused, show-definition shows them (operator and tenant) and a tenant may set them, and adding one to
# a machine that exists is NEXT START.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use EditFixture;
use HPS::Workload;

my $layout = StorageFixture::layout();
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub refuses { my ($mut, $re, $label) = @_; my $d = StorageFixture::base_def(); $mut->($d->{vms}[0]);
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(defined $e && ref $e, "$label: refused") or return; like($e->message, $re, "$label: the field is named"); return }
sub accepts { my ($mut, $label) = @_; my $d = StorageFixture::base_def(); $mut->($d->{vms}[0]);
    my $v = eval { HPS::Workload::validate($d, layout => $layout) }; ok($v, "$label: valid") or diag $@ && $@->message; return $v }

my $v = accepts(sub { }, 'no maximum');
ok(!exists $v->{vms}[0]{memory_max_mib} && !exists $v->{vms}[0]{vcpus_max}, 'absent stays absent');
$v = accepts(sub { $_[0]{memory_max_mib} = 4096; $_[0]{vcpus_max} = 4 }, 'both maximums');
is_deeply([ @{ $v->{vms}[0] }{qw(memory_max_mib vcpus_max)} ], [ 4096, 4 ], 'kept');
accepts(sub { $_[0]{memory_max_mib} = 2048; $_[0]{vcpus_max} = 2 }, 'a maximum equal to the start figure');
refuses(sub { $_[0]{memory_max_mib} = 1024 }, qr/memory_mib \(2048\) is above memory_max_mib \(1024\): raise memory_max_mib to at least 2048, or lower memory_mib to at most 1024/, 'memory_max_mib below memory_mib: both figures and which to raise');
refuses(sub { $_[0]{memory_max_mib} = 'x' }, qr/memory_max_mib/, 'memory_max_mib text');
refuses(sub { $_[0]{memory_max_mib} = 262145 }, qr/memory_max_mib/, 'memory_max_mib over the cap');
refuses(sub { $_[0]{vcpus_max} = 1 }, qr/vcpus \(2\) is above vcpus_max \(1\): raise vcpus_max to at least 2, or lower vcpus to at most 1/, 'vcpus_max below vcpus: both figures and which to raise');
refuses(sub { $_[0]{vcpus_max} = 65 }, qr/vcpus_max/, 'vcpus_max over the cap');
refuses(sub { $_[0]{vcpus_max} = undef }, qr/vcpus_max/, 'vcpus_max null');
refuses(sub { $_[0]{memory_max_mib} = 4096; push @{ $_[0]{disks} }, { name => 'ram', memory => '128M' } }, qr/memory_max_mib is refused for a machine with a disk held in memory/, 'a maximum with a disk held in memory');
refuses(sub { $_[0]{vcpus_max} = 4; $_[0]{boot} = 'network'; delete $_[0]{image}; }, qr/vcpus_max is refused for a storage host/, 'a maximum on a storage host');
accepts(sub { $_[0]{memory_max_mib} = 2048; push @{ $_[0]{disks} }, { name => 'ram', memory => '128M' } }, 'a maximum equal to the start figure with a memory disk');
refuses(sub { $_[0]{memory_max_mib} = 4096; $_[0]{mem_hard_limit_mib} = 2048 + 128 }, qr/mem_hard_limit_mib must be at least/, 'the hard limit counts the maximum');

# the vm-define arguments
{
    my ($f, $wl, $sim) = EditFixture::setup();
    EditFixture::running($wl, 'web');
    my $was = MoveFixture::def_of($wl, 'web');
    my $rec = sub { MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{define} };
    ok(!(grep { /\A--(?:memory|vcpus)-max\z/ } @{ $rec->() }), 'a machine with no maximum: no maximum argument');
    my $r = EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_max_mib} = $_[0]{vms}[0]{memory_mib} + 1024; $_[0]{vms}[0]{vcpus_max} = $_[0]{vms}[0]{vcpus} + 2 }, dry_run => 1);
    my %c = map { $_->{field} => $_ } @{ $r->{edit}{changes} };
    is($c{'vm web-vm memory_max_mib'}{class}, 'NEXT START', 'adding a memory maximum to a running machine: NEXT START');
    is($c{'vm web-vm vcpus_max'}{class}, 'NEXT START', 'adding a vcpus maximum: NEXT START');
    like($c{'vm web-vm memory_max_mib'}{why}, qr/nothing is restarted/, 'and says nothing is restarted for it');
    EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_max_mib} = $_[0]{vms}[0]{memory_mib} + 1024; $_[0]{vms}[0]{vcpus_max} = $_[0]{vms}[0]{vcpus} + 2 });
    my $sh = decode_json($wl->show_definition('web'));
    is($sh->{vms}[0]{memory_max_mib}, $was->{vms}[0]{memory_mib} + 1024, 'show-definition has memory_max_mib');
    is($sh->{vms}[0]{vcpus_max}, $was->{vms}[0]{vcpus} + 2, 'and vcpus_max');
    my $st = $wl->run('status', 'web');
    is_deeply([ map { $_->{field} } @{ $st->{vms}[0]{drift} // [] } ], [ 'memory-max', 'vcpus-max' ], 'status: the running guest has not taken the maximums yet');
}
# a tenant sets them, and show-definition gives them back
{
    require TenantFixture;
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    local @ENV{ keys %$env } = values %$env;
    TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 200, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    my $def = TenantFixture::tdef('mx', mem => 1024, vcpus => 1);
    @{ $def->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4);
    my ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'mx' ], stdin => JSON::PP->new->encode($def));
    is($rc, 0, 'a tenant defines a machine with maximums') or diag $err;
    ($rc, $out) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'show-definition', 'mx' ]);
    my $s = decode_json($out);
    is_deeply([ @{ $s->{vms}[0] }{qw(memory_max_mib vcpus_max)} ], [ 4096, 4 ], 'tenant show-definition has them');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'mx', '--replace', '--dry-run' ], stdin => $out);
    unlike($out . $err, qr/->|NEXT START/, 'sent back: nothing differs');
    $def->{vms}[0]{vcpus_max} = 0;
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'mx', '--replace' ], stdin => JSON::PP->new->encode($def));
    isnt($rc, 0, 'a wrong maximum is refused');
    like($out . $err, qr/vcpus_max/, 'naming the field');
    # an edit with the figure above the maximum of the same definition: both figures and which to raise, for the tenant too
    $def->{vms}[0]{vcpus_max} = 4;
    $def->{vms}[0]{memory_mib} = 8192;
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'mx', '--replace' ], stdin => JSON::PP->new->encode($def));
    isnt($rc, 0, 'memory above the maximum of the same definition: refused');
    like($out . $err, qr/memory_mib \(8192\) is above memory_max_mib \(4096\): raise memory_max_mib to at least 8192, or lower memory_mib to at most 4096/, 'both figures named and which to raise');
    $def->{vms}[0]{memory_mib} = 1024;
    $def->{vms}[0]{vcpus} = 6;
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'mx', '--replace' ], stdin => JSON::PP->new->encode($def));
    like($out . $err, qr/vcpus \(6\) is above vcpus_max \(4\): raise vcpus_max to at least 6, or lower vcpus to at most 4/, 'the same for the CPUs');
}

done_testing;
