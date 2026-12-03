#!/usr/bin/env perl
# hps-workload set --disk-mbps / --disk-iops: a disk's throughput limit changes in the stored definition
# without destroying the workload (the definition check, derived, the disks and VMs it can name), and the
# next start of a shut-off guest re-defines it in place with vm-define --replace when the limits differ from
# the ones it was defined with (as --boot-nic does). Nothing is applied to a running guest.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;
use HPS::Workload::Net;

my @DB_MACS = ('52:54:00:aa:00:01', '52:54:00:aa:00:02');
my $DEV = '/dev/md/t0-db-root';
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub rec { my ($f) = @_; return $f->{reg}->cluster_get_json('lab', 'workload_t0') }
sub set_rec { my ($f, $cb) = @_; my $r = rec($f); $cb->($r); $f->{reg}->cluster_set('lab', 'workload_t0', $r); return }
sub calls { my ($f) = @_; return [ map { [ $_->{script}, @{ $_->{args} } ] } $f->{ce}->calls ] }
sub scripts { my ($f) = @_; return [ map { $_->{script} } $f->{ce}->calls ] }
sub path { my ($f) = @_; return $f->{reg}->workload_dir('lab') . '/t0.json' }
sub stored { my ($f) = @_; open(my $fh, '<', path($f)) or die; local $/; return JSON::PP->new->decode(<$fh>) }
sub raw { my ($f) = @_; open(my $fh, '<', path($f)) or die; local $/; return <$fh> }
sub db_disk { my ($f) = @_; return stored($f)->{vms}[1]{disks}[0] }
sub status_out { return "NIC t0-db 0 vnet0 br-mgmt $DB_MACS[0] vlans=-\nNIC t0-db 1 vnet1 br-db $DB_MACS[1] vlans=-\nVM t0-db $_[0]\n" }
sub db_define { my ($f) = @_; return join ' ', @{ rec($f)->{vms}{'t0-db'}{define} } }

# A created workload (two VMs, one disk each), t0-db with recorded MACs.
sub created {
    my $f = StorageFixture::setup_workload();
    my $wl = $f->{wl}->();
    $wl->run('create', 't0');
    set_rec($f, sub { $_[0]{vms}{'t0-db'}{macs} = [@DB_MACS] });
    $f->{ce}{calls} = [];
    return ($f, $wl);
}
sub set_disk { my ($wl, %a) = @_; return HPS::Workload::Net::set_net($wl, 't0', vm => 't0-db', %a) }

#--- set --disk-mbps: a number, stored as a number, the marker dropped
{
    my ($f, $wl) = created();
    my $before = raw($f);
    my $r = set_disk($wl, disk_mbps => '50', dry_run => 1);
    like($r->{changes}[0]{field}, qr/^mbps_max of disk root of VM t0-db$/, 'dry run: the change is listed');
    is($r->{changes}[0]{now}, 50, '... with the new value');
    is(raw($f), $before, 'dry run: nothing written');
    $r = set_disk($wl, disk_mbps => '50');
    is(db_disk($f)->{mbps_max}, 50, 'stored as a number');
    ok(!exists db_disk($f)->{mbps_max_derived}, 'no derived marker on an explicit limit');
    like(join(' ', @{ $r->{notes} }), qr/a disk limit takes effect at the next hps-workload start of the VM after it is shut off.*nothing is applied to it live/, 'the note says when, and that a running guest keeps its limits');
    is_deeply([ $f->{ce}->calls ], [], 'no node is called');
    is(scalar @{ set_disk($wl, disk_mbps => '50')->{changes} }, 0, 'the same value again is no change');
    set_disk($wl, disk_mbps => '999999');
    is(db_disk($f)->{mbps_max}, 999999, 'the top of the range');
    my $other = stored($f)->{vms}[0]{disks}[0];
    ok(!exists $other->{mbps_max}, 'the other VM is untouched');
}

