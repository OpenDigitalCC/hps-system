#!/usr/bin/env perl
# The guest-nic-off-bridge trigger (lib/hps-issue-rules.conf; docs/ISSUES.md "A guest cut off from its
# bridge"): the shipped rules against check_guest_nics's monitor line, one issue per guest, the host
# carried from the start of the line, the repair verb in the issue's summary, and the guest's own =0
# label resolving it.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Issues;
use HPS::IssueWatch;

my $rules = HPS::IssueWatch::load_rules("$Bin/../lib/hps-issue-rules.conf");

my ($open)    = grep { $_->{kind} eq 'guest-nic-off-bridge' && $_->{action} eq 'open' } @{ $rules->{rules} };
my ($resolve) = grep { $_->{kind} eq 'guest-nic-off-bridge' && $_->{action} eq 'resolve' } @{ $rules->{rules} };
ok($open && $open->{each} && $open->{from} eq 'ips', 'shipped: an open rule, each, from=ips');
ok($resolve && $resolve->{each} && $resolve->{from} eq 'ips', 'shipped: a resolve rule, each, from=ips');

sub mon { return { host => 'ips', tag => 'hps', message => "hps-monitor: host=$_[0] check=guest_nics state=$_[1]" } }
my $warn = 'WARNING GUEST_NICS WARNING - 2 NICs off their bridge: web vnet0 br-prov, db vnet3 br-prov; repair: hps-node net-replug sch-001 | guests=3 nics=3 off=2 web_nic_off=1 app-1_nic_off=0 db_nic_off=1';
my @m = HPS::IssueWatch::match($rules, mon('sch-001.s1.hps', $warn), 1);
my @o = grep { $_->{action} eq 'open' } @m;
my @r = grep { $_->{action} eq 'resolve' } @m;
is_deeply([ map { "$_->{fields}{host} $_->{fields}{guest} $_->{fields}{fix}" } @o ],
    [ 'sch-001.s1.hps web net-replug', 'sch-001.s1.hps db net-replug' ], 'one issue per guest that is off, each carrying the repair verb');
is_deeply([ @{ $o[0] }{qw(kind severity)} ], [qw(guest-nic-off-bridge warning)], 'warning');
is_deeply($o[0]{key_fields}, [qw(host guest)], 'keyed by host and guest');
is_deeply([ map { $_->{fields}{guest} } @r ], ['app-1'], 'the guest that is on its bridge resolves its own issue');

@m = HPS::IssueWatch::match($rules, mon('sch-001.s1.hps', 'OK GUEST_NICS OK - 2 NICs of 2 running guests are on their bridges | guests=2 nics=2 off=0 web_nic_off=0 db_nic_off=0'), 1);
is_deeply([ map { "$_->{action} $_->{fields}{guest}" } @m ], [ 'resolve web', 'resolve db' ], 'an OK line resolves the guest it names, opens nothing');

@m = HPS::IssueWatch::match($rules, mon('sch-001.s1.hps', 'OK GUEST_NICS OK - no running guest has a bridge NIC | guests=0 nics=0 off=0'), 1);
is(scalar @m, 0, 'no guest: nothing');
@m = HPS::IssueWatch::match($rules, mon('sch-001.s1.hps', $warn), 0);
is(scalar(grep { $_->{kind} eq 'guest-nic-off-bridge' } @m), 0, 'the same line from a node\'s own file: nothing');
@m = HPS::IssueWatch::match($rules, mon('sch-001.s1.hps', 'WARNING VMS WARNING - 1 paused: web (ioerror) | vms=1 paused=1 web_paused_ioerror=1'), 1);
is(scalar(grep { $_->{kind} eq 'guest-nic-off-bridge' } @m), 0, 'the vms check opens none of these');

#--- the watcher: the issue, its text, and its resolution ------------------------------------------
my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->host_set('525400000012', 'HOSTNAME', 'sch-001');
$reg->host_set('525400000012', 'IP', '10.9.0.12');
my $now = 1_794_470_400;
my @log;
my $is = HPS::Issues->new(registry => $reg, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
my $w = HPS::IssueWatch->new(issues => $is, rules => $rules, log_dir => "$base/log", now => sub { $now });
sub ips_line { my $m = shift; return "Nov 12 08:00:00 127.0.0.1 [ips] hps: hps-monitor: host=sch-001.lab.hps check=guest_nics state=$m" }

$w->line(ips_line('WARNING GUEST_NICS WARNING - 1 NIC off its bridge: web vnet0 br-prov; repair: hps-node net-replug sch-001 | guests=2 nics=2 off=1 web_nic_off=1 db_nic_off=0'), 2026, 11, 1);
my @open = $is->list;
is_deeply([ map { $_->{key} } @open ], ['guest-nic-off-bridge:sch-001:web'], 'one issue, for the host and the guest');
like($open[0]{summary}, qr/fix=net-replug/, 'its summary names the verb that repairs it');
like($open[0]{summary}, qr/guest=web/, 'and the guest');
like($open[0]{summary}, qr/host=sch-001/, 'and the host');
like(join(" ", map { $_->{detail} // "" } @{ $open[0]{trail} || [] }), qr/hps-node net-replug sch-001/, 'its detail carries the monitor line, which gives the whole command');

$w->line(ips_line('WARNING GUEST_NICS WARNING - 1 NIC off its bridge: web vnet0 br-prov; repair: hps-node net-replug sch-001 | guests=2 nics=2 off=1 web_nic_off=1 db_nic_off=0'), 2026, 11, 1);
is(scalar $is->list, 1, 'the next tick adds to it');
$w->line(ips_line('UNREACHABLE x'), 2026, 11, 1);
is(scalar $is->list, 1, 'an unreachable host resolves nothing');
$w->line(ips_line('OK GUEST_NICS OK - 2 NICs of 2 running guests are on their bridges | guests=2 nics=2 off=0 web_nic_off=0 db_nic_off=0'), 2026, 11, 1);
is(scalar $is->list, 0, 'the line that shows the guest on its bridge resolves the issue');

done_testing;
