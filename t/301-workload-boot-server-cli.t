#!/usr/bin/env perl
# bin/hps-workload with a boot_server: `set --boot-server` (the forms, the usage errors, the dry run), and
# `start` of a VM that names one: refused (3) naming the boot server when it cannot become ready,
# --no-boot-wait skips the wait, a VM with no boot_server is not touched by it.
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
sub dep_def {
    my ($name, $spec) = @_;
    my $d = DrainFixture::wdef($name, 3);
    my $v = $d->{vms}[0];
    delete $v->{image};
    @$v{qw(boot compute_host)} = ('network', $DrainFixture::HOST);
    $v->{boot_server} = $spec if defined $spec;
    return $d;
}
DrainFixture::make($f, $wl, 'zips', 4);
DrainFixture::make($f, $wl, 'plain', 3);
StorageFixture::write_def($f, dep_def('anode', 'nowhere'));
$wl->run('create', 'anode');
StorageFixture::write_def($f, dep_def('bnode'));
$wl->run('create', 'bnode');
sub stored { my ($n) = @_; return JSON::PP->new->decode(do { open(my $fh, '<', $f->{reg}->workload_dir('lab') . "/$n.json") or die "$n: $!"; local $/; <$fh> }) }

my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_RUN_CMD} = "$tmp/hps-run";
local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
local $ENV{HPS_STORAGE_NO_SYSLOG}  = 1;
local $ENV{SHIM_DIR} = $tmp;
local $ENV{SUDO_USER} = 'tester';
sub cli {
    my @args = @_;
    local $ENV{HPS_CONFIG_BASE}     = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}       = $f->{base};
    delete $ENV{HPS_BOOT_READY_SKIP};
    my $q = join ' ', map {"'$_'"} ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @args);
    my $out = qx($q 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    return ($rc, $out, scalar <$e>);
}
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; @l } : () }

#--- set --boot-server
my ($rc, $out, $err) = cli('set', 'bnode', '--boot-server', 'zips', '--dry-run');
is($rc, 0, 'dry run: 0') or diag $err;
like($out, qr/boot_server of VM bnode-vm: none -> "zips"/, 'text');
ok(!exists stored('bnode')->{vms}[0]{boot_server}, 'nothing written');
($rc, $out) = cli('set', 'bnode', '--boot-server', 'zips', '--json');
is($rc, 0, 'set: 0');
is(decode_json($out)->{changes}[0]{key}, 'boot_server', '--json names the key');
is(stored('bnode')->{vms}[0]{boot_server}, 'zips', 'written');
($rc) = cli('set', 'bnode', '--vm', 'bnode-vm', '--boot-server', 'zips:zips-vm');
is($rc, 0, 'the workload:vm form (no "/" through the operator API)');
is(stored('bnode')->{vms}[0]{boot_server}, 'zips/zips-vm', 'stored as workload/vm');
($rc) = cli('set', 'bnode', '--boot-server', 'none');
is($rc, 0, 'none');
ok(!exists stored('bnode')->{vms}[0]{boot_server}, 'removed');
is((cli('set', 'bnode', '--boot-server', 'Bad Name'))[0], 2, 'bad value: usage (2)');
is((cli('set', 'bnode', '--boot-server', 'a/b/c'))[0], 2, 'three parts: usage (2)');
is((cli('set', 'bnode', '--boot-server', 'bnode'))[0], 3, 'itself: refused (3)');
is((cli('set', 'plain', '--boot-server', 'zips'))[0], 3, 'a disk-boot VM: refused (3)');
is((cli('set', 'bnode', '--vm', 'nope', '--boot-server', 'zips'))[0], 3, 'unknown VM: refused (3)');
is((cli('set', 'bnode', '--vm', 'bnode-vm'))[0], 2, '--vm alone: usage (2)');
is((cli('start', 'bnode', '--boot-server', 'zips'))[0], 2, 'on another verb: usage (2)');
is((cli('set', 'nope', '--boot-server', 'zips'))[0], 4, 'unknown workload: not found (4)');
like((cli('set', 'bnode', '--boot-server', 'none', '--dry-run'))[1], qr/nothing to change/, 'none on a VM without one: nothing to change');

#--- start: refused, naming the boot server
unlink "$tmp/args";
($rc, $out, $err) = cli('start', 'anode');
is($rc, 3, 'start of a VM whose boot server cannot be found: refused (3)') or diag "$out$err";
like($err, qr/hps-workload: start anode refused: the boot server nowhere of VM anode-vm is not ready after 0 s \(workload nowhere has no record/, 'naming the boot server and why');
like($err, qr/--no-boot-wait/, 'and the way round');
is(scalar(() = calls()), 0, 'nothing was sent to a node');
is(DrainFixture::state($f, 'anode'), 'defined', 'the record is unchanged');

#--- skipped
($rc, $out, $err) = cli('start', 'anode', '--no-boot-wait');
is($rc, 0, '--no-boot-wait: the start goes ahead') or diag "$out$err";
like($out, qr/start ok: workload anode/, 'and says so');

#--- not gated: a VM with no boot_server; --dry-run
($rc) = cli('start', 'plain', '--dry-run');
is($rc, 0, 'start --dry-run is not gated');
($rc) = cli('stop', 'anode');
is($rc, 0, 'stop is not gated');
($rc) = cli('start', 'anode', '--dry-run');
is($rc, 0, 'dry run of a VM with a boot_server is not gated');

#--- autostart dry run on the command line
($rc, $out) = cli('autostart', $DrainFixture::HOST, '--dry-run');
is($rc, 0, 'autostart --dry-run: 0');

done_testing;
