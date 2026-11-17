#!/usr/bin/env perl
# hps-workload report <name> [--vm <vm>] [--no-probe] [--since N] [--json] (HPS::Workload::Report, schema 2):
# a VM's storage from the IPS records alone (every node off), the live facts beside them when a node
# answers (also the guest's live state and whether each leg is in the array), what prevents a start NOW
# (a failure since fixed is superseded, not current), the last errors within a window without duplicates,
# the commands to assemble the mirror by hand in two groups, the JSON shape, speed (the nodes asked at once
# under one deadline, the storage section before any log is read, a large log read in a bounded time), and
# that it writes nothing and prints no secret. The lines in the fixtures are the real ones of the lab
# capture of 17 November 2026 (st6-probe), with the names changed.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Find ();
use Digest::SHA ();
use Time::HiRes ();
use Time::Local qw(timegm);
use IO::Compress::Gzip qw($GzipError);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Log;
use HPS::Workload::Report;

my %MAC = (sch2 => '525400000012', sch3 => '525400000013', tch1 => '525400000021');
my $IQN_A = 'iqn.2026-11.hps.lab:sch-002:t1-app-a';
my $IQN_B = 'iqn.2026-11.hps.lab:sch-003:t1-app-b';
my $NOW = timegm(0, 0, 16, 17, 10, 2026);    # 2026-11-17T16:00:00Z

