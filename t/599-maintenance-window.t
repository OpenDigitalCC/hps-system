#!/usr/bin/env perl
# hps-maintenance (docs/OPERATOR.md, "Maintenance windows"): the declared maintenance window, a record that a stop is
# planned. open, close and show; the refusals and their exit codes (2 usage, 3 refused, 4 not found); the exact JSON of
# the two cluster keys; the id serial of one day; the event lines; a frozen state refuses open and close and show works.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IPC::Open3;
use Symbol qw(gensym);
use JSON::PP;
use POSIX qw(strftime);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Event;
use HPS::Freeze;
use HPS::Generation;
use HPS::Maintenance;

my $base = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db");
$reg->system_set(ACTIVE_CLUSTER => 'lab');
$reg->host_set('525400000001', HOSTNAME => 'sch-001');
$reg->host_set('525400000002', HOSTNAME => 'sch-002');
$reg->host_set('525400000003', HOSTNAME => 'cnh-001.lab.example');

# a logger that records what it is given, found first on PATH
make_path("$base/shim");
open(my $sh, '>', "$base/shim/logger") or die;
print {$sh} "#!/bin/bash\necho \"\$*\" >> \"$base/events\"\n";
close $sh;
chmod 0755, "$base/shim/logger";

$ENV{HPS_CONFIG_BASE}       = $base;
$ENV{HPS_SYSTEM_REGISTRY}   = "$base/system.db";
$ENV{PATH}                  = "$base/shim:$ENV{PATH}";
delete $ENV{ENVEXEC_CALLER_NAME};
my $bin = "$Bin/../bin/hps-maintenance";
my $who = HPS::Event::acting_user('operator');

sub run {
    my @cmd = ($^X, "-I$Bin/../lib/perl", $bin, @_);
    my $err = gensym;
    my $pid = open3(my $in, my $out, $err, @cmd);
    close $in;
    my $o = do { local $/; <$out> } // '';
    my $e = do { local $/; <$err> } // '';
    waitpid($pid, 0);
    return ($? >> 8, $o, $e);
}

sub events {
    return () unless -f "$base/events";
    open(my $fh, '<', "$base/events") or die;
    my @l = <$fh>;
    chomp @l;
    return @l;
}

sub window { return $reg->cluster_get_json('lab', 'maintenance_window') }
sub last_w { return $reg->cluster_get_json('lab', 'maintenance_last') }

my $ISO = qr/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ/;

# --- nothing open ------------------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = run('show');
    is($rc, 0, 'show with nothing open exits 0');
    is($out, "no maintenance window is open\n", '... and says so');
    ($rc, $out) = run('show', '--json');
    is($rc, 0, 'show --json with nothing exits 0');
    is($out, "{\"open\":null,\"last\":null}\n", '... {"open":null,"last":null} on one line');
    ($rc, $out, $err) = run('close');
    is($rc, 4, 'close with none open exits 4');
    like($err, qr/no maintenance window is open/, '... and says so');
}

