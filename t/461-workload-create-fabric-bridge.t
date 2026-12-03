#!/usr/bin/env perl
# create builds the fabric bridge of a VM's fabric NIC on its compute host, by the node script
# `hps-node net-apply` runs (net-bridge-ensure), also when `hps-onboard nets --attach` has
# already listed the network in the host key nets (that only writes the key; nested cluster nt1,
# 2 December 2026: vm-define refused "bridge 'br-fab' does not exist on this node").
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

my $MAC = $StorageFixture::MAC;

sub script_list { my ($f) = @_; return map { "$_->{script}" } $f->{ce}->calls }
sub fab_fixture {
    my (%o) = @_;
    my $f = StorageFixture::setup_workload();
    my $layout = StorageFixture::layout();
    $layout->{fab} = { kind => 'fabric', purpose => 'emulated-switch', bridge => 'br-fab' };
    $f->{reg}->cluster_set('lab', 'network_layout', $layout);
    my $d = StorageFixture::base_def();
    $d->{vms}[0]{nets} = [ 'mgmt', { net => 'fab', pvid => 30 } ];
    $d->{vms}[1]{nets} = $o{second_fabric} ? [ 'mgmt', { net => 'fab', pvid => 31 } ] : ['mgmt'];
    StorageFixture::write_def($f, $d);
    $f->{reg}->host_set($MAC, 'nets', $o{attached}) if $o{attached};
    return $f;
}

#--- the network is attached to the host key already: create still builds the bridge
{
    my $f = fab_fixture(attached => [ 'mgmt', 'fab' ]);
    my $wl = $f->{wl}->();
    my $plan = $wl->plan('create', 't0');
    my @ens = grep { $_->{script} eq 'net-bridge-ensure' } @$plan;
    is(scalar @ens, 1, 'the plan holds one net-bridge-ensure although fab is attached') or diag join ' ', map { $_->{script} } @$plan;
    my @order = map { $_->{script} } @$plan;
    my ($ie) = grep { $order[$_] eq 'net-bridge-ensure' } 0 .. $#order;
    my ($id) = grep { $order[$_] eq 'vm-define' } 0 .. $#order;
    cmp_ok($ie, '<', $id, 'and it comes before the vm-define of the VM that needs the bridge');
    my $r = $wl->run('create', 't0');
    ok($r->{ok}, 'create ok');
    is(scalar(grep { $_ eq 'net-bridge-ensure' } script_list($f)), 1, 'the node script ran once');
    is_deeply($f->{reg}->host_get_json($MAC, 'nets'), [ 'mgmt', 'fab' ], 'the nets key is as it was');
}

#--- not attached: the one step attaches and builds, as before
{
    my $f = fab_fixture(attached => ['mgmt']);
    my $wl = $f->{wl}->();
    my $r = $wl->run('create', 't0');
    ok($r->{ok}, 'create ok');
    is(scalar(grep { $_ eq 'net-bridge-ensure' } script_list($f)), 1, 'one net-bridge-ensure') or diag join ' ', script_list($f);
    is_deeply([ sort @{ $f->{reg}->host_get_json($MAC, 'nets') } ], [ 'fab', 'mgmt' ], 'the key lists fab');
}

#--- two VMs on the fabric on one host: built once
{
    my $f = fab_fixture(attached => [ 'mgmt', 'fab' ], second_fabric => 1);
    my $wl = $f->{wl}->();
    $wl->run('create', 't0');
    is(scalar(grep { $_ eq 'net-bridge-ensure' } script_list($f)), 1, 'one call for two VMs on one host') or diag join ' ', script_list($f);
}

#--- a resume after the bridge was built does not build it again; one that failed builds it again
{
    my $f = fab_fixture(attached => [ 'mgmt', 'fab' ]);
    my $wl = $f->{wl}->();
    $f->{ce}{rc}{'vm-define'} = 3;
    eval { $wl->run('create', 't0') };
    ok($@, 'vm-define refused');
    delete $f->{ce}{rc}{'vm-define'};
    $f->{ce}{calls} = [];
    $wl->run('create', 't0');
    is(scalar(grep { $_ eq 'net-bridge-ensure' } script_list($f)), 0, 'a retry does not run the built bridge step again');

    my $g = fab_fixture(attached => [ 'mgmt', 'fab' ]);
    $g->{ce}{rc}{'net-bridge-ensure'} = 1;
    my $w2 = $g->{wl}->();
    eval { $w2->run('create', 't0') };
    ok($@, 'net-bridge-ensure failed');
    delete $g->{ce}{rc}{'net-bridge-ensure'};
    $g->{ce}{calls} = [];
    $w2->run('create', 't0');
    is(scalar(grep { $_ eq 'net-bridge-ensure' } script_list($g)), 1, 'a failed bridge step is run again by the retry');
}

#--- no fabric net, nets already attached: no extra step (nothing changes for other workloads)
{
    my $f = StorageFixture::setup_workload();
    $f->{reg}->host_set($MAC, 'nets', [ 'mgmt', 'db' ]);
    my $plan = $f->{wl}->()->plan('create', 't0');
    is(scalar(grep { $_->{script} eq 'net-bridge-ensure' } @$plan), 0, 'no bridge step for plain nets already attached');
}

done_testing;
