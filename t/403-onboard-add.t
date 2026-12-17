#!/usr/bin/env perl
# Step 12 batch 3b part A: hps-onboard add registers a machine HPS does not boot
# (STATE UNMANAGED, role BSL), with the checks assign's network hook rests on, and
# hps-onboard forget removes it as it removes any host.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }

my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
local $ENV{HPS_DNSMASQ_LEASES} = "$base/leases";
local $ENV{USER} = 'tester';
delete $ENV{SUDO_USER};
delete $ENV{ENVEXEC_CALLER_NAME};
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$base/clusters/lab/services");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_cidr', '10.9.0.0/24');
$reg->cluster_set('lab', 'network_dhcp_ip', '10.9.0.1');
$reg->cluster_set('lab', 'network_static_start', '10.9.0.10');
$reg->cluster_set('lab', 'network_static_end', '10.9.0.200');
$reg->cluster_set('lab', 'network_reserved', '10.9.0.2 10.9.0.3');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
$reg->host_set('525400000001', 'STATE', 'INSTALLED');
$reg->host_set('525400000001', 'HOSTNAME', 'sch-001');
$reg->host_set('525400000001', 'IP', '10.9.0.11');
$reg->host_set('525400000001', 'storage1_ip', '10.9.0.77');
$reg->host_set('525400000001', 'macs', [ { mac => '52:54:00:00:00:a1' } ]);

# the hook: records its calls
my $log  = "$base/hook.log";
my $hook = "$base/hook.sh";
open(my $hfh, '>', $hook) or die;
print {$hfh} <<'SH';
#!/usr/bin/env bash
echo "$*" >> "$HOOK_LOG"
case "$1" in
  agent) exit "${HOOK_AGENT_RC:-0}" ;;
  dns-dhcp) exit "${HOOK_DNS_RC:-0}" ;;
esac
SH
close $hfh;
chmod 0755, $hook;
$ENV{HOOK_LOG} = $log;
sub hook_calls { open(my $fh, '<', $log) or return (); chomp(my @l = <$fh>); close $fh; return @l }
sub reset_log { unlink $log }

my $ob = HPS::Onboard->new(registry => $reg, forget_cmd => $hook, now => sub { 1_800_000_000 });
my %ok = (type => 'BSL', hostname => 'bsl-001', ip => '10.9.0.50');


