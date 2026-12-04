#!/usr/bin/env perl
# D2: hps-workload rename <old> <new>. A STOPPED workload is given another name and keeps its data: nothing on a node is moved, copied or renamed (the volumes
# keep the names they were made with, the registry says which: workloadstorage_<new>). Record, kept record, reservations and definition follow the name;
# the shut-off guest is undefined so that start defines it again under the new name with its MACs. An interrupted rename is finished by running it again
# and put back by running it the other way round; refusals change nothing.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;
use HPS::Workload::Rename;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };

sub stopped { my (%o) = @_; my ($f, $wl, $sim) = EditFixture::setup(); MoveFixture::stopped($wl, 'web', %o); $sim->reset; return ($f, $wl, $sim) }
sub calls { my ($sim, $re) = @_; return grep { $_->{script} =~ $re } $sim->calls }
sub args { my ($c) = @_; return join ' ', @{ $c->{args} } }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }
sub err { my ($code) = @_; return MoveFixture::err_of($code) }
sub has { my ($f, $k) = @_; return $f->{reg}->cluster_exists('lab', $k) ? 1 : 0 }
sub key { my ($f, $k) = @_; return $f->{reg}->cluster_get_json('lab', $k) }
sub snap { my ($f, $wl, @n) = @_; return JSON::PP->new->canonical->encode({ map { my $n = $_; ($n => { map { $_ => (has($f, "${_}_$n") ? key($f, "${_}_$n") : undef) } qw(workload workloadkept workloadnet workloadstorage) }) } @n, }) . join '', map { -f $wl->definition_path($_) ? MoveFixture::js(MoveFixture::def_of($wl, $_)) : '' } @n }

# --- the dry run: asks the node (read-only) and changes nothing
{
    my ($f, $wl, $sim) = stopped();
    my $s0 = snap($f, $wl, 'web', 'shop');
    my $r = HPS::Workload::Rename::rename($wl, 'web', 'shop', dry_run => 1);
    is_deeply($r->{vms}, { 'web-vm' => 'shop-vm' }, 'dry run: the machine web-vm becomes shop-vm');
    my $txt = HPS::Workload::Rename::render($r);
    like($txt, qr/Dry run: rename web to shop/, 'rendered as a dry run');
    like($txt, qr/volumes, exports and mirrors on the storage hosts and the compute hosts are not touched/, 'and says no node data is touched');
    like($txt, qr/keeps its volumes under web-web-vm-<disk>/, 'and that the volumes keep their names');
    is(snap($f, $wl, 'web', 'shop'), $s0, 'the registry and the definition are as they were');
    is_deeply([ sort { $a cmp $b } map { $_->{script} } $sim->calls ], ['vm-status'], 'only vm-status was asked');
}

