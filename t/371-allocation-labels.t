#!/usr/bin/env perl
# The labels of an allocation (docs/TENANTS.md, "Labels"): the labels a tenant may ask for in the needs of a
# definition. HPS::Allocation normalise and labels(), bin/hps-tenant-admin set, show and list, hps-workload capacity
# (the host table and the tenant table), and that an allocation without labels is as it was.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Capacity;
use HPS::Labels;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $reg = $f->{reg};

sub admin { return TenantFixture::run_cli($tmp, 'hps-tenant-admin', [@_]) }
my @base = ('--mem-mib', 4096, '--vcpus', 4, '--disk-gib', 100, '--workloads', 3, '--net', 'mgmt', '--host', 'sch-001', '--single-copy');
sub rec { return $reg->cluster_get_json('lab', "tenant_allocation_$_[0]") }
sub bad { my ($in) = @_; my $e = eval { HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'h', single_copy => 1, %$in }); 1 } ? undef : $@; return $e ? $e->message : undef }

#--- the module
{
    my $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'h', single_copy => 1, labels => [ 'location=rack-a', 'gpu' ] });
    is_deeply($a->{labels}, [ 'gpu', 'location=rack-a' ], 'labels are kept, sorted');
    is_deeply([ HPS::Allocation::labels($a) ], [ 'gpu', 'location=rack-a' ], 'labels(): the list');
    $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'h', single_copy => 1 });
    ok(!exists $a->{labels}, 'without labels: no key');
    is_deeply([ HPS::Allocation::labels($a) ], [], 'labels(): none');
    is_deeply([ HPS::Allocation::labels(undef) ], [], 'labels(): no allocation, none');
    is_deeply([ HPS::Allocation::labels({ labels => 'gpu' }) ], [], 'labels(): a value that is not a list, none');
    $a = HPS::Allocation::normalise({ mem_mib => 1024, vcpus => 2, disk_gib => 10, workloads => 1, nets => ['mgmt'], host => 'h', single_copy => 1, labels => [] });
    ok(!exists $a->{labels}, 'an empty list is the same as none');
    my %case = (
        'not a list'        => [ { labels => 'gpu' }, qr/labels must be a list of labels/ ],
        'an object'         => [ { labels => { gpu => 1 } }, qr/labels must be a list of labels/ ],
        'a bad name'        => [ { labels => ['GPU'] }, qr/not a label/ ],
        'a bad value'       => [ { labels => ['gpu=A'] }, qr/not a label/ ],
        'an empty string'   => [ { labels => [''] }, qr/not a label/ ],
        'a number'          => [ { labels => [5] }, qr/not a label/ ],
        'a list in a list'  => [ { labels => [ ['gpu'] ] }, qr/not a label/ ],
        'a duplicate'       => [ { labels => [ 'gpu', 'gpu' ] }, qr/the label 'gpu' is given twice/ ],
        'a trailing newline' => [ { labels => ["gpu\n"] }, qr/not a label/ ],
    );
    for my $w (sort keys %case) { like(bad($case{$w}[0]), $case{$w}[1], "refused: $w") }
    is(bad({ labels => [ 'gpu', 'gpu=a100' ] }), undef, 'a name and a name=value of it are two labels');
    # an allocation stored with a label that is not valid is not readable, never read as one without
    $reg->cluster_set('lab', 'tenant_allocation_broken', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 3, nets => ['mgmt'], host => 'sch-001', single_copy => 1, labels => ['NO'] });
    my $e = eval { HPS::Allocation::get($reg, 'lab', 'broken'); 1 } ? undef : $@;
    like($e && $e->message, qr/the allocation of tenant broken is not readable/, 'a stored allocation with a bad label refuses every check');
    $reg->cluster_unset('lab', 'tenant_allocation_broken');
}

