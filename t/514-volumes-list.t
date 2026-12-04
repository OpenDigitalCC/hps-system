#!/usr/bin/env perl
# hps-workload volumes and hps-tenant <t> volumes (HPS::Workload::Volumes, docs/WORKLOADS.md "Volumes"): every volume with its owner (machine and
# disk, "kept, no machine", or unowned), size, copies, the host of each leg and the state of each leg; read-only (only storage-zvol-list is called);
# a leg whose host does not answer is "unreachable", never guessed; an unowned volume is shown and nothing is sent to touch it; the tenant sees its
# own volumes only and no host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use GrowFixture;
use HPS::Workload::Volumes;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub vols { my ($wl, %a) = @_; return HPS::Workload::Volumes::list($wl, %a) }
sub by_owner { my ($r, $t) = @_; my ($v) = grep { $_->{owner_text} eq $t } @{ $r->{volumes} }; return $v }

my ($f, $wl, $sim) = GrowFixture::setup();
GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1, stopped => 1);

#--- a machine's volumes
{
    my $r = vols($wl);
    my @own = map { $_->{owner_text} } @{ $r->{volumes} };
    is_deeply(\@own, [ 'web/web-vm/data (kept)', 'web/web-vm/root' ], 'two volumes, each named by workload, machine and disk');
    my $root = by_owner($r, 'web/web-vm/root');
    is($root->{copies}, 2, 'a mirrored disk has two copies');
    is($root->{size}, '10G', 'the size');
    is($root->{owner}{state}, 'machine', 'the owner is the machine');
    is_deeply([ map { $_->{host} } @{ $root->{legs} } ], [ 'sch-001', 'sch-002' ], 'the host of each leg');
    is_deeply([ map { $_->{state} } @{ $root->{legs} } ], [ 'present', 'present' ], 'each leg is on its host');
    is_deeply([ map { $_->{exported} ? 1 : 0 } @{ $root->{legs} } ], [ 1, 1 ], 'and exported');
    is($root->{health}, 'ok', 'health ok');
    is(by_owner($r, 'web/web-vm/data (kept)')->{size}, '5G', 'the kept disk has its own size');
    is($root->{tenant}, 'acme', 'the tenant');
    like(HPS::Workload::Volumes::render($r, tenant_col => 1), qr/^web\/web-vm\/root\s+10G\s+2\s+ok\s+sch-001: present, exported; sch-002: present, exported\s+acme$/m, 'the text view');
}

#--- only storage-zvol-list is asked, and not at all with no probe
{
    $sim->reset;
    vols($wl);
    my %s = map { $_->{script} => 1 } $sim->calls;
    is_deeply([ sort keys %s ], ['storage-zvol-list'], 'the read verb calls only the read-only listing');
    $sim->reset;
    my $r = vols($wl, probe => 0);
    is(scalar(@{[ $sim->calls ]}), 0, '--no-probe asks no node');
    is_deeply([ map { $_->{state} } @{ by_owner($r, 'web/web-vm/root')->{legs} } ], [ 'not-probed', 'not-probed' ], 'and says the legs were not probed');
    is(by_owner($r, 'web/web-vm/root')->{health}, 'unknown', 'health unknown');
}

#--- a leg that is gone, a host that does not answer
{
    my $gone = delete $sim->{known}{'sch-002 lab/enc/vm/web-web-vm-root'};
    my $r = vols($wl);
    my $root = by_owner($r, 'web/web-vm/root');
    is_deeply([ map { $_->{state} } @{ $root->{legs} } ], [ 'present', 'missing' ], 'a volume the host does not have is missing');
    is($root->{health}, 'degraded', 'one copy left: degraded');
    $sim->{known}{'sch-002 lab/enc/vm/web-web-vm-root'} = $gone;
    $sim->{down}{ MoveFixture::mac($f, 'sch-002') } = 1;
    $r = vols($wl);
    $root = by_owner($r, 'web/web-vm/root');
    is_deeply([ map { $_->{state} } @{ $root->{legs} } ], [ 'present', 'unreachable' ], 'a host that does not answer is unreachable, not guessed');
    is($root->{health}, 'unknown', 'health unknown');
    delete $sim->{down}{ MoveFixture::mac($f, 'sch-002') };
}

#--- unowned: shown, never touched
{
    $sim->{known}{'sch-001 lab/enc/vm/stray-thing'} = 2048;
    $sim->reset;
    my $r = vols($wl);
    my $u = by_owner($r, 'unowned');
    ok($u, 'a volume on a storage host that no record names is shown as unowned');
    is($u->{legs}[0]{dataset}, 'lab/enc/vm/stray-thing', 'with its dataset');
    is($u->{legs}[0]{host}, 'sch-001', 'and its host');
    is($u->{owner}{state}, 'unowned', 'unowned');
    is_deeply([ map { $_->{script} } grep { $_->{script} ne 'storage-zvol-list' } $sim->calls ], [], 'nothing was sent that could change it');
    my $t = vols($wl, tenant => 'acme');
    ok(!(grep { $_->{owner}{state} eq 'unowned' } @{ $t->{volumes} }), 'a tenant filter never shows an unowned volume');
    delete $sim->{known}{'sch-001 lab/enc/vm/stray-thing'};
}

#--- the machine destroyed: the kept disk stays, as "kept, no machine"
{
    $wl->run('destroy', 'web');
    delete $sim->{known}{"$_ lab/enc/vm/web-web-vm-root"} for qw(sch-001 sch-002);
    my $r = vols($wl);
    is_deeply([ map { $_->{owner_text} } @{ $r->{volumes} } ], ['kept, no machine: web/web-vm/data'], 'only the kept disk remains, owned by no machine');
    my $k = $r->{volumes}[0];
    is($k->{owner}{state}, 'kept', 'state kept');
    is($k->{copies}, 2, 'its two copies');
    is_deeply([ map { $_->{state} } @{ $k->{legs} } ], [ 'present', 'present' ], 'both present');
    is($k->{tenant}, 'acme', 'its tenant from the record of what is kept');
}

#--- the tenant's view: its own volumes, no host, no dataset
{
    my $t = HPS::Workload::Volumes::for_tenant(vols($wl, tenant => 'acme'));
    is(scalar @{ $t->{volumes} }, 1, 'the tenant sees its own volume');
    is_deeply([ sort keys %{ $t->{volumes}[0]{legs}[0] } ], [qw(exported state)], 'a leg shows its state only: no host, no dataset');
    unlike(HPS::Workload::Volumes::render($t), qr/sch-00|lab\/enc/, 'and the text names no host');
    is(scalar @{ vols($wl, tenant => 'nobody')->{volumes} }, 0, 'another tenant sees none of them');
}

done_testing;
