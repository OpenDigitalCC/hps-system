#!/usr/bin/env perl
# hps-workload migrate (HPS::Workload::Migrate, docs/WORKLOADS.md "Migrate a running workload"), in process on a simulated node
# runner: the plan, a run, every refusal (each with nothing changed), the one-place rule asserted on the order of the calls
# (and by the simulated nodes), a failure injected at every step with the back-out proved, a back-out that fails too and its
# re-run, the point of no return, the other verbs refusing a marked workload, a kept disk, several VMs, a node that lacks a
# script, the CPU and machine-type preflight.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MigrateFixture;
use HPS::Workload::Migrate;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub mig { my ($wl, %o) = @_; return HPS::Workload::Migrate::migrate($wl, $o{name} // 'web', %o) }
sub refused { my ($label, $wl, $re, %o) = @_; my $e = MoveFixture::err_of(sub { mig($wl, %o) }); ok($e && MoveFixture::kind($e) eq 'refused', "$label: refused (exit 3)") or diag MoveFixture::msg($e); like(MoveFixture::msg($e), $re, "$label: says why"); return $e }
sub failed { my ($label, $wl, $re, %o) = @_; my $e = MoveFixture::err_of(sub { mig($wl, %o) }); ok($e && MoveFixture::kind($e) ne 'plain', "$label: stops with an error") or diag MoveFixture::msg($e); like(MoveFixture::msg($e), $re, "$label: says what and where"); return $e }
sub state { my ($f, $wl, $name) = @_; return $js->encode({ def => MoveFixture::def_of($wl, $name), rec => MoveFixture::rec_of($f, $name), x1 => MoveFixture::exports_of($f, 'sch-001'), x2 => MoveFixture::exports_of($f, 'sch-002') }) }
sub fresh { my ($f, $wl, $sim) = MigrateFixture::setup(); MigrateFixture::running($wl, 'web'); $sim->reset; $sim->{log} = []; return ($f, $wl, $sim) }
sub mutating { my ($sim) = @_; return grep { $_->{script} =~ /^(vm-state-save|vm-state-restore|vm-define|vm-undefine|vm-start|vm-stop|mirror-stop|mirror-assemble|iscsi-export|iscsi-revoke|iscsi-unexport|storage-zvol-create|storage-zvol-destroy|net-bridge-ensure)$/ } grep { !(@{ $_->{args} } == 1 && $_->{args}[0] eq '--check') } $sim->calls }
sub macs { my ($f, @n) = @_; return map { MoveFixture::mac($f, $_) } @n }
my ($SRC, $DST);

#--- the plan: asks first, changes nothing, names every step in order
{
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    my $r = mig($wl, to => 'cb', dry_run => 1);
    ok($r->{dry_run}, 'a dry run');
    is(scalar(mutating($sim)), 0, 'it changed nothing on any node');
    is(state($f, $wl, 'web'), $before, 'nor in the registry');
    my @s = map { $_->{script} } @{ $r->{plan} };
    # before the pause: the scratch volume made and exported to both hosts, both disk legs admitted to the destination; in the pause: the
    # save, the stop and its confirmation, the assembly, the define, the restore; after it: the source's revokes, the clean-up
    my @want = qw(net-bridge-ensure storage-zvol-create iscsi-export iscsi-export iscsi-export iscsi-export vm-state-save mirror-stop vm-status mirror-status mirror-assemble vm-define vm-state-restore iscsi-revoke iscsi-revoke vm-undefine iscsi-unexport storage-zvol-destroy);
    is_deeply(\@s, [ map { /^storage-/ ? $_ : $_ } @want ], 'the steps, in order') or diag "@s";
    my ($save) = grep { $_->{script} eq 'vm-state-save' } @{ $r->{plan} };
    my ($stop) = grep { $_->{script} eq 'mirror-stop' } @{ $r->{plan} };
    my ($assemble) = grep { $_->{script} eq 'mirror-assemble' } @{ $r->{plan} };
    ok($save->{n} < $stop->{n} && $stop->{n} < $assemble->{n}, 'the save comes before the stop and the stop before the assemble on the other host');
    is_deeply([ map { $_->{script} } grep { $_->{paused} } @{ $r->{plan} } ], [qw(vm-state-save mirror-stop vm-status mirror-status mirror-assemble vm-define vm-state-restore)],
        'the plan marks exactly the save, the stop and its confirmation, the assembly, the define and the restore as inside the pause');
    my ($firstrevoke) = grep { $_->{script} eq 'iscsi-revoke' } @{ $r->{plan} };
    my ($restore) = grep { $_->{script} eq 'vm-state-restore' } @{ $r->{plan} };
    ok($firstrevoke->{n} > $restore->{n}, 'the revokes of the source come after the restore');
    my @grants = grep { $_->{script} eq 'iscsi-export' } @{ $r->{plan} };
    ok(@grants == 4 && !grep({ $_->{n} > $save->{n} } @grants), 'every grant to the destination comes before the save');
    like(HPS::Workload::Migrate::render($r), qr/^Dry run: migrate web from ca to cb; nothing is changed\./, 'the text says so');
    like(HPS::Workload::Migrate::render($r), qr/^  \d+\. \[paused\] on ca: vm-state-save /m, 'and marks the steps in the pause in the text');
    like(HPS::Workload::Migrate::render($r), qr/note: the saved memory goes to a scratch volume on sch-001, a disk reached over iSCSI.*slower than NVRAM/, 'and says where the memory goes and that it is a disk');
    ok(scalar(grep { $_->{script} =~ /^(vm-compat|vm-status|mirror-status)$/ } $sim->calls) >= 3, 'the nodes were asked (read-only) to make the plan');
}

#--- a run: the order, the one-place rule, the record, the definition, the events
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    my $r = mig($wl, to => 'cb');
    ok($r->{migrated}, 'migrated');
    like(HPS::Workload::Migrate::render($r), qr/^migrate ok: workload web migrated from ca to cb \(paused \d+ s, total \d+ s\)/, 'the text says so');
    my @log = @{ $sim->{log} };
    my $save = $sim->index_of(qr/^$ca save web-vm/);
    my $stop = $sim->index_of(qr/^$ca stop web-vm-root/);
    my $last_export_dest = 0;
    for my $i (0 .. $#log) { $last_export_dest = $i if $log[$i] =~ /export iqn\.\S*web-web-vm-\S+ iqn\.\S*:cb$/ }
    my $assemble_dest = $sim->index_of(qr/^$cb assemble web-vm-root/);
    my $restore = $sim->index_of(qr/^$cb restore web-vm/);
    my $revoke = $sim->index_of(qr/revoke iqn\.\S*web-web-vm-root iqn\.\S*:ca$/);
    ok($last_export_dest < $save && $save < $stop && $stop < $assemble_dest && $assemble_dest < $restore && $restore < $revoke,
        'one place: the destination admitted, saved, stopped on the source, assembled on the destination, restored, and only then the source revoked') or diag join "\n", @log;
    is_deeply($sim->{denied}, [], 'no node logged in to a leg it had no access to');
    is_deeply($sim->{violations}, [], 'the simulated nodes saw no mirror assembled in two places');
    for my $k (grep { /web-web-vm-root$/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'cb') ], "target $k admits the destination alone");
    }
    my $rec = MoveFixture::rec_of($f, 'web');
    is($rec->{vms}{'web-vm'}{host}, 'cb', 'the record has the guest on cb');
    is($rec->{vms}{'web-vm'}{state}, 'running', 'running');
    is($rec->{vms}{'web-vm'}{moved_from}, 'ca', 'moved_from says where it came from');
    ok(!$rec->{migrate_pending}, 'the mark is gone');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'cb', 'the definition has cb');
    is($sim->{domain}{"$ca web-vm"}, undef, 'the source holds no definition of the guest');
    is($sim->{domain}{"$cb web-vm"}, 'running', 'the destination runs it');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->on($cb);
    like(join(' ', @{ $def->{args} }), qr/--mac 52:54:00:aa:bb:01/, 'the guest was defined with the MACs it had');
    ok(!scalar(grep { $_->{script} eq 'vm-start' } $sim->calls), 'no cold start');
    is(scalar(keys %{ $sim->{saved} }), 0, 'the saved state was consumed');
    ok(scalar(MoveFixture::events($f, qr/migrate web ok: migrated from ca to cb/)), 'an event says so');
    is(scalar(grep { $_->{script} eq 'storage-zvol-destroy' } $sim->calls), 1, 'the scratch volume was destroyed');
    is(MoveFixture::exports_of($f, 'sch-001')->[0]{initiator}, MoveFixture::init_of($f, 'cb'), 'storage_exports names the destination');
    $sim->reset;
    $wl->run('stop', 'web');
    is_deeply([ map { $_->{mac} } grep { $_->{script} eq 'vm-stop' } $sim->calls ], [ $cb ], 'stop goes to the new host');
}