# --- refusals leave the registry as it was ---------------------------------------------------
my @before = sort $reg->host_list_all;
my %cases = (
    'a type that is not BSL'      => [ '5254000000b1', { %ok, type => 'TCH' }, 'usage', qr/cannot be registered by hand.*BSL/ ],
    'no type'                     => [ '5254000000b1', { %ok, type => undef }, 'usage', qr/type is required/ ],
    'BSL twice'                   => [ '5254000000b1', { %ok, type => 'BSL,BSL' }, 'usage', qr/given twice/ ],
    'BSL with another'            => [ '5254000000b1', { %ok, type => 'BSL,SCH' }, 'usage', qr/cannot be registered by hand/ ],
    'BASE alone'                 => [ '5254000000b1', { %ok, type => 'BASE' }, 'usage', qr/BASE is registered by hand only together with BSL/ ],
    'BASE with BSL and another'   => [ '5254000000b1', { %ok, type => 'BSL,BASE,TCH' }, 'usage', qr/cannot be registered by hand/ ],
    'a malformed MAC'             => [ 'not-a-mac', \%ok, 'usage', qr/Invalid MAC/ ],
    'a short MAC'                 => [ '52:54:00:00:00', \%ok, 'usage', qr/Invalid MAC/ ],
    'a multicast MAC'             => [ '01:00:5e:00:00:01', \%ok, 'usage', qr/multicast/ ],
    'the all-zero MAC'            => [ '00:00:00:00:00:00', \%ok, 'usage', qr/all-zero/ ],
    'a MAC already a host'        => [ '52:54:00:00:00:01', \%ok, 'refused', qr/already in the registry/ ],
    'a MAC another host records'  => [ '52:54:00:00:00:a1', \%ok, 'refused', qr/already in the registry.*525400000001/ ],
    'a name with a dot'           => [ '5254000000b1', { %ok, hostname => 'bsl.001' }, 'usage', qr/one host label/ ],
    'a name with a space'         => [ '5254000000b1', { %ok, hostname => 'bsl 001' }, 'usage', qr/one host label/ ],
    'a name starting with -'      => [ '5254000000b1', { %ok, hostname => '-bsl' }, 'usage', qr/one host label/ ],
    'a name over 63 characters'   => [ '5254000000b1', { %ok, hostname => 'a' x 64 }, 'usage', qr/one host label/ ],
    'no name'                     => [ '5254000000b1', { %ok, hostname => undef }, 'usage', qr/hostname is required/ ],
    'a name another host has'     => [ '5254000000b1', { %ok, hostname => 'SCH-001' }, 'refused', qr/Name sch-001 is already held by host 525400000001/ ],
    'the name ips'                => [ '5254000000b1', { %ok, hostname => 'ips' }, 'refused', qr/boot server/ ],
    'a name that makes the FQDN too long' => [ '5254000000b1', { %ok, hostname => 'a' x 60 }, 'usage', qr/limit is 63/ ],
    'a malformed address'         => [ '5254000000b1', { %ok, ip => '10.9.0' }, 'usage', qr/not a dotted IPv4/ ],
    'an address with a leading zero' => [ '5254000000b1', { %ok, ip => '10.9.0.050' }, 'usage', qr/not a dotted IPv4/ ],
    'an octet over 255'           => [ '5254000000b1', { %ok, ip => '10.9.0.256' }, 'usage', qr/not a dotted IPv4/ ],
    'no address'                  => [ '5254000000b1', { %ok, ip => undef }, 'usage', qr/ip is required/ ],
    'an address outside the network' => [ '5254000000b1', { %ok, ip => '10.8.0.50' }, 'refused', qr/outside the provisioning network 10\.9\.0\.0\/24/ ],
    'the network address'         => [ '5254000000b1', { %ok, ip => '10.9.0.0' }, 'refused', qr/network or broadcast/ ],
    'the broadcast address'       => [ '5254000000b1', { %ok, ip => '10.9.0.255' }, 'refused', qr/network or broadcast/ ],
    'the boot server address'     => [ '5254000000b1', { %ok, ip => '10.9.0.1' }, 'refused', qr/boot server \(network_dhcp_ip\)/ ],
    "another host's address"      => [ '5254000000b1', { %ok, ip => '10.9.0.11' }, 'refused', qr/held by host 525400000001 \(sch-001\)/ ],
    "another host's storage address" => [ '5254000000b1', { %ok, ip => '10.9.0.77' }, 'refused', qr/held by host 525400000001/ ],
);
for my $name (sort keys %cases) {
    my ($mac, $args, $kind, $re) = @{ $cases{$name} };
    my $e = err_of(sub { $ob->add($mac, $args) });
    ok($e && ref $e && $e->kind eq $kind, "$name: refused as $kind") or diag($e);
    like($e && ref $e ? $e->message : '', $re, "$name: the reason is given");
}
is_deeply([ sort $reg->host_list_all ], \@before, 'no refusal wrote a host');
is_deeply([ hook_calls() ], [], 'no refusal regenerated anything');

