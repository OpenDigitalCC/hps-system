#!/usr/bin/env perl
# The release of a machine that has a kept disk (docs/WORKLOADS.md "A disk that outlives its machine"): define --replace with a new image
# (and another compute host, as HPS::Placement may choose at each define), then create. The kept disk, a tenant's mirror with managed legs
# on two storage hosts, is attached; its exports are pointed at the new compute host's initiator by create itself (the machine does not
# exist, so `move` cannot); anything else about an export that differs refuses; an operator's own export is not re-pointed; a local volume
# cannot follow the machine to another compute host.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use KeepFixture;

my $js = JSON::PP->new->canonical;
my $DS = 'lab/enc/vm/web-web-vm-data';
sub setup_kept {
    my ($f, $wl, $sim) = MoveFixture::setup();
    my $d = TenantFixture::tdef('web');
    $d->{vms}[0]{disks} = [ { name => 'root', size => '10G' }, { name => 'data', size => '5G', keep => JSON::PP::true } ];
    $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', MoveFixture::js($d)), as_tenant => 'acme');
    $wl->run('create', 'web');
    $wl->run('destroy', 'web');
    my ($m1, $m2) = (MoveFixture::mac($f, 'sch-001'), MoveFixture::mac($f, 'sch-002'));
    $sim->{zvols} = { "$m1 lab" => { $DS => '5G' }, "$m2 lab" => { $DS => '5G' } };
    $sim->reset;
    return ($f, $wl, $sim);
}
# release($f, $wl, %o): define --replace of the stored definition with a new image and (host => name) another compute host
sub release {
    my ($f, $wl, %o) = @_;
    my $d = MoveFixture::def_of($wl, 'web');
    open(my $h, '>', "$f->{images}/debian-13-next.qcow2") or die; print {$h} "next\n"; close $h;
    open($h, '>', "$f->{images}/debian-13-next.sha256") or die; print {$h} 'cd' x 32, "  debian-13-next.qcow2\n"; close $h;
    $d->{vms}[0]{image} = 'debian-13-next';
    $d->{vms}[0]{compute_host} = $o{host} if $o{host};
    return $wl->define('web', $js->encode($d), replace => 1, as_tenant => 'acme');
}

#--- the release case at plan level, compute host changed between the two defines
{
    my ($f, $wl, $sim) = setup_kept();
    my $r = KeepFixture::err_of(sub { release($f, $wl, host => 'cb') });
    ok(!$r, 'define --replace that changes only the image and the compute host, with a kept disk retained, goes through') or diag MoveFixture::msg($r);
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{image}, 'debian-13-next', 'the new image is stored');
    my $dry = $wl->run('create', 'web', dry_run => 1);
    my $notes = join("\n", @{ $dry->{notes} });
    like($notes, qr{disk web-vm/data: attach retained}, 'create --dry-run: the kept disk is attach retained');
    like($notes, qr{disk web-vm/data: export of iqn\S+sch-001\S+ on sch-001 moved from the initiator \S+ to \S+ \(the initiator of cb\)}, 'with one line for the export of each leg, moved to the initiator of cb');
    like($notes, qr{export of iqn\S+sch-002\S+ on sch-002 moved from}, 'both legs');
    my @plan = map { ref $_ ? ($_->{script} // '') : '' } @{ $dry->{plan} };
    my $text = $js->encode($dry->{plan});
    like($text, qr/vm-image-write/, 'the plan has the image write for the first disk');
    like($text, qr/debian-13-next/, 'of the new image');
    unlike($text, qr/vm-image-write[^}]*web-vm-data/, 'and none for the kept disk');
    is(scalar(() = $text =~ /vm-image-write/g), 1, 'exactly one image write');
    is(scalar(() = $text =~ /storage-zvol-create/g), 2, 'zvol-create for the two legs of the root disk only');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'cb', 'the machine is placed on cb');
    ok(!defined MoveFixture::rec_of($f, 'web'), 'the dry run made no record');
    my $before = $js->encode([ MoveFixture::exports_of($f, 'sch-001'), MoveFixture::exports_of($f, 'sch-002') ]);

    # the real create
    $sim->reset;
    my $c = $wl->run('create', 'web');
    ok($c->{ok}, 'create works');
    my @s = map { $_->{script} } $sim->calls;
    my @idx = grep { $s[$_] eq 'iscsi-unexport' } 0 .. $#s;
    is(scalar(@idx), 2, 'it unexported the two targets of the kept disk');
    my ($asm) = grep { $s[$_] eq 'mirror-assemble' } 0 .. $#s;
    ok(defined $asm, 'and assembled the kept mirror');
    my @lastex = grep { $s[$_] eq 'iscsi-export' } 0 .. $#s;
    ok((grep { $_ < $asm } @lastex) >= 2, 'the exports for the new initiator are made before mirror-assemble');
    is(scalar(grep { $_->{script} eq 'storage-zvol-destroy' } $sim->calls), 0, 'no zvol was removed');
    is(scalar(grep { $_->{script} eq 'storage-zvol-create' && $_->{args}[0] eq $DS } $sim->calls), 0, 'and none was created for the kept disk');
    my $init = MoveFixture::init_of($f, 'cb');
    for my $h ('sch-001', 'sch-002') {
        my @x = grep { $_->{zvol} eq $DS } @{ MoveFixture::exports_of($f, $h) };
        is_deeply([ map { $_->{initiator} } @x ], [$init], "storage_exports of $h: the export of the kept zvol allows the initiator of cb alone");
    }
    my $k = KeepFixture::kept_rec($f, 'web');
    is(scalar(@{ $k->{disks}[0]{legs} }), 2, 'the record of what is kept still describes both legs');
    is($k->{disks}[0]{legs}[0]{dataset}, $DS, 'with the same zvol');
}

