#!/usr/bin/env perl
# Snapshots of a stopped machine's disk (HPS::Workload::Snapshot; docs/WORKLOADS.md "Snapshots of a stopped machine's disk"): take (both legs of
# a mirrored disk as one operation, a failing second leg rolled back or the snapshot marked partial), list (what each holds, what is not in the
# record), delete, put back (refused while the machine runs, past later snapshots, after a grow; a leg that fails part way), the allocation rule
# and status. The node side is SnapFixture's simulator: per host and dataset, snapshots in creation order, a rollback past a later snapshot
# refused as ZFS refuses it.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use SnapFixture;
use HPS::Workload::Snapshot;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub err_of { MoveFixture::err_of(@_) }
sub msg { MoveFixture::msg(@_) }
sub kind { MoveFixture::kind(@_) }
my ($S1, $S2) = ($StorageFixture::MAC, $StorageFixture::MAC2);
my $DS = SnapFixture::ds('web');
my $VM = 'web-vm';
sub S { return 'HPS::Workload::Snapshot' }
sub take { my ($wl, $n, %a) = @_; return S->can('take')->($wl, 'web', $VM, 'root', $n, %a) }
sub changes { my ($sim) = @_; return grep { $_->{script} =~ /^storage-zvol-(snapshot|rollback)\z/ && ($_->{args}[0] // '') ne 'list' } $sim->calls }
sub fresh {
    my ($f, $wl, $sim) = SnapFixture::setup();
    GrowFixture::up($f, $wl, 'web', stopped => 1);
    return ($f, $wl, $sim);
}

#--- take: both legs, one record, complete
{
    my ($f, $wl, $sim) = fresh();
    my $r = take($wl, 'before-upgrade');
    is($r->{state}, 'complete', 'take: complete');
    is_deeply([ $sim->names_of('sch-001', $DS) ], ['before-upgrade'], 'take: leg 1 has it');
    is_deeply([ $sim->names_of('sch-002', $DS) ], ['before-upgrade'], 'take: leg 2 has it');
    my $rec = SnapFixture::snaprec($f, 'web');
    is($rec->{tenant}, 'acme', 'take: the record carries the tenant');
    is($rec->{snapshots}[0]{state}, 'complete', 'take: the entry is complete');
    is($rec->{snapshots}[0]{size_mib}, 10240, 'take: it records the disk size');
    is(scalar @{ $rec->{snapshots}[0]{legs} }, 2, 'take: with both legs');
    is(S->can('held_mib')->($wl, 'web'), 0, 'take: a fresh snapshot holds nothing');
    my $e = err_of(sub { take($wl, 'before-upgrade') });
    is(kind($e), 'refused', 'take: the same name again is refused');
    like(msg($e), qr/exists already/, '... saying so');
    $e = err_of(sub { take($wl, 'Bad_Name') });
    is(kind($e), 'usage', 'take: a bad name is a usage error');
    $e = err_of(sub { S->can('take')->($wl, 'web', $VM, 'nosuch', 'x') });
    is(kind($e), 'notfound', 'take: an unknown disk is not found');
    like(msg($e), qr/it has: web-vm\/root/, '... naming the disks it has');
    $e = err_of(sub { S->can('take')->($wl, 'web', $VM, 'root', 'x', as_tenant => 'other') });
    is(kind($e), 'notfound', 'take: another tenant sees no such workload');
}

#--- dry run changes nothing; the plan names both legs
{
    my ($f, $wl, $sim) = fresh();
    my $r = take($wl, 'one', dry_run => 1);
    is($r->{dry_run}, 1, 'dry run: says so');
    is(scalar(grep { /storage-zvol-snapshot take/ } @{ $r->{plan} }), 2, 'dry run: the plan has a take per leg');
    is(scalar(changes($sim)), 0, 'dry run: no node was changed');
    ok(!SnapFixture::snaprec($f, 'web'), 'dry run: no record written');
    $r = take($wl, 'one');
    $sim->reset;
    my $d = S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'one', dry_run => 1);
    is(scalar(changes($sim)), 0, 'dry run of delete: nothing changed');
    is_deeply([ $sim->names_of('sch-001', $DS) ], ['one'], '... and the snapshot is still there');
    $d = S->can('putback')->($wl, 'web', $VM, 'root', 'one', dry_run => 1);
    is(scalar(changes($sim)), 0, 'dry run of put-back: nothing changed');
    ok(!$wl->record('web')->{putback_pending}, '... and no mark is left');
}

#--- a machine that runs, or is not stopped, is refused with the reason
{
    my ($f, $wl, $sim) = fresh();
    $wl->run('start', 'web');
    $sim->reset;
    my $e = err_of(sub { take($wl, 'x') });
    is(kind($e), 'refused', 'running: take is refused');
    like(msg($e), qr/only while its machine is stopped.*no guest quiesce/, '... with the reason');
    is(scalar(changes($sim)), 0, '... and nothing was taken');
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'x') });
    like(msg($e), qr/stopped/, 'running: put-back is refused too');
    # the record says stopped but the node says the guest runs: the node wins
    $wl->run('stop', 'web');
    $sim->{domain}{"$_ $VM"} = 'running' for grep { /^\Q$VM\E$/ ? 0 : 1 } ();
    for my $k (keys %{ $sim->{domain} }) { $sim->{domain}{$k} = 'running' if $k =~ /\Q$VM\E\z/ }
    $e = err_of(sub { take($wl, 'x') });
    like(msg($e), qr/says VM \Q$VM\E is 'running'/, 'the node says it runs although the record says stopped: refused');
    my $compute = MoveFixture::rec_of($f, 'web')->{vms}{$VM}{host} // MoveFixture::def_of($wl, 'web')->{vms}[0]{compute};
    like(msg($e), qr/\b\Q$compute\E\b/, 'the operator is told which host says so');
    my $t = HPS::Workload::Snapshot::scrub($wl, 'web', msg($e) . " (exit 1: lab/enc/vm/web-web-vm-root on sch-001 broke) $DS");
    unlike($t, qr/\b\Q$compute\E\b|sch-001|lab\/enc|\bexit 1:/, 'scrub: the tenant is told no host, volume or node word');
    like($t, qr/says VM \Q$VM\E is 'running'/, '... and still the reason');
    is(scalar(changes($sim)), 0, '... nothing taken');
}