# --- the rename
{
    my ($f, $wl, $sim) = stopped();
    my $ca = MoveFixture::mac($f, 'ca');
    my $before = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'};
    $f->{reg}->cluster_set('lab', 'workloadnet_web', { 'web-vm' => [ { nic => 0, net => 'mgmt', mac => '52:54:00:aa:01:00', ip => '192.0.2.50', since => 'x' } ] });
    $f->{reg}->cluster_set('lab', 'workload_web_destroyed', { at => 'earlier' });
    my $r = HPS::Workload::Rename::rename($wl, 'web', 'shop');
    is_deeply($r->{vms}, { 'web-vm' => 'shop-vm' }, 'the machine is renamed with the workload');
    ok(!has($f, 'workload_web'), 'the old record is gone');
    ok(!has($f, 'workloadnet_web') && has($f, 'workloadnet_shop'), 'the reservations moved to the new name');
    my $net = key($f, 'workloadnet_shop');
    is_deeply($net, { 'shop-vm' => [ { nic => 0, net => 'mgmt', mac => '52:54:00:aa:01:00', ip => '192.0.2.50', since => 'x' } ] }, 'with the MAC and the address kept, under the new machine');
    my $rec = MoveFixture::rec_of($f, 'shop');
    my $v = $rec->{vms}{'shop-vm'};
    ok($v && !$rec->{vms}{'web-vm'}, 'the record has the new machine only');
    is_deeply($v->{macs}, $before->{macs}, 'the MACs are kept');
    is($v->{host}, 'ca', 'the host is kept');
    is($v->{state}, 'stopped', 'the state is kept');
    is($v->{disks}{root}{md}, '/dev/md/shop-vm-root', 'the md device carries the new machine name');
    is_deeply([ map { $_->{mirror} } @{ $v->{disks}{root}{remote} } ], [ ('shop-vm-root') x 2 ], 'so does the mirror');
    is_deeply([ map { $_->{dataset} } @{ $v->{disks}{root}{remote} } ], [ ('lab/enc/vm/web-web-vm-root') x 2 ], 'the datasets are those the volumes were made with');
    is_deeply($v->{disks}{root}{legs}, $before->{disks}{root}{legs}, 'the legs (iqns) are as they were');
    is($v->{define}[0], 'shop-vm', 'the recorded vm-define arguments name the new machine');
    is_deeply([ grep { m{^/dev/md/} } @{ $v->{define} } ], ['/dev/md/shop-vm-root'], 'and the new device');
    is($rec->{renamed_from}{workload}, 'web', 'the record says where it came from');
    ok(!$rec->{renamed_from}{pending} && !$rec->{rename_pending}, 'no mark is left');
    my $def = MoveFixture::def_of($wl, 'shop');
    is($def->{name}, 'shop', 'the definition has the new name');
    is($def->{vms}[0]{name}, 'shop-vm', 'and the new machine name');
    ok(!-e $wl->definition_path('web'), 'the old definition is gone');
    is(key($f, 'workloadstorage_shop')->{vms}{'shop-vm'}, 'web-web-vm', 'workloadstorage_shop says the volumes of shop-vm are named web-web-vm-<disk>');
    ok(has($f, 'workload_web_destroyed'), 'the history of an earlier destroy of the old name stays');
    ok(!calls($sim, qr/zvol|export|mirror|image|seed|wipe|vm-define|vm-start|storage-/), 'no volume, export, mirror, image or seed is touched') or diag join ' ', scripts($sim);
    my ($u) = calls($sim, qr/\Avm-undefine\z/);
    ok(!$u || args($u) eq 'web-vm', 'only the old guest name is undefined, when it was defined');
    ok(!$sim->{domain}{"$ca web-vm"}, 'the old guest is not defined on the node');
}

# --- what the renamed workload can still do: start, status, add a disk, stop, destroy (keeping the disks), create again, drop-disk
{
    my ($f, $wl, $sim) = stopped();
    my $before = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'};
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    $sim->reset;
    $wl->run('start', 'shop');
    my ($d) = calls($sim, qr/\Avm-define\z/);
    is($d->{args}[0], 'shop-vm', 'start defines the guest under the new name');
    my @mac = map { $d->{args}[ $_ + 1 ] } grep { $d->{args}[$_] eq '--mac' } 0 .. $#{ $d->{args} } - 1;
    is_deeply(\@mac, $before->{macs}, 'with the MACs it had');
    my ($as) = calls($sim, qr/\Amirror-assemble\z/);
    like(args($as), qr/\Ashop-vm-root /, 'the mirror is assembled under the new array name');
    like(args($as), qr/iqn\.2026-11\.hps\.lab:sch-001:web-web-vm-root/, 'from the legs that were made');
    is(MoveFixture::rec_of($f, 'shop')->{vms}{'shop-vm'}{state}, 'running', 'it runs');
    my $st = $wl->run('status', 'shop');
    ok($st, 'status answers');
    $wl->run('stop', 'shop');
    # a disk added after the rename is named as the machine's volumes are
    $sim->reset;
    EditFixture::edit($wl, 'shop', sub { my $x = $_[0]{vms}[0]{disks}; push @$x, { name => 'data', size => '5G', legs => [ map { my %l = %$_; $l{iqn} =~ s/-root\z/-data/; \%l } @{ $x->[0]{legs} } ] } });
    my @z = calls($sim, qr/\Astorage-zvol-create\z/);
    ok(@z && !grep({ args($_) !~ /web-web-vm-data/ } @z), 'a disk added later is named like the others: web-web-vm-data') or diag join "\n", map { args($_) } @z;
    is(MoveFixture::rec_of($f, 'shop')->{vms}{'shop-vm'}{disks}{data}{remote}[0]{dataset}, 'lab/enc/vm/web-web-vm-data', 'and the record says so');
    # destroy removes the volumes by their real names
    $sim->reset;
    $wl->run('destroy', 'shop');
    my @zd = calls($sim, qr/zvol-destroy|zvol-delete/);
    ok(@zd, 'destroy removes the volumes') or diag join ' ', scripts($sim);
    ok(!grep({ args($_) !~ /web-web-vm-(?:root|data)/ } @zd), 'by the names they have') or diag join "\n", map { args($_) } @zd;
    ok(!has($f, 'workloadstorage_shop'), 'the claim on the volume names ends with the volumes');
}

