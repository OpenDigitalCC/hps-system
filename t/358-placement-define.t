#!/usr/bin/env perl
# The choice of host at tenant define (docs/TENANTS.md, "Placement"): HPS::Workload::Tenant::prepare and
# HPS::Workload define under an allocation that names several compute hosts, in process, with the node's
# memory limit of each host stubbed. One host is as before; several: spread, then memory, then name; a workload
# of several VMs; each reason a host is passed over; no candidate (what the tenant is told, what the log holds);
# apart_from; the operator's define of apart_from; and what the stored definition holds.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Log;
use HPS::Placement;
use HPS::Workload::Tenant;

# a refusal that escapes a test is shown as its text, not as an object
$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my @DISK = (disk_hosts => [ 'sch-001', 'sch-002' ]);
my %LIMIT;    # host name => MiB (undef: the node cannot be read)

# fresh(): the fixture with compute hosts ca, cb, cc (paired) and storage hosts sch-001, sch-002; a driver whose limits come from %LIMIT.
sub fresh {
    my ($f, undef, $tmp, $env) = TenantFixture::setup();
    TenantFixture::add_compute($f, 'ca', 'cb', 'cc');
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 10000, 'sch-002' => 10000, 'tch-001' => 10000);
    my %name = reverse %{ $f->{macs} };
    $name{$StorageFixture::MAC} = 'sch-001';
    $name{$TenantFixture::MAC2} = 'sch-002';
    $name{$TenantFixture::MAC3} = 'tch-001';
    my $wl = $f->{wl}->(limits_probe => sub {
        my ($mac) = @_;
        my $n = $name{$mac} // 'unknown';
        return defined $LIMIT{$n} ? ({ mem_mib => $LIMIT{$n}, cpus => 8 }, undef) : (undef, 'the node did not answer');
    }, pool_probe => sub { (102400, undef) });
    return ($f, $wl, $tmp, $env);
}
sub js { return JSON::PP->new->canonical->encode($_[0]) }
sub tdef_vms {
    my ($name, $n, %o) = @_;
    my $d = TenantFixture::tdef($name, %o);
    $d->{vms} = [ map { my %v = %{ TenantFixture::tdef($name, %o)->{vms}[0] }; $v{name} = "$name-$_"; \%v } 1 .. $n ];
    return $d;
}
# define($wl, $tenant, $name, \%def): the stored definition, or dies
sub define {
    my ($wl, $tenant, $name, $def, %o) = @_;
    my $text = HPS::Workload::Tenant::prepare($wl, $tenant, $name, js($def));
    $wl->define($name, $text, as_tenant => $tenant, %o);
    return decode_json(TenantFixture::slurp($wl->definition_path($name)));
}
sub hosts_of { my ($d) = @_; return [ map { $_->{compute_host} } @{ $d->{vms} } ] }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }
sub stored { my ($wl, $n) = @_; return -e $wl->definition_path($n) ? 1 : 0 }
sub events { my ($f, $re) = @_; return grep { /$re/ } @{ $f->{log} } }