#--- set --disk-iops: a number or none
{
    my ($f, $wl) = created();
    set_disk($wl, disk_iops => '3000');
    is(db_disk($f)->{iops_max}, 3000, 'iops_max stored');
    my $r = set_disk($wl, disk_iops => 'none');
    ok(!exists db_disk($f)->{iops_max}, 'none removes iops_max');
    is($r->{changes}[0]{was}, 3000, '... and the change says what it was');
    set_disk($wl, disk_iops => '99999999');
    is(db_disk($f)->{iops_max}, 99999999, 'the top of the range');
    set_disk($wl, disk_iops => '7', disk_mbps => '9');
    is_deeply([ db_disk($f)->{iops_max}, db_disk($f)->{mbps_max} ], [ 7, 9 ], 'both in one call');
}

#--- the range is the define range, refused as usage before anything is written
{
    my ($f, $wl) = created();
    my $before = raw($f);
    for my $bad ('0', '1000000', 'x', '', '1.5', '-1', 'Derived', '05') {
        my $e = err_of(sub { set_disk($wl, disk_mbps => $bad) });
        is($e && $e->kind, 'usage', "--disk-mbps '$bad': usage");
    }
    for my $bad ('0', '100000000', 'x', '', 'None', '1.5') {
        my $e = err_of(sub { set_disk($wl, disk_iops => $bad) });
        is($e && $e->kind, 'usage', "--disk-iops '$bad': usage");
    }
    my $e = err_of(sub { set_disk($wl, disk_mbps => undef) });
    is($e && $e->kind, 'usage', 'an undefined value: usage');
    is(raw($f), $before, 'refusals changed nothing');
}

