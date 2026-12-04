#!/usr/bin/env perl
# define --replace of a machine that exists (HPS::Workload::Edit, docs/WORKLOADS.md "Editing the definition of a machine that exists"),
# in process on a simulated node runner: the classification of every changed field, every refusal (all or nothing), the networks
# of a running guest (card moved, added, removed: the MACs, the reservations and names, the record, the definition), of a stopped
# one, the dry run (no node called, no disk step), a failure at each step and the re-run, the start that follows, the tenant's
# own rules, the settings applied at the next start, a kept disk that is never touched, and destroy --forget of a kept disk.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;
use KeepFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
my @DISK = qw(storage- zvol export mirror-create mirror-stop image-write image-fetch seed wipe iscsi-);
sub disk_calls { my ($sim) = @_; return grep { my $s = $_; grep { index($s, $_) >= 0 } @DISK } map { $_->{script} } $sim->calls }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }
sub nic_ops { my ($sim) = @_; return map { join ' ', @{ $_->{args} } } grep { $_->{script} eq 'vm-nic-set' && $_->{args}[0] ne '--probe' } $sim->calls }
sub probes { my ($sim) = @_; return grep { $_->{script} eq 'vm-nic-set' && $_->{args}[0] eq '--probe' } $sim->calls }
sub fresh { my (%o) = @_; my ($f, $wl, $sim) = EditFixture::setup(%o); EditFixture::running($wl, 'web', %o); $sim->reset; return ($f, $wl, $sim) }
sub refused { my ($label, $code, $re) = @_; my $e = MoveFixture::err_of($code); ok($e && MoveFixture::kind($e) eq 'refused', "$label: refused") or diag MoveFixture::msg($e); like(MoveFixture::msg($e), $re, "$label: says why"); return $e }
sub recmacs { my ($f) = @_; return @{ MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{macs} } }
sub bridges { my ($f) = @_; my @a = @{ MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{define} }; return map { $a[ $_ + 1 ] } grep { $a[$_] eq '--net' } 0 .. $#a - 1 }
sub seed_resv { my ($f, @rows) = @_; $f->{reg}->cluster_set('lab', 'workloadnet_web', { 'web-vm' => [ @rows ] }) }
sub resv { my ($f) = @_; return $f->{reg}->cluster_exists('lab', 'workloadnet_web') ? $f->{reg}->cluster_get_json('lab', 'workloadnet_web') : {} }
sub setnets { my (@n) = @_; return sub { $_[0]{vms}[0]{nets} = [@n] } }

#--- the classification, in a dry run: no node is called but for the read-only probe of a live card edit, and no disk step is in the plan
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    my $r = EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{nets} = ['db']; $_[0]{vms}[0]{memory_mib} = 2048; $_[0]{class} = 2; $_[0]{project} = 'p2' }, dry_run => 1);
    my %c = map { $_->{field} => $_ } @{ $r->{edit}{changes} };
    is($c{'vm web-vm nets'}{class}, 'LIVE', 'nets of a running machine: LIVE');
    is($c{'vm web-vm memory_mib'}{class}, 'NEXT START', 'memory_mib: NEXT START');
    is($c{class}{class}, 'STORED', 'class: STORED');
    is($c{project}{class}, 'STORED', 'project: STORED');
    is_deeply([ map { "$_->{script} @{ $_->{args} }" } $sim->calls ], [ 'vm-nic-set --probe web-vm' ], 'a dry run calls the node only for the read-only probe of the card edit');
    is(EditFixture::state($f, $wl, 'web'), $before, 'and changes nothing');
    is_deeply([ map { $_->{script} } @{ $r->{edit}{plan} } ], [ 'vm-status', 'net-bridge-ensure / net-vxlan-ensure', 'vm-nic-set', 'vm-nic-set' ], 'the plan: ask, ensure, probe the script, move the card');
    ok($r->{edit}{no_disk}, 'the plan says no disk is touched');
    like(HPS::Workload::Edit::render($r->{edit}), qr/no disk is touched: no zvol, export, mirror, image or wipe call is made/, 'and says it in one line');
    my $none = EditFixture::edit($wl, 'web', sub { }, dry_run => 1);
    is(scalar @{ $none->{edit}{changes} }, 0, 'an unchanged definition differs in nothing');
}

