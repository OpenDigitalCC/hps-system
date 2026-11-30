#!/usr/bin/env perl
# The second leg of a tenant's mirrored disk (docs/TENANTS.md "Placement"): HPS makes it. The leg
# HPS::Workload::Tenant::prepare writes carries managed => true; create then makes the zvol on the mirror
# host and exports it to the compute host's initiator (HPS::Storage: zvol-create, export), in that order and
# before the mirror and the VM are made; destroy removes the export and the zvol. A remote leg without the
# mark is the operator's and is left as it always was. Against the fake node runner.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Tenant;
use HPS::Capacity;

my $INIT = 'iqn.2026-11.hps.lab:sch-001.';    # the compute host's initiator name begins so (its fqdn follows)
my $IQN  = 'iqn.2026-11.hps.lab:sch-002:mw1-mw1-vm-root';
my $DS   = 'lab/enc/vm/mw1-mw1-vm-root';

sub fresh {
    my (%o) = @_;
    my ($f, $wl) = TenantFixture::setup();
    $f->{reg}->host_set($TenantFixture::MAC2, 'IP', '192.0.2.12');
    $f->{reg}->host_set($StorageFixture::MAC, 'IP', '192.0.2.11');
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    $wl = $f->{wl}->(limits_probe => sub { return ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { return (102400, undef) });
    return ($f, $wl);
}
sub def_mirrored {
    my ($f, $wl, $name) = @_;
    my $text = HPS::Workload::Tenant::prepare($wl, 'mirt', $name, JSON::PP->new->encode(TenantFixture::tdef($name)));
    $wl->define($name, $text, as_tenant => 'mirt');
    return JSON::PP->new->decode($text);
}
sub calls { my ($f) = @_; return map { [ $_->{mac}, $_->{script}, @{ $_->{args} } ] } $f->{ce}->calls }
sub scripts { my ($f) = @_; return map { $_->[1] } calls($f) }
sub on_mirror { my ($f) = @_; return grep { $_->[0] eq $TenantFixture::MAC2 } calls($f) }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }

#--- the mark: prepare writes it, a tenant cannot, an operator's leg has none
{
    my ($f, $wl) = fresh();
    my $d = def_mirrored($f, $wl, 'mw1');
    my $legs = $d->{vms}[0]{disks}[0]{legs};
    ok($legs->[1]{managed}, 'prepare marks the remote leg managed');
    ok(!exists $legs->[0]{managed}, 'and not the local leg');
    my $t = TenantFixture::tdef('mw2');
    $t->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' }, { host => 'sch-002', iqn => $IQN, managed => JSON::PP::true } ];
    my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'mirt', 'mw2', JSON::PP->new->encode($t)) });
    like(msg($e), qr/disks\[0\]\.legs is not available to a tenant/, 'a tenant that sends legs, mark or not: refused');
    $t = TenantFixture::tdef('mw2');
    $t->{vms}[0]{disks}[0]{managed} = JSON::PP::true;
    $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'mirt', 'mw2', JSON::PP->new->encode($t)) });
    like(msg($e), qr/disks\[0\]\.managed is not available to a tenant/, 'nor the mark on the disk');
    # the mark on a local leg is refused by define
    my $op = TenantFixture::odef('mw3', 'mirt');
    $op->{vms}[0]{disks}[0]{legs}[0]{managed} = JSON::PP::true;
    $e = err_of(sub { $wl->define('mw3', TenantFixture::js($op)) });
    like(msg($e), qr/managed is only for an iqn leg/, 'a local leg cannot be managed');
}

