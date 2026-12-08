#!/usr/bin/env perl
# hps-storage <to-host> adopt-pool --from <from-host> (HPS::Storage::Adopt): the cluster VM of a disk host
# takes over the pool of its bare machine. Each refusal is tried and writes nothing (registry, keysafe,
# node calls); the order of the steps; the force flag only after the checks; the rerun after a failure
# between each pair of writes; the key in no argument, log line or plan; the way back. The node script's
# own checks are in scripts/tests/test_storage_pool_adopt.bats.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use File::Find ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Storage::Adopt;

$StorageFixture::NOW = 1_800_000_000;

my ($BARE, $BSL, $VM, $OTHER) = ($StorageFixture::MAC, '525400000010', '525400000020', '525400000030');
my $EXPORT_IQN = 'iqn.2026-11.hps.lab:sch-001:t0-app-root';

# A fake ctrl-exec that answers pings (alive => {mac => 1}) and tells a hook what the world looked like
# at each call.
package FakeCEPing {
    our @ISA = ('FakeCE');
    sub new { my ($c, %o) = @_; my $s = FakeCE::new($c, %o); $s->{alive} = $o{alive} || {}; $s->{pings} = []; $s->{hook} = $o{hook}; return $s }
    sub ping { my ($s, $mac) = @_; push @{ $s->{pings} }, $mac; return $s->{alive}{$mac} ? 1 : 0 }
    sub call { my ($s, %c) = @_; $s->{hook}->(%c) if $s->{hook}; return FakeCE::call($s, %c) }
}

# A registry that dies at its Nth write once armed.
package FailReg {
    our @ISA = ('HPS::Registry');
    our ($at, $count) = (0, 0);
    sub host_set   { my $s = shift; die "injected failure\n" if $at && ++$count == $at; return $s->SUPER::host_set(@_) }
    sub host_unset { my $s = shift; die "injected failure\n" if $at && ++$count == $at; return $s->SUPER::host_unset(@_) }
}

# A keysafe whose copy fails once when armed.
package FailKeysafe {
    our @ISA = ('HPS::Keysafe');
    our $fail = 0;
    sub copy_key { my $s = shift; if ($fail) { $fail = 0; die HPS::Keysafe::Error->new('failed', "injected key copy failure") } return $s->SUPER::copy_key(@_) }
}

package main;

# The copy to the other disk hosts of a new key (the BSL host of the world) is not under test here.
sub mkks { return HPS::Keysafe->new(registry => $_[0], state_sync => sub { }) }

sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }

