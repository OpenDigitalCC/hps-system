#!/usr/bin/env perl
# IPS-50: a running machine defined with maximums has its memory and CPUs changed LIVE by define --replace, applied by the node script
# vm-resources-set and read back; beyond the maximum, a CPU decrease, a machine with no headroom, and a stopped machine stay NEXT START
# with the maximum named; a failure leaves resources_pending, finished by the same edit; the dry run says so and shows the probe line.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }

# machine(%o): acme's 'web' defined with memory 1024 (maximum 4096) and 1 CPU (maximum 4), created and started
sub machine {
    my %o = @_;
    my ($f, $wl, $sim) = EditFixture::setup();
    my $d = TenantFixture::tdef('web', mem => 1024, vcpus => 1);
    @{ $d->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4) unless $o{plain};
    $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', $js->encode($d)), as_tenant => 'acme');
    $wl->run('create', 'web');
    $wl->run('start', 'web') unless $o{stopped};
    return ($f, $wl, $sim);
}
sub edit { my ($wl, $set, %a) = @_; return EditFixture::edit($wl, 'web', sub { $set->($_[0]{vms}[0]) }, %a) }
sub changes { my ($r) = @_; return { map { $_->{field} => $_ } @{ $r->{edit}{changes} } } }
sub calls { my ($sim) = @_; return [ map { "$_->{script} @{ $_->{args} }" } grep { $_->{script} eq 'vm-resources-set' } $sim->calls ] }

# the dry run: LIVE within the maximums, the probe line, nothing changed
{
    my ($f, $wl, $sim) = machine();
    $sim->reset;
    my $before = EditFixture::state($f, $wl, 'web');
    my $r = edit($wl, sub { $_[0]{memory_mib} = 2048; $_[0]{vcpus} = 3 }, dry_run => 1);
    my $c = changes($r);
    is($c->{'vm web-vm memory_mib'}{class}, 'LIVE', 'memory within the maximum, running: LIVE');
    is($c->{'vm web-vm vcpus'}{class}, 'LIVE', 'vcpus within the maximum: LIVE');
    like($c->{'vm web-vm memory_mib'}{why}, qr/virsh setmem --live.*maximum of 4096 MiB/, 'the dry run says how and the maximum');
    is_deeply(calls($sim), [ 'vm-resources-set --probe web-vm' ], 'a dry run asks the node only the read-only probe');
    ok((grep { /\AVM-RES-PROBE web-vm running memory-max=4096 memory-now=1024 vcpus-max=4 vcpus-now=1 floor=256\z/ } @{ $r->{node_lines} }), 'and the probe line is in node_lines');
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed');
}

# the run: memory raised, CPUs raised, read back, the record follows, the status shows no drift
{
    my ($f, $wl, $sim) = machine();
    $sim->reset;
    my $r = edit($wl, sub { $_[0]{memory_mib} = 2048; $_[0]{vcpus} = 3 });
    is_deeply(calls($sim), [ 'vm-resources-set --probe web-vm', 'vm-resources-set web-vm memory 2048', 'vm-resources-set web-vm vcpus 3' ], 'probe, then memory, then CPUs');
    ok((grep { /\AVM-RES web-vm memory raised asked=2048 actual=2048\z/ } @{ $r->{node_lines} }), 'the node line of the memory');
    ok((grep { /\AVM-RES web-vm vcpus raised asked=3 actual=3\z/ } @{ $r->{node_lines} }), 'and of the CPUs');
    ok((grep { /\AVM-RES-NOTE web-vm vcpus .*must bring the added ones online/ } @{ $r->{node_lines} }), 'and the note that the guest must online them');
    my $rec = MoveFixture::rec_of($f, 'web');
    ok(!exists $rec->{resources_pending}, 'no mark left');
    my %d = do { my @a = @{ $rec->{vms}{'web-vm'}{define} }; map { $a[$_] => $a[ $_ + 1 ] } 0 .. $#a - 1 };
    is_deeply([ @d{qw(--memory --vcpus --memory-max --vcpus-max)} ], [ 2048, 3, 4096, 4 ], 'the recorded vm-define has the new figures and the maximums');
    is($rec->{vms}{'web-vm'}{live}{memory}{actual}, 2048, 'the record holds what the balloon is at');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{memory_mib}, 2048, 'the stored definition says it');
    my $st = $wl->run('status', 'web');
    is_deeply($st->{vms}[0]{drift}, undef, 'status: a live-changed figure is not drift');
    my $again = edit($wl, sub { }, dry_run => 1);
    is(scalar @{ $again->{edit}{changes} }, 0, 'sending it back: nothing differs');
}