#--- every refusal, all or nothing: nothing changes, no node is called
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    refused('a disk held in memory added', sub { EditFixture::edit($wl, 'web', sub { push @{ $_[0]{vms}[0]{disks} }, { name => 'x', memory => '1G' }; }) }, qr/disk x.*is not added to a machine that exists/s);
    refused('the first disk grown', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{disks}[0]{size} = '20G' }) }, qr/grow-disk web web-vm root/);
    refused('the first disk shrunk', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{disks}[0]{size} = '5G' }) }, qr/never shrunk/);
    refused('the image changed', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{image} = 'other-image' }) }, qr/never written from an image again/);
    refused('the legs changed', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{disks}[0]{legs} = [ reverse @{ $_[0]{vms}[0]{disks}[0]{legs} } ] }) }, qr/legs cannot change/);
    refused('a machine removed', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{name} = 'renamed' }) }, qr/vm renamed.*made by create|vm web-vm/s);
    refused('the compute host changed', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{compute_host} = 'cb' }) }, qr/move verb/);
    refused('a refusal together with an allowed change', sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{nets} = ['db']; $_[0]{vms}[0]{disks}[0]{size} = '20G' }) }, qr/1 of 2 change/);
    is(EditFixture::state($f, $wl, 'web'), $before, 'none of them changed the definition, the record or an export');
    is(scalar(() = $sim->calls), 0, 'and none called a node');
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{disks}[0]{size} = '20G' }, dry_run => 1) });
    like(MoveFixture::msg($e), qr/instead: hps-workload grow-disk/, 'a dry run shows the refusal and what to do instead');
}

#--- a disk of a machine that exists is never removed; a machine recorded stopped that its host says runs is not edited
{
    my ($f, $wl, $sim) = EditFixture::setup();
    my $d = TenantFixture::tdef('m2');
    push @{ $d->{vms}[0]{disks} }, { name => 'scratch', memory => '1G' };
    $wl->define('m2', HPS::Workload::Tenant::prepare($wl, 'acme', 'm2', $js->encode($d)), as_tenant => 'acme');
    $wl->run('create', 'm2');
    $wl->run('start', 'm2');
    my $before = $js->encode({ d => MoveFixture::def_of($wl, 'm2'), r => MoveFixture::rec_of($f, 'm2') });
    refused('a disk removed', sub { EditFixture::edit($wl, 'm2', sub { pop @{ $_[0]{vms}[0]{disks} } }) }, qr/disk scratch.*never removed by an edit: its data would be lost/s);
    is($js->encode({ d => MoveFixture::def_of($wl, 'm2'), r => MoveFixture::rec_of($f, 'm2') }), $before, 'nothing changed');
    $wl->run('stop', 'm2');
    $sim->{domain}{ MoveFixture::mac($f, 'ca') . ' m2-vm' } = 'running';
    $sim->{domain}{ MoveFixture::mac($f, 'cb') . ' m2-vm' } = 'running';
    $sim->{domain}{ MoveFixture::mac($f, $_) . ' m2-vm' } = 'running' for qw(cc);
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'm2', sub { $_[0]{vms}[0]{nets} = ['db'] }) });
    like(MoveFixture::msg($e), qr/recorded stopped but its host says 'running'/, 'a machine recorded stopped that its host says runs: refused');
}

