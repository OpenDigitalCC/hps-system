#!/usr/bin/env perl
# hps-onboard retype: a BASE host becomes a bootstrap layer host (BSL,BASE, STATE UNMANAGED) in place, and back. Dry run unless apply.
# What is kept, what is reset, what is refused (nothing written), the way back from retype_prev, the event line, and the CLI.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use JSON::PP ();
use HPS::Registry;
use HPS::Onboard;

sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e ? $e->message : "$e" }

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
local $ENV{USER} = 'tester';
delete $ENV{SUDO_USER};
delete $ENV{ENVEXEC_CALLER_NAME};
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/clusters/lab/services");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');

my $hook = "$base/hook.sh";
my $log = "$base/hook.log";
open(my $hfh, '>', $hook) or die;
print {$hfh} "#!/usr/bin/env bash\necho \"\$*\" >> \"$log\"\ncase \"\$1\" in agent) exit \"\${HOOK_AGENT_RC:-0}\" ;; esac\n";
close $hfh;
chmod 0755, $hook;
sub hook_calls { open(my $fh, '<', $log) or return (); chomp(my @l = <$fh>); close $fh; return @l }

my @events;
my $ob = HPS::Onboard->new(registry => $reg, forget_cmd => $hook, now => sub { 1_800_000_000 }, logger => sub { push @events, "$_[0] $_[1]" });

my $m = '38eaa73603d8';
sub make_base {
    my ($mac) = @_;
    $reg->host_remove($mac) if $reg->host_exists($mac);
    my %k = (TYPE => 'BASE', STATE => 'NETWORK_BOOT', HOSTNAME => 'base-001', IP => '10.100.1.10', NETMASK => '255.255.255.0',
        HOST_PROFILE => 'STARTER', PROFILE => 'STARTER', os_id => 'x86_64:nixos:26.05', assigned_at => '2026-12-02 15:40:00 UTC',
        boot_bridge => 'br-prov', bmc_addr => '192.168.125.152', bmc_driver => 'hpe-ilo', bmc_driver_source => 'operator',
        bmc_last => { action => 'status', rc => 0, at => 1 }, zfs_hostid => '45d64c8d', audit_at => '2026-12-02 15:36:51 UTC',
        audit => { schema => 'hps-audit/1' }, macs => [ { mac => '38:ea:a7:36:03:d8', ifname => 'eno49' } ], boot_mac_last => '38eaa73603d8',
        labels => ['location=rack-a'], nets => ['prov'], poweroff_last => { result => 'forced', at => 1 },
        ctrl_exec_paired_at => 1796000000, ctrl_exec_paired => 1796000000, pair_reboots => 1, init_ok => 'true',
        init_result => { steps => [] }, init_result_prev => { steps => [] }, last_boot_at => 1795999000, storage_state => 'down',
        storage_down_at => '2026-12-09 10:00:00 UTC', storage_last => { op => 'status', ok => 0 }, powered_off_at => 1800000000 - 100);
    $reg->host_set($mac, $_, $k{$_}) for sort keys %k;
}
sub snapshot { my ($mac) = @_; return JSON::PP->new->canonical->encode({ map { $_ => scalar $reg->host_get($mac, $_) } grep { $_ ne 'UPDATED' } $reg->host_list($mac) }) }

make_base($m);
my $before = snapshot($m);

# ---- the refusals leave the record as it was
my %cases = (
    'no type'              => [ undef, qr/needs --type/, 'usage' ],
    'a type that is not one of the two' => [ 'TCH', qr/not a retype this verb makes/, 'refused' ],
    'BSL alone'            => [ 'BSL', qr/not a retype this verb makes/, 'refused' ],
    'the type it has'      => [ 'BASE', qr/already of the type asked for/, 'refused' ],
    'BASE with another role' => [ 'BSL,BASE,TCH', qr/not a retype this verb makes/, 'refused' ],
);
for my $n (sort keys %cases) {
    my ($to, $re, $kind) = @{ $cases{$n} };
    my $e = err_of(sub { $ob->retype($m, to => $to, apply => 1) });
    is(ref $e && $e->kind, $kind, "$n: $kind");
    like(msg($e), $re, "$n: the reason");
}
is(snapshot($m), $before, 'no refusal wrote anything');
is_deeply([ hook_calls() ], [], 'and none touched the agent registration');
my $e = err_of(sub { $ob->retype('5254deadbeef', to => 'BSL,BASE') });
is(ref $e && $e->kind, 'notfound', 'an unknown host is not found');

