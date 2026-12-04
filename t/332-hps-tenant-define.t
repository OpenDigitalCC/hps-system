#!/usr/bin/env perl
# hps-tenant define, create, destroy and show-definition (docs/TENANTS.md): a tenant's
# definition held to an allow list and to its allocation, names that are global, and the
# single refusal for a workload that is not the tenant's. The refusals are tested harder
# than the successes: every refused field, a forced tenant, name collisions, and that a
# refusal writes nothing, sends nothing to a node and says nothing of hosts.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Log;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;

sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub tdefine {
    my ($t, $name, $def, @flags) = @_;
    return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => ref $def ? $js->encode($def) : $def);
}
sub stored { return -e $wl->definition_path($_[0]) ? 1 : 0 }
sub def_of { return decode_json(TenantFixture::slurp($wl->definition_path($_[0]))) }
sub norm { my ($t, $name) = @_; $t =~ s/\Q$name\E/<NAME>/g; return $t }
sub provisioning { return grep { /\b(?:vm-define|vm-start|vm-stop|storage-zvol-create|storage-zvol-destroy|vm-undefine|mirror-create)\b/ } TenantFixture::calls($tmp) }
sub reset_calls { unlink "$tmp/args"; return }

TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'acme-evil', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-002');
# other people's workloads
for my $w ([ 'beta-web', 'beta', 1 ], [ 'evil-web', 'acme-evil', 1 ], [ 'loose', undef, 0 ], [ 'acme-old', 'acme', 0 ]) {
    StorageFixture::write_def($f, TenantFixture::odef($w->[0], $w->[1]));
    $wl->run('create', $w->[0]) if $w->[2];
}

#--- a definition that is accepted, and what is stored
{
    reset_calls();
    my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
    is($rc, 0, 'define exits 0') or diag $err;
    is($out, "define ok: workload web defined (VMs: web-vm)\n", 'one short line');
    is($err, '', 'nothing on stderr');
    ok(stored('web'), 'the definition is stored');
    my $d = def_of('web');
    is($d->{tenant}, 'acme', 'the tool set the tenant');
    is($d->{project}, 'acme', 'the project defaults to the tenant');
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'the disk is placed by HPS, on the allocation\'s host, one local leg');
    unlike($out . $err, qr/sch-001|lab\b|\/srv|mbps/, 'the tenant sees no host, pool, path or limit');
    ok(!defined DrainFixture::rec($f, 'web'), 'nothing is created by define');
    is(scalar(provisioning()), 0, 'no provisioning call to a node');
    ok(!-e "$f->{base}/clusters/lab/workloads/web.json.tmp", 'no temporary file left');

    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
    is($rc, 3, 'the same name again, without --replace: refused');
    is($err, "hps-tenant: define web: the workload is defined already; --replace replaces its definition\n", 'told it is its own');
    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web', mem => 2048), '--replace');
    is($rc, 0, '--replace of its own definition') or diag $err;
    like($out, qr/^define ok: workload web replaced /, 'says replaced');
    is(def_of('web')->{vms}[0]{memory_mib}, 2048, 'and stored');

    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web', mem => 512), '--replace', '--dry-run');
    is($rc, 0, '--dry-run exits 0');
    like($out, qr/^Dry run: define web; the definition is valid \(VMs: web-vm\); nothing is changed\.$/m, 'and says so');
    is(def_of('web')->{vms}[0]{memory_mib}, 2048, 'a dry run changes nothing');
    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'), '--json');
    is($rc, 3, '--json without --replace on an own name: refused');
    ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web', mem => 1024), '--replace', '--json');
    my $j = decode_json($out);
    is_deeply([ @$j{qw(workload tenant verb)} ], [ 'web', 'acme', 'define' ], 'define --json: the identity');
    ok($j->{ok} && $j->{replaced} && !$j->{dry_run}, 'define --json: ok, replaced');
    is_deeply($j->{vms}, ['web-vm'], 'define --json: the VMs');
    unlike($out, qr/sch-001|"path"|derived|mbps/, 'define --json: no host, path or derived limit');
}

