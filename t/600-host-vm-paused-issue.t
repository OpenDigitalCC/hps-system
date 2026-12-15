#!/usr/bin/env perl
# HPS::HostVmWatch and its place in hps-monitor: a host VM of a layer host that libvirt paused (a HOST-VM line with vm=paused
# in the host-vm-status of the layer host) is an issue host-vm-paused, kept seen while it holds, resolved when the VM runs or
# is no longer recorded. A layer host that does not answer changes nothing. Only hosts with host VMs are asked.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Issues;
use HPS::HostVmWatch;

$ENV{HPS_ISSUES_NO_SYSLOG} = 1;

sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spew { my ($f, @l) = @_; open(my $fh, '>', $f) or die "$f: $!"; print {$fh} @l; close $fh }

my $BASE = '525400bc0301';    # layer host base-001
my $TCH  = '525400bc0302';    # cluster host tch-003, the VM tch-3 of base-001
my $OTH  = '525400bc0399';    # a MAC no host record has

sub fixture {
    my $b = tempdir(CLEANUP => 1);
    my $reg = HPS::Registry->new(config_base => $b, system_registry => "$b/system.db");
    make_path("$b/clusters/lab/cluster.db", "$b/clusters/lab/hosts");
    $reg->system_set('ACTIVE_CLUSTER', 'lab');
    $reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
    $reg->cluster_set('lab', 'monitor_ips_check_interval_seconds', '0');
    $reg->host_set($BASE, 'HOSTNAME', 'base-001');
    $reg->host_set($TCH,  'HOSTNAME', 'tch-003');
    $reg->host_set($BASE, 'host_vms', [
        { name => 'tch-3', order => 20, registry_mac => $TCH, nic_mac => '52:54:00:bc:03:02', memory_mib => 1024, vcpus => 1, bridges => ['br-prov'], disks => [] },
        { name => 'ext-1', order => 30, registry_mac => $OTH, nic_mac => '52:54:00:bc:03:99', memory_mib => 1024, vcpus => 1, bridges => ['br-prov'], disks => [] },
        { name => 'run-1', order => 40, registry_mac => $OTH, nic_mac => '52:54:00:bc:03:98', memory_mib => 1024, vcpus => 1, bridges => ['br-prov'], disks => [] },
    ]);
    my $now = 1_800_000_000;
    my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { });
    return { b => $b, reg => $reg, is => $is, now => \$now };
}

# report(\@lines): the stdout of host-vm-status
sub rep {
    my (@l) = @_;
    return join('', map { "$_\n" } @l, 'HOST-VM-STATUS vms=3 active=3 running=2');
}
my $PAUSED = 'HOST-VM name=tch-3 order=20 unit=active vm=paused disks=0/0 reason=ioerror';
my $UP     = 'HOST-VM name=tch-3 order=20 unit=active vm=running disks=0/0';

sub recon { my ($x, %ans) = @_; return HPS::HostVmWatch::reconcile($x->{reg}, $x->{is}, \%ans) }
sub open_of { my ($x) = @_; return [ grep { $_->{kind} eq 'host-vm-paused' } $x->{is}->list ] }

#--- the reply of the runner
{
    my $ok = encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => "HOST-VM-STATUS vms=0 active=0 running=0\n" } ] });
    is(HPS::HostVmWatch::report(0, $ok), "HOST-VM-STATUS vms=0 active=0 running=0\n", 'report: the stdout of the script');
    is(HPS::HostVmWatch::report(1, $ok), undef, 'report: the runner failed');
    is(HPS::HostVmWatch::report(0, encode_json({ ok => JSON::PP::true, results => [ { exit => 1, stdout => 'x' } ] })), undef, 'report: the script failed');
    is(HPS::HostVmWatch::report(0, encode_json({ ok => JSON::PP::false, error => 'no' })), undef, 'report: not ok');
    is(HPS::HostVmWatch::report(0, 'garbage'), undef, 'report: unreadable');
    is(HPS::HostVmWatch::parse("HOST-VM name=a order=1 unit=active vm=running disks=0/0\n"), undef, 'parse: no HOST-VM-STATUS line, cut short: not a report');
    is(HPS::HostVmWatch::parse(undef), undef, 'parse: nothing');
    my $p = HPS::HostVmWatch::parse(rep($PAUSED, 'HOST-VM name=run-1 order=40 unit=active vm=running disks=0/0'));
    is_deeply($p, { 'tch-3' => { vm => 'paused', reason => 'ioerror' }, 'run-1' => { vm => 'running', reason => undef } }, 'parse: state and reason');
}

