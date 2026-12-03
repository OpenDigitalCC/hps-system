#!/usr/bin/env perl
# OpenSVC left the design (docs/adr/0012-opensvc-leaves-the-design.md). A boot server
# at this version meets what an older node image or an older boot server left behind:
# an osvc_hb check result from a node that has not rebooted, an open om3-hb issue, a
# queued osvc-deliver job, a host key osvc_delivered_at. None of them crashes, alerts
# for ever or stays unresolved.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/lib";
use StorageFixture;
use HPS::Issues;
use HPS::IssueHeal;
use HPS::Jobs;
use HPS::Monitor;

# --- an osvc_hb check result from an old node is dropped, the rest is read
{
    my $reply = {
        ok => JSON::PP::true,
        results => [ { exit => 2, stdout => encode_json({ checks => [
            { name => 'load',    state => 'OK',       summary => 'LOAD OK' },
            { name => 'osvc_hb', state => 'CRITICAL', summary => 'OSVC_HB CRITICAL - 2 of 5 beating' },
            { name => 'mem',     state => 'OK',       summary => 'MEM OK' },
        ] }) } ],
    };
    my $p = HPS::Monitor::parse_reply(0, encode_json($reply));
    is_deeply([ map { $_->{name} } @{ $p->{checks} } ], [qw(load mem)], 'osvc_hb is not read: load and mem are');
    my @lines = map { HPS::Monitor::check_line('tch-001.lab.hps', $_)->[1] } @{ $p->{checks} };
    ok(!(grep { /osvc_hb/ } @lines), 'no log line, so no event and no alert, names it');
}

# --- an open om3-hb issue is resolved by the healer's tick, once, with the reason
{
    my $f   = StorageFixture::setup();
    my $now = 1_794_470_400;
    my @log;
    my $is = HPS::Issues->new(registry => $f->{reg}, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
    {
        package NoRunner;
        sub new { return bless {}, shift }
        sub call { die "the retired kind must not reach a node\n" }
    }
    my $h = HPS::IssueHeal->new(issues => $is, runner => NoRunner->new, now => sub { $now });

    my ($open) = $is->open_issue(kind => 'om3-hb', key_fields => [qw(host peer)], fields => { host => 'sch-001', peer => 'sch-002' });
    my ($gone) = $is->open_issue(kind => 'om3-hb', key_fields => [qw(host peer)], fields => { host => 'tch-001', peer => 'tch-002' });
    $is->resolve($gone->{id}, 'by hand');
    my ($other) = $is->open_issue(kind => 'storage-path', key_fields => ['host'], fields => { host => 'sch-001' });

    is($h->tick, 1, 'one issue handled');
    my $r = $is->get($open->{id});
    is($r->{state}, 'resolved', 'the open om3-hb issue is resolved');
    is($r->{resolution}{by}, 'healer', 'by the healer');
    like($r->{resolution}{result}, qr/OpenSVC left the design/, 'with the reason');
    is($is->get($other->{id})->{state}, 'open', 'another kind is left alone');
    is($h->tick, 0, 'a second tick finds nothing to do');
    is(scalar(grep { $_->{kind} eq 'om3-hb' && $_->{state} ne 'resolved' } $is->list(all => 1)), 0, 'no om3-hb issue is left unresolved');
}

# --- a queued osvc-deliver job is refused, not run
{
    my $dir = tempdir(CLEANUP => 1) . '/jobs';
    my $j = HPS::Jobs->new(dir => $dir, now => sub { 1_800_000_000 });
    $j->ensure_dirs;
    my $name = '1800000000-77-0badc0de.json';
    open(my $fh, '>', $j->sub_dir('new') . "/$name") or die $!;
    print {$fh} encode_json({ id => '0badc0de', kind => 'osvc-deliver', args => ['aabbccddee01'] });
    close $fh;
    my ($job, $problem) = $j->claim($name);
    like($problem, qr/unknown kind 'osvc-deliver'/, 'claim refuses the old kind with a reason');
    is($job->{kind}, 'osvc-deliver', 'and names it');
    eval { HPS::Jobs::command('osvc-deliver', ['aabbccddee01']) };
    like($@, qr/no command for kind/, 'there is no command to run for it');
    eval { $j->submit('osvc-deliver', 'aabbccddee01') };
    ok($@, 'and nothing can queue a new one');
}

# --- a host record that still holds osvc_delivered_at is an ordinary record
{
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($StorageFixture::MAC, 'osvc_delivered_at', '1794321826');
    is($f->{reg}->host_get($StorageFixture::MAC, 'HOSTNAME'), 'sch-001', 'the record reads as before');
}

done_testing;