#--- a NEXT START edit (define --replace of memory and vcpus) of a running guest: a migration restores the guest AS IT RUNS
{
    my ($f, $wl, $sim) = fresh();
    my ($cb) = macs($f, 'cb');
    my $rv = MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'};
    my %had = map { $rv->{define}[$_] => $rv->{define}[ $_ + 1 ] } grep { $rv->{define}[$_] =~ /\A--(?:memory|vcpus)\z/ } 0 .. $#{ $rv->{define} };
    ok($had{'--memory'} && $had{'--vcpus'}, 'the record holds the memory and vcpus the guest was defined with');
    my $d = MoveFixture::def_of($wl, 'web');
    $d->{vms}[0]{memory_mib} = $had{'--memory'} + 512;
    $d->{vms}[0]{vcpus} = $had{'--vcpus'} + 1;
    ok($wl->define('web', $js->encode($d), replace => 1)->{written}, 'the edit is stored (NEXT START)');
    my $r = mig($wl, to => 'cb');
    ok($r->{migrated}, 'migrated');
    my ($def) = grep { $_->{script} eq 'vm-define' } $sim->on($cb);
    my %got = map { $def->{args}[$_] => $def->{args}[ $_ + 1 ] } grep { $def->{args}[$_] =~ /\A--(?:memory|vcpus)\z/ } 0 .. $#{ $def->{args} };
    is_deeply(\%got, \%had, 'the destination is defined with the memory and vcpus the guest runs with, not the edited ones');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{memory_mib}, $had{'--memory'} + 512, 'the definition still has the edited value for the next start');
}

