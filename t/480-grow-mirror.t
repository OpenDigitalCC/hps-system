#!/usr/bin/env perl
# hps-workload grow-disk of a mirrored disk (docs/WORKLOADS.md "grow-disk"), in process on a simulated node runner that keeps the
# size of each volume, what the initiator sees, the md array's size and whether the array is whole: the plan of each disk shape and
# its order; the steps of a running and of a stopped machine; every refusal with nothing changed (and no node asked to change
# anything); a node on an older image; a failure at EACH call followed by a second run that completes, with the machine's record,
# the kept record and the tenant's count never claiming a size the array lacks; no shrink; the dry run.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use GrowFixture;
use HPS::Capacity;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
my ($W, $VM, $D) = ('web', 'web-vm', 'root');
my $MIRROR = 'web-vm-root';
my $CA = sub { my ($f) = @_; return MoveFixture::mac($f, 'ca') };
my ($S1, $S2) = ($StorageFixture::MAC, $StorageFixture::MAC2);
my @LEGDS = ('lab/enc/vm/web-web-vm-root');

sub grow { my ($wl, $size, %o) = @_; return $wl->run('grow-disk', $W, vm => $VM, disk => $D, size => $size, %o) }
sub refused { my ($label, $wl, $re, $size, %o) = @_; my $e = MoveFixture::err_of(sub { grow($wl, $size, %o) }); ok($e && MoveFixture::kind($e) eq 'refused', "$label: refused (exit 3)") or diag MoveFixture::msg($e); like(MoveFixture::msg($e), $re, "$label: says why"); return $e }
# the calls that change anything (everything but the read-only looks)
my %LOOK = map { $_ => 1 } qw(vm-status storage-pool-inspect iscsi-lun-size storage-zvol-list);
sub changers { my ($sim) = @_; return grep { !$LOOK{ $_->{script} } && !(($_->{script} =~ /^(mirror-grow|leg-rescan|vm-disk-resize)\z/) && grep { $_ eq '--probe' || $_ eq '--check' } @{ $_->{args} }) && !($_->{script} eq 'iscsi-lun-size') } $sim->calls }
sub state {
    my ($f, $wl, $sim) = @_;
    return $js->encode({ rec => MoveFixture::rec_of($f, $W), def => MoveFixture::def_of($wl, $W), kept => scalar($wl->kept_record($W)), z => $sim->{zsize}, arr => $sim->{arr}, res => $sim->{vmres}, disk => disk_of($wl) });
}
sub disk_of { my ($wl) = @_; return GrowFixture::disk_mib($wl, 'acme') }

#--- the plan: every step with its host, the looks first, the volumes, the LUNs, md, then the guest (running)
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    my $p = $wl->plan('grow-disk', $W, vm => $VM, disk => $D, size => '12G');
    my @s = map { $_->{script} } @$p;
    is_deeply(\@s, [ qw(vm-status mirror-grow leg-rescan vm-disk-resize iscsi-lun-size iscsi-lun-size storage-pool-inspect storage-pool-inspect
        storage-zvol-grow storage-zvol-grow iscsi-lun-size iscsi-lun-size leg-rescan leg-rescan mirror-grow vm-disk-resize) ],
        'running: the looks (compute host, script versions, LUNs, pools), both volumes grown, each LUN checked and rescanned, md grown, then the guest') or diag join ' ', @s;
    my @h = map { $_->{host} } @$p;
    is($h[0], $CA->($f), 'the machine is looked at on its compute host');
    is_deeply([ @h[ 8, 9 ] ], [ $S1, $S2 ], 'each volume is grown on the host that holds it');
    is_deeply([ @h[ 10, 11 ] ], [ $S1, $S2 ], 'each LUN is checked on its storage host');
    is_deeply([ @h[ 12, 13, 14, 15 ] ], [ ($CA->($f)) x 4 ], 'the rescans, md and the guest are on the compute host');
    is_deeply($p->[1]{args}, [ $MIRROR, '--leg', "iscsi:192.0.2.11:iqn.2026-11.hps.lab:sch-001:web-web-vm-root", '--leg', "iscsi:192.0.2.12:iqn.2026-11.hps.lab:sch-002:web-web-vm-root", '--size', '12G', '--check' ],
        'the first mirror-grow is the read-only --check with the size');
    is_deeply($p->[15]{args}, [ $VM, "/dev/md/$MIRROR" ], 'vm-disk-resize is given the md device the guest has');
    my $d = $js->encode(MoveFixture::rec_of($f, $W));
    my $r = $wl->plan('grow-disk', $W, vm => $VM, disk => $D, size => '12G');
    is($js->encode(MoveFixture::rec_of($f, $W)), $d, 'planning changes no record');
    is(scalar(() = $sim->calls), 0, 'planning calls no node');
}

