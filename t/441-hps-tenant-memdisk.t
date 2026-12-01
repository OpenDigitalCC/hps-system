#!/usr/bin/env perl
# Rebuild L9: what hps-tenant and hps-workload show of a disk held in memory. The tenant sees the disk's name and size and that
# it is empty at every start, and nothing of the host: no store, no path, no host. A start prints one line saying so.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;

my ($f, $wl) = DrainFixture::setup();
my $d = DrainFixture::wdef('acme-mem', undef);
$d->{tenant} = 'acme';
push @{ $d->{vms}[0]{disks} }, { name => 'scratch', memory => '2G' };
StorageFixture::write_def($f, $d);
my $plain = DrainFixture::wdef('acme-plain', undef);
$plain->{tenant} = 'acme';
StorageFixture::write_def($f, $plain);
for my $n ('acme-mem', 'acme-plain') { $wl->run('create', $n) }

my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_CONFIG_BASE}        = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
local $ENV{HPS_RESOURCES}          = $f->{base};
local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
local $ENV{SHIM_DIR}               = $tmp;
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{SUDO_USER}              = 'tester';

sub run {
    my ($tool, @args) = @_;
    my @cmd = map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/$tool", @args);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out, $err);
}

#--- start: one line that the disk is empty and transient, and none for a machine without one
{
    my ($rc, $out, $err) = run('hps-tenant', 'acme', 'start', 'acme-mem');
    is($rc, 0, 'start exits 0') or diag $err;
    like($out, qr/^start ok: workload acme-mem$/m, 'start: the line it always had');
    like($out, qr/^memory disk acme-mem-vm\/scratch \(2G\): empty and transient, gone when the machine stops$/m, 'start: one line saying the disk is empty and transient');
    is(scalar(() = $out =~ /empty and transient/g), 1, 'start: said once');
    unlike($out . $err, qr/sch-001|\Q$StorageFixture::MAC\E|\/run\/hps|memdisk|tmpfs|mount/i, 'start: no host, no path, no store');
    ($rc, $out, $err) = run('hps-tenant', 'acme', 'start', 'acme-plain');
    unlike($out, qr/memory disk/, 'start of a machine with no memory disk says nothing of one');
    ($rc, $out, $err) = run('hps-tenant', 'acme', 'start', 'acme-mem', '--json');
    is_deeply(decode_json($out), { workload => 'acme-mem', tenant => 'acme', verb => 'start', ok => JSON::PP::true }, 'start --json: the result as it was');
}

#--- status: the disk with its name and size, no host detail
{
    my ($rc, $out, $err) = run('hps-tenant', 'acme', 'status', 'acme-mem');
    is($rc, 0, 'status exits 0') or diag $err;
    like($out, qr/^    memory disk scratch: 2G, empty at every start and gone when the machine stops$/m, 'status: the disk, its size and what it is');
    unlike($out . $err, qr/sch-001|\Q$StorageFixture::MAC\E|\/run\/hps|memdisk|tmpfs|present|absent|store/i, 'status: no host, no store, no path');
    ($rc, $out, $err) = run('hps-tenant', 'acme', 'status', 'acme-mem', '--json');
    my $j = decode_json($out);
    is_deeply($j->{vms}[0]{memory_disks}, [ { disk => 'scratch', memory => '2G' } ], 'status --json: name and size only');
    unlike($out, qr/present|host|store|\/run/i, 'status --json: nothing of the host');
    ($rc, $out) = run('hps-tenant', 'acme', 'status', 'acme-plain', '--json');
    ok(!exists decode_json($out)->{vms}[0]{memory_disks}, 'status --json of a machine with no memory disk has no such key');
}

#--- the operator's status says whether the store is there
{
    my ($rc, $out, $err) = run('hps-workload', 'status', 'acme-mem');
    is($rc, 0, 'hps-workload status exits 0') or diag $err;
    like($out, qr/^    memory disk scratch: 2G, empty at every start and gone at the stop; its store on the host is not known \(the node did not say\)$/m,
        'operator status: the disk, and that the node did not say whether its store is there');
}

done_testing;