#--- the refusals, each with nothing changed and nothing mutating called
{
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    refused('a workload with no record', $wl, qr/has not been created/, name => 'ghost', to => 'cb');
    refused('--to not a host', $wl, qr/'nohost' is not a host in the registry/, to => 'nohost');
    refused('--to a bad name', $wl, qr/not a host name or MAC/, to => 'a b');
    refused('--to the current host', $wl, qr/host 'ca' is the compute host of workload 'web' already/, to => 'ca');
    $f->{reg}->host_set(MoveFixture::mac($f, 'cb'), 'drain', {});
    refused('--to a draining host', $wl, qr/cannot take a workload: it is draining/, to => 'cb');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'cb'), 'drain');
    $MoveFixture::LIMIT{cb} = 1000;
    refused('--to a host with no room', $wl, qr/has no room/, to => 'cb');
    $MoveFixture::LIMIT{cb} = 10000;
    is(scalar(mutating($sim)), 0, 'none of those refusals changed a node');
    is(state($f, $wl, 'web'), $before, 'nor the registry');
}
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    MoveFixture::tdefine($wl, 'web');
    $wl->run('create', 'web');
    refused('a created workload that was never started', $wl, qr/VM web-vm is recorded as defined, not running/, to => 'cb');
    $wl->run('start', 'web');
    $wl->run('stop', 'web');
    refused('a stopped workload', $wl, qr/recorded as stopped, not running; a stopped workload is moved \(hps-workload move web\), not migrated/, to => 'cb');
    $wl->run('start', 'web');
    $wl->run('suspend', 'web');
    refused('a suspended workload', $wl, qr/VM web-vm is suspended .*resume it first/, to => 'cb');
}
{
    my ($f, $wl, $sim) = fresh();
    $wl->define('opw', $js->encode(TenantFixture::odef('opw', undef)));
    refused('an operator\'s workload without --to', $wl, qr/Say where it goes with --to <host>/, name => 'opw') if 0;
    $f->{reg}->cluster_set('lab', 'workload_web', { %{ MoveFixture::rec_of($f, 'web') }, destroy_pending => ['x'] });
    refused('a partly destroyed workload', $wl, qr/partly destroyed/, to => 'cb');
}
{
    my ($f, $wl, $sim) = fresh();
    my $rec = MoveFixture::rec_of($f, 'web');
    $rec->{move_pending} = { to => 'cb', from => 'ca' };
    $f->{reg}->cluster_set('lab', 'workload_web', $rec);
    refused('an unfinished move', $wl, qr/a move of workload 'web' is unfinished/, to => 'cb');
}
{
    my ($f, $wl, $sim) = fresh();
    $wl->define('loc', $js->encode(do { my $d = TenantFixture::odef('loc', undef); $d->{vms}[0]{compute_host} = 'sch-001'; $d }));
    $wl->run('create', 'loc');
    $wl->run('start', 'loc');
    $sim->reset;
    refused('a disk with a local leg', $wl, qr/has a leg on the compute host itself/, name => 'loc', to => 'ca');
    is(scalar(mutating($sim)), 0, 'nothing changed');
}

