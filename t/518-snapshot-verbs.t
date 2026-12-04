#!/usr/bin/env perl
# What the other verbs do with snapshots (docs/WORKLOADS.md "Snapshots and the other verbs"): grow-disk (they stay, put-back to them is refused), rename
# (the record follows the new name, the datasets keep theirs), move and migrate (untouched), destroy (a disk that goes: refused naming them unless
# --with-snapshots; a kept disk: they stay), drop-disk, forget and destroy --forget. None destroys a snapshot silently.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use SnapFixture;
use HPS::Workload::Snapshot;
use HPS::Workload::Rename;
use HPS::Workload::Move;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub err_of { MoveFixture::err_of(@_) }
sub msg { MoveFixture::msg(@_) }
sub kind { MoveFixture::kind(@_) }
sub S { return 'HPS::Workload::Snapshot' }
my $js = JSON::PP->new->canonical;
my $VM = 'web-vm';
sub snap { my ($wl, $n, $disk, $vm) = @_; return S->can('take')->($wl, 'web', $vm // $VM, $disk // 'root', $n) }
sub fresh {
    my (%o) = @_;
    my ($f, $wl, $sim) = SnapFixture::setup();
    GrowFixture::up($f, $wl, 'web', stopped => 1, %o);
    return ($f, $wl, $sim);
}
sub snap_calls { my ($sim) = @_; return grep { $_->{script} eq 'storage-zvol-snapshot' && $_->{args}[0] ne 'list' || $_->{script} eq 'storage-zvol-rollback' } $sim->calls }
sub order { my ($sim) = @_; return map { $_->{script} eq 'storage-zvol-snapshot' ? 'snap-' . $_->{args}[0] : $_->{script} } grep { $_->{script} =~ /^storage-zvol-(snapshot|destroy)\z/ } $sim->calls }

#--- grow-disk: allowed; the snapshots stay; the plan says what happens to put-back
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    $sim->reset;
    $wl->plan('grow-disk', 'web', vm => $VM, disk => 'root', size => '12G');
    my $r = $wl->run('grow-disk', 'web', vm => $VM, disk => 'root', size => '12G', dry_run => 1);
    ok($r, 'grow-disk dry run with a snapshot');
    $r = $wl->run('grow-disk', 'web', vm => $VM, disk => 'root', size => '12G');
    like(join(' ', @{ $r->{notes} }), qr/snapshot of this disk \(one\) stay.*put-back to it is refused/, 'grow-disk: the notes say the snapshot stays and put-back is refused');
    is(scalar(snap_calls($sim)), 0, 'grow-disk: no snapshot was touched');
    is_deeply([ $sim->names_of('sch-001', SnapFixture::ds('web')) ], ['one'], 'grow-disk: the snapshot is still on the node');
    is(scalar(@{ SnapFixture::snaprec($f, 'web')->{snapshots} }), 1, 'grow-disk: and in the record');
    my $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/12G now and was 10G/, 'grow-disk: put-back to a snapshot of the smaller size is refused');
    is(S->can('take')->($wl, 'web', $VM, 'root', 'two')->{state}, 'complete', 'a snapshot taken after the grow is at the new size');
    is(SnapFixture::snaprec($f, 'web')->{snapshots}[1]{size_mib}, 12288, '... and records it');
    ok(S->can('putback')->($wl, 'web', $VM, 'root', 'two'), '... and put-back to it works');
}

#--- rename: the record follows, the datasets keep their names, no node is touched
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    $sim->written('sch-001', SnapFixture::ds('web'), 'one', 4096);
    S->can('list')->($wl, 'web');
    $sim->reset;
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    ok(!SnapFixture::snaprec($f, 'web'), 'rename: the old key is gone');
    my $n = SnapFixture::snaprec($f, 'shop');
    is($n->{workload}, 'shop', 'rename: the new record names the new workload');
    is($n->{snapshots}[0]{vm}, 'shop-vm', '... and the renamed machine');
    is($n->{snapshots}[0]{legs}[0]{dataset}, SnapFixture::ds('web'), '... the datasets keep the names they were made with');
    is($n->{tenant}, 'acme', '... the tenant');
    is(scalar(snap_calls($sim)), 0, 'rename: no snapshot was touched');
    my $r = S->can('list')->($wl, 'shop');
    is_deeply([ map { "$_->{vm}/$_->{disk}\@$_->{name}" } @{ $r->{snapshots} } ], ['shop-vm/root@one'], 'rename: snapshots of the new name lists it');
    is_deeply([ map { $_->{present} } @{ $r->{snapshots}[0]{legs} } ], [ 1, 1 ], '... found on both legs under the old dataset names');
    is($r->{snapshots}[0]{held_mib}, 1, '... with what it holds');
    ok(S->can('putback')->($wl, 'shop', 'shop-vm', 'root', 'one'), 'rename: put-back works under the new name');
}

