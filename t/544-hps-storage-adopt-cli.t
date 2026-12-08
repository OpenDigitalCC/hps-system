#!/usr/bin/env perl
# bin/hps-storage <to-host> adopt-pool --from <from-host> [--apply]: the command line. A dry run unless
# --apply (as hps-bootstrap ips-seed), exit 3 for a named refusal before any node script, 4 for a host that
# is not there, 2 for usage; the key in no argument and no output. The logic is in
# t/542-storage-adopt-pool.t; the node script's in scripts/tests/test_storage_pool_adopt.bats.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

$StorageFixture::NOW = time;
my ($BARE, $BSL, $VM) = ($StorageFixture::MAC, '525400000010', '525400000020');
my $f = StorageFixture::setup();
my $reg = $f->{reg};
my $ks = HPS::Keysafe->new(registry => $reg, state_sync => sub { });
$reg->cluster_set('lab', 'network_cidr', '10.0.0.0/24');
for my $m ($BARE, $BSL, $VM) { $reg->host_set($m, 'NETMASK', '255.255.255.0') }
$reg->host_set($BARE, 'IP', '10.0.0.11');
$reg->host_set($BARE, 'storage_pool', 'lab');
$reg->host_set($BARE, 'storage_state', 'down');
$reg->host_set($BARE, 'storage_exports', [ { zvol => 'lab/enc/vm/t0-root', iqn => 'iqn.2026-11.hps.lab:sch-001:t0-root', initiator => 'iqn.2026-11.hps.lab:cmp-1:i', portal => '10.0.0.11' } ]);
$reg->host_set($BSL, 'IP', '10.0.0.12');
$reg->host_set($BSL, 'HOSTNAME', 'bsl-1');
$reg->host_set($BSL, 'TYPE', 'BSL');
$reg->host_set($BSL, 'STATE', 'UNMANAGED');
$reg->host_set($BSL, 'macs', [ { mac => '52:54:00:00:00:01' } ]);
$reg->host_set($BSL, 'cluster_vm', { registry_mac => $VM, nic_mac => '52:54:00:00:00:20', disks => ['ata-D1'] });
$reg->host_set($VM, 'IP', '10.0.0.13');
$reg->host_set($VM, 'HOSTNAME', 'vm-1');
$reg->host_set($VM, 'TYPE', 'SCH');
$reg->host_set($VM, 'STATE', 'NETWORK_BOOT');
$reg->host_set($VM, 'bootstrap_host', $BSL);
$reg->host_set($VM, 'ctrl_exec_paired_at', 1_790_000_000);
$ks->get_or_create_key($BARE, 'enc');
my $hex = unpack('H*', $ks->get_or_create_key($BARE, 'enc'));

my $tmp = tempdir(CLEANUP => 1);
StorageFixture::write_hps_run_shim("$tmp/hps-run");
local $ENV{HPS_CONFIG_BASE}       = $f->{base};
local $ENV{HPS_SYSTEM_REGISTRY}   = "$f->{base}/system.db";
local $ENV{HPS_RUN_CMD}           = "$tmp/hps-run";
local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
local $ENV{SHIM_DIR}              = $tmp;
local $ENV{SUDO_USER}             = 'tester';

sub cli {
    my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-storage", @_);
    my $out = qx(@cmd 2>$tmp/stderr);
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    return ($rc, $out . $err, $out);
}
sub calls { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; @l } : () }
sub scripts { return grep { !/--ping/ } calls() }
sub reset_shim { unlink "$tmp/args", glob("$tmp/stdin.*") }

# --- usage
my ($rc, $out) = cli($VM, 'adopt-pool');
is($rc, 2, 'adopt-pool without --from: usage');
like($out, qr/needs --from/, 'says so');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, '--apply', '--dry-run');
is($rc, 2, '--apply and --dry-run do not go together');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, 'extra');
is($rc, 2, 'an extra argument');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, '--wipe');
is($rc, 2, 'another verb\'s option');
($rc, $out) = cli($VM, 'up', '--from', $BARE);
is($rc, 2, '--from is for adopt-pool only');
like($out, qr/--from is only for adopt-pool/, 'says so');
my @none = calls();
is(scalar @none, 0, 'usage errors call nothing');

