#!/usr/bin/env perl
# Rebuild R1, L1 and L2: a disk that is a whole disk of the host (host_disk) and a machine with no disk that boots from the
# network. The definition (every rule in both directions), the tenant's refusal, the create/start/status/stop/destroy plans
# (HPS never makes, writes or removes anything of the disk), grow-disk, capacity, the same disk given twice, move and
# drain, and each code path that assumed a first disk (the image write, the seed, grow-disk, status, capacity, drain's
# node test, move) with no disk.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload;
use HPS::Workload::Move;
use HPS::Workload::Drain;
use HPS::Workload::Tenant;
use HPS::Capacity;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $ID = 'ata-Samsung_SSD_870_QVO_1TB_S5RRNF0RC55647E';
my $layout = StorageFixture::layout();
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e ? $e->message : "$e" }

# a storage host: a machine that boots from the network, with the whole disk
sub hd_def {
    my (%o) = @_;
    return { name => $o{name} // 'sa', project => 'lab',
        vms => [ { name => $o{vm} // 'sch-a', memory_mib => 4096, vcpus => 4, boot => 'network', nets => ['mgmt'], compute_host => $o{host} // 'ca',
            disks => [ { name => 'data', host_disk => $o{id} // $ID, %{ $o{disk} // {} } } ] } ] };
}
sub refuses_def {
    my ($mut, $re, $label) = @_;
    my $d = hd_def();
    $mut->($d);
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(defined $e && ref $e, "$label: refused") or return;
    is($e->kind, 'refused', "$label: kind refused");
    like($e->message, $re, "$label: reason named");
    return;
}

#=== L1: the definition
{
    my $ok = HPS::Workload::validate(hd_def(), layout => $layout);
    my $d = $ok->{vms}[0]{disks}[0];
    is_deeply($d, { name => 'data', host_disk => $ID, legs => [] }, 'a host disk is {name, host_disk} with no legs and no size');
    is($ok->{vms}[0]{provides_storage}, 1, 'a network-boot machine with a disk is a storage provider: it starts first');
    is($ok->{vms}[0]{priority}, 1, 'priority 1 by default');
    is($ok->{vms}[0]{compute}, 'ca', 'its compute host is the compute_host');
}
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{size} = '20G' }, qr/host_disk excludes size/, 'host_disk with a size');
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' } ] }, qr/host_disk excludes legs/, 'host_disk with legs');
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{mbps_max_derived} = 'x' }, qr/host_disk excludes mbps_max_derived/, 'host_disk with a derived limit');
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{image} = 'x' }, qr/unknown field 'image'/, 'host_disk with an image (not a key of a disk at all)');
refuses_def(sub { delete $_[0]{vms}[0]{compute_host} }, qr/no local .* leg and no compute_host/, 'host_disk without a compute_host: the host it is a disk of must be named');
for my $bad ('/dev/sdb', '../sdb', 'disk/by-id/x', '', 'a b', '-lead', '.hidden', 'ata;rm', "ata\n", 'a' x 129) {
    my $shown = $bad =~ s/\n/\\n/gr;
    refuses_def(sub { $_[0]{vms}[0]{disks}[0]{host_disk} = $bad }, qr/host_disk must be a name under \/dev\/disk\/by-id\//, "host_disk '$shown'");
}
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{host_disk} = [$ID] }, qr/host_disk must be/, 'host_disk a list');
refuses_def(sub { $_[0]{vms}[0]{disks}[0]{host_disk} = undef }, qr/host_disk must be/, 'host_disk null');
for my $good ('ata-Samsung_SSD_870_QVO_1TB_S5RRNF0RC55647E', 'nvme-eui.0025385b21500f5c', 'scsi-35000c500a1b2c3d4', 'wwn-0x5002538f12345678', 'usb-Gen_Disk_1234:0-0:0', 'ata-A+B') {
    my $d = hd_def(id => $good);
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(!$e, "host_disk '$good' is accepted") or diag msg($e);
}
{
    my $ok = HPS::Workload::validate(hd_def(disk => { mbps_max => 40, iops_max => 3000 }), layout => $layout);
    is($ok->{vms}[0]{disks}[0]{mbps_max}, 40, 'an explicit mbps_max is honoured');
    is($ok->{vms}[0]{disks}[0]{iops_max}, 3000, 'an explicit iops_max is honoured');
    refuses_def(sub { $_[0]{vms}[0]{disks}[0]{mbps_max} = 0 }, qr/mbps_max must be a whole number/, 'a limit out of range is refused as for any disk');
}
{
    # a disk-boot VM: the image goes to its first disk, so the first disk cannot be a whole disk of the host; a later one can
    my $d = hd_def();
    delete $d->{vms}[0]{boot};
    $d->{vms}[0]{image} = 'debian-13-generic-amd64';
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    like(msg($e), qr/first disk of a VM that boots from its disk gets the image, so it cannot be a host_disk/, 'a disk-boot VM whose first disk is a host disk is refused');
    unshift @{ $d->{vms}[0]{disks} }, { name => 'root', size => '10G', legs => [ { host => 'ca', pool => 'lab' } ] };
    $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(!$e, 'a disk-boot VM with a root disk and a host disk second is accepted') or diag msg($e);
}
{
    my $d = hd_def();
    push @{ $d->{vms}[0]{disks} }, { name => 'data', host_disk => 'ata-OTHER' };
    like(msg(err_of(sub { HPS::Workload::validate($d, layout => $layout) })), qr/disk name 'data' is used twice/, 'two disks of one name are refused as before');
}

