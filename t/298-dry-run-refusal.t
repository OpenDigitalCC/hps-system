#!/usr/bin/env perl
# A preview or override flag that a verb accepts and ignores is dangerous: the operator who
# looks first changes the system. hps-onboard repin has a real --dry-run (prints the old and
# new pin and each key, writes nothing); every verb that does not implement --dry-run or
# --force refuses it with a usage error (exit 2) before doing anything. Same rule for
# hps-pins and hps-cluster-config. Verbs that honoured the flag still do.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Find ();
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;

my $tmp  = tempdir(CLEANUP => 1);
my $base = "$tmp/config";
my $res  = "$tmp/res";
make_path($base, $res);

# IPS hooks: a stub that records every call (nothing real runs); the netconf hook is off.
my $log  = "$tmp/hook.log";
my $hook = "$tmp/hook.sh";
open(my $hfh, '>', $hook) or die;
print {$hfh} "#!/usr/bin/env bash\necho \"\$*\" >> \"$log\"\n";
close $hfh;
chmod 0755, $hook;
sub hook_calls { open(my $l, '<', $log) or return (); my @l = <$l>; chomp @l; return @l }

local $ENV{HPS_CONFIG_BASE}           = $base;
local $ENV{HPS_SYSTEM_REGISTRY}       = "$base/system.db";
local $ENV{HPS_RESOURCES}             = $res;
local $ENV{HPS_ONBOARD_NETCONF_CMD}   = '';
local $ENV{HPS_ONBOARD_FORGET_CMD}    = $hook;
local $ENV{HPS_CLUSTER_CONFIG_NO_SYSLOG} = 1;
local $ENV{HPS_PINS_NO_SYSLOG}        = 1;

my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');

