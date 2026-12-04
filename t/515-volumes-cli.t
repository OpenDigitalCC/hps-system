#!/usr/bin/env perl
# The volumes verbs on the command lines: hps-workload volumes (text, --json, --no-probe, --tenant, usage) and hps-tenant <t> volumes (own
# volumes only, no host, usage). A node that answers nothing usable shows each leg as missing; --no-probe calls no node.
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
sub tcli { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub op { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
sub tdefine { my ($t, $name, $def) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name ], stdin => $js->encode($def)) }

TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'beta', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
is($rc, 0, 'define web') or diag $err;
($rc, $out, $err) = tdefine('beta', 'theirs', TenantFixture::tdef('theirs'));
is($rc, 0, 'define theirs') or diag $err;
$wl->run('create', 'web');
$wl->run('create', 'theirs');
unlink "$tmp/args";

($rc, $out, $err) = op('volumes', '--no-probe');
is($rc, 0, 'operator volumes --no-probe: exit 0') or diag $err;
like($out, qr/^web\/web-vm\/root\s+10G\s+1\s+unknown\s+sch-001: not-probed/m, 'lists web with its leg and host, not probed');
like($out, qr/^theirs\/theirs-vm\/root\b/m, 'and the other tenant\'s volume (the operator sees all)');
is(scalar(@{[ TenantFixture::calls($tmp) ]}), 0, '--no-probe called no node');

($rc, $out, $err) = op('volumes', '--no-probe', '--json');
my $j = eval { decode_json($out) };
is($rc, 0, '--json: exit 0');
is_deeply([ map { $_->{owner_text} } @{ $j->{volumes} } ], [ 'theirs/theirs-vm/root', 'web/web-vm/root' ], 'json carries the volumes by owner');

($rc, $out, $err) = op('volumes', '--no-probe', '--tenant', 'acme');
like($out, qr/web-vm\/root/, '--tenant acme: its volume');
unlike($out, qr/theirs/, 'and not the other tenant\'s');

($rc, $out, $err) = op('volumes');
is($rc, 0, 'with a probe: exit 0');
like($out, qr/sch-001: missing/, 'a node that lists nothing usable shows the leg as missing');
ok((grep { /storage-zvol-list/ } TenantFixture::calls($tmp)), 'and storage-zvol-list was called');
is(scalar(grep { !/storage-zvol-list/ } TenantFixture::calls($tmp)), 0, 'nothing else was');

($rc, $out, $err) = op('list', '--no-probe');
is($rc, 2, '--no-probe is only for volumes: usage');
($rc, $out, $err) = op('volumes', '--project', 'x');
is($rc, 2, 'volumes takes no --project: usage');

#--- the tenant path
($rc, $out, $err) = tcli('acme', 'volumes', '--no-probe');
is($rc, 0, 'tenant volumes: exit 0') or diag $err;
like($out, qr/^web\/web-vm\/root\s+10G\s+1\s+unknown\s+not-probed/m, 'its own volume, the state of the copy');
unlike($out, qr/theirs|sch-00|lab\/enc/, 'no other tenant\'s volume, no host, no dataset');
($rc, $out, $err) = tcli('acme', 'volumes', '--json', '--no-probe');
$j = eval { decode_json($out) };
is_deeply([ map { "$_->{workload}/$_->{machine}/$_->{disk}" } @{ $j->{volumes} } ], ['web/web-vm/root'], 'json: own volumes only');
is_deeply([ sort keys %{ $j->{volumes}[0]{legs}[0] } ], ['state'], 'a copy shows its state only');
($rc, $out, $err) = tcli('acme', 'volumes', 'web');
is($rc, 2, 'volumes takes no workload: usage');
($rc, $out, $err) = tcli('nobody', 'volumes');
is($rc, 0, 'a tenant with none: exit 0');
like($out, qr/no volumes/, 'says so');

done_testing;
