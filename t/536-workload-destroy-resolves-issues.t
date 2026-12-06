#!/usr/bin/env perl
# destroy of a workload (with --forget or without) resolves the unresolved issues of its guests: the guest is gone,
# so no later tick can show it on its bridge, and nothing else would resolve them (20261206-001, guest-nic-off-bridge).
# Another guest's issue, another host's issue of the same guest name, and an issue of another kind stay.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;
use HPS::Issues;

$StorageFixture::NOW = 1_800_000_000;
my $f = StorageFixture::setup_workload(ce => { out => {
    'vm-status' => "NIC t0-app 0 tap0 br-mgmt 52:54:00:00:00:01 virtio\nVM x running\n", 'mirror-status' => "MIRROR x clean\n" } }, no_def => 1);
my $wl = $f->{wl}->();
my $is = HPS::Issues->new(registry => $f->{reg});

sub open_nic { my ($host, $guest) = @_; my ($r) = $is->open_issue(kind => 'guest-nic-off-bridge', fields => { host => $host, guest => $guest }, key_fields => [qw(host guest)], severity => 'warning', summary => "guest-nic-off-bridge guest=$guest host=$host", by => 'test'); return $r->{id} }
sub state_of { my ($id) = @_; return $is->get($id)->{state} }

for my $forget (1, 0) {
    StorageFixture::write_def($f, StorageFixture::base_def());
    $wl->run('create', 't0');
    $wl->run('start', 't0');
    my $app   = open_nic('sch-001', 't0-app');
    my $db    = open_nic('sch-001', 't0-db');
    my $other = open_nic('sch-001', 'unrelated');
    my $else  = open_nic('sch-002', 't0-app');
    my ($paused) = $is->open_issue(kind => 'guest-paused', fields => { host => 'sch-001', guest => 't0-db' }, key_fields => [qw(host guest)], severity => 'warning', summary => 'paused', by => 'test');
    my ($zfs) = $is->open_issue(kind => 'zfs-pool', fields => { host => 'sch-001', pool => 'lab' }, key_fields => [qw(host pool)], severity => 'warning', summary => 'pool', by => 'test');
    $wl->run('stop', 't0');
    my $out = $wl->run('destroy', 't0', ($forget ? (forget => 1) : ()));
    my $tag = $forget ? 'destroy --forget' : 'destroy';
    is(state_of($app), 'resolved', "$tag: the guest-nic-off-bridge issue of a destroyed guest is resolved");
    is(state_of($db), 'resolved', "$tag: so is that of the other guest of the workload");
    like($is->get($app)->{resolution}{result}, qr/guest t0-app of workload t0 was destroyed/, "$tag: the resolution says the guest was destroyed");
    is(state_of($paused->{id}), 'resolved', "$tag: and its guest-paused issue");
    is(state_of($other), 'open', "$tag: an issue of a guest that is not the workload's stays");
    is(state_of($else), 'open', "$tag: the same guest name on another host stays");
    is(state_of($zfs->{id}), 'open', "$tag: an issue of another kind stays");
    ok((grep { /resolved: guest t0-app of workload t0 was destroyed/ } @{ $out->{notes} }), "$tag: a note names it");
    for my $id ($other, $else, $zfs->{id}) { $is->resolve($id, 'test cleanup') }
}
done_testing;
