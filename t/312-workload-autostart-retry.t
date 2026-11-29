#!/usr/bin/env perl
# hps-workload autostart-retry (HPS::Workload::Autostart::retry): when a storage
# host's storage-up has finished, queue one workload-autostart per OTHER paired host
# that has a guest recorded running with an iSCSI disk leg on it (owner ruling
# "retry on storage arrival", 2026-11-29). Nothing for a guest recorded stopped, for
# the arriving host itself, for a host that is not paired, or when the storage-up
# did not exit 0. The job kind workload-autostart-retry carries it.
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Jobs;
use HPS::Workload::Autostart;

# A job queue stand-in: result($id) from a table, submit() recorded.
package FakeJobs {
    sub new { my ($c, %r) = @_; return bless { res => {%r}, sub => [] }, $c }
    sub result { my ($s, $id) = @_; return $s->{res}{$id} }
    sub submit { my ($s, @a) = @_; push @{ $s->{sub} }, [@a]; return sprintf('%08x', scalar @{ $s->{sub} }) }
}

my %MAC = ('sch-001' => '525400000001', 'sch-002' => '525400000002', 'tch-001' => '525400000011', 'tch-002' => '525400000012',
    'tch-003' => '525400000013', 'tch-004' => '525400000014');

sub def {
    my ($name, $host, @leg_hosts) = @_;
    return { name => $name, project => 'lab',
        vms => [ { name => "$name-vm", memory_mib => 1024, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'], compute_host => $host,
            disks => [ { name => 'root', size => '10G', legs => [ map { { host => $_, iqn => "iqn.2026-01.lab.$_:hpslab-$name-root", portal => '192.0.2.50' } } @leg_hosts ] } ] } ] };
}

# world(): hosts sch-001 (the existing one), sch-002 and four compute hosts, all paired but tch-004.
sub world {
    my ($f, $wl);
    $f = StorageFixture::setup_workload(no_def => 1);
    $wl = $f->{wl}->();
    my $reg = $f->{reg};
    for my $h (sort keys %MAC) {
        $reg->host_set($MAC{$h}, 'HOSTNAME', $h);
        $reg->host_set($MAC{$h}, 'TYPE', $h =~ /^sch/ ? 'SCH' : 'TCH');
        $reg->host_set($MAC{$h}, 'ctrl_exec_paired_at', '1800000000') unless $h eq 'tch-004';
    }
    return ($f, $wl);
}

# rec($f, $workload, $vm host name, $state)
sub rec {
    my ($f, $name, $host, $state) = @_;
    $f->{reg}->cluster_set('lab', "workload_$name", { vms => { "$name-vm" => { host => $host, state => $state } } });
    return;
}

sub retry { my ($wl, $jobs, %a) = @_; return HPS::Workload::Autostart::retry($wl, 'sch-002', jobs => $jobs, after_job => 'aabbccdd', %a) }
sub events { my ($f) = @_; return grep { /HPS-(?:EVENT|ALERT) pri=\S+ kind=workload subject=sch-002 state=\S+ autostart retry / } @{ $f->{log} } }

#--- a compute host with a waiting guest is retried, once, behind the storage-up
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is($r->{outcome}, 'queued', 'queued');
    is($r->{exit}, 0, 'exit 0');
    is_deeply($jobs->{sub}, [ [ 'workload-autostart', $MAC{'tch-001'}, '--after-job', 'aabbccdd', '--on-storage-arrival' ] ],
        'one workload-autostart for the compute host, after the storage-up job');
    is_deeply([ map { $_->{guests} } @{ $r->{queued} } ], [ ['mir/mir-vm'] ], 'the guest is named');
    my @ev = events($f);
    is(scalar(@ev), 1, 'one log line');
    like($ev[0], qr/autostart retry sch-002: queued workload-autostart for tch-001 as job 00000001 \(after storage-up job aabbccdd\): mir\/mir-vm recorded running with a disk leg on sch-002$/, 'it says which storage host arrived, which host is retried and why');
    like(HPS::Workload::Autostart::render_retry($r), qr/tch-001: queued workload-autostart as job 00000001 for mir\/mir-vm/, 'text');
}

#--- a host with several waiting guests is queued once; a guest with no leg there queues nothing
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('mir2', 'tch-001', 'sch-002', 'sch-001'));
    StorageFixture::write_def($f, def('other', 'tch-002', 'sch-001', 'sch-001x'));
    $f->{reg}->host_set('525400000099', 'HOSTNAME', 'sch-001x');
    rec($f, 'mir', 'tch-001', 'running');
    rec($f, 'mir2', 'tch-001', 'running');
    rec($f, 'other', 'tch-002', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is_deeply($jobs->{sub}, [ [ 'workload-autostart', $MAC{'tch-001'}, '--after-job', 'aabbccdd', '--on-storage-arrival' ] ], 'tch-001 once; tch-002 (no leg on sch-002) not at all');
    is_deeply($r->{queued}[0]{guests}, [ 'mir/mir-vm', 'mir2/mir2-vm' ], 'both guests named');
}

#--- no guest has a leg there: nothing queued
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('other', 'tch-002', 'sch-001', 'sch-001x'));
    $f->{reg}->host_set('525400000099', 'HOSTNAME', 'sch-001x');
    rec($f, 'other', 'tch-002', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is($r->{outcome}, 'nothing-to-do', 'nothing to do');
    is(scalar @{ $jobs->{sub} }, 0, 'no job');
    like(HPS::Workload::Autostart::render_retry($r), qr/no other host has a guest recorded running waiting for a leg on sch-002/, 'text');
}