#--- a running machine: both legs 10G to 12G
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    is(disk_of($wl), 2 * 10240, 'before: the tenant is counted 10G on each of the two legs');
    my $r = grow($wl, '12G');
    ok($r->{ok}, 'grow-disk of a running mirrored disk runs');
    is_deeply([ map { $sim->{zsize}{$_} } sort keys %{ $sim->{zsize} } ], [ 12288, 12288 ], 'both volumes are 12G');
    is($sim->arr_of($CA->($f), $MIRROR), 12288, 'the array is 12G');
    is_deeply($sim->{vmres}, [ "$VM /dev/md/$MIRROR" ], 'the guest disk was resized from the md device');
    is(GrowFixture::grown_to($f, $W, $VM, $D), '12G', 'the machine\'s record says 12G');
    is(disk_of($wl), 2 * 12288, 'and the tenant is counted 12G on each leg');
    is(MoveFixture::def_of($wl, $W)->{vms}[0]{disks}[0]{size}, '10G', 'the definition still says 10G (limits and the rest of it are untouched)');
    my @order = map { $_->{script} } changers($sim);
    is_deeply(\@order, [ qw(storage-zvol-grow storage-zvol-grow leg-rescan leg-rescan mirror-grow vm-disk-resize) ], 'the changing calls: volumes, rescans, md, guest');
    ok(!(grep { $_->{script} eq 'vm-define' } $sim->calls), 'the machine is not redefined (limits unchanged)');
    ok(!(grep { $_->{script} =~ /^mirror-(stop|assemble|create|detach-leg|rejoin)\z/ } $sim->calls), 'a running machine\'s mirror is not stopped, assembled or taken apart');
    like(join(' ', @{ $r->{notes} }), qr/resynced by md in the background.*no issue is opened/, 'the note says the resync opens no issue');
    # again: the same size is a no-op that finishes cleanly
    $sim->reset;
    ok(grow($wl, '12G')->{ok}, 'the same size again runs');
    is($sim->arr_of($CA->($f), $MIRROR), 12288, 'and changes nothing');
    # never smaller
    refused('a shrink', $wl, qr/is 12G: grow-disk never shrinks/, '11G');
    $sim->reset;
}

#--- a stopped machine: assembled, grown, stopped again; no vm-disk-resize
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W, stopped => 1);
    my $r = grow($wl, '12G');
    ok($r->{ok}, 'grow-disk of a stopped machine runs');
    my @order = map { $_->{script} } changers($sim);
    is_deeply(\@order, [ qw(mirror-assemble storage-zvol-grow storage-zvol-grow leg-rescan leg-rescan mirror-grow mirror-stop) ], 'assembled, volumes grown, rescanned, md grown, stopped again');
    is($sim->{mirror}{ $CA->($f) . " $MIRROR" }, undef, 'the array is not left assembled');
    is($sim->arr_of($CA->($f), $MIRROR), 12288, 'the array is 12G');
    is(scalar(@{ $sim->{vmres} }), 0, 'no vm-disk-resize: the guest sees the size at its next start');
    is(GrowFixture::grown_to($f, $W, $VM, $D), '12G', 'the record says 12G');
    is(disk_of($wl), 2 * 12288, 'the tenant is counted at it');
}