#--- the second leg fails: the first is rolled back
{
    my ($f, $wl, $sim) = fresh();
    $sim->{fail_when} = sub { my ($h, $s, @a) = @_; return $h eq 'sch-002' && $s eq 'storage-zvol-snapshot' && $a[0] eq 'take' ? 1 : 0 };
    my $e = err_of(sub { take($wl, 'bad') });
    is(kind($e), 'failed', 'second leg fails: failed');
    like(msg($e), qr/rolled back and nothing is left/, '... said to be rolled back');
    is_deeply([ $sim->names_of('sch-001', $DS) ], [], '... leg 1 has none left');
    ok(!SnapFixture::snaprec($f, 'web'), '... no record left');
    ok(scalar(grep { $_->{script} eq 'storage-zvol-snapshot' && $_->{args}[0] eq 'destroy' } $sim->calls), '... the destroy was called');
    $sim->{fail_when} = undef;
    ok(take($wl, 'bad')->{state} eq 'complete', '... and the same name can be taken afterwards');
}

#--- the second leg fails and the first cannot be rolled back: partial, unusable
{
    my ($f, $wl, $sim) = fresh();
    $sim->{fail_when} = sub { my ($h, $s, @a) = @_; return ($h eq 'sch-002' && $a[0] eq 'take') || ($h eq 'sch-001' && $a[0] eq 'destroy') ? 1 : 0 if $s eq 'storage-zvol-snapshot'; 0 };
    my $e = err_of(sub { take($wl, 'half') });
    is(kind($e), 'failed', 'partial: failed');
    like(msg($e), qr/marked partial and is unusable/, '... said to be partial and unusable');
    like(msg($e), qr/snapshot-delete web web-vm root half/, '... saying how to remove it');
    my $rec = SnapFixture::snaprec($f, 'web');
    is($rec->{snapshots}[0]{state}, 'partial', '... the record says partial');
    like($rec->{snapshots}[0]{note}, qr/sch-001 could not be rolled back/, '... with the note');
    $sim->{fail_when} = undef;
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'half') });
    is(kind($e), 'refused', 'partial: put-back refuses it');
    like(msg($e), qr/partial.*unusable/, '... naming why');
    S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'half');
    is_deeply([ $sim->names_of('sch-001', $DS) ], [], 'partial: snapshot-delete removes what exists');
    ok(!SnapFixture::snaprec($f, 'web'), '... and the record');
}

