#!/usr/bin/env perl
# A disk that outlives its machine (docs/WORKLOADS.md): destroy keeps a kept disk and says so; create attaches the retained volumes and
# writes nothing to them; each create refusal on its own, with nothing changed; the first create makes the disk empty; create --dry-run
# says attach retained or create; drop-disk; destroy --forget and forget refused while a disk is kept; define --replace refusals; status;
# list --kept; the disk counts in the allocation, capacity and the pools while the machine is gone; move, grow-disk and the vm-define arguments.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use KeepFixture;
use HPS::Capacity;
use HPS::Workload::List;

my $js = JSON::PP->new->canonical;
my $DATA = 'lab/enc/vm/k1-k1-vm-data';
my $ROOT = 'lab/enc/vm/k1-k1-vm-root';

# kept(%o): a workload k1 created, its data volume present on the node, destroyed: the machine is gone, the kept disk stays.
sub kept {
    my (%o) = @_;
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', %o));
    $wl->run('create', 'k1');
    KeepFixture::vols($f, $DATA => $o{size} // '5G');
    $wl->run('destroy', 'k1');
    KeepFixture::reset_calls($f);
    return ($f, $wl);
}
# nothing_changed($f, $label, $before): the record of what is kept is as it was, no machine record, no node call that changes a volume
sub unchanged {
    my ($f, $label, $before) = @_;
    is($js->encode(KeepFixture::kept_rec($f, 'k1')), $before, "$label: the record of what is kept is as it was");
    ok(!defined KeepFixture::rec($f, 'k1'), "$label: no machine record was made");
    my %ok = map { $_ => 1 } qw(storage-zvol-list);
    is_deeply([ grep { !$ok{$_} } KeepFixture::scripts($f) ], [], "$label: the only node call is the read-only look at the volumes");
}
sub refuses {
    my ($f, $wl, $label, $re, $op, @a) = @_;
    my $before = $js->encode(KeepFixture::kept_rec($f, 'k1'));
    my $e = KeepFixture::err_of(sub { $wl->run($op, 'k1', @a) });
    is(KeepFixture::kind($e), 'refused', "$label: refused (exit 3)");
    like(KeepFixture::msg($e), $re, "$label: says why");
    unchanged($f, $label, $before);
    return KeepFixture::msg($e);
}

#--- the first create makes the kept disk empty and records it; dry-run says create
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    my $dry = $wl->run('create', 'k1', dry_run => 1);
    like(join("\n", @{ $dry->{notes} }), qr{disk k1-vm/data: create \(kept: its volumes stay when the machine is destroyed\)}, 'create --dry-run: the kept disk is "create"');
    unlike(join("\n", @{ $dry->{notes} }), qr/attach retained/, 'and none is "attach retained"');
    ok(!defined KeepFixture::kept_rec($f, 'k1'), 'the dry run wrote no record of what is kept');
    $wl->run('create', 'k1');
    my @c = $f->{ce}->calls;
    is(scalar(grep { $_->{script} eq 'storage-zvol-create' && $_->{args}[0] eq $DATA } @c), 1, 'create makes the kept disk empty (a zvol-create for it)');
    my $k = KeepFixture::kept_rec($f, 'k1');
    is($k->{disks}[0]{disk}, 'data', 'the record of what is kept names the disk');
    is($k->{disks}[0]{size}, '5G', 'its size');
    is($k->{disks}[0]{legs}[0]{host}, 'sch-001', 'its leg');
    like($k->{disks}[0]{kept_at}, qr/\S/, 'and when');
    my $st = $wl->run('status', 'k1');
    is_deeply([ map { [ $_->{disk}, $_->{size}, $_->{kept} ? 1 : 0 ] } @{ $st->{vms}[0]{kept_disks} } ], [ [ 'data', '5G', 1 ] ], 'status of the existing machine marks the disk kept');
    # the vm-define arguments do not mention keep: the spec hash of the node is the same as for a disk that is not kept
    my ($vd) = grep { $_->{script} eq 'vm-define' } @c;
    my $line = join(' ', @{ $vd->{args} });
    unlike($line, qr/keep/i, 'vm-define carries nothing about keep (the spec hash does not change)');
    my ($f2, $wl2) = KeepFixture::setup();
    StorageFixture::write_def($f2, KeepFixture::kdef('k1', keep => 0));
    $wl2->run('create', 'k1');
    my ($vd2) = grep { $_->{script} eq 'vm-define' } $f2->{ce}->calls;
    is(join(' ', @{ $vd2->{args} }), $line, 'and the vm-define arguments are those of the same definition without keep');
}

