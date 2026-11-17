#!/usr/bin/env perl
# A successful hps-workload start (or resume) of a VM assembled its mirrors: the
# healer's escalated-while-away issues for them are retried once, an open
# mirror-leg issue of them is due at once, and a refusal is left alone
# (HPS::Workload::_mirrors_assembled -> HPS::IssueHeal::assembled). 17 Nov lab:
# the mirror stayed degraded for 17 minutes after start had assembled it on one
# leg, because nothing told the healer.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Issues;

my $f = StorageFixture::setup_workload();
$f->{wl}->()->run('create', 't0');
my $now = 1_794_600_000;
my $is = HPS::Issues->new(registry => $f->{reg}, now => sub { $now }, logger => sub { });

sub issue {
    my ($kind, $key, %fields) = @_;
    my ($r) = $is->open_issue(kind => $kind, key_fields => $key, fields => { host => 'sch-001', %fields });
    return $r->{id};
}
sub set {
    my ($id, $state, $cause) = @_;
    $is->update($id, sub { my ($x) = @_; $is->set_state($x, $state, 'test'); $x->{heal} = { attempts => 6, (defined $cause ? (cause => $cause, away_pair => '') : ()), next_at => $now + 5000 } });
}
sub retries { my ($id) = @_; return [ map { $_->{detail} } grep { $_->{event} eq 'retry' } @{ $is->get($id)->{trail} } ] }

my $db_away = issue('mirror-leg', [qw(host mirror)], mirror => 't0-db-root');
my $app_ref = issue('mirror-leg', [qw(host mirror)], mirror => 't0-app-root');
my $gp_away = issue('guest-paused', [qw(host guest)], guest => 't0-app');
my $open    = issue('mirror-leg', [qw(host mirror)], mirror => 't0-other-root');
my $legacy  = issue('guest-paused', [qw(host guest)], guest => 't0-db');
set($db_away, 'needs-human', 'away');
set($app_ref, 'needs-human', 'refusal');
set($gp_away, 'needs-human', 'away');
set($legacy, 'needs-human');
set($open, 'open');

# a plan sends nothing and tells nothing
$f->{wl}->()->plan('start', 't0');
$f->{wl}->()->run('start', 't0', dry_run => 1);
is($is->get($db_away)->{state}, 'needs-human', 'a dry run retries nothing');

$f->{wl}->()->run('start', 't0');
my $r = $is->get($db_away);
is($r->{state}, 'open', 'start worked: the away issue of its mirror is back to open');
is($r->{heal}{attempts}, 0, 'with fresh attempts');
like(retries($db_away)->[0], qr/\Aautomatic retry: mirror t0-db-root assembled by start of t0 \(escalated while it was away\)\z/, 'trail: the automatic retry, its cause and the start');
is($is->get($gp_away)->{state}, 'open', 'the away guest-paused issue of a started guest too');
like(retries($gp_away)->[0], qr/mirror t0-app-root assembled by start of t0/, 'with its trail entry');
is($is->get($app_ref)->{state}, 'needs-human', 'a refusal is left');
is(scalar @{ retries($app_ref) }, 0, 'and has no retry');
is($is->get($legacy)->{state}, 'needs-human', 'an escalation from before the cause was recorded is left');
is($is->get($open)->{heal}{next_at}, $now + 5000, 'an issue of a mirror the workload does not have is left');

# the same event for an open issue of its mirror: due at once
my $due = issue('mirror-leg', [qw(host mirror)], mirror => 't0-db-root');
is($due, $db_away, 'same key: the issue just retried');
$is->update($due, sub { $_[0]{heal}{next_at} = 4_000_000_000 });
$f->{wl}->()->run('stop', 't0');
$f->{wl}->()->run('start', 't0', vm => 't0-db');
cmp_ok($is->get($due)->{heal}{next_at}, "<", 3_000_000_000, "a later start: the open issue of its mirror is due now");
is(scalar @{ retries($due) }, 2, 'one trail entry per event');
is($is->get($app_ref)->{state}, 'needs-human', '--vm t0-db: the other VM\'s issue is not touched');

done_testing;
