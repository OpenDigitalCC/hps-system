#!/usr/bin/env perl
# Adopt or ignore, audit, then role (docs/OPERATOR.md "Adopt, audit, role"): the verbs offered, adopt, ignore, unignore,
# roles; the refusals; assign's audit and eligibility check under onboard_new_machines=offer; the hardware labels; the key.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use JSON::PP ();
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::AuditFacts;
use HPS::Roles;
use HPS::Labels;
use HPS::ClusterConfig;

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
local $ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->os_set('x86_64:nixos:26.05', 'kernel', 'bzImage');

my @log;
my $ob = HPS::Onboard->new(registry => $reg, logger => sub { push @log, "$_[0] $_[1]" });
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; return ref $@ ? $@ : undef }
my $T = JSON::PP::true;
my $F = JSON::PP::false;

# An hps-audit/1 document: disks => [[name, size, tran, rota, rm]], virt, gpu, nic speed.
sub audit {
    my (%o) = @_;
    my @disks = map { { name => $_->[0], type => 'disk', size => $_->[1], tran => $_->[2] // 'sata',
                        rota => ($_->[3] ? $T : $F), rm => ($_->[4] ? $T : $F), ro => $F, model => 'M' } } @{ $o{disks} // [] };
    return {
        schema => 'hps-audit/1',
        dmi => { sys_vendor => 'ACME', product_name => 'Box 1', product_serial => 'SN1' },
        cpu => { lscpu => [ { field => 'CPU(s):', data => '8' }, { field => 'Model name:', data => 'Test CPU' },
                            { field => 'Socket(s):', data => '1' }, { field => 'Flags:', data => ($o{virt} ? 'fpu vmx sse' : 'fpu sse') } ] },
        memory => { MemTotal => 16777216 },
        block => { blockdevices => \@disks },
        net => { nics => [ { ifname => 'eno1', mac => 'aa:bb:cc:00:00:01', physical => $T, driver => 'e1000e', speed => ($o{nic} // '1000') } ] },
        pci => ($o{gpu} ? qq(01:00.0 "3D controller" "NVIDIA Corporation" "GA100 [A100 PCIe 40GB]" -r a1 "NVIDIA Corporation" "x"\n) : ''),
        disk_by_id => '', blkid => '', zpool_import => '',
    };
}
my $GOOD = audit(disks => [ [ sda => '28.0G' ], [ sdb => '931.5G' ] ], virt => 1, gpu => 1, nic => '10000');

# --- the key ------------------------------------------------------------------------------------
my %q = map { $_->{key} => $_ } HPS::ClusterConfig::questions();
ok($q{onboard_new_machines}, 'the catalogue declares onboard_new_machines');
is($q{onboard_new_machines}{default}, 'audit', 'its default is audit (unset means audit)');
is($q{onboard_new_machines}{rule}, 'enum:offer,audit', 'its rule lists offer and audit');
is(scalar HPS::ClusterConfig::validate_value($q{onboard_new_machines}, 'offer'), undef, 'offer is valid');
is(scalar HPS::ClusterConfig::validate_value($q{onboard_new_machines}, 'audit'), undef, 'audit is valid');
ok(defined HPS::ClusterConfig::validate_value($q{onboard_new_machines}, 'maybe'), 'another word is refused');
is($ob->onboard_mode, 'audit', 'a cluster with the key unset audits at once');
$reg->cluster_set('lab', 'onboard_new_machines', 'offer');
is($ob->onboard_mode, 'offer', 'offer is read');
$reg->cluster_set('lab', 'onboard_new_machines', 'nonsense');
is($ob->onboard_mode, 'audit', 'a value that is not offer is audit');
$reg->cluster_set('lab', 'onboard_new_machines', 'offer');

# --- offered, adopt, ignore, unignore ---------------------------------------------------------------
my ($m1, $m2, $m3) = ('52:54:00:00:01:01', '52:54:00:00:01:02', '52:54:00:00:01:03');
for my $m ($m1, $m2, $m3) {
    $reg->host_set($m, 'STATE', 'OFFERED');
    $reg->host_set($m, 'initialised_at', '2026-12-15T10:00:0' . substr($m, -1) . '+00:00');
    $reg->host_set($m, 'offer_ip', '10.99.1.5' . substr($m, -1));
    $reg->host_set($m, 'offer_count', 3);
}
$reg->host_set($m1, 'offer_vendor', 'ACME');
my @o = $ob->offered;
is(scalar @o, 3, 'offered lists the three machines');
is($o[0]{mac}, '525400000101', 'first seen first');
is($o[0]{vendor}, 'ACME', 'the SMBIOS vendor is shown when it was recorded');
is($o[0]{requests}, 3, 'the request count is shown');
is($o[0]{address}, '10.99.1.51', 'the address it asked from is shown');
ok(!$reg->host_exists($m1, 'audit'), 'an offered machine has no audit');

my $e = err_of(sub { $ob->adopt('52:54:00:99:99:99') });
is($e && $e->kind, 'notfound', 'adopt of an unknown machine is not found');
my $held = '52:54:00:00:02:01';
$reg->host_set($held, 'STATE', 'HELD');
$e = err_of(sub { $ob->adopt($held) });
is($e && $e->kind, 'refused', 'adopt of a machine that is not offered is refused');
like($e->message, qr/only OFFERED machines can be adopted/, 'and says so');

my $r = $ob->adopt($m1, dry_run => 1);
is($r->{dry_run}, 1, 'adopt --dry-run says it is a dry run');
is($reg->host_get($m1, 'STATE'), 'OFFERED', 'a dry run writes nothing');
$r = $ob->adopt($m1);
is($reg->host_get($m1, 'STATE'), 'HELD', 'adopt moves the machine to HELD (the audit path)');
ok($reg->host_exists($m1, 'adopted_at'), 'adopted_at is recorded');
is($reg->host_get($m2, 'STATE'), 'OFFERED', 'adopting one machine leaves the others offered');
$r = $ob->adopt('all');
is(scalar @{ $r->{adopted} }, 2, 'adopt all adopts every offered machine');
is($reg->host_get($_, 'STATE'), 'HELD', "adopt all: $_ is held") for ($m2, $m3);
$r = $ob->adopt('all');
is(scalar @{ $r->{adopted} }, 0, 'adopt all with none offered adopts none');
ok(scalar(grep { /adopted/ } @log) >= 3, 'each adoption logs an event line');

# ignore
my ($i1, $i2) = ('52:54:00:00:03:01', '52:54:00:00:03:02');
$reg->host_set($_, 'STATE', 'OFFERED') for ($i1, $i2);
$r = $ob->ignore($i1, dry_run => 1);
is($reg->host_get($i1, 'STATE'), 'OFFERED', 'ignore --dry-run writes nothing');
$r = $ob->ignore($i1);
is($reg->host_get($i1, 'STATE'), 'IGNORED', 'ignore sets IGNORED');
ok($reg->host_exists($i1, 'ignored_at'), 'ignored_at is recorded');
is($ob->ignore($i1)->{changed}, 0, 'ignoring twice changes nothing');
my @still = $ob->offered;
ok(!grep({ $_->{mac} eq '525400000301' } @still), 'an ignored machine is not offered');
my @ig = $ob->offered(ignored => 1);
is(scalar @ig, 1, 'offered --ignored lists the ignored machine');
$e = err_of(sub { $ob->adopt($i1) });
is($e && $e->kind, 'refused', 'an ignored machine cannot be adopted');
like($e->message, qr/unignore/, 'and the refusal names unignore');
$r = $ob->unignore($i1);
is($reg->host_get($i1, 'STATE'), 'OFFERED', 'unignore returns it to OFFERED');
ok(!$reg->host_exists($i1, 'ignored_at'), 'ignored_at is removed');
$e = err_of(sub { $ob->unignore($i2) });
is($e && $e->kind, 'refused', 'unignore of a machine that is not ignored is refused');

# ignore refused for a machine with a role
my ($as, $ps) = ('52:54:00:00:04:01', '52:54:00:00:04:02');
$reg->host_set($as, 'STATE', 'NETWORK_BOOT');
$reg->host_set($as, 'TYPE', 'TCH');
$reg->host_set($ps, 'STATE', 'UNMANAGED');
$reg->host_set($ps, 'TYPE', 'BSL');
for my $m ($as, $ps) {
    $e = err_of(sub { $ob->ignore($m) });
    is($e && $e->kind, 'refused', "ignore of $m (a machine with a role) is refused");
    like($e->message, qr/only an OFFERED or HELD machine can be ignored/, 'the refusal says why');
}
is($reg->host_get($as, 'STATE'), 'NETWORK_BOOT', 'a refused ignore changes nothing');

# --- forget works on offered and ignored records -------------------------------------------------
my $fg = $ob->forget($i1);
ok(!$reg->host_exists($i1), 'forget removes an offered record');
$reg->host_set($i2, 'STATE', 'IGNORED');
$ob->forget($i2);
ok(!$reg->host_exists($i2), 'forget removes an ignored record');

# --- roles: refused without an audit, facts and rows with one ----------------------------------------
$e = err_of(sub { $ob->roles($m2) });
is($e && $e->kind, 'refused', 'roles of an unaudited machine is refused');
like($e->message, qr/has not been audited/, 'with the reason');

sub rolemap { my ($res) = @_; return { map { $_->{role} => $_ } @{ $res->{roles} } } }
$reg->host_set($m2, 'audit', $GOOD);
my $res = $ob->roles($m2);
my $rm = rolemap($res);
is(scalar @{ $res->{roles} }, 8, 'eight roles are listed');
ok($rm->{sch}{eligible} && $rm->{sch}{available}, 'storage host: eligible with disks');
like($rm->{sch}{why}, qr/2 whole disks/, 'and the reason counts the disks');
ok($rm->{tch}{eligible}, 'compute host: eligible with hardware virtualisation');
ok($rm->{base}{eligible}, 'base host: eligible with hardware virtualisation');
ok($rm->{cnh}{eligible}, 'container host: eligible');
ok($rm->{bld}{eligible}, 'builder: eligible with a disk');
ok($rm->{bsl}{eligible}, 'layer host: eligible, a 931.5 GiB disk is over the minimum');
like($rm->{bsl}{why}, qr/a boot disk of 28\.0 GiB \(the layer needs 25\.5 GiB\)/, 'the layer minimum is 25.5 GiB (26115 MiB)');
ok(!$rm->{drh}{available} && !$rm->{drh}{eligible}, 'DRH is not available');
is($rm->{drh}{why}, 'not designed yet', 'with the reason');
ok(!$rm->{'tch-docker'}{available}, 'a Docker host is not available');
like($rm->{'tch-docker'}{why}, qr/boot_TCH_DOCKER/, 'the reason names the original menu item');
is($res->{facts}{data_disk_count}, 2, 'facts: two data disks');
is($res->{facts}{cpu}{virt}, 1, 'facts: virtualisation');
is($res->{facts}{memory_mib}, 16384, 'facts: memory');
is($res->{facts}{max_nic_mbps}, 10000, 'facts: fastest NIC');
is(scalar @{ $res->{facts}{gpus} }, 1, 'facts: one GPU');
is($res->{facts}{machine}{serial}, 'SN1', 'facts: serial');
ok($rm->{sch}{source} =~ /Storage\.pm/, 'every rule names its source');

# no disk, no virtualisation, a small boot disk, a big disk
$reg->host_set($m3, 'audit', audit(disks => [], virt => 0));
$rm = rolemap($ob->roles($m3));
ok(!$rm->{sch}{eligible}, 'no disk: storage host not eligible');
like($rm->{sch}{why}, qr/needs at least one whole disk/, 'with the reason');
ok(!$rm->{tch}{eligible}, 'no virtualisation: compute host not eligible');
like($rm->{tch}{why}, qr/no hardware virtualisation/, 'with the reason');
ok(!$rm->{base}{eligible}, 'no virtualisation: base host not eligible');
ok(!$rm->{bld}{eligible}, 'no disk: builder not eligible');
ok(!$rm->{bsl}{eligible}, 'no disk: layer host not eligible');
ok($rm->{cnh}{eligible}, 'no disk, no virtualisation: the container host is still eligible');

my $usb = audit(disks => [ [ sdc => '64G', 'usb', 0, 1 ] ], virt => 1);
$reg->host_set($m3, 'audit', $usb);
$rm = rolemap($ob->roles($m3));
ok(!$rm->{sch}{eligible}, 'a removable USB disk is not a pool disk');
like($rm->{sch}{why}, qr/read-only, removable or on USB/, 'and the reason says so');

$reg->host_set($m3, 'audit', audit(disks => [ [ sda => '26.0G' ] ], virt => 1));
ok(rolemap($ob->roles($m3))->{bsl}{eligible}, 'a 26.0 GiB disk meets the layer minimum');
$reg->host_set($m3, 'audit', audit(disks => [ [ sda => '25.0G' ] ], virt => 1));
ok(!rolemap($ob->roles($m3))->{bsl}{eligible}, 'a 25.0 GiB disk is under the layer minimum');
$reg->host_set($m3, 'audit', audit(disks => [ [ sda => '447.1G' ] ], virt => 1));
ok(rolemap($ob->roles($m3))->{bsl}{eligible}, 'a 447.1 GiB disk is a boot disk');

# an audit that holds no CPU flags or disk list: not checked, and eligible
$reg->host_set($m3, 'audit', { schema => 'hps-audit/1' });
$rm = rolemap($ob->roles($m3));
ok($rm->{sch}{eligible} && !$rm->{sch}{checked}, 'a bare audit: storage host not checked, so not refused');
like($rm->{sch}{why}, qr/^not checked:/, 'and the line says it was not checked');
ok($rm->{drh}{available} ? 0 : 1, 'DRH is still not available on a bare audit');

# a stale audit is not current
$reg->host_set($m3, 'audit_stale', 'true');
$e = err_of(sub { $ob->roles($m3) });
is($e && $e->kind, 'refused', 'a stale audit is not a current audit');
$reg->host_unset($m3, 'audit_stale');

# --- assign: cluster that audits at once (unset) behaves as before -----------------------------------
$reg->cluster_set('lab', 'onboard_new_machines', 'audit');
my ($u, $n) = ('52:54:00:00:05:01', '52:54:00:00:05:02');
$reg->host_set($u, 'STATE', 'HELD');
$ob->assign($u, { type => 'SCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' });
is($reg->host_get($u, 'STATE'), 'NETWORK_BOOT', 'audit mode: an unaudited held machine is assigned, as before');
$reg->host_set($n, 'STATE', 'HELD');
$reg->host_set($n, 'audit', audit(disks => [], virt => 0));
$r = $ob->assign($n, { type => 'TCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' });
is($reg->host_get($n, 'STATE'), 'NETWORK_BOOT', 'audit mode: an ineligible role is assigned');
ok(scalar(grep { /not enforced/ } @{ $r->{notes} }), 'audit mode: the problem is a note');

# --- assign under offer ---------------------------------------------------------------------------------
$reg->cluster_set('lab', 'onboard_new_machines', 'offer');
my ($a1, $a2, $a3, $a4) = map { "52:54:00:00:06:0$_" } 1 .. 4;
$reg->host_set($a1, 'STATE', 'OFFERED');
$e = err_of(sub { $ob->assign($a1, { type => 'SCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
is($e && $e->kind, 'refused', 'offer: an offered machine cannot be assigned');
like($e->message, qr/must be adopted/, 'with the reason');
$reg->host_set($a1, 'STATE', 'IGNORED');
$e = err_of(sub { $ob->assign($a1, { type => 'SCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
like($e->message, qr/IGNORED/, 'an ignored machine cannot be assigned');
$reg->host_set($a2, 'STATE', 'HELD');
$e = err_of(sub { $ob->assign($a2, { type => 'SCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
is($e && $e->kind, 'refused', 'offer: a held machine with no audit cannot be assigned');
like($e->message, qr/must be audited before a role can be assigned/, 'with the owner\'s words');
is($reg->host_get($a2, 'STATE'), 'HELD', 'a refusal changes nothing');

$reg->host_set($a3, 'STATE', 'HELD');
$reg->host_set($a3, 'audit', audit(disks => [], virt => 0));
$e = err_of(sub { $ob->assign($a3, { type => 'SCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
is($e && $e->kind, 'refused', 'offer: a storage host on a machine with no disk is refused');
like($e->message, qr/SCH: no disk/, 'the refusal names the fact');
$e = err_of(sub { $ob->assign($a3, { type => 'TCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
like($e->message, qr/no hardware virtualisation/, 'a compute host without virtualisation is refused');
$e = err_of(sub { $ob->assign($a3, { type => 'DRH', profile => 'STARTER', os => 'x86_64:nixos:26.05' }) });
like($e->message, qr/not designed yet/, 'DRH is refused: not designed yet');
is($reg->host_get($a3, 'STATE'), 'HELD', 'refusals leave the machine held');
@log = ();
$r = $ob->assign($a3, { type => 'TCH', profile => 'STARTER', os => 'x86_64:nixos:26.05', override_eligibility => 1 });
is($reg->host_get($a3, 'STATE'), 'NETWORK_BOOT', '--override-eligibility assigns anyway');
ok(scalar(grep { /override-eligibility/ } @log), 'and logs the override');
ok(scalar(grep { /eligibility overridden/ } @{ $r->{notes} }), 'and prints it');

$reg->host_set($a4, 'STATE', 'HELD');
$reg->host_set($a4, 'audit', $GOOD);
$r = $ob->assign($a4, { type => 'SCH,TCH', profile => 'STARTER', os => 'x86_64:nixos:26.05' });
is($reg->host_get($a4, 'STATE'), 'NETWORK_BOOT', 'an eligible role is assigned');
ok(!grep({ /eligib/ } @{ $r->{notes} }), 'with no eligibility note');

# --- hardware labels ------------------------------------------------------------------------------
my @l = HPS::Labels::derive($GOOD);
is_deeply(\@l, [ 'gpu=nvidia-a100-pcie-40gb', 'hw-disks=2', 'hw-nic10g', 'hw-virt' ], 'derive: gpu model and the hw- notes');
is_deeply([ HPS::Labels::derive(audit(disks => [ [ nvme0n1 => '1.8T', 'nvme' ] ], virt => 0)) ], [ 'hw-disks=1', 'hw-nvme' ], 'derive: nvme disk, no virtualisation, no GPU');
is_deeply([ HPS::Labels::derive({ schema => 'hps-audit/1' }) ], [], 'derive: a bare audit gives no label');
ok(HPS::Labels::valid($_), "$_ is a valid label") for @l;
$reg->host_set($m2, 'audit', $GOOD);
HPS::Labels::store_audit($reg, $m2);
is_deeply([ HPS::Labels::audit($reg, $m2) ], \@l, 'store_audit writes them to labels_audit');
$reg->host_set($m2, 'audit', audit(disks => [ [ sda => '100G' ] ], virt => 0));
HPS::Labels::store_audit($reg, $m2);
is_deeply([ HPS::Labels::audit($reg, $m2) ], [ 'hw-disks=1' ], 'a new audit refreshes them');
$e = err_of(sub { $ob->label_add($m2, 'hw-virt') });
is($e && $e->kind, 'refused', 'label-add refuses a name in the reserved hw- namespace');
like($e->message, qr/reserved/, 'and says so');
$r = $ob->label_add($m2, 'rack-a');
is($r->{changed}, 1, 'a person\'s own note is added');
is_deeply([ HPS::Labels::operator($reg, $m2) ], [ 'rack-a' ], 'in the operator set');
HPS::Labels::store_audit($reg, $m2);
is_deeply([ HPS::Labels::operator($reg, $m2) ], [ 'rack-a' ], 'a new audit does not touch the person\'s notes');

# --- the CLI ----------------------------------------------------------------------------------------
sub run_cli {
    my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-onboard", @_);
    my $out = qx(@cmd 2>&1);
    return ($? >> 8, $out);
}
my $c1 = '52:54:00:00:07:01';
$reg->host_set($c1, 'STATE', 'OFFERED');
$reg->host_set($c1, 'offer_ip', '10.99.1.70');
my ($rc, $out) = run_cli('offered', '--json');
is($rc, 0, 'CLI offered --json exits 0');
my $j = JSON::PP::decode_json($out);
is($j->{mode}, 'offer', 'json: mode');
is($j->{state}, 'OFFERED', 'json: state');
is($j->{machines}[0]{mac}, '525400000701', 'json: a machine row');
is($j->{machines}[0]{address}, '10.99.1.70', 'json: address');
($rc, $out) = run_cli('offered');
like($out, qr/525400000701\s+10\.99\.1\.70/, 'CLI offered prints a table');
($rc, $out) = run_cli('adopt', $c1, '--dry-run', '--json');
is($rc, 0, 'adopt --dry-run --json exits 0');
is(JSON::PP::decode_json($out)->{dry_run}, 1, 'json: dry_run');
is($reg->host_get($c1, 'STATE'), 'OFFERED', 'the dry run wrote nothing');
($rc, $out) = run_cli('adopt', $held);
is($rc, 3, 'CLI adopt of a machine that is not offered exits 3');
like($out, qr/only OFFERED machines can be adopted/, 'with the line');
($rc, $out) = run_cli('ignore', $as);
is($rc, 3, 'CLI ignore of an assigned machine exits 3');
($rc, $out) = run_cli('adopt');
is($rc, 2, 'adopt without an argument exits 2');
($rc, $out) = run_cli('adopt', $c1, '--apply');
is($rc, 2, 'adopt refuses an option it does not take');
($rc, $out) = run_cli('ignore', $c1);
is($rc, 0, 'CLI ignore exits 0');
is($reg->host_get($c1, 'STATE'), 'IGNORED', 'CLI ignore wrote IGNORED');
($rc, $out) = run_cli('offered', '--ignored', '--json');
ok(grep({ $_->{mac} eq '525400000701' } @{ JSON::PP::decode_json($out)->{machines} }), 'offered --ignored --json lists it');
($rc, $out) = run_cli('unignore', $c1);
is($rc, 0, 'CLI unignore exits 0');
($rc, $out) = run_cli('roles', $c1);
is($rc, 3, 'CLI roles of an unaudited machine exits 3');
($rc, $out) = run_cli('roles', $a4, '--json');
is($rc, 0, 'CLI roles --json exits 0');
$j = JSON::PP::decode_json($out);
is(scalar @{ $j->{roles} }, 8, 'json: the roles');
is($j->{roles}[0]{role}, 'sch', 'json: the first role');
ok(JSON::PP::is_bool($j->{roles}[0]{eligible}), 'json: eligible is a boolean');
ok(exists $j->{roles}[0]{why} && exists $j->{roles}[0]{available}, 'json: why and available');
ok(exists $j->{facts}{disks}, 'json: the facts carry the disks');
ok(exists $j->{labels}{audit}, 'json: the labels');
($rc, $out) = run_cli('roles', $a4);
like($out, qr/Roles\n.*sch\s+Storage host\s+eligible/s, 'CLI roles prints the table');
($rc, $out) = run_cli('assign', $a2, '--type', 'SCH', '--profile', 'STARTER', '--os', 'x86_64:nixos:26.05', '--override-eligibility');
is($rc, 3, 'CLI assign of an unaudited machine exits 3 even with --override-eligibility');
($rc, $out) = run_cli('label-add', $a4, 'hw-virt');
is($rc, 3, 'CLI label-add of a reserved name exits 3');
($rc, $out) = run_cli('offered', '--override-eligibility');
is($rc, 2, 'offered refuses --override-eligibility');

done_testing;