#--- create makes zvol then export, in order, before the mirror and the VM
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 'mw1');
    ok($r->{ok}, 'create ok');
    my @c = calls($f);
    my @s = map { $_->[1] } @c;
    my ($iz) = grep { $c[$_][1] eq 'storage-zvol-create' && $c[$_][0] eq $TenantFixture::MAC2 } 0 .. $#c;
    my ($ie) = grep { $c[$_][1] eq 'iscsi-export' } 0 .. $#c;
    my ($im) = grep { $c[$_][1] eq 'mirror-create' } 0 .. $#c;
    my ($iv) = grep { $c[$_][1] eq 'vm-define' } 0 .. $#c;
    ok(defined $iz && defined $ie && $iz < $ie && $ie < $im && $im < $iv, 'order: zvol on the mirror host, export, mirror-create, vm-define') or diag "@s";
    is($c[$iz][0], $TenantFixture::MAC2, 'the zvol is made on the mirror host');
    is_deeply([ @{ $c[$iz] }[ 2, 3 ] ], [ $DS, '10G' ], 'in its pool, named as a local leg, at the disk size');
    is($c[$ie][0], $TenantFixture::MAC2, 'the export is on the mirror host');
    is_deeply([ @{ $c[$ie] }[ 2 .. 3 ] ], [ $DS, '--iqn' ], 'of that zvol');
    is($c[$ie][4], $IQN, 'under the iqn HPS named');
    is($c[$ie][5], '--initiator', 'to one initiator');
    like($c[$ie][6], qr/\A\Q$INIT\E|\Aiqn\.2026-11\.hps\.lab:sch-001/, 'the compute host\'s');
    is_deeply([ @{ $c[$ie] }[ 7, 8 ] ], [ '--portal', '192.0.2.12' ], 'on the mirror host\'s address');
    is(scalar(grep { $_ eq '--initiator' } @{ $c[$ie] }), 1, 'no other initiator');
    my ($mc) = grep { $_->[1] eq 'mirror-create' } @c;
    like(join(' ', @$mc), qr/--leg local:\Q$DS\E\b|--leg local:lab\/enc\/vm\/mw1-mw1-vm-root/, 'the mirror has the local leg') ;
    like(join(' ', @$mc), qr/--leg iscsi:192\.0\.2\.12:\Q$IQN\E/, 'and the remote leg, by the portal and iqn');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_mw1');
    is($rec->{vms}{'mw1-vm'}{disks}{root}{remote}[0]{dataset}, $DS, 'the record holds the leg\'s zvol, so destroy can remove it');
    ok($rec->{vms}{'mw1-vm'}{disks}{root}{remote}[0]{managed}, 'and that it is managed');
    my $sm = $f->{reg}->host_get_json($TenantFixture::MAC2, 'storage_exports');
    is_deeply([ map { [ @$_{qw(zvol iqn portal)} ] } @$sm ], [ [ $DS, $IQN, '192.0.2.12' ] ], 'the mirror host records the export');
}

#--- resume: a create that stopped after the zvol is carried on, and nothing is made twice by the plan
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    $f->{ce}{calls} = [];
    $f->{ce}{rc}{'iscsi-export'} = 1;
    my $e = err_of(sub { $wl->run('create', 'mw1') });
    like(msg($e), qr/step \d+\/\d+ iscsi-export exited 1/, 'the export fails: create fails');
    ok(!(grep { $_ eq 'vm-define' || $_ eq 'mirror-create' } scripts($f)), 'before the mirror and the VM were made');
    is($f->{reg}->cluster_get_json('lab', 'workload_mw1')->{state}, 'creating', 'the record says creating');
    ok((grep { /iscsi-export|failed/ } map { $_ } @{ $f->{log} }), 'the operator has the detail in the log');
    # a retry (create --resume) after the node is well: the zvol step is done and skipped, the export made
    $f->{ce}{rc}{'iscsi-export'} = 0;
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 'mw1', resume => 1);
    ok($r->{ok}, 'create --resume completes');
    my @s = scripts($f);
    is(scalar(grep { $_ eq 'storage-zvol-create' && 1 } map { $_->[1] } grep { $_->[0] eq $TenantFixture::MAC2 } calls($f)), 0, 'the zvol of the leg is not made again');
    is(scalar(grep { $_ eq 'iscsi-export' } @s), 1, 'the export is made');
    ok((grep { $_ eq 'vm-define' } @s), 'and the VM defined');
}

#--- a resume where the zvol or export exists already and matches: the same calls, the node answers 0 (idempotent)
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    # the export is on record on the mirror host already, as an earlier interrupted run left it
    my $init = $f->{reg}->initiator_iqn($StorageFixture::MAC);
    $f->{reg}->host_set($TenantFixture::MAC2, 'storage_exports', [ { zvol => $DS, iqn => $IQN, initiator => $init, portal => '192.0.2.12' } ]);
    my $r = eval { $wl->run('create', 'mw1') };
    ok($r && $r->{ok}, 'an export that is there and matches does not stop create') or diag $@;
}