# --- open, show, refuse a second, close --------------------------------------------------------------------------
my ($id1, $since1);
{
    my ($rc, $out, $err) = run('open', '--reason', 'dl360-move');
    is($rc, 0, 'open exits 0') or diag $err;
    like($out, qr/\AMAINTENANCE open id=(\d{8}-001) reason=dl360-move scope=all since=($ISO) until=-\n\z/, '... and prints its one line');
    ($id1, $since1) = $out =~ /id=(\S+) .* since=(\S+)/;
    my $w = window();
    is_deeply($w, {
        id => $id1, reason => 'dl360-move', scope => 'all', hosts => [], opened_at => $since1, opened_by => $who,
        until => undef, closed_at => undef, closed_by => undef,
    }, 'maintenance_window holds exactly the fields of the contract');
    is_deeply([ sort keys %$w ], [ sort qw(id reason scope hosts opened_at opened_by until closed_at closed_by) ], '... and no other');
    ok(!$reg->cluster_exists('lab', 'maintenance_last'), 'maintenance_last is absent');
    my @ev = events();
    is(scalar @ev, 1, 'one event line');
    like($ev[0], qr/ HPS-EVENT pri=notice kind=maintenance subject=\Q$id1\E state=open hps-maintenance: opened \Q$id1\E reason=dl360-move scope=all by=\Q$who\E\z/,
        '... in the house form: kind=maintenance, state=open, reason, scope, by');
    like($ev[0], qr/-p local0\.notice /, '... at the notice level');

    ($rc, $out, $err) = run('show');
    is($rc, 0, 'show exits 0');
    like($out, qr/\Amaintenance window open\n  id      \Q$id1\E\n  reason  dl360-move\n  scope   all\n  since   \Q$since1\E by \Q$who\E\n  until   -\n\z/, '... the open window');
    ($rc, $out) = run('show', '--json');
    is($out, "{\"open\":{\"id\":\"$id1\",\"reason\":\"dl360-move\",\"scope\":\"all\",\"hosts\":[],\"opened_at\":\"$since1\",\"opened_by\":\"$who\","
        . "\"until\":null,\"closed_at\":null,\"closed_by\":null},\"last\":null}\n", 'show --json: the exact line');
    is_deeply(decode_json($out)->{open}, $w, '... the same object as the key');

    my $before = HPS::Generation::current($base);
    ($rc, $out, $err) = run('open', '--reason', 'another');
    is($rc, 3, 'open while one is open exits 3');
    like($err, qr/already open: \Q$id1\E reason=dl360-move scope=all since=\Q$since1\E until=-/, '... the message shows it');
    is(HPS::Generation::current($base), $before, '... nothing written');
    is_deeply(window(), $w, '... the window is as it was');

    ($rc, $out, $err) = run('close', '--id', '19990101-001');
    is($rc, 3, 'close with the id of another window exits 3');
    like($err, qr/the open window is \Q$id1\E, not 19990101-001/, '... and names the open one');
    ok(window(), '... the window is still open');
    ($rc, $out, $err) = run('close', '--id', 'x');
    is($rc, 2, 'close with a malformed id exits 2');

    ($rc, $out, $err) = run('close', '--id', $id1);
    is($rc, 0, 'close --id with the open id exits 0') or diag $err;
    like($out, qr/\AMAINTENANCE closed id=\Q$id1\E reason=dl360-move since=\Q$since1\E closed=($ISO)\n\z/, '... and prints its one line');
    my ($closed) = $out =~ /closed=(\S+)\n/;
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), 'maintenance_window is absent again');
    is_deeply(last_w(), {
        id => $id1, reason => 'dl360-move', scope => 'all', hosts => [], opened_at => $since1, opened_by => $who,
        until => undef, closed_at => $closed, closed_by => $who,
    }, 'maintenance_last holds the closed window: the same fields, closed_at and closed_by set');
    my @ev2 = events();
    is(scalar @ev2, 2, 'a second event line');
    like($ev2[1], qr/ HPS-EVENT pri=notice kind=maintenance subject=\Q$id1\E state=closed hps-maintenance: closed \Q$id1\E reason=dl360-move scope=all by=\Q$who\E\z/,
        '... state=closed');

    ($rc, $out) = run('show');
    is($rc, 0, 'show after the close exits 0');
    like($out, qr/\Ano maintenance window is open\nlast closed\n  id      \Q$id1\E\n.*  closed  \Q$closed\E by \Q$who\E\n\z/s, '... says none is open and the last one');
    ($rc, $out) = run('show', '--json');
    is_deeply(decode_json($out), { open => undef, last => last_w() }, 'show --json: open null, last the closed window');
    ($rc, $out, $err) = run('close');
    is($rc, 4, 'close again exits 4');
}