#--- the tenant field is forced: absent or its own, never another
{
    for my $t ('beta', 'acme-evil', 'ac', 'Acme', '', 5, JSON::PP::true, undef, [ 'acme' ]) {
        my $d = TenantFixture::tdef('forced');
        $d->{tenant} = $t;
        my ($rc, $out, $err) = tdefine('acme', 'forced', $d);
        is($rc, 3, 'a definition claiming tenant ' . (ref $t ? 'a list' : defined $t ? "'$t'" : 'null') . ': refused');
        like($err, qr/tenant is the caller's own tenant, or left out/, 'with the reason');
        ok(!stored('forced'), 'nothing stored');
        is($out, '', 'nothing on stdout');
    }
    my $d = TenantFixture::tdef('forced');
    $d->{tenant} = 'acme';
    my ($rc) = tdefine('acme', 'forced', $d);
    is($rc, 0, 'its own tenant named in the definition: accepted');
    is(def_of('forced')->{tenant}, 'acme', 'stored as its own');
    # a tenant that is a prefix of another stays apart
    ($rc) = tdefine('acme-evil', 'forced2', do { my $x = TenantFixture::tdef('forced2'); $x->{tenant} = 'acme'; $x });
    is($rc, 3, 'acme-evil naming acme: refused');
}

#--- every refused field
{
    my $base = sub { TenantFixture::tdef('bad') };
    my @case = (
        [ 'class', sub { $_[0]{class} = 1 }, 'class' ],
        [ 'dns', sub { $_[0]{dns} = ['*'] }, 'dns' ],
        [ 'an unknown top field', sub { $_[0]{zzz} = 1 }, 'zzz' ],
        [ 'compute_host at the top', sub { $_[0]{compute_host} = 'sch-001' }, 'compute_host' ],
        [ 'priority', sub { $_[0]{vms}[0]{priority} = 1 }, 'vms[0].priority' ],
        [ 'compute_host', sub { $_[0]{vms}[0]{compute_host} = 'sch-002' }, 'vms[0].compute_host' ],
        [ 'provides_network, a string', sub { $_[0]{vms}[0]{provides_network} = 'true' }, 'vms[0].provides_network must be true or false' ],
        [ 'provides_network, a number', sub { $_[0]{vms}[0]{provides_network} = 1 }, 'vms[0].provides_network must be true or false' ],
        [ 'boot_server', sub { $_[0]{vms}[0]{boot_server} = 'ips' }, 'vms[0].boot_server' ],
        [ 'boot_nic', sub { $_[0]{vms}[0]{boot_nic} = 0 }, 'vms[0].boot_nic' ],
        [ 'cpu_weight', sub { $_[0]{vms}[0]{cpu_weight} = 10000 }, 'vms[0].cpu_weight' ],
        [ 'io_weight', sub { $_[0]{vms}[0]{io_weight} = 1000 }, 'vms[0].io_weight' ],
        [ 'mem_hard_limit_mib', sub { $_[0]{vms}[0]{mem_hard_limit_mib} = 99999 }, 'vms[0].mem_hard_limit_mib' ],
        [ 'an unknown VM field', sub { $_[0]{vms}[0]{zzz} = 1 }, 'vms[0].zzz' ],
        [ 'a second VM with a bad field', sub { push @{ $_[0]{vms} }, { %{ TenantFixture::tdef('bad2')->{vms}[0] }, priority => 2 } }, 'vms[1].priority' ],
        [ 'legs', sub { $_[0]{vms}[0]{disks}[0]{legs} = [ { host => 'sch-002', pool => 'lab' } ] }, 'vms[0].disks[0].legs' ],
        [ 'mbps_max', sub { $_[0]{vms}[0]{disks}[0]{mbps_max} = 100000 }, 'vms[0].disks[0].mbps_max' ],
        [ 'iops_max', sub { $_[0]{vms}[0]{disks}[0]{iops_max} = 100000 }, 'vms[0].disks[0].iops_max' ],
        [ 'mbps_max_derived', sub { $_[0]{vms}[0]{disks}[0]{mbps_max_derived} = 'x' }, 'vms[0].disks[0].mbps_max_derived' ],
        [ 'pool on a disk', sub { $_[0]{vms}[0]{disks}[0]{pool} = 'lab' }, 'vms[0].disks[0].pool' ],
        [ 'host on a disk', sub { $_[0]{vms}[0]{disks}[0]{host} = 'sch-001' }, 'vms[0].disks[0].host' ],
        [ 'pvid on a net', sub { $_[0]{vms}[0]{nets} = [ { net => 'mgmt', pvid => 5 } ] }, 'vms[0].nets[0].pvid' ],
        [ 'tagged on a net', sub { $_[0]{vms}[0]{nets} = [ { net => 'mgmt', tagged => [5] } ] }, 'vms[0].nets[0].tagged' ],
        [ 'an unknown field on a net', sub { $_[0]{vms}[0]{nets} = [ { net => 'mgmt', bridge => 'br-x' } ] }, 'vms[0].nets[0].bridge' ],
        [ 'a net that is a list', sub { $_[0]{vms}[0]{nets} = [ ['mgmt'] ] }, 'vms[0].nets[0] must be a network name' ],
        [ 'an unknown hardware field', sub { $_[0]{vms}[0]{hardware} = { pci => 'x' } }, 'vms[0].hardware.pci' ],
        [ 'an unknown access field', sub { $_[0]{access} = { sudo => JSON::PP::true } }, 'access.sudo' ],
        [ 'boot network', sub { $_[0]{vms}[0]{boot} = 'network' }, 'vms[0].boot must be "disk"' ],
        [ 'boot as a list', sub { $_[0]{vms}[0]{boot} = ['disk'] }, 'vms[0].boot must be "disk"' ],
        [ 'no disks', sub { delete $_[0]{vms}[0]{disks} }, 'vms[0].disks must be a non-empty list' ],
        [ 'an empty disk list', sub { $_[0]{vms}[0]{disks} = [] }, 'vms[0].disks must be a non-empty list' ],
        [ 'a disk that is not an object', sub { $_[0]{vms}[0]{disks} = ['10G'] }, 'vms[0].disks[0] must be an object' ],
        [ 'no nets', sub { delete $_[0]{vms}[0]{nets} }, 'vms[0].nets must be a non-empty list' ],
        [ 'a VM that is not an object', sub { $_[0]{vms} = ['x'] }, 'vms[0] must be an object' ],
        [ 'no VMs', sub { $_[0]{vms} = [] }, 'vms must be a non-empty list' ],
        [ 'a project with a slash', sub { $_[0]{project} = '../x' }, 'project must match' ],
        [ 'an access that is a list', sub { $_[0]{access} = [] }, 'access must be an object' ],
        [ 'a name that differs', sub { $_[0]{name} = 'other' }, 'name is missing or differs' ],
        [ 'no name', sub { delete $_[0]{name} }, 'name is missing or differs' ],
    );
    reset_calls();
    for my $c (@case) {
        my ($what, $mut, $want) = @$c;
        my $d = $base->();
        $mut->($d);
        my ($rc, $out, $err) = tdefine('acme', 'bad', $d);
        is($rc, 3, "$what: refused (3)");
        like($err, qr/^hps-tenant: define bad: \Q$want\E/, "$what: the refusal names it");
        is($out, '', "$what: nothing on stdout");
        ok(!stored('bad'), "$what: nothing written");
        ok(!HPS::Log::is_secret($err), "$what: the text is not withheld by hps-log") or diag $err;
        unlike($err, qr/sch-00|\/srv|lab\b/, "$what: names no host, path or pool");
    }
    is(scalar(provisioning()), 0, 'no refusal sent a provisioning call to a node');
    # what is on the allow list, together
    my $d = $base->();
    $d->{flavour} = 'podman-host';
    $d->{egress} = ['registry.example.org'];
    $d->{access} = { console => JSON::PP::true };
    $d->{vms}[0]{boot} = 'disk';
    $d->{vms}[0]{cpu_max_pct} = 50;
    $d->{vms}[0]{hardware} = { disk_bus => 'scsi', smbios => { vendor => 'Acme', product => 'Box' } };
    $d->{vms}[0]{nets} = [ { net => 'mgmt', model => 'e1000e' }, 'mgmt' ];
    $d->{vms}[0]{seed} = { user_data => "#cloud-config\nhostname: bad\n" };
    $d->{project} = 'acme-site.1';
    my ($rc, $out, $err) = tdefine('acme', 'bad', $d);
    is($rc, 0, 'the allowed fields, together: accepted') or diag $err;
    my $s = def_of('bad');
    is($s->{project}, 'acme-site.1', 'a project of its own');
    is($s->{vms}[0]{nets}[0]{model}, 'e1000e', 'a NIC model');
    # ssh_keys: the existing check
    ($rc, $out, $err) = tdefine('acme', 'bad', { %{ TenantFixture::tdef('bad') }, access => { ssh_keys => ['not a key'] } }, '--replace');
    is($rc, 3, 'a bad ssh_keys line: refused by the existing check');
    unlike($err, qr/\/srv/, 'with no path in it');
}

#--- an image the boot server does not hold; a net outside the allocation
{
    my $d = TenantFixture::tdef('img');
    $d->{vms}[0]{image} = 'windows-3-1';
    my ($rc, $out, $err) = tdefine('acme', 'img', $d);
    is($rc, 3, 'an image that is not in the catalogue: refused');
    like($err, qr/image 'windows-3-1' is not in the catalogue/, 'by the existing check');
    ok(!stored('img'), 'nothing written');
    ($rc, $out, $err) = tdefine('acme', 'img', TenantFixture::tdef('img', nets => ['db']));
    is($rc, 3, 'a net that is not in the allocation: refused');
    like($err, qr/network 'db' is not in the allocation \(allowed: mgmt\)/, 'naming it and the allowed ones');
    ($rc, $out, $err) = tdefine('acme', 'img', TenantFixture::tdef('img', nets => ['nonet']));
    is($rc, 3, 'a net that is not in the layout: refused');
    ok(!stored('img'), 'nothing written');
}

#--- the allocation holds a tenant's define
{
    for my $n (qw(web forced bad acme-old)) { unlink $wl->definition_path($n) }
    my ($rc, $out, $err) = tdefine('acme', 'm1', TenantFixture::tdef('m1', mem => 3000));
    is($rc, 0, 'memory within the allocation') or diag $err;
    ($rc, $out, $err) = tdefine('acme', 'm2', TenantFixture::tdef('m2', mem => 1100));
    is($rc, 3, 'memory over: refused (3)');
    like($err, qr/^hps-tenant: define m2: tenant acme: memory would exceed the allocation: limit 4096 MiB, in use 3000 MiB, requested 1100 MiB; 1096 MiB remain$/, 'the figure, the limit, the use and the request');
    ok(!stored('m2'), 'nothing written');
    ($rc) = tdefine('acme', 'm2', TenantFixture::tdef('m2', vcpus => 4));
    is($rc, 3, 'vcpus over');
    ($rc) = tdefine('acme', 'm3', TenantFixture::tdef('m3', disk => '200G', mem => 256));
    is($rc, 3, 'disk over');
    TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    # no allocation, none for a host
    ($rc, $out, $err) = tdefine('beta', 'b1', TenantFixture::tdef('b1'));
    is($rc, 3, 'a tenant with no allocation: refused');
    like($err, qr/tenant beta has no allocation: the HPS operator sets one/, 'with the reason');
    TenantFixture::alloc($f, 'beta', host => undef);
    ($rc, $out, $err) = tdefine('beta', 'b1', TenantFixture::tdef('b1'));
    is($rc, 3, 'an allocation that names no host: refused');
    like($err, qr/names no compute host/, 'with the reason');
    ok(!stored('b1'), 'nothing written');
    TenantFixture::alloc($f, 'beta', host => 'no-such-host');
    ($rc, $out, $err) = tdefine('beta', 'b1', TenantFixture::tdef('b1'));
    is($rc, 1, 'a host that does not resolve: failed (1), not placed');
    like($err, qr/^hps-tenant: define b1: failed; the HPS operator has the detail$/, 'one generic line');
    unlike($err, qr/no-such-host/, 'which does not name the host');
    TenantFixture::alloc($f, 'beta', host => 'sch-001');
    # the room: a node that cannot be read, a host with no room
    {
        local $ENV{FAKE_HOST_RESOURCES} = "node says hi\n";
        TenantFixture::alloc($f, 'acme', mem_mib => 16384, vcpus => 64, disk_gib => 500, workloads => 50);
        ($rc, $out, $err) = tdefine('acme', 'room1', TenantFixture::tdef('room1', mem => 256));
        is($rc, 1, 'a room that cannot be read: failed, not passed');
        is($err, "hps-tenant: define room1: failed; the HPS operator has the detail\n", 'with the one generic line, which names no host');
        ok(!stored('room1'), 'nothing written');
    }
    {
        local $ENV{FAKE_HOST_RESOURCES} = "RESERVE guest_mem_max_mib=3500 cpus=4 guest_cpus=-\n";
        ($rc, $out, $err) = tdefine('acme', 'room2', TenantFixture::tdef('room2', mem => 1000));
        is($rc, 3, 'no room on the compute host: refused');
        is($err, "hps-tenant: define room2: the cluster has no room for this workload; the HPS operator has the detail\n", 'the one text: no host, no figure');
        ok(!stored('room2'), 'nothing written');
    }
}

#--- names are global: one refusal, whoever has the name
{
    TenantFixture::alloc($f, 'acme', mem_mib => 65536, vcpus => 64, disk_gib => 2000, workloads => 50);
    reset_calls();
    my %msg;
    for my $case ([ 'another tenant\'s', 'beta-web' ], [ 'another tenant\'s, not created', 'acme-old-x' ], [ 'no tenant\'s', 'loose' ], [ 'a prefix tenant\'s', 'evil-web' ]) {
        my ($what, $name) = @$case;
        next if $name eq 'acme-old-x';
        my ($rc, $out, $err) = tdefine('acme', $name, TenantFixture::tdef($name));
        is($rc, 3, "define of $what name: refused");
        is($err, "hps-tenant: the name $name is not available\n", "$what name: the one text");
        $msg{$what} = norm($err, $name);
        is($out, '', 'nothing on stdout');
    }
    is_deeply([ values %msg ], [ ($msg{'no tenant\'s'}) x 3 ], 'the same text for every owner, once the typed name is masked');
    unlike(join('', values %msg), qr/beta|acme-evil|of tenant/, 'it does not say whose');
    my $before = TenantFixture::slurp($wl->definition_path('beta-web'));
    tdefine('acme', 'beta-web', TenantFixture::tdef('beta-web'));
    is(TenantFixture::slurp($wl->definition_path('beta-web')), $before, 'the other tenant\'s definition is untouched');
    # a name that exists only as a record (the definition was removed)
    unlink $wl->definition_path('beta-web');
    my ($rc, $out, $err) = tdefine('acme', 'beta-web', TenantFixture::tdef('beta-web'));
    is($rc, 3, 'a name that exists only as another tenant\'s record: not available');
    is($err, "hps-tenant: the name beta-web is not available\n", 'the same text');
    StorageFixture::write_def($f, TenantFixture::odef('beta-web', 'beta'));
    # --replace on a name that is not its own: the single refusal of hps-tenant, the same for all
    my %r;
    for my $name ('beta-web', 'loose', 'evil-web', 'ghost') {
        ($rc, $out, $err) = tdefine('acme', $name, TenantFixture::tdef($name), '--replace');
        is($rc, 3, "--replace of $name: refused");
        like($err, qr/\Ahps-tenant: no workload \Q$name\E of tenant acme\n\z/, "--replace of $name: the one refusal text");
        $r{$name} = norm($err, $name);
    }
    is_deeply([ @r{qw(beta-web loose evil-web)} ], [ ($r{ghost}) x 3 ], '--replace: the same text for another\'s, none\'s and missing');
    # an invalid name is a usage error, nothing more
    ($rc, $out, $err) = tdefine('acme', 'Bad Name', TenantFixture::tdef('x'));
    is($rc, 2, 'an invalid name: usage (2)');
    # a VM name that is taken: by another workload's VM and by a registered host
    ($rc, $out, $err) = tdefine('acme', 'vmname1', do { my $d = TenantFixture::tdef('vmname1'); $d->{vms}[0]{name} = 'beta-web-vm'; $d });
    is($rc, 3, 'a VM named like another workload\'s VM: refused');
    is($err, "hps-tenant: define vmname1: the name beta-web-vm is not available\n", 'the same words');
    ($rc, $out, $err) = tdefine('acme', 'vmname2', do { my $d = TenantFixture::tdef('vmname2'); $d->{vms}[0]{name} = 'sch-001'; $d });
    is($rc, 3, 'a VM named like a registered host: refused');
    ($rc) = tdefine('acme', 'vmname3', do { my $d = TenantFixture::tdef('vmname3'); $d->{vms}[0]{name} = 'sch'; $d });
    is($rc, 0, 'a VM name that only starts like a host name: accepted');
    ($rc) = tdefine('acme', 'vmname3', do { my $d = TenantFixture::tdef('vmname3'); $d->{vms}[0]{name} = 'sch'; $d }, '--replace');
    is($rc, 0, 'its own VM name again, on --replace: not a collision with itself');
    ok(!stored('vmname1') && !stored('vmname2'), 'nothing written');
}

#--- the input
{
    my ($rc, $out, $err) = tdefine('acme', 'in1', '');
    is($rc, 3, 'no input: refused');
    like($err, qr/the definition is not valid JSON/, 'with the reason');
    ($rc, $out, $err) = tdefine('acme', 'in1', '{ nope');
    is($rc, 3, 'input that is not JSON: refused');
    ($rc, $out, $err) = tdefine('acme', 'in1', '[1,2]');
    is($rc, 3, 'JSON that is not an object: refused');
    like($err, qr/must be a JSON object/, 'says so');
    ($rc, $out, $err) = tdefine('acme', 'in1', 'x' x (1024 * 1024 + 10));
    is($rc, 3, 'input over the size limit: refused');
    ok(!stored('in1'), 'nothing written');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'in1' ]);
    is($rc, 3, 'no stdin at all (the plain verb, with /dev/null): refused');
}