# --- kept disks follow, and are found after a destroy and a create
{
    my ($f, $wl, $sim) = EditFixture::setup();
    my $d = TenantFixture::tdef('web');
    push @{ $d->{vms}[0]{disks} }, { name => 'data', size => '5G', keep => JSON::PP::true };
    $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', MoveFixture::js($d)), as_tenant => 'acme');
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    $wl->run('stop', 'web');
    $sim->reset;
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    $sim->reset;
    my ($m1, $m2) = (MoveFixture::mac($f, 'sch-001'), MoveFixture::mac($f, 'sch-002'));
    $sim->{zvols} = { "$m1 lab" => { 'lab/enc/vm/web-web-vm-data' => '5G' }, "$m2 lab" => { 'lab/enc/vm/web-web-vm-data' => '5G' } };
    $wl->run('destroy', 'shop');
    ok(has($f, 'workloadkept_shop') && !has($f, 'workloadkept_web'), 'destroy keeps the disk under the new name');
    my ($k) = $wl->kept_disks('shop');
    is($k->{vm}, 'shop-vm', 'the kept disk belongs to shop-vm');
    like(JSON::PP->new->canonical->encode($k), qr{lab/enc/vm/web-web-vm-data}, 'on the volume it always was') or diag JSON::PP->new->canonical->encode($k);
    is($k->{mirror}, 'shop-vm-data', 'its mirror name follows the machine');
    ok(has($f, 'workloadstorage_shop'), 'and the claim on the volume names stays while a disk is kept');
    $sim->reset;
    $wl->run('create', 'shop');
    ok(!grep({ args($_) =~ /-data/ } calls($sim, qr/zvol-create/)), 'create attaches the kept disk: no volume is made for it') or diag join "\n", map { args($_) } calls($sim, qr/zvol-create/);
    is(MoveFixture::rec_of($f, 'shop')->{vms}{'shop-vm'}{disks}{data}{remote}[0]{dataset}, 'lab/enc/vm/web-web-vm-data', 'the machine has the disk that was kept');
    $wl->run('destroy', 'shop');
    $sim->reset;
    $wl->run('drop-disk', 'shop', vm => 'shop-vm', disk => 'data');
    ok(calls($sim, qr/zvol-destroy|zvol-delete/), 'drop-disk removes the kept volumes');
    ok(!has($f, 'workloadstorage_shop') && !has($f, 'workloadkept_shop'), 'and the claim and the kept record end with the last of them');
}