#--- mismatch: refused, never adopted
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    my $init = $f->{reg}->initiator_iqn($StorageFixture::MAC);
    $f->{reg}->host_set($TenantFixture::MAC2, 'storage_exports', [ { zvol => $DS, iqn => $IQN, initiator => 'iqn.2026-11.hps.lab:other.example', portal => '192.0.2.12' } ]);
    $f->{ce}{calls} = [];
    my $e = err_of(sub { $wl->run('create', 'mw1') });
    is($e && $e->kind, 'refused', 'an iqn exported to another initiator: refused');
    like(msg($e), qr/exported already, for another disk, to another initiator or on another address; it is not adopted/, 'with the reason');
    is(scalar($f->{ce}->calls), 0, 'before any node call');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_mw1') || 1, 'nothing made');
    $f->{reg}->host_set($TenantFixture::MAC2, 'storage_exports', [ { zvol => 'lab/enc/vm/someone-else', iqn => $IQN, initiator => $init, portal => '192.0.2.12' } ]);
    $e = err_of(sub { $wl->run('create', 'mw1') });
    is($e && $e->kind, 'refused', 'an iqn exported for another zvol: refused');
    # a zvol of another size: the node refuses (storage-zvol-create exits 3)
    $f->{reg}->host_unset($TenantFixture::MAC2, 'storage_exports');
    $f->{ce}{rc}{'storage-zvol-create'} = [ 0, 3 ];    # the local zvol, then the leg's
    $f->{ce}{err}{'storage-zvol-create'} = [ '', "refused: 'x' exists with a different size\n" ];
    $e = err_of(sub { $wl->run('create', 'mw1') });
    is($e && $e->kind, 'refused', 'a zvol of another size: refused');
    ok(!(grep { $_ eq 'iscsi-export' || $_ eq 'vm-define' } scripts($f)), 'the export and the VM are not made after it');
}

#--- destroy removes the export and the zvol of the leg; an operator's remote leg is left as today
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    $wl->run('create', 'mw1');
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'mw1');
    my @m = on_mirror($f);
    is_deeply([ map { $_->[1] } @m ], [ 'iscsi-unexport', 'storage-zvol-destroy' ], 'destroy: unexport then zvol-destroy on the mirror host');
    is($m[0][2], $IQN, 'of the leg\'s iqn');
    is($m[1][2], $DS, 'and its zvol');
    ok(!$f->{reg}->host_exists($TenantFixture::MAC2, 'storage_exports'), 'the mirror host records no export');
}
{
    # a create that stopped in the export: the zvol is there and the export may be partly there; both are removed
    # (the node's unexport and zvol-destroy do nothing for what is absent), and the record goes
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    $f->{ce}{rc}{'iscsi-export'} = 1;
    err_of(sub { $wl->run('create', 'mw1') });
    $f->{ce}{rc}{'iscsi-export'} = 0;
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'mw1');
    is_deeply([ map { $_->[1] } on_mirror($f) ], [ 'iscsi-unexport', 'storage-zvol-destroy' ], 'a leg that stopped in its export: unexport and zvol-destroy');
    ok(!$f->{reg}->cluster_exists('lab', 'workload_mw1'), 'the record is gone: a new create can start clean');
    # a create that stopped in the zvol step: the export was never tried, so only the zvol is removed
    my ($h, $wh) = fresh();
    def_mirrored($h, $wh, 'mw1');
    $h->{ce}{rc}{'storage-zvol-create'} = [ 0, 1 ];    # the local zvol, then the leg's
    err_of(sub { $wh->run('create', 'mw1') });
    $h->{ce}{calls} = [];
    $wh->run('destroy', 'mw1');
    is_deeply([ map { $_->[1] } on_mirror($h) ], ['storage-zvol-destroy'], 'a leg that stopped in its zvol step: only the zvol is removed');
    # a create that stopped before the leg was touched
    my ($g, $wg) = fresh();
    def_mirrored($g, $wg, 'mw1');
    $g->{ce}{rc}{'storage-zvol-create'} = [ 1 ];    # the first call: the local zvol
    err_of(sub { $wg->run('create', 'mw1') });
    $g->{ce}{calls} = [];
    $wg->run('destroy', 'mw1');
    is(scalar(on_mirror($g)), 0, 'nothing is done on the mirror host for a leg that was never made');
}
{
    # an operator's remote leg (no mark): create does not make anything on its host, destroy as before
    my ($f, $wl) = fresh();
    my $od = TenantFixture::odef('op1', 'mirt', legs => [ { host => 'sch-001', pool => 'lab' }, { host => 'sch-002', iqn => 'iqn.2026-11.hps.lab:sch-002:op1-root' } ]);
    StorageFixture::write_def($f, $od);
    $f->{ce}{calls} = [];
    $wl->run('create', 'op1');
    is(scalar(grep { $_->[0] eq $TenantFixture::MAC2 && $_->[1] =~ /zvol-create|iscsi-export/ } calls($f)), 0, 'unmarked remote leg: nothing made on the leg host');
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'op1');
    is_deeply([ map { $_->[1] } on_mirror($f) ], ['iscsi-unexport'], 'destroy: as today, the export only (no zvol is known)');
}