# a DHCP reservation, a workload NIC row and a lease hold addresses and names too
open(my $dh, '>', "$base/clusters/lab/services/dhcp_addresses") or die;
print {$dh} "52:54:00:aa:bb:cc,10.9.0.60,printer\n52:54:00:aa:bb:dd,10.9.0.2,reservedelsewhere\n";
close $dh;
open(my $wh, '>', "$base/clusters/lab/services/workload_hosts") or die;
print {$wh} "host 52:54:00:11:11:11 10.9.0.61 web1 dns\nwild shop 10.9.0.62\n";
close $wh;
open(my $lh, '>', "$base/leases") or die;
print {$lh} "0 52:54:00:99:99:99 10.9.0.63 laptop *\n" . (1_800_000_000 - 5) . " 52:54:00:99:99:98 10.9.0.64 old *\n" . (1_800_000_000 + 600) . " 52:54:00:99:99:97 10.9.0.65 new *\n";
close $lh;
for my $t ([ '10.9.0.60', qr/a DHCP reservation/ ], [ '10.9.0.61', qr/a workload NIC/ ], [ '10.9.0.62', qr/a workload name/ ],
           [ '10.9.0.2', qr/a DHCP reservation/ ], [ '10.9.0.63', qr/leased to 52:54:00:99:99:99/ ], [ '10.9.0.65', qr/leased to 52:54:00:99:99:97/ ]) {
    my $e = err_of(sub { $ob->add('5254000000b1', { %ok, ip => $t->[0] }) });
    like($e && ref $e ? $e->message : '', $t->[1], "address $t->[0] is held");
}
for my $t ([ 'printer', qr/a DHCP reservation/ ], [ 'web1', qr/a workload NIC/ ], [ 'shop', qr/a workload name/ ]) {
    my $e = err_of(sub { $ob->add('5254000000b1', { %ok, hostname => $t->[0] }) });
    like($e && ref $e ? $e->message : '', $t->[1], "name $t->[0] is held");
}
my $r = $ob->add('5254000000b1', { %ok, ip => '10.9.0.64' });
is($r->{ip}, '10.9.0.64', 'an expired lease does not hold an address');
$ob->forget('5254000000b1');
reset_log();
unlink "$base/leases";
unlink "$base/clusters/lab/services/dhcp_addresses";

# an address only network_reserved holds is the operator's to give: accepted, and it stays reserved
$r = $ob->add('5254000000b6', { %ok, hostname => 'bsl-006', ip => '10.9.0.3' });
is($r->{ip}, '10.9.0.3', 'an address held only by network_reserved is accepted');
is($reg->host_get('5254000000b6', 'IP'), '10.9.0.3', '... and the host holds it');
is($reg->cluster_get('lab', 'network_reserved'), '10.9.0.2 10.9.0.3', '... and it stays in network_reserved');
{
    my $e = err_of(sub { $ob->add('5254000000b7', { %ok, hostname => 'bsl-007', ip => '10.9.0.3' }) });
    like($e && ref $e ? $e->message : '', qr/Address 10\.9\.0\.3 is already held by host 5254000000b6/, 'a second host is refused the address the first now holds');
}
$ob->forget('5254000000b6');
reset_log();

# --- the record ----------------------------------------------------------------------------
$r = $ob->add('52:54:00:00:00:B1', { type => 'BSL', hostname => 'BSL-001', ip => '10.9.0.50' });
is($r->{mac}, '5254000000b1', 'the MAC is stored as the registry stores them');
is($r->{state}, 'UNMANAGED', 'state UNMANAGED');
is($r->{fqdn}, 'bsl-001.lab.hps', 'the FQDN');
my $m = '5254000000b1';
is($reg->host_get($m, 'STATE'), 'UNMANAGED', 'STATE');
is($reg->host_get($m, 'TYPE'), 'BSL', 'TYPE');
is($reg->host_get($m, 'HOSTNAME'), 'bsl-001', 'HOSTNAME is the lower-case label');
is($reg->host_get($m, 'IP'), '10.9.0.50', 'IP');
is($reg->host_get($m, 'NETMASK'), '255.255.255.0', 'NETMASK from network_cidr');
is($reg->host_get($m, 'added_by'), 'tester', 'added_by');
like($reg->host_get($m, 'added_at'), qr/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC$/, 'added_at');
is($reg->host_get($m, 'deploy_pending'), 'true', 'deploy_pending: added and not deployed yet, so the boot server holds it');
ok(!$reg->host_exists($m, 'last_boot_at'), 'no last_boot_at (no boot script was served)');
ok(!$reg->host_exists($m, 'ctrl_exec_paired_at'), 'not paired');
is_deeply([ hook_calls() ], ['dns-dhcp'], 'the DHCP and DNS files are regenerated');
is_deeply($r->{notes}, [], 'inside the static range: no note');
is_deeply($r->{steps}, [ "registered host $m: bsl-001.lab.hps 10.9.0.50 type BSL state UNMANAGED (HPS does not boot it)", 'regenerated DHCP and DNS files, dnsmasq reloaded' ], 'the steps');