# world(%o): the bare machine (the fixture host, a pool lab up, one export, a key), its bootstrap host, the
# cluster VM, a workload with legs on the bare host. {adopt} gives a fresh adopter on fresh objects.
sub world {
    my %o = @_;
    my $f = StorageFixture::setup();
    my $reg0 = $f->{reg};
    my $base = $f->{base};
    $f->{ks} = mkks($reg0);
    $reg0->cluster_set('lab', 'network_cidr', '10.0.0.0/24');
    unless ($o{no_storage_net}) {
        $reg0->cluster_set('lab', 'network_storage_vlan41_subnet', '10.41.0.0/24');
        $reg0->cluster_set('lab', 'network_storage_vlan41_gateway', '10.41.0.1');
    }
    my %h = (
        $BARE => { IP => '10.0.0.11', HOSTNAME => 'sch-001', TYPE => 'SCH', ctrl_exec_paired_at => 1_790_000_000, STATE => 'ASSIGNED' },
        $BSL  => { IP => '10.0.0.12', HOSTNAME => 'bsl-1', TYPE => 'BSL', STATE => 'UNMANAGED', ctrl_exec_paired_at => 1_790_000_001 },
        $VM   => { IP => '10.0.0.13', HOSTNAME => 'vm-1', TYPE => 'SCH', STATE => 'NETWORK_BOOT', ctrl_exec_paired_at => 1_790_000_002, bootstrap_host => $BSL },
        $OTHER=> { IP => '10.0.0.14', HOSTNAME => 'vm-2', TYPE => 'SCH', STATE => 'NETWORK_BOOT', ctrl_exec_paired_at => 1_790_000_003 },
    );
    for my $m (sort keys %h) {
        $reg0->host_set($m, 'NETMASK', '255.255.255.0');
        $reg0->host_set($m, $_, $h{$m}{$_}) for sort keys %{ $h{$m} };
    }
    $reg0->host_set($BSL, 'macs', [ { mac => '52:54:00:00:00:01', ifname => 'eno1' } ]) unless $o{no_nic_link};
    $reg0->host_set($BSL, 'cluster_vm', { registry_mac => $VM, nic_mac => '52:54:00:00:00:20', memory_mib => 4096, vcpus => 2, bridge => 'br-prov', disks => ['ata-D1'] });
    $reg0->host_set($BARE, 'storage_pool', 'lab');
    $reg0->host_set($BARE, 'storage_state', $o{from_state} // 'up');
    $reg0->host_set($BARE, 'storage_exports', [ { zvol => 'lab/enc/vm/t0-app-root', iqn => $EXPORT_IQN, initiator => 'iqn.2026-11.hps.lab:cmp-1:init', portal => '10.41.0.11' } ]);
    $reg0->host_set($BARE, 'storage_redundancy', { state => 'none', pool => 'lab', detached => 'ata-D2', by => 'op', at => '2026-12-01 10:00:00 UTC' }) if $o{redundancy};
    $f->{ks}->get_or_create_key($BARE, 'enc') unless $o{no_key};
    $reg0->cluster_set('lab', 'workload_t0', { state => 'running', vms => [ { name => 't0-app', host => 'cmp-1',
        disks => [ { name => 'root', legs => [ { host => 'sch-001', pool => 'lab' }, { host => 'nas', iqn => 'iqn.2026-01.lab.nas:x', portal => '192.0.2.50' } ] } ] },
        { name => 't0-db', host => 'cmp-1', disks => [ { name => 'root', legs => [ { host => 'cmp-1', pool => 'lab' }, { host => 'sch-001', iqn => $EXPORT_IQN, portal => '10.41.0.11', managed => JSON::PP::true } ] } ] } ] });
    $reg0->cluster_set('lab', 'workloadkept_t0', { workload => 't0', disks => [ { vm => 't0-app', disk => 'data', legs => [ { host => $BARE, pool => 'lab', dataset => 'lab/enc/vm/t0-app-data' } ] } ] });
    StorageFixture::write_def($f, StorageFixture::base_def());
    $f->{alive} = { $VM => 1, $BSL => 1, $BARE => 0, $OTHER => 1, %{ $o{alive} || {} } };
    return $f;
}

# adopter($f, %o): a fresh runner, registry, keysafe and Adopt over the world's files.
sub adopter {
    my ($f, %o) = @_;
    my $reg = ($o{failreg} ? 'FailReg' : 'HPS::Registry')->new(config_base => $f->{base}, system_registry => "$f->{base}/system.db");
    my $ks = ($o{failks} ? 'FailKeysafe' : 'HPS::Keysafe')->new(registry => $reg, state_sync => sub { });
    my @log;
    my $ce = FakeCEPing->new(alive => $f->{alive}, %{ $o{ce} || {} }, hook => $o{hook});
    my $ad;
    my $mk = sub {
        my $host = shift;
        return HPS::Storage->new(host => $host, registry => $reg, keysafe => $ks, runner => $ce,
            logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $StorageFixture::NOW }, sleep => sub { });
    };
    $ad = HPS::Storage::Adopt->new(registry => $reg, keysafe => $ks, runner => $ce, logger => sub { push @log, "$_[0] $_[1]" },
        now => sub { $StorageFixture::NOW }, storage => $mk);
    return { ad => $ad, reg => $reg, ks => $ks, ce => $ce, log => \@log, mk => $mk };
}

