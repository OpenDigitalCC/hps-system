#!/usr/bin/env perl
# The lab proof of 4 December 2026 (F12b): a failed migration kept the guest without network for 166 s and nothing said where the time
# went. Every node and storage call of a migrate is timed (the verb's clock, whole seconds); the answer lists the steps and a failure
# carries them in its text.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use HPS::Workload::Migrate;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub fresh { my ($f, $wl, $sim) = MigrateFixture::setup(); MigrateFixture::running($wl, 'web'); $sim->reset; $sim->{log} = []; return ($f, $wl, $sim) }

{
    my ($f, $wl, $sim) = fresh();
    my $t = 1000;
    $wl->{now} = sub { $t += 3 };    # every look at the clock is 3 s later
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb');
    ok($r->{migrated}, 'migrated');
    ok(scalar @{ $r->{steps} } > 5, 'the answer lists the steps');
    ok((!grep { $_->{seconds} != 3 } @{ $r->{steps} }), 'each is timed by the verb\'s clock (3 s each here)');
    my ($sv) = grep { $_->{script} eq 'vm-state-save' } @{ $r->{steps} };
    ok($sv, 'vm-state-save is a step');
    my $text = HPS::Workload::Migrate::render($r);
    like($text, qr/^  steps \(seconds each/m, 'the text has the steps heading');
    like($text, qr/^\s+\d+\. vm-state-restore on \S+: 3 s$/m, 'and a line per step');
}

{
    my ($f, $wl, $sim) = fresh();
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb', dry_run => 1);
    unlike(HPS::Workload::Migrate::render($r), qr/steps \(seconds each/, 'a dry run has no timings');
}

{
    my ($f, $wl, $sim) = fresh();
    my $t = 0;
    $wl->{now} = sub { $t += 2 };
    my $cb = MoveFixture::mac($f, 'cb');
    $sim->fail_once($cb, 'vm-state-restore', 1);
    my $err;
    {
        eval { HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb', no_backout => 0); 1 } or $err = $@;
        my $m = ref $err && $err->can('message') ? $err->message : "$err";
        like($m, qr/Per step: .*vm-state-save on \S+ 2 s/, 'a failure carries the steps');
    }
}

done_testing;
