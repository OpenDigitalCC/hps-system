#!/usr/bin/env perl
# hps-workload destroy --forget also forgets the registry host a network-booted VM onboarded as, keyed
# by one of the VM's own MACs (record vms.<vm>.macs), by the code path of hps-onboard forget. Without
# --forget nothing changes; a MAC with no host record is no error; a host that is not one of the VM's
# own MACs is left alone.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;

$ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
delete $ENV{HPS_ONBOARD_FORGET_CMD};

my $MAC = $StorageFixture::MAC;
my $GMAC = '525400123456';    # the guest's own MAC, as vm-define reports it 52:54:00:12:34:56
my $layout = {
    %{ StorageFixture::layout() },
    prov => { cidr => '10.100.1.0/24', vlan => undef, bridge => 'br-prov', purpose => 'provisioning', uplink => 'boot' },
};

sub net_def {
    return { name => 'n0', project => 'lab',
        vms => [ { name => 'n0-node', memory_mib => 4096, vcpus => 2, boot => 'network', nets => ['prov'], compute_host => 'sch-001' } ] };
}

# A created workload n0 whose VM reported the MACs, a destroy-ready fixture.
sub fixture {
    my (%o) = @_;
    my $f = StorageFixture::setup_workload(no_def => 1,
        ce => { out => { 'vm-define' => join('', map { "VM n0-node defined mac=$_\n" } @{ $o{macs} // ['52:54:00:12:34:56'] }) } });
    $f->{reg}->cluster_set('lab', 'network_layout', $layout);
    $f->{reg}->cluster_set('lab', 'network_dns_domain', 'lab.hps');
    StorageFixture::write_def($f, net_def());
    $f->{wl}->(%{ $o{wl} // {} })->run('create', 'n0');
    return $f;
}

sub guest_host { my ($f, $mac, $name) = @_; $f->{reg}->host_set($mac, 'STATE', 'NETWORK_BOOT'); $f->{reg}->host_set($mac, 'HOSTNAME', $name) if $name; return }

# --- destroy --forget forgets the guest's host record, and says so in one line
{
    my $f = fixture();
    guest_host($f, $GMAC, 'n0-node');
    my $r = $f->{wl}->()->run('destroy', 'n0', forget => 1);
    ok($r->{ok}, 'destroy --forget ok');
    ok(!$f->{reg}->host_exists($GMAC), 'the host record keyed by the VM MAC is gone');
    ok($f->{reg}->host_exists($MAC), 'the compute host is untouched');
    my @l = grep { /registry host/ } @{ $r->{notes} };
    is(scalar @l, 1, 'one output line per host forgotten');
    is($l[0], "forgot registry host $GMAC (n0-node), the host record of VM n0-node", 'the line names the host and the VM');
    is_deeply($r->{forgotten_hosts}, [$GMAC], 'the result lists the host');
    unlike($l[0], qr/failed|refused|denied|error|secret|key|passw|token/i, 'no word the log viewer reads as severity or hides');
    ok(!-e $f->{wl}->()->definition_path('n0'), 'the definition is gone too');
}

# --- the same code path as hps-onboard forget: a host it would refuse stays, and the destroy is still done
{
    my $f = fixture();
    guest_host($f, $GMAC, 'n0-node');
    $f->{reg}->host_set($GMAC, 'storage_pool', 'tank');    # hps-onboard forget refuses a host with a pool, without --force
    my $r = $f->{wl}->()->run('destroy', 'n0', forget => 1);
    ok($r->{ok}, 'destroy ok although the host cannot be forgotten');
    ok($f->{reg}->host_exists($GMAC), 'a host that hps-onboard forget refuses is kept');
    my ($l) = grep { /registry host/ } @{ $r->{notes} };
    like($l, qr/^registry host $GMAC of VM n0-node was not forgotten: .*a pool is recorded.*hps-onboard forget $GMAC/, 'a note says why and what to do');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_n0'), 'the workload record is removed');
}

# --- an injected forget is given the MAC
{
    my @got;
    my $f = fixture();
    guest_host($f, $GMAC);
    $f->{wl}->(forget_host => sub { push @got, $_[0]; return { mac => $_[0], hostname => undef } })->run('destroy', 'n0', forget => 1);
    is_deeply(\@got, [$GMAC], 'the forget code ref is given the MAC');
}

# --- without --forget nothing changes
{
    my $f = fixture();
    guest_host($f, $GMAC, 'n0-node');
    my $r = $f->{wl}->()->run('destroy', 'n0');
    ok($r->{ok}, 'destroy ok');
    ok($f->{reg}->host_exists($GMAC), 'without --forget the host record stays');
    ok(!(grep { /registry host/ } @{ $r->{notes} }), 'and no line about hosts');
    ok(!exists $r->{forgotten_hosts}, 'no forgotten_hosts');
}

# --- a MAC with no host record is not an error
{
    my $f = fixture();
    my $r = $f->{wl}->()->run('destroy', 'n0', forget => 1);
    ok($r->{ok}, 'no host record for the MAC: destroy ok');
    ok(!(grep { /registry host/ } @{ $r->{notes} }), '... and no line');
}

# --- a host that is not one of the VM's own MACs is left alone
{
    my $f = fixture();
    my $other = '525400999999';
    guest_host($f, $other, 'bystander');
    $f->{reg}->host_set($other, 'macs', [ '52:54:00:aa:bb:cc' ]);
    my $r = $f->{wl}->()->run('destroy', 'n0', forget => 1);
    ok($r->{ok}, 'destroy ok');
    ok($f->{reg}->host_exists($other), 'a host whose key is not a MAC of the VM stays');
    # a host that holds the VM's MAC only as an alias is not the VM's host record
    my $f2 = fixture();
    guest_host($f2, $other, 'aliaser');
    $f2->{reg}->host_set($other, 'macs', [ '52:54:00:12:34:56' ]);
    $r = $f2->{wl}->()->run('destroy', 'n0', forget => 1);
    ok($f2->{reg}->host_exists($other), 'a host that lists the VM MAC only as an alias is not forgotten');
    ok(!(grep { /registry host/ } @{ $r->{notes} }), '... and no line');
}

# --- several NICs: each MAC is looked at, each host forgotten once
{
    my $f = fixture(macs => ['52:54:00:12:34:56', '52:54:00:12:34:57']);
    guest_host($f, '525400123456', 'n0-node');
    guest_host($f, '525400123457', 'n0-node-b');
    my $r = $f->{wl}->()->run('destroy', 'n0', forget => 1);
    is(scalar(grep { /^forgot registry host/ } @{ $r->{notes} }), 2, 'two hosts, two lines');
    ok(!$f->{reg}->host_exists('525400123456') && !$f->{reg}->host_exists('525400123457'), 'both forgotten');
}

# --- a dry run changes nothing
{
    my $f = fixture();
    guest_host($f, $GMAC, 'n0-node');
    $f->{wl}->()->run('destroy', 'n0', forget => 1, dry_run => 1);
    ok($f->{reg}->host_exists($GMAC), 'dry run: the host record stays');
}

done_testing;