#--- set, show, list
{
    my ($rc, $out, $err) = admin('set', 'acme', @base, '--label', 'location=rack-a', '--label', 'gpu');
    is($rc, 0, 'set with two --label exits 0') or diag $err;
    like($out, qr/^  labels     gpu, location=rack-a$/m, 'set shows the labels, sorted');
    is_deeply(rec('acme')->{labels}, [ 'gpu', 'location=rack-a' ], 'the stored allocation holds them');
    ($rc, $out) = admin('show', 'acme');
    like($out, qr/^  labels     gpu, location=rack-a$/m, 'show lists them');
    ($rc, $out) = admin('show', 'acme', '--json');
    is_deeply(decode_json($out)->{allocation}{labels}, [ 'gpu', 'location=rack-a' ], 'show --json');
    ($rc, $out) = admin('list');
    like($out, qr/^tenant acme\n(?:.*\n)*?  labels     gpu, location=rack-a$/m, 'list shows them');
    ($rc, $out) = admin('list', '--json');
    is_deeply(decode_json($out)->{allocations}[0]{allocation}{labels}, [ 'gpu', 'location=rack-a' ], 'list --json');

    ($rc, $out, $err) = admin('set', 'plain', @base);
    is($rc, 0, 'set without --label exits 0') or diag $err;
    unlike($out, qr/labels/, 'and shows no labels line');
    ok(!exists rec('plain')->{labels}, 'and stores none');
    ($rc, $out) = admin('list');
    like($out, qr/^tenant plain\n(?:(?!tenant ).*\n)*\z/m, 'list: the one without labels has no line for them');

    # set replaces the whole allocation, labels too
    ($rc, $out) = admin('set', 'acme', @base, '--label', 'nvme');
    is_deeply(rec('acme')->{labels}, ['nvme'], 'set replaces the labels');
    ($rc, $out) = admin('set', 'acme', @base);
    ok(!exists rec('acme')->{labels}, 'a set without --label removes them');

    # refusals
    ($rc, $out, $err) = admin('set', 'acme', @base, '--label', 'Bad');
    is($rc, 3, 'a label that is not valid: refused (3)');
    like($err, qr/not a label/, 'and says so');
    ($rc, $out, $err) = admin('set', 'acme', @base, '--label', 'gpu', '--label', 'gpu');
    is($rc, 3, 'a label twice: refused (3)');
    like($err, qr/'gpu' is given twice/, 'and says so');
    ok(!exists rec('acme')->{labels}, 'a refused set changes nothing');
    ($rc, $out, $err) = admin('show', 'acme', '--label', 'gpu');
    is($rc, 2, '--label is only for set');
    like($err, qr/--label/, 'and says so');
}

#--- hps-workload capacity
{
    admin('set', 'acme', @base, '--label', 'gpu', '--label', 'location=rack-a');
    my $wl2 = $f->{wl}->(limits_probe => sub { return ({ mem_mib => 8192, cpus => 4 }, undef) }, pool_probe => sub { return (102400, undef) });
    StorageFixture::write_def($f, TenantFixture::odef('w1', 'acme', mem => 1024, vcpus => 2, disk => '10G'));
    my $r = HPS::Capacity::report($wl2);
    is_deeply($r->{hosts}[0]{labels}, [], 'the host table: a host without labels has an empty list');
    my $mac = $StorageFixture::MAC;
    $reg->host_set($mac, 'labels_audit', ['gpu']);
    $reg->host_set($mac, 'labels', [ 'location=rack-a', 'gpu' ]);
    $r = HPS::Capacity::report($wl2);
    is_deeply($r->{hosts}[0]{labels}, [ 'gpu', 'location=rack-a' ], 'the host table carries the host\'s labels (both sets, each once)');
    my $text = HPS::Capacity::render($r);
    like($text, qr/^  HOST\s+WORKLOADS\s+MEM-LIMIT\s+MEM-COMMITTED\s+MEM-REMAINING\s+GUEST-CPUS\s+VCPUS-COMMITTED\s+RATIO\s+LABELS$/m, 'the text has the LABELS column');
    like($text, qr/^  sch-001\s+1\s+8192\s+1024\s+7168\s+4\s+2\s+0\.5\s+gpu,location=rack-a$/m, 'and the host\'s labels in its row');
    like($text, qr/^  TOTAL\s+/m, 'the total row is there');
    my ($t) = grep { $_->{tenant} eq 'acme' } @{ $r->{tenants} };
    is_deeply($t->{allocation}{labels}, [ 'gpu', 'location=rack-a' ], 'the tenant table: the allocation carries them (json)');
    like($text, qr/^  TENANT\s+.*\bOVER\s+LABELS$/m, 'the tenant table has the LABELS column');
    like($text, qr/^  acme\s+.*\s+gpu,location=rack-a$/m, 'and the tenant\'s labels');
    like($text, qr/^  plain\s+.*\s+-$/m, 'a tenant without labels shows -');
    # nothing has labels: the old tables
    $reg->host_unset($mac, 'labels');
    $reg->host_unset($mac, 'labels_audit');
    admin('set', 'acme', @base);
    $text = HPS::Capacity::render(HPS::Capacity::report($wl2));
    like($text, qr/^  HOST\s+WORKLOADS\s+MEM-LIMIT\s+MEM-COMMITTED\s+MEM-REMAINING\s+GUEST-CPUS\s+VCPUS-COMMITTED\s+RATIO$/m, 'no host has labels: no LABELS column');
    unlike($text, qr/LABELS/, 'and none in the tenant table either');
    my ($rc, $out) = TenantFixture::run_cli($tmp, 'hps-workload', ['capacity', '--json']);
    is($rc, 0, 'hps-workload capacity --json exits 0') or diag $out;
    ok(exists decode_json($out)->{hosts}[0]{labels}, 'the json host row has its labels');
}

done_testing;