#--- opened, with the reason and the node
{
    my $x = fixture();
    my $n = recon($x, $BASE => rep($PAUSED));
    is_deeply($n, { opened => 1, seen => 0, resolved => 0 }, 'paused: one issue opened');
    my ($i) = @{ open_of($x) };
    is($i->{key}, 'host-vm-paused:base-001:tch-3', 'key: layer host and VM');
    is($i->{severity}, 'warning', 'severity as guest-paused: warning');
    is($i->{state}, 'open', 'open');
    is($i->{opened_by}, 'hps-monitor', 'opened by hps-monitor');
    is_deeply($i->{fields}, { host => 'base-001', vm => 'tch-3', reason => 'ioerror', node => 'tch-003' }, 'fields: host, vm, reason, node');
    is($i->{summary},
        'host VM tch-3 on layer host base-001 is paused (ioerror), so cluster host tch-003 is down; read the reason and the QEMU log with hps-bootstrap host-vm-list base-001, '
        . 'resume it with hps-bootstrap host-vm-resume base-001 tch-3 --apply, or stop and start it', 'summary names what to do');

    # seen again while still paused: no duplicate
    $n = recon($x, $BASE => rep($PAUSED));
    is_deeply($n, { opened => 0, seen => 1, resolved => 0 }, 'paused again: seen, not opened');
    is(scalar(@{ open_of($x) }), 1, 'still one issue');
    is($x->{is}->get($i->{id})->{seen}, 2, 'seen counts 2');

    # a layer host that does not answer: untouched
    for my $case ([ 'no answer' => undef ], [ 'an empty answer' => '' ], [ 'a report cut short' => "$UP\n" ]) {
        recon($x, $BASE => $case->[1]);
        is($x->{is}->get($i->{id})->{state}, 'open', "open issue untouched: $case->[0]");
    }
    recon($x);
    is($x->{is}->get($i->{id})->{state}, 'open', 'open issue untouched: the host is not among the answers');
    is($x->{is}->get($i->{id})->{seen}, 2, 'and not counted');

    # running: resolved
    $n = recon($x, $BASE => rep($UP));
    is_deeply($n, { opened => 0, seen => 0, resolved => 1 }, 'running: resolved');
    my $r = $x->{is}->get($i->{id});
    is($r->{state}, 'resolved', 'resolved');
    is($r->{resolution}{by}, 'monitor', 'by the monitor');
    like($r->{resolution}{result}, qr/tch-3 vm=running on base-001/, 'with its evidence');
    is(scalar(@{ open_of($x) }), 0, 'no open issue');

    # paused again later: a new issue that names the old one
    recon($x, $BASE => rep($PAUSED));
    my ($j) = @{ open_of($x) };
    isnt($j->{id}, $i->{id}, 'a new issue');
    is($j->{previous}, $i->{id}, 'which names the previous one');
}

#--- reason absent
{
    my $x = fixture();
    recon($x, $BASE => rep('HOST-VM name=tch-3 order=20 unit=active vm=paused disks=0/0'));
    my ($i) = @{ open_of($x) };
    is($i->{fields}{reason}, 'unknown', 'no reason= on the line: reason unknown');
    like($i->{summary}, qr/is paused \(unknown\)/, 'and the summary says so');
}

