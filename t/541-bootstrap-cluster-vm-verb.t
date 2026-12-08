#!/usr/bin/env perl
# hps-bootstrap cluster-vm: the registry decides the refusals it can (a MAC another host record holds, a changed MAC, reordered disks,
# bad values), the node script bootstrap-cluster-vm decides the rest (stubbed here), and the two records are written only after
# the host's dry run said yes. A refusal writes nothing and, where the registry decides it, asks the host nothing. The host's side of the
# refusals (own disks, absent disks, memory, a running VM) is scripts/tests/test_bsl4_10_cluster_vm.bats.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use HPS::Registry;
use HPS::Registry::Keys;
use HPS::Bootstrap::Deploy;

my $root = tempdir('cvm.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", "$root/res");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
my ($bsl, $vm, $held, $listed, $bsl2, $other_vm) = qw(525400aabb01 525400aabb03 525400aabb09 525400aabb0a 525400aabb02 525400aabb77);
$reg->host_set($bsl, $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set($bsl2, $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl2' ]);
$reg->host_set('525400aabb05', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);
$reg->host_set($held, $_->[0], $_->[1]) for ([ TYPE => 'SCH' ], [ HOSTNAME => 'stray' ], [ STATE => 'HELD' ]);
$reg->host_set($listed, 'macs', [ { mac => '52:54:00:aa:bb:0b', ifname => 'eth0' }, { mac => '52:54:00:aa:bb:0c', ifname => 'eth1' } ]);
$reg->host_set($listed, 'HOSTNAME', 'lister');
$reg->host_set($bsl2, 'cluster_vm', { registry_mac => $other_vm, nic_mac => '52:54:00:aa:bb:77', memory_mib => 8192, vcpus => 4, bridge => 'br-prov', disks => ['x'] });
my $js = JSON::PP->new->canonical;
sub snap { join "\n", map { my $h = $_; map { "$h/$_=" . ($reg->host_get($h, $_) // '') } $reg->host_list($h) } sort $reg->host_list_all }

my @calls;
my %node = (rc => 0, stderr => '');
{
    package FakeRunner;
    sub new { bless {}, shift }
    # a model of the node script's answer: the dry run works memory out from --reserve (host RAM 16384 MiB, 8 CPUs), --apply is as given
    sub call {
        my ($s, %c) = @_;
        push @calls, \%c;
        return { rc => 0, stdout => "CLUSTER-VM-STATUS record=no\n", stderr => '' } if $c{script} eq 'cluster-vm-status';
        return { rc => $node{rc}, stdout => "CLUSTER-VM removed\n", stderr => $node{stderr} } if grep { $_ eq '--remove' } @{ $c{args} };
        my %a;
        my @args = @{ $c{args} };
        my @disks;
        while (@args) {
            my $k = shift @args;
            if ($k eq '--disk') { push @disks, shift @args }
            elsif ($k =~ /\A--(mac|memory|reserve|vcpus|bridge)\z/) { $a{$1} = shift @args }
        }
        my $apply = grep { $_ eq '--apply' } @{ $c{args} };
        my $mem = $a{memory} // 16384 - $a{reserve};
        return { rc => $node{rc}, stdout => '', stderr => $node{stderr} } if $node{rc} && (($apply && $node{at_apply}) || (!$apply && !$node{at_apply}));
        return { rc => 0, stdout => sprintf("CLUSTER-VM mac=%s memory=%d vcpus=%d bridge=%s disks=%s new%s\n", $a{mac}, $mem, $a{vcpus} // 8, $a{bridge} // 'br-prov', join(',', @disks), $apply ? '' : ' dry-run'), stderr => '' };
    }
}
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new);
sub refused {
    my ($code, $re, $what, $sub) = @_;
    my $n = @calls;
    my $before = snap();
    my $ok = eval { $sub->(); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH', "refused: $what");
    is($e->{code}, $code, "$what: exit $code") if ref $e eq 'HASH';
    like($e->{msg}, $re, "$what: the message names it") if ref $e eq 'HASH';
    is(snap(), $before, "$what: the registry is as it was");
    return $n;
}
my @base = (host => 'bsl1', mac => '52:54:00:AA:BB:03', disks => [ 'ata-A_1', 'ata-B_2' ]);

# ---- the keys are declared
for my $k (qw(cluster_vm bootstrap_host)) { ok(HPS::Registry::Keys::lookup('host', $k), "host key $k is in the catalogue") }
ok(HPS::Registry::Keys::lookup('cluster', 'bootstrap_reserve_mem_mib'), 'cluster key bootstrap_reserve_mem_mib is in the catalogue');

# ---- a dry run: the host is asked in a dry run, nothing is written
my $before = snap();
my $r = $d->cluster_vm(@base);
is(scalar @calls, 1, 'a dry run asks the host once');
is($calls[0]{script}, 'bootstrap-cluster-vm', 'the node script is bootstrap-cluster-vm');
is($calls[0]{mac}, $bsl, 'on the bootstrap host');
is("@{ $calls[0]{args} }", '--mac 52:54:00:aa:bb:03 --disk ata-A_1 --disk ata-B_2 --reserve 8192', 'the MAC lower-cased, the disks in the order given, the working default reserve, no --apply');
is(snap(), $before, 'the registry is untouched by a dry run');
like(join("\n", @{ $r->{notes} }), qr/would get cluster_vm on \Q$bsl\E/, 'the verb says what it would write');
like(join("\n", @{ $r->{notes} }), qr/no record of 52:54:00:aa:bb:03 yet/, 'and that the VM has no record yet');

# the cluster key and the options
@calls = ();
$reg->cluster_set('c1', 'bootstrap_reserve_mem_mib', '6144');
$d->cluster_vm(@base);
like("@{ $calls[0]{args} }", qr/--reserve 6144\z/, 'the cluster key bootstrap_reserve_mem_mib is the reserve');
$d->cluster_vm(@base, reserve => 2048, vcpus => 4, bridge => 'br-x');
is("@{ $calls[1]{args} }", '--mac 52:54:00:aa:bb:03 --disk ata-A_1 --disk ata-B_2 --reserve 2048 --vcpus 4 --bridge br-x', '--reserve, --vcpus and --bridge are passed');
$d->cluster_vm(@base, memory => 9000);
is("@{ $calls[2]{args} }", '--mac 52:54:00:aa:bb:03 --disk ata-A_1 --disk ata-B_2 --memory 9000', '--memory is passed instead of a reserve');
$reg->cluster_unset('c1', 'bootstrap_reserve_mem_mib');

# ---- values that are wrong: exit 2, no call
@calls = ();
refused(2, qr/--mac is a MAC/, 'a MAC that is not one', sub { $d->cluster_vm(@base, mac => 'nonsense') });
refused(2, qr/multicast/, 'a multicast MAC', sub { $d->cluster_vm(@base, mac => '53:54:00:aa:bb:03') });
refused(2, qr/at least one --disk/, 'no disk', sub { $d->cluster_vm(@base, disks => []) });
refused(2, qr/at most 8/, 'nine disks', sub { $d->cluster_vm(@base, disks => [ map { "d$_" } 1 .. 9 ]) });
refused(2, qr/given twice/, 'a disk twice', sub { $d->cluster_vm(@base, disks => [ 'a', 'a' ]) });
refused(2, qr/--disk is a name under \/dev\/disk\/by-id/, 'a disk that is a path', sub { $d->cluster_vm(@base, disks => ['/dev/sda']) });
refused(2, qr/--disk is a name under/, 'a disk with ..', sub { $d->cluster_vm(@base, disks => ['a..b']) });
refused(2, qr/do not go together/, '--memory with --reserve', sub { $d->cluster_vm(@base, memory => 9000, reserve => 4096) });
refused(2, qr/--memory is a whole number/, 'memory that is not a number', sub { $d->cluster_vm(@base, memory => '9G') });
refused(2, qr/--bridge is br-NAME/, 'a bridge that is not br-NAME', sub { $d->cluster_vm(@base, bridge => 'eth0') });
refused(3, qr/not a bootstrap layer host/, 'a host that is not a BSL', sub { $d->cluster_vm(@base, host => 'tch1') });
refused(2, qr/--status goes with no other option/, '--status with --apply', sub { $d->cluster_vm(host => 'bsl1', status => 1, apply => 1) });
refused(2, qr/--remove goes with no other option/, '--remove with a disk', sub { $d->cluster_vm(host => 'bsl1', remove => 1, disks => ['a']) });
is(scalar @calls, 0, 'none of them reached the host');

# ---- the registry's refusals: a MAC another record holds
$reg->host_set($held, 'bootstrap_host', $bsl2);
refused(3, qr/held by another host record \($held, stray, the cluster VM of host $bsl2\)/, 'a MAC of a record that is the VM of another bootstrap host', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:09') });
$reg->host_unset($held, 'bootstrap_host');
$reg->host_set($held, 'TYPE', 'BSL');
refused(3, qr/held by another host record \($held, stray, a bootstrap host \(TYPE BSL\)\)/, 'a MAC of a bootstrap host', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:09') });
$reg->host_set($held, 'TYPE', 'SCH');
refused(3, qr/listed as a NIC of host $listed/, 'a MAC another host lists as a NIC', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:0c') });
refused(3, qr/is the cluster VM of host $bsl2/, 'a MAC another bootstrap host\'s VM has', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:77') });
refused(3, qr/of the bootstrap host bsl1 itself/, 'the bootstrap host\'s own MAC', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:01') });
is(scalar @calls, 0, 'none of them reached the host');

# ---- the host refuses: nothing is written, and the apply call is never made
$node{rc} = 3;
$node{stderr} = "[bootstrap-cluster-vm] refused: disk ata-A_1 is a disk of the layer itself\n";
@calls = ();
my $snap0 = snap();
my $x = $d->cluster_vm(@base, apply => 1);
is($x->{rc}, 3, 'a refusal of the host is its exit code, 3');
like($x->{stderr}, qr/disk of the layer itself/, 'and its line');
is(snap(), $snap0, 'nothing is written to the registry');
is(scalar @calls, 1, 'with --apply the host is asked in a dry run first, and only once when it refuses');
ok(!grep({ $_ eq '--apply' } @{ $calls[0]{args} }), 'that call is a dry run');
$node{rc} = 0;
$node{stderr} = '';

# ---- apply with no record of the VM yet: cluster_vm is written, bootstrap_host cannot be
@calls = ();
$r = $d->cluster_vm(@base, apply => 1);
is(scalar @calls, 2, 'apply: a dry run, then the apply');
is("@{ $calls[1]{args} }", '--mac 52:54:00:aa:bb:03 --disk ata-A_1 --disk ata-B_2 --memory 8192 --vcpus 8 --bridge br-prov --apply', 'the apply carries the figures the dry run worked out, explicitly');
my $rec = $reg->host_get_json($bsl, 'cluster_vm');
is_deeply($rec, { registry_mac => $vm, nic_mac => '52:54:00:aa:bb:03', memory_mib => 8192, vcpus => 8, bridge => 'br-prov', disks => [ 'ata-A_1', 'ata-B_2' ] }, 'cluster_vm is on the record of the bootstrap host');
ok(!$reg->host_exists($vm), 'no record of the VM is made: the boot server holds it when it first network-boots');
like(join("\n", @{ $r->{notes} }), qr/run this verb again/, 'the verb says to run it again then');

# ---- the VM has booted and is held: the second run writes bootstrap_host and nothing else
$reg->host_set($vm, $_->[0], $_->[1]) for ([ STATE => 'HELD' ], [ arch => 'x86_64' ]);
@calls = ();
$r = $d->cluster_vm(@base, apply => 1);
is($reg->host_get($vm, 'bootstrap_host'), $bsl, 'bootstrap_host is on the record of the VM');
is_deeply($reg->host_get_json($bsl, 'cluster_vm'), $rec, 'cluster_vm is as it was');
like(join("\n", @{ $r->{notes} }), qr/bootstrap_host on $vm/, 'the verb says it');

# ---- an existing record: a changed MAC and reordered or dropped disks are refused; appended disks and other figures are not
$reg->host_set($vm, 'HOSTNAME', 'cvm1');
@calls = ();
refused(3, qr/a changed MAC would change the ZFS host id/, 'a changed MAC', sub { $d->cluster_vm(@base, mac => '52:54:00:aa:bb:04') });
refused(3, qr/keep them in that order/, 'reordered disks', sub { $d->cluster_vm(@base, disks => [ 'ata-B_2', 'ata-A_1' ]) });
refused(3, qr/keep them in that order/, 'a dropped disk', sub { $d->cluster_vm(@base, disks => ['ata-A_1']) });
is(scalar @calls, 0, 'none of them reached the host');
$r = $d->cluster_vm(@base, disks => [ 'ata-A_1', 'ata-B_2', 'ata-C_3' ], memory => 8192, apply => 1);
is_deeply($reg->host_get_json($bsl, 'cluster_vm')->{disks}, [ 'ata-A_1', 'ata-B_2', 'ata-C_3' ], 'a disk appended after the others is taken');
is($reg->host_get_json($bsl, 'cluster_vm')->{memory_mib}, 8192, 'and the memory');

# ---- the host takes the dry run and fails the apply: the registry is put back
my $good = $js->encode($reg->host_get_json($bsl, 'cluster_vm'));
$node{rc} = 1;
$node{at_apply} = 1;
$node{stderr} = "cannot write bootstrap.conf\n";
$r = $d->cluster_vm(@base, disks => [ 'ata-A_1', 'ata-B_2', 'ata-C_3', 'ata-D_4' ], memory => 5000, apply => 1);
is($r->{rc}, 1, 'a failed apply on the host is reported');
is($js->encode($reg->host_get_json($bsl, 'cluster_vm')), $good, 'and cluster_vm is as it was');
is($reg->host_get($vm, 'bootstrap_host'), $bsl, 'bootstrap_host is as it was');
like(join("\n", @{ $r->{notes} }), qr/the registry is as it was/, 'the verb says so');
$node{rc} = 0;
delete $node{at_apply};
$node{stderr} = '';

# the same failure on a first record leaves no record
$reg->host_unset($bsl, 'cluster_vm');
$reg->host_unset($vm, 'bootstrap_host');
$node{rc} = 1;
$node{at_apply} = 1;
$r = $d->cluster_vm(@base, apply => 1);
ok(!$reg->host_exists($bsl, 'cluster_vm'), 'a first record that the host did not take is not left in the registry');
ok(!$reg->host_exists($vm, 'bootstrap_host'), 'nor its link');
$node{rc} = 0;
delete $node{at_apply};

# ---- remove
$d->cluster_vm(@base, apply => 1);
@calls = ();
my $b4 = snap();
$r = $d->cluster_vm(host => 'bsl1', remove => 1);
is("@{ $calls[0]{args} }", '--remove', 'remove: a dry run of the node script');
is(snap(), $b4, 'and the registry is untouched');
$r = $d->cluster_vm(host => 'bsl1', remove => 1, apply => 1);
is("@{ $calls[1]{args} }", '--remove --apply', 'remove --apply: the node script with --apply');
ok(!$reg->host_exists($bsl, 'cluster_vm'), 'cluster_vm is gone from the bootstrap host');
ok(!$reg->host_exists($vm, 'bootstrap_host'), 'bootstrap_host is gone from the VM');
ok($reg->host_exists($vm), 'the record of the VM itself stays: it is a host of the registry');
$r = $d->cluster_vm(host => 'bsl1', remove => 1, apply => 1);
is($r->{rc}, 0, 'removing again is not an error');

# a bootstrap_host that names another host is not taken away
$reg->host_set($bsl, 'cluster_vm', $rec);
$reg->host_set($vm, 'bootstrap_host', $bsl2);
$d->cluster_vm(host => 'bsl1', remove => 1, apply => 1);
is($reg->host_get($vm, 'bootstrap_host'), $bsl2, 'a link to another host is left alone');

# ---- status
@calls = ();
$r = $d->cluster_vm(host => 'bsl1', status => 1);
is($calls[0]{script}, 'cluster-vm-status', 'status runs cluster-vm-status');
is_deeply($calls[0]{args}, [], 'with no argument');

done_testing;
