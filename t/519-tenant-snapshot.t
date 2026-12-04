#!/usr/bin/env perl
# The snapshot verbs on the tenant path: hps-tenant <t> snapshot, snapshots, snapshot-delete and put-back, on the tenant's own STOPPED machines only,
# through the same ownership check as rename; no host, dataset or node word in anything the tenant reads; destroy and drop-disk name the snapshots that
# would go. The node side is the shim of StorageFixture (one snapshot list per dataset); the module is t/516-snapshot.t's.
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
sub tdefine { my ($t, $name, $def) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name ], stdin => $js->encode($def)) }
sub tcli { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
my $nohost = qr/sch-0|lab\/enc|storage-zvol|iqn|\bca\b|\bcb\b/;

TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
TenantFixture::alloc($f, 'beta', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
my ($rc, $out, $err) = tdefine('acme', 'web', TenantFixture::tdef('web'));
is($rc, 0, 'define web') or diag $err;
($rc) = tdefine('beta', 'theirs', TenantFixture::tdef('theirs'));
is($rc, 0, 'define theirs');
$wl->run('create', 'web');
$wl->run('create', 'theirs');
$wl->run('start', $_) for qw(web theirs);
$ENV{FAKE_VM_STATE} = 'running';

# a machine that runs is refused with the reason
($rc, $out, $err) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one');
is($rc, 3, 'a machine that runs: refused');
like($err, qr/only while its machine is stopped/, 'with the reason');
unlike($err, $nohost, 'and no host');
$wl->run('stop', $_) for qw(web theirs);
$ENV{FAKE_VM_STATE} = 'shut off';

# the record says stopped but the node says the guest runs: refused, and the host that said so is not named
$ENV{FAKE_VM_STATE} = 'running';
($rc, $out, $err) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one');
is($rc, 3, 'the node says it runs: refused');
like($err, qr/^hps-tenant: snapshot web: a host says VM web-vm is 'running'/, 'the host is not named');
$ENV{FAKE_VM_STATE} = 'shut off';

# the dry run changes nothing and says what would be done
unlink "$tmp/args";
($rc, $out, $err) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one', '--dry-run');
is($rc, 0, 'dry run: accepted') or diag $err;
like($out, qr/Dry run: would snapshot web-vm\/root as one.*nothing is changed/, 'says what it would do');
unlike($out, $nohost, 'no host or volume');
ok(!(grep { /storage-zvol-snapshot take/ } TenantFixture::calls($tmp)), 'a dry run took nothing');
ok(!$f->{reg}->cluster_exists('lab', 'workloadsnap_web'), '... and wrote no record');

# take
($rc, $out, $err) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one');
is($rc, 0, 'snapshot: exit 0') or diag $err;
like($out, qr/snapshot ok: workload web, snapshot web-vm\/root as one/, 'says so');
unlike($out, $nohost, 'no host or volume');
ok((grep { /storage-zvol-snapshot \S+ take / } TenantFixture::calls($tmp)) || (grep { /storage-zvol-snapshot/ } TenantFixture::calls($tmp)), 'the node was asked');
my $sr = $f->{reg}->cluster_get_json('lab', 'workloadsnap_web');
is($sr->{tenant}, 'acme', 'the record is the tenant\'s');
($rc, $out, $err) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one');
is($rc, 3, 'the same name again: refused');
like($err, qr/exists already/, '... saying so');

# list: own snapshots, no host
($rc, $out, $err) = tcli('acme', 'snapshots', 'web');
is($rc, 0, 'snapshots: exit 0') or diag $err;
like($out, qr/web-vm\s+root\s+one\s+complete/, 'lists it');
like($out, qr/counted against the allocation/, 'and says it counts against the allocation');
unlike($out, $nohost, 'no host or volume');
($rc, $out, $err) = tcli('acme', 'snapshots', 'web', '--json', '--no-probe');
my $j = eval { decode_json($out) } // {};
is_deeply([ map { $_->{name} } @{ $j->{snapshots} // [] } ], ['one'], '--json: the snapshot');
unlike($out, $nohost, '--json: no host or volume');
($rc, $out, $err) = tcli('acme', 'snapshots', 'web', 'web-vm');
is($rc, 2, 'a machine and no disk: usage');

# status names it
($rc, $out, $err) = tcli('acme', 'status', 'web');
like($out, qr/snapshot root\@one: complete/, 'status names the snapshot');
unlike($out, $nohost, '... with no host');

# the other tenant's workload is the one refusal
for my $v ([ 'snapshot', 'theirs', 'theirs-vm', 'root', 'x' ], [ 'snapshots', 'theirs' ], [ 'snapshot-delete', 'theirs', 'theirs-vm', 'root', 'x' ], [ 'put-back', 'theirs', 'theirs-vm', 'root', 'x' ], [ 'snapshot', 'nosuch', 'a-vm', 'root', 'x' ]) {
    ($rc, $out, $err) = tcli('acme', @$v);
    is($rc, 3, "$v->[0] of a workload that is not the tenant's: refused");
    like($err, qr/no workload \Q$v->[1]\E of tenant acme/, '... as one that does not exist');
}

# put-back: later snapshots named and refused; the flag
tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'two');
tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'three');
($rc, $out, $err) = tcli('acme', 'put-back', 'web', 'web-vm', 'root', 'one');
is($rc, 3, 'put-back past later snapshots: refused');
like($err, qr/later snapshot\(s\) two, three/, 'naming them');
like($err, qr/--destroy-later/, 'and the flag');
unlike($err, $nohost, 'no host');
($rc, $out, $err) = tcli('acme', 'put-back', 'web', 'web-vm', 'root', 'one', '--destroy-later', '--dry-run');
is($rc, 0, 'dry run with the flag') or diag $err;
like($out, qr/would put web-vm\/root back to snapshot one and destroy the later snapshot\(s\) two, three/, 'says what it would destroy');
($rc, $out, $err) = tcli('acme', 'put-back', 'web', 'web-vm', 'root', 'one', '--destroy-later');
is($rc, 0, 'put-back --destroy-later: exit 0') or diag $err;
like($out, qr/put-back ok/, 'says so');
$sr = $f->{reg}->cluster_get_json('lab', 'workloadsnap_web');
is_deeply([ map { $_->{name} } @{ $sr->{snapshots} } ], ['one'], 'the later snapshots are gone from the record');
($rc) = tcli('acme', 'put-back', 'web', 'web-vm', 'root', 'one', '--no-probe');
is($rc, 2, '--no-probe is not for put-back');
($rc) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root', 'one', '--destroy-later');
is($rc, 2, '--destroy-later is only for put-back');
($rc) = tcli('acme', 'snapshot', 'web', 'web-vm', 'root');
is($rc, 2, 'a name is needed');

# destroy and drop-disk: the snapshots that would go are named
($rc, $out, $err) = tcli('acme', 'destroy', 'web');
is($rc, 3, 'destroy with a snapshot: refused');
like($err, qr/it has snapshots web-vm\/root\@one.*snapshot-delete web <machine> <disk> <snapshot>/, 'naming it and the way out');
unlike($err, $nohost, 'no host');
ok($wl->record('web'), 'the workload is still there');

# delete, then destroy
($rc, $out, $err) = tcli('acme', 'snapshot-delete', 'web', 'web-vm', 'root', 'one', '--dry-run');
is($rc, 0, 'delete dry run') or diag $err;
like($out, qr/would delete snapshot one of web-vm\/root/, 'says what it would do');
ok($f->{reg}->cluster_exists('lab', 'workloadsnap_web'), '... and changed nothing');
($rc, $out, $err) = tcli('acme', 'snapshot-delete', 'web', 'web-vm', 'root', 'one');
is($rc, 0, 'delete: exit 0') or diag $err;
ok(!$f->{reg}->cluster_exists('lab', 'workloadsnap_web'), '... the record is gone');
($rc, $out, $err) = tcli('acme', 'destroy', 'web');
is($rc, 0, 'destroy after the delete: runs') or diag $err;

($rc, $out, $err) = tcli('acme', 'help');
($rc, $out, $err) = tcli('acme', 'nosuchverb');
like($err, qr/snapshot, snapshots, snapshot-delete, put-back/, 'the unknown-verb message lists the verbs');
done_testing;
