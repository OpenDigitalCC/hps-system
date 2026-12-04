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
    like($text, qr/^\s+\d+\. \[paused\] vm-state-restore on \S+: 3 s$/m, 'and a line per step');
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

# the pause is the run from the start of the save to the end of the restore, apart from the total: a clock that moves only inside the
# calls (the figures of the lab proof of 4 December 2026: save 9, stop 1+2, export 8, revoke 5, assemble 5, define 2, restore 8)
{
    my ($f, $wl, $sim) = fresh();
    my $t = 1000;
    $wl->{now} = sub { $t };
    my %cost = ('vm-state-save' => 9, 'mirror-stop' => 1, 'mirror-assemble' => 5, 'vm-define' => 2, 'vm-state-restore' => 8, 'iscsi-export' => 8, 'iscsi-revoke' => 5, 'iscsi-unexport' => 8, 'storage-zvol-create' => 2);
    $sim->{tick} = sub { $t += $cost{ $_[0] } // 0 };
    my $r = HPS::Workload::Migrate::migrate($wl, 'web', to => 'cb');
    is($r->{pause_seconds}, 9 + 1 + 5 + 2 + 8, 'the pause is the save, the stop, the assemble, the define and the restore: 25 s');
    is($r->{seconds}, 25 + 2 + 4 * 8 + 2 * 5 + 8, 'the total adds the scratch volume, the four grants, the two revokes and the unexport: 77 s');
    is_deeply([ map { $_->{script} } grep { $_->{paused} } @{ $r->{steps} } ], [qw(vm-state-save mirror-stop mirror-assemble vm-define vm-state-restore)], 'the steps inside the pause are marked');
    like(HPS::Workload::Migrate::render($r), qr/^migrate ok: workload web migrated from ca to cb \(paused 25 s, total 77 s\)$/m, 'the answer says both figures');
    is(MoveFixture::rec_of($f, 'web')->{migrate_pause_seconds}, 25, 'the record keeps the pause, not the total');
}

done_testing;