#--- derived: the explicit limit goes, the one define would derive takes its place
{
    my ($f, $wl) = created();
    $f->{reg}->host_set($StorageFixture::MAC, 'storage_pool_write_mbps', 400);
    $f->{reg}->host_set($StorageFixture::MAC, 'storage_measured_at', '2026-11-13T09:00:00Z');
    set_disk($wl, disk_mbps => '10');
    my $r = set_disk($wl, disk_mbps => 'derived');
    is(db_disk($f)->{mbps_max}, 100, 'derived: 400 x 0.25');
    like(db_disk($f)->{mbps_max_derived}, qr/^tenant_write_fraction 0\.25 \(default\) x storage_pool_write_mbps 400 of sch-001/, 'with its source');
    is($r->{changes}[0]{was}, 10, 'the change says what it was');
    is($r->{changes}[0]{now}, 100, 'and what it is');
    is(scalar @{ set_disk($wl, disk_mbps => 'derived')->{changes} }, 0, 'derived again with the same figure: no change');
    $f->{reg}->host_set($StorageFixture::MAC, 'storage_pool_write_mbps', 800);
    $r = set_disk($wl, disk_mbps => 'derived');
    is(db_disk($f)->{mbps_max}, 200, 'derived again after a new measurement follows it');
    # no figure at all: no limit, said
    $f->{reg}->host_unset($StorageFixture::MAC, 'storage_pool_write_mbps');
    $r = set_disk($wl, disk_mbps => 'derived');
    ok(!exists db_disk($f)->{mbps_max} && !exists db_disk($f)->{mbps_max_derived}, 'no figure: the disk has no mbps_max');
    like(join(' ', @{ $r->{notes} }), qr/derived: the disk has no mbps_max, there is no figure to derive it from \(none: no storage host of the disk has a measured storage_pool_write_mbps/, 'and the note says why');
    ok(defined HPS::Workload::validate(stored($f), layout => StorageFixture::layout()), 'the stored definition still validates');
}

#--- which VM and which disk
{
    my ($f, $wl) = created();
    my $e = err_of(sub { HPS::Workload::Net::set_net($wl, 't0', disk_mbps => '5') });
    is($e && $e->kind, 'usage', 'two VMs, no --vm: usage');
    like($e->message, qr/has 2 VMs: --vm <vm> says which/, '... saying so');
    $e = err_of(sub { set_disk($wl, disk_mbps => '5', vm => 'nope') });
    is($e && $e->kind, 'refused', 'an unknown VM is refused');
    $e = err_of(sub { set_disk($wl, disk_mbps => '5', disk => 'scratch') });
    is($e && $e->kind, 'refused', 'an unknown disk is refused');
    like($e->message, qr/VM t0-db has no disk 'scratch' \(its disks: root\)/, '... naming the disks it has');
    $e = err_of(sub { set_disk($wl, disk => 'root') });
    is($e && $e->kind, 'usage', '--disk alone: usage');
    like($e->message, qr/--disk needs --disk-mbps or --disk-iops/, '... saying so');
    set_disk($wl, disk_mbps => '6', disk => 'root');
    is(db_disk($f)->{mbps_max}, 6, 'a named disk');
    # two disks: --disk is required
    my $d = stored($f);
    push @{ $d->{vms}[1]{disks} }, { name => 'scratch', size => '8G', legs => [ { host => 'sch-001', pool => 'lab' } ] };
    StorageFixture::write_def($f, $d);
    $e = err_of(sub { set_disk($wl, disk_mbps => '5') });
    is($e && $e->kind, 'usage', 'two disks, no --disk: usage');
    like($e->message, qr/VM t0-db has 2 disks: --disk <name> says which \(root, scratch\)/, '... listing them');
    set_disk($wl, disk_mbps => '8', disk => 'scratch');
    is(stored($f)->{vms}[1]{disks}[1]{mbps_max}, 8, 'the named disk of two');
    is(stored($f)->{vms}[1]{disks}[0]{mbps_max}, 6, 'the other is as it was');
}

#--- start after set: the shut-off guest is re-defined in place, once; the record keeps what it was defined with
{
    my ($f, $wl) = created();
    is(db_define($f) =~ /--disk-mbps/ ? 1 : 0, 0, 'created without a limit: the record has none');
    set_disk($wl, disk_mbps => '50', disk_iops => '2000');
    $f->{ce}{out}{'vm-status'} = status_out('shut off');
    my $r = $wl->run('start', 't0', vm => 't0-db');
    ok($r->{ok}, 'start ok');
    is_deeply(calls($f), [
        [ 'mirror-assemble', 't0-db-root', '--leg', 'local:lab/enc/vm/t0-t0-db-root', '--leg', 'iscsi:192.0.2.50:iqn.2026-01.lab.nas:hpslab-t0-db' ],
        [ 'vm-status', 't0-db' ],
        [ 'vm-define', 't0-db', '--memory', 4096, '--vcpus', 4, '--disk', $DEV, '--disk-iops', 2000, '--disk-mbps', 50,
          '--net', 'br-mgmt', '--mac', $DB_MACS[0], '--net', 'br-db', '--mac', $DB_MACS[1],
          '--image', '/lab/enc/images/debian-13-generic-amd64.qcow2', '--replace' ],
        [ 'vm-start', 't0-db', '--priority', 1 ] ], 'status, the re-define in place with the limits and the recorded MACs, start') or diag explain calls($f);
    ok((grep { /VM t0-db is defined with disk limits \Q$DEV\E none.*, the definition says \Q$DEV\E iops=2000,mbps=50.*; re-defining it in place/ } @{ $f->{log} }), 'logged') or diag explain $f->{log};
    like(db_define($f), qr/--disk \Q$DEV\E --disk-iops 2000 --disk-mbps 50 /, 'the record holds what it was defined with');
    is_deeply(rec($f)->{vms}{'t0-db'}{macs}, \@DB_MACS, 'the MACs are unchanged');
    $f->{ce}{calls} = [];
    $wl->run('start', 't0', vm => 't0-db');
    is_deeply(scripts($f), [ 'mirror-assemble', 'vm-status', 'vm-start' ], 'the next start: defined as wanted, no re-define');
    # a lower limit, and then none
    set_disk($wl, disk_mbps => '20');
    $f->{ce}{calls} = [];
    $wl->run('start', 't0', vm => 't0-db');
    my ($def) = grep { $_->{script} eq 'vm-define' } $f->{ce}->calls;
    is_deeply([ @{ $def->{args} }[ 5 .. 10 ] ], [ '--disk', $DEV, '--disk-iops', 2000, '--disk-mbps', 20 ], 'a changed limit is applied the same way');
    set_disk($wl, disk_mbps => 'derived', disk_iops => 'none');
    $f->{ce}{calls} = [];
    $wl->run('start', 't0', vm => 't0-db');
    ($def) = grep { $_->{script} eq 'vm-define' } $f->{ce}->calls;
    ok($def && !(grep { /^--disk-(?:iops|mbps)$/ } @{ $def->{args} }), 'no figure to derive and iops none: re-defined with no limit at all');
    unlike(db_define($f), qr/--disk-/, 'the record is back to create\'s arguments');
}

#--- a running guest is not re-defined; said, started as before
{
    my ($f, $wl) = created();
    set_disk($wl, disk_mbps => '50');
    $f->{ce}{out}{'vm-status'} = status_out('running');
    ok($wl->run('start', 't0', vm => 't0-db')->{ok}, 'start of a running guest ok');
    is_deeply(scripts($f), [ 'mirror-assemble', 'vm-status', 'vm-start' ], 'no re-define');
    ok((grep { /VM t0-db is 'running', so its disk limits are not applied now; they are applied at the next start after it is shut off/ } @{ $f->{log} }), 'the log says it waits for the next start');
    unlike(db_define($f), qr/--disk-/, 'the record still holds what it was defined with');
}

#--- a guest the host lost (vm-status 4): re-defined with the limits, no --replace; the edit does not refuse it
{
    my ($f, $wl) = created();
    set_disk($wl, disk_mbps => '50');
    $f->{ce}{rc}{'vm-status'} = 4;
    ok($wl->run('start', 't0', vm => 't0-db')->{ok}, 'start ok');
    my ($def) = grep { $_->{script} eq 'vm-define' } $f->{ce}->calls;
    is_deeply([ @{ $def->{args} }[ 5 .. 8 ] ], [ '--disk', $DEV, '--disk-mbps', 50 ], 're-defined with the limit');
    ok(!(grep { $_ eq '--replace' } @{ $def->{args} }), 'no --replace');
    like(db_define($f), qr/--disk-mbps 50 /, 'the record has it');
}

#--- no limit change: the steps are what they were
{
    my ($f, $wl) = created();
    $f->{ce}{out}{'vm-status'} = status_out('shut off');
    $wl->run('start', 't0', vm => 't0-db');
    is_deeply(scripts($f), [ 'mirror-assemble', 'vm-status', 'vm-start' ], 'unchanged: status and start only');
    my $r = $wl->run('start', 't0', vm => 't0-db', dry_run => 1);
    is_deeply([ map { $_->{script} } @{ $r->{plan} } ], [ 'mirror-assemble', 'vm-status', 'vm-define', 'vm-start' ], 'unchanged: the dry-run plan is what it was');
}

#--- the dry run lists the in-place re-define, with when
{
    my ($f, $wl) = created();
    set_disk($wl, disk_mbps => '50');
    my $r = $wl->run('start', 't0', vm => 't0-db', dry_run => 1);
    is_deeply([ map { $_->{script} } @{ $r->{plan} } ], [ 'mirror-assemble', 'vm-status', 'vm-define', 'vm-define', 'vm-start' ], 'dry run: the lost-guest define and the in-place define');
    like($r->{plan}[3]{only}, qr/only if t0-db is defined and shut off and its disk limits and machine settings \(\Q$DEV\E mbps=50 \| [^)]*\) differ from the ones it was defined with \(\Q$DEV\E none \| [^)]*\)/, 'dry run says when');
    is(scalar($f->{ce}->calls), 0, 'dry run sends nothing');
}