#--- one host: as before, with none of the new rules
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'one', host => 'sch-001');
    my $d = define($wl, 'one', 'w1', TenantFixture::tdef('w1'));
    ok(!exists $d->{vms}[0]{compute_host}, 'one host with a local leg: no compute_host, as before');
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'and the local leg on that host');
    ok(!events($f, qr/placed/), 'no placement was made, so none is logged');
    ok(!$f->{reg}->host_exists($StorageFixture::MAC, 'ctrl_exec_paired_at'), 'the fixture host is not paired');
    $f->{reg}->host_set($StorageFixture::MAC, 'drain', '{}');
    $f->{reg}->host_set($StorageFixture::MAC, 'powered_off_at', 1);
    my $e = err_of(sub { define($wl, 'one', 'w2', TenantFixture::tdef('w2')) });
    is($e, undef, 'one host: a draining, powered-off, unpaired host is not looked at (today\'s rule, the room check alone)');
    $f->{reg}->host_unset($StorageFixture::MAC, 'drain');
    $f->{reg}->host_unset($StorageFixture::MAC, 'powered_off_at');

    TenantFixture::alloc($f, 'thin', host => 'tch-001', @DISK);
    $d = define($wl, 'thin', 'w3', TenantFixture::tdef('w3'));
    is($d->{vms}[0]{compute_host}, 'tch-001', 'one thin host: the VM names it, as before');
    TenantFixture::alloc($f, 'mir1', host => 'sch-001', @DISK);
    $d = define($wl, 'mir1', 'w4', TenantFixture::tdef('w4'));
    is_deeply([ map { $_->{host} } @{ $d->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001', 'sch-002' ], 'one host, mirrored: local leg first, then the remote one, as before');
    ok(!exists $d->{vms}[0]{compute_host}, 'and no compute_host');
    TenantFixture::alloc($f, 'list1', hosts => ['sch-001'], single_copy => 1);
    $d = define($wl, 'list1', 'w5', TenantFixture::tdef('w5'));
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'an allocation that holds hosts => [one]: the same');
}

#--- several hosts: spread first
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    my @got = map { hosts_of(define($wl, 'acme', "w$_", TenantFixture::tdef("w$_")))->[0] } 1 .. 4;
    is_deeply(\@got, [ 'ca', 'cb', 'cc', 'ca' ], 'one machine on each host, then round again');
    my $d = decode_json(TenantFixture::slurp($wl->definition_path('w2')));
    is($d->{vms}[0]{compute_host}, 'cb', 'the stored definition holds the chosen host');
    is_deeply([ map { $_->{host} } @{ $d->{vms}[0]{disks}[0]{legs} } ], [ 'sch-001', 'sch-002' ], 'with both copies remote, on the storage hosts');
    ok(!(grep { exists $_->{pool} } @{ $d->{vms}[0]{disks}[0]{legs} }), 'no local leg');
    is($d->{tenant}, 'acme', 'and the tenant');
    my @ev = events($f, qr/placed w2-vm on cb for tenant acme \(by tester\)/);
    is(scalar(@ev), 1, 'the placement is logged with the acting user') or diag join "\n", @{ $f->{log} };
    ok(!HPS::Log::is_secret($ev[0]), 'and is not withheld by hps-log');
    # a machine of another tenant does not count for the spread, but its memory is committed
    TenantFixture::alloc($f, 'other', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    # acme has 1024 MiB on cb and cc and 2048 on ca; the other tenant has none of its own anywhere
    $d = define($wl, 'other', 'o1', TenantFixture::tdef('o1', mem => 5000));
    is($d->{vms}[0]{compute_host}, 'cb', 'a tenant with nothing yet: the most memory left counts what other tenants committed (cb and cc tie, by name)');
    $d = define($wl, 'other', 'o2', TenantFixture::tdef('o2', mem => 256));
    is($d->{vms}[0]{compute_host}, 'cc', 'its next machine: cb has one of its own now, so spread comes first; of ca and cc, the one with more left');
    TenantFixture::alloc($f, 'third', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    $d = define($wl, 'third', 't1', TenantFixture::tdef('t1', mem => 256));
    is($d->{vms}[0]{compute_host}, 'cc', 'machines of other tenants do not count for the spread, only their memory does: cc has 8720 MiB left, ca 7952, cb 3976');
}

#--- several hosts: then memory, then name
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    %LIMIT = (ca => 5000, cb => 9000, cc => 7000, 'sch-001' => 1, 'sch-002' => 1);
    my $d = define($wl, 'acme', 'm1', TenantFixture::tdef('m1', mem => 1000));
    is(hosts_of($d)->[0], 'cb', 'nothing placed yet: the most memory left (9000 against 5000 and 7000)');
    $d = define($wl, 'acme', 'm2', TenantFixture::tdef('m2', mem => 1000));
    is(hosts_of($d)->[0], 'cc', 'cb has a machine now: of the two empty hosts, the one with the most left');
    $d = define($wl, 'acme', 'm3', TenantFixture::tdef('m3', mem => 1000));
    is(hosts_of($d)->[0], 'ca', 'then the last empty host');
    $d = define($wl, 'acme', 'm4', TenantFixture::tdef('m4', mem => 1000));
    is(hosts_of($d)->[0], 'cb', 'one each: the most left again (cb 8000, cc 6000, ca 4000)');
    # the name decides last
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    TenantFixture::alloc($f, 'tie', hosts => [ 'cc', 'cb', 'ca' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    unlink $wl->definition_path($_) for qw(m1 m2 m3 m4);
    $d = define($wl, 'tie', 'n1', TenantFixture::tdef('n1'));
    is(hosts_of($d)->[0], 'ca', 'all equal: by name, not by the order of the allocation');
}

#--- a workload of several VMs
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    my $d = define($wl, 'acme', 'multi', tdef_vms('multi', 4, mem => 1000, vcpus => 1));
    is_deeply(hosts_of($d), [ 'ca', 'cb', 'cc', 'ca' ], 'each VM in turn, counting the ones just placed');
    @{ $f->{log} } = ();
    $d = define($wl, 'acme', 'next', TenantFixture::tdef('next'));
    is(hosts_of($d)->[0], 'cb', 'the next workload sees them: ca has two, cb and cc one');
    # memory placed in this define is committed for the next VM
    %LIMIT = (ca => 3000, cb => 1000, cc => 1000, 'sch-001' => 1, 'sch-002' => 1);
    unlink $wl->definition_path($_) for qw(multi next);
    TenantFixture::alloc($f, 'mem', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    $d = define($wl, 'mem', 'big', tdef_vms('big', 3, mem => 1000, vcpus => 1));
    is_deeply(hosts_of($d), [ 'ca', 'cb', 'cc' ], 'three VMs of 1000 MiB over three hosts of 3000, 1000 and 1000');
    my $e = err_of(sub { define($wl, 'mem', 'big2', tdef_vms('big2', 3, mem => 1000, vcpus => 1)) });
    is(msg($e), 'no room for the machine now; the HPS operator has the detail', 'a VM that finds no room (the first two took the 2000 MiB left on ca) refuses the whole workload');
    ok(!stored($wl, 'big2'), 'and nothing is stored');
}

#--- each reason a host is passed over
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    my $mac = sub { $f->{macs}{ $_[0] } };
    my @reason = (
        [ 'not paired',    sub { $f->{reg}->host_unset($mac->('ca'), 'ctrl_exec_paired_at') }, sub { $f->{reg}->host_set($mac->('ca'), 'ctrl_exec_paired_at', 1000) }, 'not paired' ],
        [ 'powered off',   sub { $f->{reg}->host_set($mac->('ca'), 'powered_off_at', 1000) }, sub { $f->{reg}->host_unset($mac->('ca'), 'powered_off_at') }, 'powered off on purpose' ],
        [ 'draining',      sub { $f->{reg}->host_set($mac->('ca'), 'drain', '{}') }, sub { $f->{reg}->host_unset($mac->('ca'), 'drain') }, 'draining' ],
        [ 'no room',       sub { $LIMIT{ca} = 500 }, sub { $LIMIT{ca} = 10000 }, 'memory 0 MiB committed and 1024 MiB requested exceed the 500 MiB it gives guests' ],
        [ 'limit unreadable', sub { $LIMIT{ca} = undef }, sub { $LIMIT{ca} = 10000 }, 'the memory limit cannot be read \(the node did not answer\)' ],
    );
    my $n = 0;
    for my $r (@reason) {
        my ($what, $on, $off, $detail) = @$r;
        $n++;
        $on->();
        my $d = define($wl, 'acme', "r$n", TenantFixture::tdef("r$n"));
        is(hosts_of($d)->[0], 'cb', "$what: the host is passed over") or diag join "\n", @{ $f->{log} };
        # with both gone: no candidate, and the detail names each
        my $other = sub { $f->{reg}->host_set($mac->('cb'), 'drain', '{}') };
        $other->();
        @{ $f->{log} } = ();
        my $e = err_of(sub { define($wl, 'acme', "x$n", TenantFixture::tdef("x$n")) });
        ok(defined $e, "$what, and the other draining: no candidate");
        my ($line) = events($f, qr/no host can take VM x$n-vm/);
        ok($line, "$what: the detail is logged") or diag join "\n", @{ $f->{log} };
        like($line, qr/\bca: $detail/, "$what: the line says why for ca");
        like($line, qr/\bcb: draining\b/, "$what: and for cb");
        like($line, qr/\(by tester\)/, "$what: with the acting user");
        ok(!HPS::Log::is_secret($line), "$what: not withheld by hps-log");
        ok(!stored($wl, "x$n"), "$what: nothing is stored");
        $f->{reg}->host_unset($mac->('cb'), 'drain');
        $off->();
    }
    # a host that has gone from the registry: the allocation is stale, so the define is not placed at all
    $f->{reg}->cluster_set('lab', 'tenant_allocation_stale', { mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt'], hosts => [ 'ca', 'gone-host' ], disk_hosts => [ 'sch-001', 'sch-002' ] });
    my $e = err_of(sub { define($wl, 'stale', 's1', TenantFixture::tdef('s1')) });
    is(kind($e), 'failed', 'a compute host that is not in the registry: failed, not placed');
    is(msg($e), 'the workload could not be placed; the HPS operator has the detail', 'with the one generic line');
}

#--- no candidate
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    %LIMIT = (ca => 500, cb => 600, 'sch-001' => 1, 'sch-002' => 1);
    my $e = err_of(sub { define($wl, 'acme', 'nope', TenantFixture::tdef('nope')) });
    is(kind($e), 'refused', 'no host has the room: refused');
    is(msg($e), 'no room for the machine now; the HPS operator has the detail', 'the tenant is told only that');
    unlike(msg($e), qr/\bca\b|\bcb\b|500|600/, 'no host, no figure');
    ok(!stored($wl, 'nope'), 'nothing is stored');
    my ($line) = events($f, qr/no host can take VM/);
    like($line, qr/ca: memory 0 MiB committed and 1024 MiB requested exceed the 500 MiB it gives guests; cb: memory 0 MiB committed and 1024 MiB requested exceed the 600 MiB it gives guests/, 'the log holds the detail of each host');
    is(scalar(events($f, qr/define nope refused|no host can take/)), 1, 'one event');
    # every limit unreadable: the strict behaviour stays
    %LIMIT = (ca => undef, cb => undef, 'sch-001' => 1, 'sch-002' => 1);
    $e = err_of(sub { define($wl, 'acme', 'nope', TenantFixture::tdef('nope')) });
    is(kind($e), 'failed', 'every limit unreadable: failed (as the room check of a tenant define is)');
    is(msg($e), 'the workload could not be placed; the HPS operator has the detail', 'with the one generic line');
    ok(!stored($wl, 'nope'), 'nothing is stored');
    like((events($f, qr/cannot be read/))[0] // '', qr/ca: the memory limit cannot be read \(the node did not answer\); cb: the memory limit cannot be read/, 'and the log says which');
    # one readable, one not: the readable one is chosen
    %LIMIT = (ca => undef, cb => 10000, 'sch-001' => 1, 'sch-002' => 1);
    my $d = define($wl, 'acme', 'ok1', TenantFixture::tdef('ok1'));
    is(hosts_of($d)->[0], 'cb', 'one unreadable and one readable: the readable one');
    # a dry run chooses and stores nothing
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', 'dry1', js(TenantFixture::tdef('dry1')));
    my $r = $wl->define('dry1', $text, as_tenant => 'acme', dry_run => 1);
    ok($r->{dry_run} && !stored($wl, 'dry1'), 'a dry run: valid, nothing stored');
}

#--- apart_from
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc' ], mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 20, @DISK);
    my $db = define($wl, 'acme', 'db', TenantFixture::tdef('db'));
    is(hosts_of($db)->[0], 'ca', 'a workload to keep apart from, on ca');
    my $web = TenantFixture::tdef('web');
    $web->{apart_from} = ['db'];
    my $d = define($wl, 'acme', 'web', $web);
    is(hosts_of($d)->[0], 'cb', 'apart from db: not on ca');
    is_deeply($d->{apart_from}, ['db'], 'the stored definition keeps the key');
    # without apart_from the plain choice would be ca: one machine of the tenant on each host, and ca has the most memory left
    unlink $wl->definition_path($_) for qw(web db cache);
    define($wl, 'acme', 'db', TenantFixture::tdef('db'));
    define($wl, 'acme', 'x1', TenantFixture::tdef('x1'));
    define($wl, 'acme', 'x2', TenantFixture::tdef('x2'));
    is_deeply([ map { hosts_of(decode_json(TenantFixture::slurp($wl->definition_path($_))))->[0] } qw(db x1 x2) ], [ 'ca', 'cb', 'cc' ], 'a machine of the tenant on each host');
    %LIMIT = (ca => 20000, cb => 5000, cc => 5000, 'sch-001' => 1, 'sch-002' => 1);
    my $plain = define($wl, 'acme', 'web', TenantFixture::tdef('web'));
    is(hosts_of($plain)->[0], 'ca', 'without apart_from: ca (counts tie, ca has the most memory left)');
    unlink $wl->definition_path('web');
    $d = define($wl, 'acme', 'web', $web);
    is(hosts_of($d)->[0], 'cb', 'with apart_from db: not ca, the next by the same order');
    unlink $wl->definition_path($_) for qw(web x1 x2);
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    # every VM of the workload keeps off the host
    my $many = tdef_vms('many', 3);
    $many->{apart_from} = ['db'];
    $d = define($wl, 'acme', 'many', $many);
    ok(!(grep { $_ eq 'ca' } @{ hosts_of($d) }), 'every VM of the workload keeps off ca') or diag js(hosts_of($d));
    unlink $wl->definition_path('many');
    # two names
    my $cache = define($wl, 'acme', 'cache', TenantFixture::tdef('cache'));
    is(hosts_of($cache)->[0], 'cb', 'a second workload, on cb');
    my $two = TenantFixture::tdef('two');
    $two->{apart_from} = [ 'db', 'cache' ];
    $d = define($wl, 'acme', 'two', $two);
    is(hosts_of($d)->[0], 'cc', 'apart from both: the one host left');
    # nothing left: apart_from emptied the list
    my $app = TenantFixture::tdef('app');
    $app->{apart_from} = [ 'db', 'cache', 'two' ];
    @{ $f->{log} } = ();
    my $e = err_of(sub { define($wl, 'acme', 'app', $app) });
    is(kind($e), 'refused', 'no host left but those that carry a named workload: refused');
    is(msg($e), 'the machine cannot be kept apart from db, cache, two now; the HPS operator has the detail', 'the tenant is told, with its own workload names and no host');
    my ($line) = events($f, qr/no host can take VM app-vm of tenant acme \(apart\)/);
    like($line, qr/ca: carries a VM of db \(apart_from\); cb: carries a VM of cache \(apart_from\); cc: carries a VM of two \(apart_from\)/, 'the log holds the detail for each host');
    like($line, qr/\(by tester\)/, 'with the acting user');
    ok(!HPS::Log::is_secret($line), 'not withheld by hps-log');
    ok(!stored($wl, 'app'), 'nothing is stored');
    # the room runs out before apart_from looks: no room, not apart
    %LIMIT = (ca => 100, cb => 100, cc => 100, 'sch-001' => 1, 'sch-002' => 1);
    $e = err_of(sub { define($wl, 'acme', 'app', $app) });
    is(msg($e), 'no room for the machine now; the HPS operator has the detail', 'when the room was the problem: the room text');
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    # --replace: the workload's own old VMs do not count against it
    my $web2 = TenantFixture::tdef('web2');
    $web2->{apart_from} = ['db'];
    $d = define($wl, 'acme', 'web2', $web2);
    my $before = hosts_of($d)->[0];
    $d = define($wl, 'acme', 'web2', $web2, replace => 1);
    isnt($d->{vms}[0]{compute_host}, 'ca', 'a replace: still not on ca');
    # the shape of the key
    my %bad = (
        'an empty list'     => [ [], qr/apart_from must be a non-empty list of workload names/ ],
        'not a list'        => [ 'db', qr/apart_from must be a non-empty list of workload names/ ],
        'an object'         => [ { db => 1 }, qr/non-empty list/ ],
        'a number'          => [ [5], qr/not a workload name/ ],
        'a bad name'        => [ ['Db'], qr/not a workload name/ ],
        'a name with a slash' => [ ['../db'], qr/not a workload name/ ],
        'a list in a list'  => [ [ ['db'] ], qr/not a workload name/ ],
        'a duplicate'       => [ [ 'db', 'db' ], qr/apart_from names db twice/ ],
        'itself'            => [ [ 'bad', 'db' ], qr/apart_from must not name the workload itself/ ],
    );
    for my $w (sort keys %bad) {
        my $x = TenantFixture::tdef('bad');
        $x->{apart_from} = $bad{$w}[0];
        $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'bad', js($x)) });
        is(kind($e), 'refused', "apart_from $w: refused");
        like(msg($e), $bad{$w}[1], "apart_from $w: says why");
    }
    # a name that is not the tenant's workload: the uniform refusal carries the typed name
    TenantFixture::alloc($f, 'stranger', hosts => [ 'ca', 'cb' ], @DISK);
    define($wl, 'stranger', 'theirs', TenantFixture::tdef('theirs'));
    for my $n ('theirs', 'nothing-by-that-name') {
        my $x = TenantFixture::tdef('bad');
        $x->{apart_from} = [$n];
        $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'bad', js($x)) });
        is(kind($e), 'notfound', "apart_from naming '$n': not found (the caller prints the one refusal)");
        is(msg($e), $n, 'carrying the typed name only');
    }
    # one host: only apart_from applies
    $LIMIT{'sch-001'} = $LIMIT{'sch-002'} = 10000;
    TenantFixture::alloc($f, 'solo', host => 'sch-001');
    $f->{reg}->host_set($StorageFixture::MAC, 'ctrl_exec_paired_at', 1000);
    define($wl, 'solo', 'sdb', TenantFixture::tdef('sdb'));
    my $s = TenantFixture::tdef('sweb');
    $s->{apart_from} = ['sdb'];
    $e = err_of(sub { define($wl, 'solo', 'sweb', $s) });
    is(kind($e), 'refused', 'one host, apart_from a workload on it: refused');
    is(msg($e), 'the machine cannot be kept apart from sdb now; the HPS operator has the detail', 'with the same text');
    ok(!stored($wl, 'sweb'), 'nothing stored');
    # an operator's workload of the tenant that is on another host: the only host carries none of it, so it is accepted
    StorageFixture::write_def($f, TenantFixture::odef('opx', 'solo', legs => [ { host => 'sch-002', pool => 'lab' } ]));
    $s = TenantFixture::tdef('sweb2');
    $s->{apart_from} = ['opx'];
    $d = define($wl, 'solo', 'sweb2', $s);
    is_deeply($d->{apart_from}, ['opx'], 'one host, apart_from a workload of the tenant that is on another host: accepted');
    ok(!exists $d->{vms}[0]{compute_host}, 'the one host is used as before (a local leg, no compute_host)');
    $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'solo', 'sweb3', js(do { my $x = TenantFixture::tdef('sweb3'); $x->{apart_from} = ['nothing-by-that-name']; $x })) });
    is(kind($e), 'notfound', 'a named workload that does not exist: the uniform refusal, even with one host');
}

