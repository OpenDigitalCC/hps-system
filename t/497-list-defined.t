#!/usr/bin/env perl
# A stored definition with no machine behind it is shown by list: for a tenant in its own list, marked `defined` in the STATE column
# (text and --json), only its own; for the operator behind `list --defined`, so the readers of the plain list (the browser) see what they saw.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
TenantFixture::alloc($f, 'acme', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'beta', mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
for my $w ([ 'acme-live', 'acme', 1 ], [ 'acme-old', 'acme', 0 ], [ 'beta-web', 'beta', 1 ], [ 'beta-old', 'beta', 0 ], [ 'loose', undef, 0 ]) {
    StorageFixture::write_def($f, TenantFixture::odef($w->[0], $w->[1]));
    $wl->run('create', $w->[0]) if $w->[2];
}
sub cli { my ($bin, @a) = @_; return TenantFixture::run_cli($tmp, $bin, [@a]) }
sub names { my ($out) = @_; return [ map { $_->{name} } @{ decode_json($out)->{workloads} } ] }
sub row { my ($out, $n) = @_; my ($r) = grep { $_->{name} eq $n } @{ decode_json($out)->{workloads} }; return $r }

# the tenant's list: its machines and its definitions with no machine, never another's
{
    my ($rc, $out, $err) = cli('hps-tenant', 'acme', 'list', '--json');
    is($rc, 0, 'tenant list --json') or diag $err;
    is_deeply(names($out), [ 'acme-live', 'acme-old' ], 'the machine and the definition with no machine, none of beta\'s or the unowned');
    is(row($out, 'acme-old')->{state}, 'defined', 'the definition: state defined');
    is(row($out, 'acme-live')->{state}, 'created', 'the machine: state created');
    is(row($out, 'acme-old')->{tenant}, 'acme', 'carrying the tenant');
    ($rc, $out, $err) = cli('hps-tenant', 'acme', 'list');
    like($out, qr/^acme-old\s+defined\s/m, 'text: the STATE column says defined');
    like($out, qr/^acme-live\s+created\s/m, 'text: and created for the machine');
    unlike($out, qr/beta-|loose/, 'text: nothing of another owner');
    ($rc, $out, $err) = cli('hps-tenant', 'beta', 'list', '--json');
    is_deeply(names($out), [ 'beta-old', 'beta-web' ], 'beta sees its own');
}

# the operator's plain list is as it was; --defined adds the definitions
{
    my ($rc, $out) = cli('hps-workload', 'list', '--json');
    is_deeply(names($out), [ 'acme-live', 'beta-web' ], 'the plain list: machines only');
    ($rc, $out) = cli('hps-workload', 'list', '--defined', '--json');
    is_deeply(names($out), [ 'acme-live', 'acme-old', 'beta-old', 'beta-web', 'loose' ], '--defined: the definitions too, sorted');
    is(row($out, 'loose')->{state}, 'defined', 'state defined');
    is(row($out, 'loose')->{tenant}, undef, 'a definition with no owner has none');
    ($rc, $out) = cli('hps-workload', 'list', '--defined', '--tenant', 'acme', '--json');
    is_deeply(names($out), [ 'acme-live', 'acme-old' ], '--defined --tenant: the tenant\'s only');
    ($rc, $out) = cli('hps-workload', 'list', '--defined');
    like($out, qr/^loose\s+\S+\s+defined\s/m, 'text: the STATE column');
    ($rc, my $o2, my $err) = cli('hps-workload', 'status', '--defined');
    isnt($rc, 0, '--defined is for list only');
}

done_testing;
