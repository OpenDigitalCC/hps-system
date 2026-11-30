#!/usr/bin/env perl
# bin/hps-tenant with labels (docs/TENANTS.md, "Labels"): the verb `labels` (what the allocation lets the tenant ask
# for, one on each line), define with needs as the command line shows it (placed where the need is met, the refusals
# and their texts, show-definition and the key), and that nothing a tenant sees names a host or a label of one.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
TenantFixture::add_compute($f, 'ca', 'cb');
$f->{reg}->host_set($StorageFixture::MAC, 'IP', '192.0.2.11');
$f->{reg}->host_set($TenantFixture::MAC2, 'IP', '192.0.2.12');
my $js = JSON::PP->new->canonical;
my @DISK = (disk_hosts => [ 'sch-001', 'sch-002' ]);
my @ALLOC = (mem_mib => 8192, vcpus => 8, disk_gib => 500, workloads => 20);

sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub tdefine {
    my ($t, $name, $def, @flags) = @_;
    return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => ref $def ? $js->encode($def) : $def);
}
sub def_of { return decode_json(TenantFixture::slurp($wl->definition_path($_[0]))) }
sub stored { return -e $wl->definition_path($_[0]) ? 1 : 0 }
sub needing { my ($name, @n) = @_; my $d = TenantFixture::tdef($name); $d->{needs} = [@n]; return $d }
my $LEAK = qr/(?<![A-Za-z0-9-])(?:ca|cb|sch-00\d|tch-001)(?![A-Za-z0-9-])|5254000000|192\.0\.2\.|iqn\.|"pool"|\blab\b|portal|managed|location=rack/;
my $SEEN = '';
sub seen { $SEEN .= join('', map { $_ // '' } @_); return }

TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK, labels => [ 'gpu', 'zone=1' ]);
TenantFixture::alloc($f, 'beta', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK, labels => ['nvme']);
TenantFixture::alloc($f, 'bare', hosts => [ 'ca', 'cb' ], @ALLOC, @DISK);
$f->{reg}->host_set(TenantFixture::mac_of($f, 'ca'), 'labels', [ 'nvme', 'location=rack-a' ]);
$f->{reg}->host_set(TenantFixture::mac_of($f, 'cb'), 'labels', [ 'zone=1', 'location=rack-b' ]);
$f->{reg}->host_set(TenantFixture::mac_of($f, 'cb'), 'labels_audit', ['gpu']);

#--- hps-tenant <tenant> labels
{
    my ($rc, $out, $err) = tenant('acme', 'labels');
    is($rc, 0, 'labels exits 0') or diag $err;
    is($out, "gpu\nzone=1\n", 'the allocation\'s labels, one on each line');
    is($err, '', 'nothing on stderr');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'labels', '--json');
    is_deeply(decode_json($out), { tenant => 'acme', labels => [ 'gpu', 'zone=1' ] }, 'labels --json');
    seen($out, $err);
    ($rc, $out, $err) = tenant('beta', 'labels');
    is($out, "nvme\n", 'another tenant sees its own');
    ($rc, $out, $err) = tenant('bare', 'labels');
    is($rc, 0, 'an allocation with none: exits 0');
    is($out, '', 'and prints nothing');
    ($rc, $out, $err) = tenant('bare', 'labels', '--json');
    is_deeply(decode_json($out), { tenant => 'bare', labels => [] }, 'labels --json with none');
    ($rc, $out, $err) = tenant('nobody', 'labels');
    is($rc, 3, 'a tenant with no allocation: refused (3)');
    is($err, "hps-tenant: tenant nobody has no allocation: the HPS operator sets one\n", 'with one line');
    is($out, '', 'nothing on stdout');
    ($rc, $out, $err) = tenant('acme', 'labels', 'extra');
    is($rc, 2, 'labels takes no name: usage (2)');
    ($rc, $out, $err) = tenant('acme', 'labels', '--force');
    is($rc, 2, 'an option it does not take: usage (2)');
    $f->{reg}->cluster_set('lab', 'tenant_allocation_broken', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001', single_copy => 1, labels => ['NO'] });
    ($rc, $out, $err) = tenant('broken', 'labels');
    is($rc, 3, 'a stored allocation that is not readable: refused (3)');
    unlike($out . $err, $LEAK, 'with no host in it');
    $f->{reg}->cluster_unset('lab', 'tenant_allocation_broken');
    ($rc, $out, $err) = tenant('acme', 'list');
    seen($out, $err);
}

#--- define with needs: placed where the need is met
{
    my ($rc, $out, $err) = tdefine('acme', 'web', needing('web', 'gpu'));
    is($rc, 0, 'define with a need exits 0') or diag $err;
    is($out, "define ok: workload web defined (VMs: web-vm)\n", 'the same one short line');
    is($err, '', 'nothing on stderr');
    seen($out, $err);
    is(def_of('web')->{vms}[0]{compute_host}, 'cb', 'placed on the host that carries gpu (from the audit)');
    is_deeply(def_of('web')->{needs}, ['gpu'], 'the stored definition keeps the key');
    ($rc, $out, $err) = tdefine('acme', 'api', needing('api', 'zone=1'));
    is(def_of('api')->{vms}[0]{compute_host}, 'cb', 'a need that only cb meets (from the operator): cb again, though ca has no machine of the tenant');
    seen($out, $err);
    ($rc, $out, $err) = tdefine('acme', 'plain', TenantFixture::tdef('plain'));
    is(def_of('plain')->{vms}[0]{compute_host}, 'ca', 'a definition without needs: the plain choice (the host with fewest of the tenant\'s machines)');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'show-definition', 'web');
    is($rc, 0, 'show-definition exits 0');
    is_deeply(decode_json($out)->{needs}, ['gpu'], 'show-definition shows needs');
    unlike($out, qr/compute_host|legs/, 'and no host');
    my ($round) = tdefine('acme', 'web', $out, '--replace', '--dry-run');
    is($round, 0, 'what show-definition shows can be sent back');
    seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'show-definition', 'plain');
    ok(!exists decode_json($out)->{needs}, 'a definition without needs shows none');
    seen($out, $err);
    ($rc, $out, $err) = tdefine('acme', 'web', needing('web', 'gpu'), '--replace', '--dry-run', '--json');
    is($rc, 0, 'define --dry-run --json exits 0');
    is_deeply(decode_json($out)->{vms}, ['web-vm'], 'with the VMs');
    unlike($out, $LEAK, 'and no host');
    seen($out, $err);
}

