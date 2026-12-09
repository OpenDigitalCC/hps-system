#!/usr/bin/env perl
# hps-workload release: a machine that becomes a host VM of a bootstrap layer host. Its workload record and the libvirt definition on its
# compute host go; a disk, the host record, the reservations and the stored definition are not touched; only a workload whose every disk is a
# host_disk (or that has none) is released; a compute host that does not answer is registry only; create brings the workload back.
# Autostart skips a guest whose MAC is a host VM of a bootstrap host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Workload;
use HPS::Workload::Release;
use HPS::Workload::Autostart;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e && $e->can('message') ? $e->message : "$e" }

package StateCE {
    our @ISA = ('FakeCE');
    sub ping { return 1 }
    sub call {
        my ($self, %c) = @_;
        die "no route to host\n" if $self->{down};
        my $r = $self->SUPER::call(%c);
        return $r unless $c{script} eq 'vm-status';
        my $vm = $c{args}[0];
        my $a = $self->{state}{$vm} // 'shut off';
        return { rc => 4, stdout => '', stderr => "VM $vm not defined\n" } if $a eq 'notdef';
        return { rc => 0, stdout => "NIC $vm 0 - br-mgmt 52:54:00:00:00:aa vlans=-\nVM $vm $a\n", stderr => '' };
    }
}

my $MACA = '52:54:00:00:00:aa';
sub machine {
    my ($w, $vm, %o) = @_;
    return { name => $w, project => 'lab', vms => [ { name => $vm, memory_mib => 1024, vcpus => 1, boot => 'network', nets => ['mgmt'],
        compute_host => $DrainFixture::HOST, ($o{disk} ? (disks => [ { name => 'data', host_disk => $o{disk} } ]) : ()) } ] };
}
sub fleet {
    my ($f, $wl) = DrainFixture::setup();
    bless $f->{ce}, 'StateCE';
    StorageFixture::write_def($f, machine('wsa', 'sch-a', disk => 'ata-FAKE_A'));
    StorageFixture::write_def($f, machine('wt1', 'tch-1'));
    DrainFixture::make($f, $wl, 'wvol', undef, 'stopped');
    for my $w (qw(wsa wt1)) {
        $wl->run('create', $w);
        $wl->run('start', $w);
        $wl->run('stop', $w);
        DrainFixture::set_rec($f, $w, sub { $_[0]{vms}{ $w eq 'wsa' ? 'sch-a' : 'tch-1' }{macs} = [$w eq 'wsa' ? $MACA : '52:54:00:00:00:bb'] });
    }
    $f->{ce}{state} = {};
    DrainFixture::reset_calls($f);
    return ($f, $wl);
}
sub snap { my ($f) = @_; return JSON::PP->new->canonical->encode({ map { $_ => scalar $f->{reg}->host_get($StorageFixture::MAC, $_) } $f->{reg}->host_list($StorageFixture::MAC) }) }

# ---- refusals leave everything as it was
{
    my ($f, $wl) = fleet();
    my $e = err_of(sub { HPS::Workload::Release::release($wl, 'wvol') });
    is(ref $e && $e->kind, 'refused', 'a workload with a volume-backed disk is refused');
    like(msg($e), qr/not a whole disk of the host \(wvol-vm\/root\)/, 'it names the disk');
    ok($f->{reg}->cluster_exists('lab', 'workload_wvol'), 'its record is still there');
    $e = err_of(sub { HPS::Workload::Release::release($wl, 'nosuch') });
    is(ref $e && $e->kind, 'notfound', 'a workload that does not exist is not found');
    $f->{ce}{state}{'tch-1'} = 'running';
    $e = err_of(sub { HPS::Workload::Release::release($wl, 'wt1') });
    is(ref $e && $e->kind, 'refused', 'a running guest is refused');
    like(msg($e), qr/stop it first/, 'it says to stop it');
    ok($f->{reg}->cluster_exists('lab', 'workload_wt1'), 'its record is still there');
    is(scalar(grep { $_ eq 'vm-undefine' } $f->{ce}->scripts), 0, 'nothing was undefined');
}