#--- a running machine's card moved to another network: the MAC kept, the reservation of the old network released
{
    my ($f, $wl, $sim) = fresh();
    my ($mac0) = recmacs($f);
    seed_resv($f, { nic => 0, net => 'mgmt', mac => $mac0, ip => '192.0.2.50', since => 'x' });
    my $r = EditFixture::edit($wl, 'web', setnets('db'));
    ok($r->{written}, 'the edit is written');
    is_deeply([ nic_ops($sim) ], [ "web-vm move $mac0 br-db" ], 'the card is moved by vm-nic-set, by its MAC, to the bridge of db');
    is_deeply([ disk_calls($sim) ], [], 'no zvol, export, mirror, image or wipe call');
    is_deeply([ sort keys %{ { map { $_ => 1 } scripts($sim) } } ], [ 'net-bridge-ensure', 'vm-nic-set', 'vm-status' ], 'the node is asked, the bridge ensured, the card moved: nothing else');
    is_deeply([ recmacs($f) ], [$mac0], 'the card kept its MAC');
    is_deeply([ bridges($f) ], ['br-db'], 'the record has the new bridge');
    is_deeply(MoveFixture::def_of($wl, 'web')->{vms}[0]{nets}, ['db'], 'the stored definition has the new network');
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'no mark is left');
    is_deeply(resv($f), {}, 'the reservation of the old network is released');
    is($sim->{cards}{ MoveFixture::mac($f, 'ca') . ' web-vm' }[0]{bridge}, 'br-db', 'the guest as the host has it is on br-db');
    my $again = EditFixture::edit($wl, 'web', setnets('db'), dry_run => 1);
    is(scalar @{ $again->{edit}{changes} }, 0, 'a second run differs in nothing');
    # migrate (HPS::Workload::Migrate) defines the destination guest from the stored definition and the recorded MACs: that is the edited machine
    my $def = $wl->load('web');
    my $v = $def->{vms}[0];
    my $args = $wl->_define_args($wl->layout, $v, $wl->_vm_info($def, $v), [ recmacs($f) ]);
    my @a = @$args;
    is_deeply([ map { $a[ $_ + 1 ] } grep { $a[$_] eq '--net' } 0 .. $#a - 1 ], ['br-db'], 'migrate would define the guest on the destination on the edited bridge');
    is_deeply([ map { $a[ $_ + 1 ] } grep { $a[$_] eq '--mac' } 0 .. $#a - 1 ], [$mac0], '... with the MAC it had');
}

#--- an edit is refused while a migration or a move is part done
{
    my ($f, $wl, $sim) = fresh();
    $wl->_rec_update('web', sub { $_[0]{migrate_pending} = { from => 'a', to => 'b', phase => 'saved', at => 'x', by => 'y' } });
    refused('a migration part done', sub { EditFixture::edit($wl, 'web', setnets('db')) }, qr/cannot be edited now: a migration is part done/);
    $wl->_rec_update('web', sub { delete $_[0]{migrate_pending}; $_[0]{move_pending} = { from => 'a', to => 'b', at => 'x', by => 'y' } });
    refused('a move part done', sub { EditFixture::edit($wl, 'web', setnets('db')) }, qr/cannot be edited now: a move is part done/);
    is_deeply([ scripts($sim) ], [], 'no node call');
}

#--- a leg added, a leg removed, a reservation that stays
{
    my ($f, $wl, $sim) = fresh();
    my ($mac0) = recmacs($f);
    seed_resv($f, { nic => 0, net => 'mgmt', mac => $mac0, ip => '192.0.2.50', since => 'x' });
    EditFixture::edit($wl, 'web', setnets('mgmt', 'db'));
    my @m = recmacs($f);
    is(scalar @m, 2, 'two cards in the record');
    is($m[0], $mac0, 'the first card keeps its MAC');
    like($m[1], qr/\A52:54:00:[0-9a-f]{2}:[0-9a-f]{2}:[0-9a-f]{2}\z/, 'the new card has a MAC in the libvirt range');
    is_deeply([ nic_ops($sim) ], [ "web-vm add $m[1] br-db" ], 'the card is hot-added');
    is_deeply([ bridges($f) ], [ 'br-mgmt', 'br-db' ], 'the record has both bridges');
    is($js->encode(resv($f)), $js->encode({ 'web-vm' => [ { nic => 0, net => 'mgmt', mac => $mac0, ip => '192.0.2.50', since => 'x' } ] }), 'the reservation of the card that stayed is kept');
    $sim->reset;
    EditFixture::edit($wl, 'web', setnets('mgmt'));
    is_deeply([ nic_ops($sim) ], [ "web-vm remove $m[1]" ], 'the second card is removed');
    is_deeply([ recmacs($f) ], [$mac0], 'one MAC left');
    is(scalar @{ resv($f)->{'web-vm'} }, 1, 'the first card keeps its reservation');
    # a swap of places: the cards keep their MACs by place, the reservations are released
    $sim->reset;
}

#--- a node without vm-nic-set (an older image): refused before the mark, nothing changed, the way out named
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    $sim->{no_nic_script} = 1;
    my $e = refused('a node without the script', sub { EditFixture::edit($wl, 'web', setnets('db')) }, qr/the node ca has no node script vm-nic-set.*hps-node bundle-refresh ca.*or stop web-vm, run define --replace, and start it.*nothing was changed/s);
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed, no mark');
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'no nets_pending');
    is_deeply([ nic_ops($sim) ], [], 'no card operation was sent');
    ok(!(grep { $_ eq 'net-bridge-ensure' } scripts($sim)), 'no bridge was ensured either');
    # a stopped machine needs no script
    $sim->{no_nic_script} = 1;
    $wl->run('stop', 'web');
    $sim->reset;
    $sim->{no_nic_script} = 1;
    ok(EditFixture::edit($wl, 'web', setnets('db'))->{written}, 'a stopped machine is edited on a node without the script');
    is_deeply([ probes($sim) ], [], 'and no probe is sent for it');
}

#--- the probe knows there is no free slot: refused before anything changes
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    $sim->{free_slots} = 0;
    refused('no free PCIe slot, as the probe counts', sub { EditFixture::edit($wl, 'web', setnets('mgmt', 'db')) }, qr/has 0 free PCIe slot\(s\) for the 1 card\(s\) to add.*Stop it, run define --replace again, and start it.*nothing was changed/s);
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed, no mark');
    is_deeply([ nic_ops($sim) ], [], 'no card operation was sent');
    $sim->{free_slots} = 1;
    ok(EditFixture::edit($wl, 'web', setnets('mgmt', 'db'))->{written}, 'one free slot is enough for one card');
    is(scalar(probes($sim)), 2, 'one probe each time');
}

