#!/usr/bin/env perl
# hps-storage <host> controller show|release (HPS::Storage controller-show and controller-release):
# the calls built, every argument refusal tried both ways, a vendor tool with no checksum refused
# before any node is called, and what the registry and the log record. The node script's own
# checks are in scripts/tests/test_p3_530_storage_controller.bats. The "vendor tool" is a few bytes
# the test makes; no byte of HPE's package is used.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Vendor;

$StorageFixture::NOW = time;
my $mac = $StorageFixture::MAC;
sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }

my $res = tempdir(CLEANUP => 1);
my $bytes = "pretend ssacli package\n";
my $sum = sha256_hex($bytes);
my $name = 'ssacli-6.60-8.0_amd64.deb';
my $vendor = HPS::Vendor->new(resources => $res);
mkdir "$res/vendor"; mkdir "$res/vendor/hpe";
open(my $fh, '>', "$res/vendor/hpe/$name") or die; print $fh $bytes; close $fh;

sub fresh {
    my $f = StorageFixture::setup();
    $f->{st} = $f->{mk}->(vendor => $vendor, ips_url => 'http://192.0.2.1');
    return $f;
}

# --- no checksum: refused before the node is called
{
    my $f = fresh();
    my $e = err_of(sub { $f->{st}->run('controller-show') });
    is($e->kind, 'refused', 'a vendor tool without a .sha256 is refused');
    like($e->message, qr/no checksum file/, '... for that reason');
    is(scalar($f->{ce}->calls), 0, '... and no node was called');
}
open($fh, '>', "$res/vendor/hpe/$name.sha256") or die; print $fh "$sum  $name\n"; close $fh;

# --- show
{
    my $f = fresh();
    my $p = $f->{st}->plan('controller-show');
    is(scalar @$p, 1, 'show: one node call');
    is($p->[0]{script}, 'storage-controller', 'the script');
    is_deeply($p->[0]{args}, [ 'show', '--tool-url', "http://192.0.2.1/vendor/hpe/$name", '--tool-sha256', $sum ],
        'its arguments: the action, the boot server URL of the file and its checksum, nothing else');
    my $r = $f->{st}->run('controller-show');
    ok($r->{ok}, 'run ok');
    is($f->{reg}->host_exists($mac, 'storage_last') ? 1 : 0, 0, 'a read leaves no storage_last record');
}

# --- release
{
    my $f = fresh();
    my %ok = (slot => 0, drives => '1I:1:1,1I:1:2', confirm => '1I:1:2,1I:1:1');
    my $p = $f->{st}->plan('controller-release', %ok);
    is_deeply($p->[0]{args}, [ 'release', '--tool-url', "http://192.0.2.1/vendor/hpe/$name", '--tool-sha256', $sum,
        '--slot', 0, '--drives', '1I:1:1,1I:1:2', '--confirm-drives', '1I:1:1,1I:1:2' ],
        'release: no --apply unless asked; the confirmation is the same two drives');
    $p = $f->{st}->plan('controller-release', %ok, apply => 1);
    is($p->[0]{args}[-1], '--apply', 'release with apply: --apply is the last argument');
    $p = $f->{st}->plan('controller-release', %ok, drives => '1i:1:1,1I:1:2', confirm => '1I:1:1,1i:1:2');
    is($p->[0]{args}[8], '1I:1:1,1I:1:2', 'drive addresses go to the node upper-case');

    my $r = $f->{st}->run('controller-release', %ok);
    ok($r->{ok}, 'a plan-only release runs');
    is($f->{reg}->host_exists($mac, 'storage_last') ? 1 : 0, 0, '... and records nothing as done');
    is(scalar(grep { /APPLIED/ } @{ $f->{log} }), 0, '... and logs no application');

    $r = $f->{st}->run('controller-release', %ok, apply => 1);
    ok($r->{ok}, 'an applied release runs');
    my $last = JSON::PP::decode_json($f->{reg}->host_get($mac, "storage_last"));
    is($last->{op}, 'controller-release', 'storage_last names the op');
    is(scalar(grep { /notice controller-release APPLIED on \Q$mac\E by .*: slot 0, drives 1I:1:1,1I:1:2/ } @{ $f->{log} }), 1,
        'the application is logged once, with the host, who and the drives');

    my @bad = (
        [ 'no slot',               { slot => undef },                         qr/needs --slot/ ],
        [ 'slot not a number',     { slot => 'x' },                           qr/needs --slot/ ],
        [ 'one drive',             { drives => '1I:1:1', confirm => '1I:1:1' }, qr/exactly two drives/ ],
        [ 'three drives',          { drives => '1I:1:1,1I:1:2,1I:1:3', confirm => '1I:1:1,1I:1:2,1I:1:3' }, qr/exactly two drives/ ],
        [ 'same drive twice',      { drives => '1I:1:1,1i:1:1', confirm => '1I:1:1,1I:1:1' }, qr/same drive/ ],
        [ 'a word for a drive',    { drives => 'all,1I:1:2', confirm => 'all,1I:1:2' }, qr/not an address/ ],
        [ 'a drive with a ;',      { drives => '1I:1:1;id,1I:1:2', confirm => '1I:1:1;id,1I:1:2' }, qr/not an address/ ],
        [ 'another drive confirmed', { confirm => '1I:1:1,1I:1:3' },          qr/does not name exactly/ ],
        [ 'one drive confirmed',   { confirm => '1I:1:1' },                    qr/does not name exactly/ ],
        [ 'no confirmation',       { confirm => undef },                       qr/needs --drives A,B and --confirm-drives/ ],
    );
    for my $b (@bad) {
        my ($what, $over, $re) = @$b;
        my %a = (%ok, %$over);
        delete $a{$_} for grep { !defined $a{$_} } keys %a;
        my $e = err_of(sub { $f->{st}->plan('controller-release', %a) });
        ok($e && $e->message =~ $re, "refused: $what") or diag($e ? $e->message : 'accepted');
    }
    my @calls = $f->{ce}->calls;
    is(scalar(@calls), 2, 'the refusals sent nothing: only the two runs above called the node');
}

# --- an unassigned host is not released
{
    my $f = fresh();
    $f->{reg}->host_set($mac, 'STATE', 'HELD');
    my $e = err_of(sub { $f->{st}->plan('controller-release', slot => 0, drives => '1I:1:1,1I:1:2', confirm => '1I:1:1,1I:1:2') });
    like($e->message, qr/not assigned/, 'release on a held host is refused');
    ok($f->{st}->plan('controller-show'), 'a read is not');
}

# --- the node refuses: the run fails with the node's reason
{
    my $f = StorageFixture::setup(ce => { rc => { 'storage-controller' => 3 }, err => { 'storage-controller' => "[storage-controller] refused: array A holds 3 drives\n" } });
    $f->{st} = $f->{mk}->(vendor => $vendor, ips_url => 'http://192.0.2.1');
    my $e = err_of(sub { $f->{st}->run('controller-release', slot => 0, drives => '1I:1:1,1I:1:2', confirm => '1I:1:1,1I:1:2', apply => 1) });
    is($e->kind, 'refused', 'a node refusal is a refusal');
    like($e->message, qr/array A holds 3 drives/, '... with the node\'s reason');
    is(scalar(grep { /APPLIED/ } @{ $f->{log} }), 0, '... and nothing is logged as applied');
}

done_testing;
