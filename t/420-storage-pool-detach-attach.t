#!/usr/bin/env perl
# hps-storage pool-detach and pool-attach (HPS::Storage, bin/hps-storage): one disk out of a
# mirrored pool and the way back. Each rule is tried in both directions. The node scripts'
# own checks are in scripts/tests/test_rebuild_r2_storage_pool_detach.bats and ..._attach.bats.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Issues;

$StorageFixture::NOW = time;
my $mac = $StorageFixture::MAC;

sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }
sub fresh {
    my %o = @_;
    my $f = StorageFixture::setup(%o);
    $f->{reg}->host_set($mac, 'storage_pool', 'lab') unless $o{no_pool};
    $f->{st} = $f->{mk}->(pool => 'lab');
    return $f;
}
sub issues_of {
    my $f = shift;
    return HPS::Issues->new(registry => $f->{reg}, logger => sub { })->list(all => 1);
}

# --- the plan
{
    my $f = fresh();
    my $p = $f->{st}->plan('pool-detach', pool => 'lab', disk => 'ata-SSD2');
    is(scalar @$p, 1, 'detach: one node call');
    is($p->[0]{script}, 'storage-pool-detach', 'the script');
    is_deeply($p->[0]{args}, [ 'lab', 'ata-SSD2' ], 'its arguments: the pool and the disk, nothing else');
    ok(!defined $p->[0]{input}, 'no input document (no key)');
    $p = $f->{st}->plan('pool-detach', pool => 'lab', disk => '/dev/disk/by-id/ata-SSD2');
    is_deeply($p->[0]{args}, [ 'lab', 'ata-SSD2' ], 'a disk given with its directory is named without it');
    $p = $f->{st}->plan('pool-attach', pool => 'lab', disk => 'ata-SSD2');
    is_deeply([ $p->[0]{script}, @{ $p->[0]{args} } ], [ 'storage-pool-attach', 'lab', '--disk', 'ata-SSD2' ], 'attach: the call');
    $p = $f->{st}->plan('pool-attach', pool => 'lab', disk => 'ata-SSD2', wipe => 1);
    is_deeply($p->[0]{args}, [ 'lab', '--disk', 'ata-SSD2', '--wipe' ], 'attach with wipe: --wipe is named');
    is(scalar($f->{ce}->calls), 0, 'planning calls no node');
    ok(!$f->{reg}->host_exists($mac, 'storage_redundancy'), 'and records nothing');
    my $d = $f->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2', dry_run => 1);
    ok($d->{dry_run}, 'a dry run says so');
    is(scalar($f->{ce}->calls), 0, 'a dry run calls no node');
    ok(!$f->{reg}->host_exists($mac, 'storage_redundancy'), 'a dry run records nothing');
    is(scalar(issues_of($f)), 0, 'a dry run opens no issue');
}