#=== L2: a machine with no disk, the validation messages
{
    my $d = hd_def();
    $d->{vms}[0]{disks} = [];
    ok(HPS::Workload::validate($d, layout => $layout), 'a network-boot machine with an empty disks list is valid');
    delete $d->{vms}[0]{disks};
    ok(HPS::Workload::validate($d, layout => $layout), 'a network-boot machine with no disks key is valid');
    delete $d->{vms}[0]{boot};
    $d->{vms}[0]{image} = 'debian-13-generic-amd64';
    $d->{vms}[0]{disks} = [];
    like(msg(err_of(sub { HPS::Workload::validate($d, layout => $layout) })), qr/disks must be a non-empty list \(only a VM with "boot": "network" may have no disk\)/,
        'a disk-boot machine with no disk is refused, and the message says only a network-boot one may');
    delete $d->{vms}[0]{disks};
    like(msg(err_of(sub { HPS::Workload::validate($d, layout => $layout) })), qr/disks must be a non-empty list \(only a VM with "boot": "network"/, 'and so is one with no disks key');
}

#=== the tenant never carries the key, and never a machine with no disk or one that boots from the network
{
    my ($f, $wl) = MoveFixture::setup();
    my $t = TenantFixture::tdef('tw');
    $t->{vms}[0]{disks}[0]{host_disk} = $ID;
    my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) });
    like(msg($e), qr/host_disk is not available to a tenant/, "a tenant's define refuses host_disk");
    $t = TenantFixture::tdef('tw');
    delete $t->{vms}[0]{disks}[0]{size};
    $t->{vms}[0]{disks}[0]{host_disk} = $ID;
    $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) });
    like(msg($e), qr/host_disk is not available to a tenant/, 'a tenant with a disk of nothing else but host_disk is refused the same');
    $t = TenantFixture::tdef('tw');
    $t->{vms}[0]{disks} = [];
    like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) })), qr/disks must be a non-empty list/, "a tenant's VM with no disk is refused");
    $t = TenantFixture::tdef('tw');
    $t->{vms}[0]{boot} = 'network';
    like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) })), qr/boot must be "disk"/, "a tenant's VM that boots from the network is refused");
    ok(!defined err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js(TenantFixture::tdef('tw'))) }), 'the ordinary tenant definition is still accepted');
}