#--- the source does not answer, or does not confirm: nothing is changed
{
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    my ($ca) = macs($f, 'ca');
    $sim->{down}{$ca} = 1;
    refused('the source does not answer', $wl, qr/did not answer vm-compat|did not confirm|did not answer/, to => 'cb');
    is(scalar(mutating($sim)), 0, 'nothing was changed on any node');
    is(state($f, $wl, 'web'), $before, 'nor in the registry');
    $sim->{down} = {};
    $sim->{domain}{"$ca web-vm"} = 'paused';
    refused('a guest that is paused', $wl, qr/says VM web-vm is 'paused', not running/, to => 'cb');
    $sim->{domain}{"$ca web-vm"} = 'running';
    $sim->{mirror}{"$ca web-vm-root"} = 'degraded';
    refused('a degraded mirror', $wl, qr/mirror web-vm-root of web-vm is degraded, not clean/, to => 'cb');
    is(scalar(mutating($sim)), 0, 'still nothing changed');
}

#--- the preflight of the destination: QEMU, machine type, CPU, mkfs
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    my $before = state($f, $wl, 'web');
    $sim->{compat}{$cb} = { qemu => '8.2.0' };
    refused('a destination with an older QEMU', $wl, qr/its QEMU is older \(8\.2\.0\) than the source's \(9\.2\.0\)/, to => 'cb');
    $sim->{compat}{$cb} = { machines => 'pc-i440fx-9.2' };
    refused('a destination that lacks the machine type', $wl, qr/does not know the machine type pc-q35-9\.2/, to => 'cb');
    $sim->{compat}{$cb} = { mkfs => 'missing' };
    refused('a destination with no mkfs.ext4', $wl, qr/no mkfs\.ext4/, to => 'cb');
    $sim->{compat}{$ca} = { vm_cpu => 'host-passthrough' };
    $sim->{compat}{$cb} = { model => 106 };
    refused('host-passthrough and another CPU model', $wl, qr/host-passthrough\) and the CPU model differs: source 85, destination 106/, to => 'cb');
    $sim->{compat}{$cb} = { features => 'sse4_2 avx' };
    refused('host-passthrough and a missing CPU feature', $wl, qr/destination lacks CPU feature avx2 that the source has/, to => 'cb');
    $sim->{compat}{$cb} = { features => 'sse4_2 avx avx2 avx512f' };
    $sim->{compat}{$ca} = { vm_cpu => 'host-model' };
    my $r = eval { mig($wl, to => 'cb', dry_run => 1) };
    ok($r, 'host-model on a destination with another CPU is fine (libvirt expands it)') or diag MoveFixture::msg($@);
    $sim->{compat}{$cb} = { fail => 1 };
    refused('a destination whose vm-compat fails', $wl, qr/did not answer vm-compat/, to => 'cb');
    is(scalar(mutating($sim)), 0, 'none of them changed a node');
    is(state($f, $wl, 'web'), $before, 'nor the registry');
}

#--- a node that lacks a script: refused before any change, with what to do
for my $case ([ 'ca', 'vm-state-save' ], [ 'cb', 'vm-state-restore' ], [ 'cb', 'vm-compat' ], [ 'sch-001', 'iscsi-revoke' ]) {
    my ($host, $script) = @$case;
    my ($f, $wl, $sim) = fresh();
    my $before = state($f, $wl, 'web');
    $sim->absent_on(MoveFixture::mac($f, $host), $script);
    refused("$host without $script", $wl, qr/the node $host has no node script $script .*hps-node bundle-refresh $host.*nothing was changed/, to => 'cb');
    is(scalar(mutating($sim)), 0, 'no node was changed');
    is(state($f, $wl, 'web'), $before, 'nor the registry');
}

