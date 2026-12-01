package StateCli;
# Real node scripts for the tests of the command line of the push of the IPS state: the two scripts of the
# bootstrap layer (bootstrap/scripts) installed beside hps-state in DIR/sbin, one state root for each MAC
# under DIR/nodes/<mac>/state, and a stand-in for scripts/hps-run.sh (DIR/hps-run) that runs them the way
# `hps-run.sh --json [--input] <mac> <script> [args]` runs a node script: one JSON run result. The test hook
# of the scripts stands in for a mounted volume.
#
# setup($dir): returns {env => {HPS_RUN_CMD, SHIM_BASE, HPS_STATE_NO_SYSLOG}, state_root => sub ($mac)}.
use strict;
use warnings;
use File::Path qw(make_path);
use File::Copy qw(copy);
use FindBin qw($Bin);

my $ROOT = "$Bin/..";

sub setup {
    my ($dir) = @_;
    my $bin = "$dir/sbin";
    make_path($bin, "$dir/nodes");
    for my $s (qw(ips-state-receive ips-state-status)) {
        copy("$ROOT/bootstrap/scripts/$s", "$bin/$s") or die "$s: $!";
        chmod 0755, "$bin/$s";
    }
    symlink("$ROOT/bin/hps-state", "$bin/hps-state") unless -e "$bin/hps-state";
    copy("$Bin/lib/state-hps-run", "$dir/hps-run") or die "state-hps-run: $!";
    chmod 0755, "$dir/hps-run";
    return {
        env => { HPS_RUN_CMD => "$dir/hps-run", SHIM_BASE => $dir, HPS_STATE_NO_SYSLOG => 1 },
        state_root => sub { my ($mac) = @_; return "$dir/nodes/$mac/state" },
    };
}

1;