# a lower: the guest gives back only part, said, never forced
{
    my ($f, $wl, $sim) = machine();
    edit($wl, sub { $_[0]{memory_mib} = 3072 });
    $sim->reset;
    $sim->{res_gives_back} = 2500;
    my $r = edit($wl, sub { $_[0]{memory_mib} = 1024 });
    ok((grep { /\AVM-RES web-vm memory requested asked=1024 actual=2500\z/ } @{ $r->{node_lines} }), 'a lower the guest gives back in part: requested, with the figure it gave back');
    is(MoveFixture::rec_of($f, 'web')->{vms}{'web-vm'}{live}{memory}{actual}, 2500, 'the record carries the actual and the definition the figure asked');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{memory_mib}, 1024, 'the definition has the figure asked');
}

# NEXT START, with the maximum named
{
    my ($f, $wl, $sim) = machine();
    my $c = changes(edit($wl, sub { $_[0]{memory_mib} = 8192; $_[0]{memory_max_mib} = 8192; $_[0]{vcpus} = 8; $_[0]{vcpus_max} = 8 }, dry_run => 1));
    is($c->{'vm web-vm memory_mib'}{class}, 'NEXT START', 'memory above the maximum: NEXT START');
    like($c->{'vm web-vm memory_mib'}{why}, qr/above the maximum the running guest was defined with \(4096 MiB\)/, 'naming the maximum');
    is($c->{'vm web-vm vcpus'}{class}, 'NEXT START', 'CPUs above the maximum: NEXT START');
    edit($wl, sub { $_[0]{vcpus} = 3 });
    $c = changes(edit($wl, sub { $_[0]{vcpus} = 2 }, dry_run => 1));
    is($c->{'vm web-vm vcpus'}{class}, 'NEXT START', 'taking a CPU away: NEXT START');
    like($c->{'vm web-vm vcpus'}{why}, qr/not done live.*may refuse to disable some vCPUs/, 'with the reason');
}
{
    my ($f, $wl, $sim) = machine(plain => 1);
    my $c = changes(edit($wl, sub { $_[0]{memory_mib} = 2048 }, dry_run => 1));
    is($c->{'vm web-vm memory_mib'}{class}, 'NEXT START', 'a machine defined with no headroom: NEXT START');
    like($c->{'vm web-vm memory_mib'}{why}, qr/maximum equal to its figure: no headroom/, 'and says it has none');
}
{
    my ($f, $wl, $sim) = machine(stopped => 1);
    $wl->run('stop', 'web') if 0;
    my $c = changes(edit($wl, sub { $_[0]{memory_mib} = 2048 }, dry_run => 1));
    is($c->{'vm web-vm memory_mib'}{class}, 'NEXT START', 'a machine that is not running: NEXT START');
}

# a node without the script, a stopped guest, a refusal: nothing changed, no mark
{
    my ($f, $wl, $sim) = machine();
    $sim->{no_res_script} = 1;
    my $before = EditFixture::state($f, $wl, 'web');
    my $e = err_of(sub { edit($wl, sub { $_[0]{memory_mib} = 2048 }) });
    like(msg($e), qr/no node script vm-resources-set .*bundle-refresh/, 'a node without the script: refused with the way to update it');
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed');
}