# the same MAC, name and address are now held
for my $t ([ { %ok, hostname => 'other', ip => '10.9.0.51' }, '5254000000b1', qr/MAC 5254000000b1 is already in the registry/ ],
           [ { %ok, hostname => 'bsl-001', ip => '10.9.0.51' }, '5254000000b2', qr/Name bsl-001 is already held/ ],
           [ { %ok, hostname => 'other', ip => '10.9.0.50' }, '5254000000b2', qr/Address 10\.9\.0\.50 is already held/ ]) {
    my $e = err_of(sub { $ob->add($t->[1], $t->[0]) });
    like($e && ref $e ? $e->message : '', $t->[2], 'a second add of the same ' . ($t->[2] =~ /MAC|Name|Address/)[0]);
}

# outside the static range but inside the network: accepted, with a note
$r = $ob->add('5254000000b3', { type => 'BSL', hostname => 'bsl-003', ip => '10.9.0.220' });
like($r->{notes}[0], qr/outside the static range 10\.9\.0\.10-10\.9\.0\.200/, 'a note for an address outside the static range');

# a hook that fails: the host is not left registered
{
    local $ENV{HOOK_DNS_RC} = 1;
    my $e = err_of(sub { $ob->add('5254000000b4', { type => 'BSL', hostname => 'bsl-004', ip => '10.9.0.54' }) });
    is($e && $e->kind, 'failed', 'a failed regeneration fails the add');
    ok(!$reg->host_exists('5254000000b4'), '... and the host is not registered');
}

# no hook: said so
{
    my $ob2 = HPS::Onboard->new(registry => $reg, forget_cmd => '', now => sub { 1_800_000_000 });
    local $ENV{HPS_ONBOARD_FORGET_CMD};
    delete $ENV{HPS_ONBOARD_FORGET_CMD};
    $r = $ob2->add('5254000000b5', { type => 'BSL', hostname => 'bsl-005', ip => '10.9.0.55' });
    like(join("\n", @{ $r->{steps} }), qr/NOT regenerated: no hook/, 'without a hook the regeneration is reported as not done');
    $ob2->forget('5254000000b5');
}

# --- what other readers see ------------------------------------------------------------------
require HPS::Placement;
ok(!HPS::Placement::is_compute_host($reg, $m), 'a BSL host is not a compute host');
my @held = $ob->list_held;
ok(!(grep { $_->{mac} eq $m } @held), 'it is not a held host');
my ($row) = grep { $_->{mac} eq $m } $ob->list_all;
is($row->{state}, 'UNMANAGED', 'list --all shows it as UNMANAGED');
my $e = err_of(sub { $ob->assign($m, { type => 'BSL', profile => 'X', os => 'a:b:c', pin => 'p1' }) });
is($e && $e->kind, 'refused', 'assign refuses it: only HELD hosts can be assigned');
$e = err_of(sub { $ob->reaudit($m) });
is($e && $e->kind, 'refused', 'reaudit refuses it: only HELD hosts are audited');
$e = err_of(sub { $ob->boot_mode($m, { mode => 'starter' }) });
is($e && $e->kind, 'refused', 'boot-mode refuses it');

