#!/usr/bin/env perl
# Rebuild R1, L4: the cluster's machines start with the base, in order, with nobody there. A base host's machines are
# storage hosts (a whole disk of the host) and compute hosts (no disk), all booting from the network. Autostart of a base
# host needs no storage host up (their disks are host disks or none), starts them by the definition's order key
# (priority: storage before compute), tries the next one after one fails to start with one issue per failure, never
# starts a machine the operator stopped on purpose, and starts each next one after the previous has been STARTED (the
# libvirt state), not after it has finished booting. What stays as it was: the ordinary host's order, the gates.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Issues;
use HPS::Placement;
use HPS::Workload::Autostart;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };

package StateCE {
    our @ISA = ('FakeCE');
    sub ping { return 1 }
    sub call {
        my ($self, %c) = @_;
        my $r = $self->SUPER::call(%c);
        return $r unless $c{script} eq 'vm-status';
        my $vm = $c{args}[0];
        my $a = $self->{state}{$vm} // 'shut off';
        return { rc => 4, stdout => '', stderr => "VM $vm not defined\n" } if $a eq 'notdef';
        return { rc => 0, stdout => "NIC $vm 0 - br-mgmt 52:54:00:00:00:aa vlans=-\nVM $vm $a\n", stderr => '' };
    }
}

my %DISK = ('sch-a' => 'ata-FAKE_SSD_A', 'sch-b' => 'ata-FAKE_SSD_B');
sub machine {
    my ($wname, $vm, %o) = @_;
    return { name => $wname, project => 'lab', vms => [ { name => $vm, memory_mib => $o{mem} // 1024, vcpus => 1, boot => 'network', nets => ['mgmt'],
        compute_host => $DrainFixture::HOST, (defined $o{priority} ? (priority => $o{priority}) : ()),
        ($DISK{$vm} ? (disks => [ { name => 'data', host_disk => $DISK{$vm} } ]) : ()) } ] };
}

# the base: the five machines of the plan, workload names chosen so that the order by name (compute first) is NOT the order wanted
my @FLEET = ([ 'zz-sa', 'sch-a' ], [ 'zz-sb', 'sch-b' ], [ 'aa-t1', 'tch-1' ], [ 'aa-t2', 'tch-2' ], [ 'aa-t3', 'tch-3', priority => 2 ]);
my @WANT = qw(sch-a sch-b tch-3 tch-1 tch-2);

sub fleet {
    my (%o) = @_;
    my ($f, $wl) = DrainFixture::setup(%o);
    bless $f->{ce}, 'StateCE';
    $f->{reg}->host_set($StorageFixture::MAC, 'TYPE', 'BASE') unless $o{ordinary};
    for my $m (@FLEET) {
        my ($w, $vm, @o) = @$m;
        StorageFixture::write_def($f, machine($w, $vm, @o));
        $wl->run('create', $w);
        $wl->run('start', $w);
    }
    # the base was powered off and on: it runs from RAM, so it has lost every definition; the records still say running
    $f->{ce}{state}{ $_->[1] } = 'notdef' for @FLEET;
    DrainFixture::reset_calls($f);
    return ($f, $wl);
}
sub starts { my ($f) = @_; return [ map { $_->{args}[0] } grep { $_->{script} eq 'vm-start' } $f->{ce}->calls ] }
sub issues { my ($f) = @_; return [ grep { $_->{kind} eq 'guest-not-running' } HPS::Issues->new(registry => $f->{reg}, logger => sub { })->list ] }

#=== the order key: storage before compute on a base; the ordinary host's order is as it was
{
    my ($f, $wl) = fleet();
    my $s = HPS::Workload::Autostart::survey($wl, $StorageFixture::MAC);
    is(scalar @{ $s->{running} }, 5, 'five machines recorded running on the base');
    ok((!grep { !$_->{node} } @{ $s->{running} }), 'every one of them is a node or infrastructure (it boots from the network)');
    is_deeply({ map { $_->{vm} => $_->{priority} } @{ $s->{running} } }, { 'sch-a' => 1, 'sch-b' => 1, 'tch-1' => 3, 'tch-2' => 3, 'tch-3' => 2 },
        'the survey carries the definition\'s priority: a storage host 1 by default, a compute host 3, an explicit 2');
    my @base = map { $_->{vm} } @{ HPS::Workload::Autostart::plan($s->{running}, base => 1) };
    is_deeply(\@base, \@WANT, 'base plan: the definition\'s order key, storage before compute');
    my @plain = map { $_->{vm} } @{ HPS::Workload::Autostart::plan($s->{running}) };
    is_deeply(\@plain, [qw(tch-1 tch-2 tch-3 sch-a sch-b)], 'an ordinary host\'s plan is as it was: nodes and storage providers by class, then workload name');
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001', dry_run => 1);
    is_deeply([ map { $_->{vm} } @{ $r->{guests} } ], \@WANT, 'the dry run of the verb shows the base order');
    ok($r->{base}, 'and says the host is a base');
}
{
    my ($f, $wl) = fleet(ordinary => 1);
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001', dry_run => 1);
    is_deeply([ map { $_->{vm} } @{ $r->{guests} } ], [qw(tch-1 tch-2 tch-3 sch-a sch-b)], 'the same machines on a host that is not a base: the ordinary order');
    ok(!$r->{base}, 'and no base flag');
}