# ---- a dry run, then the release
{
    my ($f, $wl) = fleet();
    my $before = snap($f);
    my $resv = $f->{reg}->cluster_exists('lab', 'workloadnet_wsa') ? $f->{reg}->cluster_get_json('lab', 'workloadnet_wsa') : undef;
    my $r = HPS::Workload::Release::release($wl, 'wsa', dry_run => 1);
    is($r->{dry_run}, 1, 'dry run');
    is($r->{vms}{'sch-a'}{action}, 'undefine', 'the plan says the definition is removed');
    ok($f->{reg}->cluster_exists('lab', 'workload_wsa'), 'a dry run keeps the record');
    is(scalar(grep { $_ eq 'vm-undefine' } $f->{ce}->scripts), 0, 'and undefines nothing');
    DrainFixture::reset_calls($f);

    $r = HPS::Workload::Release::release($wl, 'wsa');
    is($r->{registry_only}, 0, 'released on the node too');
    is_deeply([ $f->{ce}->scripts ], [ 'vm-status', 'vm-undefine' ], 'only vm-status and vm-undefine are called: no disk, no storage, no mirror');
    is(scalar(grep { grep { /ata-FAKE_A/ } @{ $_->{args} } } $f->{ce}->calls), 0, 'no call names the disk');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_wsa'), 'the workload record is gone');
    my $note = $f->{reg}->cluster_get_json('lab', 'workload_wsa_destroyed');
    ok($note->{released}, 'the note says released');
    ok(!$note->{registry_only}, 'and not registry only');
    ok(-e $wl->definition_path('wsa'), 'the stored definition is kept');
    is(snap($f), $before, 'the host record is as it was');
    is_deeply($f->{reg}->cluster_exists('lab', 'workloadnet_wsa') ? $f->{reg}->cluster_get_json('lab', 'workloadnet_wsa') : undef, $resv, 'the reservations are as they were');
    ok((grep { /release wsa ok/ } @{ $f->{log} }), 'an event line');
    like(HPS::Workload::Release::render($r), qr/release wsa/, 'render');
    $r = HPS::Workload::Release::release($wl, 'wt1');
    ok($r->{vms}{'tch-1'}, 'a machine with no disk is released too');

    # create brings it back
    $f->{ce}{state}{'sch-a'} = 'notdef';
    my $c = $wl->run('create', 'wsa');
    ok($c->{ok}, 'create brings the workload back from the stored definition');
    ok($f->{reg}->cluster_exists('lab', 'workload_wsa'), 'the record is there');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_wsa_destroyed'), 'and the note of the release is gone');
}

# ---- the compute host does not answer: registry only
{
    my ($f, $wl) = fleet();
    $f->{ce}{down} = 1;
    my $r = HPS::Workload::Release::release($wl, 'wt1', dry_run => 1);
    is($r->{vms}{'tch-1'}{action}, 'registry-only', 'the plan says registry only');
    $r = HPS::Workload::Release::release($wl, 'wt1');
    is($r->{registry_only}, 1, 'registry only');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_wt1'), 'the record is gone');
    ok($f->{reg}->cluster_get_json('lab', 'workload_wt1_destroyed')->{registry_only}, 'the note says registry only');
    like(join("\n", @{ $r->{notes} }), qr/not removed on the compute host/, 'the result says the libvirt definition was not removed');
}

# ---- autostart skips a guest that is a host VM of a bootstrap host
{
    my ($f, $wl) = fleet();
    $f->{ce}{state}{'sch-a'} = 'notdef';
    $f->{ce}{state}{'tch-1'} = 'notdef';
    for my $w (qw(wsa wt1)) { $wl->run('start', $w) }
    $f->{ce}{state}{'sch-a'} = 'notdef';
    $f->{ce}{state}{'tch-1'} = 'notdef';
    $f->{reg}->host_set('525400aabb01', 'TYPE', 'BSL,BASE');
    $f->{reg}->host_set('525400aabb01', 'HOSTNAME', 'lay-1');
    $f->{reg}->host_set('525400aabb01', 'host_vms', [ { name => 'sch-a', order => 1, registry_mac => '5254000000aa', nic_mac => $MACA, memory_mib => 1024, vcpus => 1, bridges => ['br-prov'], disks => [] } ]);
    DrainFixture::reset_calls($f);
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    my %by = map { $_->{vm} => $_ } @{ $r->{guests} };
    is($by{'sch-a'}{result}, 'skipped', 'the guest whose MAC is a host VM is skipped');
    like($by{'sch-a'}{reason}, qr/host VM sch-a of the bootstrap host lay-1/, 'with the reason');
    is($by{'tch-1'}{result}, 'started', 'another guest is started as before') or diag explain $by{'tch-1'};
    my @starts = map { $_->{args}[0] } grep { $_->{script} eq 'vm-start' } $f->{ce}->calls;
    is_deeply(\@starts, ['tch-1'], 'only the other guest is started');
    is(scalar(grep { /sch-a skipped: its MAC/ } @{ $f->{log} }), 1, 'one log line');
}

done_testing;