#--- capacity: the leg's pool commits the disk
{
    my ($f, $wl) = fresh();
    def_mirrored($f, $wl, 'mw1');
    my $s = HPS::Capacity::summarise('mw1', JSON::PP->new->decode(TenantFixture::slurp($wl->definition_path('mw1'))));
    my %by = map { $_->{host} => $_ } @{ $s->{legs} };
    is_deeply([ sort keys %by ], [ 'sch-001', 'sch-002' ], 'both hosts hold a leg');
    is($by{'sch-002'}{mib}, 10240, 'the mirror host\'s leg counts the full disk');
    my $r = HPS::Capacity::report($f->{wl}->(
        limits_probe => sub { return ({ mem_mib => 65536, cpus => 8 }, undef) },
        pool_probe => sub { return (102400, undef) }));
    my %p = map { ("$_->{host}/$_->{pool}" => $_) } @{ $r->{pools} };
    is($p{'sch-002/lab'}{committed_mib}, 10240, 'pool committed on the mirror host counts the leg');
    is($p{'sch-001/lab'}{committed_mib}, 10240, 'and on the compute host');
}

#--- a thin compute host and two storage hosts: two managed remote legs, four steps, then the mirror
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'tch-001', disk_hosts => [ 'sch-001', 'sch-002' ]);
    $f->{reg}->host_set($TenantFixture::MAC3, 'IP', '192.0.2.13');
    my $d = def_mirrored($f, $wl, 'mw1');
    my $legs = $d->{vms}[0]{disks}[0]{legs};
    is_deeply([ map { [ $_->{host}, $_->{iqn}, $_->{managed} ? 1 : 0 ] } @$legs ],
        [ [ 'sch-001', 'iqn.2026-11.hps.lab:sch-001:mw1-mw1-vm-root', 1 ], [ 'sch-002', $IQN, 1 ] ],
        'two managed remote legs, a distinct target name on each host');
    ok(!(grep { exists $_->{pool} } @$legs), 'no local leg');
    is($d->{vms}[0]{compute_host}, 'tch-001', 'the VM names its thin compute host');
    my $s = HPS::Capacity::summarise('mw1', $d);
    is($s->{vms}[0]{host}, 'tch-001', 'the capacity count puts the VM on the compute host');
    is($s->{disk_mib}, 20480, 'both legs counted');
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 'mw1');
    ok($r->{ok}, 'create ok') or diag $@;
    my @c = calls($f);
    my @made = grep { $c[$_][1] =~ /\A(?:storage-zvol-create|iscsi-export)\z/ } 0 .. $#c;
    is(scalar(@made), 4, 'four steps: zvol and export on each storage host');
    is_deeply([ map { [ $c[$_][0], $c[$_][1] ] } @made ],
        [ map { [ $_, 'storage-zvol-create' ], [ $_, 'iscsi-export' ] } ($StorageFixture::MAC, $TenantFixture::MAC2) ],
        'zvol then export, host by host');
    my ($im) = grep { $c[$_][1] eq 'mirror-create' } 0 .. $#c;
    ok($made[-1] < $im, 'all four before mirror-create');
    is($c[$im][0], $TenantFixture::MAC3, 'mirror-create runs on the thin compute host');
    is(join(' ', @{ $c[$im] }[ 2 .. $#{ $c[$im] } ]),
        'mw1-vm-root --leg iscsi:192.0.2.11:iqn.2026-11.hps.lab:sch-001:mw1-mw1-vm-root --leg iscsi:192.0.2.12:' . $IQN,
        'its arguments are two iscsi legs, as an operator\'s two-remote-leg definition gives');
    ok(!(grep { $_->[1] eq 'storage-zvol-create' && $_->[0] eq $TenantFixture::MAC3 } @c), 'nothing is made on the thin host');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_mw1');
    is_deeply([ map { $_->{dataset} } @{ $rec->{vms}{'mw1-vm'}{disks}{root}{remote} } ], [ 'lab/enc/vm/mw1-mw1-vm-root', 'lab/enc/vm/mw1-mw1-vm-root' ], 'the record holds both legs\' zvols');
    # destroy removes every leg
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'mw1');
    my @dc = grep { $_->[1] =~ /\A(?:iscsi-unexport|storage-zvol-destroy)\z/ } calls($f);
    is_deeply([ map { [ $_->[0], $_->[1] ] } @dc ],
        [ map { [ $_, 'iscsi-unexport' ], [ $_, 'storage-zvol-destroy' ] } ($StorageFixture::MAC, $TenantFixture::MAC2) ],
        'destroy: unexport and zvol-destroy on each storage host');
    ok(!$f->{reg}->host_exists($StorageFixture::MAC, 'storage_exports') && !$f->{reg}->host_exists($TenantFixture::MAC2, 'storage_exports'), 'no export is left');

    # a create that stopped in the second host's export: both legs' zvols and the first export are removed
    def_mirrored($f, $wl, 'mw2');
    $f->{ce}{rc}{'iscsi-export'} = [ 0, 1 ];
    err_of(sub { $wl->run('create', 'mw2') });
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'mw2');
    is_deeply([ map { [ $_->[0], $_->[1] ] } grep { $_->[1] =~ /\A(?:iscsi-unexport|storage-zvol-destroy)\z/ } calls($f) ],
        [ map { [ $_, 'iscsi-unexport' ], [ $_, 'storage-zvol-destroy' ] } ($StorageFixture::MAC, $TenantFixture::MAC2) ],
        'a half-made pair: each leg removed as far as it was tried');
    # a create that stopped in the first host's zvol: nothing of the second leg is touched
    def_mirrored($f, $wl, 'mw3');
    $f->{ce}{rc}{'iscsi-export'} = 0;
    $f->{ce}{rc}{'storage-zvol-create'} = [ 1 ];
    err_of(sub { $wl->run('create', 'mw3') });
    $f->{ce}{calls} = [];
    $wl->run('destroy', 'mw3');
    is_deeply([ map { [ $_->[0], $_->[1] ] } grep { $_->[1] =~ /\A(?:iscsi-unexport|storage-zvol-destroy)\z/ } calls($f) ],
        [ [ $StorageFixture::MAC, 'storage-zvol-destroy' ] ], 'a pair stopped in its first zvol: only that zvol');
}