#--- the source says the mirror is stopped but the read-only question finds it assembled: the hand-over never happens
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->{stop_noop}{$ca} = 1;
    my $e = failed('a mirror that is still assembled after its stop', $wl, qr/stopping the mirrors on ca/, to => 'cb');
    is($sim->index_of(qr/^$cb assemble/), -1, 'the destination assembled nothing');
    is($sim->index_of(qr/revoke \S+ \S+:ca$/), -1, 'and nothing was revoked from the source before the back-out');
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- a failure at each step: it backs out by itself and the guest runs on the source
# EVERY step of the plan up to and including the restore, one run each: the call fails, the back-out puts the guest back on the source
# (the source's admission was never removed; the destination's is taken away; the scratch volume is gone). The steps after the restore
# are the next block.
my (@steps, @after);
{
    my ($f, $wl, $sim) = fresh();
    my $r = mig($wl, to => 'cb', dry_run => 1);
    my (%seen, $rn);
    for my $p (@{ $r->{plan} }) {
        next if $p->{script} =~ /^(vm-status|mirror-status|net-bridge-ensure)$/;    # the bridge is made before the mark: nothing to back out
        my $nth = ++$seen{"$p->{host} $p->{script}"};
        $rn = $p->{n} if $p->{script} eq 'vm-state-restore';
        push @{ defined $rn && $p->{n} > $rn ? \@after : \@steps }, [ "step $p->{n}, $p->{script} on $p->{host} (call $nth)", $p->{host}, $p->{script}, $nth ];
    }
}
is(scalar(@steps), 10, 'ten steps up to the restore (the scratch volume, four grants, the save, the stop, the assembly, the define, the restore) are each failed once') or diag join "\n", map { $_->[0] } @steps;
is(scalar(@after), 5, 'and five after it');
for my $s (@steps) {
    my ($label, $host, $script, $nth) = @$s;
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    my $mac = MoveFixture::mac($f, $host);
    $sim->fail_nth($mac, $script, $nth, 1);
    my $e = failed("a failure at $label", $wl, qr/migrate web: .*(The workload was put back and runs on ca|back-out)/, to => 'cb');
    my $rec = MoveFixture::rec_of($f, 'web');
    is($sim->{domain}{"$ca web-vm"}, 'running', "$label: the guest runs on the source again");
    is($rec->{vms}{'web-vm'}{host}, 'ca', "$label: the record has it on ca");
    is($rec->{vms}{'web-vm'}{state}, 'running', "$label: running");
    ok(!$rec->{migrate_pending}, "$label: the mark is gone");
    is_deeply($sim->{violations}, [], "$label: never assembled in two places");
    is_deeply($sim->{denied}, [], "$label: no login without access");
    is($sim->{mirror}{"$ca web-vm-root"}, 'clean', "$label: the mirror is assembled on the source");
    ok(!exists $sim->{mirror}{"$cb web-vm-root"}, "$label: and not on the destination");
    for my $k (grep { /web-web-vm-root$/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'ca') ], "$label: $k admits the source alone");
    }
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{compute_host}, 'ca', "$label: the definition is unchanged");
    is(scalar(keys %{ $sim->{saved} }), 0, "$label: no saved state is left");
    ok(scalar(MoveFixture::events($f, qr/migrate web failed/)), "$label: an event says it failed");
}

#--- every step AFTER the restore: the guests run on the destination (the point of no return); run again, it finishes
for my $s (@after) {
    my ($label, $host, $script, $nth) = @$s;
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_nth(MoveFixture::mac($f, $host), $script, $nth, 1);
    failed("a failure at $label", $wl, qr/The guests run on cb; run hps-workload migrate web again to finish cleaning up ca/, to => 'cb');
    is($sim->{domain}{"$cb web-vm"}, 'running', "$label: the guest runs on the destination");
    is(MoveFixture::rec_of($f, 'web')->{migrate_pending}{phase}, 'restored', "$label: the mark is at restored");
    ok(!grep({ $_->{mac} eq $ca && $_->{script} eq 'mirror-assemble' } $sim->calls), "$label: nothing was put back on the source");
    my $r = mig($wl);
    ok($r->{migrated}, "$label: run again, it finishes");
    ok(!MoveFixture::rec_of($f, 'web')->{migrate_pending}, "$label: the mark is gone");
    is($sim->{domain}{"$ca web-vm"}, undef, "$label: the source holds nothing");
    for my $k (grep { /web-web-vm-root$/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'cb') ], "$label: $k admits the destination alone");
    }
    is_deeply($sim->{violations}, [], "$label: never in two places");
}