# --- refusals on the IPS: nothing is sent, nothing recorded
{
    my %case = (
        'a disk is needed'             => [ [ pool => 'lab' ], 'usage', qr/a disk .* is required/ ],
        'a path to the disk'           => [ [ pool => 'lab', disk => '../ata-SSD2' ], 'usage', qr/not a \/dev\/disk\/by-id name/ ],
        'a disk with a space'          => [ [ pool => 'lab', disk => 'ata SSD2' ], 'usage', qr/not a \/dev\/disk\/by-id name/ ],
        'a disk with a shell word'     => [ [ pool => 'lab', disk => 'ata-SSD2;id' ], 'usage', qr/not a \/dev\/disk\/by-id name/ ],
        'another pool name'            => [ [ pool => 'zp03', disk => 'ata-SSD2' ], 'refused', qr/not the active cluster name 'lab'/ ],
    );
    for my $name (sort keys %case) {
        my ($args, $kind, $re) = @{ $case{$name} };
        for my $op (qw(pool-detach pool-attach)) {
            my $f = fresh();
            my $e = err_of(sub { $f->{st}->run($op, @$args) });
            ok($e, "$op: $name is refused");
            is($e && $e->kind, $kind, "$op: $name: $kind") if $e;
            like($e ? $e->message : '', $re, "$op: $name: says why");
            is(scalar($f->{ce}->calls), 0, "$op: $name: no node call");
            ok(!$f->{reg}->host_exists($mac, 'storage_redundancy'), "$op: $name: nothing recorded");
        }
    }
    for my $op (qw(pool-detach pool-attach)) {
        my $f = fresh(no_pool => 1);
        my $e = err_of(sub { $f->{st}->run($op, pool => 'lab', disk => 'ata-SSD2') });
        is($e && $e->kind, 'refused', "$op: a pool the host does not record is refused");
        like($e ? $e->message : '', qr/does not record pool 'lab'/, "$op: says so");
        is(scalar($f->{ce}->calls), 0, "$op: no node call");

        $f = fresh();
        $f->{reg}->host_set($mac, 'storage_pool', 'other');
        $e = err_of(sub { $f->{st}->run($op, pool => 'lab', disk => 'ata-SSD2') });
        is($e && $e->kind, 'refused', "$op: a host that records another pool is refused");
        is(scalar($f->{ce}->calls), 0, "$op: no node call (another pool)");

        $f = fresh();
        $f->{reg}->host_set($mac, 'STATE', 'HELD');
        $e = err_of(sub { $f->{st}->run($op, pool => 'lab', disk => 'ata-SSD2') });
        is($e && $e->kind, 'refused', "$op: a host that is not assigned is refused");
        like($e ? $e->message : '', qr/is not assigned/, "$op: says so");
        is(scalar($f->{ce}->calls), 0, "$op: no node call (not assigned)");
    }
    my $f = fresh();
    my $e = err_of(sub { $f->{st}->run('pool-attach', pool => 'lab', disk => 'ata-SSD2', wipe => 2) });
    is($e && $e->kind, 'usage', 'attach: wipe must be 0 or 1');
}

