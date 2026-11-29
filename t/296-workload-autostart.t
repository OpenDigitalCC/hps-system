#!/usr/bin/env perl
# hps-workload autostart (HPS::Workload::Autostart): after a compute host has
# returned from a restart, start the guests recorded running whose node state is
# not running, nodes and storage providers first then class 1 to 4; never a guest
# recorded stopped or suspended, never on a drained host, never with the cluster
# key workload_autostart off, never when the storage-up job did not finish with
# exit 0; one failure does not stop the rest and opens an issue that resolves
# when the guest is started or seen running.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Issues;
use HPS::Workload::Autostart;

# A node whose vm-status answers per guest: {vm => [answer, ...]}, the last answer
# stays. answer: a state word (rc 0), or 'notdef' (rc 4). A guest with no entry
# says 'shut off'. Every call is recorded by FakeCE.
package StateCE {
    our @ISA = ('FakeCE');
    # {down} set: the host does not answer (ping fails, every call fails as the dispatcher words it)
    sub ping { my ($self, $mac) = @_; push @{ $self->{pings} }, $mac; return $self->{down} ? 0 : 1 }
    sub call {
        my ($self, %c) = @_;
        if ($self->{down}) {
            push @{ $self->{calls} }, { %c };
            return { rc => 1, stdout => '', stderr => "host 'sch-001' is unreachable - no route to host or network down\n" };
        }
        my $r = $self->SUPER::call(%c);
        return $r unless $c{script} eq 'vm-status';
        my $vm = $c{args}[0];
        my $q = $self->{state}{$vm};
        my $a = ref $q eq 'ARRAY' ? (@$q > 1 ? shift @$q : $q->[0]) : ($q // 'shut off');
        return { rc => 4, stdout => '', stderr => "VM $vm not defined\n" } if $a eq 'notdef';
        return { rc => 0, stdout => "NIC $vm 0 - br-mgmt 52:54:00:00:00:aa vlans=-\nVM $vm $a\n", stderr => '' };
    }
}

sub node_def {
    my ($name, $class) = @_;
    return { name => $name, project => 'lab', class => $class,
        vms => [ { name => "$name-vm", memory_mib => 1024, vcpus => 1, boot => 'network', nets => ['mgmt'],
            disks => [ { name => 'd', size => '10G', legs => [ { host => $DrainFixture::HOST, pool => 'lab' } ] } ] } ] };
}

# fleet(): a host with a node VM (class 4), class 1, 3 and 4 guests recorded running, one
# stopped and one suspended. Every guest is shut off on the node, as after a host restart.
sub fleet {
    my %o = @_;
    my ($f, $wl) = DrainFixture::setup(%o);
    bless $f->{ce}, 'StateCE';
    StorageFixture::write_def($f, node_def('nodew', 4));
    $wl->run('create', 'nodew');
    $wl->run('start', 'nodew');
    DrainFixture::make($f, $wl, 'batch', 4);
    DrainFixture::make($f, $wl, 'plain', 3);
    DrainFixture::make($f, $wl, 'core', 1);
    DrainFixture::make($f, $wl, 'off', 2, 'stopped');
    DrainFixture::make($f, $wl, 'held', 2, 'suspended');
    DrainFixture::reset_calls($f);
    $f->{ce}{state} = {};
    return ($f, $wl);
}

sub autostart { my ($wl, @a) = @_; return HPS::Workload::Autostart::autostart($wl, $DrainFixture::HOST, @a) }
sub starts { my ($f) = @_; return [ map { $_->{args}[0] } grep { $_->{script} eq 'vm-start' } $f->{ce}->calls ] }
sub issues { my ($f) = @_; return HPS::Issues->new(registry => $f->{reg}, logger => sub { }) }
sub open_issues { my ($f) = @_; return [ grep { $_->{kind} eq 'guest-not-running' } issues($f)->list ] }
sub events { my ($f) = @_; return grep { /HPS-(?:EVENT|ALERT) pri=\S+ kind=workload subject=\S+ state=\S+ autostart / } @{ $f->{log} } }
sub guest { my ($r, $w) = @_; my ($g) = grep { $_->{workload} eq $w } @{ $r->{guests} }; return $g }

#--- the plan: what it would check, in order; a dry run sends nothing
{
    my ($f, $wl) = fleet();
    my $r = autostart($wl, dry_run => 1);
    is($r->{outcome}, 'plan', 'dry run: plan');
    is($r->{exit}, 0, 'exit 0');
    is_deeply([ map { $_->{workload} } @{ $r->{guests} } ], [qw(nodew core plain batch)],
        'order: the node and storage provider first (even at class 4), then class 1, 3, 4');
    is_deeply([ map { $_->{first} } @{ $r->{guests} } ], [ 1, 0, 0, 0 ], 'only the node is flagged first');
    ok($r->{guests}[0]{provides_storage}, 'it provides storage (network boot with disks)');
    ok($r->{guests}[0]{node}, 'and is a node');
    is_deeply([ map {"$_->{workload}:$_->{state}"} @{ $r->{idle} } ], [ 'held:suspended', 'off:stopped' ], 'stopped and suspended guests are left as they are');
    is(scalar(() = $f->{ce}->calls), 0, 'a dry run makes no node call');
    is(scalar(() = events($f)), 0, 'and logs nothing');
    like(HPS::Workload::Autostart::render($r), qr/^autostart would check these in this order and start those the node says are not running$/m, 'text says so');
    like(HPS::Workload::Autostart::render($r), qr/left as it is: held\/held-vm \(recorded suspended\)/, 'text lists what is left');
}

#--- the real run: every guest recorded running and shut off is started, in that order
{
    my ($f, $wl) = fleet();
    my $r = autostart($wl);
    is($r->{outcome}, 'started', 'outcome started');
    is($r->{exit}, 0, 'exit 0');
    is_deeply(starts($f), [qw(nodew-vm core-vm plain-vm batch-vm)], 'vm-start in the order: node first, then class 1, 3, 4')
        or diag explain starts($f);
    is_deeply([ map { $_->{result} } @{ $r->{guests} } ], [ ('started') x 4 ], 'every result started');
    is(DrainFixture::state($f, 'off'), 'stopped', 'a guest recorded stopped is left stopped');
    is(DrainFixture::state($f, 'held'), 'suspended', 'a guest recorded suspended is left suspended');
    is_deeply([ grep { $_ eq 'off-vm' || $_ eq 'held-vm' } map { $_->{args}[0] } grep { $_->{script} =~ /^vm-/ } $f->{ce}->calls ], [], 'no node call names them');
    is_deeply([ map { DrainFixture::state($f, $_) } qw(nodew core plain batch) ], [ ('running') x 4 ], 'the records say running');
    my @ev = events($f);
    ok(scalar(grep { /state=started autostart sch-001: core\/core-vm started$/ } @ev), 'event: a guest started');
    ok(scalar(grep { /subject=off\/off-vm state=done autostart sch-001: off\/off-vm left as it is: recorded stopped$/ } @ev), 'event: a guest left as it is, and why');
    ok(scalar(grep { /subject=held\/held-vm state=done autostart sch-001: held\/held-vm left as it is: recorded suspended$/ } @ev), 'event: the suspended one too');
    like($ev[-1], qr/subject=sch-001 state=done autostart sch-001: 4 of 4 guest\(s\) started/, 'event: the summary');
    is(scalar(@{ open_issues($f) }), 0, 'no issue');
}

#--- a guest the node says is running, or paused, is not started; one the host no longer has is
{
    my ($f, $wl) = fleet();
    $f->{ce}{state} = { 'core-vm' => 'running', 'plain-vm' => 'paused', 'batch-vm' => 'notdef' };
    my $r = autostart($wl);
    is($r->{outcome}, 'started', 'outcome started');
    is(guest($r, 'core')->{result}, 'skipped', 'running: skipped');
    like(guest($r, 'core')->{reason}, qr/the node says it is running/, 'with the reason');
    is(guest($r, 'plain')->{result}, 'skipped', 'paused: skipped');
    like(guest($r, 'plain')->{reason}, qr/paused; the healer resumes/, 'with the reason');
    is_deeply(starts($f), [qw(nodew-vm batch-vm)], 'the others are started (a guest the host lost goes through start, which re-defines it)');
    my @defines = map { $_->{args}[0] } grep { $_->{script} eq 'vm-define' } $f->{ce}->calls;
    is_deeply(\@defines, ['batch-vm'], 'start re-defined the guest vm-status said was not defined');
}

#--- a network provider (a router) starts after nodes and storage providers, before the ordinary guests
{
    my ($f, $wl) = fleet();
    # a class 4 router, declared; and a class 3 guest of the same name range that is no router
    my $d = DrainFixture::wdef('zrouter', 4);
    $d->{vms}[0]{provides_network} = JSON::PP::true;
    StorageFixture::write_def($f, $d);
    $wl->run('create', 'zrouter');
    $wl->run('start', 'zrouter');
    DrainFixture::make($f, $wl, 'aplain', 3);
    DrainFixture::reset_calls($f);
    ok(DrainFixture::rec($f, 'zrouter')->{vms}{'zrouter-vm'}{provides_network}, 'the flag is carried into the record');
    ok(!exists DrainFixture::rec($f, 'aplain')->{vms}{'aplain-vm'}{provides_network}, 'and absent from a record of a VM without it');
    my $r = autostart($wl, dry_run => 1);
    is_deeply([ map { $_->{workload} } @{ $r->{guests} } ], [qw(nodew zrouter core aplain plain batch)],
        'order: node, then the router (class 4, last by name), then class 1, 3, 4');
    is_deeply([ map { $_->{network} } @{ $r->{guests} } ], [ 0, 1, 0, 0, 0, 0 ], 'only the router is a network provider');
    like(HPS::Workload::Autostart::render($r), qr/^  zrouter\/zrouter-vm\s+class 4  network provider, would be checked/m, 'dry-run text says network provider');
    like(HPS::Workload::Autostart::render($r), qr/^  nodew\/nodew-vm\s+class 4  node or storage provider, would be/m, 'and still says node or storage provider');
    $r = autostart($wl);
    is_deeply(starts($f), [qw(nodew-vm zrouter-vm core-vm aplain-vm plain-vm batch-vm)], 'vm-start in that order');

    # a record that has the flag but a definition that does not (or the reverse) is still a router; neither: ordinary
    DrainFixture::reset_calls($f);
    DrainFixture::set_rec($f, 'zrouter', sub { delete $_[0]{vms}{'zrouter-vm'}{provides_network} });
    StorageFixture::write_def($f, DrainFixture::wdef('zrouter', 4));
    $r = autostart($wl, dry_run => 1);
    is_deeply([ map { $_->{workload} } @{ $r->{guests} } ], [qw(nodew core aplain plain batch zrouter)], 'neither flag: an ordinary class 4 guest');

    # validation
    my $bad = DrainFixture::wdef('badflag', 3);
    $bad->{vms}[0]{provides_network} = 'yes';
    StorageFixture::write_def($f, $bad);
    my $e = eval { $wl->load('badflag'); 1 } ? undef : $@;
    like($e ? (ref $e ? $e->message : $e) : '', qr/provides_network must be true or false/, 'a flag that is not a boolean is refused');
    $bad->{vms}[0]{provides_network} = JSON::PP::false;
    StorageFixture::write_def($f, $bad);
    is($wl->load('badflag')->{vms}[0]{provides_network}, 0, 'false is accepted and is 0');
}

#--- the cluster key
{
    my ($f, $wl) = fleet();
    $f->{reg}->cluster_set('lab', 'workload_autostart', 'off');
    my $r = autostart($wl);
    is($r->{outcome}, 'off', 'workload_autostart=off: outcome off');
    is($r->{exit}, 0, 'exit 0');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call, not even a status');
    like((events($f))[0], qr/state=done autostart sch-001: workload_autostart is off; no guest is started/, 'logged');
    my $p = autostart($wl, dry_run => 1);
    is($p->{outcome}, 'plan', 'a dry run still shows the order');
    like($p->{notes}[0], qr/workload_autostart is off: a real run starts nothing/, 'and says a real run starts nothing');

    $f->{reg}->cluster_set('lab', 'workload_autostart', 'maybe');
    DrainFixture::reset_calls($f);
    $r = autostart($wl);
    is($r->{mode}, 'on', 'an unknown value is treated as the default, on');
    is_deeply($r->{warnings}, ["workload_autostart='maybe' is not on or off; using on"], 'and reported');
    ok(scalar(grep { /HPS-ALERT pri=warning kind=workload subject=autostart state=bad-setting / } @{ $f->{log} }), 'as a warning event');
    is(scalar(@{ starts($f) }), 4, 'and the guests are started');

    $f->{reg}->cluster_set('lab', 'workload_autostart', 'ON');
    is((HPS::Workload::Autostart::mode('ON'))[0], 'on', 'the value is case-insensitive');
    is_deeply([ HPS::Workload::Autostart::mode(undef) ], [ 'on', undef ], 'unset is on, silently');
}

#--- a drained host: undrain owns its guests
{
    my ($f, $wl) = fleet();
    $f->{reg}->host_set($StorageFixture::MAC, 'drain', { state => 'drained', guests => [] });
    my $r = autostart($wl);
    is($r->{outcome}, 'draining', 'a host carrying the drain mark: draining');
    is($r->{exit}, 0, 'exit 0');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    like((events($f))[0], qr/autostart sch-001: the host carries the host key drain; nothing started/, 'logged');
}

#--- the mark appearing while it runs (an undrain, a drain started by hand) stops the rest
{
    my ($f, $wl) = fleet();
    my $n = 0;
    my $r = autostart($wl, start => sub {
        my ($w, $vm) = @_;
        $wl->run('start', $w, vm => $vm);
        $f->{reg}->host_set($StorageFixture::MAC, 'drain', { state => 'draining', guests => [] }) if ++$n == 1;
    });
    is_deeply(starts($f), ['nodew-vm'], 'only the guest before the mark was started');
    is_deeply([ map { $_->{result} } @{ $r->{guests} } ], [ 'started', ('skipped') x 3 ], 'the rest are skipped');
    like(guest($r, 'core')->{reason}, qr/host key drain; undrain owns its guests/, 'with the reason');
}

#--- a guest stopped by someone since the survey is not started
{
    my ($f, $wl) = fleet();
    my $r = autostart($wl, start => sub {
        my ($w, $vm) = @_;
        DrainFixture::set_rec($f, 'plain', sub { $_[0]{vms}{'plain-vm'}{state} = 'stopped' });
        $wl->run('start', $w, vm => $vm);
    });
    is(guest($r, 'plain')->{result}, 'skipped', 'recorded stopped by the time it is its turn: skipped');
    like(guest($r, 'plain')->{reason}, qr/recorded stopped now, not running/, 'with the reason');
}

#--- the storage-up job gate
{
    my ($f, $wl) = fleet();
    package Jobs { sub new { bless { r => $_[1] }, $_[0] } sub result { $_[0]{r}{ $_[1] } } }
    my $jobs = Jobs->new({ aaaa0001 => { exit => 0 }, aaaa0002 => { exit => 1 }, aaaa0003 => undef });
    my $r = autostart($wl, after_job => 'aaaa0002', jobs => $jobs);
    is($r->{outcome}, 'storage-not-up', 'the storage-up job failed: nothing starts');
    is($r->{exit}, 1, 'exit 1');
    like($r->{reason}, qr/storage-up job aaaa0002 failed \(exit 1\)/, 'says which and why');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    like((events($f))[0], qr/HPS-ALERT pri=warning kind=workload subject=sch-001 state=failed autostart sch-001: nothing started: the storage-up job aaaa0002 failed/, 'a warning event');
    $r = autostart($wl, after_job => 'aaaa0003', jobs => $jobs);
    is($r->{outcome}, 'storage-not-up', 'no result yet: nothing starts');
    like($r->{reason}, qr/has no result yet/, 'says so');
    $r = autostart($wl, after_job => 'aaaa0002', jobs => $jobs, dry_run => 1);
    is($r->{outcome}, 'plan', 'a dry run still shows the order');
    like($r->{notes}[0], qr/a real run would start nothing: the storage-up job aaaa0002 failed/, 'and what a real run would do');
    is(scalar(() = $f->{ce}->calls), 0, 'with no node call');
    $r = autostart($wl, after_job => 'aaaa0001', jobs => $jobs);
    is($r->{outcome}, 'started', 'storage-up job exited 0: the guests start');
    is(scalar(@{ starts($f) }), 4, 'all four');
}

#--- the net-up job gate (after_net_job): the same principle as the storage-up
{
    my ($f, $wl) = fleet();
    package NetJobs { sub new { bless { r => $_[1] }, $_[0] } sub result { $_[0]{r}{ $_[1] } } }
    my $jobs = NetJobs->new({ bbbb0001 => { exit => 0 }, bbbb0002 => { exit => 3 }, bbbb0003 => undef, aaaa0001 => { exit => 0 }, aaaa0002 => { exit => 1 } });
    my $r = autostart($wl, after_net_job => 'bbbb0002', jobs => $jobs);
    is($r->{outcome}, 'net-not-up', 'the net-up job failed: nothing starts');
    is($r->{exit}, 1, 'exit 1');
    like($r->{reason}, qr/net-up job bbbb0002 failed \(exit 3\)/, 'says which and why');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    like((events($f))[0], qr/HPS-ALERT pri=warning kind=workload subject=sch-001 state=failed autostart sch-001: nothing started: the net-up job bbbb0002 failed/, 'a warning event');
    $r = autostart($wl, after_net_job => 'bbbb0003', jobs => $jobs);
    is($r->{outcome}, 'net-not-up', 'no result yet: nothing starts');
    like($r->{reason}, qr/net-up job bbbb0003 has no result yet/, 'says so');
    $r = autostart($wl, after_net_job => 'bbbb0002', jobs => $jobs, dry_run => 1);
    is($r->{outcome}, 'plan', 'a dry run still shows the order');
    like($r->{notes}[0], qr/a real run would start nothing: the net-up job bbbb0002 failed/, 'and what a real run would do');
    $r = autostart($wl, after_net_job => 'bbbb0001', jobs => $jobs);
    is($r->{outcome}, 'started', 'net-up job exited 0: the guests start');
    is(scalar(@{ starts($f) }), 4, 'all four');
    # both named (a storage host): each must have exited 0
    ($f, $wl) = fleet();
    $r = autostart($wl, after_net_job => 'bbbb0001', after_job => 'aaaa0002', jobs => $jobs);
    is($r->{outcome}, 'storage-not-up', 'net-up fine, storage-up failed: nothing starts, storage-not-up');
    $r = autostart($wl, after_net_job => 'bbbb0002', after_job => 'aaaa0001', jobs => $jobs);
    is($r->{outcome}, 'net-not-up', 'net-up failed, storage-up fine: nothing starts, net-not-up');
    is(scalar(() = $f->{ce}->calls), 0, 'no node call');
    $r = autostart($wl, after_net_job => 'bbbb0001', after_job => 'aaaa0001', jobs => $jobs);
    is($r->{outcome}, 'started', 'both exited 0: the guests start');
    # no net-up named (none was queued): as before
    ($f, $wl) = fleet();
    $r = autostart($wl, after_job => 'aaaa0001', jobs => $jobs);
    is($r->{outcome}, 'started', 'no net-up named: the storage-up gate alone, as before');
    ($f, $wl) = fleet();
    like(HPS::Workload::Autostart::render(autostart($wl, after_net_job => 'bbbb0002', jobs => $jobs)), qr/net-up job bbbb0002 failed/, 'the text carries the reason');
}

#--- one failure does not stop the rest, opens an issue, and the issue resolves
{
    my ($f, $wl) = fleet();
    $f->{ce}{rc}{'vm-start'} = [ 0, 3, 0, 0 ];    # the second, core-vm, is refused
    $f->{ce}{err}{'vm-start'} = [ '', "[vm-start] refused: a disk is missing\n" ];
    my $r = autostart($wl);
    is($r->{outcome}, 'failed', 'outcome failed');
    is($r->{exit}, 1, 'exit 1');
    is_deeply([ map { $_->{result} } @{ $r->{guests} } ], [ 'started', 'failed', 'started', 'started' ], 'the others are still started');
    is_deeply(starts($f), [qw(nodew-vm core-vm plain-vm batch-vm)], 'every guest was tried');
    like(guest($r, 'core')->{error}, qr/vm-start exited 3: .*a disk is missing/, 'the failure line is kept');
    is(DrainFixture::state($f, 'core'), 'running', 'the record is not changed by a failed start');
    my @i = @{ open_issues($f) };
    is(scalar(@i), 1, 'one issue');
    is($i[0]{key}, 'guest-not-running:core:core-vm', 'key: workload and VM');
    is($i[0]{severity}, 'warning', 'a warning');
    is($i[0]{opened_by}, 'hps-workload autostart', 'the issue records who opened it');
    is_deeply($i[0]{fields}, { workload => 'core', vm => 'core-vm', host => 'sch-001' }, 'fields: workload, VM, host');
    like($i[0]{summary}, qr/workload core VM core-vm on sch-001 is recorded running but could not be started after the host restart: .*a disk is missing/, 'summary names workload, VM, host and the failure');
    ok(scalar(grep { /HPS-ALERT pri=warning kind=workload subject=core\/core-vm state=failed autostart sch-001: start of core\/core-vm failed: / } @{ $f->{log} }), 'a warning event');
    like(HPS::Workload::Autostart::render($r), qr/^autostart INCOMPLETE: not started: core\/core-vm\./m, 'text');

    # run again: the guest starts now, the issue resolves
    DrainFixture::reset_calls($f);
    $f->{ce}{rc}{'vm-start'} = [];
    $f->{ce}{state} = { map { $_ => 'running' } qw(nodew-vm plain-vm batch-vm) };
    $r = autostart($wl);
    is($r->{outcome}, 'started', 'second run: started');
    is_deeply(starts($f), ['core-vm'], 'only the guest that is not running is started');
    is(scalar(@{ open_issues($f) }), 0, 'the issue is resolved');
    my ($res) = grep { $_->{key} eq 'guest-not-running:core:core-vm' } issues($f)->list(all => 1);
    is($res->{state}, 'resolved', 'state resolved');
    is($res->{resolution}{by}, 'healer', 'resolution by the healer');
    like($res->{resolution}{result}, qr/started by autostart after the host restart/, 'with its evidence');
}

#--- the issue also resolves when the guest is found running
{
    my ($f, $wl) = fleet();
    $f->{ce}{rc}{'vm-start'} = [ 0, 3, 0, 0 ];
    autostart($wl);
    is(scalar(@{ open_issues($f) }), 1, 'fixture: the issue is open');
    $f->{ce}{state} = { 'core-vm' => 'running', map { $_ => 'running' } qw(nodew-vm plain-vm batch-vm) };
    DrainFixture::reset_calls($f);
    my $r = autostart($wl);
    is(guest($r, 'core')->{result}, 'skipped', 'the guest is found running: skipped');
    is(scalar(@{ open_issues($f) }), 0, 'and its issue is resolved');
    is(scalar(@{ starts($f) }), 0, 'nothing is started');
}

#--- a run queued by the retry on storage arrival (on_storage_arrival): a host that does not answer is skipped whole
{
    my ($f, $wl) = fleet();
    $f->{ce}{down} = 1;
    my $r = autostart($wl, on_storage_arrival => 1);
    is($r->{outcome}, 'not-answering', 'retry-originated, host down: not-answering');
    is($r->{exit}, 0, 'exit 0');
    is(scalar(@{ $f->{ce}{pings} // [] }), 1, 'one ping, before the guest loop');
    is(scalar(() = $f->{ce}->calls), 0, 'no vm-status and no vm-start: no node call at all');
    is(scalar(@{ open_issues($f) }), 0, 'no issue raised');
    is(scalar(grep { /HPS-ALERT/ } @{ $f->{log} }), 0, 'no alert');
    my @ev = events($f);
    is(scalar(@ev), 1, 'one event line');
    like($ev[0], qr/HPS-EVENT pri=info kind=workload subject=sch-001 state=done autostart sch-001: not answering; not retried on storage arrival: its own pairing runs autostart$/, 'the line says why');
    like(HPS::Workload::Autostart::render($r), qr/not retried on storage arrival: its own pairing runs autostart/, 'text');
    is(DrainFixture::state($f, 'core'), 'running', 'records untouched');
}

#--- the same condition on an ordinary run is unchanged: every guest fails and raises its issue
{
    my ($f, $wl) = fleet();
    $f->{ce}{down} = 1;
    my $r = autostart($wl);
    is($r->{outcome}, 'failed', 'ordinary run, host down: failed as before');
    is($r->{exit}, 1, 'exit 1');
    is(scalar(@{ $f->{ce}{pings} // [] }), 0, 'no ping on an ordinary run');
    is(scalar(@{ open_issues($f) }), 4, 'an issue per guest');
    ok(scalar(grep { /HPS-ALERT/ } @{ $f->{log} }), 'alerts');
}

#--- a retry-originated run on an answering host starts the waiting guest and closes its issue; the rest is as usual
{
    my ($f, $wl) = fleet();
    $f->{ce}{rc}{'vm-start'} = [ 0, 3, 0, 0 ];
    $f->{ce}{err}{'vm-start'} = [ '', "[vm-start] refused: a disk is missing\n" ];
    my $r = autostart($wl, on_storage_arrival => 1);
    is($r->{outcome}, 'failed', 'answering host: a real failure still fails');
    is(scalar(@{ $f->{ce}{pings} // [] }), 1, 'pinged once');
    is(scalar(@{ open_issues($f) }), 1, 'and still raises its issue');
    ok(scalar(grep { /HPS-ALERT pri=warning kind=workload subject=core\/core-vm state=failed / } @{ $f->{log} }), 'and alerts');
    is(DrainFixture::state($f, 'off'), 'stopped', 'recorded stopped stays stopped');
    DrainFixture::reset_calls($f);
    $f->{ce}{rc}{'vm-start'} = [];
    $f->{ce}{state} = { map { $_ => 'running' } qw(nodew-vm plain-vm batch-vm) };
    $r = autostart($wl, on_storage_arrival => 1);
    is($r->{outcome}, 'started', 'the leg arrived: started');
    is_deeply(starts($f), ['core-vm'], 'the waiting guest is started');
    is(scalar(@{ open_issues($f) }), 0, 'its issue is closed');
}

#--- an unreadable record: reported, the rest of the host is still handled
{
    my ($f, $wl) = fleet();
    my $file = "$f->{base}/clusters/lab/cluster.db/workload_off.json";
    open(my $fh, '>', $file) or die "$file: $!";
    print {$fh} 'not json';
    close $fh;
    my $r = autostart($wl);
    is(scalar(@{ $r->{problems} }), 1, 'one problem');
    like($r->{problems}[0], qr/workload off: its record .* cannot be read/, 'named');
    is(scalar(@{ starts($f) }), 4, 'the other guests are started');
    ok(scalar(grep { /HPS-ALERT pri=warning kind=workload subject=sch-001 state=unreadable autostart sch-001: workload off: / } @{ $f->{log} }), 'and a warning event says the record could not be read');
}

#--- nothing recorded running
{
    my ($f, $wl) = DrainFixture::setup();
    DrainFixture::make($f, $wl, 'off', 3, 'stopped');
    my $r = autostart($wl);
    is($r->{outcome}, 'nothing-to-do', 'nothing recorded running: nothing to do');
    is($r->{exit}, 0, 'exit 0');
    like(HPS::Workload::Autostart::render($r), qr/\(no guest is recorded running on sch-001\)/, 'text');
    my $e = eval { HPS::Workload::Autostart::autostart($wl, 'nohost'); 1 } ? undef : $@;
    is($e && $e->kind, 'notfound', 'a host the registry does not know: not found');
}

done_testing;