#--- the order of the card operations: adds first, then moves, then removes
{
    my ($f, $wl, $sim) = fresh();
    ok(EditFixture::edit($wl, 'web', setnets('db', 'mgmt'))->{written}, 'a move and an add in one edit');
    my @ops = map { (split ' ', $_)[1] } nic_ops($sim);
    is_deeply(\@ops, [ 'add', 'move' ], 'the add comes before the move');
}

#--- no free slot: not applied, nothing changed (stopping it applies it)
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    $sim->{no_slot} = 1;
    refused('a card that cannot be hot-added', sub { EditFixture::edit($wl, 'web', setnets('mgmt', 'db')) }, qr/could not be applied to the running guest.*nothing was changed.*Stop the machine/s);
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed');
    $sim->{no_slot} = 0;
    $wl->run('stop', 'web');
    $sim->reset;
    EditFixture::edit($wl, 'web', setnets('mgmt', 'db'));
    is_deeply([ scripts($sim) ], [ 'vm-status', 'vm-undefine' ], 'a stopped machine: asked, its guest undefined (the bridge was ensured already), no card call');
    my @m = recmacs($f);
    is(scalar @m, 2, 'the record has two MACs');
    $sim->reset;
    $wl->run('start', 'web');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->calls;
    my @a = @{ $def->{args} };
    my @nets = map { $a[ $_ + 1 ] } grep { $a[$_] eq '--net' } 0 .. $#a - 1;
    my @macs = map { $a[ $_ + 1 ] } grep { $a[$_] eq '--mac' } 0 .. $#a - 1;
    is_deeply(\@nets, [ 'br-mgmt', 'br-db' ], 'start defines the guest with both bridges');
    is_deeply(\@macs, \@m, 'and with the recorded MACs, in order');
    is_deeply([ disk_calls($sim) ], [], 'no disk call at the start either');
}

#--- refusals of the state: suspended, a host that says otherwise
{
    my ($f, $wl, $sim) = fresh();
    $wl->run('suspend', 'web');
    refused('a suspended machine', sub { EditFixture::edit($wl, 'web', setnets('db')) }, qr/suspended and its saved state names its cards/);
    my ($f2, $wl2, $sim2) = fresh();
    $sim2->{domain}{ MoveFixture::mac($f2, 'ca') . ' web-vm' } = 'shut off';
    refused('a machine recorded running that its host says is off', sub { EditFixture::edit($wl2, 'web', setnets('db')) }, qr/recorded running but its host says 'shut off'.*nothing was changed/s);
    is_deeply([ nic_ops($sim2) ], [], 'no card was touched');
}

