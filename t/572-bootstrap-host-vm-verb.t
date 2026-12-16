#!/usr/bin/env perl
# hps-bootstrap host-vm-add, host-vm-change, host-vm-remove, host-vm-start, host-vm-stop, host-vm-list: the registry decides the refusals it can
# (a MAC another host record holds, a changed MAC, reordered disks, a disk two VMs name, a host that has a cluster VM, bad values), the node
# script bootstrap-host-vm decides the rest (stubbed here), and the records are written only after the host's dry run said yes. A refusal
# writes nothing and, where the registry decides it, asks the host nothing. The host's side of the refusals (own disks, memory and vcpus in
# total, a running VM) is scripts/tests/test_bsl4_18_host_vms.bats.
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

my $root = tempdir('hvm.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", "$root/res");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
my ($bsl, $bsl2, $bsl3, $held, $listed) = qw(525400aabb01 525400aabb02 525400aabb04 525400aabb09 525400aabb0a);
my $js = JSON::PP->new->canonical;
$reg->host_set($bsl, $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'lab1' ]);
$reg->host_set($bsl2, $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'lab2' ]);
$reg->host_set($bsl3, $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'lab3' ]);
$reg->host_set('525400aabb05', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);
$reg->host_set($held, $_->[0], $_->[1]) for ([ TYPE => 'SCH' ], [ HOSTNAME => 'stray' ], [ STATE => 'HELD' ]);
$reg->host_set($listed, 'macs', [ { mac => '52:54:00:aa:bb:0b', ifname => 'eth0' } ]);
$reg->host_set($listed, 'HOSTNAME', 'lister');
$reg->host_set($bsl2, 'cluster_vm', { registry_mac => '525400aabb77', nic_mac => '52:54:00:aa:bb:77', memory_mib => 8192, vcpus => 4, bridge => 'br-prov', disks => ['x'] });
$reg->host_set($bsl3, 'host_vms', [ { name => 'other', order => 1, registry_mac => '525400aabb66', nic_mac => '52:54:00:aa:bb:66', memory_mib => 2048, vcpus => 1, bridges => ['br-prov'], disks => [] } ]);
sub snap { join "\n", map { my $h = $_; map { "$h/$_=" . ($reg->host_get($h, $_) // '') } $reg->host_list($h) } sort $reg->host_list_all }

my @calls;
my %node = (rc => 0, stderr => '');
{
    package FakeRunner;
    sub new { bless {}, shift }
    # a model of the node script's answer: it echoes the record it was given (the memory, vcpus and order are explicit)
    sub call {
        my ($s, %c) = @_;
        push @calls, \%c;
        my @args = @{ $c{args} };
        return { rc => 0, stdout => "HOST-VM name=a order=1 unit=active vm=running disks=0/0\nHOST-VM name=ghost order=2 unit=inactive vm=not_defined disks=0/0\nHOST-VM-STATUS vms=2 active=1 running=1\n", stderr => '' }
            if $c{script} eq 'host-vm-status';
        my $apply = grep { $_ eq '--apply' } @args;
        my $act = shift @args;
        my $name = shift @args;
        return { rc => $node{rc}, stdout => '', stderr => $node{stderr} } if $node{rc} && (($apply && $node{at_apply}) || (!$apply && !$node{at_apply}));
        return { rc => 0, stdout => "HOST-VM $act name=$name\n", stderr => '' } unless $act eq '--set';
        my (%a, @disks, @bridges);
        while (@args) {
            my $k = shift @args;
            if ($k eq '--disk') { push @disks, shift @args }
            elsif ($k eq '--bridge') { push @bridges, shift @args }
            elsif ($k =~ /\A--(mac|memory|reserve|vcpus|order)\z/) { $a{$1} = shift @args }
        }
        return { rc => 0, stdout => sprintf("HOST-VM name=%s order=%d mac=%s memory=%d vcpus=%d bridges=%s disks=%s new%s\n", $name, $a{order}, $a{mac}, $a{memory}, $a{vcpus},
            join(',', @bridges ? @bridges : 'br-prov'), (@disks ? join(',', @disks) : 'none'), $apply ? '' : ' dry-run'), stderr => '' };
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
my @base = (host => 'lab1', name => 'storage1', mac => '52:54:00:AA:BB:11', memory => 4096, vcpus => 2, order => 10, disks => [ 'ata-A_1', 'ata-B_2' ]);
my %vm1 = (name => 'storage1', order => 10, registry_mac => '525400aabb11', nic_mac => '52:54:00:aa:bb:11', memory_mib => 4096, vcpus => 2, bridges => ['br-prov'], disks => [ 'ata-A_1', 'ata-B_2' ]);

# ---- the key is declared
ok(HPS::Registry::Keys::lookup('host', 'host_vms'), 'host key host_vms is in the catalogue');

# ---- a dry run: the host is asked in a dry run, nothing is written
my $before = snap();
my $r = $d->host_vm_add(@base);
is(scalar @calls, 1, 'a dry run asks the host once');
is($calls[0]{script}, 'bootstrap-host-vm', 'the node script is bootstrap-host-vm');
is($calls[0]{mac}, $bsl, 'on the bootstrap host');
is("@{ $calls[0]{args} }", '--set storage1 --mac 52:54:00:aa:bb:11 --memory 4096 --vcpus 2 --order 10 --reserve 8192 --disk ata-A_1 --disk ata-B_2', 'the MAC lower-cased, the working default reserve, the disks in the order given, no --apply');
is(snap(), $before, 'the registry is untouched by a dry run');
like(join("\n", @{ $r->{notes} }), qr/would get host_vms \(storage1\) on \Q$bsl\E/, 'the verb says what it would write');
like(join("\n", @{ $r->{notes} }), qr/no record of 52:54:00:aa:bb:11 yet/, 'and that the VM has no record yet');

@calls = ();
$reg->cluster_set('c1', 'bootstrap_reserve_mem_mib', '6144');
$d->host_vm_add(@base);
like("@{ $calls[0]{args} }", qr/--reserve 6144 /, 'the cluster key bootstrap_reserve_mem_mib is the reserve');
$d->host_vm_add(@base, reserve => 2048, bridges => [ 'br-prov', 'br-lab' ]);
is("@{ $calls[1]{args} }", '--set storage1 --mac 52:54:00:aa:bb:11 --memory 4096 --vcpus 2 --order 10 --reserve 2048 --bridge br-prov --bridge br-lab --disk ata-A_1 --disk ata-B_2', '--reserve and each --bridge are passed, in order');
$reg->cluster_unset('c1', 'bootstrap_reserve_mem_mib');

# ---- values that are wrong: exit 2, no call
@calls = ();
refused(2, qr/--mac is a MAC/, 'a MAC that is not one', sub { $d->host_vm_add(@base, mac => 'nonsense') });
refused(2, qr/multicast/, 'a multicast MAC', sub { $d->host_vm_add(@base, mac => '53:54:00:aa:bb:11') });
refused(2, qr/1 to 17 characters/, 'a name with a capital', sub { $d->host_vm_add(@base, name => 'Storage1') });
refused(2, qr/1 to 17 characters/, 'a name of 18 characters', sub { $d->host_vm_add(@base, name => 'a' x 18) });
refused(2, qr/1 to 17 characters/, 'no name', sub { $d->host_vm_add(@base, name => undef) });
refused(2, qr/--memory is needed/, 'no memory', sub { $d->host_vm_add(@base, memory => undef) });
refused(2, qr/--vcpus is needed/, 'no vcpus', sub { $d->host_vm_add(@base, vcpus => undef) });
refused(2, qr/--order is needed/, 'no order', sub { $d->host_vm_add(@base, order => undef) });
refused(2, qr/--order is a whole number from 0 to 99/, 'an order of 100', sub { $d->host_vm_add(@base, order => 100) });
refused(2, qr/--memory is a whole number/, 'memory that is not a number', sub { $d->host_vm_add(@base, memory => '9G') });
refused(2, qr/at most 8/, 'nine disks', sub { $d->host_vm_add(@base, disks => [ map { "d$_" } 1 .. 9 ]) });
refused(2, qr/given twice/, 'a disk twice', sub { $d->host_vm_add(@base, disks => [ 'a', 'a' ]) });
refused(2, qr/--disk is a name under \/dev\/disk\/by-id/, 'a disk that is a path', sub { $d->host_vm_add(@base, disks => ['/dev/sda']) });
refused(2, qr/--bridge is br-NAME/, 'a bridge that is not br-NAME', sub { $d->host_vm_add(@base, bridges => ['eth0']) });
refused(2, qr/--bridge br-a is given twice/, 'a bridge twice', sub { $d->host_vm_add(@base, bridges => [ 'br-a', 'br-a' ]) });
refused(2, qr/at most 4 bridges/, 'five bridges', sub { $d->host_vm_add(@base, bridges => [ map { "br-$_" } 1 .. 5 ]) });
refused(2, qr/--reserve is a whole number/, 'a reserve that is not a number', sub { $d->host_vm_add(@base, reserve => 'x') });
refused(3, qr/not a bootstrap layer host/, 'a host that is not a BSL', sub { $d->host_vm_add(@base, host => 'tch1') });
is(scalar @calls, 0, 'none of them reached the host');
my @none = (host => 'lab1', name => 'x', mac => '52:54:00:aa:bb:12', memory => 2048, vcpus => 1, order => 1);
ok(eval { $d->host_vm_add(@none, disks => []); 1 }, 'a VM with no disk is a good record (a compute host that boots into RAM)');
is("@{ $calls[0]{args} }", '--set x --mac 52:54:00:aa:bb:12 --memory 2048 --vcpus 1 --order 1 --reserve 8192', 'and no --disk is sent');
@calls = ();

# ---- the registry's refusals
$reg->host_set($held, 'bootstrap_host', $bsl2);
refused(3, qr/held by another host record \($held, stray, a VM of host $bsl2\)/, 'a MAC of a record that is the VM of another bootstrap host', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:09') });
$reg->host_unset($held, 'bootstrap_host');
$reg->host_set($held, 'TYPE', 'BSL');
refused(3, qr/held by another host record \($held, stray, a bootstrap host \(TYPE BSL\)\)/, 'a MAC of a bootstrap host', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:09') });
$reg->host_set($held, 'TYPE', 'SCH');
refused(3, qr/listed as a NIC of host $listed/, 'a MAC another host lists as a NIC', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:0b') });
refused(3, qr/is the cluster VM of host $bsl2/, 'a MAC another bootstrap host\'s cluster VM has', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:77') });
refused(3, qr/is the host VM other of host $bsl3/, 'a MAC a host VM of another bootstrap host has', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:66') });
refused(3, qr/of the bootstrap host lab1 itself/, 'the bootstrap host\'s own MAC', sub { $d->host_vm_add(@base, mac => '52:54:00:aa:bb:01') });
refused(3, qr/has no host VM storage1: hps-bootstrap host-vm-add makes it/, 'a change of a VM that is not there', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', memory => 2048) });
is(scalar @calls, 0, 'none of them reached the host');

# a host that has a cluster VM takes no host VM, and the other way round
refused(3, qr/has a cluster VM: a host has either/, 'a host that has a cluster VM', sub { $d->host_vm_add(@base, host => 'lab2') });
refused(3, qr/has host VMs: a host has either a cluster VM or host VMs/, 'cluster-vm on a host that has host VMs', sub { $d->cluster_vm(host => 'lab3', mac => '52:54:00:aa:bb:03', disks => ['d1']) });
refused(3, qr/is the host VM other of host $bsl3/, 'cluster-vm with a MAC a host VM of another host has', sub { $d->cluster_vm(host => 'lab1', mac => '52:54:00:aa:bb:66', disks => ['d1']) });
is(scalar @calls, 0, 'none of them reached the host');

# ---- the host refuses: nothing is written, and the apply call is never made
$node{rc} = 3;
$node{stderr} = "[bootstrap-host-vm] refused: disk ata-A_1 is a disk of the layer itself\n";
my $snap0 = snap();
my $x = $d->host_vm_add(@base, apply => 1);
is($x->{rc}, 3, 'a refusal of the host is its exit code, 3');
like($x->{stderr}, qr/disk of the layer itself/, 'and its line');
is(snap(), $snap0, 'nothing is written to the registry');
is(scalar @calls, 1, 'with --apply the host is asked in a dry run first, and only once when it refuses');
ok(!grep({ $_ eq '--apply' } @{ $calls[0]{args} }), 'that call is a dry run');
$node{rc} = 0;
$node{stderr} = '';

# ---- apply with no record of the VM yet: host_vms is written, bootstrap_host cannot be
@calls = ();
$r = $d->host_vm_add(@base, apply => 1);
is(scalar @calls, 2, 'apply: a dry run, then the apply');
is("@{ $calls[1]{args} }", "@{ $calls[0]{args} } --apply", 'the apply is the dry run with --apply');
is_deeply([ $reg->host_get_json($bsl, 'host_vms') ], [ [ \%vm1 ] ], 'host_vms is on the record of the bootstrap host');
ok(!$reg->host_exists('525400aabb11'), 'no record of the VM is made: the boot server holds it when it first network-boots');
like(join("\n", @{ $r->{notes} }), qr/run this verb again/, 'the verb says to run it again then');
refused(3, qr/has a host VM storage1 already: hps-bootstrap host-vm-change changes it/, 'an add of a name that is there', sub { $d->host_vm_add(@base) });

# a second VM, a compute host with no disk and two bridges; the list is kept by name
my @c1 = (host => 'lab1', name => 'compute1', mac => '52:54:00:aa:bb:21', memory => 2048, vcpus => 2, order => 20, bridges => [ 'br-prov', 'br-lab' ]);
$d->host_vm_add(@c1, apply => 1);
my @got = $reg->host_get_json($bsl, 'host_vms');
is(scalar @{ $got[0] }, 2, 'a second VM is added to the array');
is_deeply([ map { $_->{name} } @{ $got[0] } ], [ 'compute1', 'storage1' ], 'by name');
is_deeply($got[0][0]{disks}, [], 'the compute host has no disk');
is_deeply($got[0][0]{bridges}, [ 'br-prov', 'br-lab' ], 'and its bridges in NIC order');
refused(3, qr/is the MAC of the host VM storage1 of lab1/, 'a MAC another VM of the same host has', sub { $d->host_vm_add(@c1, name => 'compute2', mac => '52:54:00:aa:bb:11') });
refused(3, qr/disk ata-B_2 is named by the host VM storage1: a whole disk goes to one VM/, 'a disk another VM names', sub { $d->host_vm_add(@c1, name => 'compute2', mac => '52:54:00:aa:bb:22', disks => [ 'ata-C_3', 'ata-B_2' ]) });
refused(3, qr/is a MAC of the host VM compute1|is the MAC of the host VM compute1/, 'the other way round', sub { $d->host_vm_add(@base, name => 'storage2', mac => '52:54:00:aa:bb:21', disks => ['ata-D_4']) });

# ---- the VM has booted and is held: the second run writes bootstrap_host and nothing else
$reg->host_set('525400aabb11', $_->[0], $_->[1]) for ([ STATE => 'HELD' ], [ arch => 'x86_64' ]);
@calls = ();
$r = $d->host_vm_change(host => 'lab1', name => 'storage1', apply => 1);
is($reg->host_get('525400aabb11', 'bootstrap_host'), $bsl, 'bootstrap_host is on the record of the VM');
like(join("\n", @{ $r->{notes} }), qr/bootstrap_host on 525400aabb11/, 'the verb says it');
is_deeply([ $reg->host_get_json($bsl, 'host_vms') ], \@got, 'host_vms is as it was');
is("@{ $calls[0]{args} }", '--set storage1 --mac 52:54:00:aa:bb:11 --memory 4096 --vcpus 2 --order 10 --reserve 8192 --bridge br-prov --disk ata-A_1 --disk ata-B_2', 'a change given nothing carries the figures of the record');

# ---- change: what is not given is kept; a changed MAC and reordered or dropped disks are refused; appended disks and other figures are not
@calls = ();
refused(3, qr/a changed MAC would change the ZFS host id/, 'a changed MAC', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', mac => '52:54:00:aa:bb:12') });
refused(3, qr/keep them in that order/, 'reordered disks', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', disks => [ 'ata-B_2', 'ata-A_1' ]) });
refused(3, qr/keep them in that order/, 'a dropped disk', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', disks => ['ata-A_1']) });
is(scalar @calls, 0, 'none of them reached the host');
$r = $d->host_vm_change(host => 'lab1', name => 'storage1', disks => [ 'ata-A_1', 'ata-B_2', 'ata-C_3' ], memory => 5000, order => 5, apply => 1);
my ($s1) = grep { $_->{name} eq 'storage1' } @{ ($reg->host_get_json($bsl, 'host_vms')) };
is_deeply($s1->{disks}, [ 'ata-A_1', 'ata-B_2', 'ata-C_3' ], 'a disk appended after the others is taken');
is($s1->{memory_mib}, 5000, 'and the memory');
is($s1->{order}, 5, 'and the order');
is($s1->{vcpus}, 2, 'what was not given is kept');

# ---- the host takes the dry run and fails the apply: the registry is put back
my $good = $js->encode(scalar $reg->host_get_json($bsl, 'host_vms'));
$node{rc} = 1;
$node{at_apply} = 1;
$node{stderr} = "cannot write the record\n";
$r = $d->host_vm_change(host => 'lab1', name => 'storage1', disks => [ 'ata-A_1', 'ata-B_2', 'ata-C_3', 'ata-D_4' ], memory => 5001, apply => 1);
is($r->{rc}, 1, 'a failed apply on the host is reported');
is($js->encode(scalar $reg->host_get_json($bsl, 'host_vms')), $good, 'and host_vms is as it was');
is($reg->host_get('525400aabb11', 'bootstrap_host'), $bsl, 'bootstrap_host is as it was');
like(join("\n", @{ $r->{notes} }), qr/the registry is as it was/, 'the verb says so');
# a first record that the host did not take is not left
$r = $d->host_vm_add(@none, name => 'new1', mac => '52:54:00:aa:bb:31', apply => 1);
ok(!grep({ $_->{name} eq 'new1' } @{ $reg->host_get_json($bsl, 'host_vms') }), 'a first record that the host did not take is not left in the registry');
ok(!$reg->host_exists('525400aabb31'), 'nor its link');
$node{rc} = 0;
delete $node{at_apply};
$node{stderr} = '';

# ---- remove
@calls = ();
my $b4 = snap();
$r = $d->host_vm_remove(host => 'lab1', name => 'storage1');
is("@{ $calls[0]{args} }", '--remove storage1', 'remove: a dry run of the node script');
is(snap(), $b4, 'and the registry is untouched');
like(join("\n", @{ $r->{notes} }), qr/would lose host_vms \(storage1\) of \Q$bsl\E and bootstrap_host of 525400aabb11/, 'and says what it would remove');
$r = $d->host_vm_remove(host => 'lab1', name => 'storage1', apply => 1);
is("@{ $calls[1]{args} }", '--remove storage1 --apply', 'remove --apply: the node script with --apply');
is_deeply([ map { $_->{name} } @{ $reg->host_get_json($bsl, 'host_vms') } ], ['compute1'], 'only that VM is gone from host_vms');
ok(!$reg->host_exists('525400aabb11', 'bootstrap_host'), 'bootstrap_host is gone from the VM');
ok($reg->host_exists('525400aabb11'), 'the record of the VM itself stays: it is a host of the registry');
$r = $d->host_vm_remove(host => 'lab1', name => 'storage1', apply => 1);
is($r->{rc}, 0, 'removing again is not an error');
$d->host_vm_remove(host => 'lab1', name => 'compute1', apply => 1);
ok(!$reg->host_exists($bsl, 'host_vms'), 'the key is gone with the last VM');
# a bootstrap_host that names another host is not taken away
$reg->host_set($bsl, 'host_vms', [ \%vm1 ]);
$reg->host_set('525400aabb11', 'bootstrap_host', $bsl2);
$d->host_vm_remove(host => 'lab1', name => 'storage1', apply => 1);
is($reg->host_get('525400aabb11', 'bootstrap_host'), $bsl2, 'a link to another host is left alone');

# ---- start and stop: the unit of one VM through the host, no registry key
@calls = ();
$b4 = snap();
$d->host_vm_start(host => 'lab1', name => 'compute1');
$d->host_vm_start(host => 'lab1', name => 'compute1', apply => 1);
$d->host_vm_stop(host => 'lab1', name => 'compute1');
$d->host_vm_stop(host => 'lab1', name => 'compute1', apply => 1);
is_deeply([ map { "@{ $_->{args} }" } @calls ], [ '--start compute1', '--start compute1 --apply', '--stop compute1', '--stop compute1 --apply' ], 'start and stop, each a dry run unless --apply');
is(snap(), $b4, 'the registry is untouched');
refused(2, qr/1 to 17 characters/, 'a start of a name that is not one', sub { $d->host_vm_start(host => 'lab1', name => 'Bad_Name') });

# ---- resume: the node script bootstrap-host-vm --resume, a dry run unless --apply, --any-reason passed on, no registry key
@calls = ();
$b4 = snap();
$d->host_vm_resume(host => 'lab1', name => 'compute1');
$d->host_vm_resume(host => 'lab1', name => 'compute1', apply => 1);
$d->host_vm_resume(host => 'lab1', name => 'compute1', any_reason => 1, apply => 1);
is_deeply([ map { "@{ $_->{args} }" } @calls ], [ '--resume compute1', '--resume compute1 --apply', '--resume compute1 --any-reason --apply' ], 'resume, a dry run unless --apply, with --any-reason when given');
is($calls[0]{script}, 'bootstrap-host-vm', 'the node script is bootstrap-host-vm');
is(snap(), $b4, 'the registry is untouched');
refused(2, qr/1 to 17 characters/, 'a resume of a name that is not one', sub { $d->host_vm_resume(host => 'lab1', name => 'Bad_Name') });

# ---- list
@calls = ();
$reg->host_set($bsl, 'host_vms', [ { %vm1, name => 'a' }, { %vm1, name => 'inreg', registry_mac => '525400aabb41', nic_mac => '52:54:00:aa:bb:41' } ]);
$r = $d->host_vm_list(host => 'lab1');
is($calls[0]{script}, 'host-vm-status', 'list runs host-vm-status');
is_deeply($calls[0]{args}, [], 'with no argument');
my $notes = join("\n", @{ $r->{notes} });
like($notes, qr/names the host VM inreg and the host has no record of it/, 'a VM the registry names and the host does not have is said');
like($notes, qr/host has a record of the host VM ghost and the registry does not name it/, 'and the other way');

# ---- console: the tail of the serial console log, read only
{
    my $b = snap();
    @calls = ();
    $d->host_vm_console(host => 'lab1', name => 'a');
    is($calls[0]{script}, 'vm-console-log', 'console runs vm-console-log');
    is_deeply($calls[0]{args}, [ 'a', '--lines', 200 ], 'with the VM and 200 lines by default');
    $d->host_vm_console(host => 'lab1', name => 'a', lines => 15, qemu => 1);
    is_deeply($calls[1]{args}, [ 'a', '--lines', 15, '--qemu' ], 'with --lines and --qemu when given');
    $d->host_vm_console(host => 'lab1', name => 'a', lines => 2000);
    is_deeply($calls[2]{args}, [ 'a', '--lines', 2000 ], '2000 lines is the most');
    is(snap(), $b, 'the registry is untouched');
    my $n = @calls;
    refused(2, qr/--lines is a number from 1 to 2000/, 'zero lines', sub { $d->host_vm_console(host => 'lab1', name => 'a', lines => 0) });
    refused(2, qr/--lines is a number from 1 to 2000/, '2001 lines', sub { $d->host_vm_console(host => 'lab1', name => 'a', lines => 2001) });
    refused(2, qr/--lines is a number from 1 to 2000/, 'lines that are not a number', sub { $d->host_vm_console(host => 'lab1', name => 'a', lines => '5;ls') });
    refused(2, qr/1 to 17 characters/, 'a name that is not one', sub { $d->host_vm_console(host => 'lab1', name => 'Bad_Name') });
    is(scalar @calls, $n, 'the host is asked nothing for a bad argument');
    refused(4, qr/lab9|no host/i, 'a host that is not registered', sub { $d->host_vm_console(host => 'lab9', name => 'a') });
}

# ---- SMBIOS: the identity the guest reports, kept in the record and passed to the host
{
    $reg->host_set($bsl, 'host_vms', []);
    $reg->host_unset($bsl, 'host_vms');
    @calls = ();
    my @base = (@base, mac => "52:54:00:AA:BB:21");
    my %sm = (smbios_vendor => 'HPE', smbios_product => 'ProLiant DL360 Gen9', smbios_serial => 'CZ1234ABCD');
    my $b = snap();
    eval { $d->host_vm_add(@base, %sm); 1 } or die "ERR: $@->{msg}\n";
    like("@{ $calls[0]{args} }", qr/--disk ata-B_2 --smbios-vendor HPE --smbios-product ProLiant DL360 Gen9 --smbios-serial CZ1234ABCD\z/, 'smbios options reach the host (a dry run)');
    is(snap(), $b, 'a dry run writes no record');
    $d->host_vm_add(@base, %sm, apply => 1);
    is_deeply($reg->host_get_json($bsl, 'host_vms')->[0]{smbios}, { vendor => 'HPE', product => 'ProLiant DL360 Gen9', serial => 'CZ1234ABCD' }, 'the record holds smbios');
    @calls = ();
    $d->host_vm_change(host => 'lab1', name => 'storage1', smbios_serial => 'CZ9999', apply => 1);
    like("@{ $calls[-1]{args} }", qr/--smbios-vendor HPE --smbios-product ProLiant DL360 Gen9 --smbios-serial CZ9999 --apply\z/, 'a change keeps the vendor and product it is not given');
    is($reg->host_get_json($bsl, 'host_vms')->[0]{smbios}{serial}, 'CZ9999', 'and records the new serial');
    $d->host_vm_change(host => 'lab1', name => 'storage1', no_smbios => 1, apply => 1);
    ok(!exists $reg->host_get_json($bsl, 'host_vms')->[0]{smbios}, '--no-smbios takes them away');
    unlike("@{ $calls[-1]{args} }", qr/smbios/, 'and passes none');
    $d->host_vm_change(host => 'lab1', name => 'storage1', memory => 4096, apply => 1);
    ok(!exists $reg->host_get_json($bsl, 'host_vms')->[0]{smbios}, 'a record with none gets none');
    refused(2, qr/vendor and --smbios-product are given together/, 'a vendor with no product', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', smbios_vendor => 'HPE') });
    refused(2, qr/--smbios-product is 1 to 63 characters/, 'a value with a character the rule does not allow', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', smbios_vendor => 'HPE', smbios_product => 'a;b') });
    refused(2, qr/--smbios-vendor is 1 to 63 characters/, 'a value of 64 characters', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', smbios_vendor => 'a' x 64, smbios_product => 'x') });
    refused(2, qr/--smbios-serial is 1 to 63 characters/, 'a serial that starts with a space', sub { $d->host_vm_change(host => 'lab1', name => 'storage1', smbios_vendor => 'HPE', smbios_product => 'x', smbios_serial => ' x') });
    $reg->host_unset($bsl, 'host_vms');
}

# ---- a MAC that a workload still records is refused, naming the workload and the release verb
{
    $reg->cluster_set('c1', 'workload_sch-wl', { state => 'created', vms => { 'sch-a' => { host => 'x', state => 'stopped', macs => ['52:54:00:aa:bb:c1'] } } });
    my $n = @calls;
    refused(3, qr/\AMAC 52:54:00:aa:bb:c1 is the NIC of VM sch-a of the workload sch-wl, still recorded: release it first \(hps-workload release sch-wl\)\z/,
        'a MAC of a workload still recorded', sub { $d->host_vm_add(@base, mac => '52:54:00:AA:BB:C1') });
    is(scalar @calls, $n, 'the host is asked nothing');
    $reg->cluster_set('c1', 'workload_sch-wl_destroyed', { at => 'x', by => 'y', released => JSON::PP::true });
    $reg->cluster_unset('c1', 'workload_sch-wl');
    my $ok = eval { $d->host_vm_add(@base, mac => '52:54:00:AA:BB:C1'); 1 };
    ok($ok, 'once released (the record gone) the MAC is taken') or diag $@->{msg};
    $reg->cluster_unset('c1', 'workload_sch-wl_destroyed');
}

done_testing;