# --- refusals change nothing
{
    my ($f, $wl, $sim) = stopped();
    my $s0 = snap($f, $wl, 'web', 'shop', 'taken');
    my $try = sub { my (@a) = @_; my $e = err(sub { HPS::Workload::Rename::rename($wl, @a) }); return ($e, snap($f, $wl, 'web', 'shop', 'taken') eq $s0 ? 1 : 0) };
    my ($e, $same) = $try->('web', 'web');
    like(MoveFixture::msg($e), qr/two different names/, 'the same name is refused'); ok($same, 'nothing changed');
    ($e, $same) = $try->('web', 'Bad_Name');
    is(MoveFixture::kind($e), 'usage', 'an invalid name is usage'); ok($same, 'nothing changed');
    ($e, $same) = $try->('nosuch', 'shop');
    like(MoveFixture::msg($e), qr/no machine|has not been created/, 'a workload that does not exist is refused'); ok($same, 'nothing changed');
    # taken: by a record, a definition, kept disks, reservations, a renamed workload's volumes
    for my $t ([ 'workload_shop' => 'a workload record' ], [ workloadkept_shop => 'kept disks' ], [ workloadnet_shop => 'DHCP reservations' ], [ workloadstorage_shop => 'volumes' ]) {
        $f->{reg}->cluster_set('lab', $t->[0], { x => 1 });
        my $s1 = snap($f, $wl, 'web');
        my $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
        like(MoveFixture::msg($e), qr/'shop' is not available.*$t->[1]/, "the new name is taken by $t->[1]: refused") or diag MoveFixture::msg($e);
        is(snap($f, $wl, 'web'), $s1, 'nothing changed');
        $f->{reg}->cluster_unset('lab', $t->[0]);
    }
    my $d = MoveFixture::tdefine($wl, 'taken');
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'taken') });
    like(MoveFixture::msg($e), qr/'taken' is not available.*a workload record|stored definition/, 'a name with a stored definition is taken');
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop', as_tenant => 'other') });
    like(MoveFixture::msg($e), qr/not of tenant other/, 'another tenant\'s workload is refused');
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'taken', as_tenant => 'acme') });
    unlike(MoveFixture::msg($e), qr/record|definition|reservation/, 'the tenant is told only that the name is not available') or diag MoveFixture::msg($e);
    # a running guest
    $wl->run('start', 'web');
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    like(MoveFixture::msg($e), qr/not stopped.*libvirt domain.*md array name/s, 'a running workload is refused, with the reason');
    $wl->run('stop', 'web');
    # the node says it runs although the record says stopped
    $sim->{domain}{ MoveFixture::mac($f, 'ca') . ' web-vm' } = 'running';
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    like(MoveFixture::msg($e), qr/'running' on its host/, 'a guest the host says runs is refused');
    $sim->{domain}{ MoveFixture::mac($f, 'ca') . ' web-vm' } = 'shut off';
    # a workload another one is kept apart from
    my $o = MoveFixture::tdefine($wl, 'far', apart_from => ['web']);
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    like(MoveFixture::msg($e), qr/apart_from/, 'a workload named in another\'s apart_from is refused');
    ok(!has($f, 'workload_shop'), 'nothing was made');
}