#--- destroy keeps the disk and says so, one line each, and how it is removed
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', tenant => 'acme'));
    $wl->run('create', 'k1');
    KeepFixture::vols($f, $DATA => '5G');
    KeepFixture::reset_calls($f);
    my $d = $wl->run('destroy', 'k1');
    is_deeply([ KeepFixture::scripts($f) ], [ 'vm-stop', 'vm-undefine', 'storage-zvol-destroy' ], 'destroy stops, undefines and removes one zvol');
    my ($zd) = grep { $_->{script} eq 'storage-zvol-destroy' } $f->{ce}->calls;
    is($zd->{args}[0], $ROOT, 'the root zvol, not the kept one');
    is_deeply($d->{kept}, [ { vm => 'k1-vm', disk => 'data', size => '5G', legs => ['sch-001 pool lab'] } ], 'the result lists the kept disk');
    my @n = grep { /^kept disk k1-vm\/data/ } @{ $d->{notes} };
    is(scalar(@n), 1, 'one note line for the kept disk');
    like($n[0], qr/stays.*hps-workload drop-disk k1 k1-vm data/, 'it says it stays and how it is removed');
    ok(!defined KeepFixture::rec($f, 'k1'), 'the machine record is gone');
    is(KeepFixture::kept_rec($f, 'k1')->{disks}[0]{disk}, 'data', 'the record of what is kept stays');
    is(KeepFixture::kept_rec($f, 'k1')->{tenant}, 'acme', 'with the owner label of the workload');
}

#--- destroy --forget while the machine exists is refused and names the verb; nothing is destroyed
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    KeepFixture::reset_calls($f);
    my $e = KeepFixture::err_of(sub { $wl->run('destroy', 'k1', forget => 1) });
    is(KeepFixture::kind($e), 'refused', 'destroy --forget of a machine with a kept disk: refused');
    like(KeepFixture::msg($e), qr/keeps a disk \(k1-vm\/data\).*hps-workload drop-disk k1 <vm> <disk>/, 'it names the disk and drop-disk');
    is_deeply([ KeepFixture::scripts($f) ], [], 'nothing was called on a node');
    is(KeepFixture::rec($f, 'k1')->{state}, 'created', 'the machine is still there');
}

#--- after destroy: forget refused, define --forget refused; drop-disk is the way
{
    my ($f, $wl) = kept();
    my $e = KeepFixture::err_of(sub { $wl->forget_definition('k1') });
    is(KeepFixture::kind($e), 'refused', 'forget of a definition with a kept disk: refused');
    like(KeepFixture::msg($e), qr/keeps a disk \(k1-vm\/data\).*hps-workload drop-disk k1 <vm> <disk>/, 'naming the verb');
    ok(-e $wl->definition_path('k1'), 'and the definition is still stored');
}