#--- a guest recorded stopped (or suspended) is left alone
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('off', 'tch-003', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('held', 'tch-001', 'sch-001', 'sch-002'));
    rec($f, 'off', 'tch-003', 'stopped');
    rec($f, 'held', 'tch-001', 'suspended');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is($r->{outcome}, 'nothing-to-do', 'nothing to do');
    is(scalar @{ $jobs->{sub} }, 0, 'no job for a guest recorded stopped or suspended');
}

#--- the arriving host itself gets nothing here (its own autostart is the pairing hook's)
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('own', 'sch-002', 'sch-001', 'sch-002'));
    rec($f, 'own', 'sch-002', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    retry($wl, $jobs);
    is(scalar @{ $jobs->{sub} }, 0, 'a guest hosted on the arriving host queues nothing');
}

#--- a host that is not paired is skipped
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('away', 'tch-004', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    rec($f, 'away', 'tch-004', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is_deeply($jobs->{sub}, [ [ 'workload-autostart', $MAC{'tch-001'}, '--after-job', 'aabbccdd', '--on-storage-arrival' ] ], 'only the paired host is queued');
    is_deeply([ map { "$_->{host}: $_->{reason}" } @{ $r->{skipped} } ], ['tch-004: not paired'], 'the other is reported skipped');
    ok(scalar(grep { /tch-004 not retried: it is not paired/ } events($f)), 'and logged');
}

#--- a host paired since its latest boot is retried; one whose latest boot is newer than its pairing is skipped
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('booting', 'tch-002', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('same', 'tch-003', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    rec($f, 'booting', 'tch-002', 'running');
    rec($f, 'same', 'tch-003', 'running');
    $f->{reg}->host_set($MAC{'tch-001'}, 'last_boot_at', '1799999000');    # booted, then paired at 1800000000
    $f->{reg}->host_set($MAC{'tch-002'}, 'last_boot_at', '1800000500');    # booted again after that pairing
    $f->{reg}->host_set($MAC{'tch-003'}, 'last_boot_at', '1800000000');    # same second: not older, so paired
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs);
    is_deeply([ map { $_->[1] } @{ $jobs->{sub} } ], [ $MAC{'tch-001'}, $MAC{'tch-003'} ], 'paired after the latest boot (and in the same second) is queued; the booting host is not');
    is_deeply([ map { "$_->{host}: $_->{reason}" } @{ $r->{skipped} } ], ['tch-002: booting'], 'the booting host is reported skipped');
    my @ev = grep { /tch-002 not retried/ } events($f);
    is(scalar(@ev), 1, 'and logged once');
    like($ev[0], qr/autostart retry sch-002: tch-002 not retried: booting: paired before its latest boot; its own pairing runs autostart$/, 'with the reason');
    like(HPS::Workload::Autostart::render_retry($r), qr/tch-002: not retried: booting/, 'text');
    my $d = retry($wl, FakeJobs->new(aabbccdd => { exit => 0 }), dry_run => 1);
    is_deeply([ map { $_->{host} } @{ $d->{queued} } ], [ 'tch-001', 'tch-003' ], 'a dry run applies the same rule');
}

#--- no boot time recorded, or one that is not an epoch: the plain rule (paired is enough)
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    StorageFixture::write_def($f, def('odd', 'tch-002', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    rec($f, 'odd', 'tch-002', 'running');
    $f->{reg}->host_set($MAC{'tch-002'}, 'last_boot_at', '2026-11-29T10:00:00Z');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    retry($wl, $jobs);
    is_deeply([ map { $_->[1] } @{ $jobs->{sub} } ], [ $MAC{'tch-001'}, $MAC{'tch-002'} ], 'no last_boot_at and an unreadable last_boot_at: both queued as before');
}

#--- the storage-up did not succeed, or has no result: nothing queued
for my $case ([ 'failed', { exit => 1 } ], [ 'unfinished', undef ]) {
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    my $jobs = FakeJobs->new(aabbccdd => $case->[1]);
    my $r = retry($wl, $jobs);
    is($r->{outcome}, 'storage-not-up', "storage-up $case->[0]: refused");
    is($r->{exit}, 1, 'exit 1');
    is(scalar @{ $jobs->{sub} }, 0, 'nothing queued');
}

#--- dry run queues nothing
{
    my ($f, $wl) = world();
    StorageFixture::write_def($f, def('mir', 'tch-001', 'sch-001', 'sch-002'));
    rec($f, 'mir', 'tch-001', 'running');
    my $jobs = FakeJobs->new(aabbccdd => { exit => 0 });
    my $r = retry($wl, $jobs, dry_run => 1);
    is($r->{outcome}, 'plan', 'plan');
    is(scalar @{ $jobs->{sub} }, 0, 'nothing queued');
    is(scalar(() = events($f)), 0, 'nothing logged');
}

#--- the job kind
is(HPS::Jobs::validate('workload-autostart-retry', '525400000002', '--after-job', 'aabbccdd'), undef, 'kind: <mac> --after-job <id> allowed');
for my $bad ([], ['525400000002'], [ '525400000002', '--after-job' ], [ '525400000002', '--after-job', 'XYZ' ], [ 'sch-002', '--after-job', 'aabbccdd' ],
    [ '525400000002', '--dry-run', 'aabbccdd' ], [ '525400000002', '--after-job', 'aabbccdd', 'x' ]) {
    like(HPS::Jobs::validate('workload-autostart-retry', @$bad) // '', qr/^workload-autostart-retry: /, 'kind refused: ' . join(' ', @$bad));
}
is_deeply([ HPS::Jobs::command('workload-autostart-retry', [ '525400000002', '--after-job', 'aabbccdd' ], workload => 'hw') ],
    [ 'hw', 'autostart-retry', '525400000002', '--after-job', 'aabbccdd' ], 'kind: command');
is(HPS::Jobs::lane_of('workload-autostart-retry'), 'work', 'kind: work lane');

done_testing;