# a workload recorded on the host: named
$reg->cluster_set('lab', 'workload_sch-a', { state => 'created', vms => { 'sch-a' => { host => 'base-001', state => 'running' } } });
$reg->cluster_set('lab', 'workload_tch-1', { state => 'created', vms => { 'tch-1' => { host => $m, state => 'stopped' } } });
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE', apply => 1) });
is(ref $e && $e->kind, 'refused', 'workloads recorded on the host refuse the retype');
like(msg($e), qr/workloads recorded.*sch-a, tch-1.*hps-workload release/, 'they are named, with the verb that releases them');
$reg->cluster_unset('lab', 'workload_sch-a');
$reg->cluster_unset('lab', 'workload_tch-1');
$reg->cluster_set('lab', 'workload_sch-a_destroyed', { at => 'x', by => 'y', released => JSON::PP::true });
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE') });
is($e, undef, 'a released workload (only the stored record of its release) is no reason');
$reg->cluster_unset('lab', 'workload_sch-a_destroyed');

# power
$reg->host_unset($m, 'powered_off_at');
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE') });
like(msg($e), qr/not known to be powered off.*--powered-off/, 'no powered_off_at: refused, and --powered-off named');
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE', powered_off => 1) });
is($e, undef, '--powered-off is the operator\'s statement');
my $r = $ob->retype($m, to => 'BSL,BASE', powered_off => 1);
like($r->{powered_off}, qr/stated by the operator/, 'and the result says whose word it was');
$reg->host_set($m, 'powered_off_at', 1_800_000_000 - 100);
$reg->host_set($m, 'bmc_power_on_at', 1_800_000_000 - 50);
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE', powered_off => 1) });
like(msg($e), qr/BMC powered it on again/, 'a BMC power-on after the power-off refuses it, even with --powered-off');
$reg->host_unset($m, 'bmc_power_on_at');

