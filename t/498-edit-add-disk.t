#!/usr/bin/env perl
# D1 (IPS-65): a disk is added to a machine that exists by define --replace. The new disk is appended (the disks the machine has keep their
# place, name, serial and device); its volumes are made as create makes them; a running guest gets it live (vm-disk-add, read back), a stopped
# one at its next start. Allocation and capacity are checked for the new disk only. A failure leaves the record marked disks_pending and the
# same define --replace finishes it, or define --replace without the disk backs it out.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };

sub fresh { my ($f, $wl, $sim) = EditFixture::setup(); EditFixture::running($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
sub stopped { my ($f, $wl, $sim) = EditFixture::setup(); MoveFixture::stopped($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }
# the legs the allocation gives a new disk: those of the root, on its own iqns
sub legs_of { my ($d, $name) = @_; return [ map { my %l = %$_; $l{iqn} =~ s/-root\z/-$name/ if defined $l{iqn}; \%l } @{ $d->{legs} } ] }
sub add { my ($name, $size, %o) = @_; return sub { my $d = $_[0]{vms}[0]{disks}; push @$d, { name => $name, size => $size, legs => legs_of($d->[0], $name), %o } } }
sub rec { my ($f) = @_; return MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'} }
sub calls { my ($sim, $re) = @_; return grep { $_->{script} =~ $re } $sim->calls }
sub args { my ($c) = @_; return join ' ', @{ $c->{args} } }
sub try { my ($wl, $mut, %a) = @_; return MoveFixture::err_of(sub { EditFixture::edit($wl, 'web', $mut, %a) }) }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }

# --- a running machine: LIVE, the volumes made for the new disk only, the disk handed to the guest and read back
{
    my ($f, $wl, $sim) = fresh();
    my $ca = MoveFixture::mac($f, 'ca');
    my $before = rec($f)->{disks}{root};
    my $r = EditFixture::edit($wl, 'web', add(data => '5G'), dry_run => 1);
    my ($c) = grep { $_->{field} eq 'vm web-vm disk data' } @{ $r->{edit}{changes} };
    is($c->{class}, 'LIVE', 'dry run: a disk added to a running machine is LIVE');
    like($c->{why}, qr/no existing disk is touched/, 'and says that no existing disk is touched');
    like(HPS::Workload::Edit::render($r->{edit}), qr/no existing disk is touched/, 'the rendered dry run says it');
    ok(!calls($sim, qr/zvol-create|export|mirror-create|vm-disk-add/), 'a dry run sends nothing but reads') or diag join ' ', scripts($sim);
    $sim->reset;
    my $s0 = EditFixture::state($f, $wl, 'web');
    EditFixture::edit($wl, 'web', add(data => '5G'));
    my @z = calls($sim, qr/\Astorage-zvol-create\z/);
    ok(@z && !grep({ args($_) !~ /web-web-vm-data/ } @z), 'only the new disk\'s zvols are made') or diag join "\n", map { args($_) } @z;
    my @m = calls($sim, qr/\Amirror-create\z/);
    is(scalar @m, 1, 'one mirror is made');
    like(args($m[0]), qr/\Aweb-vm-data /, 'the new disk\'s mirror');
    my @h = calls($sim, qr/\Avm-disk-add\z/);
    is(scalar(grep { $_->{args}[0] ne '--probe' } @h), 1, 'one vm-disk-add (besides the probe)');
    my ($att) = grep { $_->{args}[0] ne '--probe' } @h;
    is_deeply($att->{args}, [ 'web-vm', '/dev/md/web-vm-data', '--position', 2 ], 'the device of the mirror, as disk 2') or diag args($att);
    ok(!calls($sim, qr/vm-undefine|vm-image-write|vm-seed-write|image-fetch|wipe/), 'no undefine, no image, no seed, no wipe');
    ok(!calls($sim, qr/vm-define/), 'the guest is not defined again');
    is_deeply(rec($f)->{disks}{root}, $before, 'the existing disk\'s record is as it was');
    is_deeply([ sort keys %{ rec($f)->{disks} } ], [ 'data', 'root' ], 'the new disk is in the record');
    is($sim->{disks}{"$ca web-vm"}[1], '/dev/md/web-vm-data', 'the guest lists it second');
    my @d = @{ rec($f)->{define} };
    my @disks = map { $d[ $_ + 1 ] } grep { $d[$_] eq '--disk' } 0 .. $#d - 1;
    is_deeply(\@disks, [ '/dev/md/web-vm-root', '/dev/md/web-vm-data' ], 'the recorded vm-define arguments carry both, root first');
    ok(!exists MoveFixture::rec_of($f, 'web')->{disks_pending}, 'the mark is gone');
    is_deeply([ map { $_->{name} } @{ MoveFixture::def_of($wl, 'web')->{vms}[0]{disks} } ], [ qw(root data) ], 'the stored definition has it, after root');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{state}, 'running', 'the machine is still running');
    # the same edit again: nothing differs
    my $r2 = EditFixture::edit($wl, 'web', sub { });
    is(scalar @{ $r2->{changes} }, 0, 'the same definition again changes nothing');
}

# --- a stopped machine: NEXT START; the guest is defined again from the record with the disk
{
    my ($f, $wl, $sim) = stopped();
    my $ca = MoveFixture::mac($f, 'ca');
    my $r = EditFixture::edit($wl, 'web', add(data => '5G'), dry_run => 1);
    my ($c) = grep { $_->{field} eq 'vm web-vm disk data' } @{ $r->{edit}{changes} };
    is($c->{class}, 'NEXT START', 'dry run: a stopped machine takes it at its next start');
    $sim->reset;
    EditFixture::edit($wl, 'web', add(data => '5G'));
    ok(!(grep { $_->{args}[0] ne '--probe' } calls($sim, qr/vm-disk-add/)), 'a stopped machine: no hot-plug call');
    ok(calls($sim, qr/\Avm-undefine\z/), 'the shut-off guest is undefined so that start defines it again');
    ok(calls($sim, qr/\Astorage-zvol-create\z/), 'the volumes are made now');
    $sim->reset;
    $wl->run('start', 'web');
    my ($def) = calls($sim, qr/\Avm-define\z/);
    like(args($def), qr{--disk /dev/md/web-vm-root --disk /dev/md/web-vm-data}, 'start defines the guest with both disks, root first');
    like(args($def), qr/--mac 52:54:00:aa:01:00/, 'with its recorded MAC');
    is_deeply($sim->{disks}{"$ca web-vm"}, [ '/dev/md/web-vm-root', '/dev/md/web-vm-data' ], 'the guest has them');
    my @as = calls($sim, qr/\Amirror-assemble\z/);
    is(scalar @as, 2, 'start assembles both mirrors');
}

# --- no free slot on a running guest: refused before anything is made
{
    my ($f, $wl, $sim) = fresh();
    $sim->{disk_slots} = 0;
    my $s0 = EditFixture::state($f, $wl, 'web');
    my $e = try($wl, add(data => '5G'));
    is(MoveFixture::kind($e), 'refused', 'no free slot: refused');
    like(MoveFixture::msg($e), qr/Stop it, define --replace, start it/, 'it names the way: stop, define --replace, start');
    ok(!calls($sim, qr/zvol-create|export|mirror-create/), 'nothing was made') or diag join ' ', scripts($sim);
    is(EditFixture::state($f, $wl, 'web'), $s0, 'the machine is as it was');
    $sim->{disk_slots} = 'unknown';
    $e = try($wl, add(data => '5G'));
    ok(!$e, 'a count the guest cannot give: the attach is tried') or diag MoveFixture::msg($e);
}

# --- a node without the script
{
    my ($f, $wl, $sim) = fresh();
    $sim->{no_disk_script} = 1;
    my $s0 = EditFixture::state($f, $wl, 'web');
    my $e = try($wl, add(data => '5G'));
    is(MoveFixture::kind($e), 'refused', 'a node without vm-disk-add: refused');
    like(MoveFixture::msg($e), qr/hps-node bundle-refresh ca/, 'naming hps-node bundle-refresh <host>');
    ok(!calls($sim, qr/zvol-create|export|mirror-create/), 'nothing was made');
    is(EditFixture::state($f, $wl, 'web'), $s0, 'the machine is as it was');
    # a stopped machine needs no script
    my ($f2, $wl2, $sim2) = stopped();
    $sim2->{no_disk_script} = 1;
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl2, 'web', add(data => '5G')) });
    ok(!$e, 'a stopped machine is changed with no script on the node') or diag MoveFixture::msg($e);
}