{
    package FakeNodes;
    # up: {mac => 1}; slow: {mac => seconds ping takes}; out: {script => text}; calls are appended to a file
    # (the probes run in child processes)
    sub new { my ($c, %o) = @_; return bless { up => $o{up} || {}, slow => $o{slow} || {}, out => $o{out} || {}, file => $o{file} }, $c }
    sub ping { my ($s, $m) = @_; sleep $s->{slow}{$m} if $s->{slow}{$m}; return $s->{up}{$m} ? 1 : 0 }
    sub call {
        my ($s, %c) = @_;
        if ($s->{file}) { open(my $h, '>>', $s->{file}) or die; print {$h} "$c{mac} $c{script} @{ $c{args} }\n"; close $h }
        my $o = $s->{out}{ $c{script} };
        $o = $o->($c{args}) if ref $o eq 'CODE';
        return { rc => 0, stdout => $o // '', stderr => '' };
    }
    sub calls { my ($s) = @_; return () unless $s->{file} && -e $s->{file}; open(my $h, '<', $s->{file}) or die; my @l = <$h>; return @l }
}

sub spit { my ($p, $t) = @_; open(my $h, '>', $p) or die "$p: $!"; print {$h} $t; close $h }

# The fixture. opts: clean (nothing has failed: no events, issues or jobs), healed (a failure since fixed).
sub fixture {
    my (%o) = @_;
    my $f = StorageFixture::setup();
    my $reg = $f->{reg};
    my %host = (sch2 => ['sch-002', '10.0.0.12', $IQN_A, 'lab/enc/vm/t1-app-a'], sch3 => ['sch-003', '10.0.0.13', $IQN_B, 'lab/enc/vm/t1-app-b']);
    for my $k (sort keys %host) {
        my ($n, $ip, $iqn, $zvol) = @{ $host{$k} };
        $reg->host_set($MAC{$k}, 'HOSTNAME', $n);
        $reg->host_set($MAC{$k}, 'IP', $ip);
        $reg->host_set($MAC{$k}, 'storage_pool', 'lab');
        $reg->host_set($MAC{$k}, 'storage_exports', [ { zvol => $zvol, iqn => $iqn, initiator => 'iqn.2026-11.hps.lab:tch-001', portal => $ip } ]);
    }
    $reg->host_set($MAC{tch1}, 'HOSTNAME', 'tch-001');
    $reg->host_set($MAC{tch1}, 'IP', '10.0.0.21');
    StorageFixture::write_def($f, { name => 't1', project => 'lab', vms => [ { name => 't1-app', memory_mib => 2048, vcpus => 2, image => 'x',
        compute_host => 'tch-001', nets => ['mgmt'], disks => [ { name => 'root', size => '20G', legs => [
            { host => 'sch-002', iqn => $IQN_A }, { host => 'sch-003', iqn => $IQN_B } ] } ] } ] });
    $reg->cluster_set('lab', 'workload_t1', { state => 'created', class => 3, created_at => '2026-11-17 09:00:00 UTC', by => 'tester',
        vms => { 't1-app' => { host => 'tch-001', state => 'stopped', last_owner => 'tch-001', disks => { root => {
            md => '/dev/md/t1-app-root',
            legs => [ "iscsi:10.0.0.12:$IQN_A", "iscsi:10.0.0.13:$IQN_B" ],
            remote => [
                { host => 'sch-002', iqn => $IQN_A, dataset => 'lab/enc/vm/t1-app-a', portal => '10.0.0.12', pool => 'lab', mirror => 't1-app-root', size => '20G', chap_password => 'hunter2' },
                { host => 'sch-003', iqn => $IQN_B, dataset => 'lab/enc/vm/t1-app-b', portal => '10.0.0.13', pool => 'lab', mirror => 't1-app-root', size => '20G' } ] } } } } });
    return $f if $o{clean};
    my $log = "$f->{base}/log";
    make_path("$log/10.0.0.21", "$log/ips/hps", "$f->{base}/clusters/lab/issues", "$f->{base}/clusters/lab/jobs/failed");
    my $trail_msg = 'failed: vm-reassemble t1-app exit 3: REFUSED legs leg(s) not present or not logged in: iscsi:10.0.0.12:' . $IQN_A . ' (mirror t1-app-root); t1-app is untouched';
    if ($o{healed}) {
        # real shapes (state 1 of the lab capture): a mirror-rejoin refused UNREADABLE at 15:40, then it worked and the issue resolved;
        # a refused start at 14:00 and a later start that succeeded
        spit("$log/events.log",
            "2026-11-17T14:00:00Z tch-001 HPS-ALERT pri=warning kind=workload subject=t1 state=failed start t1: step 2/4 mirror-assemble exited 3: DIVERGED t1-app-root legA events=60 time=x legB events=58 time=y\n"
          . "2026-11-17T14:30:00Z ips HPS-EVENT pri=notice kind=workload subject=t1 state=done start t1 ok\n");
        spit("$f->{base}/clusters/lab/issues/20261117-013.json", JSON::PP->new->canonical->encode({ id => '20261117-013', kind => 'mirror-leg', state => 'resolved', severity => 'warning',
            summary => 'mirror-leg component=/dev/sdb event=Fail host=tch-001 mirror=t1-app-root', opened_at => '2026-11-17T15:39:13Z', last_seen_at => '2026-11-17T15:43:00Z',
            resolved_at => '2026-11-17T15:43:00Z', resolution => { by => 'healer', action => 'mirror-rejoin', result => 'clean' },
            fields => { mirror => 't1-app-root', host => 'tch-001' }, heal => { attempts => 3, last_at => '2026-11-17T15:41:59Z', last_result => 'healing' },
            trail => [ { at => '2026-11-17T15:40:49Z', event => 'heal', detail => 'attempt 2: degraded; mirror-rejoin t1-app-root --leg iscsi:10.0.0.13:' . $IQN_B . ' exit 3: [mirror-rejoin] refused: UNREADABLE t1-app-root: no md superblock on iscsi:10.0.0.13:' . $IQN_B },
                       { at => '2026-11-17T15:41:59Z', event => 'heal', detail => 'attempt 3: degraded; mirror-rejoin t1-app-root --leg iscsi:10.0.0.13:' . $IQN_B . ' exit 0: [mirror-rejoin] resync started' } ] }) . "\n");
        spit("$log/10.0.0.21/2026-11-17.log",
            "Nov 17 15:39:12 10.0.0.21 [tch-001.lab.hps] mdadm[5944]:  [hps-md-event] HPS-ISSUE open kind=mirror-leg host=tch-001 mirror=t1-app-root component=/dev/sdb event=Fail leg=$IQN_B\@10.0.0.13:3260\n"
          . "Nov 17 15:39:12 10.0.0.21 [tch-001.lab.hps] hps-md-event:  HPS-ISSUE open kind=mirror-leg host=tch-001 mirror=t1-app-root component=/dev/sdb event=Fail leg=$IQN_B\@10.0.0.13:3260\n"
          . "Nov 16 08:00:00 10.0.0.21 [tch-001.lab.hps] kernel:  md: t1-app-root leg failed a day too early\n");
        return $f;
    }
    # state 3 of the lab capture: the guest paused on a broken mirror, a resume refused, the healer refused by vm-reassemble
    spit("$log/events.log",
        "2026-11-17T10:00:00Z tch-001 HPS-ALERT pri=warning kind=workload subject=t1 state=failed start t1: step 2/4 mirror-assemble exited 3: DIVERGED t1-app-root legA events=60 time=x legB events=58 time=y\n"
      . "2026-11-17T11:00:00Z ips HPS-EVENT pri=notice kind=workload subject=t1 state=refused start t1 refused: leg sch-003 password=hunter2\n"
      . "2026-11-17T12:00:00Z ips HPS-ALERT pri=warning kind=workload subject=t1/t1-app state=paused hps-guest-paused: guest t1-app on tch-001 is paused (ioerror); issue 20261117-001 is open\n"
      . "2026-11-17T12:10:00Z ips HPS-EVENT pri=notice kind=workload subject=t1 state=refused resume-paused t1 refused: resume-paused: step 2/2 vm-resume exited 3: [vm-resume] refused: broken-mirror: mirror t1-app-root is broken (the kernel fails its writes after it lost every leg): vm-reassemble t1-app stops the guest, assembles the mirror again and starts it\n");
    spit("$f->{base}/clusters/lab/issues/20261117-001.json", JSON::PP->new->canonical->encode({ id => '20261117-001', kind => 'guest-paused', state => 'needs-human', severity => 'urgent',
        summary => 'guest-paused guest=t1-app host=tch-001', opened_at => '2026-11-17T12:00:00Z', last_seen_at => '2026-11-17T12:30:00Z',
        fields => { guest => 't1-app', host => 'tch-001', workload => 't1' },
        heal => { attempts => 2, last_at => '2026-11-17T12:20:00Z', last_result => $trail_msg, cause => 'away' },
        trail => [ { at => '2026-11-17T12:20:00Z', event => 'heal', detail => 'attempt 2: ' . $trail_msg } ] }) . "\n");
    spit("$f->{base}/clusters/lab/jobs/failed/aaaaaaaa.result.json", JSON::PP->new->canonical->encode({ id => 'aaaaaaaa', kind => 'workload-start', exit => 3, args => ['t1'], finished_at => '2026-11-17T09:30:00Z', stdout => '', stderr => "hps-workload: start: step 1/3 mirror-assemble exited 3: REFUSED x\n" }) . "\n");
    spit("$f->{base}/clusters/lab/jobs/failed/bbbbbbbb.result.json", JSON::PP->new->canonical->encode({ id => 'bbbbbbbb', kind => 'workload-start', exit => 1, args => ['other'], finished_at => '2026-11-17T09:31:00Z', stdout => '', stderr => "unrelated\n" }) . "\n");
    utime($NOW - 3600, $NOW - 3600, glob("$f->{base}/clusters/lab/jobs/failed/*.json"));
    return $f;
}

sub reporter {
    my ($f, $nodes, %o) = @_;
    return HPS::Workload::Report->new(registry => $f->{reg}, runner => $nodes, now => $NOW, jobs_dir => "$f->{base}/clusters/lab/jobs",
        log => HPS::Log->new(log_dir => "$f->{base}/log", registry => $f->{reg}, domain => undef, now => $NOW), %o);
}

# every file under the tree: path => digest + mtime + size, and directories
sub snapshot {
    my ($base) = @_;
    my %s;
    File::Find::find({ no_chdir => 1, wanted => sub {
        my @st = lstat $File::Find::name;
        my $d = -f $File::Find::name ? Digest::SHA::sha256_hex(do { open(my $h, '<', $File::Find::name) or die; local $/; <$h> }) : 'dir';
        $s{ $File::Find::name } = "$d $st[9] $st[7]";
    } }, $base);
    return \%s;
}

my $ALL_UP = { map { $_ => 1 } values %MAC };
my $MS_OK = "ARRAY t1-app-root array_state=clean\nLEGSTATE iscsi:10.0.0.12:$IQN_A session=logged-in device=running member=in-sync\n"
    . "LEGSTATE iscsi:10.0.0.13:$IQN_B session=logged-in device=running member=in-sync\nMIRROR t1-app-root clean\n";
my $healthy = sub {
    my (%o) = @_;
    return FakeNodes->new(up => $ALL_UP, %o, out => {
        'storage-zvol-list' => "lab/enc/vm/t1-app-a 21474836480 1 1\nlab/enc/vm/t1-app-b 21474836480 1 1\n",
        'iscsi-status' => "o- iqn.2026-11.hps.lab:sch-002:t1-app-a\no- iqn.2026-11.hps.lab:sch-003:t1-app-b\n",
        'vm-status' => "VM t1-app running\n",
        'mirror-status' => $MS_OK, %{ $o{out} || {} } });
};

#--- (a) healthy, every node answers
{
    my $f = fixture(clean => 1);
    my $nodes = $healthy->();
    my $before = snapshot($f->{base});
    my $r = reporter($f, $nodes)->report('t1');
    is_deeply($before, snapshot($f->{base}), 'the config tree is byte-identical (content, mtime, size, files) after a report with probing');
    my ($v) = @{ $r->{vms} };
    my ($d) = @{ $v->{storage} };
    is($v->{compute_host}{name}, 'tch-001', 'compute host');
    is($v->{compute_host}{address}, '10.0.0.21', '... and its address');
    is($d->{mirror}, 't1-app-root', 'mirror name');
    is($d->{size}, '20G', 'size');
    my ($l0, $l1) = @{ $d->{legs} };
    is($l0->{host}, 'sch-002', 'leg 0 storage host');
    is($l0->{address}, '10.0.0.12', '... its address');
    is($l0->{pool}, 'lab', '... pool');
    is($l0->{zvol}, 'lab/enc/vm/t1-app-a', '... zvol path');
    is($l0->{target}, $IQN_A, '... iSCSI target');
    is($l1->{target}, $IQN_B, 'leg 1 target');
    is($l0->{live}{zvol_exists}, 'yes', 'live: zvol exists');
    is($l0->{live}{target_exported}, 'yes', 'live: target exported');
    is($l0->{live}{session}, 'logged-in', 'live: session');
    is($l0->{live}{device_state}, 'running', 'live: device state');
    is($l0->{live}{array_member}, 'in-sync', 'live: the leg is an active member of the array');
    is($d->{live_mirror}{array_state}, 'clean', 'live: array_state');
    is($d->{live_mirror}{mirror_state}, 'clean', 'live: mirror state');
    is($v->{live_guest}{state}, 'running', 'live guest state');
    is($v->{live_guest}{reason}, 'not applicable', '... no reason when running');
    is($v->{why_it_will_not_start}{status}, 'guest-running', 'a running guest: nothing prevents a start');
    like($v->{why_it_will_not_start}{line}, qr/\Anothing currently prevents a start: the guest is running/, '... said so');
    is($v->{why_it_will_not_start}{last_failure}{verb}, 'not recorded', '... and no earlier failure');
    is(scalar @{ $v->{open_issues} }, 0, 'no open issue');
    my @c = @{ $v->{reconstruct} };
    is_deeply([ map { $_->{where} } @c ], [ qw(operator operator operator ips-shell ips-shell) ], 'reconstruct: the operator commands first, then the shell ones');
    ok((grep { $_->{where} eq 'operator' && $_->{command} eq 'hps-storage sch-002 up' } @c), 'operator: hps-storage <host> up');
    ok((grep { $_->{where} eq 'operator' && $_->{command} eq 'hps-workload start t1 --vm t1-app' } @c), 'operator: hps-workload start');
    my ($asm) = grep { $_->{command} =~ /mirror-assemble/ } @c;
    is($asm->{where}, 'ips-shell', 'mirror-assemble is a shell-on-the-IPS command');
    like($asm->{command}, qr{\Ascripts/hps-run\.sh tch-001 mirror-assemble t1-app-root --leg iscsi:10\.0\.0\.12:\Q$IQN_A\E --leg iscsi:10\.0\.0\.13:\Q$IQN_B\E\z}, '... with this VM\'s legs, on its compute host');
    ok(!(grep { $_->{where} eq 'operator' && $_->{command} =~ /hps-run/ } @c), 'no hps-run.sh in the operator group');
    my $text = HPS::Workload::Report::render($r);
    like($text, qr/STORAGE.*WHY IT WILL NOT START.*LAST ERRORS.*TO RECONSTRUCT BY HAND.*as an operator.*in a shell on the IPS/s, 'text sections in the asked order, two groups');
    like($text, qr/live running, last owner/, 'text: the live guest state beside the recorded one');
    like($text, qr/in the array: in-sync/, 'text: the leg is in the array');
    unlike($text . encode_json($r), qr/hunter2|chap_password/, 'no secret from the record');
    diag("HEALTHY\n$text") if $ENV{REPORT_SAMPLE};
}

#--- (b) refused by vm-reassemble, every node off
{
    my $f = fixture();
    my $cf = "$f->{base}/calls";
    my $nodes = FakeNodes->new(up => {}, file => $cf);
    my $before = snapshot($f->{base});
    my $r = reporter($f, $nodes)->report('t1');
    is_deeply($before, snapshot($f->{base}), 'every node off: the config tree is byte-identical');
    is(scalar(() = $nodes->calls), 0, 'a node that does not answer is not called');
    my ($v) = @{ $r->{vms} };
    my ($d) = @{ $v->{storage} };
    is($d->{legs}[1]{zvol}, 'lab/enc/vm/t1-app-b', 'the recorded storage is complete with every node off');
    is($d->{legs}[1]{address}, '10.0.0.13', '... with the storage host address');
    is($d->{legs}[0]{live}{zvol_exists}, 'not reachable', 'live facts: not reachable');
    is($d->{legs}[0]{live}{session}, 'not reachable', '... every one');
    is($d->{legs}[0]{live}{array_member}, 'not reachable', '... also the array membership');
    is($d->{live_mirror}{array_state}, 'not reachable', '... and the mirror');
    is($v->{live_guest}{state}, 'not reachable', '... and the live guest state');
    my $w = $v->{why_it_will_not_start};
    is($w->{status}, 'current-failure', 'a failure is on record and not fixed');
    is($w->{verb}, 'vm-reassemble', 'verb: the newest failure is the healer\'s vm-reassemble');
    is($w->{step}, 'exit 3', 'step');
    like($w->{line}, qr/\AREFUSED legs leg\(s\) not present or not logged in: iscsi:10\.0\.0\.12:\Q$IQN_A\E \(mirror t1-app-root\); t1-app is untouched/, 'the refusal line, verbatim');
    is($w->{at}, '2026-11-17T12:20:00Z', 'time');
    like($w->{source}, qr/issue 20261117-001/, 'source');
    is($w->{last_failure}{line}, $w->{line}, 'last_failure carries the same failure');
    is(scalar @{ $v->{open_issues} }, 1, 'the open issue naming the VM');
    is($v->{open_issues}[0]{id}, '20261117-001', '... its id');
    is($v->{open_issues}[0]{heal_cause}, 'away', '... and the healer\'s cause');
    my @e = @{ $v->{last_errors} };
    ok(@e >= 3, 'last errors found');
    is_deeply([ map { $_->{time} } @e ], [ sort { $b cmp $a } map { $_->{time} } @e ], 'newest first');
    ok((grep { $_->{source} =~ /jobs\/failed\/aaaaaaaa/ } @e), 'a failed job that names the workload');
    ok(!(grep { $_->{source} =~ /bbbbbbbb/ } @e), 'a failed job of another workload is not shown');
    ok((grep { $_->{source} eq 'events.log' && $_->{line} =~ /\ADIVERGED t1-app-root/ } @e), 'an events.log failure, the line that says why');
    ok((grep { $_->{source} eq 'events.log' && $_->{line} =~ /\[vm-resume\] refused: broken-mirror/ } @e), 'the real vm-resume refusal line of the capture');
    ok(!(grep { $_->{status} eq 'superseded' } @e), 'nothing is superseded');
    unlike(encode_json($r), qr/hunter2/, 'the secret in a log line is withheld');
    like($r->{log_window}{text}, qr/\Alast errors: newest 15 within 24 h\z/, 'the window is stated');
    my $text = HPS::Workload::Report::render($r);
    like($text, qr/leg 0 \(iscsi\): storage host sch-002 \(10\.0\.0\.12\), pool lab, zvol lab\/enc\/vm\/t1-app-a, target \Q$IQN_A\E/, 'text: the leg line');
    like($text, qr/zvol exists not reachable/, 'text: not reachable, not an error');
    like($text, qr/\(cause: away\)/, 'text: the cause of the escalation'); 
    like($text, qr/LAST ERRORS \(last errors: newest 15 within 24 h; newest first\)/, 'text: the window');
    diag($text) if $ENV{REPORT_SAMPLE};
}

#--- the guest is paused (state 3 of the capture): live state and reason; the pause is the current failure
{
    my $f = fixture();
    my $nodes = $healthy->(out => { 'vm-status' => "PAUSED t1-app reason=ioerror\nVM t1-app paused\n",
        'mirror-status' => "ARRAY t1-app-root array_state=broken\nLEGSTATE iscsi:10.0.0.12:$IQN_A session=logged-in device=transport-offline member=not-a-member\n"
            . "LEGSTATE iscsi:10.0.0.13:$IQN_B session=logged-in device=transport-offline member=faulty\nMIRROR t1-app-root degraded\n" });
    my $r = reporter($f, $nodes)->report('t1');
    my ($v) = @{ $r->{vms} };
    is($v->{live_guest}{state}, 'paused', 'live guest: paused');
    is($v->{live_guest}{reason}, 'ioerror', '... the reason');
    is($v->{recorded_state}, 'stopped', 'the recorded state stays beside it');
    is($v->{why_it_will_not_start}{status}, 'current-failure', 'a paused guest: the failure is current');
    is($v->{storage}[0]{legs}[0]{live}{array_member}, 'not-a-member', 'leg 0 is outside the array');
    is($v->{storage}[0]{legs}[1]{live}{array_member}, 'faulty', 'leg 1 is faulty');
    is($v->{storage}[0]{live_mirror}{array_state}, 'broken', 'array_state broken');
    like(HPS::Workload::Report::render($r), qr/live paused \(ioerror\)/, 'text: paused (ioerror)');
    # an older node image prints no LEGSTATE member= and no ARRAY
    my $old = $healthy->(out => { 'mirror-status' => "MIRROR t1-app-root clean\n", 'vm-status' => "VM t1-app running\n" });
    $r = reporter($f, $old)->report('t1');
    is($r->{vms}[0]{storage}[0]{legs}[0]{live}{array_member}, 'not reported by this node image', 'an older node: not reported, not invented');
    is($r->{vms}[0]{storage}[0]{live_mirror}{array_state}, 'not reported by this node image', '... for array_state too');
}

#--- a failure fixed since is superseded (state 1 of the capture), and a window drops what is older
{
    my $f = fixture(healed => 1);
    my $r = reporter($f, FakeNodes->new(up => {}))->report('t1');
    my ($v) = @{ $r->{vms} };
    my $w = $v->{why_it_will_not_start};
    is($w->{status}, 'superseded', 'the failure was fixed (a later start ok, the issue resolved): superseded');
    like($w->{line}, qr/\Anothing currently prevents a start on record/, 'it says nothing currently prevents a start');
    like($w->{last_failure}{line}, qr/UNREADABLE t1-app-root|DIVERGED t1-app-root/, 'the old failure is kept in last_failure');
    my @e = @{ $v->{last_errors} };
    my ($u) = grep { $_->{line} =~ /\AUNREADABLE t1-app-root/ } @e;
    is($u->{status}, 'superseded', 'the healed refusal is under LAST ERRORS, marked superseded');
    is($u->{superseded_at}, '2026-11-17T15:43:00Z', '... with the time it was fixed');
    like($u->{superseded_by}, qr/issue 20261117-013 resolved by healer/, '... and by what');
    my ($dv) = grep { $_->{line} =~ /\ADIVERGED/ } @e;
    is($dv->{status}, 'superseded', 'a refused start followed by a start that worked is superseded too');
    is($dv->{superseded_at}, '2026-11-17T14:30:00Z', '... at the time of the later success');
    is(scalar(grep { $_->{source} eq 'syslog of tch-001' } @e), 1, 'the md-event line that arrives on two paths (with and without its tag) is listed once');
    ok(!(grep { $_->{line} =~ /a day too early/ } @e), 'a line older than the window is not shown');
    my ($sys) = grep { $_->{source} eq 'syslog of tch-001' } @e;
    like($sys->{line}, qr/\A\s*\[hps-md-event\]/, 'of the two copies the one that keeps its [tag] is kept');
    like(HPS::Workload::Report::render($r), qr/\(superseded 2026-11-17T15:43:00Z: issue 20261117-013 resolved by healer\)/, 'text: marked superseded with the time');
    # a wider window finds the day-old line
    $r = reporter($f, FakeNodes->new(up => {}), since => 3 * 86400)->report('t1');
    ok((grep { $_->{line} =~ /a day too early/ } @{ $r->{vms}[0]{last_errors} }), 'a wider window (3 days) shows it');
    like($r->{log_window}{text}, qr/within 72 h/, '... and says 72 h');
}

#--- --no-probe, missing data named, one VM
{
    my $f = fixture();
    my $cf = "$f->{base}/calls";
    my $nodes = $healthy->(file => $cf);
    my $r = reporter($f, $nodes, probe => 0)->report('t1', vm => 't1-app');
    is(scalar(() = $nodes->calls), 0, '--no-probe calls no node');
    is($r->{vms}[0]{storage}[0]{legs}[0]{live}{session}, 'not probed', '... and says so');
    is($r->{vms}[0]{live_guest}{state}, 'not probed', '... also the guest');
    is($r->{probed}, JSON::PP::false, 'probed false');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t1');
    delete $rec->{vms}{'t1-app'}{disks}{root}{remote};
    $f->{reg}->cluster_unset('lab', 'workload_t1');
    $f->{reg}->cluster_set('lab', 'workload_t1', $rec);
    $f->{reg}->host_unset($MAC{sch3}, 'storage_exports');
    $f->{reg}->host_unset($MAC{sch3}, 'IP');
    $r = reporter($f, undef, probe => 0)->report('t1');
    my $l1 = $r->{vms}[0]{storage}[0]{legs}[1];
    is($l1->{zvol}, 'not recorded', 'a zvol that is not on record reads "not recorded"');
    is($l1->{pool}, 'not recorded', 'a pool that is not on record reads "not recorded"');
    like($l1->{address}, qr/10\.0\.0\.13 \(portal; host IP not recorded\)/, 'the host IP missing: the portal, labelled');
    is($r->{vms}[0]{storage}[0]{legs}[0]{zvol}, 'lab/enc/vm/t1-app-a', 'the other leg: the zvol from the storage host\'s storage_exports');
    my $err = eval { reporter($f, undef)->report('t1', vm => 'nosuch'); 1 } ? undef : $@;
    is(ref $err && $err->kind, 'notfound', 'an unknown VM: not found');
    $err = eval { reporter($f, undef)->report('nosuch'); 1 } ? undef : $@;
    is(ref $err && $err->kind, 'notfound', 'an unknown workload: not found');
}

#--- the JSON shape (pinned): schema 2
{
    my $f = fixture();
    my $r = reporter($f, FakeNodes->new(up => {}))->report('t1');
    is($r->{schema}, 2, 'schema 2');
    is_deeply([ sort keys %$r ], [ sort @HPS::Workload::Report::TOP_KEYS ], 'top-level keys');
    is_deeply([ sort keys %$r ], [ sort qw(schema workload cluster generated_at state probed log_window vms notes) ], '... are exactly these');
    is_deeply([ sort keys %{ $r->{log_window} } ], [ sort qw(since_seconds hours max_lines text) ], 'log_window keys');
    is_deeply([ sort keys %{ $r->{vms}[0] } ], [ sort @HPS::Workload::Report::VM_KEYS ], 'per-VM keys');
    is_deeply([ sort keys %{ $r->{vms}[0] } ], [ sort qw(vm compute_host recorded_state live_guest last_owner storage why_it_will_not_start open_issues last_errors reconstruct) ], '... are exactly these');
    is_deeply([ sort keys %{ $r->{vms}[0]{live_guest} } ], [ sort qw(state reason) ], 'live_guest keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{why_it_will_not_start} } ], [ sort qw(status at source verb step line last_failure note) ], 'why keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{why_it_will_not_start}{last_failure} } ], [ sort qw(at source verb step line) ], 'last_failure keys');
    ok((grep { $r->{vms}[0]{why_it_will_not_start}{status} eq $_ } @HPS::Workload::Report::WHY_STATUS), 'status is one of the documented values');
    is_deeply([ @HPS::Workload::Report::WHY_STATUS ], [ qw(none-on-record current-failure superseded guest-running) ], 'the documented status values');
    is_deeply([ sort keys %{ $r->{vms}[0]{storage}[0] } ], [ sort qw(disk mirror mirror_name size mirrored device legs live_mirror) ], 'disk keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{storage}[0]{legs}[0] } ],
        [ sort qw(index kind spec recorded_from host address pool zvol target portal host_known size size_note live) ], 'leg keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{storage}[0]{legs}[0]{live} } ], [ sort qw(host_reachable zvol_exists target_exported session device_state array_member) ], 'live keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{last_errors}[0] } ], [ sort qw(time source line status superseded_at superseded_by) ], 'last_errors keys');
    is_deeply([ sort keys %{ $r->{vms}[0]{reconstruct}[0] } ], [ sort qw(where command comment) ], 'reconstruct entries are {where, command, comment}');
    ok(!(grep { !ref $_ } @{ $r->{vms}[0]{reconstruct} }), '... objects, not strings');
    ok(!(grep { $_->{where} !~ /\A(?:operator|ips-shell)\z/ } @{ $r->{vms}[0]{reconstruct} }), 'where is operator or ips-shell');
    diag("JSON\n" . JSON::PP->new->canonical->pretty->encode($r)) if $ENV{REPORT_SAMPLE};
    is(encode_json($r) =~ /null/ ? 1 : 0, 0, 'no null: a missing fact is a word, not an absent or empty value');
}