#--- an interrupted run (the process is gone): resumed at each phase it can stop in, it goes on and finishes
for my $case ([ 'vm-state-save', 'saving' ], [ 'mirror-stop', 'saved' ], [ 'mirror-assemble', 'stopped' ], [ 'vm-state-restore', 'restoring' ]) {
    my ($script, $phase) = @$case;
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_nth(MoveFixture::mac($f, $script =~ /^vm-state-save|^mirror-stop/ ? 'ca' : 'cb'), $script, 1, 1);
    failed("stopped at $script, no back-out", $wl, qr/migrate web: /, to => 'cb', no_backout => 1);
    is(MoveFixture::rec_of($f, 'web')->{migrate_pending}{phase}, $phase, "the mark is at $phase");
    my $r = mig($wl);
    ok($r->{migrated}, "resumed from $phase: it goes forward and finishes");
    is($sim->{domain}{"$cb web-vm"}, 'running', "resumed from $phase: the guest runs on cb");
    is_deeply($sim->{violations}, [], "resumed from $phase: never in two places");
    is_deeply($sim->{denied}, [], "resumed from $phase: no login without access");
    for my $k (grep { /web-web-vm-root$/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'cb') ], "resumed from $phase: $k admits the destination alone");
    }
}

#--- a back-out that is itself interrupted after the guest is back (the revoke of the destination fails): the mark stays, run --to ca again, it finishes
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_once($cb, 'vm-state-restore', 1);
    $sim->fail_nth(MoveFixture::mac($f, 'sch-001'), 'iscsi-revoke', 1, 1);
    failed('the restore fails and the back-out cannot revoke the destination', $wl, qr/The back-out to ca failed as well.*taking the admission of cb away/, to => 'cb');
    is($sim->{domain}{"$ca web-vm"}, 'running', 'the guest runs on the source meanwhile');
    ok(MoveFixture::rec_of($f, 'web')->{migrate_pending}, 'the mark stays');
    my $r = mig($wl, to => 'ca');
    ok($r->{back}, 'migrate --to ca finishes the back-out');
    ok(!MoveFixture::rec_of($f, 'web')->{migrate_pending}, 'the mark is gone');
    for my $k (grep { /web-web-vm-root$/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'ca') ], "$k admits the source alone");
    }
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- a mark an older run left (it has no `order`, it stopped before its own hand-over): going forward does that hand-over, then finishes
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_nth($cb, 'mirror-assemble', 1, 1);
    failed('stopped at the assemble, no back-out', $wl, qr/migrate web: /, to => 'cb', no_backout => 1);
    $wl->_rec_update('web', sub { my ($r) = @_; delete $r->{migrate_pending}{order}; $r->{migrate_pending}{phase} = 'stopped' });
    my $r = mig($wl);
    ok($r->{migrated}, 'an older mark: it goes forward and finishes');
    is($sim->{domain}{"$cb web-vm"}, 'running', 'the guest runs on cb');
    for my $k (grep { /web-web-vm-/ } keys %{ $sim->{acl} }) {
        is_deeply([ sort keys %{ $sim->{acl}{$k} } ], [ MoveFixture::init_of($f, 'cb') ], "$k admits the destination alone");
    }
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- the simulated nodes enforce what the order relies on: no assemble where the source's array is still assembled, no login without access
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    my $r = $sim->call(mac => $cb, script => 'mirror-assemble', args => [ 'web-vm-root' ], input => undef);
    is($r->{rc}, 1, 'an assemble on the destination while the source holds the array: refused');
    like($r->{stderr}, qr/assembled on another host/, 'with the node\'s kind of words');
    is(scalar(@{ $sim->{violations} }), 1, 'and recorded as a violation');
    my ($leg) = grep { /web-web-vm-root$/ } map { (split ' ', $_, 2)[1] } keys %{ $sim->{acl} };
    $sim->{violations} = [];
    delete $sim->{mirror}{"$ca web-vm-root"};
    my $d = $sim->call(mac => $cb, script => 'mirror-assemble', args => [ 'web-vm-root', '--leg', "iscsi:192.0.2.11:$leg" ], input => undef);
    is($d->{rc}, 1, 'a login of the destination to a leg whose target does not admit it: refused');
    like($d->{stderr}, qr/authorization failure/, 'as an iSCSI initiator is');
    is(scalar(@{ $sim->{denied} }), 1, 'and recorded');
}