# --- the guest does not list the disk after the attach: failed, marked, finished by the same edit
{
    my ($f, $wl, $sim) = fresh();
    $sim->{disk_stuck} = 1;
    my $e = try($wl, add(data => '5G'));
    is(MoveFixture::kind($e), 'failed', 'the read-back failed: failed');
    like(MoveFixture::msg($e), qr/the guest lists no disk with the serial web-vm-d2/, 'the node\'s own marked line is the reason');
    like(MoveFixture::msg($e), qr/disks_pending/, 'the record says it is marked');
    my $m = MoveFixture::rec_of($f, 'web')->{disks_pending};
    is(ref $m, 'HASH', 'disks_pending is set');
    is($m->{vms}{'web-vm'}[0]{disk}, 'data', 'it names the disk');
    is($m->{vms}{'web-vm'}[0]{serial}, 'web-vm-d2', 'its serial');
    ok($m->{vms}{'web-vm'}[0]{legs}[0]{dataset}, 'and its volumes');
    is_deeply([ map { $_->{name} } @{ MoveFixture::def_of($wl, 'web')->{vms}[0]{disks} } ], [ qw(root data) ], 'the volumes are counted: the stored definition has the disk');
    my $s = try_start($wl);
    like($s, qr/part way through adding disks \(web-vm\/data\)/, 'start refuses while the mark is there');
    delete $sim->{disk_stuck};
    $sim->reset;
    $e = try($wl, sub { });
    ok(!$e, 'the same edit again finishes it') or diag MoveFixture::msg($e);
    ok(!exists MoveFixture::rec_of($f, 'web')->{disks_pending}, 'the mark is gone');
    is(scalar(() = grep { $_->{args}[0] ne '--probe' } calls($sim, qr/vm-disk-add/)), 1, 'the disk is handed over once');
}

