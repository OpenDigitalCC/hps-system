#!/usr/bin/env perl
# The snapshot verbs on the hps-workload command line: usage errors (2), a machine that is not stopped (3, nothing run on a node), an unknown
# workload (4), snapshots with none (0), and the --json form. The node side of take and put-back is t/516-snapshot.t.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;
sub op { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
my ($rc) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'web' ], stdin => $js->encode(TenantFixture::tdef('web')));
is($rc, 0, 'define web');
$wl->run('create', 'web');
unlink "$tmp/args";

my ($out, $err);
($rc, $out, $err) = op('snapshots', 'web', '--no-probe');
is($rc, 0, 'snapshots with none: exit 0') or diag $err;
like($out, qr/no snapshots/, '... says so');
($rc, $out, $err) = op('snapshots', 'web', '--no-probe', '--json');
my $j = eval { decode_json($out) } || { snapshots => [1] };
is_deeply([ $rc, scalar @{ $j->{snapshots} } ], [ 0, 0 ], "--json: an empty list");
($rc, $out, $err) = op('snapshot', 'web', 'web-vm', 'root', 'one', '--dry-run');
is($rc, 3, 'a machine that is not stopped: refused (3)');
like($err, qr/only while its machine is stopped/, '... with the reason');
is(scalar(@{[ TenantFixture::calls($tmp) ]}), 0, '... no node was called');
($rc, $out, $err) = op('snapshot', 'nosuch', 'web-vm', 'root', 'one');
is($rc, 4, 'an unknown workload: not found (4)') or diag $err;
($rc) = op('snapshot', 'web', 'web-vm', 'root');
is($rc, 2, 'snapshot without a name: usage');
($rc) = op('snapshot', 'web', 'web-vm', 'root', 'one', '--destroy-later');
is($rc, 2, '--destroy-later is only for put-back: usage');
($rc) = op('put-back', 'web', 'web-vm', 'root', 'one', '--no-probe');
is($rc, 2, '--no-probe is only for snapshots: usage');
($rc) = op('snapshots', 'web', 'web-vm');
is($rc, 2, 'snapshots with a machine and no disk: usage');
($rc) = op('snapshots', 'web', '--dry-run');
is($rc, 2, 'snapshots takes no --dry-run: usage');
($rc, $out, $err) = op('put-back', 'web', 'web-vm', 'root', 'one', '--dry-run');
is($rc, 3, 'put-back of a machine that is not stopped: refused (3)');
($rc) = op('list', '--with-snapshots');
is($rc, 2, '--with-snapshots is only for destroy and drop-disk: usage');
($rc) = op('start', 'web', '--with-snapshots');
is($rc, 2, '... not for start either');
($rc, $out, $err) = op('destroy', 'web', '--with-snapshots', '--dry-run');
is($rc, 0, 'destroy --with-snapshots --dry-run is accepted') or diag $err;
($rc, $out, $err) = op('help');
like($err . $out, qr/snapshot-delete <name> <vm> <disk> <snapshot>/, 'the usage text names the verbs');
done_testing;
