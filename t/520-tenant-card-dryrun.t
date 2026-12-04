#!/usr/bin/env perl
# F19 (lab proof 12): the tenant's dry run of a live card edit showed no probe lines (node_lines: [] in --json) where the operator's did.
# The dry run asks the node the read-only probe; the tenant's answer shows what it found (VM-NIC-CARD, VM-NIC-XPATH, VM-NIC-PROBE), with no host.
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
sub tdefine { my ($name, $def, @flags) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', $name, @flags ], stdin => $js->encode($def)) }

TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => [ 'mgmt', 'db' ], host => 'sch-001');
my ($rc, $out, $err) = tdefine('web', TenantFixture::tdef('web'));
is($rc, 0, 'define web') or diag $err;
$wl->run('create', 'web');
$wl->run('start', 'web');
$ENV{FAKE_VM_STATE} = 'running';
my $moved = TenantFixture::tdef('web', nets => ['db']);

($rc, $out, $err) = tdefine('web', $moved, '--replace', '--dry-run');
is($rc, 0, 'dry run of a live card edit: accepted') or diag $err;
like($out, qr/^  node: VM-NIC-CARD web-vm \S+ domiflist=\S+ master=br-mgmt /m, 'the answer shows the card the node found') or diag $out;
like($out, qr/^  node: VM-NIC-XPATH web-vm \S+ 1 line\(s\), quotes double$/m, 'and how its XML read') or diag $out;
unlike($out . $err, qr/\bca\b|sch-00|node \S+:/, 'with no host');

($rc, $out, $err) = tdefine('web', $moved, '--replace', '--dry-run', '--json');
is($rc, 0, 'as JSON') or diag $err;
my $j = decode_json($out);
ok(scalar(grep { /^VM-NIC-CARD / } @{ $j->{node_lines} }), 'node_lines holds the probe lines') or diag $out;
ok(!scalar(grep { /\bca\b|sch-00/ } @{ $j->{node_lines} }), 'and no host');

# `status` shows what waits for the next start, by field, with no host (the node here reports no dominfo, so the figures are the record's)
($rc, $out, $err) = tdefine('web', TenantFixture::tdef('web', mem => 3072), '--replace');
is($rc, 0, 'a memory edit of a running machine: accepted') or diag $err;
($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web' ]);
like($out, qr/^    waits for next start: memory \d+ -> 3072 \(from the record: the node does not report it\)$/m, 'tenant status: one line per field, running -> defined') or diag $out . $err;
unlike($out . $err, qr/\bca\b|sch-00/, 'with no host');
($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web', '--json' ]);
my $s = decode_json($out);
is($s->{vms}[0]{waits_for_next_start}[0]{field}, 'memory', '--json: the field') or diag $out;
is($s->{vms}[0]{waits_for_next_start}[0]{defined}, 3072, 'and its defined value');

done_testing;
