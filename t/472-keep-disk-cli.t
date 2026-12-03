#!/usr/bin/env perl
# The kept disk on the command lines (docs/WORKLOADS.md "A disk that outlives its machine"): hps-tenant destroy says what stayed and
# how it is removed, refuses --forget, lists the tenant's own kept disks (list --kept) and runs drop-disk on its own workloads only;
# hps-workload list --kept, drop-disk (dry run, refusal while the machine exists), usage; a tenant's definition may carry keep.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use KeepFixture;
use TenantFixture;

my $js = JSON::PP->new->canonical;
my ($f, $wl) = KeepFixture::setup();
my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_CONFIG_BASE}        = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
local $ENV{HPS_RESOURCES}          = $f->{base};
local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
local $ENV{SHIM_DIR}               = $tmp;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{SUDO_USER}              = 'tester';
sub ten { return TenantFixture::run_cli($tmp, 'hps-tenant', [@_]) }
sub op  { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
sub calls { return TenantFixture::calls($tmp) }
sub reset_calls { unlink "$tmp/args"; return }

StorageFixture::write_def($f, KeepFixture::kdef('k1', tenant => 'acme'));
$wl->run('create', 'k1');

#--- destroy --forget is refused while a kept disk exists, and says which verb
{
    reset_calls();
    my ($rc, $out, $err) = ten('acme', 'destroy', 'k1', '--forget');
    is($rc, 3, 'hps-tenant destroy --forget of a workload with a kept disk: refused (3)');
    like($err, qr/refused, the workload keeps k1-vm.data.*drop-disk k1 <machine> <disk>/, 'it names the disk and the verb');
    is(scalar(@{[ calls() ]}), 0, 'nothing was sent to a node');
    ok(defined KeepFixture::rec($f, 'k1'), 'the machine is still there');
}

#--- drop-disk while the machine exists, and by another tenant
{
    reset_calls();
    my ($rc, $out, $err) = ten('acme', 'drop-disk', 'k1', 'k1-vm', 'data');
    is($rc, 3, 'hps-tenant drop-disk while the machine exists: refused (3)');
    like($err, qr/the machine exists; destroy k1 first/, 'saying to destroy first');
    ($rc, $out, $err) = ten('beta', 'drop-disk', 'k1', 'k1-vm', 'data');
    is($rc, 3, 'another tenant\'s drop-disk: refused (3)');
    my ($rc2, undef, $err2) = ten('beta', 'drop-disk', 'nothere', 'k1-vm', 'data');
    is($err =~ s/k1/<N>/gr, $err2 =~ s/nothere/<N>/gr, 'the same text as for a workload that does not exist');
    is(scalar(@{[ calls() ]}), 0, 'nothing was sent to a node');
    ($rc, $out, $err) = ten('acme', 'drop-disk', 'k1', 'k1-vm');
    is($rc, 2, 'drop-disk with a missing disk: usage (2)');
}

#--- destroy through the tenant tool says what stayed and how it goes
{
    my ($rc, $out, $err) = ten('acme', 'destroy', 'k1');
    is($rc, 0, 'hps-tenant destroy: done') or diag $err;
    like($out, qr/^kept disk k1-vm\/data \(5G\): stays; hps-tenant acme drop-disk k1 k1-vm data removes it$/m, 'one line for the kept disk, and how it is removed');
    ok(!defined KeepFixture::rec($f, 'k1'), 'the machine is gone');
    ok(defined KeepFixture::kept_rec($f, 'k1'), 'the kept disk is on record');
}

#--- list --kept: the tenant's own, no legs
{
    my ($rc, $out, $err) = ten('acme', 'list', '--kept');
    is($rc, 0, 'hps-tenant list --kept');
    like($out, qr/WORKLOAD\s+MACHINE\s+DISK\s+SIZE\s+EXISTS.*\nk1\s+k1-vm\s+data\s+5G\s+no\b/, 'a table with the disk, and whether the machine exists');
    unlike($out, qr/sch-001|lab/, 'with no host or pool');
    ($rc, $out, $err) = ten('acme', 'list', '--kept', '--json');
    my $j = decode_json($out);
    is_deeply([ @{ $j->{kept}[0] }{qw(workload machine disk size)} ], [ 'k1', 'k1-vm', 'data', '5G' ], '--json: the facts');
    ok(!$j->{kept}[0]{exists}, 'and exists is false');
    ($rc, $out, $err) = ten('beta', 'list', '--kept');
    is($out, "no kept disks\n", 'another tenant sees none of them');
    ($rc, $out, $err) = ten('acme', 'list', '--kept', 'k1');
    is($rc, 2, 'list --kept with a workload: usage');
}

#--- hps-workload: list --kept, drop-disk
{
    my ($rc, $out, $err) = op('list', '--kept');
    is($rc, 0, 'hps-workload list --kept') or diag $err;
    like($out, qr/WORKLOAD\s+VM\s+DISK\s+SIZE\s+MACHINE\s+KEPT\s+TENANT\s+LEGS\nk1\s+k1-vm\s+data\s+5G\s+absent\s+\S.*acme\s+sch-001 pool lab/, 'the table has the legs and the owner');
    ($rc, $out, $err) = op('list', '--kept', '--json');
    is(decode_json($out)->{kept}[0]{legs}[0], 'sch-001 pool lab', '--json');
    ($rc, $out, $err) = op('status', 'k1', '--kept');
    is($rc, 2, '--kept is only for list');
    reset_calls();
    ($rc, $out, $err) = op('drop-disk', 'k1', 'k1-vm', 'data', '--dry-run');
    is($rc, 0, 'drop-disk --dry-run') or diag $err;
    is(scalar(@{[ calls() ]}), 0, 'sends nothing');
    ok(defined KeepFixture::kept_rec($f, 'k1'), 'and changes nothing');
    ($rc, $out, $err) = op('drop-disk', 'k1', 'k1-vm');
    is($rc, 2, 'drop-disk without a disk: usage');
    ($rc, $out, $err) = op('drop-disk', 'k1', 'k1-vm', 'nope');
    is($rc, 4, 'drop-disk of a disk that is not kept: notfound') or diag $err;
    ($rc, $out, $err) = op('--help');
    like($out . $err, qr/hps-workload drop-disk <name> <vm> <disk>/, 'the usage names drop-disk');
}

#--- tenant drop-disk works, then the list is empty
{
    reset_calls();
    my ($rc, $out, $err) = ten('acme', 'drop-disk', 'k1', 'k1-vm', 'data');
    is($rc, 0, 'hps-tenant drop-disk of its own kept disk (machine gone)') or diag $err;
    ok(scalar(grep { /storage-zvol-destroy/ } calls()), 'the zvol was destroyed through the node call destroy uses');
    ok(!defined KeepFixture::kept_rec($f, 'k1'), 'the record of what is kept is gone');
    ($rc, $out, $err) = ten('acme', 'list', '--kept');
    is($out, "no kept disks\n", 'list --kept is empty');
    ($rc, $out, $err) = ten('acme', 'destroy', 'k1', '--forget');
    is($rc, 0, 'and destroy --forget now removes the definition') or diag $err;
}

#--- a tenant's definition may carry keep on a later disk, and not on the first
{
    my $d = TenantFixture::tdef('tw');
    my ($f2, $wl2, $tmp2, $env) = TenantFixture::setup();
    local @ENV{ keys %$env } = values %$env;
    TenantFixture::alloc($f2, 'acme');
    $d->{vms}[0]{disks} = [ { name => 'root', size => '10G' }, { name => 'data', size => '5G', keep => JSON::PP::true } ];
    my ($rc, $out, $err) = TenantFixture::run_cli($tmp2, 'hps-tenant', [ 'acme', 'define', 'tw' ], stdin => $js->encode($d));
    is($rc, 0, 'hps-tenant define accepts "keep": true on a later disk') or diag $err;
    ok($wl2->load('tw')->{vms}[0]{disks}[1]{keep}, 'and it is stored');
    $d->{name} = 'tw2'; $d->{vms}[0]{disks} = [ { name => 'root', size => '10G', keep => JSON::PP::true } ];
    ($rc, $out, $err) = TenantFixture::run_cli($tmp2, 'hps-tenant', [ 'acme', 'define', 'tw2' ], stdin => $js->encode($d));
    isnt($rc, 0, 'on the first disk it is refused');
}

done_testing;