#--- create attaches: no zvol-create, no image, no wipe, nothing written to the kept disk
{
    my ($f, $wl) = kept();
    my $dry = $wl->run('create', 'k1', dry_run => 1);
    like(join("\n", @{ $dry->{notes} }), qr{disk k1-vm/data: attach retained}, 'create --dry-run: the kept disk is "attach retained"');
    ok(!defined KeepFixture::rec($f, 'k1'), 'the dry run made no record');
    is_deeply([ grep { $_ ne 'storage-zvol-list' } KeepFixture::scripts($f) ], [], 'and called nothing that changes a node');
    KeepFixture::reset_calls($f);
    my $r = $wl->run('create', 'k1');
    ok($r->{ok}, 'create of the machine with the retained volume works');
    my @c = $f->{ce}->calls;
    my $args = sub { join ' ', @{ $_[0]{args} } };
    is_deeply([ map { $_->{args}[0] } grep { $_->{script} eq 'storage-zvol-create' } @c ], [$ROOT], 'only the root zvol is created');
    is(scalar(grep { $_->{script} =~ /wipe|mkfs|dd|zvol-clear/ } @c), 0, 'no wipe');
    is_deeply([ grep { $_->{script} eq 'vm-image-write' && $args->($_) =~ /\bdata\b/ } @c ], [], 'no image written to the data disk');
    is(scalar(grep { $args->($_) =~ /\Q$DATA\E/ && $_->{script} !~ /^(?:vm-define|storage-zvol-list)\z/ } @c), 0, 'nothing else names the kept volume but vm-define and the look at it');
    my ($vd) = grep { $_->{script} eq 'vm-define' } @c;
    like($args->($vd), qr{--disk /dev/zvol/\Q$DATA\E}, 'vm-define attaches the retained volume');
    my $first = (grep { $c[$_]{script} eq 'storage-zvol-list' } 0 .. $#c)[0];
    is($first, 0, 'the read-only look at the retained volume comes before everything else');
    is(KeepFixture::rec($f, 'k1')->{state}, 'created', 'the machine exists again');
    ok(defined KeepFixture::kept_rec($f, 'k1'), 'the record of what is kept is still there');
}

#--- every create refusal on its own, nothing changed
{
    my ($f, $wl) = kept();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', size => '8G'));
    refuses($f, $wl, 'size larger than recorded', qr/does not match the definition: .*5G.*8G/, 'create');
}
{
    my ($f, $wl) = kept();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', size => '3G'));
    refuses($f, $wl, 'size smaller than recorded', qr/does not match the definition: .*5G.*3G/, 'create');
}
{
    my ($f, $wl) = kept();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', legs => [ { host => 'sch-001', pool => 'lab' }, { host => 'nas', iqn => 'iqn.2026-01.lab.nas:hpslab-k1-data', portal => '192.0.2.50' } ]));
    refuses($f, $wl, 'different legs and hosts (the definition now mirrors it to another host)', qr/does not match the definition: .*(?:legs|nas)/, 'create');
}
{
    my ($f, $wl) = kept();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', legs => [ { host => 'sch-001', pool => 'other' } ]));
    refuses($f, $wl, 'a different pool', qr/does not match the definition: .*pool/, 'create');
}
{
    my ($f, $wl) = kept();
    KeepFixture::vols($f);    # the node no longer has the volume
    refuses($f, $wl, 'a missing leg (the volume is gone from its pool)', qr/is not in pool lab any more \(a leg is missing\)/, 'create');
}
{
    my ($f, $wl) = kept();
    KeepFixture::vols($f, $DATA => '9G');    # the volume on the node is not the size that was kept
    refuses($f, $wl, 'a volume of another size on the node', qr/is 9G on the node, the record says 5G/, 'create');
}
{
    my ($f, $wl) = kept(tenant => 'acme');
    StorageFixture::write_def($f, KeepFixture::kdef('k1', tenant => 'other'));
    refuses($f, $wl, 'a different tenant', qr/does not match the definition: .*tenant/, 'create');
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    refuses($f, $wl, 'no tenant where one was kept', qr/does not match the definition: .*tenant/, 'create');
}
{
    my ($f, $wl) = kept();
    my $k = KeepFixture::kept_rec($f, 'k1');
    $k->{workload} = 'other';
    $f->{reg}->cluster_set('lab', 'workloadkept_k1', $k);
    refuses($f, $wl, 'a different workload name', qr/kept for workload 'other', not 'k1'/, 'create');
}
{
    my ($f, $wl) = kept();
    StorageFixture::write_def($f, KeepFixture::kdef('k1', keep => 0));
    refuses($f, $wl, 'a definition that no longer says keep for a disk with retained volumes', qr/has volumes kept from an earlier machine.*drop-disk/, 'create');
}

#--- a grow-disk that was applied is accepted: the record follows the volume
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    $wl->run('grow-disk', 'k1', vm => 'k1-vm', disk => 'data', size => '8G');
    is(KeepFixture::kept_rec($f, 'k1')->{disks}[0]{grown_to}, '8G', 'grow-disk updates the record of what is kept');
    $wl->run('destroy', 'k1');
    KeepFixture::vols($f, $DATA => '8G');
    KeepFixture::reset_calls($f);
    my $r = $wl->run('create', 'k1');
    ok($r->{ok}, 'create attaches the grown volume with the definition still saying 5G');
    is(KeepFixture::rec($f, 'k1')->{state}, 'created', 'and the machine exists');
    $wl->run('destroy', 'k1');
    KeepFixture::vols($f, $DATA => '5G');
    KeepFixture::reset_calls($f);
    refuses($f, $wl, 'the node holds the pre-grow size after a grow was applied', qr/is 5G on the node/, 'create');
}

