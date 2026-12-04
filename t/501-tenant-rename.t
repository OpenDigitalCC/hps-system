#!/usr/bin/env perl
# D2 on the tenant path: hps-tenant <t> rename <workload> <new>. Only the tenant's own workload; the dry run changes nothing; a name that is taken
# is "not available" and says nothing of whose; the tenant's definition keeps its owner label under the new name; the output says that disks, MACs
# and address are kept and what a guest that is named by DHCP does.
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
sub tdefine { my ($t, $name, $def, @flags) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => $js->encode($def)) }
sub tcli { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub def_of { return decode_json(TenantFixture::slurp($wl->definition_path($_[0]))) }

TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'beta', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
is($rc, 0, 'define web') or diag $err;
($rc, $out, $err) = tdefine('beta', 'theirs', TenantFixture::tdef('theirs'));
is($rc, 0, 'define theirs (another tenant)') or diag $err;
$wl->run('create', 'web');
$ENV{FAKE_VM_STATE} = 'shut off';
my $rec = sub { $f->{reg}->cluster_get_json('lab', "workload_$_[0]") };

($rc, $out, $err) = tcli('acme', 'rename', 'web', 'shop', '--dry-run');
is($rc, 0, 'dry run: accepted') or diag $err;
like($out, qr/Dry run: rename web to shop; nothing is changed/, 'says it is a dry run');
like($out, qr/machine web-vm is now shop-vm/, 'and names the new machine');
like($out, qr/disks, the MAC addresses and the address are kept/, 'and what is kept');
like($out, qr/takes its name from DHCP has the new one at its next boot/, 'and what a guest named by DHCP does');
ok(-f $wl->definition_path('web') && !-e $wl->definition_path('shop'), 'a dry run stores nothing');

# not the tenant's, not there, a name that is taken: the same kind of answer
($rc, $out, $err) = tcli('acme', 'rename', 'theirs', 'shop');
is($rc, 3, 'another tenant\'s workload: refused');
like($err, qr/no workload theirs of tenant acme/, 'as a workload that does not exist is');
($rc, $out, $err) = tcli('acme', 'rename', 'nosuch', 'shop');
is($rc, 3, 'a workload that does not exist: refused');
like($err, qr/no workload nosuch of tenant acme/, 'the same words');
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'theirs');
is($rc, 3, 'a name another tenant has: refused');
like($err, qr/'theirs' is not available/, 'not available');
unlike($err, qr/tenant beta|record|definition|reservation/, 'and nothing of whose');
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'Bad_Name');
is($rc, 2, 'an invalid name is usage');
($rc, $out, $err) = tcli('acme', 'rename', 'web');
is($rc, 2, 'one name is usage');
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'web');
is($rc, 2, 'the same name is usage');
ok($rec->('web') && !$f->{reg}->cluster_exists('lab', 'workload_shop'), 'nothing changed');

# running: refused with the reason
$ENV{FAKE_VM_STATE} = 'running';
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'shop');
is($rc, 3, 'a machine that runs: refused');
like($err, qr/'running' on its host|is not stopped/, 'says it');
$ENV{FAKE_VM_STATE} = 'shut off';

# the rename
my $before = $rec->('web')->{vms}{'web-vm'};
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'shop');
is($rc, 0, 'the rename') or diag "$out\n$err";
like($out, qr/rename ok: workload web is now shop/, 'says so');
my $d = def_of('shop');
is($d->{name}, 'shop', 'the definition has the new name');
is($d->{tenant}, 'acme', 'and keeps its owner');
is($d->{vms}[0]{name}, 'shop-vm', 'the machine is named after it');
ok(!-e $wl->definition_path('web'), 'the old definition is gone');
my $v = $rec->('shop')->{vms}{'shop-vm'};
is_deeply($v->{macs}, $before->{macs}, 'the MACs are kept');
is_deeply($v->{disks}{root}{legs}, $before->{disks}{root}{legs}, 'the volumes are those that were made (the legs are as they were)');
($rc, $out, $err) = tcli('acme', 'status', 'shop');
is($rc, 0, 'status finds it under the new name') or diag $err;
($rc, $out, $err) = tcli('acme', 'status', 'web');
is($rc, 3, 'and not under the old');
($rc, $out, $err) = tcli('acme', 'list', '--json');
like($out, qr/"shop"/, 'list shows the new name');
unlike($out, qr/"web"/, 'and not the old');

# json
($rc, $out, $err) = tcli('acme', 'rename', 'shop', 'shop2', '--json', '--dry-run');
is($rc, 0, 'json dry run') or diag $err;
my $j = decode_json($out);
is_deeply([ @$j{qw(workload to verb)} ], [ qw(shop shop2 rename) ], 'json: from, to, verb');
is_deeply($j->{vms}, { 'shop-vm' => 'shop2-vm' }, 'json: the machines');

# usage
($rc, $out, $err) = tcli('acme', 'rename', 'web', 'x', '--forget');
is($rc, 2, '--forget is not for rename');

done_testing;
