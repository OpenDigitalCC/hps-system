#!/usr/bin/env perl
# grow-disk of a mirrored disk, the other disk shapes (t/480-grow-mirror.t has the two remote legs of a tenant's disk): one local and one
# remote leg (an operator's disk), a remote leg HPS did not make (found through the host's export list, or refused when it is not
# there), a second disk of a machine and the first (image) disk, a kept disk (the kept record: growing_to while a grow is part way,
# grown_to once the array has the size, and what create accepts from the node in between), the machine's states, and that limits and
# the definition are left alone. Capacity: grown_overlay and guard_grow.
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
my ($S1, $S2) = ($StorageFixture::MAC, $StorageFixture::MAC2);
sub err_of { MoveFixture::err_of(@_) }
sub msg { MoveFixture::msg(@_) }
sub kind { MoveFixture::kind(@_) }
sub changers { my ($sim) = @_; return grep { $_->{script} =~ /^(storage-zvol-grow|mirror-assemble|mirror-stop)\z/ || ($_->{script} =~ /^(mirror-grow|leg-rescan|vm-disk-resize)\z/ && !grep { /^--(probe|check)\z/ } @{ $_->{args} }) } $sim->calls }

#--- one local leg and one remote leg of an operator's disk: the local volume grows on the compute host, the remote on its host
sub op_def {
    my (%o) = @_;
    my $d = TenantFixture::odef('op1', undef);
    $d->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' }, { host => $o{host} // 'sch-002', iqn => 'iqn.2026-01.lab:sch-002:op1-op1-vm-root', portal => '192.0.2.12' } ];
    $d->{vms}[0]{disks}[0]{iops_max} = 500;
    $d->{vms}[0]{disks}[0]{mbps_max} = 80;
    $d->{vms}[0]{disks}[0]{size} = '10G';
    return $d;
}
sub op_up {
    my ($f, $wl, $sim, %o) = @_;
    my $d = op_def(%o);
    $wl->define('op1', $js->encode($d));
    $f->{reg}->host_set($S2, 'storage_exports', [ { zvol => 'lab/enc/vm/op1-op1-vm-root', iqn => 'iqn.2026-01.lab:sch-002:op1-op1-vm-root', initiator => MoveFixture::init_of($f, 'sch-001') // 'iqn.x:init', portal => '192.0.2.12' } ]) unless $o{no_export};
    $sim->{known}{'sch-001 lab/enc/vm/op1-op1-vm-root'} = 10240;
    $wl->run('create', 'op1');
    $wl->run('start', 'op1');
    $wl->run('stop', 'op1') if $o{stopped};
    $sim->reset;
    return;
}
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    op_up($f, $wl, $sim);
    my $plan = $wl->plan('grow-disk', 'op1', vm => 'op1-vm', disk => 'root', size => '12G');
    my @grow = grep { $_->{script} eq 'storage-zvol-grow' } @$plan;
    is_deeply([ map { $_->{host} } @grow ], [ $S1, $S2 ], 'mixed legs: the local volume is grown on the compute host, the remote one on its own host');
    is_deeply([ map { $_->{script} } grep { ($_->{script} eq 'iscsi-lun-size' || $_->{script} eq 'leg-rescan') && grep { $_ eq '--size' } @{ $_->{args} } } @$plan ],
        [ qw(iscsi-lun-size leg-rescan) ], 'the LUN of the remote leg only is checked and rescanned (the local leg has none)');
    my $before = $js->encode(MoveFixture::def_of($wl, 'op1'));
    my $r = $wl->run('grow-disk', 'op1', vm => 'op1-vm', disk => 'root', size => '12G');
    ok($r->{ok}, 'mixed legs: grow-disk runs');
    is_deeply([ sort { $a cmp $b } map { "$_=$sim->{zsize}{$_}" } keys %{ $sim->{zsize} } ], [ 'sch-001 lab/enc/vm/op1-op1-vm-root=12288', 'sch-002 lab/enc/vm/op1-op1-vm-root=12288' ], 'both volumes are 12G');
    is($sim->arr_of($S1, 'op1-vm-root'), 12288, 'and the array');
    is(MoveFixture::rec_of($f, 'op1')->{vms}{'op1-vm'}{disks}{root}{grown_to}, '12G', 'the record says 12G');
    is($js->encode(MoveFixture::def_of($wl, 'op1')), $before, 'the definition is untouched: iops_max, mbps_max and the size as they were');
    is(MoveFixture::def_of($wl, 'op1')->{vms}[0]{disks}[0]{iops_max}, 500, 'iops_max is still 500');
    ok(!(grep { $_->{script} eq 'vm-define' } $sim->calls), 'no vm-define: the limits are not touched');
    like(join(' ', @{ $r->{notes} }), qr/definition still says 10G/, 'the notes say the definition keeps its size');
}
#--- a remote leg HPS did not make: not in the host's export list (and a host that is not in the registry)
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    op_up($f, $wl, $sim, no_export => 1);
    my $e = err_of(sub { $wl->run('grow-disk', 'op1', vm => 'op1-vm', disk => 'root', size => '12G') });
    is(kind($e), 'refused', 'a remote leg whose volume is in no export list is refused');
    like(msg($e), qr/is not a volume HPS made or can find.*nothing was changed/, 'and says why');
    is(scalar(changers($sim)), 0, 'nothing was changed');
}
#--- the machine's states
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web');
    $wl->run('suspend', 'web');
    $sim->reset;
    my $e = err_of(sub { $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'root', size => '12G') });
    is(kind($e), 'refused', 'a suspended machine is refused');
    like(msg($e), qr/is suspended.*resume it first/, 'with the reason');
    is(scalar(() = $sim->calls), 0, 'no node was called');
    ($f, $wl, $sim) = GrowFixture::setup();
    my $d = MoveFixture::tdefine($wl, 'web');
    $e = err_of(sub { $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'root', size => '12G') });
    is(kind($e), 'notfound', 'a workload not created has no record: not found');
}
#--- a second disk, and the first (image) disk: each grows alone
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G');
    ok($wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G')->{ok}, 'the second disk grows');
    is_deeply($sim->{vmres}, ["web-vm /dev/md/web-vm-data"], 'its own md device is resized');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{disks}{data}{grown_to}, '8G', 'and its record says 8G');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{disks}{root}{grown_to}, undef, 'the first disk is not touched');
    is(GrowFixture::disk_mib($wl, 'acme'), 2 * (10240 + 8192), 'the tenant is counted 10G + 8G on each leg');
    $sim->reset;
    ok($wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'root', size => '11G')->{ok}, 'the first (image) disk grows');
    is_deeply($sim->{vmres}, ["web-vm /dev/md/web-vm-data", "web-vm /dev/md/web-vm-root"], 'its own md device is resized');
    is(GrowFixture::disk_mib($wl, 'acme'), 2 * (11264 + 8192), 'and the count has both');
}
#--- a kept disk: growing_to while part way, grown_to after the array has the size
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1);
    my $kept = sub { my @k = $wl->kept_disks('web'); return $k[0] };
    ok($kept->(), 'the kept disk is in the kept record') or diag $js->encode($wl->kept_record('web'));
    is($kept->()->{grown_to}, undef, 'no grown_to yet');
    # the run stops after the first volume has grown (call: first storage-zvol-grow)
    my $first;
    my $n = 0;
    $sim->{hook} = sub { my ($s, %c) = @_; $first //= $n if $c{script} eq 'storage-zvol-grow'; $n++ };
    my $dry = $wl->plan('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G');
    my $zi = (grep { $dry->[$_]{script} eq 'storage-zvol-grow' } 0 .. $#$dry)[1];
    $sim->{hook} = undef;
    $sim->{n} = 0;
    $sim->{failn} = $zi + 1;    # the second volume's grow fails
    ok(err_of(sub { $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G') }), 'a grow that fails at the second volume');
    $sim->{failn} = 0;
    is($kept->()->{growing_to}, '8G', 'the kept record says it was growing to 8G');
    is($kept->()->{grown_to}, undef, 'and not that it has grown');
    is($sim->arr_of(MoveFixture::mac($f, 'ca'), 'web-vm-data'), 5120, 'the array is as it was');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{disks}{data}{grown_to}, undef, 'the machine\'s record claims nothing');
    $sim->reset;
    ok($wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G')->{ok}, 'run again: completes');
    is($kept->()->{grown_to}, '8G', 'the kept record says grown_to 8G');
    is($kept->()->{growing_to}, undef, 'and growing_to is gone');
    is($sim->arr_of(MoveFixture::mac($f, 'ca'), 'web-vm-data'), 8192, 'the array is 8G');
}
#--- a kept disk grown, the machine destroyed, the disk attached again: create accepts the volumes at the grown size, and, when the grow
#--- stopped between its legs, at either size (one volume grown, one not)
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1);
    ok($wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G')->{ok}, 'a kept disk grows');
    $wl->run('stop', 'web');
    $wl->run('destroy', 'web');
    $sim->reset;
    my $r = err_of(sub { $wl->run('create', 'web') });
    is($r, undef, 'create attaches the grown volumes with the definition still saying 5G') or diag msg($r);
    is($wl->kept_disks('web') ? ($wl->kept_disks('web'))[0]{grown_to} : 'none', '8G', 'and the kept record still says 8G');
}
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1);
    my $dry = $wl->plan('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G');
    my $zi = (grep { $dry->[$_]{script} eq 'storage-zvol-grow' } 0 .. $#$dry)[1];
    $sim->{n} = 0;
    $sim->{failn} = $zi + 1;
    ok(err_of(sub { $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G') }), 'a grow of a kept disk that stops between its legs');
    $sim->{failn} = 0;
    is_deeply([ sort { $a <=> $b } map { $sim->{zsize}{$_} } grep { /web-vm-data/ } keys %{ $sim->{zsize} } ], [ 8192 ], 'one volume is 8G, the other still 5G');
    $wl->run('stop', 'web');
    $wl->run('destroy', 'web');
    $sim->reset;
    my $r = err_of(sub { $wl->run('create', 'web') });
    is($r, undef, 'create attaches the kept disk with one volume at either size (growing_to)') or diag msg($r);
    $sim->reset;
    $wl->run('start', 'web');
    $sim->reset;
    ok($wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G')->{ok}, 'and a second grow-disk completes it');
    is($sim->arr_of(MoveFixture::mac($f, 'ca'), 'web-vm-data'), 8192, 'the array is 8G');
    is(($wl->kept_disks('web'))[0]{grown_to}, '8G', 'the kept record says grown_to');
}
# a kept disk of the record that was NOT grown to the size on the node is still refused at create
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1);
    $wl->run('stop', 'web');
    $wl->run('destroy', 'web');
    $sim->{zsize}{'sch-001 lab/enc/vm/web-web-vm-data'} = 7168;
    $sim->reset;
    my $e = err_of(sub { $wl->run('create', 'web') });
    like(msg($e), qr/the volume lab\/enc\/vm\/web-web-vm-data is 7168M|is 7\.?\d*G.*the record says 5G|record says 5G/, 'a volume at a size the record never had is refused') or diag msg($e);
}

#--- a workload part way through a migration, or a move, is refused (the record's marks), with no node called
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web');
    for my $mark (qw(migrate_pending move_pending)) {
        my $r = MoveFixture::rec_of($f, 'web');
        $r->{$mark} = { from => 'ca', to => 'cb', phase => 'saved' };
        $f->{reg}->cluster_set('lab', 'workload_web', $r);
        my $e = err_of(sub { $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'root', size => '12G') });
        is(kind($e), 'refused', "$mark: grow-disk is refused");
        like(msg($e), qr/part way through a (migration|move)/, "$mark: and says why");
        delete $r->{$mark};
        $f->{reg}->cluster_set('lab', 'workload_web', $r);
    }
    is(scalar(() = $sim->calls), 0, 'no node was called');
}

#--- capacity: grown_overlay and guard_grow
{
    my ($f, $wl, $sim) = GrowFixture::setup();
    GrowFixture::up($f, $wl, 'web', data => '5G', keep => 1);
    is_deeply(HPS::Capacity::grown_overlay($wl, 'web'), {}, 'a workload that has not grown anything has no overlay');
    $wl->run('grow-disk', 'web', vm => 'web-vm', disk => 'data', size => '8G');
    is_deeply(HPS::Capacity::grown_overlay($wl, 'web'), { 'web-vm/data' => 8192 }, 'the overlay is the grown size in MiB');
    my @n = HPS::Capacity::guard_grow($wl, 'web', undef, 1024);
    is(scalar(@n), 0, 'no tenant: nothing to hold');
    @n = HPS::Capacity::guard_grow($wl, 'web', 'nobody', 1024);
    like($n[0], qr/tenant nobody has no allocation/, 'a tenant with no allocation: a note, no refusal');
    my $e = err_of(sub { HPS::Capacity::guard_grow($wl, 'web', 'acme', 600 * 1024) });
    like(msg($e), qr/disk would exceed the allocation.*\(every leg counted\)/, 'a grow over the allocation is refused');
    # destroy: the kept disk keeps its grown size in the count of the workload's definition? the record of what is kept still carries it
    $wl->run('destroy', 'web');
    is($wl->kept_disks('web') ? ($wl->kept_disks('web'))[0]{grown_to} : undef, '8G', 'the kept record still says 8G after destroy');
}

done_testing;