#--- list: what each holds, what is not in the record; the allocation counts it
{
    my ($f, $wl, $sim) = fresh();
    take($wl, 'a');
    take($wl, 'b');
    $sim->written('sch-001', $DS, 'a', 3 * 1048576 + 1);
    $sim->written('sch-002', $DS, 'a', 2 * 1048576);
    push @{ $sim->{snaps}{"sch-001 $DS"} }, { name => 'by-hand', used => 5 };
    my $before = GrowFixture::disk_mib($wl, 'acme');
    my $r = S->can('list')->($wl, 'web');
    is_deeply([ map { $_->{name} } @{ $r->{snapshots} } ], [ 'a', 'b' ], 'list: both, in the order taken');
    is($r->{snapshots}[0]{held_mib}, 6, 'list: a holds 5 MiB and 1 byte over two legs, rounded up to 6 MiB');
    is($r->{snapshots}[1]{held_mib}, 0, 'list: b holds nothing');
    is($r->{held_mib}, 6, 'list: the total');
    is_deeply([ map { "$_->{name} on $_->{host}" } @{ $r->{unrecorded} } ], ['by-hand on sch-001'], 'list: a snapshot taken by hand on a host is named, not touched');
    is(GrowFixture::disk_mib($wl, 'acme'), $before + 6, 'allocation: the tenant counts the space the snapshots hold');
    my $t = S->can('render_list')->($r);
    like($t, qr/a\s+complete.*6M.*sch-001: 3\.0M; sch-002: 2\.0M/s, 'render: names the legs and what each holds');
    like(S->can('render_list')->(S->can('for_tenant')->($r), tenant => 1), qr/^(?!.*sch-00)/s, 'tenant view: no host names');
    unlike(S->can('render_list')->(S->can('for_tenant')->($r), tenant => 1), qr/sch-00/, 'tenant view: really none');
    my $n = S->can('list')->($wl, 'web', probe => 0);
    is($n->{probed}, 0, 'no-probe: reads the record only');
    my $calls = scalar(grep { $_->{script} eq 'storage-zvol-snapshot' } $sim->calls);
    S->can('list')->($wl, 'web', probe => 0);
    is(scalar(grep { $_->{script} eq 'storage-zvol-snapshot' } $sim->calls), $calls, '... no node asked');
    # a host that does not answer keeps the recorded figure
    $sim->{down}{$S2} = 1;
    $r = S->can('list')->($wl, 'web');
    like(join(' ', @{ $r->{notes} }), qr/leg sch-002/, 'a host that does not answer is a note');
    is($r->{snapshots}[0]{held_mib}, 6, '... and the recorded figure stands');
    $sim->{down}{$S2} = 0;
}

#--- the allocation: a snapshot is refused when the tenant has no room
{
    my ($f, $wl, $sim) = fresh();
    my $used = GrowFixture::disk_mib($wl, 'acme');
    ok($used % 1024 == 0 && $used > 0, 'allocation: the tenant uses whole GiB (' . $used . ' MiB)');
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => $used / 1024, workloads => 20);
    my $e = err_of(sub { take($wl, 'x') });
    is(kind($e), 'refused', 'allocation: a tenant with its disk allocation used up is refused a snapshot');
    is(scalar(changes($sim)), 0, '... and nothing was taken');
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => $used / 1024 + 1, workloads => 20);
    is(take($wl, 'x')->{state}, 'complete', 'allocation: with a GiB to spare it is taken');
    $sim->written('sch-001', $DS, 'x', 1024 * 1048576);
    S->can('list')->($wl, 'web');
    $e = err_of(sub { take($wl, 'y') });
    is(kind($e), 'refused', 'allocation: once x holds the spare GiB, the next snapshot is refused');
    like(msg($e), qr/disk/i, '... naming the disk');
}

#--- delete: every leg, then the record; a leg already gone is nothing to do
{
    my ($f, $wl, $sim) = fresh();
    take($wl, 'a');
    take($wl, 'b');
    $sim->{snaps}{"sch-002 $DS"} = [ grep { $_->{name} ne 'a' } @{ $sim->{snaps}{"sch-002 $DS"} } ];
    S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'a');
    is_deeply([ $sim->names_of('sch-001', $DS) ], ['b'], 'delete: gone from leg 1 (leg 2 had lost it already)');
    is_deeply([ map { $_->{name} } S->can('entries')->($wl, 'web') ], ['b'], 'delete: the record keeps b only');
    my $e = err_of(sub { S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'zz') });
    is(kind($e), 'notfound', 'delete: an unknown snapshot is not found');
    like(msg($e), qr/it has: b/, '... naming what there is');
    $sim->{fail_when} = sub { my ($h, $s, @a) = @_; return $h eq 'sch-002' && $s eq 'storage-zvol-snapshot' && $a[0] eq 'destroy' ? 1 : 0 };
    $e = err_of(sub { S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'b') });
    is(kind($e), 'failed', 'delete: a leg that fails is a failure');
    is(SnapFixture::snaprec($f, 'web')->{snapshots}[0]{state}, 'partial', '... the record keeps it, marked partial');
    $sim->{fail_when} = undef;
    S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'b');
    ok(!SnapFixture::snaprec($f, 'web'), '... and the same command again finishes it');
}

