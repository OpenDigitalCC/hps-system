#!/usr/bin/env perl
# boot_nic: the NIC a network-boot VM boots from (vm-define --boot-nic, hps-workload set --boot-nic).
# The definition check, the vm-define arguments (unset: exactly what they were), the create probe
# for a node script that predates the option, the start that re-defines the guest in place when the
# field differs from what it was defined with, and set.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;
use HPS::Workload::Net;

my @MACS = ('52:54:00:aa:00:01', '52:54:00:aa:00:02');
my $DEFINED = "VM n0-node defined mac=$MACS[0]\nVM n0-node defined mac=$MACS[1]\n";
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub rec { my ($f) = @_; return $f->{reg}->cluster_get_json('lab', 'workload_n0') }
sub calls { my ($f) = @_; return [ map { [ $_->{script}, @{ $_->{args} } ] } $f->{ce}->calls ] }
sub scripts { my ($f) = @_; return [ map { $_->{script} } $f->{ce}->calls ] }
sub net_def {
    return { name => 'n0', project => 'lab',
        vms => [ { name => 'n0-node', memory_mib => 4096, vcpus => 2, boot => 'network', nets => [ 'mgmt', 'db' ], compute_host => 'sch-001' } ] };
}
sub stored { my ($f) = @_; my $p = $f->{reg}->workload_dir('lab') . '/n0.json'; open(my $fh, '<', $p) or die; local $/; return JSON::PP->new->decode(<$fh>) }
sub raw { my ($f) = @_; my $p = $f->{reg}->workload_dir('lab') . '/n0.json'; open(my $fh, '<', $p) or die; local $/; return <$fh> }

# A created network-boot workload (create out of vm-define: the two MACs).
sub created {
    my (%o) = @_;
    my $f = StorageFixture::setup_workload();
    my $d = net_def();
    $d->{vms}[0]{boot_nic} = $o{nic} if defined $o{nic};
    StorageFixture::write_def($f, $d);
    $f->{ce}{out}{'vm-define'} = $DEFINED;
    my $wl = $f->{wl}->();
    $wl->run('create', 'n0');
    $f->{ce}{out}{'vm-define'} = undef;
    delete $f->{ce}{out}{'vm-define'};
    $f->{ce}{calls} = [];
    return ($f, $wl);
}
sub set_nic { my ($f, $nic) = @_; my $d = stored($f); if (defined $nic) { $d->{vms}[0]{boot_nic} = $nic } else { delete $d->{vms}[0]{boot_nic} } StorageFixture::write_def($f, $d) }
sub status_out { return "NIC n0-node 0 vnet0 br-mgmt $MACS[0] vlans=-\nNIC n0-node 1 vnet1 br-db $MACS[1] vlans=-\nVM n0-node $_[0]\n" }

my $layout = StorageFixture::layout();

#--- the definition check
{
    my $v = HPS::Workload::validate(net_def(), layout => $layout);
    ok(!exists $v->{vms}[0]{boot_nic}, 'unset: the validated VM has no boot_nic key');
    for my $n (0, 1) {
        my $d = net_def();
        $d->{vms}[0]{boot_nic} = $n;
        is(HPS::Workload::validate($d, layout => $layout)->{vms}[0]{boot_nic}, $n, "boot_nic $n of two NICs is accepted");
    }
    my @bad = (
        [ 2,    qr/boot_nic must be the index of one of its nets: 0 for the first entry, 1 for the last/, 'one past the last NIC' ],
        [ -1,   qr/boot_nic must be the index/, 'negative' ],
        [ 'x',  qr/boot_nic must be the index/, 'not a number' ],
        [ 1.5,  qr/boot_nic must be the index/, 'not a whole number' ],
        [ [1],  qr/boot_nic must be the index/, 'a list' ],
    );
    for my $b (@bad) {
        my $d = net_def();
        $d->{vms}[0]{boot_nic} = $b->[0];
        my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
        like($e && $e->message, $b->[1], "boot_nic refused: $b->[2]");
    }
    my $d = StorageFixture::base_def();
    $d->{vms}[0]{boot_nic} = 0;
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    like($e && $e->message, qr/boot_nic is only for a VM with "boot": "network"/, 'a disk-boot VM refuses boot_nic');
    $d = net_def();
    $d->{vms}[0]{nets} = ['mgmt'];
    $d->{vms}[0]{boot_nic} = 1;
    $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    like($e && $e->message, qr/boot_nic must be the index of one of its nets: 0 for the first entry, 0 for the last/, 'one NIC: only 0');
}