#--- speed: the nodes at once under one deadline, the storage before any log, a large log in a bounded time
{
    my $f = fixture();
    # one node that never answers in time: the deadline, once; the others answer
    my $nodes = $healthy->(slow => { $MAC{sch3} => 30 });
    my $t0 = Time::HiRes::time();
    my $r = reporter($f, $nodes, probe_timeout => 2)->report('t1');
    my $el = Time::HiRes::time() - $t0;
    cmp_ok($el, '<', 20, "a node that does not answer costs the deadline once (took ${el} s)");
    is($r->{vms}[0]{storage}[0]{legs}[0]{live}{zvol_exists}, 'yes', 'the nodes that answer are shown');
    is($r->{vms}[0]{storage}[0]{legs}[1]{live}{zvol_exists}, 'not reachable', 'the one that did not answer in time is not reachable');
    ok((grep { /node sch-003: no answer within 2 s/ } @{ $r->{notes} }), 'and the report says which and for how long');

    # the storage section is handed over before any log is read
    my @order;
    {
        no warnings 'redefine';
        my $orig = \&HPS::Workload::Report::_read_logs;
        local *HPS::Workload::Report::_read_logs = sub { push @order, 'logs'; return $orig->(@_) };
        reporter($f, $healthy->())->report('t1', on_storage => sub { push @order, 'storage' });
    }
    is_deeply(\@order, [ qw(storage logs) ], 'the storage section is ready before the first log is read');

    # a large log: a 40 MB ips/hps day file of other lines with a few of ours, and a 20 MB compressed day file of yesterday
    my $big = fixture(healed => 1);
    my $dir = "$big->{base}/log/ips/hps";
    open(my $o, '>', "$dir/2026-11-17.log") or die;
    my $filler = 'Nov 17 12:00:00 127.0.0.1 [ips] hps:  hps-storage: call storage-zvol-create lab/enc/vm/other-vm-a 4G' . "\n";
    print {$o} $filler x 400_000;
    print {$o} "Nov 17 15:50:25 127.0.0.1 [ips] hps:  HPS-ALERT pri=warning kind=issue subject=guest-paused:tch-001:t1-app state=open hps-issue: opened 20261117-017 guest-paused:tch-001:t1-app\n";
    print {$o} $filler x 10;
    close $o;
    my $gz = IO::Compress::Gzip->new("$dir/2026-11-16.log.gz") or die $GzipError;
    $gz->print($filler x 300_000);
    $gz->print("Nov 16 23:59:00 127.0.0.1 [ips] hps:  hps-issue: heal 20261117-009 failed: t1-app something\n");
    $gz->close;
    make_path("$big->{base}/log/10.0.0.21");
    $t0 = Time::HiRes::time();
    my $r2 = reporter($big, FakeNodes->new(up => {}))->report('t1');
    $el = Time::HiRes::time() - $t0;
    cmp_ok($el, '<', 30, "a report over a 40 MB log and a compressed day file is bounded (took ${el} s)");
    ok((grep { $_->{source} eq 'IPS log (ips/hps)' && $_->{line} =~ /opened 20261117-017/ } @{ $r2->{vms}[0]{last_errors} }), 'the line of ours in the big file is found');
    diag(sprintf('large log report: %.2f s', $el)) if $ENV{REPORT_SAMPLE};
}

