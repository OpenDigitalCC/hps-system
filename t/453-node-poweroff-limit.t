#!/usr/bin/env perl
# hps-node power-off waits for a host to read off before it forces the power off: without --force-after
# the limit follows what the host carries (lab 2026-12-02, base-001: five machines, forced after a flat
# 120 s while the node was still stopping them). The node stops the machines of one priority and storage
# role together and the groups in order, so the limit is power_off_wait_seconds (120) plus
# power_off_guest_stop_seconds (120) per group of the machines the workload records say run on the host,
# at most power_off_wait_max_seconds (1800). The first line of the output states the limit and why.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Node;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };

# A BMC that always reads on: the host never goes off by itself, so power_off forces after its limit.
package StuckBmc {
    sub new { return bless { calls => [] }, shift }
    sub run {
        my ($s, $action, $host, @x) = @_;
        push @{ $s->{calls} }, join ' ', $action, $host, @x;
        return { rc => 0, stdout => qq({"power":"on"}\n), stderr => '', missing => 0 } if $action eq 'status';
        return { rc => 0, stdout => '', stderr => '', missing => 0 };
    }
}

my %DISK = ('sch-a' => 'ata-FAKE_SSD_A', 'sch-b' => 'ata-FAKE_SSD_B');
sub machine {
    my ($wname, $vm, %o) = @_;
    return { name => $wname, project => 'lab', vms => [ { name => $vm, memory_mib => 1024, vcpus => 1, boot => 'network', nets => ['mgmt'],
        compute_host => $DrainFixture::HOST, (defined $o{priority} ? (priority => $o{priority}) : ()),
        ($DISK{$vm} ? (disks => [ { name => 'data', host_disk => $DISK{$vm} } ]) : ()) } ] };
}

# the fleet of base-001: two storage hosts (a disk of the host: priority 1 by default, providers) and three
# compute hosts (priority 3 by default; one of them says 2): five machines, three stop groups
my @FLEET = ([ 'zz-sa', 'sch-a' ], [ 'zz-sb', 'sch-b' ], [ 'aa-t1', 'tch-1' ], [ 'aa-t2', 'tch-2' ], [ 'aa-t3', 'tch-3', priority => 2 ]);

sub rig {
    my (%o) = @_;
    my ($f, $wl) = DrainFixture::setup();
    for my $m (@{ $o{fleet} // [] }) {
        my ($w, $vm, @o) = @$m;
        StorageFixture::write_def($f, machine($w, $vm, @o));
        $wl->run('create', $w);
        $wl->run('start', $w);
    }
    my @log;
    my $bmc = StuckBmc->new;
    my $n = HPS::Node->new(host => 'sch-001', registry => $f->{reg}, storage => $f->{mk}->(), runner => $f->{ce}, workload => $wl,
        bmc => $bmc, logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $StorageFixture::NOW }, sleep => sub { $StorageFixture::NOW += $_[0] }, poll => 5);
    return ($n, $f, \@log, $wl);
}

# the limit power_off decides on, from its first output line
sub first_line { my ($log) = @_; return $log->[0] }

#=== no machines on the host: the base default, 120 s
{
    my ($n, $f, $log) = rig();
    my $r = $n->power_off(settle => 0);
    is(first_line($log), 'info power-off sch-001: waits up to 120 s before forcing: no machines running on the host', 'no machines: 120 s, and the first line says so');
    like($r->{message}, qr/^not off after 120 s: /, 'the force came after 120 s');
}

#=== five machines in three stop groups: 120 + 3 x 120
{
    my ($n, $f, $log, $wl) = rig(fleet => \@FLEET);
    my $r = $n->power_off(settle => 0);
    is(first_line($log), 'info power-off sch-001: waits up to 480 s before forcing: 5 machines in 3 stop groups', 'five machines in three groups: 480 s, the first line says so');
    like($r->{message}, qr/^not off after 480 s: /, 'the force came after 480 s');
    # the clock moved by the limit (polled at 5 s up to the deadline) before the force
    my ($l, $why) = $n->force_limit;
    is("$l|$why", '480|5 machines in 3 stop groups', 'force_limit() says the same');
}

#=== not the count of machines: five machines of one priority and role are one group
{
    my ($n, $f, $log) = rig(fleet => [ map { [ "w$_", "tch-$_" ] } 1 .. 5 ]);
    my ($l, $why) = $n->force_limit;
    is("$l|$why", '240|5 machines in 1 stop group', 'five machines of one priority and role: one group, 240 s');
}

#=== a machine that is not running, or runs on another host, is not counted
{
    my ($n, $f, $log, $wl) = rig(fleet => \@FLEET);
    StorageFixture::write_def($f, machine('idle', 'tch-9', priority => 5));
    $wl->run('create', 'idle');    # defined, never started
    my ($l, $why) = $n->force_limit;
    is("$l|$why", '480|5 machines in 3 stop groups', 'a defined machine that is not running adds nothing');
    $wl->run('stop', 'aa-t3');
    ($l, $why) = $n->force_limit;
    is("$l|$why", '360|4 machines in 2 stop groups', 'a stopped machine leaves its group: the limit follows what runs now');
}