# --- a detach that worked: the record, the issue, the status
my $f = fresh();
{
    my $r = $f->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2');
    ok($r->{ok}, 'detach: ok');
    is_deeply([ $f->{ce}->scripts ], ['storage-pool-detach'], 'exactly one node call: nothing else is done to the disk');
    my @c = $f->{ce}->calls;
    is($c[0]{mac}, $mac, 'addressed by MAC');
    is_deeply($c[0]{args}, [ 'lab', 'ata-SSD2' ], 'the arguments');
    my $n = $f->{reg}->host_get_json($mac, 'storage_redundancy');
    is($n->{state}, 'none', 'the host record: no redundancy');
    is($n->{pool}, 'lab', 'the pool');
    is($n->{detached}, 'ata-SSD2', 'the disk taken out');
    like($n->{by}, qr/\A[A-Za-z0-9._\@-]+\z/, 'who');
    like($n->{at}, qr/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC\z/, 'when');
    is_deeply($r->{redundancy}, $n, 'the run result carries it');
    my @i = issues_of($f);
    is(scalar @i, 1, 'one issue is open');
    is($i[0]{kind}, 'pool-no-redundancy', 'its kind');
    is($i[0]{severity}, 'warning', 'severity warning');
    is($i[0]{state}, 'open', 'open');
    is($i[0]{key}, 'pool-no-redundancy:sch-001:lab', 'keyed by host and pool');
    like($i[0]{summary}, qr/pool lab of sch-001 has no redundancy.*ata-SSD2/, 'the summary names the pool, the host and the disk');
    my $s = $f->{st}->run('status');
    is_deeply($s->{redundancy}, $n, 'status carries the note');

    # a second detach while it runs on one disk
    $f->{ce}{calls} = [];
    my $e = err_of(sub { $f->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD1') });
    is($e && $e->kind, 'refused', 'a second detach is refused');
    like($e ? $e->message : '', qr/already runs on one disk/, 'says so');
    is(scalar($f->{ce}->calls), 0, 'and sends nothing');
    is(scalar(issues_of($f)), 1, 'still one issue');
}

# --- attach: the way back
{
    $f->{ce}{calls} = [];
    my $r = $f->{st}->run('pool-attach', pool => 'lab', disk => 'ata-SSD2', wipe => 1);
    ok($r->{ok}, 'attach: ok');
    my @c = $f->{ce}->calls;
    is(scalar @c, 1, 'one node call');
    is_deeply([ $c[0]{script}, @{ $c[0]{args} } ], [ 'storage-pool-attach', 'lab', '--disk', 'ata-SSD2', '--wipe' ], 'the call, with --wipe because it was asked');
    ok(!$f->{reg}->host_exists($mac, 'storage_redundancy'), 'the note is gone');
    my @i = issues_of($f);
    is($i[0]{state}, 'resolved', 'the issue is resolved');
    like($i[0]{resolution}{result}, qr/pool-attach: disk ata-SSD2 attached; the pool is a mirror again/, 'by the attach');
    is($f->{st}->run('status')->{redundancy}, undef, 'status carries no note');
}

# --- a node that refuses or fails changes nothing on the IPS
for my $rc (3, 1) {
    my $g = fresh(ce => { rc => { 'storage-pool-detach' => $rc } });
    my $e = err_of(sub { $g->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2') });
    is($e && $e->kind, $rc == 3 ? 'refused' : 'failed', "detach: node exit $rc is " . ($rc == 3 ? 'refused' : 'failed'));
    ok(!$g->{reg}->host_exists($mac, 'storage_redundancy'), "detach: node exit $rc: no note");
    is(scalar(issues_of($g)), 0, "detach: node exit $rc: no issue");
}
{
    my $g = fresh();
    $g->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2');
    $g->{ce}{rc}{'storage-pool-attach'} = 3;
    my $e = err_of(sub { $g->{st}->run('pool-attach', pool => 'lab', disk => 'ata-SSD2') });
    is($e && $e->kind, 'refused', 'attach: a node refusal is refused');
    ok($g->{reg}->host_exists($mac, 'storage_redundancy'), 'attach refused: the note stays');
    is((issues_of($g))[0]{state}, 'open', 'attach refused: the issue stays open');
}

# --- an attach to a pool that always had one disk records and resolves nothing
{
    my $g = fresh();
    my $r = $g->{st}->run('pool-attach', pool => 'lab', disk => 'ata-SSD2');
    ok($r->{ok}, 'attach to a pool with no note: ok');
    ok(!$g->{reg}->host_exists($mac, 'storage_redundancy'), 'no note made');
    is(scalar(issues_of($g)), 0, 'no issue made');
}

# --- destroy resolves the issue and removes the note
{
    my $g = fresh();
    $g->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2');
    ok($g->{reg}->host_exists($mac, 'storage_redundancy'), 'before: the note');
    $g->{st}->run('destroy', pool => 'lab');
    ok(!$g->{reg}->host_exists($mac, 'storage_redundancy'), 'destroy removes the note');
    my @i = issues_of($g);
    is($i[0]{state}, 'resolved', 'destroy resolves the issue');
    like($i[0]{resolution}{result}, qr/pool-destroy: pool lab destroyed/, 'by the destroy');
    # a destroy with no issue open is as before
    my $h = fresh();
    $h->{st}->run('destroy', pool => 'lab');
    is(scalar(issues_of($h)), 0, 'a destroy with no issue opens none');
}

# --- an issue that cannot be opened does not undo a detach that happened
{
    my $g = fresh();
    $g->{st}{issues} = bless {}, 'FakeBrokenIssues';
    {
        package FakeBrokenIssues;
        sub open_issue { die "register unwritable\n" }
        sub resolve_key { die "register unwritable\n" }
    }
    my $r = eval { $g->{st}->run('pool-detach', pool => 'lab', disk => 'ata-SSD2') };
    ok($r && $r->{ok}, 'the detach stands');
    ok($g->{reg}->host_exists($mac, 'storage_redundancy'), 'the note is kept');
    ok((grep { /warning .*no-redundancy issue was not opened: register unwritable/ } @{ $g->{log} }), 'the failure is logged');
}

# --- the command line
{
    my $tmp = tempdir(CLEANUP => 1);
    my $c = StorageFixture::setup();
    $c->{reg}->host_set($mac, 'storage_pool', 'lab');
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    local $ENV{HPS_CONFIG_BASE}     = $c->{base};
    local $ENV{HPS_SYSTEM_REGISTRY} = "$c->{base}/system.db";
    local $ENV{HPS_RUN_CMD}         = "$tmp/hps-run";
    local $ENV{HPS_STORAGE_NO_SYSLOG} = 1;
    local $ENV{HPS_ISSUES_NO_SYSLOG}  = 1;
    local $ENV{SHIM_DIR}            = $tmp;
    local $ENV{SUDO_USER}           = 'tester';
    my $cli = sub {
        my @cmd = ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/hps-storage", @_);
        my $out = qx(@cmd 2>$tmp/stderr);
        my $rc = $? >> 8;
        open(my $e, '<', "$tmp/stderr") or die;
        local $/;
        my $err = <$e>;
        return ($rc, $out . $err, $out);
    };
    my $ncalls = sub { return -e "$tmp/args" ? do { open(my $h, '<', "$tmp/args") or die; my @l = <$h>; scalar @l } : 0 };

    my ($rc, $out) = $cli->($mac, 'pool-detach');
    is($rc, 2, 'pool-detach with no pool: usage');
    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab');
    is($rc, 2, 'pool-detach with no disk: usage');
    like($out, qr/needs a pool name and a disk/, 'says so');
    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab', 'ata-SSD2', 'extra');
    is($rc, 2, 'pool-detach with a third argument: usage');
    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab', 'ata-SSD2', '--wipe');
    is($rc, 2, 'pool-detach takes no --wipe');
    like($out, qr/--wipe are only for create \(pool-attach takes --wipe\)/, 'says so');
    ($rc, $out) = $cli->($mac, 'pool-attach', 'lab', 'ata-SSD2', '--disk', 'ata-SSD3');
    is($rc, 2, 'pool-attach takes no --disk');
    ($rc, $out) = $cli->($mac, 'status', '--wipe');
    is($rc, 2, 'status takes no --wipe');
    is($ncalls->(), 0, 'usage errors call nothing');

    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab', 'ata-SSD2', '--dry-run');
    is($rc, 0, 'detach --dry-run: 0');
    like($out, qr/Dry run: pool-detach on host $mac, pool lab; nothing is sent or changed/, 'says nothing is sent');
    like($out, qr/1\. storage-pool-detach lab ata-SSD2\n/, 'lists the node call');
    ($rc, $out, my $so) = $cli->($mac, 'pool-attach', 'lab', 'ata-SSD2', '--wipe', '--dry-run', '--json');
    is($rc, 0, 'attach --dry-run --json: 0');
    my $j = decode_json($so);
    is_deeply([ map { [ $_->{script}, @{ $_->{args} } ] } @{ $j->{plan} } ], [ [ 'storage-pool-attach', 'lab', '--disk', 'ata-SSD2', '--wipe' ] ], 'json plan');
    is($ncalls->(), 0, 'dry runs call nothing');
    ($rc, $out) = $cli->($mac, 'pool-detach', 'zp03', 'ata-SSD2');
    is($rc, 3, 'another pool name: refused (3)');
    ($rc, $out) = $cli->($mac, 'pool-detach', 'zp03', 'ata-SSD2', '--allow-any-pool-name', '--dry-run');
    is($rc, 3, '--allow-any-pool-name does not get past the recorded pool');
    like($out, qr/does not record pool 'zp03'/, 'says so');
    is($ncalls->(), 0, 'nothing called');

    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab', 'ata-SSD2');
    is($rc, 0, 'detach: 0') or diag $out;
    is($ncalls->(), 1, 'one node call');
    like($out, qr/NO REDUNDANCY: pool lab runs on one disk; disk ata-SSD2 was detached by tester at /, 'the output says it');
    ($rc, $out) = $cli->($mac, 'status');
    like($out, qr/NO REDUNDANCY: pool lab runs on one disk; disk ata-SSD2 was detached by tester/, 'status shows it');
    ($rc, $out) = $cli->($mac, 'pool-attach', 'lab', 'ata-SSD2', '--wipe');
    is($rc, 0, 'attach: 0') or diag $out;
    ($rc, $out) = $cli->($mac, 'status');
    unlike($out, qr/NO REDUNDANCY/, 'status shows it no more');

    local $ENV{FAKE_NODE_EXIT_storage_pool_detach} = 3;
    ($rc, $out) = $cli->($mac, 'pool-detach', 'lab', 'ata-SSD2');
    is($rc, 3, 'a node refusal: exit 3');
    ($rc, $out) = $cli->($mac, 'status');
    unlike($out, qr/NO REDUNDANCY/, 'and no note');
}

done_testing;