#--- not opened for running, shut_off, not_defined
{
    my $x = fixture();
    my $n = recon($x, $BASE => rep('HOST-VM name=tch-3 order=20 unit=active vm=running disks=0/0',
        'HOST-VM name=ext-1 order=30 unit=active vm=shut_off disks=0/0', 'HOST-VM name=run-1 order=40 unit=inactive vm=not_defined disks=0/0'));
    is_deeply($n, { opened => 0, seen => 0, resolved => 0 }, 'running, shut_off, not_defined: nothing opened');
    is(scalar(@{ open_of($x) }), 0, 'no issue');

    # a paused VM that is then in any other state, reported by an answering layer host, resolves the issue
    for my $st (qw(shut_off crashed not_defined running)) {
        recon($x, $BASE => rep($PAUSED));
        is(scalar(@{ open_of($x) }), 1, "paused: open (before $st)");
        my $n2 = recon($x, $BASE => rep("HOST-VM name=tch-3 order=20 unit=inactive vm=$st disks=0/0"));
        is($n2->{resolved}, 1, "then $st: resolved");
        is(scalar(@{ open_of($x) }), 0, "no open issue after $st");
        my ($done) = reverse $x->{is}->list(all => 1);
        like($done->{resolution}{result}, qr/tch-3 vm=$st on base-001/, "the resolution names $st");
    }

    # the host does not answer, or the report is cut short: the issue stays
    recon($x, $BASE => rep($PAUSED));
    recon($x, $BASE => undef);
    recon($x, $BASE => "HOST-VM name=tch-3 order=20 unit=inactive vm=shut_off disks=0/0\n");
    is(scalar(@{ open_of($x) }), 1, 'no answer, or a report cut short: untouched');
}

#--- node: absent when the MAC maps to no registered host
{
    my $x = fixture();
    recon($x, $BASE => rep('HOST-VM name=ext-1 order=30 unit=active vm=paused disks=0/0 reason=user'));
    my ($i) = @{ open_of($x) };
    is_deeply($i->{fields}, { host => 'base-001', vm => 'ext-1', reason => 'user' }, 'no registered host for the MAC: no node field');
    unlike($i->{summary}, qr/cluster host/, 'and the summary does not name one');
}

#--- no longer recorded: resolved, with no answer needed
{
    my $x = fixture();
    recon($x, $BASE => rep($PAUSED));
    $x->{reg}->host_set($BASE, 'host_vms', [ { name => 'ext-1', order => 30, registry_mac => $OTH, nic_mac => '52:54:00:bc:03:99', memory_mib => 1024, vcpus => 1, bridges => [], disks => [] } ]);
    my $n = recon($x);
    is($n->{resolved}, 1, 'the VM is no longer recorded: resolved without asking');
    is(scalar(@{ open_of($x) }), 0, 'no open issue');
    my ($done) = $x->{is}->list(all => 1);
    like($done->{resolution}{result}, qr/no host VM record names it/, 'and says why');
}