#--- the refusals
{
    my ($rc, $out, $err) = tdefine('acme', 'big', needing('big', 'nvme'));
    is($rc, 3, 'a need the allocation does not list: refused (3)');
    is($err, "hps-tenant: define big: label nvme is not in the allocation\n", 'with the one line');
    is($out, '', 'nothing on stdout');
    ok(!stored('big'), 'nothing is stored');
    seen($out, $err);
    ($rc, $out, $err) = tdefine('bare', 'big', needing('big', 'gpu'));
    is($rc, 3, 'an allocation with no labels: refused (3)');
    is($err, "hps-tenant: define big: label gpu is not in the allocation\n", 'with the same line');
    seen($out, $err);
    # listed, but no host carries it
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'cb'), 'labels_audit');
    ($rc, $out, $err) = tdefine('acme', 'big', needing('big', 'gpu'));
    is($rc, 3, 'no host carries the need: refused (3)');
    is($err, "hps-tenant: define big: no machine with gpu has room now; the HPS operator has the detail\n", 'the tenant is told only that');
    is($out, '', 'nothing on stdout');
    ok(!stored('big'), 'nothing is stored');
    seen($out, $err);
    $f->{reg}->host_set(TenantFixture::mac_of($f, 'cb'), 'labels_audit', ['gpu']);
    for my $case ([ 'an empty list', [] ], [ 'a string', 'gpu' ], [ 'a bad label', ['GPU'] ], [ 'a duplicate', [ 'gpu', 'gpu' ] ], [ 'a number', [5] ]) {
        my $y = TenantFixture::tdef('big');
        $y->{needs} = $case->[1];
        ($rc, $out, $err) = tdefine('acme', 'big', $y);
        is($rc, 3, "needs $case->[0]: refused (3)");
        like($err, qr/^hps-tenant: define big: needs /, "needs $case->[0]: says so");
        seen($out, $err);
    }
    my $q = needing('big', 'gpu');
    $q->{needs_x} = 1;
    ($rc, $out, $err) = tdefine('acme', 'big', $q);
    like($err, qr/needs_x is not available to a tenant/, 'a key that is not on the allow list is still refused');
    seen($out, $err);
}

#--- nothing names a host
{
    my ($rc, $out, $err);
    ($rc, $out, $err) = tenant('acme', 'list'); seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'create', 'web'); seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'status', 'web', '--json'); seen($out, $err);
    ($rc, $out, $err) = tenant('acme', 'destroy', 'web', '--forget'); seen($out, $err);
    unlike($SEEN, $LEAK, 'in everything every verb printed, no host, MAC, address, pool, iqn or label of a host');
    like($SEEN, qr/web/, 'and the output was not empty');
    like($SEEN, qr/gpu/, 'the tenant\'s own labels are shown');
}

done_testing;
