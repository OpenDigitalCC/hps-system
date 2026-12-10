#!/usr/bin/env perl
# What a frozen start skipped is done at the thaw (docs/STATE.md, "The freeze"; docs/adr/0013-the-boot-server-floats.md):
# bin/hps-ips-float-start writes nothing while frozen, takes the layer host from HPS_LAYER_HOST first and from the file
# scripts/run-hps.sh keeps (HPS_LAYER_HOST_FILE, default /run/hps-layer-host) otherwise, and hps-state thaw runs it once the
# freeze is ended. A failure of the float start is one line on stderr and does not change the exit status of the thaw.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use HPS::Registry;
use HPS::Generation;
use HPS::Freeze;

my $TMP  = tempdir(CLEANUP => 1);
my $src  = "$TMP/srv";
my $cfg  = "$src/hps-config";
my $hostfile = "$TMP/layer-host";
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }
sub spit  { open(my $fh, '>', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }
sub gen   { HPS::Generation::current($cfg) }
sub active_host { my $r = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db"); return scalar eval { $r->cluster_get('lab', 'ips_active_host') } }

# run(\%extra_env, @cmd): (exit, stdout, stderr); HPS_LAYER_HOST is not in the environment unless given.
sub run {
    my ($env, @cmd) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDOUT, '>', "$TMP/io.out") or exit 126;
        open(STDERR, '>', "$TMP/io.err") or exit 126;
        %ENV = (PATH => $ENV{PATH}, HPS_CONFIG_BASE => $cfg, HPS_SYSTEM_REGISTRY => "$cfg/system.db", HPS_STATE_NO_SYSLOG => 1,
            HPS_ISSUES_NO_SYSLOG => 1, HPS_LAYER_HOST_FILE => $hostfile, %$env);
        exec($^X, "-I$Bin/../lib/perl", @cmd) or exit 127;
    }
    waitpid($pid, 0);
    return ($? >> 8, slurp("$TMP/io.out"), slurp("$TMP/io.err"));
}
sub float_start { run({ @_ }, "$Bin/../bin/hps-ips-float-start") }
sub thaw        { run({ @_ }, "$Bin/../bin/hps-state", 'thaw', '--root', $src) }
sub freeze_it   { HPS::Freeze::freeze($cfg, by => 'tester', reason => 'cutover', now => 1_800_000_000) }

# --- frozen start: nothing is written ------------------------------------------------------------------------------
$reg->cluster_set('lab', 'ips_active_host', 'old-host');
freeze_it();
my $g = gen();
spit($hostfile, "new-host\n");
my ($rc, $out, $err) = float_start();
is($rc, 0, 'frozen: hps-ips-float-start exits 0');
like($out, qr/the state is frozen: the float key and ips_active_host are not written/, '... and says so');
ok(!-e "$cfg/float.key", '... no float key is written');
is(active_host(), 'old-host', '... ips_active_host is not changed');
is(gen(), $g, '... and the generation does not move');

# --- the thaw does it, with the host from the file ------------------------------------------------------------------
($rc, $out, $err) = thaw();
is($rc, 0, 'hps-state thaw exits 0');
like($out, qr/\Ahps-state: thawed; generation \d+\n\z/, '... and prints its one line only');
is($err, '', '... and nothing on stderr');
is(active_host(), 'new-host', 'after the thaw ips_active_host is the layer host of the file');
ok(-f "$cfg/float.key", '... and the float key is made');
ok(!HPS::Freeze::info($cfg), '... and the state is thawed');

# --- a second run is a no-op ------------------------------------------------------------------------------------------
$g = gen();
($rc, $out) = float_start();
is($rc, 0, 'a second run exits 0');
like($out, qr/ips_active_host is new-host already/, '... says it is there already');
is(gen(), $g, '... and the generation does not move');
($rc, $out) = thaw();
like($out, qr/\Ahps-state: not frozen\n\z/, 'a thaw of a state that is not frozen says so');
is(gen(), $g, '... and moves nothing (the float start is not run)');

# --- the variable comes before the file -------------------------------------------------------------------------------
($rc, $out) = float_start(HPS_LAYER_HOST => 'env-host');
is($rc, 0, 'with the variable and the file: exit 0');
is(active_host(), 'env-host', '... the variable is used');

# --- the host name check applies to the file --------------------------------------------------------------------------
freeze_it();
spit($hostfile, "bad host;name\n");
$g = gen();
($rc, $out) = float_start();
is($rc, 0, 'frozen with a bad name in the file: still nothing to do, exit 0');
{
    ($rc, $out, $err) = thaw();
    is($rc, 0, 'a bad host name in the file: the thaw still exits 0');
    like($out, qr/\Ahps-state: thawed; generation \d+\n\z/, '... and says thawed');
    like($err, qr/\Ahps-state: the thaw is done; hps-ips-float-start failed \(exit 1\): .*does not hold a host name.*\n\z/, '... and one line on stderr says the float start failed');
    is(scalar(() = $err =~ /\n/g), 1, '... one line');
    is(active_host(), 'env-host', '... ips_active_host is not changed');
}
($rc, $out) = float_start();
is($rc, 1, 'hps-ips-float-start with a bad name in the file exits 1');
like($out, qr/the host file \S+ does not hold a host name: it is not recorded/, '... and names the file');
($rc, $out) = float_start(HPS_LAYER_HOST => '-bad');
is($rc, 1, 'a bad name in the variable exits 1');
like($out, qr/HPS_LAYER_HOST does not hold a host name/, '... and names the variable');

# --- no file and no variable: the thaw works and changes no key --------------------------------------------------------
unlink $hostfile;
freeze_it();
($rc, $out, $err) = thaw();
is($rc, 0, 'no file and no variable: the thaw exits 0');
is($err, '', '... with nothing on stderr');
is(active_host(), 'env-host', '... and ips_active_host is not changed');
($rc, $out) = float_start();
is($rc, 0, 'hps-ips-float-start with no host exits 0');
unlike($out, qr/ips_active_host/, '... and says nothing of ips_active_host');

done_testing;