# --- the serial of the day ---------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = run('open', '--reason', 'second.window');
    is($rc, 0, 'a second window of the day opens') or diag $err;
    my ($id2) = $out =~ /id=(\S+)/;
    if (substr($id2, 0, 8) eq substr($id1, 0, 8)) {
        is(substr($id2, 9), '002', 'its serial is 002 (the first of the day was 001)');
    }
    else { pass('the day changed between the two windows: no serial to compare') }
    run('close');
    ($rc, $out) = run('open', '--reason', 'third');
    my ($id3) = $out =~ /id=(\S+)/;
    if (substr($id3, 0, 8) eq substr($id1, 0, 8)) { is(substr($id3, 9), '003', 'and the next 003') }
    else { pass('the day changed: no serial to compare') }
    run('close');
    is(last_w()->{reason}, 'third', 'maintenance_last holds the latest close only');
}

# --- scope and hosts ---------------------------------------------------------------------------------------------
{
    my $gen = HPS::Generation::current($base);
    my ($rc, $out, $err) = run('open', '--reason', 'disks', '--scope', 'sch-001,nope');
    is($rc, 4, 'an unknown host exits 4');
    like($err, qr/no host named nope in the registry; nothing written/, '... and is named');
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), '... nothing is written');
    is(HPS::Generation::current($base), $gen, '... and the generation did not move');

    ($rc, $out, $err) = run('open', '--reason', 'disks', '--scope', 'sch-002,sch-001');
    is($rc, 0, 'two hosts open') or diag $err;
    like($out, qr/\AMAINTENANCE open id=\d{8}-\d{3} reason=disks scope=sch-001,sch-002 since=$ISO until=-\n\z/, '... the scope line lists them sorted');
    my $w = window();
    is($w->{scope}, 'hosts', 'scope is hosts');
    is_deeply($w->{hosts}, [ 'sch-001', 'sch-002' ], '... hosts is the sorted list');
    ($rc, $out) = run('show');
    like($out, qr/^  scope   sch-001,sch-002$/m, 'show says the hosts');
    run('close');

    ($rc, $out, $err) = run('open', '--reason', 'label', '--scope', 'cnh-001');
    is($rc, 0, 'a host is found by the first label of its HOSTNAME') or diag $err;
    is_deeply(window()->{hosts}, ['cnh-001.lab.example'], '... and recorded under its HOSTNAME');
    run('close');

    ($rc, $out, $err) = run('open', '--reason', 'dup', '--scope', 'sch-001,sch-001');
    is($rc, 0, 'a host named twice') or diag $err;
    is_deeply(window()->{hosts}, ['sch-001'], '... is listed once');
    run('close');

    ($rc, $out, $err) = run('open', '--reason', 'all', '--scope', 'all');
    is($rc, 0, '--scope all opens') or diag $err;
    is(window()->{scope}, 'all', '... scope all');
    run('close');
    for my $bad ('', 'sch-001,', ',sch-001', 'sch 001', 'sch/001') {
        ($rc, $out, $err) = run('open', '--reason', 'x', '--scope', $bad);
        is($rc, 2, "a bad scope '$bad' exits 2");
    }
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), 'no bad scope wrote anything');
}

# --- the reason --------------------------------------------------------------------------------------------------
{
    for my $bad ('', 'a b', 'bad/char', 'x' x 65, 'caf' . chr(233)) {
        my ($rc, $out, $err) = run('open', '--reason', $bad);
        is($rc, 2, 'a bad reason exits 2: ' . (length $bad > 20 ? 'x' x 3 . '...(' . length($bad) . ')' : "'$bad'"));
    }
    my ($rc, $out, $err) = run('open');
    is($rc, 2, 'open without --reason exits 2');
    like($err, qr/open needs --reason/, '... and says so');
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), 'nothing was written');
    ok(eval { HPS::Maintenance::check_reason('x' x 64); 1 }, 'a reason of 64 characters is accepted');
    ok(eval { HPS::Maintenance::check_reason('a.B_c-9'); 1 }, '... and . _ - letters and digits');
}