# The registry and keysafe as files: every host key (not UPDATED), and the keysafe tree with sizes.
sub snapshot {
    my ($f, $with_last) = @_;
    my $reg = HPS::Registry->new(config_base => $f->{base}, system_registry => "$f->{base}/system.db");
    my %s;
    for my $m ($reg->host_list_all) {
        for my $k ($reg->host_list($m)) {
            next if $k eq 'UPDATED';
            $s{"$m/$k"} = $reg->host_get($m, $k);
        }
    }
    my $ksd = "$f->{base}/clusters/lab/keysafe";
    File::Find::find({ no_chdir => 1, wanted => sub { $s{"keysafe:$File::Find::name"} = -d $_ ? 'd' : -s $_ } }, $ksd) if -d $ksd;
    $s{"keysafe:$ksd"} = 'd' if -d $ksd;
    $s{'cluster:' . $_} = $reg->cluster_get('lab', $_) for $reg->cluster_list('lab');
    return \%s;
}

sub hexkey { my ($f, $mac) = @_; return unpack('H*', $f->{ks}->get_or_create_key($mac, 'enc')) }

sub run_adopt { my ($a, %o) = @_; return $a->{ad}->adopt(from => $o{from} // $BARE, to => $o{to} // $VM, apply => $o{apply} // 0) }

# --- the dry run: the full plan, nothing changed, no node script called
{
    my $f = world(redundancy => 1);
    my $before = snapshot($f);
    my $a = adopter($f);
    my $r = run_adopt($a);
    ok($r->{dry_run}, 'a dry run says so');
    is($r->{mode}, 'new', 'a first adopt');
    is($r->{direction}, 'forward', 'to the cluster VM');
    is($r->{pool}, 'lab', 'the pool');
    is(scalar($a->{ce}->calls), 0, 'no node call: the pings are the only questions asked');
    is_deeply($a->{ce}->{pings}, [ $VM, $BARE ], 'it asked whether the VM answers and whether the bare host still does');
    is_deeply(snapshot($f), $before, 'the registry and the keysafe are as they were');
    my @nc = map { join(' ', $_->{script}, @{ $_->{args} }) } @{ $r->{node_calls} };
    is($nc[0], 'storage-pool-adopt lab --force-foreign', 'the plan names the one forced import');
    is($nc[1], 'storage-pool-import lab', 'then the up path');
    like($nc[2], qr{\Adataset-unlock lab/enc\z}, 'its unlock');
    like($nc[3], qr{\Aiscsi-export lab/enc/vm/t0-app-root --iqn \Q$EXPORT_IQN\E --initiator \S+ --portal 10\.41\.0\.13\z}, 'its export, the portal of the VM on the same storage network');
    is($r->{exports}[0]{portal_was}, '10.41.0.11', 'the old portal is kept in the plan');
    ok((grep { /keysafe: copy the 'enc' key of host \Q$BARE\E to host \Q$VM\E/ } @{ $r->{steps} }), 'the key copy is a step');
    ok((grep { /\Q$VM\E: storage_pool = lab/ } @{ $r->{steps} }), 'the pool record is a step');
    ok((grep { /\Q$VM\E: storage_redundancy = \{/ } @{ $r->{steps} }), 'the redundancy note is a step');
    ok((grep { /\Q$BARE\E: storage_adopted_by = \Q$VM\E/ } @{ $r->{steps} }), 'the marker on the bare host is a step');
    my $aff = $r->{affected};
    my %rec = map { ($_->{record} . ' ' . $_->{path}) => $_ } @{ $aff->{legs} };
    ok($rec{'cluster key workload_t0 /vms/0/disks/0/legs/0'}, 'a leg of a workload that names the bare host by name');
    is_deeply($rec{'cluster key workload_t0 /vms/0/disks/0/legs/0'}{stale}, ['host'], 'its host is stale');
    my $remote = $rec{'cluster key workload_t0 /vms/1/disks/0/legs/1'};
    is_deeply($remote->{stale}, [ 'host', 'portal', 'iqn-names-the-old-host' ], 'a remote leg: host, portal and the name inside the IQN');
    is($remote->{portal}, '10.41.0.11', 'the portal as stored');
    ok($rec{'cluster key workloadkept_t0 /disks/0/legs/0'}, 'a kept disk named by MAC');
    ok((grep { $_->{record} =~ /\Adefinition workloads\/t0\.json/ } @{ $aff->{legs} }), 'the stored definition');
    ok(!(grep { $_->{host} && $_->{host} eq 'nas' } @{ $aff->{legs} }), 'a leg on another host that is not the export is not listed');
    is_deeply($aff->{exports}[0]{stale}, ['portal'], 'the export: its portal goes stale');
    like($aff->{note}, qr/renames no host/, 'says what is not done');
    my $hex = hexkey($f, $BARE);
    unlike(JSON::PP->new->canonical->encode($r), qr/\Q$hex\E/, 'the plan carries no key');
}

# --- refusals: named, exit 3 (kind refused), nothing written, no node script called
sub refused {
    my ($name, $setup, $want, %o) = @_;
    my $f = world(%{ $o{world} || {} });
    $setup->($f) if $setup;
    my $before = snapshot($f);
    my $a = adopter($f, %{ $o{adopter} || {} });
    my $e = err_of(sub { run_adopt($a, %{ $o{run} || {} }) });
    ok($e, "$name: refused");
    is($e && $e->kind, 'refused', "$name: kind refused (exit 3)");
    like($e ? $e->message : '', qr/\Aadopt-pool refused \(\Q$want\E\):/, "$name: names the refusal $want");
    is(scalar(grep { $_->{script} } $a->{ce}->calls), 0, "$name: no node script called");
    is_deeply(snapshot($f), $before, "$name: nothing written (registry, keysafe)");
    return $e;
}
refused('same host', undef, 'same-host', run => { to => $BARE });
refused('no pool on the from host', sub { $_[0]{reg}->host_unset($BARE, 'storage_pool') }, 'from-no-pool');
refused('no state on the from host', sub { $_[0]{reg}->host_unset($BARE, 'storage_state') }, 'from-no-state');
refused('no key for the from host', undef, 'from-no-key', world => { no_key => 1 });
refused('to host has a pool', sub { $_[0]{reg}->host_set($VM, 'storage_pool', 'lab') }, 'to-has-pool');
refused('to host has a key of its own', sub { $_[0]{ks}->get_or_create_key($VM, 'enc') }, 'to-has-key');
refused('to host has a key and not the key of the from host', sub {
    my $f = shift;
    $f->{reg}->host_set($VM, 'storage_pool', 'lab');
    $f->{ks}->get_or_create_key($VM, 'enc');
    $f->{reg}->host_set($VM, 'storage_last', { op => 'adopt-pool', ok => 0, from => $BARE, at => 'x' });
}, 'to-has-key');
refused('no link: the VM names no bootstrap host', sub { $_[0]{reg}->host_unset($VM, 'bootstrap_host') }, 'not-same-machine');
refused('the bootstrap host does not name the VM', sub { $_[0]{reg}->host_set($BSL, 'cluster_vm', { registry_mac => $OTHER }) }, 'not-same-machine');
refused('the bootstrap host is not a BSL', sub { $_[0]{reg}->host_set($BSL, 'TYPE', 'SCH') }, 'not-same-machine');
refused('the bootstrap host is another machine', undef, 'not-same-machine', world => { no_nic_link => 1 });
refused('the bootstrap host is another machine whose NICs do not list the bare host', sub { $_[0]{reg}->host_set($BSL, 'macs', [ { mac => '52:54:00:00:09:09' } ]) }, 'not-same-machine');
refused('the VM is not paired', sub { $_[0]{reg}->host_unset($VM, 'ctrl_exec_paired_at') }, 'to-not-paired');
refused('the agent of the VM does not answer', undef, 'to-agent-silent', world => { alive => { $VM => 0 } });
refused('the bare host is up and answers', undef, 'from-pool-active', world => { alive => { $BARE => 1 } });
refused('the pool is already adopted by the VM', sub {
    my $f = shift; $f->{reg}->host_set($BARE, 'storage_adopted_by', $VM); $f->{reg}->host_set($VM, 'storage_adopted_from', $BARE);
}, 'already-adopted');
refused('the pool is already adopted by another host', sub { $_[0]{reg}->host_set($BARE, 'storage_adopted_by', $OTHER) }, 'already-adopted');
refused('the from host took its pool from another', sub { $_[0]{reg}->host_set($BARE, 'storage_adopted_from', $OTHER) }, 'already-adopted');
refused('the VM carries a marker of another move', sub { $_[0]{reg}->host_set($VM, 'storage_adopted_by', $OTHER) }, 'already-adopted');
refused('the VM has no address for the portal', sub { $_[0]{reg}->host_unset($VM, 'IP') }, 'to-no-address', world => { no_storage_net => 1 });
refused('the VM has no storage address (not an SCH)', sub { $_[0]{reg}->host_set($VM, 'TYPE', 'DRH') }, 'to-no-storage-address');
{
    my $e = err_of(sub { my $f = world(); my $a = adopter($f); run_adopt($a, to => 'no-such-host') });
    is($e && $e->kind, 'notfound', 'an unknown host: notfound (exit 4)');
}

# --- the refusal after the node answered: a pool imported on the VM that no adopt of this pool began
{
    my $f = world();
    my $before = snapshot($f);
    my $a = adopter($f, ce => { rc => { 'storage-pool-adopt' => 3 }, out => { 'storage-pool-adopt' => "POOL-ADOPT lab already-imported-here\n" } });
    my $e = err_of(sub { run_adopt($a, apply => 1) });
    like($e ? $e->message : '', qr/\Aadopt-pool refused \(to-pool-imported\)/, 'a pool imported here already is refused');
    is_deeply(snapshot($f), $before, 'and the record is as it was (the journal is put back); no key copied');
}

# --- the apply: the order, the flag, the records
my %done;
{
    my $f = world(redundancy => 1);
    my @seen;
    my $a;
    $a = adopter($f, hook => sub {
        my %c = @_;
        my $reg = HPS::Registry->new(config_base => $f->{base}, system_registry => "$f->{base}/system.db");
        my $ks = mkks($reg);
        push @seen, { script => $c{script}, args => [ @{ $c{args} } ], key => $ks->has_key($VM, 'enc') ? 1 : 0,
            pool => $reg->host_exists($VM, 'storage_pool') ? 1 : 0, by => $reg->host_exists($BARE, 'storage_adopted_by') ? 1 : 0,
            from => $reg->host_exists($VM, 'storage_adopted_from') ? 1 : 0, event => scalar(grep { /HPS-EVENT/ } @{ $a->{log} }) };
    }, ce => { out => { 'storage-pool-adopt' => "POOL-ADOPT lab listed state=ONLINE last-host-name=sch-001 last-host-id=0badcafe\nPOOL-ADOPT lab imported forced zfs-asked-force=yes\n" } });
    my $r = run_adopt($a, apply => 1);
    ok($r->{applied}, 'applied');
    is_deeply([ map { $_->{script} } @seen ], [qw(storage-pool-adopt storage-pool-import dataset-unlock iscsi-export)], 'the node calls, in order: the adopt, then the ordinary up');
    is_deeply($seen[0]{args}, [ 'lab', '--force-foreign' ], 'the adopt: pool and the force flag, nothing else');
    is_deeply([ @{$seen[0]}{qw(key pool by from event)} ], [ 0, 0, 0, 0, 0 ], 'before the import: no key, no pool, no marker, no event');
    is_deeply([ @{$seen[1]}{qw(key pool by from event)} ], [ 1, 1, 1, 1, 1 ], 'before up: key copied, pool recorded, both markers, the event written');
    my $reg = $a->{reg};
    is($reg->host_get($VM, 'storage_pool'), 'lab', 'the VM records the pool');
    is($reg->host_get($VM, 'storage_state'), 'up', 'and, after up, its state');
    my $ex = $reg->host_get_json($VM, 'storage_exports');
    is_deeply($ex, [ { zvol => 'lab/enc/vm/t0-app-root', iqn => $EXPORT_IQN, initiator => 'iqn.2026-11.hps.lab:cmp-1:init', portal => '10.41.0.13' } ], 'the exports with the VM\'s storage address');
    is($reg->host_get_json($VM, 'storage_redundancy')->{detached}, 'ata-D2', 'the redundancy note moved');
    is($reg->host_get($BARE, 'storage_adopted_by'), $VM, 'the bare record is marked');
    is($reg->host_get($VM, 'storage_adopted_from'), $BARE, 'the VM record is marked');
    is($reg->host_get($BARE, 'storage_pool'), 'lab', 'the bare record keeps its pool');
    is($reg->host_get($BARE, 'storage_state'), 'up', 'its state');
    is(scalar(@{ $reg->host_get_json($BARE, 'storage_exports') }), 1, 'and its exports');
    ok($f->{ks}->has_key($BARE, 'enc'), 'and its key');
    ok($f->{ks}->same_key($BARE, $VM, 'enc'), 'the VM holds the same key');
    my @ev = grep { /HPS-EVENT/ } @{ $a->{log} };
    is(scalar @ev, 1, 'one HPS-EVENT line');
    like($ev[0], qr/HPS-EVENT pri=notice kind=storage subject=vm-1 state=done adopt-pool pool lab of host sch-001/, 'its words');
    my @unlock = grep { $_->{script} eq 'dataset-unlock' } $a->{ce}->calls;
    my $doc = decode_json($unlock[0]{input});
    is($doc->{key_hex}, hexkey($f, $BARE), 'the unlock carries the pool key, by the confidential input of up');
    is($unlock[0]{mac}, $VM, 'to the VM');
    # the key is in no argument, log line, step text, result (but the one input)
    my $hex = hexkey($f, $BARE);
    my @argv = map { join(' ', @{ $_->{args} }) } $a->{ce}->calls;
    is(scalar(grep { index($_, $hex) >= 0 } @argv), 0, 'the key is in no recorded argument');
    is(scalar(grep { index($_, $hex) >= 0 } @{ $a->{log} }), 0, 'in no log line');
    my $res = JSON::PP->new->canonical->allow_blessed->encode({ %$r });
    is(index($res, $hex), -1, 'in nothing the verb returns');
    %done = (f => $f);
}

# --- the force flag: the node script takes it, the verb gives it only after the checks (none of the refusals above called a node script)
{
    my $f = world();
    my $a = adopter($f);
    run_adopt($a, apply => 1);
    my @adopt = grep { $_->{script} eq 'storage-pool-adopt' } $a->{ce}->calls;
    is(scalar @adopt, 1, 'one call of the adopt script');
    is($adopt[0]{args}[1], '--force-foreign', 'with the flag');
    is(scalar(grep { grep { $_ eq '-f' } @{ $_->{args} } } $a->{ce}->calls), 0, 'no call anywhere carries -f');
}

# --- a failure of the node step: nothing but the journal is written, and the rerun completes
{
    my $f = world();
    my $a = adopter($f, ce => { rc => { 'storage-pool-adopt' => 3 }, out => { 'storage-pool-adopt' => "POOL-ADOPT lab force-needed zfs-asked-force=yes\n" }, err => { 'storage-pool-adopt' => "refused: ZFS asks for force\n" } });
    my $e = err_of(sub { run_adopt($a, apply => 1) });
    is($e && $e->kind, 'refused', 'the node refused: exit 3');
    like($e ? $e->message : '', qr/step 1 storage-pool-adopt exited 3 \(POOL-ADOPT lab force-needed/, 'and says what it said');
    ok(!$f->{ks}->has_key($VM, 'enc'), 'no key copied');
    ok(!$f->{reg}->host_exists($VM, 'storage_pool'), 'no pool recorded');
    my $last = $f->{reg}->host_get_json($VM, 'storage_last');
    is_deeply([ @$last{qw(op ok from rc)} ], [ 'adopt-pool', 0, $BARE, 3 ], 'the journal says an adopt of this pool is unfinished');
    my $b = adopter($f);
    my $r = run_adopt($b, apply => 1);
    is($r->{mode}, 'resume', 'the rerun is a resume');
    ok($f->{ks}->same_key($BARE, $VM, 'enc'), 'and completes it');
    is($f->{reg}->host_get($VM, 'storage_state'), 'up', 'up');
}

# --- a rerun after a failure between each pair of writes completes it, to the state an uninterrupted run leaves
sub final_state {
    my $s = snapshot($_[0]);
    delete $s->{$_} for grep { m{/storage_last\z} || /\Akeysafe:/ || m{/storage_(?:up|down)_at\z} } keys %$s;
    $s->{$_} = 'key' for map { "keysafe-has-$_" } grep { $_[0]{ks}->has_key($_, 'enc') } ($BARE, $VM);
    return $s;
}
sub prep {
    my $dir = shift;
    my $f = world();
    return ($f, $BARE, $VM) if $dir eq 'forward';
    run_adopt(adopter($f), apply => 1);
    $f->{alive} = { %{ $f->{alive} }, $VM => 0, $BARE => 1 };
    return ($f, $VM, $BARE);
}
foreach my $dir (qw(forward reverse)) {
    my $clean;
    {
        my ($f, $from, $to) = prep($dir);
        run_adopt(adopter($f), apply => 1, from => $from, to => $to);
        $clean = final_state($f);
    }
    my ($failed_runs, %modes) = (0);
    for my $at (1 .. 40) {
        my ($f, $from, $to) = prep($dir);
        local ($FailReg::at, $FailReg::count) = ($at, 0);
        my $e = err_of(sub { run_adopt(adopter($f, failreg => 1), apply => 1, from => $from, to => $to) });
        last unless $e;    # past the last write
        $failed_runs++;
        like("$e", qr/injected failure/, "$dir: write $at failed");
        $FailReg::at = 0;
        my $again = err_of(sub { run_adopt(adopter($f), apply => 1, from => $from, to => $to) });
        if ($again) {
            # the failure was in up, after both markers: the adopt is done, up finishes it
            like($again->message, qr/adopt-pool refused \(already-adopted\)/, "$dir: write $at: the adopt itself is done, a second adopt is refused");
            my $reg = HPS::Registry->new(config_base => $f->{base}, system_registry => "$f->{base}/system.db");
            HPS::Storage->new(host => $to, registry => $reg, keysafe => mkks($reg), runner => FakeCEPing->new(alive => $f->{alive}),
                logger => sub { }, now => sub { $StorageFixture::NOW })->run('up');
            $modes{up}++;
        }
        else { $modes{rerun}++ }
        is_deeply(final_state($f), $clean, "$dir: after a failure at write $at the state is that of an uninterrupted run");
    }
    cmp_ok($failed_runs, '>=', 6, "$dir: failures were tried at $failed_runs points");
    ok($modes{rerun} && $modes{up}, "$dir: both a rerun of the adopt and the up after a failure in up were met");
}

# --- the failure of the key copy: the rerun completes
{
    my $f = world();
    $FailKeysafe::fail = 1;
    my $e = err_of(sub { run_adopt(adopter($f, failks => 1), apply => 1) });
    like($e ? $e->message : '', qr/injected key copy failure/, 'the key copy failed');
    ok(!$f->{reg}->host_exists($VM, 'storage_pool'), 'nothing recorded yet');
    my $b = adopter($f, ce => { rc => { 'storage-pool-adopt' => 3 }, out => { 'storage-pool-adopt' => "POOL-ADOPT lab already-imported-here\n" } });
    my $r = run_adopt($b, apply => 1);
    ok($r->{imported_before}, 'the rerun meets the pool imported by the first run and goes on');
    ok($f->{ks}->same_key($BARE, $VM, 'enc'), 'the key is copied');
    is($f->{reg}->host_get($VM, 'storage_adopted_from'), $BARE, 'and the adopt is complete');
}

# --- a failure of up after the markers: a second adopt is refused, up completes it
{
    my $f = world();
    my $a = adopter($f, ce => { rc => { 'iscsi-export' => 1 } });
    my $e = err_of(sub { run_adopt($a, apply => 1) });
    like($e ? $e->message : '', qr/up: step 3\/3 iscsi-export exited 1/, 'up failed on its export');
    my $again = err_of(sub { run_adopt(adopter($f), apply => 1) });
    like($again ? $again->message : '', qr/adopt-pool refused \(already-adopted\).*hps-storage \Q$VM\E up/, 'a second adopt is refused and says to run up');
}

# --- the way back, with the marker rule relaxed for exactly the reverse pair
{
    my $f = world(redundancy => 1);
    run_adopt(adopter($f), apply => 1);
    $f->{alive} = { %{ $f->{alive} }, $VM => 0, $BARE => 1 };
    # a second adopt in the same direction, and one to a third host, are refused
    my $e = err_of(sub { run_adopt(adopter($f), apply => 1) });
    like($e ? $e->message : '', qr/\(already-adopted\)/, 'the same direction again is refused');
    my $before = snapshot($f);
    my $b = adopter($f);
    $e = err_of(sub { run_adopt($b, from => $VM, to => $OTHER) });
    like($e ? $e->message : '', qr/\((?:already-adopted|not-same-machine)\)/, 'the VM\'s pool does not go to a third host');
    is_deeply(snapshot($f), $before, 'refusals write nothing');
    # the reverse dry run
    $b = adopter($f);
    my $d = run_adopt($b, from => $VM, to => $BARE);
    is($d->{mode}, 'reverse', 'the way back is a reverse');
    is($d->{direction}, 'reverse', 'to the bare machine');
    is_deeply(snapshot($f), $before, 'its dry run writes nothing');
    ok((grep { /holds the 'enc' key of \Q$VM\E already: nothing to copy/ } @{ $d->{steps} }), 'the key is not copied again');
    my $r = run_adopt($b, from => $VM, to => $BARE, apply => 1);
    ok($r->{applied}, 'the way back is applied');
    my $reg = $b->{reg};
    is($reg->host_get($VM, 'storage_adopted_by'), $BARE, 'the VM record is marked as adopted by the bare host');
    is($reg->host_get($BARE, 'storage_adopted_from'), $VM, 'the bare record, adopted from the VM');
    is($reg->host_get_json($BARE, 'storage_exports')->[0]{portal}, '10.41.0.11', 'the exports are back on the bare host\'s portal');
    is($reg->host_get($BARE, 'storage_state'), 'up', 'its pool is up');
    # and no third hop either way
    $e = err_of(sub { run_adopt(adopter($f), from => $VM, to => $BARE) });
    like($e ? $e->message : '', qr/\(already-adopted\)/, 'the way back is not repeated');
    $e = err_of(sub { run_adopt(adopter($f), from => $BARE, to => $VM) });
    like($e ? $e->message : '', qr/\(already-adopted\)/, 'nor is the way forward again');
}

# --- the way back is not open to a pair that never adopted
{
    my $f = world();
    $f->{reg}->host_set($VM, 'storage_pool', 'lab');
    $f->{reg}->host_set($VM, 'storage_state', 'down');
    $f->{ks}->copy_key($BARE, $VM, 'enc');
    $f->{alive} = { %{ $f->{alive} }, $VM => 0, $BARE => 1 };
    my $e = err_of(sub { run_adopt(adopter($f), from => $VM, to => $BARE) });
    like($e ? $e->message : '', qr/adopt-pool refused \((?:to-has-pool|to-has-key)\)/, 'a pool that was never adopted does not go back: the target has its own');
}

done_testing;