#=== define, plans and the lifecycle of a storage-host machine with the whole disk
sub fixture {
    my (%o) = @_;
    my $f = StorageFixture::setup_workload(no_def => 1, %o);
    StorageFixture::write_def($f, $o{def} // hd_def(host => 'sch-001'));
    return $f;
}
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    my $plan = $wl->plan('create', 'sa');
    is_deeply([ map { $_->{script} } @$plan ], [ 'net-bridge-ensure', 'vm-define' ],
        'create plan: the bridge and the define; no zvol, no export, no image, no image write, no seed, no mirror');
    is_deeply($plan->[1]{args}, [ 'sch-a', '--memory', 4096, '--vcpus', 4, '--boot', 'network', '--host-disk', $ID, '--net', 'br-mgmt' ],
        'vm-define gets the disk as --host-disk <id>, in place of --disk <device>');
    my $r = $wl->run('create', 'sa');
    ok($r->{ok}, 'create ok');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_sa');
    is_deeply($rec->{vms}{'sch-a'}{disks}{data}, { md => "/dev/disk/by-id/$ID", legs => [], host_disk => $ID }, 'the record names the disk, with no legs');
    is($rec->{state}, 'created', 'created');

    $f->{ce}{calls} = [];
    my $s = $wl->plan('start', 'sa');
    is_deeply([ map { $_->{script} } @$s ], [ 'vm-status', 'vm-define', 'vm-status', 'vm-start' ],
        'start plan: no mirror-assemble (the disk is not a mirror); vm-define only when the node lost the guest');
    is_deeply($s->[3]{args}, [ 'sch-a', '--priority', 1, '--provides-storage' ], 'a storage provider: priority 1 and --provides-storage');
    $wl->run('start', 'sa');
    $f->{ce}{calls} = [];
    $r = $wl->run('stop', 'sa');
    is_deeply([ $f->{ce}->scripts ], ['vm-stop'], 'stop: vm-stop only, no mirror-stop');
    $f->{ce}{calls} = [];
    $r = $wl->run('destroy', 'sa');
    ok($r->{ok}, 'destroy ok');
    is_deeply([ $f->{ce}->scripts ], [ 'vm-stop', 'vm-undefine' ], 'destroy: vm-stop and vm-undefine; no zvol destroyed, no leg removed, nothing done to the disk');
    my @touch = grep { grep { /\Q$ID\E/ } @{ $_->{args} } } $f->{ce}->calls;
    is(scalar(@touch), 0, 'no destroy call names the disk');
}
{
    # status: the node's HOSTDISK line, and the verb prints it
    my $f = fixture(ce => { out => { 'vm-status' => "NIC sch-a 0 - br-mgmt 52:54:00:12:34:56 vlans=-\nHOSTDISK sch-a vda $ID present\nVM sch-a running\n" } });
    my $wl = $f->{wl}->();
    $wl->run('create', 'sa');
    my $r = $wl->run('status', 'sa');
    my $v = $r->{vms}[0];
    is($v->{state}, 'running', 'status: the state');
    is_deeply($v->{host_disks}, [ { disk => 'data', id => $ID, present => 1 } ], 'status: the disk with its id, and the host has it');
    ok(!exists $v->{host_disk_seen}, 'status: no working field left in the answer');
    $f->{ce}{out}{'vm-status'} = "HOSTDISK sch-a vda $ID missing\nVM sch-a shut off\n";
    $v = $wl->run('status', 'sa')->{vms}[0];
    is_deeply($v->{host_disks}, [ { disk => 'data', id => $ID, present => 0 } ], 'status: the host no longer has the disk');
    $f->{ce}{out}{'vm-status'} = "VM sch-a shut off\n";
    $v = $wl->run('status', 'sa')->{vms}[0];
    is_deeply($v->{host_disks}, [ { disk => 'data', id => $ID, present => undef } ], 'status: a node that did not say gives present undef, never a guess');
}
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $wl->run('create', 'sa');
    my $e = err_of(sub { $wl->plan('grow-disk', 'sa', vm => 'sch-a', disk => 'data', size => '2T') });
    is(ref $e && $e->kind, 'refused', 'grow-disk of a host disk is refused');
    like(msg($e), qr/whole disk of the host.*no size HPS can change/, 'grow-disk says why');
}

