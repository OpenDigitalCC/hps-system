#!/usr/bin/env perl
# bin/hps-storage <host> controller show|release: the verbs as an operator types them, against a
# stand-in for hps-run (it records what the node would be sent). The vendor tool is a few bytes the
# test makes; no byte of HPE's package is used.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

$StorageFixture::NOW = time;
my $f   = StorageFixture::setup();
my $mac = $StorageFixture::MAC;
my $tmp = tempdir(CLEANUP => 1);
$f->{reg}->cluster_set('lab', 'network_dhcp_ip', '192.0.2.1');
StorageFixture::write_hps_run_shim("$tmp/hps-run");
my $res = "$tmp/res";
mkdir $res; mkdir "$res/vendor"; mkdir "$res/vendor/hpe";
my $bytes = "pretend ssacli package\n";
my $sum = sha256_hex($bytes);
my $name = 'ssacli-6.60-8.0_amd64.deb';
open(my $fh, '>', "$res/vendor/hpe/$name") or die; print $fh $bytes; close $fh;
open($fh, '>', "$res/vendor/hpe/$name.sha256") or die; print $fh "$sum  $name\n"; close $fh;

local $ENV{HPS_CONFIG_BASE}       = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}   = "$f->{base}/system.db";
local $ENV{HPS_RUN_CMD}           = "$tmp/hps-run";
local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
local $ENV{HPS_RESOURCES}         = $res;
local $ENV{SHIM_DIR}              = $tmp;
local $ENV{SUDO_USER}             = 'tester';
local $ENV{FAKE_NODE_STDOUT}      = '';

sub cli {
    my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-storage", @_);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out . $err);
}
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; @l } : () }
sub ncalls { my @x = calls(); return scalar @x }
sub reset_shim { unlink "$tmp/args", glob("$tmp/stdin.*") }

my ($rc, $out) = cli($mac, 'controller');
is($rc, 2, 'controller without an action: usage');
like($out, qr/show, help or release/, 'says so');
($rc, $out) = cli($mac, 'controller', 'wipe');
is($rc, 2, 'an unknown action: usage');
($rc, $out) = cli($mac, 'controller-release', '--slot', 0);
is($rc, 2, 'the internal op name is not an operation');
($rc, $out) = cli($mac, 'controller', 'show', '--slot', 0);
is($rc, 2, 'show with --slot: usage');
($rc, $out) = cli($mac, 'status', '--apply');
is($rc, 2, '--apply on another operation: usage');
($rc, $out) = cli($mac, 'controller', 'release', '--slot', 0, '--drives', '1I:1:1,1I:1:2');
is($rc, 2, 'release without --confirm-drives: usage');
is(ncalls(), 0, 'nothing was sent by any of those');

($rc, $out) = cli($mac, 'controller', 'show', '--dry-run');
is($rc, 0, 'show --dry-run: ok');
like($out, qr/Dry run: controller-show on host \Q$mac\E; nothing is sent/, 'names the op and no pool');
unlike($out, qr/pool/, '... and no pool');
like($out, qr/storage-controller show --tool-url http:\/\/192\.0\.2\.1\/vendor\/hpe\/\Q$name\E --tool-sha256 $sum/, 'prints the node call');
is(ncalls(), 0, 'nothing sent');

($rc, $out) = cli($mac, 'controller', 'show');
is($rc, 0, 'show: ok');
like($out, qr/^controller-show ok: host \Q$mac\E\n/m, 'the summary line has no pool');
my @c = calls();
is(scalar(@c), 1, 'one node call');
like($c[0], qr/storage-controller show --tool-url /, 'the script and action');
reset_shim();

my @rel = ($mac, 'controller', 'release', '--slot', 0, '--drives', '1I:1:1,1I:1:2', '--confirm-drives', '1I:1:2,1I:1:1');
($rc, $out) = cli(@rel);
is($rc, 0, 'release without --apply: ok (the node prints the plan)');
@c = calls();
is(scalar(@c), 1, 'one node call');
unlike($c[0], qr/--apply/, 'without --apply the node is not told to apply');
reset_shim();
($rc, $out) = cli(@rel, '--apply');
is($rc, 0, 'release --apply: ok');
@c = calls();
like($c[0], qr/--drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2 --apply/, 'the node is told to apply, for the two drives');
reset_shim();
($rc, $out) = cli(@rel, '--apply', '--dry-run');
is($rc, 0, 'release --apply --dry-run: ok');
like($out, qr/Dry run: controller-release/, 'a dry run');
is(ncalls(), 0, '... sends nothing');

($rc, $out) = cli($mac, 'controller', 'release', '--slot', 0, '--drives', '1I:1:1,1I:1:2', '--confirm-drives', '1I:1:1,1I:1:3', '--apply');
is($rc, 3, 'a confirmation that is not the same two drives is refused');
like($out, qr/does not name exactly/, 'says so');
is(ncalls(), 0, '... and nothing is sent');

# help: read only, a topic from the fixed words, and --topic belongs to help alone
reset_shim();
($rc, $out) = cli($mac, 'controller', 'help', '--topic', 'create');
is($rc, 0, 'controller help --topic create runs') or diag($out);
like(join('', calls()), qr/help --tool-url \S+ --tool-sha256 $sum --topic create/, '... and sends the help call with the topic');
($rc, $out) = cli($mac, 'controller', 'help', '--topic', 'bogus');
is($rc, 2, 'a topic outside the fixed words is refused');
like($out, qr/--topic is one of create, delete, modify, show/, '... naming them');
($rc, $out) = cli($mac, 'controller', 'show', '--topic', 'create');
is($rc, 2, '--topic is only for controller help');
($rc, $out) = cli($mac, 'controller', 'bogus');
like($out, qr/show, help or release/, 'the usage names the three actions');

reset_shim();
unlink "$res/vendor/hpe/$name.sha256";
($rc, $out) = cli($mac, 'controller', 'show');
is($rc, 3, 'no checksum file: refused');
like($out, qr/no checksum file/, 'says so');
is(ncalls(), 0, '... and nothing is sent');

done_testing;