#--- a short name matches as a whole token only (item 7 of the lab review): workload t0, VM t0-app
{
    my $f = fixture(clean => 1);
    StorageFixture::write_def($f, { name => 't0', project => 'lab', vms => [ { name => 't0-app', memory_mib => 2048, vcpus => 2, image => 'x',
        compute_host => 'tch-001', nets => ['mgmt'], disks => [ { name => 'root', size => '20G', legs => [ { host => 'tch-001', pool => 'lab' } ] } ] } ] });
    make_path("$f->{base}/log/ips/hps");
    my $ctl = '#010 ' x 120;
    spit("$f->{base}/log/ips/hps/2026-11-17.log",
        'Nov 17 15:01:00 127.0.0.1 [ips] hps:  BdsDxe: failed to load Boot0003 "UEFI HTTPv4 (MAC:5254003CA80B)" from PciRoot(0x0)/Pci(0x1,0x0)/Pci(0x0,0x0)/MAC(5254003CA80B,0x1)/IPv4(0.0.0.0,0x0,DHCP,0.0.0.0,0.0.0.0,0.0.0.0)/Uri(): Not Found' . "\n"
      . "Nov 17 15:02:00 127.0.0.1 [ips] hps:  iPXE failed 0x0)/Pci(0x1,0x0) t0x st0-app-x st0 xt0 t0_y t0-app-x failed\n"
      . "Nov 17 15:03:00 127.0.0.1 [ips] hps:  hps-workload: start t0 failed: something real\n"
      . "Nov 17 15:04:00 127.0.0.1 [ips] hps:  guest t0-app on tch-001 failed to start.\n"
      . "Nov 17 15:05:00 127.0.0.1 [ips] hps:  t0-app error ${ctl}" . ('x' x 500) . " t0\n");
    my $r = reporter($f, FakeNodes->new(up => {}))->report('t0');
    my @e = grep { $_->{source} eq 'IPS log (ips/hps)' } @{ $r->{vms}[0]{last_errors} };
    my %t = map { $_->{time} => $_->{line} } @e;
    is_deeply([ sort keys %t ], [ qw(2026-11-17T15:03:00Z 2026-11-17T15:04:00Z 2026-11-17T15:05:00Z) ],
        'only the lines that name t0 or t0-app as whole tokens are listed (not UEFI lines, hex strings, st0-app-x, t0x)');
    like($t{'2026-11-17T15:04:00Z'}, qr/guest t0-app on tch-001 failed to start\./, 'a name before a full stop that ends a sentence still matches');
    unlike(join("\n", values %t), qr/BdsDxe|Boot0003|st0-app-x/, 'the UEFI and unrelated lines are not there');
    my $long = $t{'2026-11-17T15:05:00Z'};
    unlike($long, qr/#010/, 'runs of #010 escapes are collapsed');
    like($long, qr/\[ctl\]/, '... to one mark');
    like($long, qr/\.\.\.\[truncated, \d+ more characters\]\z/, 'a long line is cut with an explicit truncation mark');
    cmp_ok(length $long, '<=', 400 + 40, '... at about 400 characters');
}

#--- recorded at create: the remote leg's portal, mirror, size; a failed step's own line in the event
{
    my $f = StorageFixture::setup_workload();
    my $wl = $f->{wl}->();
    $wl->run('create', 't0');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    my ($rm) = @{ $rec->{vms}{'t0-app'}{disks}{root}{remote} };
    is($rm->{iqn}, 'iqn.2026-01.lab.nas:hpslab-t0-root', 'create records the leg iqn');
    is($rm->{portal}, '192.0.2.50', '... its portal');
    is($rm->{mirror}, 't0-app-root', '... the mirror name');
    is($rm->{size}, '20G', '... the disk size');
    ok(!defined $rm->{dataset} && !defined $rm->{pool}, '... the zvol and pool stay unknown when no export names the iqn (reported as not recorded)');
    @{ $f->{log} } = ();
    $f->{ce}{rc}{'mirror-assemble'} = 3;
    $f->{ce}{err}{'mirror-assemble'} = "REFUSED legs leg(s) not present or not logged in: x\n";
    eval { $f->{wl}->()->run('start', 't0') };
    ok((grep { /HPS-ALERT.*kind=workload subject=t0 state=refused|state=refused/ || /state=failed/ } @{ $f->{log} }), 'a refused step is an event');
    ok((grep { /step \d+\/\d+ mirror-assemble exited 3: REFUSED legs leg\(s\) not present/ } @{ $f->{log} }), 'the event carries the step\'s own last stderr line');
}

#--- the CLI: usage, the read-only claim end to end, --json, --since
{
    my $tmp = tempdir(CLEANUP => 1);
    my $f = fixture();
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}        = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
    local $ENV{HPS_RUN_CMD}            = "$tmp/hps-run";
    local $ENV{HPS_LOG}                = "$f->{base}/log";
    local $ENV{HPS_RESOURCES}          = $f->{base};
    local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
    local $ENV{SHIM_DIR}               = $tmp;
    my $cli = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-workload", @_);
        my $out = qx(@cmd 2>$tmp/stderr);
        return ($? >> 8, $out, do { open(my $e, '<', "$tmp/stderr") or die; local $/; <$e> });
    };
    my ($rc, $out, $err) = $cli->('report');
    is($rc, 2, 'no name: usage');
    ($rc) = $cli->('report', 't1', 'extra');
    is($rc, 2, 'an extra argument: usage');
    ($rc, $out, $err) = $cli->('start', 't1', '--no-probe');
    is($rc, 2, '--no-probe on start: usage');
    ($rc) = $cli->('start', 't1', '--since', '1h');
    is($rc, 2, '--since on start: usage');
    ($rc) = $cli->('report', 't1', '--since', '9d');
    is($rc, 2, '--since over 7d: usage');
    ($rc) = $cli->('report', 't1', '--since', 'soon');
    is($rc, 2, '--since not a duration: usage');
    ($rc) = $cli->('report', 'nosuch');
    is($rc, 4, 'an unknown workload: 4');
    my $before = snapshot($f->{base});
    ($rc, $out, $err) = $cli->('report', 't1');
    is($rc, 0, 'report: 0') or diag $err;
    like($out, qr/STORAGE.*sch-002.*WHY IT WILL NOT START/s, 'text on stdout');
    ($rc, $out) = $cli->('report', 't1', '--json');
    is($rc, 0, 'report --json: 0');
    my $j = eval { decode_json($out) };
    is($j && $j->{workload}, 't1', 'valid JSON');
    is($j && $j->{schema}, 2, 'schema 2 on the wire');
    ($rc) = $cli->('report', 't1', '--vm', 't1-app', '--no-probe', '--since', '2d');
    is($rc, 0, '--vm, --no-probe and --since');
    is_deeply($before, snapshot($f->{base}), 'the CLI wrote nothing to the config tree');
    ok(!-d "$f->{base}/clusters/lab/jobs/new", 'no job was queued');
}

done_testing;