#=== --force-after given: it wins, uncapped, and the line says so
{
    my ($n, $f, $log) = rig(fleet => \@FLEET);
    my $r = $n->power_off(force_after => 30, settle => 0);
    is(first_line($log), 'info power-off sch-001: waits up to 30 s before forcing: given with --force-after', 'explicit --force-after wins over the machines');
    like($r->{message}, qr/^not off after 30 s: /, 'the force came after 30 s');
    ($n, $f, $log) = rig(fleet => \@FLEET);
    $f->{reg}->cluster_set('lab', 'power_off_wait_max_seconds', 300);
    $n->power_off(force_after => 5000, settle => 0);
    is(first_line($log), 'info power-off sch-001: waits up to 5000 s before forcing: given with --force-after', 'an explicit value is not capped');
}

#=== the cap
{
    my ($n, $f, $log) = rig(fleet => \@FLEET);
    $f->{reg}->cluster_set('lab', 'power_off_wait_max_seconds', 300);
    my $r = $n->power_off(settle => 0);
    is(first_line($log), 'info power-off sch-001: waits up to 300 s before forcing: 5 machines in 3 stop groups; capped at power_off_wait_max_seconds', 'the total is capped by power_off_wait_max_seconds');
    like($r->{message}, qr/^not off after 300 s: /, 'the force came at the cap');
    ($n, $f, $log) = rig(fleet => \@FLEET);
    $f->{reg}->cluster_set('lab', 'power_off_guest_stop_seconds', 1800);
    my ($l) = $n->force_limit;
    is($l, 1800, 'with the cap at its default 1800 s a large per-group allowance stops there');
}

#=== the three keys
{
    my ($n, $f, $log) = rig(fleet => \@FLEET);
    $f->{reg}->cluster_set('lab', 'power_off_wait_seconds', 60);
    $f->{reg}->cluster_set('lab', 'power_off_guest_stop_seconds', 90);
    my ($l, $why) = $n->force_limit;
    is($l, 60 + 3 * 90, 'power_off_wait_seconds and power_off_guest_stop_seconds set the formula');
    $f->{reg}->cluster_set('lab', 'power_off_guest_stop_seconds', 'plenty');
    ($l) = $n->force_limit;
    is($l, 60 + 3 * 120, 'a bad value falls back to the default 120');
    ok((grep { /^warning power_off_guest_stop_seconds='plenty' is not an integer 1\.\.1800; using 120/ } @$log), 'and is warned about, naming the key');
    my ($n2, $f2) = rig();
    $f2->{reg}->cluster_set('lab', 'power_off_wait_seconds', 0);
    ($l, $why) = $n2->force_limit;
    is("$l|$why", '0|no machines running on the host', 'power_off_wait_seconds 0 is allowed (force at once)');
}

#=== records that cannot be read: the longest wait, and the reason
{
    my ($n, $f, $log) = rig();
    $f->{reg}->cluster_set('lab', 'workload_broken', 'not json at all');
    my ($l, $why) = $n->force_limit;
    is($l, 1800, 'an unreadable workload record: the maximum, never the short default');
    like($why, qr/cannot be read/, 'and the reason says so');
}

#=== the first line of the CLI output
{
    my $fx = StorageFixture::setup();
    use File::Temp qw(tempdir);
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    open(my $s, '>', "$tmp/bmc") or die;
    print {$s} <<'BMC';
#!/usr/bin/env bash
case "$1" in
  status) echo '{"power":"off"}' ;;
esac
exit 0
BMC
    close $s;
    chmod 0755, "$tmp/bmc";
    local $ENV{HPS_CONFIG_BASE}       = $fx->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}   = "$fx->{base}/system.db";
    local $ENV{HPS_RUN_CMD}           = "$tmp/hps-run";
    local $ENV{HPS_BMC_CMD}           = "$tmp/bmc";
    local $ENV{HPS_NODE_NO_SYSLOG}    = 1;
    local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
    local $ENV{HPS_NODE_POLL}         = 0;
    local $ENV{SHIM_DIR}              = $tmp;
    my $run = sub { my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-node", @_); my $out = qx(@cmd 2>&1); return ($? >> 8, $out) };
    my ($rc, $out) = $run->('power-off', 'sch-001');
    is($rc, 0, 'cli: power-off of a host with no machines, BMC reads off: 0');
    is((split /\n/, $out)[0], 'hps-node: power-off sch-001: waits up to 120 s before forcing: no machines running on the host', 'cli: the first output line states the limit and why');
    ($rc, $out) = $run->('power-off', 'sch-001', '--force-after', '45');
    is((split /\n/, $out)[0], 'hps-node: power-off sch-001: waits up to 45 s before forcing: given with --force-after', 'cli: with --force-after the first line says so');
}

is($HPS::Node::DEFAULT_FORCE_AFTER, 120, 'the base default is 120 s');

done_testing;