#--- rename is refused while a put-back is part way; a new name that has snapshots is taken
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    $sim->{fail_when} = sub { my ($h, $s) = @_; return $h eq 'sch-002' && $s eq 'storage-zvol-rollback' ? 1 : 0 };
    err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    my $e = err_of(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    is(kind($e), 'refused', 'rename: refused while a put-back is part way');
    ok(SnapFixture::snaprec($f, 'web'), '... the record is unchanged');
    $f->{reg}->cluster_set('lab', 'workloadsnap_zzz', { workload => 'zzz', snapshots => [] });
    $sim->{fail_when} = undef;
    $wl->_rec_update('web', sub { delete $_[0]{putback_pending} });
    $e = err_of(sub { HPS::Workload::Rename::rename($wl, 'web', 'zzz') });
    like(msg($e), qr/not available.*snapshots/, 'rename: a name that has snapshots is not available');
}

#--- move: nothing about the snapshots changes
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    my $before = $js->encode(SnapFixture::snaprec($f, 'web'));
    $sim->reset;
    my $r = eval { HPS::Workload::Move::move($wl, 'web', to => 'cb') };
    ok($r, 'move: a machine with a snapshot moves') or diag $@;
    is($js->encode(SnapFixture::snaprec($f, 'web')), $before, 'move: the snapshot record is as it was');
    is(scalar(snap_calls($sim)), 0, 'move: no snapshot was touched');
    is_deeply([ $sim->names_of('sch-002', SnapFixture::ds('web')) ], ['one'], 'move: the snapshot is still on the storage host');
}

#--- destroy of a disk that goes: refused naming the snapshots; with the flag they go first
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    snap($wl, 'two');
    $sim->reset;
    my $e = err_of(sub { $wl->run('destroy', 'web') });
    is(kind($e), 'refused', 'destroy: refused');
    like(msg($e), qr/would destroy snapshots \(web-vm\/root\@one, web-vm\/root\@two\)/, '... naming the snapshots');
    like(msg($e), qr/--with-snapshots/, '... and the flag');
    is(scalar(@{ $sim->{calls} }), 0, '... no node was called');
    ok($wl->record('web'), '... the machine is still there');
    is(scalar(@{ SnapFixture::snaprec($f, 'web')->{snapshots} }), 2, '... the record is whole');
    $e = err_of(sub { $wl->run('destroy', 'web', forget => 1) });
    is(kind($e), 'refused', 'destroy --forget: refused as well');
    like(msg($e), qr/snapshots/, '... naming them');
    my $plan = $wl->plan('destroy', 'web', with_snapshots => 1);
    my @sd = grep { $_->{script} eq 'storage-zvol-snapshot' } @$plan;
    is(scalar(@sd), 4, 'destroy --with-snapshots: the plan has a snapshot destroy per snapshot per leg');
    my $r = $wl->run('destroy', 'web', with_snapshots => 1);
    ok($r->{ok}, 'destroy --with-snapshots runs');
    is_deeply([ map { $sim->names_of($_, SnapFixture::ds('web')) } qw(sch-001 sch-002) ], [], '... the snapshots are gone from both hosts');
    ok(!SnapFixture::snaprec($f, 'web'), '... and the record');
    my @o = order($sim);
    my ($lastsnap) = grep { $o[$_] eq 'snap-destroy' } reverse 0 .. $#o;
    my ($firstz) = grep { $o[$_] eq 'storage-zvol-destroy' } 0 .. $#o;
    ok(defined $lastsnap && defined $firstz && $lastsnap < $firstz, '... the snapshots are destroyed before any volume');
    ok(!$wl->record('web'), '... and the machine is destroyed');
}

