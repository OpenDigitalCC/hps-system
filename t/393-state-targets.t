#!/usr/bin/env perl
# The hosts the boot server sends its state to (docs/STATE.md, "Which hosts receive the copy"): a
# registry host whose TYPE (a comma list of role words) holds BSL and that is paired, sorted by host
# name; and the role word BSL itself in hps-onboard (HPS::Onboard).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::State;

local $ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');

sub host {
    my ($mac, %k) = @_;
    $reg->host_set($mac, $_, $k{$_}) for sort keys %k;
}

is_deeply([ HPS::State::targets($reg) ], [], 'no host at all: no target');

host('525400000001', TYPE => 'SCH', HOSTNAME => 'sch-001', ctrl_exec_paired_at => 1800000000);
is_deeply([ HPS::State::targets($reg) ], [], 'a paired host without the role is not a target');

host('525400000002', TYPE => 'BSL', HOSTNAME => 'bsl-b', ctrl_exec_paired_at => 1800000000);
host('525400000003', TYPE => 'BSL', HOSTNAME => 'bsl-a', ctrl_exec_paired_at => 1800000000);
host('525400000004', TYPE => 'BSL', HOSTNAME => 'bsl-unpaired');
host('525400000005', TYPE => 'SCH,BSL', HOSTNAME => 'bsl-mixed', ctrl_exec_paired_at => 1800000000);
host('525400000006', TYPE => 'BSLX', HOSTNAME => 'near-miss-1', ctrl_exec_paired_at => 1800000000);
host('525400000007', TYPE => 'XBSL,TCH', HOSTNAME => 'near-miss-2', ctrl_exec_paired_at => 1800000000);
host('525400000008', TYPE => 'bsl', HOSTNAME => 'lower-case', ctrl_exec_paired_at => 1800000000);
host('525400000009', TYPE => 'BSL', ctrl_exec_paired_at => 1800000000);
host('52540000000a', STATE => 'HELD', ctrl_exec_paired_at => 1800000000);

my @t = HPS::State::targets($reg);
is_deeply([ map { $_->{name} } @t ], [ qw(525400000009 bsl-a bsl-b bsl-mixed) ],
    'BSL and paired, sorted by host name; a host with no name is listed by its MAC');
is_deeply([ map { $_->{mac} } @t ], [ qw(525400000009 525400000003 525400000002 525400000005) ], 'each carries its MAC');
is_deeply([ map { $_->{name} } HPS::State::targets($reg, exclude => ['525400000003']) ], [ qw(525400000009 bsl-b bsl-mixed) ],
    'exclude leaves a host out');

# the host named by ips_active_host is not a target (ADR 0013): the boot server never sends to the host it runs on
$reg->cluster_set('lab', 'ips_active_host', 'bsl-b');
is_deeply([ map { $_->{name} } HPS::State::targets($reg) ], [ qw(525400000009 bsl-a bsl-mixed) ], 'the host named by ips_active_host is left out');
$reg->cluster_set('lab', 'ips_active_host', '525400000009');
is_deeply([ map { $_->{name} } HPS::State::targets($reg) ], [ qw(bsl-a bsl-b bsl-mixed) ], '... also when it is named by its MAC');
$reg->cluster_set('lab', 'ips_active_host', 'nobody');
is(scalar(HPS::State::targets($reg)), 4, '... a name that is no target leaves the list as it was');
$reg->cluster_unset('lab', 'ips_active_host');
is(scalar(HPS::State::targets($reg)), 4, '... and no key leaves it as it was');

$reg->host_unset('525400000003', 'ctrl_exec_paired_at');
is_deeply([ map { $_->{name} } HPS::State::targets($reg) ], [ qw(525400000009 bsl-b bsl-mixed) ], 'a host that lost its pairing is not a target');
$reg->host_set('525400000003', 'ctrl_exec_paired_at', 1800000000);

# the host key ips_state_target: off leaves a host out (same whitespace-tolerant reading as ips_float); anything else is a target
is_deeply([ HPS::State::off_hosts($reg) ], [], 'no host is off to start with');
$reg->host_set('525400000003', 'ips_state_target', ' off ');
is_deeply([ map { $_->{name} } HPS::State::targets($reg) ], [ qw(525400000009 bsl-b bsl-mixed) ], 'a host whose ips_state_target is off is not a target');
is_deeply([ map { $_->{name} } HPS::State::off_hosts($reg) ], ['bsl-a'], '... and off_hosts names it');
$reg->host_set('525400000003', 'ips_state_target', 'on');
is(scalar(HPS::State::targets($reg)), 4, 'ips_state_target on is a target');
$reg->host_set('525400000003', 'ips_state_target', 'maybe');
is(scalar(HPS::State::targets($reg)), 4, '... so is any other value');
is_deeply([ HPS::State::off_hosts($reg) ], [], '... and none is listed as off');
$reg->host_unset('525400000003', 'ips_state_target');
is(scalar(HPS::State::targets($reg)), 4, '... and no key');

# --- the role word in hps-onboard --------------------------------------------------------
my $held = '525400000020';
$reg->os_set('x86_64:debian:13', 'kernel', 'vmlinuz');
$reg->host_set($held, 'STATE', 'HELD');
$reg->host_set($held, 'audit', { disks => [ { id => 'ata-FAKE_1', size => 1000 } ], nics => [ { name => 'eth0' } ] });
my $ob = HPS::Onboard->new(registry => $reg);
my %good = (type => 'BSL', profile => 'BOOTSTRAP', os => 'x86_64:debian:13', pin => 'debian-13-pin', storage_note => 'boot disk');
my $e = do { eval { $ob->assign($held, { %good, type => 'XYZ' }); 1 } ? undef : $@ };
like(ref $e ? $e->message : '', qr/comma list of SCH, TCH, DRH, CNH, BLD, BSL/, 'the type message names BSL');
my $r = eval { $ob->assign($held, {%good}) };
ok($r, 'hps-onboard assign accepts the type BSL') or diag ref $@ ? $@->message : $@;
is($reg->host_get($held, 'TYPE'), 'BSL', 'the host record holds TYPE BSL');
is(eval { $ob->assign('525400000021', {%good}) } ? 1 : 0, 0, 'an unknown host is still refused');

done_testing;