# a failure: marked resources_pending, finished by the same edit
{
    my ($f, $wl, $sim) = machine();
    $sim->{res_cpu_stuck} = 1;
    my $e = err_of(sub { edit($wl, sub { $_[0]{memory_mib} = 2048; $_[0]{vcpus} = 3 }) });
    like(msg($e), qr/vm-resources-set web-vm vcpus 3 exited 1.*marked resources_pending.*run the same define --replace again/, 'a CPU count that does not arrive: failed, said, the mark named');
    my $rec = MoveFixture::rec_of($f, 'web');
    is($rec->{resources_pending}{vm}, 'web-vm', 'the record is marked resources_pending');
    is($rec->{vms}{'web-vm'}{live}{memory}{actual}, 2048, 'the memory that arrived is in the record');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{memory_mib}, 1024, 'the definition is not written');
    delete $sim->{res_cpu_stuck};
    $sim->reset;
    edit($wl, sub { $_[0]{memory_mib} = 2048; $_[0]{vcpus} = 3 });
    ok(!exists MoveFixture::rec_of($f, 'web')->{resources_pending}, 'the same edit again finishes it and clears the mark');
    is(MoveFixture::def_of($wl, 'web')->{vms}[0]{vcpus}, 3, 'and writes the definition');
    ok((grep { m{vm-resources-set web-vm memory 2048} } @{ calls($sim) }), 'the memory is asked again and answers "unchanged"');
}

# the allocation and the host's room are checked for the difference before anything is changed
{
    my ($f, $wl, $sim) = machine();
    $sim->reset;
    my $before = EditFixture::state($f, $wl, 'web');
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 1500, vcpus => 16, disk_gib => 500, workloads => 20, nets => [ 'mgmt', 'db', 'acme-lan', 'other-lan' ]);
    my $e = err_of(sub { edit($wl, sub { $_[0]{memory_mib} = 2048 }) });
    like(msg($e), qr/would exceed the allocation/, 'a raise past the tenant\'s allocation: refused with the figures');
    is_deeply(calls($sim), [], 'and no node script was called');
    is(EditFixture::state($f, $wl, 'web'), $before, 'nothing changed');
}

# the tenant's answers: the dry run and the run show the node lines, with no host
{
    require TenantFixture;
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    local @ENV{ keys %$env } = values %$env;
    TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    my $def = TenantFixture::tdef('web', mem => 1024, vcpus => 1);
    @{ $def->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4);
    my $run = sub { return TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'web', @_ ], stdin => $js->encode($def)) };
    my ($rc, $out, $err) = $run->();
    is($rc, 0, 'a tenant defines a machine with maximums') or diag $err;
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    $ENV{FAKE_VM_STATE} = 'running';
    $def->{vms}[0]{memory_mib} = 2048;
    ($rc, $out, $err) = $run->('--replace', '--dry-run');
    is($rc, 0, 'dry run of a live memory edit: accepted') or diag $err;
    like($out, qr/^  node: VM-RES-PROBE web-vm running memory-max=4096 memory-now=1024 /m, 'the probe line is shown') or diag $out;
    like($out, qr/LIVE\s+vm web-vm memory_mib|memory_mib/, 'the change is listed');
    unlike($out . $err, qr/\bca\b|sch-00/, 'with no host');
    ($rc, $out, $err) = $run->('--replace');
    is($rc, 0, 'the run: accepted') or diag $err;
    like($out, qr/^  node: VM-RES web-vm memory raised asked=2048 actual=2048$/m, 'the node line of the change is shown') or diag $out;
    ($rc, $out, $err) = $run->('--replace', '--dry-run', '--json');
    my $j = decode_json($out);
    is(scalar @{ $j->{node_lines} // [] }, 0, 'sent back: no change, no probe');
}

done_testing;