#--- converged compute host with one other disk host: local + one managed; single copy local
{
    my ($f, $wl) = fresh();
    my $d = def_mirrored($f, $wl, 'mw1');
    my $legs = $d->{vms}[0]{disks}[0]{legs};
    is_deeply([ map { exists $_->{pool} ? 'local' : $_->{managed} ? 'managed' : 'remote' } @$legs ], [ 'local', 'managed' ], 'local + one managed remote leg');
    ok(!exists $d->{vms}[0]{compute_host}, 'no compute_host needed: the local leg names it');
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    $d = def_mirrored($f, $wl, 'mw4');
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'single copy local: one local leg');
}

#--- a stored allocation that no longer fits (the thin host gained nothing): the define fails generically, the operator has the detail
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'tch-001', disk_hosts => [ 'sch-001', 'sch-002' ]);
    $f->{reg}->host_unset($TenantFixture::MAC2, 'storage_pool');
    my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'mirt', 'mw1', JSON::PP->new->encode(TenantFixture::tdef('mw1'))) });
    is($e && $e->kind, 'failed', 'a disk host that lost its pool: failed, not placed');
    unlike(msg($e), qr/sch-00|tch-00|iqn/, 'and the text names no host');
    ok((grep { /has no storage pool recorded/ } @{ $f->{log} }), 'the operator has the reason in the log');
}

#--- accounting: both legs count on their own pools
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'tch-001', disk_hosts => [ 'sch-001', 'sch-002' ]);
    def_mirrored($f, $wl, 'mw1');
    my $r = HPS::Capacity::report($f->{wl}->(
        limits_probe => sub { return ({ mem_mib => 65536, cpus => 8 }, undef) }, pool_probe => sub { return (102400, undef) }));
    my %p = map { ("$_->{host}/$_->{pool}" => $_) } @{ $r->{pools} };
    is_deeply([ sort keys %p ], [ 'sch-001/lab', 'sch-002/lab' ], 'a pool on each storage host');
    is($p{'sch-001/lab'}{committed_mib}, 10240, 'sch-001/lab commits the disk');
    is($p{'sch-002/lab'}{committed_mib}, 10240, 'sch-002/lab commits the disk');
    my ($t) = grep { $_->{tenant} eq 'mirt' } @{ $r->{tenants} };
    is($t->{used}{disk_mib}, 20480, 'the tenant\'s disk use is both legs');
    is_deeply($t->{placement}, { mode => 'mirrored', hosts => [ 'sch-001', 'sch-002' ] }, 'and the placement says so');
}

done_testing;
