#!/usr/bin/env perl
# D1 on the tenant path: hps-tenant <t> define <w> --replace adds a disk to a machine that exists. The legs of the new disk come from the
# allocation as at define (HPS::Workload::Tenant::legs_for); the legs of the disks the machine has are kept as they are; the dry run lists the
# new disk as NEXT START (a machine that is not running) with "no existing disk is touched", and says nothing of hosts.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;
sub tdefine { my ($name, $def, @flags) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', $name, @flags ], stdin => $js->encode($def)) }
sub def_of { return decode_json(TenantFixture::slurp($wl->definition_path($_[0]))) }

TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
my ($rc, $out, $err) = tdefine('web', TenantFixture::tdef('web'));
is($rc, 0, 'define web') or diag $err;
$wl->run('create', 'web');
my $legs0 = def_of('web')->{vms}[0]{disks}[0]{legs};

my $two = TenantFixture::tdef('web');
push @{ $two->{vms}[0]{disks} }, { name => 'data', size => '5G' };
($rc, $out, $err) = tdefine('web', $two, '--replace', '--dry-run');
is($rc, 0, 'dry run: accepted') or diag $err;
like($out, qr/NEXT START\s+vm web-vm disk data: "absent" -> "added"/, 'the new disk is listed NEXT START');
like($out, qr/no existing disk is touched/, 'and no existing disk is touched');
unlike($out . $err, qr/sch-00|\bca\b/, 'nothing of hosts');
is_deeply(def_of('web')->{vms}[0]{disks}[0]{legs}, $legs0, 'a dry run stores nothing');
is(scalar @{ def_of('web')->{vms}[0]{disks} }, 1, 'the definition has one disk');

$ENV{FAKE_VM_STATE} = 'shut off';    # what the node shim says of the guest: created, not started
($rc, $out, $err) = tdefine('web', $two, '--replace');
is($rc, 0, 'the edit: accepted') or diag $err;
my $d = def_of('web')->{vms}[0]{disks};
is_deeply([ map { $_->{name} } @$d ], [ qw(root data) ], 'stored, after the root');
is_deeply($d->[0]{legs}, $legs0, 'the legs of the disk the machine has are as they were');
my $want = HPS::Workload::Tenant::legs_for($wl, HPS::Allocation::get($wl->{registry}, 'lab', 'acme'), 'web', 'web-vm', 'data');
is_deeply($d->[1]{legs}, $want, 'the legs of the new disk come from the allocation, as at define');
my $rec = $f->{reg}->cluster_get_json('lab', 'workload_web');
is_deeply([ sort keys %{ $rec->{vms}{'web-vm'}{disks} } ], [ qw(data root) ], 'the record has both');
ok(!exists $rec->{disks_pending}, 'no mark');

# over the allocation: refused with the new disk's cost only, nothing stored
my $big = TenantFixture::tdef('web');
push @{ $big->{vms}[0]{disks} }, { name => 'data', size => '5G' }, { name => 'huge', size => '200G' };    # data is stored by now: only huge is new
($rc, $out, $err) = tdefine('web', $big, '--replace');
is($rc, 3, 'over the allocation: refused');
like($err, qr/disk would exceed the allocation: limit 100 GiB, in use \d+ GiB, requested 200 GiB/, 'the request is the new disk alone');
is(scalar @{ def_of('web')->{vms}[0]{disks} }, 2, 'nothing stored');

# a running machine: the node's own line is in the tenant's answer, without a host (the operator's has "node <host>: ...")
$wl->run('start', 'web');
$ENV{FAKE_VM_STATE} = 'running';
my $three = TenantFixture::tdef('web');
push @{ $three->{vms}[0]{disks} }, { name => 'data', size => '5G' }, { name => 'more', size => '5G' };
($rc, $out, $err) = tdefine('web', $three, '--replace');
is($rc, 0, 'a live add-disk: accepted') or diag $err;
like($out, qr/^  node: VM-DISK web-vm \S+ added web-vm-d3$/m, 'the node\'s VM-DISK line is in the answer') or diag $out;
unlike($out . $err, qr/\bca\b|sch-00|node \S+:/, 'and names no host');
($rc, $out, $err) = tdefine('web', $three, '--replace', '--json');
is($rc, 0, 'again, as JSON');

done_testing;