# --- not found, refused: before any node script
($rc, $out) = cli($VM, 'adopt-pool', '--from', 'no-such-host');
is($rc, 4, 'an unknown from host: exit 4');
($rc, $out) = cli('no-such-host', 'adopt-pool', '--from', $BARE);
is($rc, 4, 'an unknown to host: exit 4');
$reg->host_unset($VM, 'bootstrap_host');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE);
is($rc, 3, 'two records not shown to be one machine: refused, exit 3');
like($out, qr/adopt-pool refused \(not-same-machine\)/, 'by name');
is(scalar(scripts()), 0, 'no node script called');
is($reg->host_exists($VM, 'storage_pool') ? 1 : 0, 0, 'nothing written');
$reg->host_set($VM, 'bootstrap_host', $BSL);
reset_shim();

# --- the dry run is the default
($rc, $out) = cli($VM, 'adopt-pool', '--from', 'sch-001');
is($rc, 0, 'a dry run: exit 0');
like($out, qr/\ADry run: adopt-pool: pool lab of sch-001 \($BARE\) to vm-1 \($VM\); forward, mode new\./, 'it says so, and which way');
like($out, qr/Nothing is sent or changed; add --apply/, 'and how to carry it out');
like($out, qr/storage-pool-adopt lab --force-foreign/, 'it prints the node call');
like($out, qr/keysafe: copy the 'enc' key/, 'the key copy');
like($out, qr/iscsi-export lab\/enc\/vm\/t0-root --iqn \S+ --initiator \S+ --portal 10\.0\.0\.13/, 'the up path, with the new portal');
like($out, qr/Exports of sch-001 that move to vm-1/, 'the exports');
like($out, qr/Workload records, kept disks and definitions that name sch-001/, 'the affected list');
like($out, qr/renames no host, rewrites no workload leg or IQN/, 'what is not done');
is(scalar(scripts()), 0, 'no node script called by a dry run');
ok(!$reg->host_exists($VM, 'storage_pool'), 'nothing written');
ok(!$ks->has_key($VM, 'enc'), 'no key copied');
unlike($out, qr/\Q$hex\E/, 'no key in the output');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, '--json');
is($rc, 0, 'json dry run');
my $doc = decode_json($out);
is($doc->{dry_run}, 1, 'dry_run: 1');
is($doc->{exports}[0]{portal}, '10.0.0.13', 'the portal in the plan');
unlike($out, qr/\Q$hex\E/, 'no key in the json');
reset_shim();

# --- apply
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, '--apply');
is($rc, 0, 'applied: exit 0');
like($out, qr/\Aadopt-pool: pool lab of sch-001/, 'not a dry run');
like($out, qr/== 1\. storage-pool-import lab \(exit 0\)/, 'up ran');
like($out, qr/up ok: host $VM, pool lab/, 'and said so');
my @s = scripts();
like($s[0], qr/\A--json\s+$VM\s+storage-pool-adopt lab --force-foreign\s*\z/, 'the first node call: the adopt with the one force flag');
is(scalar(grep { / -f( |\z)/ } @s), 0, 'no call carries -f');
is_deeply([ map { (grep { !/\A--/ && !/\A[0-9]{12}\z/ } split ' ', $_)[0] } @s ], [qw(storage-pool-adopt storage-pool-import dataset-unlock iscsi-export)], 'the calls, in order');
is($reg->host_get($VM, 'storage_pool'), 'lab', 'the VM records the pool');
is($reg->host_get($VM, 'storage_adopted_from'), $BARE, 'and where it came from');
ok($ks->has_key($VM, 'enc'), 'it holds the key');
is(scalar(grep { index($_, $hex) >= 0 } calls()), 0, 'the key is in no argument');
unlike($out, qr/\Q$hex\E/, 'nor in the output');
my @in = grep { -s $_ } glob("$tmp/stdin.*");
is(scalar(grep { do { open(my $h, '<', $_) or die; local $/; index(scalar <$h>, $hex) >= 0 } } @in), 1, 'it is in one input only: the unlock of up');
($rc, $out) = cli($VM, 'adopt-pool', '--from', $BARE, '--apply');
is($rc, 3, 'a second adopt: refused');
like($out, qr/\(already-adopted\)/, 'by name');

done_testing;