#--- drop-disk
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    KeepFixture::reset_calls($f);
    my $e = KeepFixture::err_of(sub { $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'data') });
    is(KeepFixture::kind($e), 'refused', 'drop-disk while the machine exists: refused');
    like(KeepFixture::msg($e), qr/removes a kept disk only when the machine does not exist.*destroy k1 first/, 'saying to destroy first');
    is_deeply([ KeepFixture::scripts($f) ], [], 'nothing was called');
    $wl->run('destroy', 'k1');
    KeepFixture::reset_calls($f);
    $e = KeepFixture::err_of(sub { $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'nope') });
    is(KeepFixture::kind($e), 'notfound', 'drop-disk of a disk that is not kept: notfound');
    like(KeepFixture::msg($e), qr/has no kept disk 'nope' of VM 'k1-vm' \(kept: k1-vm\/data\)/, 'naming what is kept');
    $e = KeepFixture::err_of(sub { $wl->run('drop-disk', 'k1', vm => 'k1-vm') });
    is(KeepFixture::kind($e), 'usage', 'drop-disk without a disk: usage');
    my $dry = $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'data', dry_run => 1);
    ok($dry->{dry_run}, 'drop-disk --dry-run');
    is_deeply([ KeepFixture::scripts($f) ], [], 'calls nothing');
    ok(defined KeepFixture::kept_rec($f, 'k1'), 'and changes nothing');
    my $r = $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'data');
    ok($r->{ok}, 'drop-disk works');
    is_deeply([ map { [ $_->{script}, $_->{args}[0] ] } $f->{ce}->calls ], [ [ 'storage-zvol-destroy', $DATA ] ], 'through the zvol destroy a destroy uses');
    ok(!defined KeepFixture::kept_rec($f, 'k1'), 'the record of what is kept is gone with its last disk');
    is(scalar(@{ HPS::Workload::List::kept($wl) }), 0, 'list --kept is empty');
    ok($wl->forget_definition('k1'), 'and the definition can be forgotten now');
}

#--- a mirrored kept disk (a local leg and an operator's own iSCSI target): created once, attached with mirror-assemble, dropped leg by leg
{
    my ($f, $wl) = KeepFixture::setup();
    my $legs = [ { host => 'sch-001', pool => 'lab' }, { host => 'nas', iqn => 'iqn.2026-01.lab.nas:hpslab-k1-data', portal => '192.0.2.50' } ];
    StorageFixture::write_def($f, KeepFixture::kdef('k1', legs => $legs));
    $wl->run('create', 'k1');
    my $k = KeepFixture::kept_rec($f, 'k1');
    is(scalar(@{ $k->{disks}[0]{legs} }), 2, 'a mirrored kept disk records both legs');
    ok(scalar(grep { $_ eq 'mirror-create' } KeepFixture::scripts($f)), 'the first create makes the mirror');
    $wl->run('destroy', 'k1');
    ok(scalar(grep { $_ eq 'mirror-stop' } KeepFixture::scripts($f)), 'destroy stops the mirror (the volumes stay)');
    KeepFixture::reset_calls($f);
    KeepFixture::vols($f, $DATA => '5G');
    $wl->run('create', 'k1');
    my @s = KeepFixture::scripts($f);
    is(scalar(grep { $_ eq 'mirror-create' } @s), 0, 'a later create does not make the mirror again');
    ok(scalar(grep { $_ eq 'mirror-assemble' } @s), 'it assembles it (mirror-assemble writes nothing to the volumes)');
    $wl->run('destroy', 'k1');
    KeepFixture::reset_calls($f);
    my $r = $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'data');
    ok($r->{ok}, 'drop-disk of the mirrored disk works');
    is_deeply([ map { $_->{args}[0] } grep { $_->{script} eq 'storage-zvol-destroy' } $f->{ce}->calls ], [$DATA], 'it destroys the local leg\'s zvol');
    like(join("\n", @{ $r->{notes} }), qr/leg nas.*not in the registry/, 'and says what it left alone');
    ok(!defined KeepFixture::kept_rec($f, 'k1'), 'the record of what is kept is gone');
}

