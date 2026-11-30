#!/usr/bin/env perl
# The per-workload lock (HPS::Workload::_workload_lock): every verb that changes a workload's running state or its
# node-side objects holds it for its whole run, so a move and a start never overlap. A verb that finds it held waits
# a bounded time and then refuses, saying another operation on the workload is running; status, console and a dry run
# take none; a move holds it while it changes the exports, so a start in another process is refused then; restart,
# drain and undrain, which run several verbs, do not deadlock on it.
use strict;
use warnings;
use Test::More;
use POSIX qw(WNOHANG);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;
use HPS::Workload::Drain;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub fresh { my ($f, $wl, $sim) = MoveFixture::setup(); MoveFixture::stopped($wl, 'web'); $sim->reset; return ($f, $wl, $sim) }

#--- a held lock: start waits, then refuses; nothing runs
{
    my ($f, $wl, $sim) = fresh();
    my $other = $f->{wl}->(runner => $sim, storage => sub { $f->{mk}->(host => $_[0], runner => $sim) }, lock_wait => 1);
    my $held = $wl->_workload_lock('web');
    for my $op (qw(start stop suspend resume resume-paused destroy create)) {
        my $t0 = time;
        my $e = MoveFixture::err_of(sub { $other->run($op, 'web') });
        is(MoveFixture::kind($e), 'refused', "$op: refused while the lock is held");
        like(MoveFixture::msg($e), qr/^another operation on workload 'web' is running \(waited 1s\); run this again when it has finished$/, "$op: says another operation is running");
        ok(time - $t0 >= 1, "$op: after waiting");
    }
    is(scalar(() = $sim->calls), 0, 'no node was called by any of them');
    ok(!MoveFixture::err_of(sub { $other->run('status', 'web') }), 'status takes no lock');
    ok(!MoveFixture::err_of(sub { $other->run('start', 'web', dry_run => 1) }), 'a dry run takes none');
    my $e = MoveFixture::err_of(sub { HPS::Workload::Move::move($other, 'web', to => 'cb') });
    like(MoveFixture::msg($e), qr/another operation on workload 'web' is running/, 'move refuses too');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, 'ca', 'and changed nothing');
    my $ok = eval { $other->run('start', 'web', lock => $held); 1 };
    ok($ok, 'the holder passes the lock down and its own verb runs') or diag $@;
    undef $held;
    ok(!MoveFixture::err_of(sub { $other->run('stop', 'web') }), 'once it is released the lock is free');
}

#--- a start in another process while a move changes the exports: refused, never overlapping
{
    my ($f, $wl, $sim) = fresh();
    my @seen;
    $sim->{hook} = sub {
        my ($s, %c) = @_;
        return unless $c{script} eq 'vm-undefine' || $c{script} eq 'iscsi-export';
        return if grep { /^\Q$c{script}\E:/ } @seen;
        pipe(my $r, my $w) or die;
        my $pid = fork() // die;
        if (!$pid) {
            close $r;
            my $sim2 = MoveSim->new;
            my $wl2 = $f->{wl}->(runner => $sim2, storage => sub { $f->{mk}->(host => $_[0], runner => $sim2) }, lock_wait => 1);
            my $e = eval { $wl2->run('start', 'web'); undef } // $@;
            print {$w} (ref $e ? $e->message : 'started'), "\n", 'calls=', scalar(() = $sim2->calls), "\n";
            close $w;
            exit 0;
        }
        close $w;
        local $/;
        my $got = <$r>;
        waitpid($pid, 0);
        push @seen, "$c{script}: $got";
    };
    my $res = HPS::Workload::Move::move($wl, 'web', to => 'cb');
    $sim->{hook} = undef;
    ok($res->{moved}, 'the move completes');
    is(scalar(@seen), 2, 'a start was tried in another process at vm-undefine and at an export');
    like($_, qr/^\S+: another operation on workload 'web' is running \(waited 1s\); run this again when it has finished\ncalls=0\n$/, 'refused, with no node call: ' . ($_ =~ s/:.*//sr)) for @seen;
    my $e = MoveFixture::err_of(sub { $wl->run('start', 'web') });
    ok(!$e, 'after the move the start goes through') or diag MoveFixture::msg($e);
    is_deeply([ map { $_->{mac} } grep { $_->{script} eq 'vm-start' } $sim->calls ], [ MoveFixture::mac($f, 'cb') ], 'on the new host only');
}

#--- two processes: a start that is waiting goes on when the lock is released, and is then held to the mark's rules
{
    my ($f, $wl, $sim) = fresh();
    my $held = $wl->_workload_lock('web');
    my $pid = fork() // die;
    if (!$pid) {
        my $sim2 = MoveSim->new;
        my $wl2 = $f->{wl}->(runner => $sim2, storage => sub { $f->{mk}->(host => $_[0], runner => $sim2) }, lock_wait => 20);
        my $ok = eval { $wl2->run('start', 'web'); 1 };
        exit($ok ? 0 : 3);
    }
    select(undef, undef, undef, 1.5);
    is(waitpid($pid, WNOHANG), 0, 'a start waits while the lock is held');
    $wl->_rec_update('web', sub { $_[0]{move_pending} = { from => 'ca', to => 'cb', at => 'x', by => 'y' } });
    undef $held;
    waitpid($pid, 0);
    is($? >> 8, 3, 'and when it gets the lock it sees the mark and is refused, not run on the old host');
}

#--- restart, drain and undrain run several verbs and do not deadlock
{
    my ($f, $wl, $sim) = fresh();
    $ENV{HPS_WORKLOAD_LOCK_WAIT} = 3;
    local @ENV{ keys %{ $f->{env} } } = values %{ $f->{env} };
    my ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-workload', ['restart', 'web']);
    is($rc, 0, 'hps-workload restart: stop then start under one holder') or diag $err;
    like($out, qr/^restart ok: workload web$/m, 'and says so');
    my $lockfile = $wl->{registry}->workload_dir('lab') . '/.web.run.lock';
    ok(-e $lockfile, 'the lock file is in the definitions directory');
    my $lock = $wl->_workload_lock('web');
    ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-workload', ['restart', 'web']);
    is($rc, 3, 'restart with the lock held by another: refused (3)');
    like($err, qr/another operation on workload 'web' is running \(waited 3s\)/, 'saying so');
    ($rc, $out, $err) = TenantFixture::run_cli($f->{tmp}, 'hps-workload', [ 'restart', 'web', '--dry-run' ]);
    is($rc, 0, 'a dry run of restart takes no lock');
    undef $lock;
    delete $ENV{HPS_WORKLOAD_LOCK_WAIT};

    $sim->reset;
    $wl->run('start', 'web');
    my $dwl = $f->{wl}->(runner => $sim, storage => sub { $f->{mk}->(host => $_[0], runner => $sim) }, lock_wait => 2);
    my $r = HPS::Workload::Drain::drain($dwl, 'ca');
    is($r->{outcome}, 'drained', 'drain: each guest is acted on through run, one lock at a time') or diag join "\n", @{ $f->{log} };
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{state}, 'suspended', 'the guest was suspended');
    $r = HPS::Workload::Drain::undrain($dwl, 'ca');
    is($r->{outcome}, 'undrained', 'undrain: and brought back') or diag join "\n", @{ $f->{log} };
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{state}, 'running', 'running again');
}

done_testing;