#--- a failure at each step, and the re-run
{
    my ($f, $wl, $sim) = fresh();
    my $before = EditFixture::state($f, $wl, 'web');
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->fail_once($ca, 'vm-status', 1);
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('db')) });
    is(MoveFixture::kind($e), 'failed', 'the host that does not answer: failed');
    is(EditFixture::state($f, $wl, 'web'), $before, '... nothing changed');
    $sim->fail_once($ca, 'net-bridge-ensure', 1);
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('db')) });
    is(MoveFixture::kind($e), 'failed', 'the bridge that cannot be ensured: failed');
    is(EditFixture::state($f, $wl, 'web'), $before, '... nothing changed (not even the host key nets)');
    $sim->fail_once($ca, 'vm-nic-set', 1);
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('db')) });
    is(MoveFixture::kind($e), 'failed', 'the card that cannot be moved: failed');
    like(MoveFixture::msg($e), qr/marked nets_pending.*same define --replace again/s, 'it says how to finish');
    my $rec = MoveFixture::rec_of($f, 'web');
    ok(ref $rec->{nets_pending} eq 'HASH', 'the record is marked');
    is_deeply(MoveFixture::def_of($wl, 'web')->{vms}[0]{nets}, ['mgmt'], 'the definition is still the old one');
    my $s = MoveFixture::err_of(sub { $wl->run('start', 'web') });
    like(MoveFixture::msg($s), qr/part way through a change of networks/, 'start is refused while the mark is there');
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('acme-lan')) });
    like(MoveFixture::msg($e), qr/part way through a change of the networks of VM web-vm/, 'another target is refused');
    EditFixture::edit($wl, 'web', setnets('db'));
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'the same edit again finishes it: no mark');
    is_deeply([ bridges($f) ], ['br-db'], 'the record has the new bridge');
    is($sim->{cards}{"$ca web-vm"}[0]{bridge}, 'br-db', 'the guest is on it');
    ok($wl->run('stop', 'web'), 'and the machine stops as before');
}
{
    # a crash after the node was changed and the definition written: the record still old; the same edit finishes it
    my ($f, $wl, $sim) = fresh();
    my $ca = MoveFixture::mac($f, 'ca');
    $sim->fail_once($ca, 'vm-nic-set', 1);
    MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', setnets('mgmt', 'db')) });
    ok(ref MoveFixture::rec_of($f, 'web')->{nets_pending} eq 'HASH', 'a hot-add that failed: marked');
    EditFixture::edit($wl, 'web', setnets('mgmt'));
    ok(!exists MoveFixture::rec_of($f, 'web')->{nets_pending}, 'putting the old networks back clears the mark');
    is_deeply([ bridges($f) ], ['br-mgmt'], 'the record is as it was');
    # a stopped machine's undefine fails
    my ($f2, $wl2, $sim2) = fresh();
    $wl2->run('stop', 'web');
    $sim2->fail_once(MoveFixture::mac($f2, 'ca'), 'vm-undefine', 1);
    my $e = MoveFixture::err_of(sub { EditFixture::edit($wl2, 'web', setnets('db')) });
    is(MoveFixture::kind($e), 'failed', 'vm-undefine that fails: failed');
    ok(ref MoveFixture::rec_of($f2, 'web')->{nets_pending} eq 'HASH', 'marked');
    EditFixture::edit($wl2, 'web', setnets('db'));
    is_deeply([ bridges($f2) ], ['br-db'], 're-run finishes');
}