#--- the back-out fails as well: the mark stays; --to the source runs it again; the other verbs refuse meanwhile
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_once($cb, 'vm-state-restore', 1);
    $sim->fail_once($ca, 'vm-state-restore', 1);
    my $e = failed('the restore fails and so does the back-out', $wl, qr/The back-out to ca failed as well.*migrate_pending \(phase restoring\).*migrate web --to ca/, to => 'cb');
    my $rec = MoveFixture::rec_of($f, 'web');
    is($rec->{migrate_pending}{phase}, 'restoring', 'the mark names the phase');
    is($rec->{vms}{'web-vm'}{state}, 'migrating', 'the guest is recorded migrating');
    for my $op (qw(start stop suspend resume destroy)) {
        my $x = MoveFixture::err_of(sub { $wl->run($op, 'web') });
        like(MoveFixture::msg($x), qr/part way through a migration from ca to cb \(phase restoring\)/, "$op refuses the workload") or diag MoveFixture::msg($x);
    }
    ok(eval { $wl->run('status', 'web'); 1 }, 'status still answers') or diag MoveFixture::msg($@);
    refused('--to some other host', $wl, qr/a migration to cb is under way/, to => 'cc');
    refused('forward after the back-out began', $wl, qr/a back-out of the migration of workload .web. to ca was under way/, to => 'cb');
    my $r = mig($wl, to => 'ca');
    ok($r->{back} && !$r->{migrated}, 'migrate --to ca puts it back');
    $rec = MoveFixture::rec_of($f, 'web');
    ok(!$rec->{migrate_pending}, 'the mark is gone');
    is($sim->{domain}{"$ca web-vm"}, 'running', 'it runs on ca');
    is($rec->{vms}{'web-vm'}{state}, 'running', 'recorded running');
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- resumed forward: a run that died (no back-out ran: the process was gone) is run again with no --to and goes on
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_once($cb, 'vm-state-restore', 1);
    failed('stopped at the restore, no back-out', $wl, qr/restoring web-vm on cb/, to => 'cb', no_backout => 1);
    is(MoveFixture::rec_of($f, 'web')->{migrate_pending}{phase}, 'restoring', 'the mark is at restoring');
    my $r = mig($wl);
    ok($r->{migrated}, 'migrate with no --to goes forward from the mark');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, 'cb', 'it runs on cb');
    is($sim->{domain}{"$cb web-vm"}, 'running', 'running there');
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- the point of no return: a clean-up that fails after the restore leaves the guests on the destination, and the way back is closed
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->fail_once($ca, 'vm-undefine', 1);
    failed('the source clean-up fails after the restore', $wl, qr/The guests run on cb; run hps-workload migrate web again to finish cleaning up ca/, to => 'cb');
    my $rec = MoveFixture::rec_of($f, 'web');
    is($rec->{migrate_pending}{phase}, 'restored', 'the mark is at restored');
    is($sim->{domain}{"$cb web-vm"}, 'running', 'the guest runs on cb');
    is($rec->{vms}{'web-vm'}{host}, 'cb', 'the record has cb');
    ok(!scalar(grep { $_->{mac} eq $ca && $_->{script} eq 'mirror-assemble' } $sim->calls), 'it was not put back (nothing assembled on the source)');
    refused('the way back', $wl, qr/the way back is closed/, to => 'ca');
    my $r = mig($wl);
    ok($r->{migrated}, 'run again, it finishes');
    ok(!MoveFixture::rec_of($f, 'web')->{migrate_pending}, 'the mark is gone');
    is($sim->{domain}{"$ca web-vm"}, undef, 'the source holds nothing');
    is_deeply($sim->{violations}, [], 'never in two places');
}

#--- --cold: the saved state cannot be read; the guest starts from its disks on the source
{
    my ($f, $wl, $sim) = fresh();
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    $sim->{restore_fails}{$cb} = 1;
    $sim->{restore_fails}{$ca} = 1;
    failed('restore fails everywhere', $wl, qr/failed as well/, to => 'cb');
    my $e = failed('a back-out without --cold', $wl, qr/vm-state-restore web-vm on ca exited 1.*--cold starts the guest from its disks/, to => 'ca');
    my $r = mig($wl, to => 'ca', cold => 1);
    ok($r->{back} && $r->{cold}, 'with --cold it goes back');
    ok(scalar(grep { $_->{script} eq 'vm-start' && $_->{mac} eq $ca } $sim->calls), 'the guest was started cold on the source');
    ok(!MoveFixture::rec_of($f, 'web')->{migrate_pending}, 'the mark is gone');
    ok(scalar(MoveFixture::events($f, qr/cold start/)), 'the event says the memory was discarded');
}