#--- destroy --with-snapshots on the wrong verb; a dry run with the flag changes nothing
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    my $e = err_of(sub { $wl->run('grow-disk', 'web', vm => $VM, disk => 'root', size => '12G', with_snapshots => 1) });
    is(kind($e), 'usage', '--with-snapshots is only for destroy and drop-disk');
    $sim->reset;
    $wl->run('destroy', 'web', with_snapshots => 1, dry_run => 1);
    is(scalar(snap_calls($sim)), 0, 'a dry run destroys nothing');
    is_deeply([ $sim->names_of('sch-001', SnapFixture::ds('web')) ], ['one'], '... the snapshot is there');
}

#--- a kept disk keeps its snapshots through destroy; drop-disk refuses, then destroys them with the flag
{
    my ($f, $wl, $sim) = fresh(data => '5G', keep => 1);
    snap($wl, 'k1', 'data');
    my $dds = SnapFixture::ds('web', 'data');
    my $r = $wl->run('destroy', 'web');
    ok($r->{ok}, 'destroy of a machine whose only snapshots are of a kept disk: runs');
    like(join(' ', @{ $r->{notes} }), qr/snapshot web-vm\/data\@k1 stays with the kept disk/, '... noting that the snapshot stays');
    is_deeply([ $sim->names_of('sch-001', $dds) ], ['k1'], '... the snapshot is on the node');
    is(scalar(@{ SnapFixture::snaprec($f, 'web')->{snapshots} }), 1, '... and in the record');
    my $l = S->can('list')->($wl, 'web');
    is_deeply([ map { "$_->{vm}/$_->{disk}\@$_->{name}" } @{ $l->{snapshots} } ], ['web-vm/data@k1'], 'snapshots lists the snapshot of a kept disk with no machine');
    my $e = err_of(sub { S->can('take')->($wl, 'web', $VM, 'data', 'k2') });
    like(msg($e), qr/has no machine/, 'take on a kept disk with no machine: refused');
    $e = err_of(sub { $wl->run('drop-disk', 'web', vm => $VM, disk => 'data') });
    is(kind($e), 'refused', 'drop-disk: refused');
    like(msg($e), qr/would destroy a snapshot \(web-vm\/data\@k1\).*drop-disk web <vm> <disk> --with-snapshots/, '... naming it and the flag');
    ok(scalar($wl->kept_disks('web')), '... the kept disk is still there');
    $e = err_of(sub { $wl->forget_definition('web') });
    like(msg($e), qr/keeps a disk|snapshots/, 'forget: refused while the kept disk or its snapshots exist');
    $sim->reset;
    $r = $wl->run('drop-disk', 'web', vm => $VM, disk => 'data', with_snapshots => 1);
    ok($r->{ok}, 'drop-disk --with-snapshots runs');
    is_deeply([ map { $sim->names_of($_, $dds) } qw(sch-001 sch-002) ], [], '... the snapshots are gone');
    ok(!SnapFixture::snaprec($f, 'web'), '... and the record');
    my @o = order($sim);
    is($o[0], 'snap-destroy', '... the snapshots were destroyed first');
    ok(!scalar($wl->kept_disks('web')), '... and the kept disk is dropped');
}

#--- snapshot-delete first, then a plain destroy: the tenant's way
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'one');
    ok($wl->run('destroy', 'web')->{ok}, 'after snapshot-delete a plain destroy runs');
}

#--- forget of a definition whose snapshots are left over
{
    my ($f, $wl, $sim) = fresh();
    snap($wl, 'one');
    $wl->run('destroy', 'web', with_snapshots => 1);
    $f->{reg}->cluster_set('lab', 'workloadsnap_web', { workload => 'web', snapshots => [ { name => 'old', vm => $VM, disk => 'root', legs => [], state => 'complete' } ] });
    my $e = err_of(sub { $wl->forget_definition('web') });
    is(kind($e), 'refused', 'forget: refused with a snapshot record left');
    like(msg($e), qr/has snapshots \(web-vm\/root\@old\).*snapshot-delete web/, '... naming it');
}

done_testing;