#--- the vm-define arguments: unset is exactly what it was, set adds the pair after --boot network
{
    my ($f) = created();
    my $c = rec($f)->{vms}{'n0-node'}{define};
    is_deeply($c, [ 'n0-node', '--memory', '4096', '--vcpus', '2', '--boot', 'network', '--net', 'br-mgmt', '--net', 'br-db' ],
        'unset: create records the arguments it always did');
    my ($g) = created(nic => 1);
    is_deeply(rec($g)->{vms}{'n0-node'}{define},
        [ 'n0-node', '--memory', '4096', '--vcpus', '2', '--boot', 'network', '--boot-nic', '1', '--net', 'br-mgmt', '--net', 'br-db' ],
        'set: --boot-nic 1 right after --boot network');
    is_deeply(scripts($g), [], 'calls cleared');
}

#--- create asks the node script first, and changes nothing when it does not know the option
{
    my $f = StorageFixture::setup_workload();
    my $d = net_def();
    $d->{vms}[0]{boot_nic} = 1;
    StorageFixture::write_def($f, $d);
    $f->{ce}{rc}{'vm-define'} = [ 2, 0 ];
    $f->{ce}{err}{'vm-define'} = ["[vm-define] unknown argument: --boot-nic\nUsage: vm-define <vm> ...\n"];
    my $e = err_of(sub { $f->{wl}->()->run('create', 'n0') });
    is($e && $e->kind, 'refused', 'an older vm-define: create refused');
    like($e->message, qr/does not know --boot-nic .*a pinned node needs a new image pin.*nothing was changed/, 'says why and what to do');
    is_deeply([ map { [ $_->{script}, @{ $_->{args} } ] } grep { $_->{script} eq 'vm-define' } $f->{ce}->calls ], [ [ 'vm-define', 'n0-node', '--boot-nic', 1 ] ], 'only the probe ran: nothing was defined');
    my $g = StorageFixture::setup_workload();
    StorageFixture::write_def($g, $d);
    $g->{ce}{rc}{'vm-define'} = [ 2, 0 ];
    $g->{ce}{err}{'vm-define'} = ["[vm-define] Usage: vm-define <vm> --memory <MiB> ...\n"];
    ok($g->{wl}->()->run('create', 'n0')->{ok}, 'a vm-define that knows the option (usage only) goes on');
    is_deeply([ grep { $_ eq 'vm-define' } @{ scripts($g) } ], [ 'vm-define', 'vm-define' ], 'the probe, then the define');
}

#--- start after set --boot-nic: the shut-off guest is re-defined in place, once
{
    my ($f, $wl) = created();
    set_nic($f, 1);
    $f->{ce}{out}{'vm-status'} = status_out('shut off');
    my $r = $wl->run('start', 'n0');
    ok($r->{ok}, 'start ok');
    is_deeply(calls($f), [
        [ 'vm-status', 'n0-node' ],
        [ 'vm-define', 'n0-node', '--boot-nic', 1 ],
        [ 'vm-define', 'n0-node', '--memory', 4096, '--vcpus', 2, '--boot', 'network', '--boot-nic', 1,
          '--net', 'br-mgmt', '--mac', $MACS[0], '--net', 'br-db', '--mac', $MACS[1], '--replace' ],
        [ 'vm-start', 'n0-node', '--priority', 3 ] ], 'status, the probe, the re-define in place with the recorded MACs, start') or diag explain calls($f);
    ok((grep { /VM n0-node is defined with boot_nic none, the definition says 1; re-defining it in place/ } @{ $f->{log} }), 'logged');
    like(join(' ', @{ rec($f)->{vms}{'n0-node'}{define} }), qr/--boot network --boot-nic 1 /, 'the record keeps what it was defined with');
    is_deeply(rec($f)->{vms}{'n0-node'}{macs}, \@MACS, 'the MACs are unchanged');
    $f->{ce}{calls} = [];
    $wl->run('start', 'n0');
    is_deeply(scripts($f), [ 'vm-status', 'vm-start' ], 'the next start: defined as wanted, no re-define');
    # and back
    set_nic($f, undef);
    $f->{ce}{calls} = [];
    $wl->run('start', 'n0');
    is_deeply(calls($f), [
        [ 'vm-status', 'n0-node' ],
        [ 'vm-define', 'n0-node', '--memory', 4096, '--vcpus', 2, '--boot', 'network',
          '--net', 'br-mgmt', '--mac', $MACS[0], '--net', 'br-db', '--mac', $MACS[1], '--replace' ],
        [ 'vm-start', 'n0-node', '--priority', 3 ] ], 'boot_nic removed: re-defined without it, no probe') or diag explain calls($f);
    is_deeply(rec($f)->{vms}{'n0-node'}{define}, [ 'n0-node', '--memory', '4096', '--vcpus', '2', '--boot', 'network', '--net', 'br-mgmt', '--net', 'br-db' ],
        'the record is back to create\'s arguments');
    $f->{ce}{calls} = [];
    $wl->run('start', 'n0');
    is_deeply(scripts($f), [ 'vm-status', 'vm-start' ], 'and the next start does nothing more');
}

