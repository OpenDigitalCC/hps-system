#!/usr/bin/env perl
# hps-onboard boot-mode: an assigned host is switched between its pinned image and the
# stock starter IN PLACE, and back (docs/STARTER.md "Moving an assigned host to the
# starter, and back"). Only HOST_PROFILE, PROFILE, os_id and system_pin change; the
# previous values are kept in boot_mode_previous. Every refusal writes nothing.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::Keysafe;
use HPS::Pins;

$ENV{HPS_ONBOARD_NETCONF_CMD} = '';
my $base = tempdir(CLEANUP => 1);
my $res  = tempdir(CLEANUP => 1);
my $tree = tempdir(CLEANUP => 1);    # a stand-in tree for lib/starter (capabilities)
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$tree/lib/starter");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
$reg->os_set('x86_64:nixos:26.05', 'name', 'nixos');

sub spit { make_path(File::Basename::dirname($_[0])); open(my $fh, '>:raw', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }
sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub sha { Digest::SHA::sha256_hex($_[0]) }
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; my $e = $@; return ref $e ? $e : undef }

# the real role list, and a capability file the tests control
spit("$tree/lib/starter/nixos.roles", slurp("$Bin/../lib/starter/nixos.roles"));
spit("$tree/lib/starter/nixos.caps", "# none\n");

sub make_pin {
    my ($pin) = @_;
    my $p = 'node-converged';
    my %c = (bzImage => "kernel-$pin", initrd => "initrd-$pin");
    spit("$res/nixos/$pin/$p/$_", $c{$_}) for keys %c;
    my %b = (built_at => '2026-11-01T00:00:00Z', pin => $pin, profile => $p, init => '/x',
             sha256 => { map { $_ => sha($c{$_}) } keys %c }, size => { map { $_ => length $c{$_} } keys %c });
    spit("$res/nixos/$pin/$p/boot.json", JSON::PP->new->canonical->encode(\%b));
    spit("$res/nixos/$pin/SHA256SUMS", sha($c{bzImage}) . "  $p/bzImage\n" . sha($c{initrd}) . "  $p/initrd\n");
}
sub make_starter {
    my ($os, $ver, %o) = @_;
    for my $k (qw(starter packages)) {
        my $dir = "$res/$k/$os/$ver";
        my %files = $k eq 'starter' ? (bzImage => 'kern', initrd => 'ird') : ('nar/x.nar' => 'nar');
        spit("$dir/$_", $files{$_}) for keys %files;
        my %m = (schema => $k eq 'starter' ? 'hps-starter/1' : 'hps-repo/1', release => '26.05.1', synced_at => 'now',
                 files => { map { $_ => { size => length $files{$_}, sha256 => sha($files{$_}) } } keys %files });
        spit("$dir/manifest.json", JSON::PP->new->encode(\%m));
    }
}
make_pin('pin-now');
make_pin('pin-old');
make_starter('nixos', '26.05');

my $ob = HPS::Onboard->new(registry => $reg, resources => $res);
$ob->{tree} = $tree;

# The registry as files, minus UPDATED (stamped by every write).
sub snapshot {
    my ($m) = @_;
    my $dir = "$base/clusters/lab/hosts/$m.db";
    opendir(my $dh, $dir) or die; my @f = sort grep { /\.json\z/ && $_ ne 'UPDATED.json' } readdir $dh; closedir $dh;
    return { map { $_ => slurp("$dir/$_") } @f };
}

# --- a DL360-shaped host: both roles, pool, exports, a workload, boot bridge ---------
my $dl = '38:ea:a7:36:03:d8';
my $D  = '38eaa73603d8';
$reg->host_set($dl, $_->[0], $_->[1]) for
    [ TYPE => 'SCH,TCH' ], [ HOST_PROFILE => 'CONVERGED' ], [ PROFILE => 'CONVERGED' ],
    [ os_id => 'x86_64:nixos:26.05' ], [ system_pin => 'pin-now' ], [ system_pin_previous => 'pin-old' ],
    [ repinned_at => '2026-11-13 10:00:00 UTC' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => 'sch-001' ],
    [ IP => '10.100.1.10' ], [ boot_bridge => 'br-prov' ], [ nets => ['mgmt', 'prov', 'fab'] ],
    [ storage_pool => 'lab' ], [ storage_state => 'up' ], [ zfs_hostid => '8187e907' ],
    [ storage_exports => [ { zvol => 'lab/enc/t0', iqn => 'iqn.2026-11.hps.lab:sch-001:t0', initiator => 'iqn.2026-11.hps.lab:ips', portal => '10.100.1.10' } ] ];