# --- an older script that answers exit 0 and says nothing of the guest's disks: not done either
{
    my ($f, $wl, $sim) = fresh();
    $sim->{disk_silent} = 1;
    my $e = try($wl, add(data => '5G'));
    is(MoveFixture::kind($e), 'failed', 'exit 0 with no marked line: failed');
    like(MoveFixture::msg($e), qr/did not say the guest lists the disk/, 'it says what was missing');
    is(ref MoveFixture::rec_of($f, 'web')->{disks_pending}, 'HASH', 'and the record is marked');
}

# --- no slot at the attach (exit 5): the volumes are made and named; stopped, the same edit finishes it
{
    my ($f, $wl, $sim) = fresh();
    $sim->{no_disk_slot} = 1;
    my $e = try($wl, add(data => '5G'));
    is(MoveFixture::kind($e), 'refused', 'exit 5: refused');
    like(MoveFixture::msg($e), qr/stop, define --replace, start/, 'it names the way');
    is(ref MoveFixture::rec_of($f, 'web')->{disks_pending}, 'HASH', 'the volumes are named in the mark, not left unnamed');
    $wl->run('stop', 'web');
    $sim->reset;
    $e = try($wl, sub { });
    ok(!$e, 'stopped: the same edit finishes it') or diag MoveFixture::msg($e);
    ok(!exists MoveFixture::rec_of($f, 'web')->{disks_pending}, 'the mark is gone');
    ok(calls($sim, qr/vm-undefine/), 'the guest is undefined so that start defines it with the disk');
    $wl->run('start', 'web');
    is(scalar @{ $sim->{disks}{ MoveFixture::mac($f, 'ca') . ' web-vm' } }, 2, 'and it starts with both disks');
}