#--- an operator's define: the host is named, apart_from is checked against it
{
    my ($f, $wl) = fresh();
    StorageFixture::write_def($f, TenantFixture::odef('opdb', undef));
    my $x = TenantFixture::odef('opweb', undef);
    $x->{apart_from} = ['opdb'];
    my $e = err_of(sub { $wl->define('opweb', js($x)) });
    is(kind($e), 'refused', 'an operator define on the host of a named workload: refused');
    is(msg($e), 'VM opweb-vm is on compute host sch-001, which carries a VM of opdb (apart_from)', 'the operator is told the host and the workload');
    ok(!stored($wl, 'opweb'), 'nothing stored');
    $x->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-002', pool => 'lab' } ];
    my $r = $wl->define('opweb', js($x));
    ok($r->{written}, 'on another host: accepted');
    is_deeply(decode_json(TenantFixture::slurp($wl->definition_path('opweb')))->{apart_from}, ['opdb'], 'the key is stored');
    # a name nothing defines carries nothing: accepted with a note
    $x->{apart_from} = ['nothing-yet'];
    $r = $wl->define('opweb', js($x), replace => 1);
    like(join('|', @{ $r->{notes} }), qr/apart_from names workload nothing-yet, which is not defined/, 'a name no workload has: a note');
    # the operator's own checks of the key
    for my $bad ([ [], qr/non-empty list/ ], [ ['opweb'], qr/itself/ ], [ [ 'a', 'a' ], qr/twice/ ], [ ['A'], qr/not a workload name/ ]) {
        $x->{apart_from} = $bad->[0];
        $e = err_of(sub { $wl->define('opweb', js($x), replace => 1) });
        like(msg($e), $bad->[1], 'operator define: ' . js($bad->[0]) . ' refused');
    }
    # a tenant-labelled operator define is checked the same
    TenantFixture::alloc($f, 'acme', hosts => ['sch-001']);
    my $t = TenantFixture::odef('optw', 'acme');
    $t->{apart_from} = ['opdb'];
    $e = err_of(sub { $wl->define('optw', js($t)) });
    like(msg($e), qr/which carries a VM of opdb/, 'a define that carries a tenant label: checked against the host it names');
    # replace: the workload's own VMs are not another workload
    $x->{apart_from} = ['opdb'];
    $x->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-002', pool => 'lab' } ];
    $r = $wl->define('opweb', js($x), replace => 1);
    ok($r->{written}, 'replace on another host: accepted');
}

done_testing;