#--- a disk held in memory: refused, the guest keeps running
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    my $d = MoveFixture::tdefine($wl, 'mem');
    push @{ $d->{vms}[0]{disks} }, { name => 'tmpfs', memory => '512M' };
    $wl->define('mem', $js->encode($d), as_tenant => 'acme', replace => 1);
    $wl->run('create', 'mem');
    $wl->run('start', 'mem');
    $sim->reset;
    refused('a disk held in memory', $wl, qr/disk tmpfs of VM mem-vm is held in the memory of its compute host/, name => 'mem', to => 'cb');
    is(scalar(mutating($sim)), 0, 'nothing was changed');
}

#--- a workload with a kept disk and two VMs
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    my $d = MoveFixture::tdefine($wl, 'duo');
    (my $txt = $js->encode($d->{vms}[0])) =~ s/duo-duo-vm-root/duo-duo-b-root/g;
    my $vm2 = $js->decode($txt);
    $vm2->{name} = 'duo-b';
    (my $dtxt = $js->encode($vm2->{disks}[0])) =~ s/-root/-data/g;
    my $data = $js->decode($dtxt);
    @$data{qw(name size keep)} = ('data', '5G', JSON::PP::true);
    push @{ $vm2->{disks} }, $data;
    push @{ $d->{vms} }, $vm2;
    $wl->define('duo', $js->encode($d), as_tenant => 'acme', replace => 1);
    $wl->run('create', 'duo');
    $wl->run('start', 'duo');
    $sim->reset;
    $sim->{log} = [];
    my ($ca, $cb) = macs($f, 'ca', 'cb');
    my $r = eval { mig($wl, name => 'duo', to => 'cb') };
    ok($r && $r->{migrated}, 'two VMs, one with a kept disk, migrate together') or diag MoveFixture::msg($@);
    is($sim->{domain}{"$cb duo-vm"}, 'running', 'the first runs on cb');
    is($sim->{domain}{"$cb duo-b"}, 'running', 'and the second');
    is(scalar(grep { /^$ca save/ } @{ $sim->{log} }), 2, 'both saved on the source');
    ok($sim->index_of(qr/^$ca save duo-b/) >= 0 && $sim->index_of(qr/^$ca stop duo-b-root/) > $sim->index_of(qr/^$ca save duo-vm/), 'every save comes before any mirror stop') or diag join "\n", @{ $sim->{log} };
    is_deeply($sim->{violations}, [], 'never in two places');
    is(MoveFixture::rec_of($f, 'duo')->{vms}{'duo-b'}{host}, 'cb', 'the record has both on cb');
}

#--- compute hosts with no storage pool of their own (the lab's case): the saved memory never touches a host pool
{
    my ($f, $wl, $sim) = MigrateFixture::setup();
    $f->{reg}->host_unset(MoveFixture::mac($f, $_), 'storage_pool') for qw(ca cb cc);
    MigrateFixture::running($wl, 'web');
    $sim->reset;
    my $r = eval { mig($wl, to => 'cb') };
    ok($r && $r->{migrated}, 'migrated between two hosts that have no pool') or diag MoveFixture::msg($@);
    my @z = grep { $_->{script} eq 'storage-zvol-create' } $sim->calls;
    is_deeply([ map { $_->{mac} } @z ], [ MoveFixture::mac($f, 'sch-001') ], 'the scratch volume was made on a storage host');
    ok(!scalar(grep { $_->{script} =~ /^vm-(save|restore)$/ } $sim->calls), 'vm-save and vm-restore (which need a host pool) were not used');
    is(scalar(grep { $_->{script} eq 'storage-zvol-destroy' } $sim->calls), 1, 'and the scratch volume was removed');
    is_deeply(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{host}, 'cb', 'the record has cb');
    ok(!exists MoveFixture::def_of($wl, 'web')->{scratch}, 'the scratch volume is in no definition (it counts against nothing of the tenant)');
}

done_testing;