# --- until -------------------------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = run('open', '--reason', 'u', '--until', '2020-01-01T00:00Z');
    is($rc, 3, 'an until in the past exits 3');
    like($err, qr/not in the future/, '... and says so');
    my $now = HPS::Maintenance::iso(time);
    ($rc, $out, $err) = run('open', '--reason', 'u', '--until', $now);
    is($rc, 3, 'an until of now exits 3');
    for my $bad ('2099-01-01', '2099-01-01T00:00', '2099-01-01 00:00Z', '2099-01-01T25:00Z', '2099-02-30T00:00Z', '2099-13-01T00:00Z', 'tomorrow', '2099-01-01T00:00+01:00') {
        ($rc, $out, $err) = run('open', '--reason', 'u', '--until', $bad);
        is($rc, 2, "a malformed until '$bad' exits 2");
    }
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), 'nothing was written');

    ($rc, $out, $err) = run('open', '--reason', 'u', '--until', '2099-01-01T00:00Z');
    is($rc, 0, 'minutes precision opens') or diag $err;
    like($out, qr/ until=2099-01-01T00:00:00Z\n\z/, '... until is printed with seconds');
    is(window()->{until}, '2099-01-01T00:00:00Z', '... and stored so');
    run('close');
    ($rc, $out, $err) = run('open', '--reason', 'u', '--until', '2099-06-30T12:34:56Z');
    is($rc, 0, 'seconds are accepted') or diag $err;
    is(window()->{until}, '2099-06-30T12:34:56Z', '... and kept');
    ($rc, $out) = run('show');
    unlike($out, qr/past its until time/, 'a future until is not past');
    run('close');
}

# --- an until that has passed: still open in the record -----------------------------------------------------------
{
    my $rec = {
        id => '20200101-001', reason => 'old', scope => 'all', hosts => [], opened_at => '2020-01-01T00:00:00Z', opened_by => 'lab',
        until => '2020-01-01T01:00:00Z', closed_at => undef, closed_by => undef,
    };
    $reg->cluster_set('lab', 'maintenance_window', $rec);
    my ($rc, $out) = run('show');
    is($rc, 0, 'show of a window past its until exits 0');
    like($out, qr/^  until   2020-01-01T01:00:00Z \(past its until time\)$/m, '... says (past its until time)');
    ($rc, $out) = run('show', '--json');
    is_deeply(decode_json($out)->{open}, $rec, 'the JSON object is unchanged');
    unlike($out, qr/past/, '... and has no such words');
    ($rc, $out) = run('open', '--reason', 'x');
    is($rc, 3, 'it still counts as open: a second open is refused');
    ($rc, $out) = run('close');
    is($rc, 0, 'and it closes');
    is(last_w()->{id}, '20200101-001', 'maintenance_last holds it');
}

# --- usage -------------------------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = run();
    is($rc, 2, 'no verb exits 2');
    like($err, qr/hps-maintenance open --reason TOKEN/, '... and prints the usage');
    like($err, qr/changes no behaviour of the cluster/, '... which says it changes no behaviour');
    like($err, qr/opened before a freeze/, '... and that a window is opened before a freeze');
    ($rc) = run('frobnicate');
    is($rc, 2, 'an unknown verb exits 2');
    ($rc, $out, $err) = run('show', '--reason', 'x');
    is($rc, 2, 'an option of another verb exits 2');
    like($err, qr/--reason is for open, not show/, '... and says which');
    ($rc) = run('show', 'extra');
    is($rc, 2, 'an argument exits 2');
    ($rc) = run('open', '--reason', 'x', '--json');
    is($rc, 2, '--json is for show only');
    ($rc) = run('--help');
    is($rc, 2, '--help prints the usage and exits 2, as the other tools do');
}