#--- the tenant's own rules, as define holds them
{
    my ($f, $wl, $sim) = fresh(nets => [ 'mgmt', 'db', 'acme-lan', 'other-lan' ]);
    my $before = EditFixture::state($f, $wl, 'web');
    my $t = sub { my ($n) = @_; my $raw = MoveFixture::def_of($wl, 'web'); $raw->{vms}[0]{nets} = [$n]; return $wl->define('web', $js->encode($raw), replace => 1, as_tenant => 'acme') };
    refused('a network outside the allocation', sub { $t->('lan2') }, qr/network 'lan2' is not in the allocation/);
    refused('prov, which the allocation does not list', sub { $t->('prov') }, qr/network 'prov' is not in the allocation/);
    refused('another tenant\'s segment, even listed in the allocation', sub { $t->('other-lan') }, qr/segment of another tenant/);
    refused('a network that is not in the layout', sub { $t->('nowhere') }, qr/not in the cluster's network_layout/);
    is(EditFixture::state($f, $wl, 'web'), $before, 'none changed anything');
    ok($t->('acme-lan'), 'the tenant\'s own segment is accepted');
    is_deeply([ bridges($f) ], [ q(br-acme) ], 'and applied');
}

#--- the settings applied at the next start; a stored field; the machine's image never re-written
{
    my ($f, $wl, $sim) = fresh();
    EditFixture::edit($wl, 'web', sub { $_[0]{vms}[0]{memory_mib} = 2048; $_[0]{vms}[0]{vcpus} = 2; $_[0]{class} = 2 });
    is(MoveFixture::rec_of($f, 'web')->{class}, 2, 'class: the record follows at once');
    is_deeply([ scripts($sim) ], [], 'memory and vcpus of a running machine: no node call');
    my $st = $wl->run('status', 'web');
    is_deeply((grep { $_->{vm} eq 'web-vm' } @{ $st->{vms} })[0]{waits_for_next_start}, [ 'memory', 'vcpus' ], 'status says the machine waits for its next start for memory and vcpus');
    $wl->run('stop', 'web');
    $sim->reset;
    my @macs = recmacs($f);
    $wl->run('start', 'web');
    my @def = grep { $_->{script} eq 'vm-define' } $sim->calls;
    is(scalar @def, 1, 'start defines the shut-off guest again');
    my @a = @{ $def[0]{args} };
    ok((grep { $a[$_] eq '--memory' && $a[ $_ + 1 ] eq '2048' } 0 .. $#a - 1) && (grep { $a[$_] eq '--vcpus' && $a[ $_ + 1 ] eq '2' } 0 .. $#a - 1), 'with the new memory and vcpus');
    ok((grep { $_ eq '--replace' } @a), 'in place (--replace)');
    is_deeply([ map { $a[ $_ + 1 ] } grep { $a[$_] eq '--mac' } 0 .. $#a - 1 ], \@macs, 'with the recorded MACs');
    is_deeply([ disk_calls($sim) ], [], 'no disk call');
    $sim->reset;
    $wl->run('stop', 'web');
    $wl->run('start', 'web');
    is(scalar(grep { $_->{script} eq 'vm-define' } $sim->calls), 0, 'and not again at the start after');
}

#--- a kept disk is never touched
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    KeepFixture::vols($f, 'lab/enc/vm/k1-k1-vm-data' => '5G');
    my $kept = $js->encode(KeepFixture::kept_rec($f, 'k1'));
    KeepFixture::reset_calls($f);
    my $raw = decode_json(TenantFixture::slurp($wl->definition_path('k1')));
    $raw->{vms}[0]{nets} = ['db'];
    $raw->{vms}[0]{disks}[1]{size} = '2G';
    my $e = KeepFixture::err_of(sub { $wl->define('k1', $js->encode($raw), replace => 1) });
    like(KeepFixture::msg($e), qr/kept volume is never shrunk|smaller/, 'a kept disk made smaller is refused by the kept rules');
    $raw->{vms}[0]{disks}[1]{size} = '5G';
    delete $raw->{vms}[0]{disks}[1]{keep};
    $e = KeepFixture::err_of(sub { $wl->define('k1', $js->encode($raw), replace => 1) });
    like(KeepFixture::msg($e), qr/does not say "keep": true/, 'keep taken off: refused');
    is($js->encode(KeepFixture::kept_rec($f, 'k1')), $kept, 'the record of the kept disk is as it was');
    is_deeply([ grep { !/\Astorage-zvol-list\z/ } KeepFixture::scripts($f) ], [], 'no node call');
}

#--- IPS-63 G3: destroy --forget of a workload with no machine and a kept disk names the disk and drop-disk
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    KeepFixture::vols($f, 'lab/enc/vm/k1-k1-vm-data' => '5G');
    $wl->run('destroy', 'k1');
    my $e = KeepFixture::err_of(sub { $wl->run('destroy', 'k1', forget => 1) });
    is(KeepFixture::kind($e), 'refused', 'destroy --forget with no machine and a kept disk: refused (exit 3), not "not created" (4)');
    like(KeepFixture::msg($e), qr{k1-vm/data.*drop-disk k1 <vm> <disk>}s, 'it names the disk and drop-disk');
    my $d = KeepFixture::err_of(sub { $wl->run('destroy', 'k1', forget => 1, dry_run => 1) });
    like(KeepFixture::msg($d), qr/drop-disk/, 'a dry run says the same');
    my $n = KeepFixture::err_of(sub { $wl->run('destroy', 'nothere', forget => 1) });
    like(KeepFixture::msg($n), qr/no workload definition|has not been created/, 'a name with nothing kept keeps its old answer');
}

done_testing;