sub spit { open(my $fh, '>', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }
sub make_pin {
    my ($pin) = @_;
    for my $p (qw(audit node-base)) {
        make_path("$res/nixos/$pin/$p");
        spit("$res/nixos/$pin/$p/boot.json", '{"init":"/x"}');
        spit("$res/nixos/$pin/$p/$_", "x\n") for qw(bzImage initrd);
    }
}
make_pin($_) for qw(pin-a pin-b pin-c);
spit("$res/nixos/latest", "pin-c\n");

my $held = '52:54:00:00:00:01';
my $host = '52:54:00:00:00:02';
my $bare = '52:54:00:00:00:03';
$reg->host_set($held, 'STATE', 'HELD');
$reg->host_set($host, $_->[0], $_->[1]) for [ STATE => 'NETWORK_BOOT' ], [ system_pin => 'pin-a' ],
    [ system_pin_previous => 'pin-old' ], [ repinned_at => '2026-11-01 10:00:00 UTC' ], [ HOSTNAME => 'tch-002' ];
$reg->host_set($bare, 'STATE', 'INSTALLED');

# Every file under a tree, byte for byte (UPDATED stamps and all): "writes nothing" means this.
sub tree_snapshot {
    my (@roots) = @_;
    my %s;
    File::Find::find({ no_chdir => 1, wanted => sub {
        return unless -f $_;
        open(my $fh, '<:raw', $_) or die "$_: $!";
        local $/; $s{$_} = <$fh>;
    } }, @roots);
    return \%s;
}
sub snap { tree_snapshot($base, $res) }

sub cli {
    my ($tool, @args) = @_;
    my $cmd = join ' ', map { quotemeta } $^X, "-I$Bin/../lib/perl", "$Bin/../bin/$tool", @args;
    my $out = qx($cmd 2>&1 < /dev/null);
    return ($? >> 8, $out);
}

# --- repin --dry-run: the plan is printed, nothing is written ---------------------------------
{
    my $before = snap();
    my ($rc, $out) = cli('hps-onboard', 'repin', $host, '--pin', 'pin-b', '--dry-run');
    is($rc, 0, 'repin --dry-run exits 0') or diag $out;
    like($out, qr/^Dry run: would repin host 525400000002: pin-a -> pin-b$/m, 'repin --dry-run: host, old and new pin');
    like($out, qr/^  system_pin: pin-a -> pin-b$/m, 'repin --dry-run: system_pin');
    like($out, qr/^  system_pin_previous: pin-old -> pin-a$/m, 'repin --dry-run: system_pin_previous');
    like($out, qr/^  repinned_at: 2026-11-01 10:00:00 UTC -> \(the time of the repin\)$/m, 'repin --dry-run: repinned_at');
    like($out, qr/Nothing was written and no node was called/, 'repin --dry-run: says it wrote nothing');
    unlike($out, qr/^Repinned/m, 'repin --dry-run: never claims it repinned');
    is_deeply(snap(), $before, 'repin --dry-run: registry and resources byte for byte unchanged');
    is($reg->host_get($host, 'system_pin'), 'pin-a', 'repin --dry-run: pin still pin-a');
    is_deeply([ hook_calls() ], [], 'repin --dry-run: no hook, no node call');

    ($rc, $out) = cli('hps-onboard', 'repin', $host, '--to-latest', '--dry-run');
    is($rc, 0, 'repin --to-latest --dry-run exits 0') or diag $out;
    like($out, qr/pin-a -> pin-c/, 'repin --to-latest --dry-run: resolves the latest pin');
    is_deeply(snap(), $before, 'repin --to-latest --dry-run: nothing written');

    ($rc, $out) = cli('hps-onboard', 'repin', $bare, '--pin', 'pin-a', '--dry-run', '--json');
    my $j = eval { JSON::PP::decode_json($out) } || do { diag $out; {} };
    is($j->{dry_run}, 1, 'repin --dry-run --json: dry_run');
    is($j->{to}, 'pin-a', 'repin --dry-run --json: to');
    is_deeply([ map { $_->{key} } @{ $j->{changes} || [] } ], [ 'system_pin', 'repinned_at' ], 'a host with no pin: no system_pin_previous change');
    is_deeply(snap(), $before, 'repin --dry-run --json: nothing written');

    # the checks still run in a dry run, and still write nothing
    ($rc, $out) = cli('hps-onboard', 'repin', $held, '--pin', 'pin-b', '--dry-run');
    is($rc, 3, 'repin --dry-run on a HELD host is refused (3)');
    ($rc, $out) = cli('hps-onboard', 'repin', $host, '--pin', 'pin-a', '--dry-run');
    is($rc, 3, 'repin --dry-run to the pin it is on is refused (3)');
    ($rc, $out) = cli('hps-onboard', 'repin', $host, '--pin', 'pin-zzz', '--dry-run');
    is($rc, 4, 'repin --dry-run to a missing pin exits 4');
    is_deeply(snap(), $before, 'refused dry runs wrote nothing');

    # the real repin is unchanged, and what the dry run printed is what it did
    ($rc, $out) = cli('hps-onboard', 'repin', $host, '--pin', 'pin-b');
    is($rc, 0, 'repin without --dry-run exits 0');
    like($out, qr/^Repinned 525400000002: pin-a -> pin-b$/m, 'repin without --dry-run: as before');
    is($reg->host_get($host, 'system_pin'), 'pin-b', 'the real repin repins');
    is($reg->host_get($host, 'system_pin_previous'), 'pin-a', '... and keeps the previous pin');
}

# --- hps-onboard: each verb refuses the options it does not implement -------------------------
{
    my @cases = (
        # [ verb args, option ]
        [ [ 'list' ],                                   '--dry-run' ],
        [ [ 'list', '--all' ],                          '--dry-run' ],
        [ [ 'show', $host ],                            '--dry-run' ],
        [ [ 'assign', $held, '--type', 'TCH', '--profile', 'CONVERGED', '--os', 'x86_64:nixos:26.05', '--pin', 'pin-a' ], '--dry-run' ],
        [ [ 'set-key', $host, '--host-key', 'boot_bridge=br-x' ], '--dry-run' ],
        [ [ 'nets', $host, '--attach', 'mgmt' ],        '--dry-run' ],
        [ [ 'nets', $host ],                            '--dry-run' ],
        [ [ 'reaudit', $held ],                         '--dry-run' ],
        [ [ 'repin', $host, '--pin', 'pin-c' ],         '--force' ],
        [ [ 'assign', $held, '--type', 'TCH', '--profile', 'CONVERGED', '--os', 'x86_64:nixos:26.05', '--pin', 'pin-a' ], '--force' ],
        [ [ 'nets', $host, '--attach', 'mgmt' ],        '--force' ],
        [ [ 'boot-mode', $host, '--pinned' ],           '--force' ],
        [ [ 'prune-agents' ],                           '--force' ],
        [ [ 'reaudit', $held ],                         '--force' ],
        [ [ 'set-key', $host, '--host-key', 'boot_bridge=br-x' ], '--force' ],
        [ [ 'unset-key', $host, '--host-key', 'boot_bridge' ], '--force' ],
        # an option meant for another verb, which would otherwise be dropped on the floor
        [ [ 'show', $host ],                            '--attach=mgmt' ],
        [ [ 'reaudit', $held ],                         '--pin=pin-b' ],
        [ [ 'forget', $host ],                          '--to-latest' ],
        [ [ 'repin', $host, '--pin', 'pin-c' ],         '--os=x86_64:nixos:26.05' ],
    );
    for my $c (@cases) {
        my ($args, $opt) = @$c;
        my $before = snap();
        my ($rc, $out) = cli('hps-onboard', @$args, $opt);
        (my $name = $opt) =~ s/=.*//;
        is($rc, 2, "hps-onboard $args->[0] $opt: usage error (exit 2)") or diag $out;
        like($out, qr/^hps-onboard \Q$args->[0]\E: \Q$name\E is not supported by this verb; nothing was changed$/m,
            "hps-onboard $args->[0] $opt: names the verb and the option");
        is_deeply(snap(), $before, "hps-onboard $args->[0] $opt: nothing changed");
    }
    is_deeply([ hook_calls() ], [], 'the refusals ran no hook');
    is($reg->host_get($held, 'STATE'), 'HELD', 'a refused assign left the host HELD');
    ok(!$reg->host_exists($host, 'nets'), 'a refused nets --attach attached nothing');
}

# --- hps-onboard: the verbs that honoured the flags still do ----------------------------------
{
    my $before = snap();
    my ($rc, $out) = cli('hps-onboard', 'forget', $host, '--dry-run');
    is($rc, 0, 'forget --dry-run still works') or diag $out;
    like($out, qr/^Dry run host 525400000002 \(tch-002\), agent name tch-002\.lab\.hps/m, 'forget --dry-run: prints the plan');
    is_deeply(snap(), $before, 'forget --dry-run: nothing written');
    ok($reg->host_exists($host), 'forget --dry-run: the host is still there');

    ($rc, $out) = cli('hps-onboard', 'forget', $host, '--dry-run', '--force');
    is($rc, 0, 'forget --dry-run --force is still accepted') or diag $out;

    ($rc, $out) = cli('hps-onboard', 'prune-agents', '--dry-run');
    is($rc, 0, 'prune-agents --dry-run still works') or diag $out;
    like($out, qr/Stale agents that would be removed: 0/, 'prune-agents --dry-run: prints the plan');
    is_deeply([ hook_calls() ], ['agents'], 'prune-agents --dry-run: only the read-only listing call');
    is_deeply(snap(), $before, 'prune-agents --dry-run: nothing written');

    $reg->os_set('x86_64:nixos:26.05', 'name', 'nixos');
    $reg->host_set($host, $_->[0], $_->[1]) for [ HOST_PROFILE => 'CONVERGED' ], [ PROFILE => 'CONVERGED' ],
        [ os_id => 'x86_64:nixos:26.05' ], [ TYPE => 'TCH' ];
    my $s2 = snap();
    ($rc, $out) = cli('hps-onboard', 'boot-mode', $host, '--starter', '--dry-run');
    is($rc, 3, 'boot-mode --dry-run still reaches its own checks (no starter synced here: refused, 3)') or diag $out;
    unlike($out, qr/not supported by this verb/, 'boot-mode --dry-run is not refused as unsupported');
    is_deeply(snap(), $s2, 'boot-mode --dry-run: nothing written');

    ($rc, $out) = cli('hps-onboard', 'list', '--all', '--json');
    is($rc, 0, 'list --all --json (output options on read verbs) are still accepted');
}

# --- hps-pins: --dry-run belongs to prune --------------------------------------------------------
{
    my $before = snap();
    for my $c ([ 'delete', 'pin-a' ], [ 'latest', 'pin-b' ], [ 'list' ], [ 'verify', 'pin-a' ]) {
        my ($rc, $out) = cli('hps-pins', @$c, '--dry-run');
        is($rc, 2, "hps-pins $c->[0] --dry-run: usage error (exit 2)") or diag $out;
        like($out, qr/^hps-pins \Q$c->[0]\E: --dry-run is not supported by this verb; nothing was changed$/m, "hps-pins $c->[0] --dry-run: names the verb");
    }
    my ($rc, $out) = cli('hps-pins', 'verify', '--keep-previous', '2', '--all');
    is($rc, 2, 'hps-pins verify --keep-previous: usage error');
    ($rc, $out) = cli('hps-pins', 'prune', '--all');
    is($rc, 2, 'hps-pins prune --all: usage error');
    is_deeply(snap(), $before, 'hps-pins refusals: every pin still on disk, latest unmoved');
    ok(-d "$res/nixos/pin-a", 'hps-pins delete --dry-run did not delete the pin');

    ($rc, $out) = cli('hps-pins', 'prune', '--dry-run');
    is($rc, 0, 'hps-pins prune --dry-run still works') or diag $out;
    like($out, qr/would delete|keep /, 'hps-pins prune --dry-run: prints the plan');
    is_deeply(snap(), $before, 'hps-pins prune --dry-run: nothing deleted');
    ($rc, $out) = cli('hps-pins', 'verify', '--all');
    is($rc, 0, 'hps-pins verify --all still works') or diag $out;
}

# --- hps-cluster-config: --dry-run is for set and apply -------------------------------------------
{
    my $keyfile = "$tmp/key.pub";
    spit($keyfile, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKHq0M6bq5fV8f1P4F8m0QmX1b3b9m6l0v1Z4q8w2c5k test\@example\n");
    my $before = snap();
    for my $c ([ 'sysadmin-key', 'add', $keyfile ], [ 'sysadmin-key', 'remove', 'test' ], [ 'sysadmin-key', 'list' ], [ 'show' ], [ 'get', 'network_dns_domain' ], [ 'export' ]) {
        my ($rc, $out) = cli('hps-cluster-config', @$c, '--dry-run');
        is($rc, 2, "hps-cluster-config @$c[0 .. ($c->[0] eq 'sysadmin-key' ? 1 : 0)] --dry-run: usage error (exit 2)") or diag $out;
        like($out, qr/^hps-cluster-config \Q$c->[0]\E.*: --dry-run is not supported by this verb; nothing was changed$/m, '... names the verb');
    }
    ok(!-e "$base/sysadmin_authorized_keys", 'sysadmin-key add --dry-run did not write the key file');
    my ($rc, $out) = cli('hps-cluster-config', 'set', 'network_dns_domain', 'x.hps', '--config-base', $base);
    is($rc, 2, 'set --config-base: usage error (it is only for sysadmin-key)');
    ($rc, $out) = cli('hps-cluster-config', 'sysadmin-key', 'list', '--allow-empty');
    is($rc, 2, 'sysadmin-key list --allow-empty: usage error (only remove takes it)');
    is_deeply(snap(), $before, 'hps-cluster-config refusals: nothing written');

    ($rc, $out) = cli('hps-cluster-config', 'set', 'network_dns_domain', 'x.hps', '--dry-run');
    is($rc, 0, 'hps-cluster-config set --dry-run still works') or diag $out;
    like($out, qr/dry run, nothing written/, 'set --dry-run: prints the plan');
    is_deeply(snap(), $before, 'set --dry-run: nothing written');
    ($rc, $out) = cli('hps-cluster-config', 'sysadmin-key', 'add', $keyfile, '--config-base', $base);
    is($rc, 0, 'sysadmin-key add still works with --config-base') or diag $out;
    ok(-e "$base/sysadmin_authorized_keys", '... and writes the key file');
}

done_testing;