# --- forget: the agent registration and the files, as for any host -----------------------------------
reset_log();
my $d = $ob->forget($m, dry_run => 1);
is($d->{fqdn}, 'bsl-001.lab.hps', 'forget names the agent as the FQDN');
ok($reg->host_exists($m), 'a dry run leaves it');
$r = $ob->forget($m);
is_deeply([ hook_calls() ], [ 'agent bsl-001.lab.hps', 'dns-dhcp' ], 'forget removes the agent registration, then regenerates the files');
ok(!$reg->host_exists($m), 'the host is gone');
ok(!defined $reg->mac_index->{$m}, 'its MAC is free again');
$r = $ob->add('5254000000b1', { %ok });
is($r->{hostname}, 'bsl-001', 'the name and address can be registered again after a forget');

# the layer host that also runs the base's machines: BSL,BASE, UNMANAGED, in either order
for my $t ([ 'BSL,BASE', '5254000000c1', 'bsl-002', '10.9.0.51' ], [ 'BASE,BSL', '5254000000c2', 'bsl-004', '10.9.0.54' ]) {
    my $rr = eval { $ob->add($t->[1], { type => $t->[0], hostname => $t->[2], ip => $t->[3] }) };
    diag(ref($@) ? $@->message : $@) unless $rr;
    is($reg->host_get($t->[1], 'TYPE'), $t->[0], "$t->[0] is registered");
    is($reg->host_get($t->[1], 'STATE'), 'UNMANAGED', "and HPS does not boot it");
}

# deploy-boot: the RAM boot of the bootstrap image for the deployment of a layer host
my $db = $ob->deploy_boot('5254000000c1');
is_deeply([ @{$db}{qw(on os_id state)} ], [ 1, 'x86_64:debian:13', 'UNMANAGED' ], 'deploy-boot sets the OS and leaves the state');
is($reg->host_get('5254000000c1', 'RESCUE'), 'true', 'and RESCUE');
is($reg->host_get('5254000000c1', 'deploy_pending'), 'true', 'the deployment boot leaves deploy_pending (the deployment is not done)');
$db = $ob->deploy_boot('5254000000c1', off => 1);
ok(!$reg->host_exists('5254000000c1', 'deploy_pending'), '--off removes deploy_pending: the host boots from its disk');
ok(!$reg->host_exists('5254000000c1', 'RESCUE'), '--off removes RESCUE');
is($reg->host_get('5254000000c1', 'os_id'), 'x86_64:debian:13', 'and leaves os_id');
my $de = err_of(sub { $ob->deploy_boot('525400000001') });
like($de && ref $de ? $de->message : '', qr/not a bootstrap layer host/, 'a host that is not BSL is refused');
ok(!$reg->host_exists('525400000001', 'RESCUE'), 'and gets no RESCUE');
$de = err_of(sub { $ob->deploy_boot('5254000000ee') });
like($de && ref $de ? $de->message : '', qr/No such host/, 'an unknown host is refused');

# deploy-boot --version names the image; a bad one is refused and changes nothing
$db = $ob->deploy_boot('5254000000c1', version => 'aaaaaaaaaaaa');
is($reg->host_get('5254000000c1', 'bootstrap_version'), 'aaaaaaaaaaaa', '--version is written as the host key bootstrap_version');
is($db->{version}, 'aaaaaaaaaaaa', 'and reported');
$ob->deploy_boot('5254000000c1', off => 1);
$de = err_of(sub { $ob->deploy_boot('5254000000c1', version => '../x') });
like($de && ref $de ? $de->message : '', qr/12 hex digits/, 'a version that is not 12 hex digits is refused');
$de = err_of(sub { $ob->deploy_boot('5254000000c1', version => 'bbbbbbbbbbbb', off => 1) });
like($de && ref $de ? $de->message : '', qr/do not go together/, '--version with --off is refused');
is($reg->host_get('5254000000c1', 'bootstrap_version'), 'aaaaaaaaaaaa', 'and nothing changed');

done_testing;