#--- anything else about the export differing refuses, and nothing is changed
{
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    my $m1 = MoveFixture::mac($f, 'sch-001');
    my $ex = MoveFixture::exports_of($f, 'sch-001');
    $_->{zvol} = 'lab/enc/vm/another' for @$ex;
    $f->{reg}->host_set($m1, 'storage_exports', $ex);
    $sim->reset;
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    is(MoveFixture::kind($e), 'refused', 'an export of another zvol: refused');
    like(MoveFixture::msg($e), qr/exports lab\/enc\/vm\/another now, not \Q$DS\E/, 'says so');
    unlike(MoveFixture::msg($e), qr/\bmove\b/, 'and does not send anyone to move');
    is(scalar(grep { $_ =~ /unexport|iscsi-export|zvol-create/ } map { $_->{script} } $sim->calls), 0, 'no export or zvol call was made');
    ok(!defined MoveFixture::rec_of($f, 'web'), 'no record was made');
}
{
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    my $m2 = MoveFixture::mac($f, 'sch-002');
    my $ex = MoveFixture::exports_of($f, 'sch-002');
    $_->{portal} = '192.0.2.99' for @$ex;
    $f->{reg}->host_set($m2, 'storage_exports', $ex);
    $sim->reset;
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    is(MoveFixture::kind($e), 'refused', 'an export on another portal: refused');
    like(MoveFixture::msg($e), qr/exported on 192\.0\.2\.99/, 'says so');
    is(scalar(grep { $_ =~ /unexport|iscsi-export/ } map { $_->{script} } $sim->calls), 0, 'nothing was re-exported');
}
{
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    $f->{reg}->host_set(MoveFixture::mac($f, 'sch-001'), 'storage_exports', []);
    $sim->reset;
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    like(MoveFixture::msg($e), qr/is gone \(a leg is missing\)/, 'an export that is gone: refused, a leg is missing');
}