#--- put back: later snapshots are named and refused; the flag destroys them
{
    my ($f, $wl, $sim) = fresh();
    take($wl, $_) for qw(one two three);
    $sim->reset;
    my $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    is(kind($e), 'refused', 'put-back past later snapshots: refused');
    like(msg($e), qr/later snapshot\(s\) two, three/, '... naming them');
    like(msg($e), qr/--destroy-later/, '... and the flag');
    is(scalar(changes($sim)), 0, '... nothing was run');
    is_deeply([ $sim->names_of('sch-001', $DS) ], [qw(one two three)], '... and nothing was destroyed');
    $sim->{snaps}{"sch-001 $DS"}[2]{name} = 'three';
    push @{ $sim->{snaps}{"sch-002 $DS"} }, { name => 'extra', used => 0 };
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/extra \(not in the record\)/, 'a later snapshot that is on a leg only is named too');
    my $r = S->can('putback')->($wl, 'web', $VM, 'root', 'one', destroy_later => 1);
    is_deeply($r->{destroyed_later}, [qw(two three extra)], 'with the flag: it says what it destroyed');
    is_deeply([ $sim->names_of('sch-001', $DS) ], ['one'], '... leg 1: only one is left');
    is_deeply([ $sim->names_of('sch-002', $DS) ], ['one'], '... leg 2: only one is left');
    is_deeply([ map { $_->{name} } S->can('entries')->($wl, 'web') ], ['one'], '... and the record');
    is_deeply([ sort @{ $sim->{rolled} } ], [ "sch-001 $DS one", "sch-002 $DS one" ], '... both legs rolled back');
    ok(!$wl->record('web')->{putback_pending}, '... no mark is left');
}

#--- put back to the latest snapshot needs no flag
{
    my ($f, $wl, $sim) = fresh();
    take($wl, $_) for qw(one two);
    S->can('putback')->($wl, 'web', $VM, 'root', 'two');
    is_deeply([ $sim->names_of('sch-001', $DS) ], [qw(one two)], 'put-back to the latest: nothing else is destroyed');
}

#--- put back refused: not stopped, partial, a snapshot a leg has lost, a leg that does not answer, a disk grown since
{
    my ($f, $wl, $sim) = fresh();
    take($wl, 'one');
    $sim->reset;
    $sim->{snaps}{"sch-002 $DS"} = [];
    my $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/leg sch-002 has no snapshot 'one'/, 'a leg that has lost the snapshot: refused before anything runs');
    is(scalar(changes($sim)), 0, '... nothing changed');
    push @{ $sim->{snaps}{"sch-002 $DS"} }, { name => 'one', used => 0 };
    $sim->{down}{$S2} = 1;
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/cannot read the snapshots of leg sch-002/, 'a leg that does not answer: refused');
    $sim->{down}{$S2} = 0;
    $wl->run('grow-disk', 'web', vm => $VM, disk => 'root', size => '12G');
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/12G now and was 10G when 'one' was taken.*would shrink it/, 'a disk grown since: refused, not shrunk');
    ok(!$wl->record('web')->{putback_pending}, '... no mark');
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'nosuch') });
    is(kind($e), 'notfound', 'an unknown snapshot is not found');
}

#--- a leg that fails part way: the mark stops the machine; the same command finishes
{
    my ($f, $wl, $sim) = fresh();
    take($wl, 'one');
    $sim->{fail_when} = sub { my ($h, $s) = @_; return $h eq 'sch-002' && $s eq 'storage-zvol-rollback' ? 1 : 0 };
    my $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'one') });
    is(kind($e), 'failed', 'second leg of a put-back fails: failed');
    like(msg($e), qr/Rolled back already: sch-001/, '... saying which leg is rolled back');
    like(msg($e), qr/putback_pending.*put-back web web-vm root one again/s, '... and what to run');
    is($wl->record('web')->{putback_pending}{snapshot}, 'one', '... the record is marked');
    $e = err_of(sub { $wl->run('start', 'web') });
    like(msg($e), qr/part way through a put-back of web-vm\/root to snapshot 'one'/, 'start is refused meanwhile');
    $e = err_of(sub { S->can('putback')->($wl, 'web', $VM, 'root', 'two') });
    like(msg($e), qr/finish it first/, 'another put-back is refused meanwhile');
    $e = err_of(sub { S->can('delete_snapshot')->($wl, 'web', $VM, 'root', 'one') });
    like(msg($e), qr/part way/, 'deleting that snapshot is refused meanwhile');
    $sim->{fail_when} = undef;
    S->can('putback')->($wl, 'web', $VM, 'root', 'one');
    ok(!$wl->record('web')->{putback_pending}, 'the same put-back finishes: the mark is cleared');
    ok($wl->run('start', 'web')->{ok}, '... and the machine starts');
}

#--- status names the snapshots, and a put-back that is part way
{
    my ($f, $wl, $sim) = fresh();
    take($wl, 'one');
    my $r = $wl->run('status', 'web');
    my ($v) = grep { $_->{vm} eq $VM } @{ $r->{vms} };
    is_deeply([ map { "$_->{disk}\@$_->{name}:$_->{state}" } @{ $v->{snapshots} } ], ['root@one:complete'], 'status: the snapshot is named');
}

done_testing;