#--- define --replace of a definition with a retained kept disk
{
    my ($f, $wl) = kept();
    my $rep = sub { my ($d) = @_; return KeepFixture::err_of(sub { $wl->define('k1', $js->encode($d), replace => 1) }) };
    my $d = KeepFixture::kdef('k1'); $d->{vms}[0]{disks}[1]{name} = 'scratch';
    my $e = $rep->($d);
    is(KeepFixture::kind($e), 'refused', 'define --replace renaming the kept disk: refused');
    like(KeepFixture::msg($e), qr/keeps disk 'data' of VM 'k1-vm', and the new definition has no such disk.*drop-disk k1 k1-vm data/, 'with the reason and the verb');
    $d = KeepFixture::kdef('k1', keep => 0);
    $e = $rep->($d);
    is(KeepFixture::kind($e), 'refused', 'define --replace taking keep off: refused');
    like(KeepFixture::msg($e), qr/does not say "keep": true for it/, 'with the reason');
    $d = KeepFixture::kdef('k1', size => '3G');
    $e = $rep->($d);
    is(KeepFixture::kind($e), 'refused', 'define --replace making the kept disk smaller: refused');
    like(KeepFixture::msg($e), qr/keeps disk 'data' of VM 'k1-vm' at 5G, and the new definition says 3G, which is smaller/, 'with the reason');
    $d = KeepFixture::kdef('k1'); $d->{vms}[0]{name} = 'k1-other'; 
    $e = $rep->($d);
    is(KeepFixture::kind($e), 'refused', 'define --replace renaming the VM of the kept disk: refused');
    $d = KeepFixture::kdef('k1', size => '8G');
    $e = $rep->($d);
    ok(!$e, 'a larger size is accepted') or diag KeepFixture::msg($e);
    $d = KeepFixture::kdef('k1', size => '8G'); $d->{vms}[0]{memory_mib} = 2048;
    $e = $rep->($d);
    ok(!$e, 'and so is any change that leaves the kept disk alone') or diag KeepFixture::msg($e);
}

#--- the kept disk is counted while the machine is gone: allocation, capacity, pools
{
    my ($f, $wl) = kept(tenant => 'acme');
    my $used = sub { HPS::Capacity::usage(HPS::Capacity::definitions($wl), 'acme') };
    is($used->()->{disk_mib}, 15 * 1024, 'the tenant allocation counts root and kept disk (15G) with the machine gone');
    is($used->()->{workloads}, 1, 'and the workload');
    my $rep = HPS::Capacity::report($wl);
    my ($p) = grep { ($_->{pool} // '') eq 'lab' } values %{ ref $rep->{pools} eq 'HASH' ? $rep->{pools} : { map { $_ => $rep->{pools}[$_] } 0 .. $#{ $rep->{pools} // [] } } };
    cmp_ok($p->{mib} // $p->{committed_mib} // 0, '==', 15 * 1024, 'capacity commits 15G of pool lab') or diag explain $rep->{pools};
    $wl->run('drop-disk', 'k1', vm => 'k1-vm', disk => 'data');
    ok($wl->forget_definition('k1'), 'forgotten');
    is($used->()->{disk_mib}, 0, 'only then is it released');
}

#--- list --kept
{
    my ($f, $wl) = kept(tenant => 'acme');
    my $rows = HPS::Workload::List::kept($wl);
    is(scalar(@$rows), 1, 'list --kept shows the disk of the machine that does not exist');
    is_deeply([ @{ $rows->[0] }{qw(workload tenant vm disk size machine)} ], [ 'k1', 'acme', 'k1-vm', 'data', '5G', 'absent' ], 'its facts');
    is(scalar(@{ HPS::Workload::List::kept($wl, tenant => 'other') }), 0, 'filtered by tenant');
    $wl->run('create', 'k1');    # 5G volume is on the node
    is(HPS::Workload::List::kept($wl)->[0]{machine}, 'exists', 'with the machine again, it says exists');
    like(HPS::Workload::List::render_kept($rows), qr/WORKLOAD\s+VM\s+DISK\s+SIZE\s+MACHINE.*\nk1\s+k1-vm\s+data\s+5G\s+absent/, 'rendered as a table');
    is(HPS::Workload::List::render_kept([]), "no kept disks\n", 'and none');
}

#--- the other verbs
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    $wl->run('start', 'k1');
    $wl->run('stop', 'k1');
    ok(defined KeepFixture::kept_rec($f, 'k1'), 'start and stop leave the record of what is kept alone');
    $f->{ce}{rc}{'storage-zvol-grow'} = 1;
    my $e = KeepFixture::err_of(sub { $wl->run('grow-disk', 'k1', vm => 'k1-vm', disk => 'data', size => '8G') });
    ok($e, 'a grow-disk the node refuses fails');
    ok(!exists KeepFixture::kept_rec($f, 'k1')->{disks}[0]{grown_to}, 'and the record of what is kept is not told the disk grew');
}

done_testing;