#--- create, destroy and show-definition: only on the tenant's own
{
    my ($rc, $out, $err) = tdefine('acme', 'own', TenantFixture::tdef('own'));
    is($rc, 0, 'a definition to work with');
    reset_calls();
    # show-definition
    ($rc, $out, $err) = tenant('acme', 'show-definition', 'own');
    is($rc, 0, 'show-definition of its own') or diag $err;
    my $v = decode_json($out);
    is($v->{name}, 'own', 'the definition');
    is($v->{vms}[0]{disks}[0]{size}, '10G', 'with its disk size');
    ok(!exists $v->{vms}[0]{disks}[0]{legs}, 'no legs');
    unlike($out, qr/sch-001|"pool"|"host"|compute|mbps|derived|"legs"|priority|"class"|lab\b/, 'no host, pool, limit or internal');
    my ($round) = tdefine('acme', 'own', $out, '--replace', '--dry-run');
    is($round, 0, 'what it shows can be sent back (dry run)');
    # an operator-defined workload of the tenant: what it may not set is not shown
    my $od = TenantFixture::odef('opdef', 'acme');
    $od->{vms}[0]{priority} = 2;
    $od->{vms}[0]{disks}[0]{mbps_max} = 50;
    $od->{vms}[0]{disks}[0]{mbps_max_derived} = 'source text naming sch-001';
    $od->{class} = 1;
    $od->{dns} = ['*'];
    StorageFixture::write_def($f, $od);
    ($rc, $out, $err) = tenant('acme', 'show-definition', 'opdef');
    is($rc, 0, 'show-definition of an operator-defined workload of the tenant');
    unlike($out, qr/priority|mbps|derived|class|dns|sch-001|legs|"pool"|compute/, 'only the allowed fields come back');
    # the refusals: another tenant's, none's, missing, a prefix tenant's: one text
    my %t;
    for my $verb (qw(show-definition create destroy)) {
        for my $case ([ 'another tenant', 'beta-web' ], [ 'no tenant', 'loose' ], [ 'a prefix tenant', 'evil-web' ], [ 'missing', 'ghost' ],
            [ 'a bad name', '../own' ], [ 'a name with a newline', "own\n" ]) {
            my ($what, $name) = @$case;
            ($rc, $out, $err) = tenant('acme', $verb, $name);
            is($rc, 3, "$verb of $what: exit 3");
            is($out, '', "$verb of $what: nothing on stdout");
            like($err, qr/\Ahps-tenant: no workload \S* of tenant acme\n\z/, "$verb of $what: the one refusal line");
            $t{$verb}{$what} = norm($err, $name) if $what =~ /^(?:another tenant|no tenant|a prefix tenant|missing)$/;
        }
        is_deeply([ map { $t{$verb}{$_} } 'another tenant', 'no tenant', 'a prefix tenant' ], [ ($t{$verb}{missing}) x 3 ], "$verb: byte-identical text once the typed name is masked");
    }
    is(scalar(provisioning()), 0, 'no refusal sent a provisioning call to a node');
    ($rc, $out, $err) = tenant('acme-evil', 'show-definition', 'own');
    is($rc, 3, 'a prefix of the owner: refused');
    ($rc, $out, $err) = tenant('ac', 'destroy', 'own');
    is($rc, 3, 'the owner as a prefix of the caller: refused');
    ($rc, $out, $err) = tenant('beta', 'create', 'own');
    is($rc, 3, 'another tenant creating it: refused');
    is(scalar(provisioning()), 0, 'still nothing sent');
    ok(!defined DrainFixture::rec($f, 'own'), 'and nothing created');

    # a record and a definition that disagree: not the tenant's
    ($rc, $out, $err) = tdefine('acme', 'split', TenantFixture::tdef('split'));
    DrainFixture::make($f, $wl, 'splitrec', undef, 'created');
    DrainFixture::set_rec($f, 'splitrec', sub { $_[0]{tenant} = 'beta' });
    $od = TenantFixture::odef('splitrec', 'acme');
    StorageFixture::write_def($f, $od);
    ($rc, $out, $err) = tenant('acme', 'destroy', 'splitrec');
    is($rc, 3, 'record says beta, definition says acme: not acme\'s');
    ($rc, $out, $err) = tenant('beta', 'show-definition', 'splitrec');
    is($rc, 3, 'and not beta\'s either');
    is(scalar(provisioning()), 0, 'nothing sent');

    # create
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'create', 'own');
    is($rc, 0, 'create of its own') or diag "$out$err";
    is($out, "create ok: workload own\n", 'one short line');
    is($err, '', 'hps-workload\'s own text is not passed on');
    is(DrainFixture::rec($f, 'own')->{tenant}, 'acme', 'the record carries the tenant');
    ok((grep { /vm-define own-vm/ } TenantFixture::calls($tmp)), 'vm-define was sent');
    ($rc, $out, $err) = tenant('acme', 'create', 'own');
    is($rc, 1, 'create again: not done (1)');
    like($err, qr/^hps-tenant: create own: the workload exists already$/, 'one line');
    ($rc, $out, $err) = tenant('acme', 'list');
    like($out, qr/^own\s/m, 'it is listed');
    # replace while it exists: the edit (docs/WORKLOADS.md "Editing the definition of a machine that exists")
    ($rc, $out, $err) = tdefine('acme', 'own', TenantFixture::tdef('own', mem => 512, disk => '20G'), '--replace');
    is($rc, 3, 'replace of a created workload with a disk made larger: refused, with the field');
    like($err, qr/is not changed: .*REFUSED .*disk root size/, 'it names the field');
    unlike($err, qr/\/srv|instead: hps-workload/, 'with no path and no operator verb');
    is(def_of('own')->{vms}[0]{memory_mib}, 1024, 'the definition is untouched');
    ($rc, $out, $err) = tdefine('acme', 'own', TenantFixture::tdef('own', mem => 512), '--replace');
    is($rc, 0, 'replace of a created workload with a changed memory: done');
    like($out, qr/NEXT START\s+vm own-vm memory_mib: 1024 -> 512/, 'it says the change is applied at the next start');
    is(def_of('own')->{vms}[0]{memory_mib}, 512, 'the definition has it');
    TenantFixture::tdef('own');
    ($rc, $out, $err) = tdefine('acme', 'own', TenantFixture::tdef('own', mem => 1024), '--replace');
    is($rc, 0, 'and back');

    # destroy
    reset_calls();
    ($rc, $out, $err) = tenant('acme', 'destroy', 'own');
    is($rc, 0, 'destroy of its own') or diag "$out$err";
    is($out, "destroy ok: workload own (definition kept; destroy --forget removes it)\n", 'one short line');
    is($err, '', 'no node-level text');
    ok(!defined DrainFixture::rec($f, 'own'), 'the record is gone');
    ok(stored('own'), 'the definition is kept');
    ok((grep { /storage-zvol-destroy/ } TenantFixture::calls($tmp)), 'the zvol was destroyed through hps-workload destroy');
    ($rc, $out, $err) = tenant('acme', 'destroy', 'own');
    is($rc, 1, 'destroy of a definition that is not created, without --forget: not done');
    like($err, qr/it is not created; destroy --forget removes its definition/, 'says what to do');
    ($rc, $out, $err) = tenant('acme', 'destroy', 'own', '--forget');
    is($rc, 0, 'destroy --forget of a definition that was never created') or diag $err;
    like($out, qr/definition removed/, 'says so');
    ok(!stored('own'), 'the definition is gone');
    ($rc, $out, $err) = tenant('acme', 'destroy', 'own', '--forget');
    is($rc, 3, 'once it is gone it is a missing workload: the one refusal');
    # destroy --forget of a created one
    tdefine('acme', 'own2', TenantFixture::tdef('own2', mem => 256));
    tenant('acme', 'create', 'own2');
    ($rc, $out, $err) = tenant('acme', 'destroy', 'own2', '--forget', '--json');
    is($rc, 0, 'destroy --forget --json of a created workload') or diag "$out$err";
    is_deeply(decode_json($out), { workload => 'own2', tenant => 'acme', verb => 'destroy', ok => JSON::PP::true }, 'the JSON result');
    ok(!stored('own2') && !defined DrainFixture::rec($f, 'own2'), 'definition and record gone');
    # a failing node: one generic line
    tdefine('acme', 'own3', TenantFixture::tdef('own3', mem => 256));
    {
        local $ENV{FAKE_RUN_RC} = 1;
        ($rc, $out, $err) = tenant('acme', 'create', 'own3');
        is($rc, 1, 'create with a failing node: failed (1)');
        like($err, qr/^hps-tenant: create own3: create failed; the HPS operator has the detail$/, 'one generic line');
        unlike($out . $err, qr/no registered agent|hps-run|sch-001/, 'no node text, no host');
    }
}

