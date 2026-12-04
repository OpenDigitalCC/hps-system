#!/usr/bin/env perl
# What a failed migration shows (the lab proof of 3 December 2026, F4 and F6): the node script's own marked failure line, never
# its cleanup trace ("+ iscsiadm ... -o delete") that follows it under set -x; a script that wrote no marker is shown by its last
# line that is not a trace line; and the message of a back-out names the host the workload was really put back on.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use HPS::Workload::Migrate;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
sub mig { my ($wl, %o) = @_; return HPS::Workload::Migrate::migrate($wl, $o{name} // 'web', %o) }
sub fresh { my ($f, $wl, $sim) = MigrateFixture::setup(); MigrateFixture::running($wl, 'web'); $sim->reset; $sim->{log} = []; return ($f, $wl, $sim) }

my $TRACE = "+ iscsiadm -m node -T iqn.2026-11.hps.lab:sch-001:web-memstate -p 10.211.0.11 -o delete\n";

#--- _last
{
    my $last = \&HPS::Workload::Migrate::_last;
    is($last->("[vm-state-save] virsh save of web-vm failed\nVM-STATE-SAVE-FAILED web-vm virsh save of web-vm failed; the guest is running\n$TRACE"),
        'web-vm virsh save of web-vm failed; the guest is running', 'the marked line wins over the trace that follows it');
    is($last->("[vm-state-save] cannot mount /dev/sdo on /run/hps/vmstate/web-vm\n+ umount /run/hps/vmstate/web-vm\n$TRACE"),
        '[vm-state-save] cannot mount /dev/sdo on /run/hps/vmstate/web-vm', 'with no marker: the last line that is not a trace line');
    is($last->($TRACE), substr($TRACE, 0, -1), 'only trace lines: the last line, as before');
    is($last->(''), 'no reason given', 'nothing: said so');
    is($last->(undef), 'no reason given', 'undef: said so');
    is($last->("MIRROR-GROW-FAILED web-vm-root first\nMIRROR-GROW-FAILED web-vm-root second\n+ x\n"), 'web-vm-root second', 'the last marked line of several');
    is($last->("VM-NIC-FAILED web-vm 52:54:00:00:00:01 the card is still on br-a, not br-b\n"), 'web-vm 52:54:00:00:00:01 the card is still on br-a, not br-b', 'any SCRIPT-FAILED marker');
    like($last->("VM-STATE-SAVE-FAILED web-vm " . ('x' x 600) . "\n"), qr/\A.{400}\.\.\.\z/, 'cut at 400 characters');
    is($last->("something FAILED here\n"), 'something FAILED here', 'a line that merely contains FAILED is not a marker');
}

#--- end to end: the failure of the save shows the script's reason
{
    my ($f, $wl, $sim) = fresh();
    my ($ca) = (MoveFixture::mac($f, 'ca'));
    $sim->fail_once($ca, 'vm-state-save', 1);
    $sim->{fail_text}{"$ca vm-state-save"} = "[vm-state-save] virsh save of web-vm failed\nVM-STATE-SAVE-FAILED web-vm virsh save of web-vm failed; the guest is running\n$TRACE";
    my $e = MoveFixture::err_of(sub { mig($wl, to => 'cb') });
    my $m = MoveFixture::msg($e);
    like($m, qr/saving web-vm on ca: vm-state-save web-vm exited 1: web-vm virsh save of web-vm failed; the guest is running\. /, 'the reason is the script\'s own marked line');
    unlike($m, qr/-o delete/, 'the cleanup trace is not shown');
}
{
    my ($f, $wl, $sim) = fresh();
    my ($ca) = (MoveFixture::mac($f, 'ca'));
    $sim->fail_once($ca, 'vm-state-save', 1);
    $sim->{fail_text}{"$ca vm-state-save"} = "[vm-state-save] cannot mount /dev/sdo on /run/hps/vmstate/web-vm\n+ umount /run/hps/vmstate/web-vm\n$TRACE";
    my $m = MoveFixture::msg(MoveFixture::err_of(sub { mig($wl, to => 'cb') }));
    like($m, qr/exited 1: \[vm-state-save\] cannot mount \/dev\/sdo on \/run\/hps\/vmstate\/web-vm\. /, 'trace lines are skipped for the line before them');
}

#--- the back-out after a --cold: the message names the host it went back to
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = (MoveFixture::mac($f, 'ca'), MoveFixture::mac($f, 'cb'));
    $sim->fail_once($cb, 'vm-state-restore', 1);
    $sim->fail_once($ca, 'vm-state-restore', 1);
    MoveFixture::err_of(sub { mig($wl, to => 'cb') });
    my $r = mig($wl, to => 'ca', cold => 1);
    ok($r->{back}, 'the run was a back-out');
    like(HPS::Workload::Migrate::render($r), qr/\Amigrate ok: workload web put back on ca\n/, 'put back on the source host');
    unlike(HPS::Workload::Migrate::render($r), qr/put back on cb/, 'not on the host it was going to');
    is($sim->{domain}{"$ca web-vm"}, 'running', 'and that is where it runs');
}

done_testing;