$reg->cluster_set('lab', 'workload_t0', { name => 't0', vms => [ { name => 't0', compute_host => 'sch-001' } ] });
my @sacred = qw(TYPE HOSTNAME IP boot_bridge nets storage_pool storage_state storage_exports zfs_hostid system_pin_previous repinned_at);
my $sacred = sub { +{ map { $_ => slurp("$base/clusters/lab/hosts/$D.db/$_.json") } @sacred } };
my $wl = sub { slurp("$base/clusters/lab/cluster.db/workload_t0.json") };

my $start = snapshot($D);
my $s0 = $sacred->(); my $w0 = $wl->();

# --- refusals: each exit-3 kind, each writes nothing --------------------------------------
sub refused {
    my ($what, $re, $code) = @_;
    my $before = snapshot($D);
    my $e = err_of($code);
    is($e && $e->kind, 'refused', "$what: refused");
    like($e && $e->message, $re, "$what: says why");
    is_deeply(snapshot($D), $before, "$what: nothing written");
}

# no key in the keysafe yet: the pool could not be unlocked after the starter boot
refused('a pool whose key the IPS does not hold', qr/pool \(lab\).*key/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
HPS::Keysafe->new(registry => $reg)->get_or_create_key($D, 'enc');

# a boot bridge the starter of this OS cannot carry
refused('boot_bridge without the capability', qr/boot_bridge br-prov.*cannot carry a boot bridge/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
spit("$tree/lib/starter/nixos.caps", "# yes\nboot_bridge\n");

refused('already pinned', qr/already boots a pinned image/, sub { $ob->boot_mode($dl, { mode => 'pinned' }) });

my $e = err_of(sub { $ob->boot_mode('52:54:00:99:99:99', { mode => 'starter' }) });
is($e && $e->kind, 'notfound', 'unknown host: notfound');
$reg->host_set('52:54:00:00:00:05', 'STATE', 'HELD');
$e = err_of(sub { $ob->boot_mode('52:54:00:00:00:05', { mode => 'starter' }) });
is($e && $e->kind, 'refused', 'a HELD host is refused');
like($e && $e->message, qr/HELD/, 'a HELD host: says so');
ok(!$reg->host_exists('525400000005', 'HOST_PROFILE'), 'a HELD host: nothing written');

{
    local $ob->{resources} = "$base/nores";
    refused('no starter synced', qr/No starter and repository for nixos 26\.05/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
}
{
    open(my $fh, '>>', "$res/starter/nixos/26.05/initrd") or die; print $fh 'x'; close $fh;
    refused('a starter that does not verify', qr/starter for nixos 26\.05 does not verify: initrd: size/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
    spit("$res/starter/nixos/26.05/initrd", 'ird');
}
{
    my $keep = slurp("$res/packages/nixos/26.05/manifest.json");
    unlink "$res/packages/nixos/26.05/manifest.json";
    refused('no repository', qr/No starter and repository|No repository/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
    spit("$res/packages/nixos/26.05/manifest.json", $keep);
}
refused('OS not in the registry', qr/not in the OS registry/, sub { $ob->boot_mode($dl, { mode => 'starter', os => 'x86_64:nixos:99.99' }) });
$reg->os_set('x86_64:madeup:1', 'name', 'madeup');
refused('an OS with no starter role list', qr/no starter for OS 'madeup'/i, sub { $ob->boot_mode($dl, { mode => 'starter', os => 'x86_64:madeup:1' }) });
$reg->host_set($dl, 'TYPE', 'SCH,TCH,DRH');
refused('a role the lists do not cover', qr/role\(s\) DRH/, sub { $ob->boot_mode($dl, { mode => 'starter' }) });
$reg->host_set($dl, 'TYPE', 'SCH,TCH');
$start = snapshot($D);

# --- dry run: prints key, old, new, writes nothing ----------------------------------------
my $r = $ob->boot_mode($dl, { mode => 'starter', dry_run => 1 });
is($r->{dry_run}, 1, 'dry run says so');
is_deeply(snapshot($D), $start, 'dry run writes nothing');
my %ch = map { $_->{key} => $_ } @{ $r->{changes} };
is_deeply([ sort keys %ch ], [ sort qw(boot_mode_previous HOST_PROFILE PROFILE system_pin) ], 'dry run: the keys that change (os_id stays)');
is($ch{HOST_PROFILE}{old}, 'CONVERGED', 'dry run: old HOST_PROFILE');
is($ch{HOST_PROFILE}{new}, 'STARTER', 'dry run: new HOST_PROFILE');
is($ch{system_pin}{old}, 'pin-now', 'dry run: old pin');
ok(!defined $ch{system_pin}{new}, 'dry run: the pin is unset');
is($ch{boot_mode_previous}{new}{system_pin}, 'pin-now', 'dry run: the record names the pin');

# --- the CLI: same output, --json ----------------------------------------------------------
$reg->host_set('52:54:00:00:00:08', $_->[0], $_->[1]) for [ STATE => 'NETWORK_BOOT' ], [ TYPE => 'TCH' ], [ HOST_PROFILE => 'CONVERGED' ], [ PROFILE => 'CONVERGED' ], [ os_id => 'x86_64:nixos:26.05' ], [ system_pin => 'pin-now' ];
my $cli0 = snapshot('525400000008');
{
    local $ENV{HPS_CONFIG_BASE} = $base;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
    local $ENV{HPS_RESOURCES} = $res;
    my $out = qx{$^X -I$Bin/../lib/perl $Bin/../bin/hps-onboard boot-mode 525400000008 --starter --dry-run 2>&1};
    is($? >> 8, 0, 'CLI dry run: exit 0');
    like($out, qr/Dry run: would switch host 525400000008 from pinned to starter/, 'CLI dry run: header');
    like($out, qr/HOST_PROFILE: CONVERGED -> STARTER/, 'CLI dry run: old and new');
    like($out, qr/system_pin: pin-now -> \(unset\)/, 'CLI dry run: unset pin');
    my $jt = qx{$^X -I$Bin/../lib/perl $Bin/../bin/hps-onboard boot-mode 525400000008 --starter --dry-run --json}; my $j = eval { JSON::PP::decode_json($jt) } || do { diag $jt; {} };
    is($j->{to}, 'starter', 'CLI --json');
    qx{$^X -I$Bin/../lib/perl $Bin/../bin/hps-onboard boot-mode 525400000008 --pinned 2>&1};
    is($? >> 8, 3, 'CLI refusal: exit 3');
    qx{$^X -I$Bin/../lib/perl $Bin/../bin/hps-onboard boot-mode 525400000008 2>&1};
    is($? >> 8, 2, 'CLI: neither --starter nor --pinned is a usage error');
}
 is_deeply(snapshot('525400000008'), $cli0, 'the CLI dry runs and the refusal wrote nothing');

# --- to the starter ------------------------------------------------------------------------
$r = $ob->boot_mode($dl, { mode => 'starter' });
is($r->{from}, 'pinned', 'switched from pinned');
is($reg->host_get($D, 'HOST_PROFILE'), 'STARTER', 'HOST_PROFILE STARTER');
is($reg->host_get($D, 'PROFILE'), 'STARTER', 'PROFILE STARTER');
ok(!$reg->host_exists($D, 'system_pin'), 'no system_pin');
is($reg->host_get($D, 'os_id'), 'x86_64:nixos:26.05', 'os_id unchanged');
my $rec = $reg->host_get_json($D, 'boot_mode_previous');
is($rec->{HOST_PROFILE}, 'CONVERGED', 'the record keeps the profile');
is($rec->{system_pin}, 'pin-now', 'the record keeps the pin');
is_deeply($sacred->(), $s0, 'identity, address, roles, pool, exports, zfs hostid and repin history are byte for byte as they were');
is($wl->(), $w0, 'the workload record is untouched');
like(join("\n", @{ $r->{next_steps} }), qr/does not reboot.*drain sch-001.*power-off sch-001.*bmc on sch-001/s, 'the next commands are printed, not run');

# the pin the host will go back to is protected
my $pins = HPS::Pins->new(registry => $reg, resources => $res);
my ($row) = grep { $_->{pin} eq 'pin-now' } $pins->list;
ok((grep { /boot_mode_previous of $D/ } @{ $row->{protected} }), 'the recorded pin is protected from deletion');
is(err_of(sub { $pins->delete('pin-now') })->kind, 'refused', 'pins delete refuses it');

$e = err_of(sub { $ob->boot_mode($dl, { mode => 'starter' }) });
is($e && $e->kind, 'refused', 'already on the starter: refused');
like($e && $e->message, qr/already boots the stock starter/, 'already on the starter: says so');
# repin is as before: refuses a starter host
$e = err_of(sub { $ob->repin($dl, { pin => 'pin-old' }) });
like($e && $e->message, qr/stock starter/, 'repin of the starter host is refused as before');

# --- the way back ----------------------------------------------------------------------------
# the pin has gone: refused, nothing written
{
    my $moved = "$res/nixos-away";
    rename "$res/nixos/pin-now", $moved or die;
    refused('the pin to return to no longer exists', qr/pin to return to is unusable.*pin-now/, sub { $ob->boot_mode($dl, { mode => 'pinned' }) });
    rename $moved, "$res/nixos/pin-now" or die;
}
$r = $ob->boot_mode($dl, { mode => 'pinned' });
is($r->{to}, 'pinned', 'switched back');
ok(!$reg->host_exists($D, 'boot_mode_previous'), 'the record is removed');
is_deeply(snapshot($D), $start, 'starter then pinned leaves every key file byte for byte as at the start (UPDATED aside)');
is($wl->(), $w0, 'the workload record is still untouched');

# --pinned --pin on a host with no record names its own pin
$reg->host_set('52:54:00:00:00:06', $_->[0], $_->[1]) for [ STATE => 'NETWORK_BOOT' ], [ TYPE => 'TCH' ], [ HOST_PROFILE => 'STARTER' ],
    [ PROFILE => 'STARTER' ], [ os_id => 'x86_64:nixos:26.05' ];
$e = err_of(sub { $ob->boot_mode('52:54:00:00:00:06', { mode => 'pinned' }) });
like($e && $e->message, qr/no boot_mode_previous record; give --pin/, 'no record and no --pin: refused');
$ob->boot_mode('52:54:00:00:00:06', { mode => 'pinned', pin => 'pin-old' });
is($reg->host_get('525400000006', 'system_pin'), 'pin-old', '--pin on a host with no record');
is($reg->host_get('525400000006', 'HOST_PROFILE'), 'CONVERGED', '... boots CONVERGED');

# --- the bridge refusal follows the capability, not the verb -----------------------------------
spit("$tree/lib/starter/nixos.caps", "# none\n");
$e = err_of(sub { $ob->boot_mode($dl, { mode => 'starter', dry_run => 1 }) });
like($e && $e->message, qr/boot_bridge br-prov/, 'without the capability the refusal is back');
spit("$tree/lib/starter/nixos.caps", "boot_bridge\n");
is(err_of(sub { $ob->boot_mode($dl, { mode => 'starter', dry_run => 1 }) }), undef, 'with it, the same host is accepted');

# --- the other verbs behave as before ---------------------------------------------------------
$reg->host_set('52:54:00:00:00:07', 'STATE', 'HELD');
$ob->assign('52:54:00:00:00:07', { type => 'TCH', profile => 'CONVERGED', os => 'x86_64:nixos:26.05', pin => 'pin-old' });
is($reg->host_get('525400000007', 'system_pin'), 'pin-old', 'assign with a pin as before');
$r = $ob->repin('52:54:00:00:00:07', { pin => 'pin-now' });
is($r->{to}, 'pin-now', 'repin as before');
$e = err_of(sub { $ob->forget($dl) });
is($e && $e->kind, 'refused', 'forget still refuses a host with a pool, exports and workloads');
like($e && $e->message, qr/storage exports.*pool is recorded.*workloads/s, '... for all three');

done_testing;