#--- disks already mirrored at the hypervisor: the allocation names the mirror host, prepare writes two legs
{
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    reset_calls();
    my ($rc, $out, $err) = tdefine('mirt', 'mir1', TenantFixture::tdef('mir1', disk => '10G'));
    is($rc, 0, 'a mirrored tenant defines') or diag $err;
    is($out, "define ok: workload mir1 defined (VMs: mir1-vm)\n", 'the same one short line');
    my $d = def_of('mir1');
    is_deeply($d->{vms}[0]{disks}[0]{legs},
        [ { host => 'sch-001', pool => 'lab' }, { host => 'sch-002', iqn => 'iqn.2026-11.hps.lab:sch-002:mir1-mir1-vm-root', managed => JSON::PP::true } ],
        'the stored disk has two legs: local on the compute host, the second on the mirror host, as an operator writes them');
    is_deeply({ map { $_ => 1 } map { keys %$_ } @{ $d->{vms}[0]{disks}[0]{legs} } }, { host => 1, pool => 1, iqn => 1, managed => 1 }, 'only host, pool, iqn and the managed mark (no portal: create resolves it)');
    # the operator's own define accepts the same text: the same rules
    my $dry = eval { $wl->define('mir1', TenantFixture::js($d), replace => 1, dry_run => 1); 1 };
    ok($dry, 'the stored definition passes define as an operator would send it') or diag $@;
    my $sum = HPS::Capacity::summarise('mir1', $d);
    is($sum->{disk_mib}, 20480, 'a 10G mirrored disk counts 20 GiB: every leg at full size');
    is(scalar(@{ $sum->{legs} }), 2, 'two legs counted');
    is(scalar(provisioning()), 0, 'define sends nothing to a node');
    ($rc, $out) = tenant('mirt', 'show-definition', 'mir1');
    ok(!exists decode_json($out)->{vms}[0]{disks}[0]{legs}, 'show-definition shows no legs');
    unlike($out, qr/sch-00|iqn|"pool"|"host"|lab\b|mirror/, 'show-definition names no host, pool, iqn or mirror');
    ($rc, $out, $err) = tdefine('mirt', 'mir1', TenantFixture::tdef('mir1'), '--dry-run', '--replace', '--json');
    unlike($out . $err, qr/sch-00|iqn|"pool"|lab\b|mirror/, 'define --json names no host, pool, iqn or mirror');
    ($rc, $out, $err) = tenant('mirt', 'list');
    unlike($out . $err, qr/sch-00|iqn|"pool"|lab\b|mirror/, 'list names no host, pool, iqn or mirror');
    ($rc, $out, $err) = tenant('mirt', 'status', 'mir1');
    unlike($out . $err, qr/sch-00|iqn|"pool"|mirror/, 'status names no host, pool, iqn or mirror');

    # create makes the second leg itself; the tenant is told nothing of it
    $f->{reg}->host_set($TenantFixture::MAC2, 'IP', '192.0.2.12');
    $f->{reg}->host_set($StorageFixture::MAC, 'IP', '192.0.2.11');
    reset_calls();
    ($rc, $out, $err) = tenant('mirt', 'create', 'mir1');
    is($rc, 0, 'a mirrored tenant creates, with no operator step') or diag $err;
    is($out, "create ok: workload mir1\n", 'one short line');
    my @made = grep { /storage-zvol-create|iscsi-export/ } TenantFixture::calls($tmp);
    is(scalar(@made), 3, 'the node was asked for the local zvol, the leg\'s zvol and its export') or diag join "\n", @made;
    unlike($out . $err, qr/sch-00|iqn|"pool"|lab\b|mirror/, 'create names no host, pool, iqn or mirror');
    ($rc, $out, $err) = tenant('mirt', 'destroy', 'mir1', '--forget');
    is($rc, 0, 'destroy --forget') or diag $err;
    ok((grep { /iscsi-unexport/ } TenantFixture::calls($tmp)), 'destroy asked the node to remove the export');
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    tdefine('mirt', 'mir1', TenantFixture::tdef('mir1', disk => '10G'));
    {
        local $ENV{FAKE_NODE_EXIT} = 1;
        ($rc, $out, $err) = tenant('mirt', 'create', 'mir1');
        is($rc, 1, 'a create the node fails: failed');
        is($err, "hps-tenant: create mir1: create failed; the HPS operator has the detail\n", 'the one generic line, no host');
    }
    ($rc, $out, $err) = tenant('mirt', 'destroy', 'mir1', '--forget');
    is($rc, 0, 'destroy --forget clears what the failed create left') or diag $err;
    ($rc) = tdefine('mirt', 'mir1', TenantFixture::tdef('mir1', disk => '10G'));
    is($rc, 0, 'defined again for the figures below');

    # two disks: each gets its own second leg
    my $two = TenantFixture::tdef('mir2');
    push @{ $two->{vms}[0]{disks} }, { name => 'data', size => '5G' };
    ($rc, $out, $err) = tdefine('mirt', 'mir2', $two);
    is($rc, 0, 'a two-disk VM defines') or diag $err;
    my @iqn = map { $_->{legs}[1]{iqn} } @{ def_of('mir2')->{vms}[0]{disks} };
    is_deeply(\@iqn, [ 'iqn.2026-11.hps.lab:sch-002:mir2-mir2-vm-root', 'iqn.2026-11.hps.lab:sch-002:mir2-mir2-vm-data' ], 'one distinct target name for each disk');

    # a tenant still may not name legs, hosts or pools
    my $bad = TenantFixture::tdef('mir3');
    $bad->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' } ];
    ($rc, $out, $err) = tdefine('mirt', 'mir3', $bad);
    is($rc, 3, 'a tenant that names legs: refused') or diag $err;
    unlike($err, qr/sch-00|iqn/, 'and told nothing of hosts');
    ok(!stored('mir3'), 'nothing written');

    # the disk figure doubles: 100 GiB allows five 10G disks of two legs, not six
    TenantFixture::alloc($f, 'mirt', mem_mib => 8192, vcpus => 8, disk_gib => 50, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    # mir1 (20) and mir2 (30) are in use: 50 of 50
    ($rc, $out, $err) = tdefine('mirt', 'mir4', TenantFixture::tdef('mir4', disk => '1G', mem => 256));
    is($rc, 3, 'a mirrored disk over the allocation: refused') or diag $err;
    is($err, "hps-tenant: define mir4: tenant mirt: disk would exceed the allocation: limit 50 GiB, in use 50 GiB, requested 2 GiB; 0 GiB remain\n",
        'the refusal states the limit, the use and the request, all as the cluster spends them');
    ok(HPS::Log::is_secret($err) ? 0 : 1, 'the refusal is not withheld by hps-log');
    ok(!stored('mir4'), 'nothing written');
    unlink $wl->definition_path($_) for qw(mir1 mir2);

    # single copy: one leg
    ($rc, $out, $err) = tdefine('acme', 'solo1', TenantFixture::tdef('solo1'));
    is($rc, 0, 'a single-copy tenant defines');
    is(scalar(@{ def_of('solo1')->{vms}[0]{disks}[0]{legs} }), 1, 'one leg');
    unlink $wl->definition_path('solo1');
}

#--- an allocation stored before the choice existed: neither answer
{
    $f->{reg}->cluster_set('lab', 'tenant_allocation_oldt', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001' });
    reset_calls();
    my ($rc, $out, $err) = tdefine('oldt', 'old1', TenantFixture::tdef('old1'));
    is($rc, 3, 'a tenant define under an allocation with no choice: refused (3)');
    is($err, "hps-tenant: define old1: the allocation of tenant oldt does not say where the disks go: the HPS operator sets two disk hosts (mirrored) or one disk host with single copy on it\n",
        'the reason tells the operator what to set');
    ok(!HPS::Log::is_secret($err), 'not withheld by hps-log');
    unlike($err, qr/sch-00/, 'and names no host');
    ok(!stored('old1'), 'nothing written');
    is(scalar(provisioning()), 0, 'nothing sent to a node');
    # a dry run is refused the same
    ($rc) = tdefine('oldt', 'old1', TenantFixture::tdef('old1'), '--dry-run');
    is($rc, 3, 'a dry run: refused too');
    # the operator's define for that tenant is not held by it
    my $ok = eval { $wl->define('old2', TenantFixture::js(TenantFixture::odef('old2', 'oldt'))); 1 };
    ok($ok, 'an operator define for the tenant is unaffected') or diag $@;
    unlink $wl->definition_path('old2');
}

#--- --replace after the allocation's placement changed
{
    TenantFixture::alloc($f, 'repl', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    my ($rc, $out, $err) = tdefine('repl', 'rp1', TenantFixture::tdef('rp1'));
    is($rc, 0, 'defined under single copy') or diag $err;
    is(scalar(@{ def_of('rp1')->{vms}[0]{disks}[0]{legs} }), 1, 'one leg');
    TenantFixture::alloc($f, 'repl', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    ($rc, $out, $err) = tdefine('repl', 'rp1', TenantFixture::tdef('rp1'), '--replace');
    is($rc, 0, '--replace after the allocation was changed to mirrored') or diag $err;
    is_deeply([ map { $_->{host} } @{ def_of('rp1')->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001', 'sch-002' ], 'the new definition has the current placement: two legs');
    # created under the old rule: the definition cannot be replaced, so it keeps what it was created with
    TenantFixture::alloc($f, 'repl', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    ($rc, $out, $err) = tdefine('repl', 'rp2', TenantFixture::tdef('rp2'));
    is($rc, 0, 'a second workload, single copy') or diag $err;
    $wl->run('create', 'rp2');
    # (the stored definition before the edit is what create built)
    TenantFixture::alloc($f, 'repl', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001', disk_hosts => ['sch-001', 'sch-002']);
    ($rc, $out, $err) = tdefine('repl', 'rp2', TenantFixture::tdef('rp2'), '--replace');
    is($rc, 0, '--replace of a created workload after the placement changed: accepted, and differs in nothing');
    is_deeply([ map { $_->{host} } @{ def_of('rp2')->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001' ], 'its disks keep the legs it was created with: an edit never moves a disk');
    ($rc, $out, $err) = tenant('repl', 'destroy', 'rp2', '--forget');
    is($rc, 0, 'destroy --forget frees the name') or diag $err;
    ($rc, $out, $err) = tdefine('repl', 'rp2', TenantFixture::tdef('rp2'));
    is($rc, 0, 'defined again under the new placement') or diag $err;
    is(scalar(@{ def_of('rp2')->{vms}[0]{disks}[0]{legs} }), 2, 'two legs now');
    unlink $wl->definition_path($_) for qw(rp1 rp2);
}

#--- options
{
    my %case = (
        '--replace on create'    => [ 'acme', 'create', 'own', '--replace' ],
        '--forget on define'     => [ 'acme', 'define', 'own', '--forget' ],
        '--dry-run on destroy'   => [ 'acme', 'destroy', 'own', '--dry-run' ],
        '--forget on start'      => [ 'acme', 'start', 'own', '--forget' ],
        '--json on show-definition' => [ 'acme', 'show-definition', 'own', '--json' ],
        '--replace twice'        => [ 'acme', 'define', 'own', '--replace', '--replace' ],
        'define without a name'  => [ 'acme', 'define' ],
        'define with two names'  => [ 'acme', 'define', 'a', 'b' ],
        'destroy with two names' => [ 'acme', 'destroy', 'a', 'b' ],
        'create without a name'  => [ 'acme', 'create' ],
        'set'                    => [ 'acme', 'set', 'own', '--tenant', 'beta' ],
        'grow-disk'              => [ 'acme', 'grow-disk', 'own' ],
        'undefine'               => [ 'acme', 'undefine', 'own' ],
        '--vm on destroy'        => [ 'acme', 'destroy', 'own', '--vm', 'x' ],
    );
    reset_calls();
    for my $what (sort keys %case) {
        my ($rc, $out) = TenantFixture::run_cli($tmp, 'hps-tenant', $case{$what}, stdin => '{}');
        is($rc, 2, "usage: $what -> 2");
        is($out, '', "usage: $what: no output");
    }
    is(scalar(provisioning()), 0, 'usage errors send nothing');
}

done_testing;