# --- backed out: the definition without the disk removes the volumes the edit made, and nothing else
{
    my ($f, $wl, $sim) = fresh();
    $sim->{disk_stuck} = 1;
    try($wl, add(data => '5G'));
    delete $sim->{disk_stuck};
    $wl->run('stop', 'web');
    $sim->reset;
    my $r = EditFixture::edit($wl, 'web', sub { pop @{ $_[0]{vms}[0]{disks} } }, dry_run => 1);
    my ($c) = grep { $_->{field} eq 'vm web-vm disk data' } @{ $r->{edit}{changes} };
    is($c->{class}, 'NEXT START', 'dry run of the way back: not refused');
    like($c->{why}, qr/backing out/, 'and says it backs out');
    my $e = try($wl, sub { pop @{ $_[0]{vms}[0]{disks} } });
    ok(!$e, 'the definition without the disk backs it out') or diag MoveFixture::msg($e);
    ok(!exists MoveFixture::rec_of($f, 'web')->{disks_pending}, 'the mark is gone');
    is_deeply([ sort keys %{ rec($f)->{disks} } ], ['root'], 'the record has the root only');
    my @gone = calls($sim, qr/zvol-destroy|unexport/);
    ok(@gone && !grep({ args($_) =~ /web-web-vm-root/ } @gone), 'only the new disk\'s volumes were removed') or diag join "\n", map { $_->{script} . ' ' . args($_) } @gone;
    is_deeply([ map { $_->{name} } @{ MoveFixture::def_of($wl, 'web')->{vms}[0]{disks} } ], ['root'], 'the stored definition is without it');
    my @d = @{ rec($f)->{define} };
    is(scalar(grep { $_ eq '--disk' } @d), 1, 'the recorded arguments carry the root only');
}