#--- the re-point stops between its two steps (the unexport worked, the export did not): create continues it, plain or --resume
for my $mode ('plain create', 'create --resume') {
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    my $m1 = MoveFixture::mac($f, 'sch-001');
    my $tripped = 0;
    $sim->{hook} = sub { my ($s, %c) = @_; $s->fail_once($c{mac}, 'iscsi-export', 1) if $c{script} eq q(iscsi-export) && $c{args}[0] eq $DS && !$tripped++ };
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    ok($e, "$mode: the first create fails at the export of the kept disk");
    is(MoveFixture::rec_of($f, 'web')->{state}, 'creating', "$mode: and is left creating");
    is(scalar(grep { $_->{zvol} eq $DS } @{ MoveFixture::exports_of($f, 'sch-001') }), 0, "$mode: the export on sch-001 is gone (the unexport worked)");
    my $before = MoveFixture::rec_of($f, 'web');
    ok((grep { $_ eq 'reunexport:iqn.2026-11.hps.lab:sch-001:web-web-vm-data' } @{ $before->{done} }), "$mode: the record has the unexport done");
    $sim->{hook} = undef;
    $sim->reset;
    my @res = $mode eq 'create --resume' ? (resume => 1) : ();
    my $dry = $wl->run('create', 'web', dry_run => 1, @res);
    ok($dry->{dry_run}, "$mode: the dry run of the continuation works, the export is not judged missing");
    my $r = KeepFixture::err_of(sub { $wl->run('create', 'web', @res) });
    ok(!$r, "$mode: the continuation works") or diag MoveFixture::msg($r);
    my $init = MoveFixture::init_of($f, 'cb');
    for my $h ('sch-001', 'sch-002') {
        is_deeply([ map { $_->{initiator} } grep { $_->{zvol} eq $DS } @{ MoveFixture::exports_of($f, $h) } ], [$init], "$mode: $h exports the kept zvol to the initiator of cb");
    }
    my @c = map { $_->{script} } $sim->calls;
    is(scalar(grep { $_ eq 'storage-zvol-create' } @c), 0, "$mode: no zvol is made again (the root's were made by the first run)");
    is(MoveFixture::rec_of($f, 'web')->{state}, 'created', "$mode: the machine is created");
}
#--- a missing export that no create of ours removed is still a missing leg
{
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    $f->{reg}->host_set(MoveFixture::mac($f, 'sch-001'), 'storage_exports', []);
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    like(MoveFixture::msg($e), qr/is gone \(a leg is missing\)/, 'still refused when no earlier create removed it');
}

#--- an export HPS did not make for this disk is not re-pointed, and the refusal does not name move
{
    my ($f, $wl, $sim) = setup_kept();
    release($f, $wl, host => 'cb');
    my $k = KeepFixture::kept_rec($f, 'web');
    delete $_->{managed} for @{ $k->{disks}[0]{legs} };
    $f->{reg}->cluster_set('lab', 'workloadkept_web', $k);
    my $d = MoveFixture::def_of($wl, 'web');
    delete $_->{managed} for @{ $d->{vms}[0]{disks}[1]{legs} };
    $_->{portal} = $_->{host} eq 'sch-001' ? '192.0.2.11' : '192.0.2.12' for @{ $d->{vms}[0]{disks}[1]{legs} };
    StorageFixture::write_def($f, $d);
    $sim->reset;
    my $e = KeepFixture::err_of(sub { $wl->run('create', 'web') });
    is(MoveFixture::kind($e), 'refused', 'create is refused for an export that is another initiator\'s and not HPS\'s to change');
    like(MoveFixture::msg($e), qr/it is not an export HPS made for this disk/, 'with that reason');
    unlike(MoveFixture::msg($e), qr/hps-workload move/, 'and does not tell anyone to move a machine that does not exist');
}

#--- a local volume cannot follow the machine to another compute host
{
    my ($f, $wl) = KeepFixture::setup();
    StorageFixture::write_def($f, KeepFixture::kdef('k1'));
    $wl->run('create', 'k1');
    $wl->run('destroy', 'k1');
    my $d = KeepFixture::kdef('k1', legs => [ { host => 'sch-002', pool => 'lab' } ]);
    $f->{reg}->host_set($StorageFixture::MAC2, 'STATE', 'NETWORK_BOOT');
    $f->{reg}->host_set($StorageFixture::MAC2, 'TYPE', 'SCH');
    $f->{reg}->host_set($StorageFixture::MAC2, 'HOSTNAME', 'sch-002');
    $_->{legs} = [ { host => 'sch-002', pool => 'lab' } ] for @{ $d->{vms}[0]{disks} };
    my $e = KeepFixture::err_of(sub { $wl->define('k1', $js->encode($d), replace => 1) });
    is(KeepFixture::kind($e), 'refused', 'define --replace putting a local kept disk on another host: refused at define');
    like(KeepFixture::msg($e), qr/local volume \(pool lab of sch-001\).*cannot follow the machine to another compute host/, 'with the reason');
    StorageFixture::write_def($f, $d);
    $e = KeepFixture::err_of(sub { $wl->run('create', 'k1') });
    is(KeepFixture::kind($e), 'refused', 'and a definition written past define is refused at create');
    like(KeepFixture::msg($e), qr/a local volume is tied to the storage pool of the host that holds it/, 'with the same reason');
}

done_testing;