#--- a definition edited by hand in some other way still refuses the re-define of a lost guest
{
    my ($f, $wl) = created();
    set_disk($wl, disk_mbps => '50');
    my $d = stored($f);
    $d->{vms}[1]{memory_mib} = 8192;
    StorageFixture::write_def($f, $d);
    $f->{ce}{rc}{'vm-status'} = 4;
    my $r = $wl->run('start', 't0', vm => 't0-db');
    ok($r->{ok}, 'a memory edit is a NEXT START field: the lost guest is defined as the definition now says');
    my ($def) = grep { $_->{script} eq 'vm-define' } $f->{ce}->calls;
    is_deeply([ @{ $def->{args} }[ 1, 2 ] ], [ '--memory', 8192 ], '... with the new memory');
}

#--- the CLI
{
    my ($f) = created();
    local $ENV{HPS_CONFIG_BASE}        = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}          = $f->{base};
    local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
    my $run = sub { my $o = qx($^X -I$Bin/../lib/perl $Bin/../bin/hps-workload @_ 2>&1); return ($? >> 8, $o) };
    my ($rc, $out) = $run->('set t0 --vm t0-db --disk-mbps 50 --dry-run');
    is($rc, 0, 'cli set --disk-mbps 50 --dry-run: 0') or diag $out;
    like($out, qr/mbps_max of disk root of VM t0-db: none -> 50/, 'it names the field');
    ok(!exists db_disk($f)->{mbps_max}, 'dry run wrote nothing');
    ($rc, $out) = $run->('set t0 --vm t0-db --disk root --disk-mbps 50 --disk-iops 900');
    is($rc, 0, 'cli set --disk --disk-mbps --disk-iops: 0') or diag $out;
    like($out, qr/note: a disk limit takes effect at the next hps-workload start of the VM after it is shut off/, 'the verb says when it takes effect');
    is_deeply([ db_disk($f)->{mbps_max}, db_disk($f)->{iops_max} ], [ 50, 900 ], 'stored');
    ($rc, $out) = $run->('set t0 --vm t0-db --disk-mbps derived --disk-iops none');
    is($rc, 0, 'cli derived and none: 0') or diag $out;
    ok(!exists db_disk($f)->{iops_max}, 'iops removed');
    for my $bad ('0', '1000000', 'x') {
        ($rc, $out) = $run->("set t0 --vm t0-db --disk-mbps $bad");
        is($rc, 2, "cli set --disk-mbps $bad: usage (2)");
        like($out, qr/--disk-mbps is a whole number of MiB\/s, 1 to 999999, or derived/, '... and says what is allowed');
    }
    ($rc, $out) = $run->('set t0 --vm t0-db --disk-iops 0');
    is($rc, 2, 'cli set --disk-iops 0: usage (2)');
    like($out, qr/--disk-iops is a whole number of operations per second, 1 to 99999999, or none/, '... and says what is allowed');
    ($rc, $out) = $run->('set t0 --vm t0-db --disk root');
    is($rc, 2, 'cli: --disk alone is usage');
    like($out, qr/--disk needs --disk-mbps or --disk-iops/, '... and says so');
    ($rc, $out) = $run->('set t0 --disk-mbps 5');
    is($rc, 2, 'cli: two VMs and no --vm is usage');
    ($rc, $out) = $run->('start t0 --disk-mbps 1');
    is($rc, 2, 'cli: --disk-mbps is only for set');
    like($out, qr/--disk-mbps and --disk-iops are only for set/, '... says so');
    ($rc, $out) = $run->('--help');
    like($out, qr/set <name> \[--vm <vm>\] \[--disk <disk>\] \[--disk-mbps <n\|derived>\] \[--disk-iops <n\|none>\]/, 'usage names the options');
}

done_testing;