#--- hps-monitor: who is asked, and what an answer does
{
    my $x = fixture();
    my $b = $x->{b};
    my $reg = $x->{reg};
    $reg->host_set('525400bc0303', 'HOSTNAME', 'base-002');    # a host with no host VMs
    $reg->host_set('525400bc0304', 'HOSTNAME', 'base-003');    # a layer host that is silent
    $reg->host_set('525400bc0304', 'host_vms', [ { name => 'tch-4', order => 20, registry_mac => $OTH, nic_mac => '52:54:00:bc:03:97', memory_mib => 1024, vcpus => 1, bridges => [], disks => [] } ]);
    $reg->host_set('525400bc0305', 'HOSTNAME', 'base-004');    # a layer host whose host-vm-status fails
    $reg->host_set('525400bc0305', 'host_vms', [ { name => 'tch-5', order => 20, registry_mac => $OTH, nic_mac => '52:54:00:bc:03:96', memory_mib => 1024, vcpus => 1, bridges => [], disks => [] } ]);
    make_path("$b/replies", "$b/res", "$b/hpslog");
    my $np = encode_json({ ok => JSON::PP::true, results => [ { exit => -1, error => 'script not permitted: not in scripts.conf' } ] });
    spew("$b/replies/$_.lab.hps.nagios-check", "$np\n") for qw(base-001 base-002 base-004);
    spew("$b/replies/base-004.lab.hps.host-vm-status", "FAIL\n");
    spew("$b/replies/base-001.lab.hps.host-vm-status", encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => rep($PAUSED) } ] }) . "\n");
    spew("$b/hps-run.sh", "#!/bin/sh\necho \"\$2 \$3\" >> '$b/calls'\nf='$b/replies/'\"\$2.\$3\"\n[ -f \"\$f\" ] || exit 4\n"
        . "grep -q '^FAIL' \"\$f\" && exit 1\ncat \"\$f\"\nexit 0\n");
    spew("$b/agents.sh", "#!/bin/sh\nprintf '%s\\n' base-001.lab.hps base-002.lab.hps base-003.lab.hps base-004.lab.hps\n");
    spew("$b/logger.sh", "#!/bin/sh\necho \"\$1 \$2\" >> '$b/log'\n");
    spew("$b/df.sh", "#!/bin/sh\nprintf 'Filesystem 1-blocks Used Available Capacity Mounted\\n/dev/x 1000 400 600 40%% /srv\\n'\n");
    chmod 0755, "$b/hps-run.sh", "$b/agents.sh", "$b/logger.sh", "$b/df.sh";
    local $ENV{HPS_CONFIG_BASE}    = $b;
    local $ENV{HPS_SYSTEM_REGISTRY} = "$b/system.db";
    local $ENV{HPS_MONITOR_RUN}    = "$b/hps-run.sh";
    local $ENV{HPS_MONITOR_AGENTS} = "$b/agents.sh";
    local $ENV{HPS_MONITOR_LOGGER} = "$b/logger.sh";
    local $ENV{HPS_MONITOR_DF}     = "$b/df.sh";
    local $ENV{HPS_RESOURCES}      = "$b/res";
    local $ENV{HPS_LOG}            = "$b/hpslog";
    local $ENV{HPS_ISSUES_NO_SYSLOG} = 1;
    my $run = sub { my $out = qx{$^X $Bin/../bin/hps-monitor run 2>/dev/null}; return $? >> 8 };

    is($run->(), 0, 'hps-monitor run exits 0');
    my %calls;
    $calls{$_}++ for split /\n/, slurp("$b/calls");
    is($calls{'base-001.lab.hps host-vm-status'}, 1, 'the layer host that answered is asked host-vm-status once');
    is($calls{'base-001.lab.hps nagios-check'}, 1, 'and nagios-check once');
    ok(!$calls{'base-002.lab.hps host-vm-status'}, 'a host with no host VMs is not asked');
    ok(!$calls{'base-003.lab.hps host-vm-status'}, 'a layer host that does not answer is not asked');
    is($calls{'base-004.lab.hps host-vm-status'}, 1, 'a layer host whose nagios-check was answered is asked');
    is_deeply([ map { $_->{key} } @{ open_of($x) } ], ['host-vm-paused:base-001:tch-3'], 'one issue: the paused VM of base-001; the silent and the failing host open none');
    my ($i) = @{ open_of($x) };
    is($i->{fields}{node}, 'tch-003', 'with its node');

    # the silent host and the failing host leave an open issue alone; the answering host resolves it when the VM runs
    $x->{is}->open_issue(kind => 'host-vm-paused', key_fields => [qw(host vm)], severity => 'warning', fields => { host => 'base-004', vm => 'tch-5', reason => 'ioerror' }, summary => 's', by => 'test');
    $x->{is}->open_issue(kind => 'host-vm-paused', key_fields => [qw(host vm)], severity => 'warning', fields => { host => 'base-003', vm => 'tch-4', reason => 'ioerror' }, summary => 's', by => 'test');
    is($run->(), 0, 'a second run');
    is(scalar(@{ open_of($x) }), 3, 'the issues of the silent and the failing host are still open, the paused one is seen again');
    is($x->{is}->get($i->{id})->{seen}, 2, 'the paused one counted a second sighting');
    spew("$b/replies/base-001.lab.hps.host-vm-status", encode_json({ ok => JSON::PP::true, results => [ { exit => 0, stdout => rep($UP) } ] }) . "\n");
    is($run->(), 0, 'a third run, the VM runs');
    is($x->{is}->get($i->{id})->{state}, 'resolved', 'the issue resolved');
    is(scalar(@{ open_of($x) }), 2, 'and the others are untouched');
    unlike(slurp("$b/log"), qr/host VM issues not updated/, 'no failure line in the monitor log');
}

done_testing;