#--- a running guest is not re-defined (vm-define --replace needs it shut off): said, started as before
{
    my ($f, $wl) = created();
    set_nic($f, 0);
    $f->{ce}{out}{'vm-status'} = status_out('running');
    ok($wl->run('start', 'n0')->{ok}, 'start of a running guest ok');
    is_deeply(scripts($f), [ 'vm-status', 'vm-start' ], 'no re-define');
    ok((grep { /VM n0-node is 'running', so its boot_nic is not applied now/ } @{ $f->{log} }), 'the log says it waits for the next start');
}

#--- a guest the host lost (vm-status 4): re-defined with the option, no --replace; the edit does not refuse it
{
    my ($f, $wl) = created();
    set_nic($f, 1);
    $f->{ce}{rc}{'vm-status'} = 4;
    ok($wl->run('start', 'n0')->{ok}, 'start ok');
    is_deeply(calls($f)->[2], [ 'vm-define', 'n0-node', '--memory', 4096, '--vcpus', 2, '--boot', 'network', '--boot-nic', 1,
        '--net', 'br-mgmt', '--mac', $MACS[0], '--net', 'br-db', '--mac', $MACS[1] ], 're-defined with --boot-nic and the recorded MACs, no --replace') or diag explain calls($f);
    like(join(' ', @{ rec($f)->{vms}{'n0-node'}{define} }), qr/--boot-nic 1/, 'the record has it');
}

#--- an older node script: start refuses before it changes anything
{
    my ($f, $wl) = created();
    set_nic($f, 1);
    $f->{ce}{out}{'vm-status'} = status_out('shut off');
    $f->{ce}{rc}{'vm-define'} = [2];
    $f->{ce}{err}{'vm-define'} = ["[vm-define] unknown argument: --boot-nic\n"];
    my $e = err_of(sub { $wl->run('start', 'n0') });
    is($e && $e->kind, 'refused', 'start refused');
    like($e->message, qr/does not know --boot-nic/, 'with the cause');
    ok(!grep({ $_ eq 'vm-start' } @{ scripts($f) }), 'nothing started');
    is(scalar(grep { $_ eq 'vm-define' } @{ scripts($f) }), 1, 'only the probe ran');
}

#--- a guest without the field: the steps are what they were (no probe, no extra define)
{
    my ($f, $wl) = created();
    $f->{ce}{out}{'vm-status'} = status_out('shut off');
    $wl->run('start', 'n0');
    is_deeply(scripts($f), [ 'vm-status', 'vm-start' ], 'unset: status and start only');
    my $r = $wl->run('start', 'n0', dry_run => 1);
    is_deeply([ map { $_->{script} } @{ $r->{plan} } ], [ 'vm-status', 'vm-define', 'vm-start' ], 'unset: the dry-run plan is what it was');
}

#--- the dry run lists the in-place re-define and the probe
{
    my ($f, $wl) = created();
    set_nic($f, 1);
    my $r = $wl->run('start', 'n0', dry_run => 1);
    is_deeply([ map { $_->{script} } @{ $r->{plan} } ], [ 'vm-status', 'vm-define', 'vm-define', 'vm-define', 'vm-start' ], 'dry run: probe, the lost-guest define, the in-place define');
    like($r->{plan}[3]{only}, qr/only if n0-node is defined and shut off and its boot_nic \(1\) differs from the one it was defined with \(none\)/, 'dry run says when');
    is(scalar($f->{ce}->calls), 0, 'dry run sends nothing');
}

