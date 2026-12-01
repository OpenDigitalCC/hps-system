#!/usr/bin/env perl
# hps-onboard accept-move: releases a host's way-back records (boot_mode_previous and
# system_pin_previous) once the host has booted and paired since the switch. Each refusal
# writes nothing; a dry run writes nothing; the real run removes both records, logs one
# event line and deletes no pin; boot-mode --pinned then says there is no record.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Time::Local ();
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::Event;

$ENV{HPS_ONBOARD_NETCONF_CMD} = '';
$ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;
my $base = tempdir(CLEANUP => 1);
my $res  = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts", "$res/nixos/pin-now", "$res/nixos/pin-old", "$res/nixos/pin-keep");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');

sub slurp { open(my $fh, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; my $e = $@; return ref $e ? $e : undef }
sub snapshot {
    my ($m) = @_;
    my $dir = "$base/clusters/lab/hosts/$m.db";
    opendir(my $dh, $dir) or die; my @f = sort grep { /\.json\z/ && $_ ne 'UPDATED.json' } readdir $dh; closedir $dh;
    return { map { $_ => slurp("$dir/$_") } @f };
}

my @events;
my $ob = HPS::Onboard->new(registry => $reg, resources => $res, logger => sub { push @events, [@_] });

my $switch = Time::Local::timegm(0, 0, 10, 20, 10, 2026);    # 2026-11-20 10:00:00 UTC
my $m = '525400000a01';
sub host {
    my ($mac, %o) = @_;
    $reg->host_set($mac, $_->[0], $_->[1]) for
        [ TYPE => 'TCH' ], [ STATE => 'NETWORK_BOOT' ], [ HOSTNAME => "h$o{n}" ], [ HOST_PROFILE => 'STARTER' ],
        [ PROFILE => 'STARTER' ], [ os_id => 'x86_64:nixos:26.05' ];
    $reg->host_set($mac, boot_mode_previous => { HOST_PROFILE => 'CONVERGED', PROFILE => 'CONVERGED', system_pin => 'pin-now',
        os_id => 'x86_64:nixos:26.05', at => '2026-11-20 10:00:00 UTC' }) unless $o{no_bm};
    $reg->host_set($mac, system_pin_previous => ($o{pp} // 'pin-other')) unless $o{no_pp};
    $reg->host_set($mac, repinned_at => '2026-11-10 09:00:00 UTC');
    unless ($o{unseen}) {
        $reg->host_set($mac, last_boot_at => $switch + 600);
        $reg->host_set($mac, ctrl_exec_paired_at => $switch + 660);
        $reg->host_set($mac, init_ok => 'true');
        $reg->host_set($mac, init_result => { received_at => '2026-11-20T10:12:00Z', finished_at => '2026-11-20T10:11:00Z', steps => [] });
    }
}
host($m, n => 1, pp => 'pin-old');
$reg->host_set($m, TYPE => 'TCH');

# a second host references pin-keep and pin-now by system_pin
my $other = '525400000a02';
$reg->host_set($other, STATE => 'NETWORK_BOOT');
$reg->host_set($other, system_pin => 'pin-now');

# --- dry run: states what it would release, writes nothing -------------------------------
my $before = snapshot($m);
my $r = $ob->accept_move($m, dry_run => 1, operator => 'tester');
is($r->{dry_run}, 1, 'dry run says so');
is_deeply([ map { $_->{key} } @{ $r->{released} } ], [ qw(boot_mode_previous system_pin_previous) ], 'dry run: names both records');
is($r->{released}[0]{value}{system_pin}, 'pin-now', 'dry run: the previous boot mode record with its pin');
is($r->{released}[0]{value}{at}, '2026-11-20 10:00:00 UTC', 'dry run: and its date');
is($r->{released}[1]{value}, 'pin-old', 'dry run: the previous pin');
my %left = map { $_->{pin} => $_->{left} } @{ $r->{pins} };
is_deeply($left{'pin-old'}, [], 'pin-old would have no reference left');
is_deeply($left{'pin-now'}, [ "system_pin of $other" ], 'pin-now keeps the other host as a reference');
is_deeply(snapshot($m), $before, 'dry run: nothing written');
is(scalar @events, 0, 'dry run: no event line');

# --- refusals, each writes nothing ----------------------------------------------------------
sub refused {
    my ($what, $re, $mac) = @_;
    my $b = snapshot($mac);
    my $e = err_of(sub { $ob->accept_move($mac) });
    is($e && $e->kind, 'refused', "$what: refused");
    like($e && $e->message, $re, "$what: says why");
    is_deeply(snapshot($mac), $b, "$what: nothing written");
}
my $e = err_of(sub { $ob->accept_move('52:54:00:99:99:99') });
is($e && $e->kind, 'notfound', 'unknown host: notfound');

my $bare = '525400000a03';
host($bare, n => 3, no_bm => 1, no_pp => 1);
refused('no record at all', qr/neither boot_mode_previous nor system_pin_previous/, $bare);

my $unseen = '525400000a04';
host($unseen, n => 4, unseen => 1);
refused('a host not seen since the switch', qr/not booted and paired.*boot_mode_previous\.at 2026-11-20 10:00:00 UTC.*last_boot_at is not recorded.*ctrl_exec_paired_at is not recorded.*init_ok is not recorded/, $unseen);

my $old = '525400000a05';
host($old, n => 5);
$reg->host_set($old, last_boot_at => $switch - 100);
refused('booted before the switch', qr/last_boot_at is \d+, not after the switch/, $old);
$reg->host_set($old, last_boot_at => $switch + 600);
$reg->host_set($old, ctrl_exec_paired_at => $switch + 100);
refused('paired for an earlier boot', qr/ctrl_exec_paired_at is \d+, before last_boot_at/, $old);
$reg->host_set($old, ctrl_exec_paired_at => $switch + 660);
$reg->host_set($old, init_ok => 'false');
refused('init failed', qr/init_ok is false, not true/, $old);
$reg->host_set($old, init_ok => 'true');
$reg->host_set($old, init_result => { received_at => '2026-11-20T09:00:00Z' });
refused('init result older than the switch', qr/init_result \(2026-11-20T09:00:00Z\) is not after the switch/, $old);

my $pinned = '525400000a06';
host($pinned, n => 6);
$reg->host_set($pinned, HOST_PROFILE => 'CONVERGED');
$reg->host_set($pinned, system_pin => 'pin-now');
refused('a pinned host carrying boot_mode_previous', qr/boots a pinned image.*no move to accept/, $pinned);

my $nodate = '525400000a07';
host($nodate, n => 7);
$reg->host_set($nodate, boot_mode_previous => { HOST_PROFILE => 'CONVERGED', system_pin => 'pin-now' });
refused('a record with no date', qr/no readable 'at' date/, $nodate);

# --- a pinned host with only system_pin_previous: the repin is the switch ------------------
my $repin = '525400000a08';
host($repin, n => 8, no_bm => 1);
$reg->host_set($repin, HOST_PROFILE => 'CONVERGED');
$reg->host_set($repin, system_pin => 'pin-keep');
$reg->host_set($repin, repinned_at => '2026-11-20 10:00:00 UTC');
$r = $ob->accept_move($repin, dry_run => 1);
is_deeply([ map { $_->{key} } @{ $r->{released} } ], [ 'system_pin_previous' ], 'a repinned pinned host: only the previous pin');
$reg->host_set($repin, repinned_at => '2026-11-21 10:00:00 UTC');
refused('a repin newer than the boots', qr/repinned_at 2026-11-21 10:00:00 UTC.*last_boot_at is \d+, not after the switch/, $repin);

# --- the real run -----------------------------------------------------------------------------
$r = $ob->accept_move($m, operator => 'tester');
is($r->{dry_run}, 0, 'real run');
ok(!$reg->host_exists($m, 'boot_mode_previous'), 'boot_mode_previous removed');
ok(!$reg->host_exists($m, 'system_pin_previous'), 'system_pin_previous removed');
is($reg->host_get($m, 'HOST_PROFILE'), 'STARTER', 'HOST_PROFILE untouched');
ok(-d "$res/nixos/pin-old" && -d "$res/nixos/pin-now", 'no pin deleted');
is(scalar @events, 1, 'one event line');
my $ev = HPS::Event::parse($events[0][1]);
is($ev && $ev->{kind}, 'node', 'event: kind node');
is($ev && $ev->{subject}, 'h1', 'event: the host name');
like($ev && $ev->{text}, qr/\Q$m\E by tester: .*boot_mode_previous \(.*system_pin pin-now.*at 2026-11-20 10:00:00 UTC\) and system_pin_previous pin-old; no reference left to pin pin-old \(not deleted\)/,
    'event: host, operator, what was released, the pin now free');
is($events[0][0], 'notice', 'event: notice');

$e = err_of(sub { $ob->accept_move($m) });
is($e && $e->kind, 'refused', 'a second run: refused, nothing left');

# --- the way back is gone: boot-mode --pinned says so -----------------------------------------
$e = err_of(sub { $ob->boot_mode($m, { mode => 'pinned' }) });
is($e && $e->kind, 'refused', 'boot-mode --pinned after accept-move: refused');
like($e && $e->message, qr/no previous record to return to/, 'boot-mode --pinned: says there is no record to return to');

# --- the command line --------------------------------------------------------------------------
local $ENV{HPS_CONFIG_BASE}     = $base;
local $ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";
local $ENV{HPS_RESOURCES}       = $res;
sub cli {
    my @args = @_;
    my $cmd = join ' ', map { quotemeta } $^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-onboard", @args;
    my $out = qx($cmd 2>&1 < /dev/null);
    return ($? >> 8, $out);
}
my $cl = '525400000a09';
host($cl, n => 9, pp => 'pin-old');
my $cb = snapshot($cl);
my ($rc, $out) = cli('accept-move', $cl, '--dry-run');
is($rc, 0, 'cli: --dry-run exits 0') or diag $out;
like($out, qr/^Dry run: would release the way back of host \Q$cl\E \(h9\)$/m, 'cli: dry run names the host');
like($out, qr/^  boot_mode_previous: HOST_PROFILE CONVERGED, .*system_pin pin-now, at 2026-11-20 10:00:00 UTC$/m, 'cli: the previous boot mode record with its date');
like($out, qr/^  system_pin_previous: pin-old$/m, 'cli: the previous pin');
like($out, qr/^  Seen to work since 2026-11-20 10:00:00 UTC: last_boot_at \d+; ctrl_exec_paired_at \d+; init_ok true/m, 'cli: says which fields it used');
like($out, qr/^  Pin pin-now: still referenced \(system_pin of /m, 'cli: a pin another host still names is reported as referenced');
is_deeply(snapshot($cl), $cb, 'cli: dry run wrote nothing');
($rc, $out) = cli('accept-move', $cl, '--force');
is($rc, 2, 'cli: --force is refused (2)');
($rc, $out) = cli('accept-move', $unseen);
is($rc, 3, 'cli: a host not seen since the switch exits 3');
like($out, qr/has not booted and paired successfully since the switch/, 'cli: says why');
($rc, $out) = cli('accept-move', '525400000fff');
is($rc, 4, 'cli: an unknown host exits 4');
($rc, $out) = cli('accept-move');
is($rc, 2, 'cli: no MAC exits 2');
($rc, $out) = cli('accept-move', $cl);
is($rc, 0, 'cli: the real run exits 0') or diag $out;
like($out, qr/^Released the way back of host \Q$cl\E/m, 'cli: says it released');
like($out, qr/boot-mode --pinned has no record to return to/, 'cli: says what follows');
ok(!$reg->host_exists($cl, 'boot_mode_previous') && !$reg->host_exists($cl, 'system_pin_previous'), 'cli: both records gone');
($rc, $out) = cli('boot-mode', $cl, '--pinned');
is($rc, 3, 'cli: boot-mode --pinned afterwards exits 3');
like($out, qr/no previous record to return to/, 'cli: and says there is no record');
($rc, $out) = cli('--help');
like($out, qr/hps-onboard accept-move <host> \[--dry-run\] \[--json\]/, 'cli: the usage names the verb');

done_testing;