#--- every refusal: nothing changes, no node is asked to change anything
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    my $before = state($f, $wl, $sim);
    $sim->{degraded} = 1;
    refused('a degraded mirror', $wl, qr/mirror-grow on \S+: .*is degraded.*nothing was changed/, '12G');
    $sim->{degraded} = 0;
    $sim->{resync} = 1;
    refused('a mirror that is resyncing', $wl, qr/is resyncing.*nothing was changed/, '12G');
    $sim->{resync} = 0;
    is(scalar(changers($sim)), 0, 'neither called anything that changes');
    is(state($f, $wl, $sim), $before, 'neither changed a volume, the array, the record or the count');

    $sim->reset;
    $sim->{zsize}{"sch-001 $LEGDS[0]"} = 13312;    # one leg is bigger than asked
    refused('a leg already bigger than the size asked', $wl, qr/volume \Q$LEGDS[0]\E on \S+ is \d+ bytes, bigger than 12G: grow-disk never shrinks/, '12G');
    delete $sim->{zsize}{"sch-001 $LEGDS[0]"};
    is(scalar(changers($sim)), 0, 'nothing was changed');

    # a node on an older image
    for my $case ([ 'mirror-grow', $CA->($f), 'ca' ], [ 'leg-rescan', $CA->($f), 'ca' ], [ 'iscsi-lun-size', $S2, 'sch-002' ]) {
        my ($script, $mac, $host) = @$case;
        $sim->reset;
        $sim->{absent}{"$mac $script"} = 1;
        my $e = refused("host $host without $script", $wl, qr/host \Q$host\E does not have the node script \Q$script\E.*bundle-refresh \Q$host\E.*nothing was changed/, '12G');
        is(scalar(changers($sim)), 0, "$script absent: nothing was changed");
        delete $sim->{absent}{"$mac $script"};
    }
    $sim->reset;
    $sim->{old_resize} = 1;
    refused('a vm-disk-resize that has no --probe (an older image)', $wl, qr/vm-disk-resize in the form this release needs.*bundle-refresh ca/, '12G');
    $sim->{old_resize} = 0;
    is(state($f, $wl, $sim), $before, 'nothing changed');

    # a machine that is not where the record says
    $sim->reset;
    $sim->{domain}{ $CA->($f) . " $VM" } = 'shut off';
    refused('the record says running, the node says shut off', $wl, qr/VM 'web-vm' is shut off on ca, but the record says it runs/, '12G');
    $sim->{domain}{ $CA->($f) . " $VM" } = 'running';

    # bad requests
    $sim->reset;
    my $e = MoveFixture::err_of(sub { grow($wl, '12g') });
    is(MoveFixture::kind($e), 'usage', 'a bad size: usage');
    $e = MoveFixture::err_of(sub { $wl->run('grow-disk', $W, vm => $VM, disk => 'nope', size => '12G') });
    is(MoveFixture::kind($e), 'notfound', 'an unknown disk: not found');
    is(scalar(() = $sim->calls), 0, 'no node was called');
}