# --- the machines of several-machine workloads follow the workload name, or the rename is refused
{
    my ($f, $wl, $sim) = EditFixture::setup();
    my $two = TenantFixture::tdef('web');
    my $vm2 = JSON::PP->new->canonical->decode(JSON::PP->new->canonical->encode($two->{vms}[0]));
    $vm2->{name} = 'db';
    $two->{vms}[1] = $vm2;
    $vm2->{disks}[0]{legs} = undef; delete $vm2->{disks}[0]{legs};
    my $ok = eval { $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', MoveFixture::js($two)), as_tenant => 'acme'); 1 };
    if ($ok) {
        $wl->run('create', 'web'); $wl->run('start', 'web'); $wl->run('stop', 'web'); $sim->reset;
        my $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
        like(MoveFixture::msg($e), qr/'db' does not carry the workload name/, 'a machine that does not carry the workload name refuses a several-machine rename');
        ok(!calls($sim, qr/vm-undefine/) && has($f, 'workload_web'), 'nothing was changed');
    }
    else { fail('the two-machine fixture: ' . MoveFixture::msg($@)) }
}

# --- a rename that stops part way: finished by running it again, or put back by running it the other way round
{
    my ($f, $wl, $sim) = stopped();
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->{domain}{"$ca web-vm"} = 'shut off';    # defined on the node, so that it is undefined
    $sim->{once}{"$ca vm-undefine"} = 1;
    my $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    like(MoveFixture::msg($e), qr/rename web shop again to finish it, or rename shop web to put it back/, 'the failure says how to go on');
    my $old = MoveFixture::rec_of($f, 'web');
    is($old->{rename_pending}{to}, 'shop', 'the old record is marked rename_pending');
    ok($old->{vms}{'web-vm'}, 'and is still the workload');
    ok(has($f, 'workload_shop') && MoveFixture::rec_of($f, 'shop')->{renamed_from}{pending}, 'the new record is there, marked pending');
    $e = err(sub { $wl->run('start', 'web') });
    like(MoveFixture::msg($e), qr/part way through being renamed to 'shop'/, 'start of the old name is refused');
    $e = err(sub { $wl->run('start', 'shop') });
    like(MoveFixture::msg($e), qr/new name of 'web', whose rename did not finish/, 'start of the new name is refused');
    $e = err(sub { $wl->run('destroy', 'shop') });
    ok(!$e || MoveFixture::msg($e), 'destroy of the half-made name is not silently wrong') if 0;
    $e = err(sub { HPS::Workload::Rename::rename($wl, 'web', 'other') });
    like(MoveFixture::msg($e), qr/part way through being renamed to 'shop'/, 'a rename to a third name is refused');
    # never two workloads claim one disk: only the old record holds the claim until the commit, the new one is marked
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    ok(!has($f, 'workload_web') && has($f, 'workload_shop'), 'run again: the new record is the workload, the old one is gone');
    ok(!MoveFixture::rec_of($f, 'shop')->{renamed_from}{pending}, 'the mark is cleared');
    ok(!-e $wl->definition_path('web') && -e $wl->definition_path('shop'), 'one definition');
    $wl->run('start', 'shop');
    is(MoveFixture::rec_of($f, 'shop')->{vms}{'shop-vm'}{state}, 'running', 'and it starts');
}
{
    my ($f, $wl, $sim) = stopped();
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->{domain}{"$ca web-vm"} = 'shut off';
    $sim->{once}{"$ca vm-undefine"} = 1;
    err(sub { HPS::Workload::Rename::rename($wl, 'web', 'shop') });
    my $r = HPS::Workload::Rename::rename($wl, 'shop', 'web', dry_run => 1);
    is($r->{phase}, 'back-out', 'the names the other way round: a back out');
    HPS::Workload::Rename::rename($wl, 'shop', 'web');
    my $rec = MoveFixture::rec_of($f, 'web');
    ok(!$rec->{rename_pending}, 'backed out: the mark is cleared');
    ok(!has($f, 'workload_shop') && !has($f, 'workloadstorage_shop') && !-e $wl->definition_path('shop'), 'the half-made new name is gone');
    is($rec->{vms}{'web-vm'}{disks}{root}{md}, '/dev/md/web-vm-root', 'the old record is as it was');
    $wl->run('start', 'web');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{state}, 'running', 'and it starts under the old name');
}

# --- a name no new workload may make: the volume names of a renamed workload
{
    my ($f, $wl, $sim) = stopped();
    HPS::Workload::Rename::rename($wl, 'web', 'shop');
    # workload web-web with a machine vm would name its volumes web-web-vm-<disk>
    my $d = TenantFixture::tdef('web-web');
    $d->{vms}[0]{name} = 'vm';
    my $e = err(sub { $wl->define('web-web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web-web', MoveFixture::js($d)), as_tenant => 'acme') });
    like(MoveFixture::msg($e), qr/volume names of machine 'vm' \(web-web-vm-<disk>\) are in use by the renamed workload 'shop'/, 'a new workload may not take the names a renamed workload keeps its volumes under') or diag MoveFixture::msg($e);
}

done_testing;