# state and pins
$reg->host_set($m, 'STATE', 'HELD');
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE') });
like(msg($e), qr/only a BASE host that network-boots the starter/, 'a host that is not in NETWORK_BOOT is refused');
$reg->host_set($m, 'STATE', 'NETWORK_BOOT');
$reg->host_set($m, 'system_pin_previous', 'p1');
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE') });
like(msg($e), qr/accept-move/, 'a way-back record of a pin is refused');
$reg->host_unset($m, 'system_pin_previous');
is(snapshot($m) =~ s/"STATE":"[^"]*"//r, $before =~ s/"STATE":"[^"]*"//r, 'still as it was');

# ---- a dry run writes nothing
$before = snapshot($m);
$r = $ob->retype($m, to => 'BSL,BASE');
is($r->{dry_run}, 1, 'a dry run unless apply');
is(snapshot($m), $before, '... and writes nothing');
is_deeply([ hook_calls() ], [], '... and calls nothing');
my %ch = map { $_->{key} => $_ } @{ $r->{changes} };
is($ch{TYPE}{new}, 'BSL,BASE', 'it says TYPE changes');
is($ch{STATE}{new}, 'UNMANAGED', 'and STATE');
ok(exists $ch{retype_prev}, 'and that retype_prev is written');
ok(!(grep { $_ eq 'bmc_addr' || $_ eq 'zfs_hostid' || $_ eq 'macs' } keys %ch), 'it does not touch the BMC keys, zfs_hostid or the MACs');
ok((grep { $_ eq 'bmc_driver' } @{ $r->{kept} }) && (grep { $_ eq 'audit' } @{ $r->{kept} }), 'they are listed as kept');
like(join("\n", @{ $r->{steps} }), qr/would remove ctrl-exec agent base-001\.lab\.hps/, 'the agent registration is named');

# ---- apply: forward
@events = ();
$r = $ob->retype($m, to => 'BASE,BSL', apply => 1);
is($r->{dry_run}, 0, 'applied');
is_deeply([ hook_calls() ], ['agent base-001.lab.hps'], 'the agent registration is removed once');
is($reg->host_get($m, 'TYPE'), 'BSL,BASE', 'TYPE is BSL,BASE (either order is taken, one is written)');
is($reg->host_get($m, 'STATE'), 'UNMANAGED', 'STATE UNMANAGED, as add leaves it');
for my $k (qw(HOSTNAME IP NETMASK boot_bridge bmc_addr bmc_driver bmc_driver_source bmc_last zfs_hostid audit audit_at macs boot_mac_last labels nets poweroff_last powered_off_at)) {
    ok($reg->host_exists($m, $k), "kept: $k");
}
is($reg->host_get($m, 'bmc_addr'), '192.168.125.152', 'kept with its value');
for my $k (qw(HOST_PROFILE PROFILE os_id assigned_at ctrl_exec_paired_at ctrl_exec_paired pair_reboots init_ok init_result init_result_prev last_boot_at storage_state storage_down_at storage_last)) {
    ok(!$reg->host_exists($m, $k), "reset: $k");
}
my $prev = $reg->host_get_json($m, 'retype_prev');
is_deeply({ map { $_ => $prev->{$_} } qw(TYPE STATE HOST_PROFILE PROFILE os_id assigned_at by) },
    { TYPE => 'BASE', STATE => 'NETWORK_BOOT', HOST_PROFILE => 'STARTER', PROFILE => 'STARTER', os_id => 'x86_64:nixos:26.05',
      assigned_at => '2026-12-02 15:40:00 UTC', by => 'tester' }, 'retype_prev holds the type, state, profile and OS the host had');
is($reg->host_get($m, 'retyped_by'), 'tester', 'retyped_by');
like($reg->host_get($m, 'retyped_at'), qr/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC$/, 'retyped_at');
is(scalar(@events), 1, 'one event line');
like($events[0], qr/hps-onboard retype: host \Q$m\E .* from TYPE BASE to BSL,BASE by tester/, 'it says who, from what, to what');
# what deploy needs: the same record add leaves
require HPS::Placement;
ok(HPS::Placement::is_base_host($reg, $m), 'it is still a base host for placement');
$e = err_of(sub { $ob->pair_open($m, seconds => 120) });
unlike(msg($e), qr/only a host registered by hand/, 'pair-open takes it (STATE UNMANAGED)');
$e = err_of(sub { $ob->retype($m, to => 'BSL,BASE', apply => 1, powered_off => 1) });
like(msg($e), qr/already of the type asked for/, 'a second forward retype is refused');

# ---- back
my $layer = snapshot($m);
$reg->host_set($m, 'RESCUE', 'true');
$reg->host_set($m, 'bootstrap_version', 'aaaaaaaaaaaa');
$reg->host_set($m, 'os_id', 'x86_64:debian:13');
$reg->host_set($m, 'state_generation', { generation => 3 });
$reg->host_set($m, 'host_vms', [ { name => 'sch-a' } ]);
$e = err_of(sub { $ob->retype($m, to => 'BASE', powered_off => 1, apply => 1) });
like(msg($e), qr/still has host VMs recorded.*host-vm-remove/, 'back: host VMs recorded refuse it');
$reg->host_unset($m, 'host_vms');
$reg->host_set($m, 'cluster_vm', { registry_mac => 'x' });
$e = err_of(sub { $ob->retype($m, to => 'BASE', powered_off => 1, apply => 1) });
like(msg($e), qr/a cluster VM recorded/, 'back: a cluster VM refuses it');
$reg->host_unset($m, 'cluster_vm');
$reg->host_unset($m, 'powered_off_at');
$e = err_of(sub { $ob->retype($m, to => 'BASE', apply => 1) });
like(msg($e), qr/not known to be powered off/, 'back: it needs the host off too');
$reg->host_set($m, 'ctrl_exec_paired_at', 1800000001);
$reg->host_set($m, 'pair_open_at', 1800000002);
$r = $ob->retype($m, to => 'BASE', powered_off => 1);
is($r->{dry_run}, 1, 'back: a dry run first');
@events = ();
$r = $ob->retype($m, to => 'BASE', powered_off => 1, apply => 1);
is($reg->host_get($m, 'TYPE'), 'BASE', 'back: TYPE BASE');
is($reg->host_get($m, 'STATE'), 'NETWORK_BOOT', 'back: STATE NETWORK_BOOT, so it network-boots the starter as before');
is($reg->host_get($m, 'HOST_PROFILE'), 'STARTER', 'back: HOST_PROFILE');
is($reg->host_get($m, 'PROFILE'), 'STARTER', 'back: PROFILE');
is($reg->host_get($m, 'os_id'), 'x86_64:nixos:26.05', 'back: os_id is the starter\'s again, not the bootstrap image\'s');
is($reg->host_get($m, 'assigned_at'), '2026-12-02 15:40:00 UTC', 'back: assigned_at');
for my $k (qw(RESCUE bootstrap_version state_generation ctrl_exec_paired_at pair_open_at retype_prev)) { ok(!$reg->host_exists($m, $k), "back: $k is gone") }
for my $k (qw(bmc_addr bmc_driver zfs_hostid audit macs boot_bridge labels)) { ok($reg->host_exists($m, $k), "back: $k kept") }
is((hook_calls())[-1], 'agent base-001.lab.hps', 'back: the layer\'s agent registration is removed');
like($events[0], qr/from TYPE BSL,BASE to BASE/, 'back: its event line');
$e = err_of(sub { $ob->retype($m, to => 'BASE', apply => 1, powered_off => 1) });
like(msg($e), qr/already of the type asked for/, 'back twice: refused');

# a layer host registered by add has no retype_prev: no way back
$reg->host_set($m, 'TYPE', 'BSL,BASE');
$reg->host_set($m, 'STATE', 'UNMANAGED');
$e = err_of(sub { $ob->retype($m, to => 'BASE', apply => 1, powered_off => 1) });
like(msg($e), qr/no retype_prev.*forget it and assign it again/i, 'no retype_prev: the way back is a forget and an assign');

# a failing agent removal leaves the host as it was
make_base($m);
$before = snapshot($m);
{
    local $ENV{HOOK_AGENT_RC} = 1;
    $e = err_of(sub { $ob->retype($m, to => 'BSL,BASE', apply => 1) });
    is(ref $e && $e->kind, 'failed', 'a failing agent removal fails the retype');
    is(snapshot($m), $before, '... and the record is as it was');
}
{
    local $ENV{HOOK_AGENT_RC} = 4;
    $r = $ob->retype($m, to => 'BSL,BASE', apply => 1);
    like(join("\n", @{ $r->{steps} }), qr/no ctrl-exec agent registered/, 'no agent registered is not an error');
}

# no hook: said so
{
    make_base($m);
    my $ob2 = HPS::Onboard->new(registry => $reg, forget_cmd => '', now => sub { 1 }, logger => sub { });
    local $ENV{HPS_ONBOARD_FORGET_CMD};
    delete $ENV{HPS_ONBOARD_FORGET_CMD};
    $r = $ob2->retype($m, to => 'BSL,BASE', apply => 1);
    like(join("\n", @{ $r->{steps} }), qr/NOT removed: no forget hook/, 'without a hook the agent removal is reported as not done');
}

# ---- the CLI
{
    make_base($m);
    local $ENV{HPS_CONFIG_BASE} = $base;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
    local $ENV{HPS_ONBOARD_FORGET_CMD} = $hook;
    my $cli = "$Bin/../bin/hps-onboard";
    my $out = `$^X $cli retype $m --type BSL,BASE 2>&1`;
    is($? >> 8, 0, 'cli: a dry run exits 0');
    like($out, qr/Dry run: would retype host \Q$m\E \(base-001\) from TYPE BASE to BSL,BASE/, 'cli: it says dry run');
    like($out, qr/TYPE: BASE -> BSL,BASE/, 'cli: each key with old and new');
    like($out, qr/kept: .*bmc_driver/, 'cli: and what is kept');
    like($out, qr/Nothing was written; --apply writes it/, 'cli: and says nothing was written');
    is($reg->host_get($m, 'TYPE'), 'BASE', 'cli: the dry run wrote nothing');
    $out = `$^X $cli retype $m --type BSL,BASE --apply 2>&1`;
    is($? >> 8, 0, 'cli: --apply exits 0');
    like($out, qr/^Retyped host/m, 'cli: applied');
    is($reg->host_get($m, 'TYPE'), 'BSL,BASE', 'cli: TYPE written');
    $out = `$^X $cli retype $m --type BSL,BASE 2>&1`;
    is($? >> 8, 3, 'cli: a refusal is exit 3');
    $out = `$^X $cli retype $m --type BASE --dry-run 2>&1`;
    is($? >> 8, 2, 'cli: --dry-run is not an option of retype (it is a dry run unless --apply)');
    $out = `$^X $cli forget $m --apply 2>&1`;
    is($? >> 8, 2, 'cli: --apply is refused by the other verbs');
    $out = `$^X $cli add 5254000000aa --type BSL,BASE --hostname x --ip 10.9.0.9 --powered-off 2>&1`;
    is($? >> 8, 2, 'cli: --powered-off is only for retype');
    $out = `$^X $cli --help 2>&1`;
    like($out, qr/hps-onboard add <mac> --type BSL\|BSL,BASE/, 'the usage text of add names BSL,BASE');
    like($out, qr/hps-onboard retype <host> --type BSL,BASE\|BASE \[--powered-off\] \[--apply\] \[--json\]/, 'the usage text names retype');
}

done_testing;