#=== autostart of the base: no storage host needed, started one after the other
{
    my ($f, $wl) = fleet();
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'started', 'outcome started');
    is($r->{exit}, 0, 'exit 0');
    is_deeply(starts($f), \@WANT, 'vm-start in the order: sch-a, sch-b, then the compute hosts by priority');
    my %seen;
    $seen{$_->{script}}++ for $f->{ce}->calls;
    is_deeply([ sort keys %seen ], [qw(vm-define vm-start vm-status)],
        'no storage call, no mirror, no export, no iSCSI: only vm-status, vm-define (the node lost them) and vm-start');
    # each next one is called only after the previous vm-start has returned (started: the libvirt state, not the guest's boot)
    my @order = map { "$_->{script}:$_->{args}[0]" } $f->{ce}->calls;
    my @starts_at = grep { $order[$_] =~ /^vm-start:/ } 0 .. $#order;
    for my $i (1 .. $#starts_at) {
        my @between = @order[ $starts_at[ $i - 1 ] + 1 .. $starts_at[$i] ];
        my %vm = map { /:(.+)\z/ ? ($1 => 1) : () } @between;
        is(scalar(keys %vm), 1, "the calls between two starts are all of the one machine that starts next (start " . ($i + 1) . ')');
    }
    is(scalar(grep { /boot|probe|wait|ready/ } map { $_->{script} } $f->{ce}->calls), 0, 'nothing waits for a guest to finish booting');
    is(scalar(@{ issues($f) }), 0, 'no issue');
}
{
    # no storage-up job is named by the hook for a base (it has no pool): the gate has nothing to wait for. A job that is named is still held to.
    my ($f, $wl) = fleet();
    my $jobs = bless { r => { 7 => { exit => 1 } } }, 'JobsStub';
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001', after_job => 7, jobs => $jobs);
    is($r->{outcome}, 'storage-not-up', 'the gate of a named job is as it was (the hook names none for a base)');
    is_deeply(starts($f), [], 'and nothing is started then');
    $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'started', 'with no job named it starts');
}
{
    package JobsStub;
    sub result { return $_[0]{r}{ $_[1] } }
}

#=== a machine that fails to start does not stop the next one; one issue per failure
{
    my ($f, $wl) = fleet();
    my @tried;
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001', start => sub {
        my ($w, $vm) = @_;
        push @tried, $vm;
        die "libvirt: cannot start $vm\n" if $vm eq 'sch-b' || $vm eq 'tch-1';
        $wl->run('start', $w, vm => $vm);
    });
    is_deeply(\@tried, \@WANT, 'every machine is tried, in order, whatever failed before it');
    is($r->{outcome}, 'failed', 'outcome failed');
    is($r->{exit}, 1, 'exit 1');
    is_deeply([ sort map { "$_->{workload}/$_->{vm}" } grep { $_->{result} eq 'failed' } @{ $r->{guests} } ], [ 'aa-t1/tch-1', 'zz-sb/sch-b' ], 'the two that failed');
    is_deeply([ map { $_->{vm} } grep { $_->{result} eq 'started' } @{ $r->{guests} } ], [qw(sch-a tch-3 tch-2)], 'the others started');
    my @i = @{ issues($f) };
    is(scalar @i, 2, 'one issue per failure');
    is_deeply([ sort map { $_->{key} } @i ], [ 'guest-not-running:aa-t1:tch-1', 'guest-not-running:zz-sb:sch-b' ], 'each keyed by its workload and VM');
    # run again: both start now, and their issues resolve
    my $r2 = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r2->{outcome}, 'started', 'a second run starts them');
    is(scalar(@{ issues($f) }), 0, 'and the issues are resolved');
}

#=== a machine the operator stopped on purpose is not started
{
    my ($f, $wl) = fleet();
    $f->{ce}{state}{'tch-2'} = 'running';
    $wl->run('stop', 'aa-t2', vm => 'tch-2');
    $f->{ce}{state}{'tch-2'} = 'notdef';
    is($f->{reg}->cluster_get_json('lab', 'workload_aa-t2')->{vms}{'tch-2'}{state}, 'stopped', 'a stop records the machine stopped');
    DrainFixture::reset_calls($f);
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'started', 'the rest start');
    is_deeply(starts($f), [qw(sch-a sch-b tch-3 tch-1)], 'the stopped machine is not started, the others are, in order');
    is_deeply([ map { "$_->{workload}/$_->{vm}:$_->{state}" } @{ $r->{idle} } ], ['aa-t2/tch-2:stopped'], 'it is left as it is, and said so');
}

#=== the settings that stop an autostart stop a base's too
{
    my ($f, $wl) = fleet();
    $f->{reg}->cluster_set('lab', 'workload_autostart', 'off');
    my $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'off', 'workload_autostart=off starts nothing on a base');
    $f->{reg}->cluster_set('lab', 'workload_autostart', 'on');
    $f->{reg}->host_set($StorageFixture::MAC, 'drain', { state => 'drained', guests => [] });
    $r = HPS::Workload::Autostart::autostart($wl, 'sch-001');
    is($r->{outcome}, 'draining', 'a drained base starts nothing');
    is_deeply(starts($f), [], 'no start call');
}

done_testing;