#--- set --boot-nic
{
    my ($f) = created();
    my $wl = $f->{wl}->();
    my $before = raw($f);
    my $r = HPS::Workload::Net::set_net($wl, 'n0', boot_nic => '1', dry_run => 1);
    is($r->{changes}[0]{now}, 1, 'dry run: the change is listed');
    is(raw($f), $before, 'dry run: nothing written');
    $r = HPS::Workload::Net::set_net($wl, 'n0', boot_nic => '1');
    is(stored($f)->{vms}[0]{boot_nic}, 1, 'set --boot-nic 1: stored as a number');
    like(join(' ', @{ $r->{notes} }), qr/boot_nic takes effect at the next hps-workload start of the VM after it is shut off/, 'the note says when');
    is_deeply([ $f->{ce}->calls ], [], 'no node is called');
    $r = HPS::Workload::Net::set_net($wl, 'n0', boot_nic => '1');
    is(scalar @{ $r->{changes} }, 0, 'the same value again is no change');
    $r = HPS::Workload::Net::set_net($wl, 'n0', boot_nic => '0');
    is(stored($f)->{vms}[0]{boot_nic}, 0, 'set --boot-nic 0');
    HPS::Workload::Net::set_net($wl, 'n0', boot_nic => 'none');
    ok(!exists stored($f)->{vms}[0]{boot_nic}, 'set --boot-nic none removes it');
    $before = raw($f);
    for my $bad ('x', '-1', '100', '', '1.5', 'None') {
        my $e = err_of(sub { HPS::Workload::Net::set_net($wl, 'n0', boot_nic => $bad) });
        is($e && $e->kind, 'usage', "set --boot-nic '$bad': usage");
    }
    my $e = err_of(sub { HPS::Workload::Net::set_net($wl, 'n0', boot_nic => '2') });
    like($e && $e->message, qr/boot_nic must be the index of one of its nets/, 'a NIC the VM does not have: the validator says so');
    $e = err_of(sub { HPS::Workload::Net::set_net($wl, 'n0', boot_nic => undef) });
    is($e && $e->kind, 'usage', 'an undefined value: usage');
    is(raw($f), $before, 'refusals changed nothing');
    my $g = StorageFixture::setup_workload();
    StorageFixture::write_def($g, StorageFixture::base_def());
    $e = err_of(sub { HPS::Workload::Net::set_net($g->{wl}->(), 't0', vm => 't0-app', boot_nic => '0') });
    like($e && $e->message, qr/boot_nic is only for a VM with "boot": "network"/, 'a disk-boot VM: refused');
}

#--- the CLI
{
    my ($f) = created();
    local $ENV{HPS_CONFIG_BASE}        = $f->{base};
    local $ENV{HPS_SYSTEM_REGISTRY}    = "$f->{base}/system.db";
    local $ENV{HPS_RESOURCES}          = $f->{base};
    local $ENV{HPS_WORKLOAD_NO_SYSLOG} = 1;
    my $run = sub { my $o = qx($^X -I$Bin/../lib/perl $Bin/../bin/hps-workload @_ 2>&1); return ($? >> 8, $o) };
    my ($rc, $out) = $run->('set n0 --boot-nic 1 --dry-run');
    is($rc, 0, 'cli set --boot-nic 1 --dry-run: 0') or diag $out;
    like($out, qr/boot_nic of VM n0-node: none -> 1/, 'it names the field');
    ok(!exists stored($f)->{vms}[0]{boot_nic}, 'dry run wrote nothing');
    ($rc, $out) = $run->('set n0 --vm n0-node --boot-nic 1');
    is($rc, 0, 'cli set --boot-nic 1: 0') or diag $out;
    is(stored($f)->{vms}[0]{boot_nic}, 1, 'stored');
    ($rc, $out) = $run->('set n0 --boot-nic none');
    is($rc, 0, 'cli set --boot-nic none: 0');
    ok(!exists stored($f)->{vms}[0]{boot_nic}, 'removed');
    for my $bad ('x', '-1', '123') {
        ($rc, $out) = $run->("set n0 --boot-nic $bad");
        is($rc, 2, "cli set --boot-nic $bad: usage (2)");
        like($out, qr/--boot-nic is a NIC number/, '... and says what is allowed');
    }
    ($rc, $out) = $run->('start n0 --boot-nic 1');
    is($rc, 2, 'cli: --boot-nic is only for set');
    like($out, qr/are only for set/, '... says so');
    ($rc, $out) = $run->('set n0 --vm n0-node');
    is($rc, 2, 'cli: --vm alone is usage');
    like($out, qr/--vm needs --provides-network, --priority, --boot-server or --boot-nic/, 'and names the new option');
    ($rc, $out) = $run->('--help');
    like($out, qr/set <name> \[--vm <vm>\].*\[--boot-nic <n\|none>\]/, 'usage names --boot-nic');
}

done_testing;