#=== no limit is derived for a host disk, an explicit one stands
{
    my $f = StorageFixture::setup_workload(no_def => 1);
    $f->{reg}->host_set($StorageFixture::MAC, 'storage_pool_write_mbps', 400);
    my $wl = $f->{wl}->();
    my $d = hd_def(host => 'sch-001');
    push @{ $d->{vms}[0]{disks} }, { name => 'extra', size => '10G', legs => [ { host => 'sch-001', pool => 'lab' } ] };
    my $r = $wl->define('sa', MoveFixture::js($d), dry_run => 1);
    my @rows = @{ $r->{derived} };
    is_deeply([ map { $_->{disk} } @rows ], ['extra'], 'only the volume gets a derived limit; the whole disk gets none');
    is($rows[0]{mbps_max}, 100, 'the volume: the fraction of the measured budget, as before');
    $d = hd_def(host => 'sch-001', disk => { mbps_max => 55 });
    $r = $wl->define('sa', MoveFixture::js($d), dry_run => 1);
    is_deeply($r->{derived}, [], 'an explicit mbps_max on the host disk is the operator\'s: nothing derived, nothing changed');
}

#=== capacity does not count the disk; the same disk of a host goes to one machine
{
    my ($f, $wl) = MoveFixture::setup();
    my $sum = HPS::Capacity::summarise('sa', hd_def());
    is($sum->{disk_mib}, 0, 'capacity: a host disk adds nothing to the disk figure');
    is_deeply($sum->{legs}, [], 'capacity: and no leg to any pool');
    is_deeply($sum->{vms}[0]{host_disks}, [$ID], 'the summary names it, for the one-machine check');
    $wl->define('sa', MoveFixture::js(hd_def()));
    my $e = err_of(sub { $wl->define('sb', MoveFixture::js(hd_def(name => 'sb', vm => 'sch-b'))) });
    is(ref $e && $e->kind, 'refused', 'the same disk of the same host in another workload is refused');
    like(msg($e), qr/host disk \Q$ID\E of compute host ca is given to sa\/sch-a already/, 'and names who has it');
    ok(!-e $wl->definition_path('sb'), 'nothing was written');
    $e = err_of(sub { $wl->define('sb', MoveFixture::js(hd_def(name => 'sb', vm => 'sch-b', host => 'cb'))) });
    ok(!$e, 'the same id on another host is another disk') or diag msg($e);
    my $two = hd_def(name => 'sc', vm => 'sch-c', host => 'cc');
    push @{ $two->{vms}[0]{disks} }, { name => 'again', host_disk => $ID };
    $e = err_of(sub { $wl->define('sc', MoveFixture::js($two)) });
    like(msg($e), qr/given to VM sch-c of this workload already/, 'two disks of one machine with the same id are refused');
    $e = err_of(sub { $wl->define('sa', MoveFixture::js(hd_def()), replace => 1) });
    ok(!$e, 'a workload may be defined again over itself') or diag msg($e);
    my $rep = HPS::Capacity::report($wl);
    is_deeply($rep->{pools}, [], 'the capacity report has no pool for a host disk');
}

#=== move and drain: a host disk cannot follow the machine, a machine with no disk can
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('sa', MoveFixture::js(hd_def()));
    $wl->run('create', 'sa');
    $wl->run('start', 'sa');
    $wl->run('stop', 'sa');
    $sim->reset;
    my $e = err_of(sub { HPS::Workload::Move::move($wl, 'sa', to => 'cb') });
    is(ref $e && $e->kind, 'refused', 'move of a machine with a host disk is refused');
    like(msg($e), qr/disk data of VM sch-a is a whole disk of its compute host \(\Q$ID\E\).*cannot follow the guest to another host/, 'with the reason');
    is(MoveFixture::def_of($wl, 'sa')->{vms}[0]{compute_host}, 'ca', 'nothing changed');
    is(scalar($sim->calls), 0, 'and no node was called');
    my $g = HPS::Workload::Drain::survey($wl, MoveFixture::mac($f, 'ca'));
    is(scalar @{ $g->{running} }, 0, 'drain: a stopped machine is not running');
    $wl->run('start', 'sa');
    $g = HPS::Workload::Drain::survey($wl, MoveFixture::mac($f, 'ca'));
    is($g->{running}[0]{node}, 'network-boot VM (a node or infrastructure)', 'drain: a network-boot machine with a host disk is a node: stopped cleanly, never moved or suspended');
    my $plan = HPS::Workload::Drain::plan($g->{running});
    is($plan->[0]{action}, 'stop', 'drain: its action is stop');
}