# --- frozen --------------------------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = run('open', '--reason', 'before-freeze');
    is($rc, 0, 'a window opened before the freeze') or diag $err;
    my $w = window();
    HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => 1_800_000_000);
    my $gen = HPS::Generation::current($base);

    ($rc, $out) = run('show');
    is($rc, 0, 'frozen: show works');
    like($out, qr/\Amaintenance window open\n/, '... and shows the window');
    ($rc, $out) = run('show', '--json');
    is($rc, 0, 'frozen: show --json works');
    is_deeply(decode_json($out), { open => $w, last => last_w() }, '... with both keys');

    ($rc, $out, $err) = run('close');
    is($rc, 3, 'frozen: close exits 3');
    like($err, qr/the state is frozen since 2027-01-15T08:00:00Z by tester \(reason cutover\): hps-state thaw ends the freeze/, '... with the line that names the freeze');
    is_deeply(window(), $w, '... the window is still open');

    ($rc, $out, $err) = run('open', '--reason', 'x');
    is($rc, 3, 'frozen: open exits 3 (a window is opened before a freeze)');
    like($err, qr/the state is frozen/, '... naming the freeze');
    is(HPS::Generation::current($base), $gen, '... the generation did not move');

    HPS::Freeze::thaw($base);
    ($rc, $out, $err) = run('close');
    is($rc, 0, 'thawed: close works') or diag $err;
    HPS::Freeze::freeze($base, by => 'tester', reason => 'cutover', now => 1_800_000_000);
    ($rc, $out, $err) = run('open', '--reason', 'x');
    is($rc, 3, 'frozen with no window: open exits 3 too');
    ok(!$reg->cluster_exists('lab', 'maintenance_window'), '... and writes nothing');
    ($rc, $out, $err) = run('close');
    is($rc, 3, 'frozen with no window: close exits 3 (the freeze comes first)');
    HPS::Freeze::thaw($base);
}

# --- the module --------------------------------------------------------------------------------------------------
{
    my @lines;
    my $t = 1_801_501_200;    # 2027-02-01T17:00:00Z
    my $m = HPS::Maintenance->new(registry => $reg, cluster => 'lab', now => sub { $t }, logger => sub { push @lines, [@_] });
    my $r = $m->open_window(reason => 'dl360-move', by => 'lab');
    is_deeply($r, {
        id => '20270201-001', reason => 'dl360-move', scope => 'all', hosts => [], opened_at => '2027-02-01T17:00:00Z',
        opened_by => 'lab', until => undef, closed_at => undef, closed_by => undef,
    }, 'open_window: the record of the contract, at a fixed time');
    is(HPS::Maintenance::encode($r),
        '{"id":"20270201-001","reason":"dl360-move","scope":"all","hosts":[],"opened_at":"2027-02-01T17:00:00Z","opened_by":"lab","until":null,"closed_at":null,"closed_by":null}',
        'encode: the contract line, fields in order');
    is_deeply(window(), $r, 'the key holds it');
    is_deeply($lines[0], [ 'notice', 'HPS-EVENT pri=notice kind=maintenance subject=20270201-001 state=open hps-maintenance: opened 20270201-001 reason=dl360-move scope=all by=lab' ],
        'the event line, and the syslog level it goes at');
    ok(!$m->is_past($r), 'not past');
    $t += 3600;
    $m->{registry}->cluster_set('lab', 'maintenance_window', { %$r, until => '2027-02-01T17:30:00Z' });
    ok($m->is_past($m->show->{open}), 'is_past: the until time has passed');
    my $c = $m->close_window(id => '20270201-001', by => 'lab');
    is($c->{closed_at}, '2027-02-01T18:00:00Z', 'close_window: closed_at');
    is_deeply($lines[1], [ 'notice', 'HPS-EVENT pri=notice kind=maintenance subject=20270201-001 state=closed hps-maintenance: closed 20270201-001 reason=dl360-move scope=all by=lab' ],
        'the closing event line');
    my $r2 = $m->open_window(reason => 'again', scope => 'sch-001', until => '2027-02-01T19:00Z', by => 'lab');
    is($r2->{id}, '20270201-002', 'the serial counts on from the last window of the day');
    is($r2->{until}, '2027-02-01T19:00:00Z', 'until, with seconds');
    $m->close_window(by => 'lab');
    $t += 86400;
    my $r3 = $m->open_window(reason => 'next-day', by => 'lab');
    is($r3->{id}, '20270202-001', 'a new day starts at 001');
    $m->close_window(by => 'lab');
    is(HPS::Maintenance::encode(undef), 'null', 'encode of none is null');
    is(HPS::Maintenance::encode_show({ open => undef, last => undef }), '{"open":null,"last":null}', 'encode_show');
}

done_testing;