# --- what stays refused
{
    my ($f, $wl, $sim) = fresh();
    my $s0 = EditFixture::state($f, $wl, 'web');
    my %case = (
        'before the root' => sub { my $d = $_[0]{vms}[0]{disks}; unshift @$d, { name => 'data', size => '5G', legs => legs_of($d->[0], 'data') } },
        'a disk held in memory' => sub { push @{ $_[0]{vms}[0]{disks} }, { name => 'ram', memory => '256M' } },
        'a whole disk of the host' => sub { push @{ $_[0]{vms}[0]{disks} }, { name => 'hd', host_disk => 'ata-X' } },
        'a removal' => sub { push @{ $_[0]{vms}[0]{disks} }, { name => 'data', size => '5G', legs => legs_of($_[0]{vms}[0]{disks}[0], 'data') }; shift @{ $_[0]{vms}[0]{disks} } },
        'a smaller root' => sub { $_[0]{vms}[0]{disks}[0]{size} = '5G' },
        'keep on the root' => sub { $_[0]{vms}[0]{disks}[0]{keep} = JSON::PP::true },
        'other legs on the root' => sub { $_[0]{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' } ] },
    );
    for my $k (sort keys %case) {
        my $e = try($wl, $case{$k});
        is(MoveFixture::kind($e), 'refused', "$k: refused");
        is(EditFixture::state($f, $wl, 'web'), $s0, "$k: nothing changed");
    }
    ok(!calls($sim, qr/zvol-create|mirror-create|vm-disk-add/), 'no refusal sent a call that changes anything');
    my $e = try($wl, sub { my $d = $_[0]{vms}[0]{disks}; push @$d, map { +{ name => "d$_", size => '1G', legs => legs_of($d->[0], "d$_") } } 1 .. 8 });
    like(MoveFixture::msg($e), qr/at most 8 disks/, 'more than eight disks: refused');
    like(MoveFixture::msg(try($wl, add(data => '5G', keep => JSON::PP::true, host_disk => 'x'))), qr/./, 'a wrong disk is refused with a reason');
}

# --- the kept disk of that name: the edit attaches it, as create does, and says so
{
    my ($f, $wl, $sim) = fresh();
    my $ca = MoveFixture::mac($f, 'ca');
    my $dataset = 'lab/enc/vm/web-web-vm-data';
    my $leg = sub { my ($h, $p) = @_; +{ host => $h, iqn => "iqn.2026-11.hps.lab:$h:web-web-vm-data", dataset => $dataset, portal => $p, managed => JSON::PP::true } };
    $wl->_kept_put('web', 'acme', { vm => 'web-vm', disk => 'data', size => '5G', mirror => 'web-vm-data', device => '/dev/md/web-vm-data',
        legs => [ $leg->('sch-001', '192.0.2.11'), $leg->('sch-002', '192.0.2.12') ], kept_at => '2027-01-01 00:00:00 UTC', by => 'tester' });
    for my $h (qw(sch-001 sch-002)) {
        my $mac = MoveFixture::mac($f, $h);
        $sim->{zvols}{"$mac lab"} = { $dataset => '5G' };
        $f->{reg}->host_set($mac, 'storage_exports', [ { iqn => "iqn.2026-11.hps.lab:$h:web-web-vm-data", zvol => $dataset, initiator => MoveFixture::init_of($f, 'ca'), portal => ($h eq 'sch-001' ? '192.0.2.11' : '192.0.2.12') } ]);
    }
    $sim->reset;
    my $r = EditFixture::edit($wl, 'web', add(data => '5G', keep => JSON::PP::true), dry_run => 1);
    my ($c) = grep { $_->{field} eq 'vm web-vm disk data' } @{ $r->{edit}{changes} };
    like($c->{why} // '', qr/volumes kept for this disk are attached/, 'dry run: says the kept volumes are attached');
    ok(scalar(grep { /attach retained/ } @{ $r->{notes} // [] }), 'and the note of create says it');
    EditFixture::edit($wl, 'web', add(data => '5G', keep => JSON::PP::true));
    ok(!calls($sim, qr/\Astorage-zvol-create\z|\Amirror-create\z/), 'nothing is created');
    ok(calls($sim, qr/\Amirror-assemble\z/), 'the mirror is assembled from its legs');
    ok(scalar(grep { $_->{args}[0] ne '--probe' } calls($sim, qr/vm-disk-add/)), 'and handed to the guest');
}

# --- a new kept disk: the record of what is kept is written as for create
{
    my ($f, $wl, $sim) = fresh();
    EditFixture::edit($wl, 'web', add(data => '5G', keep => JSON::PP::true));
    my @k = $wl->kept_disks('web');
    is(scalar @k, 1, 'a kept record is made for the new kept disk');
    is($k[0]{disk}, 'data', 'for that disk');
}

# --- the allocation and capacity: the new disk only (D3) and the tenant's legs
{
    my ($f, $wl, $sim) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ],
        mem_mib => 1024, vcpus => 1, disk_gib => 30, workloads => 1, nets => ['mgmt']);
    my $e = try($wl, add(data => '5G'), as_tenant => 'acme');
    ok(!$e, '10 GiB asked on 20 in use of 30: accepted') or diag MoveFixture::msg($e);
    my ($f2, $wl2) = fresh();
    TenantFixture::alloc($f2, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ],
        mem_mib => 1024, vcpus => 1, disk_gib => 29, workloads => 1, nets => ['mgmt']);
    $e = MoveFixture::err_of(sub { EditFixture::edit($wl2, 'web', add(data => '5G'), as_tenant => 'acme') });
    like(MoveFixture::msg($e), qr/limit 29 GiB, in use 20 GiB, requested 10 GiB/, 'refused naming the new disk\'s cost only');
    # the tenant's own way: the legs of a new disk come from the allocation as at define
    my $raw = { name => 'web', vms => [ { name => 'web-vm', memory_mib => 1024, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'],
        disks => [ { name => 'root', size => '10G' }, { name => 'data', size => '5G' } ] } ] };
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', 'web', JSON::PP->new->canonical->encode($raw));
    my $p = decode_json($text);
    is_deeply($p->{vms}[0]{disks}[1]{legs}, HPS::Workload::Tenant::legs_for($wl, HPS::Allocation::get($wl->{registry}, 'lab', 'acme'), 'web', 'web-vm', 'data'),
        'the new disk\'s legs are what legs_for gives from the allocation');
    like($p->{vms}[0]{disks}[1]{legs}[0]{iqn}, qr/:web-web-vm-data\z/, 'on its own iqns');
}

sub try_start { my ($wl) = @_; my $e = MoveFixture::err_of(sub { $wl->run('start', 'web') }); return MoveFixture::msg($e) }

done_testing;