#--- the capacity: the tenant's allocation (every leg counted) and the pools, before anything changes
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    my $before = state($f, $wl, $sim);
    # 20 GiB in use; the grow is 2 GiB x 2 legs = 4 GiB more
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 23, workloads => 20);
    refused('the tenant allocation (23 GiB, 24 needed with both legs)', $wl, qr/tenant acme: disk would exceed the allocation: limit 23 GiB, in use 20 GiB, requested 4 GiB \(every leg counted\); 3 GiB remain/, '12G');
    is(scalar(() = $sim->calls), 0, 'no node was asked');
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_gib => 24, mem_mib => 20000, vcpus => 16, workloads => 20, disk_hosts => [ 'sch-001', 'sch-002' ]);
    ok(grow($wl, '12G')->{ok}, 'with 24 GiB it fits exactly');
    is(disk_of($wl), 24 * 1024, 'and the tenant is at the allocation');
    refused('and one more GiB on each leg', $wl, qr/in use 24 GiB, requested 2 GiB/, '13G');

    ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    $sim->{out}{'storage-pool-inspect'} = "lab\tsize\t11G\t0\t0\n";
    refused('a pool that cannot take it', $wl, qr/pool lab on \S+: the stored definitions commit 10240 MiB of its 11264 MiB, and the grow needs 2048 MiB more/, '12G');
    is(scalar(changers($sim)), 0, 'nothing changed');
    $sim->{out}{'storage-pool-inspect'} = "garbage\n";
    refused('a pool whose size cannot be read (fail closed)', $wl, qr/size of pool lab on \S+ could not be read/, '12G');
    is(scalar(changers($sim)), 0, 'nothing changed');
}

#--- a failure at EACH call, then a second run that completes; at every resting state no record claims what the array lacks
for my $mode (qw(running stopped)) {
    my ($f0, $wl0, $sim0) = GrowFixture::setup();
    GrowFixture::up($f0, $wl0, $W, stopped => $mode eq 'stopped');
    grow($wl0, '12G');
    my $total = scalar(() = $sim0->calls);
    my @script = map { "$_->{script}\@" . $f0->{names}{ $_->{mac} } } $sim0->calls;
    ok($total >= 14, "$mode: a clean run makes $total calls");
    for my $n (1 .. $total) {
        my ($f, $wl, $sim) = GrowFixture::setup();
        GrowFixture::up($f, $wl, $W, stopped => $mode eq 'stopped');
        $sim->{n} = 0;
        $sim->{failn} = $n;
        my $e = MoveFixture::err_of(sub { grow($wl, '12G') });
        my $label = "$mode, call $n ($script[$n - 1])";
        ok($e, "$label: the run stops");
        my $arr = $sim->arr_of($CA->($f), $MIRROR);
        my $claimed = GrowFixture::grown_to($f, $W, $VM, $D);
        ok(!defined $claimed || $arr >= 12288, "$label: the record claims no size the array lacks (array $arr MiB, record " . ($claimed // 'none') . ')') or diag $js->encode($sim->{arr});
        is(disk_of($wl), defined $claimed ? 2 * 12288 : 2 * 10240, "$label: the tenant count follows the record");
        ok($sim->{zsize}{"sch-001 $LEGDS[0]"} // 10240 >= 10240, "$label: no volume was shrunk");
        if ($mode eq 'running') {
            is($sim->{mirror}{ $CA->($f) . " $MIRROR" }, 'clean', "$label: the running machine's mirror is whole and still assembled");
        }
        else {    # a stopped machine's mirror is stopped again (unless the run stopped at the stop itself)
            is($sim->{mirror}{ $CA->($f) . " $MIRROR" }, $script[$n - 1] =~ /^mirror-stop/ ? 'clean' : undef, "$label: the mirror the run assembled is stopped again");
        }
        $sim->{failn} = 0;
        $sim->reset;
        my $r = MoveFixture::err_of(sub { grow($wl, '12G') });
        is($r, undef, "$label: a second run completes");
        is($sim->arr_of($CA->($f), $MIRROR), 12288, "$label: and the array is 12G");
        is(GrowFixture::grown_to($f, $W, $VM, $D), '12G', "$label: the record says 12G");
        is(disk_of($wl), 2 * 12288, "$label: the tenant is counted at 12G on both legs");
        is_deeply([ sort values %{ $sim->{zsize} } ], [ 12288, 12288 ], "$label: both volumes are 12G");
    }
}

#--- the dry run
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, $W);
    my $r = $wl->run('grow-disk', $W, vm => $VM, disk => $D, size => '12G', dry_run => 1);
    is(scalar(() = $sim->calls), 0, 'a dry run calls no node');
    is(GrowFixture::grown_to($f, $W, $VM, $D), undef, 'and records nothing');
}

done_testing;