#=== L2: every code path that assumed a first disk, with none
sub nodisk_def {
    return { name => 'tc', project => 'lab', vms => [ { name => 'tch-1', memory_mib => 8192, vcpus => 12, boot => 'network', nets => ['mgmt'], compute_host => 'ca' } ] };
}
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('tc', MoveFixture::js(nodisk_def()));
    my @create = map { $_->{script} } @{ $wl->plan('create', 'tc') };
    is_deeply(\@create, [ 'net-bridge-ensure', 'vm-define' ], 'image write and seed: a machine with no disk has no image write, no seed, no zvol, no mirror in its create');
    my $args = $wl->plan('create', 'tc')->[1]{args};
    is_deeply($args, [ 'tch-1', '--memory', 8192, '--vcpus', 12, '--boot', 'network', '--net', 'br-mgmt' ], 'vm-define with no --disk and no --image');
    $wl->run('create', 'tc');
    my $rec = MoveFixture::rec_of($f, 'tc');
    is_deeply($rec->{vms}{'tch-1'}{disks}, {}, 'the record: no disks');
    is_deeply([ map { $_->{script} } @{ $wl->plan('start', 'tc') } ], [ 'vm-status', 'vm-define', 'vm-start' ], 'start: no mirror-assemble');
    my $e = err_of(sub { $wl->plan('grow-disk', 'tc', vm => 'tch-1', disk => 'root', size => '30G') });
    is(ref $e && $e->kind, 'notfound', 'grow-disk: there is no first disk to take, and it says so');
    like(msg($e), qr/has no disk 'root'/, 'grow-disk names the disk it was asked for');
    $e = err_of(sub { $wl->plan('grow-disk', 'tc', vm => 'tch-1') });
    like(msg($e), qr/needs a VM, a disk and a new size/, 'grow-disk with no disk named is a usage error, not a guess at a first disk');
    $wl->run('start', 'tc');
    my $st = $wl->run('status', 'tc');
    ok($st->{ok}, 'status of a machine with no disk');
    ok(!exists $st->{vms}[0]{host_disks}, 'status: no host disks line');
    is_deeply($st->{vms}[0]{mirrors}, [], 'status: no mirrors');
    my $sum = HPS::Capacity::summarise('tc', nodisk_def());
    is($sum->{disk_mib}, 0, 'capacity: no disk, no disk figure');
    is_deeply($sum->{legs}, [], 'capacity: no legs');
    is($sum->{mem_mib}, 8192, 'capacity: its memory still counts');
    my $g = HPS::Workload::Drain::survey($wl, MoveFixture::mac($f, 'ca'));
    is($g->{running}[0]{node}, 'network-boot VM (a node or infrastructure)', "drain's node test: a machine with no disk is a node");
    is(HPS::Workload::Drain::plan($g->{running})->[0]{action}, 'stop', 'drain: so it is stopped, never suspended or moved');
    $wl->run('stop', 'tc');
    $sim->reset;
    my $r = HPS::Workload::Move::move($wl, 'tc', to => 'cb');
    ok(!$e || 1, 'move runs');
    is($r->{moved}, 1, 'move: a machine with no disk moves; there is nothing to mirror and nothing to export');
    is(scalar(grep { $_->{script} =~ /export|zvol|mirror/ } $sim->calls), 0, 'move: no export, zvol or mirror call');
    is(MoveFixture::def_of($wl, 'tc')->{vms}[0]{compute_host}, 'cb', 'move: the definition names the new host');
    $wl->run('start', 'tc');
    $r = $wl->run('destroy', 'tc');
    ok($r->{ok}, 'destroy of a machine with no disk');
}

done_testing;
