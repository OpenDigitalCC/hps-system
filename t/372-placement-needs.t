#!/usr/bin/env perl
# needs, the labels a workload requires (docs/TENANTS.md "Labels", docs/WORKLOADS.md): the key itself, the
# refusal of a need outside the allocation, placement that keeps only the hosts that carry every need (with
# several hosts and with one), no candidate (what the tenant is told, what the log holds), the operator's define
# checked against the host it names, that a label changed later moves nothing, and that a definition without
# needs places as it did. HPS::Placement::plan and assign, HPS::Workload::Tenant::prepare, HPS::Workload define.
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

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my @DISK = (disk_hosts => [ 'sch-001', 'sch-002' ]);
my %LIMIT;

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
sub label { my ($f, $host, @l) = @_; $f->{reg}->host_set(TenantFixture::mac_of($f, $host), 'labels', [@l]); return }
sub audit_label { my ($f, $host, @l) = @_; $f->{reg}->host_set(TenantFixture::mac_of($f, $host), 'labels_audit', [@l]); return }
sub define {
    my ($wl, $tenant, $name, $def, %o) = @_;
    my $text = HPS::Workload::Tenant::prepare($wl, $tenant, $name, js($def));
    $wl->define($name, $text, as_tenant => $tenant, %o);
    return decode_json(TenantFixture::slurp($wl->definition_path($name)));
}
sub needing { my ($name, @needs) = @_; my $d = TenantFixture::tdef($name); $d->{needs} = [@needs]; return $d }
sub host_of { return $_[0]{vms}[0]{compute_host} }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }
sub stored { my ($wl, $n) = @_; return -e $wl->definition_path($n) ? 1 : 0 }
sub events { my ($f, $re) = @_; return grep { /$re/ } @{ $f->{log} } }
my @BIG = (mem_mib => 40000, vcpus => 40, disk_gib => 1000, workloads => 30);

#--- plan(): the rule on plain data
{
    my $h = sub { my ($n, %o) = @_; return { name => $n, usable => 1, limit => 10000, committed => 0, count => 0, carries => [], %o } };
    my $r = HPS::Placement::plan(hosts => [ $h->('a', lacks => ['gpu']), $h->('b'), $h->('c', lacks => ['gpu']) ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is($r->{host}{v}, 'b', 'a host that lacks a need is not a candidate');
    $r = HPS::Placement::plan(hosts => [ $h->('a', lacks => ['gpu']), $h->('b', lacks => [ 'gpu', 'nvme' ]) ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is_deeply([ @$r{qw(ok kind vm)} ], [ 0, 'label', 'v' ], 'none carries them: kind label');
    is_deeply($r->{detail}, [ 'a: lacks the label gpu (needs)', 'b: lacks the labels gpu, nvme (needs)' ], 'the detail says which need each host lacks');
    $r = HPS::Placement::plan(hosts => [ $h->('a', lacks => ['gpu']), $h->('b', usable => 0, why => 'draining') ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is($r->{kind}, 'label', 'one host lacks, the other is not usable: label');
    is_deeply($r->{detail}, [ 'a: lacks the label gpu (needs)', 'b: draining' ], 'with both reasons');
    $r = HPS::Placement::plan(hosts => [ $h->('a', usable => 0, why => 'draining') ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is($r->{kind}, 'room', 'no usable host at all: room, as before');
    $r = HPS::Placement::plan(hosts => [ $h->('a', limit => 50), $h->('b', lacks => ['gpu']) ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is($r->{kind}, 'room', 'a host carries the need but has no room: room');
    $r = HPS::Placement::plan(hosts => [ $h->('a', lacks => []), $h->('b', lacks => undef) ], vms => [ { name => 'v', mem_mib => 100 } ]);
    is($r->{host}{v}, 'a', 'no lacks, or an empty list: every host as before');
    is(HPS::Placement::message('label', [], ['gpu']), 'no machine with gpu has room now; the HPS operator has the detail', 'message: label');
    is(HPS::Placement::message('room', [], [ 'gpu', 'location=rack-a' ]), 'no machine with gpu, location=rack-a has room now; the HPS operator has the detail', 'message: room with needs');
    is(HPS::Placement::message('room', []), 'no room for the machine now; the HPS operator has the detail', 'message: room without needs, as before');
    is(HPS::Placement::message('room', [], []), 'no room for the machine now; the HPS operator has the detail', 'message: room with an empty needs, as before');
    is(HPS::Placement::message('apart', ['db'], ['gpu']), 'the machine cannot be kept apart from db now; the HPS operator has the detail', 'message: apart is as before');
}

#--- the key
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => [ 'gpu', 'location=rack-a' ]);
    label($f, 'ca', 'gpu');
    my %bad = (
        'an empty list'        => [ [], qr/needs must be a non-empty list of labels/ ],
        'not a list'           => [ 'gpu', qr/needs must be a non-empty list of labels/ ],
        'an object'            => [ { gpu => 1 }, qr/non-empty list/ ],
        'a number'             => [ [5], qr/not a label/ ],
        'a bad name'           => [ ['GPU'], qr/not a label/ ],
        'an empty value'       => [ ['gpu='], qr/not a label/ ],
        'a list in a list'     => [ [ ['gpu'] ], qr/not a label/ ],
        'a duplicate'          => [ [ 'gpu', 'gpu' ], qr/needs names gpu twice/ ],
    );
    for my $w (sort keys %bad) {
        my $x = TenantFixture::tdef('bad');
        $x->{needs} = $bad{$w}[0];
        my $e = err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'bad', js($x)) });
        is(kind($e), 'refused', "needs $w: refused");
        like(msg($e), $bad{$w}[1], "needs $w: says why");
        ok(!stored($wl, 'bad'), "needs $w: nothing stored");
    }
    my $d = define($wl, 'acme', 'web', needing('web', 'gpu'));
    is_deeply($d->{needs}, ['gpu'], 'the stored definition keeps the key');
    is_deeply(HPS::Workload::Tenant::view($d)->{needs}, ['gpu'], 'and view (show-definition) shows it');
    my $round = HPS::Workload::Tenant::view($d);
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', 'web', js($round));
    is_deeply(decode_json($text)->{needs}, ['gpu'], 'what show-definition shows can be sent back');
    ok(!exists HPS::Workload::Tenant::view(decode_json(TenantFixture::slurp($wl->definition_path('web'))))->{compute_host}, 'and shows no host');
    $d = define($wl, 'acme', 'plain', TenantFixture::tdef('plain'));
    ok(!exists $d->{needs}, 'without needs: no key');
    ok(!exists HPS::Workload::Tenant::view($d)->{needs}, 'and view shows none');
}

#--- a need outside the allocation
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => [ 'gpu', 'location=rack-a', 'zone=1' ]);
    label($f, $_, 'gpu', 'nvme', 'location=rack-a', 'zone=1') for qw(ca cb);
    my $try = sub { my @n = @_; my $e = err_of(sub { define($wl, "acme", "w", needing("w", @n)) }); unlink $wl->definition_path('w'); return $e };
    my $e = $try->('nvme');
    is(kind($e), 'refused', 'a need the allocation does not list: refused');
    is(msg($e), 'label nvme is not in the allocation', 'with the one line');
    $e = $try->('gpu', 'nvme');
    is(msg($e), 'label nvme is not in the allocation', 'the first need that is not listed is named');
    $e = $try->('gpu=a100');
    unlike(msg($e) // '', qr/is not in the allocation/, 'the allocation lists gpu: a bare name covers every value, so gpu=a100 is permitted (the hosts then lack it)');
    is(msg($e), 'no machine with gpu=a100 has room now; the HPS operator has the detail', 'and placement refuses it: the hosts carry gpu, not gpu=a100');
    $e = $try->('location=rack-b');
    is(msg($e), 'label location=rack-b is not in the allocation', 'another place');
    $e = $try->('zone');
    is(msg($e), 'label zone is not in the allocation', 'the allocation lists zone=1: that permits exactly zone=1, not the bare zone (changed 2026-12-01)');
    $e = $try->('zone=2');
    is(msg($e), 'label zone=2 is not in the allocation', 'zone=1 does not permit zone=2');
    $e = $try->('zone=1');
    is($e, undef, 'zone=1 permits zone=1');
    $e = $try->('gpu', 'location=rack-a', 'zone=1');
    is($e, undef, 'every need listed: accepted');
    ok(!stored($wl, 'w'), 'cleaned up');
    $e = err_of(sub { define($wl, 'acme', 'w', needing('w', 'nvme')) });
    ok(!stored($wl, 'w'), 'a refusal stores nothing');
    unlike(msg($e), qr/\bca\b|\bcb\b|5254/, 'and names no host');
    # an allocation without labels: any need is refused
    TenantFixture::alloc($f, 'bare', hosts => [ 'ca', 'cb' ], @BIG, @DISK);
    $e = err_of(sub { define($wl, 'bare', 'w', needing('w', 'gpu')) });
    is(msg($e), 'label gpu is not in the allocation', 'an allocation with no labels: refused');
    # a dry run is refused the same way
    $e = err_of(sub { my $t = HPS::Workload::Tenant::prepare($wl, 'bare', 'w', js(needing('w', 'gpu'))); $wl->define('w', $t, as_tenant => 'bare', dry_run => 1) });
    is(msg($e), 'label gpu is not in the allocation', 'also for --dry-run');
    # the allocation of another tenant gives nothing
    TenantFixture::alloc($f, 'other', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => ['nvme']);
    $e = err_of(sub { define($wl, 'bare', 'w', needing('w', 'nvme')) });
    is(msg($e), 'label nvme is not in the allocation', 'what another tenant may ask for is no use to this one');
}

#--- a bare name in the allocation covers every value (2026-12-01)
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => [ 'gpu', 'location=rack-a' ]);
    audit_label($f, 'ca', 'gpu=nvidia-a100-pcie-40gb');
    audit_label($f, 'cb', 'gpu=amd-radeon-graphics');
    label($f, 'ca', 'location=rack-a');
    label($f, 'cb', 'location=rack-b');
    my $d = define($wl, 'acme', 'w1', needing('w1', 'gpu=amd-radeon-graphics'));
    is(host_of($d), 'cb', 'the allocation lists gpu: a particular model is permitted, and placement finds the host that has it');
    $d = define($wl, 'acme', 'w2', needing('w2', 'gpu'));
    ok(host_of($d), 'the bare gpu is permitted and met by any model');
    unlink $wl->definition_path($_) for qw(w1 w2);
    my $e = err_of(sub { define($wl, 'acme', 'w3', needing('w3', 'location')) });
    is(msg($e), 'label location is not in the allocation', 'the allocation lists location=rack-a: the bare location is refused');
    $e = err_of(sub { define($wl, 'acme', 'w3', needing('w3', 'location=rack-b')) });
    is(msg($e), 'label location=rack-b is not in the allocation', 'and another value of it');
    $d = define($wl, 'acme', 'w4', needing('w4', 'location=rack-a'));
    is(host_of($d), 'ca', 'exactly the listed name=value is permitted');
    unlink $wl->definition_path('w4');
    $e = err_of(sub { define($wl, 'acme', 'w5', needing('w5', 'gpu=nvidia-h100-pcie')) });
    is(msg($e), 'no machine with gpu=nvidia-h100-pcie has room now; the HPS operator has the detail', 'a permitted model no host carries: placement refuses, naming no host');
}

#--- several hosts: only the hosts that carry every need
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc' ], @BIG, @DISK, labels => [ 'gpu', 'nvme', 'location=rack-a' ]);
    label($f, 'ca', 'nvme');
    label($f, 'cb', 'gpu=a100', 'nvme');
    label($f, 'cc', 'gpu=h100');
    my @got = map { host_of(define($wl, 'acme', "g$_", needing("g$_", 'gpu'))) } 1 .. 4;
    is_deeply(\@got, [ 'cb', 'cc', 'cb', 'cc' ], 'need gpu: met by gpu=a100 and gpu=h100, not by nvme; spread between the two');
    unlink $wl->definition_path("g$_") for 1 .. 4;
    @got = map { host_of(define($wl, 'acme', "h$_", needing("h$_", 'nvme'))) } 1 .. 4;
    is_deeply(\@got, [ 'ca', 'cb', 'ca', 'cb' ], 'need nvme: ca and cb');
    unlink $wl->definition_path("h$_") for 1 .. 4;
    my $d = define($wl, 'acme', 'both', needing('both', 'gpu', 'nvme'));
    is(host_of($d), 'cb', 'two needs: only the host that has both');
    $d = define($wl, 'acme', 'both2', needing('both2', 'nvme', 'gpu'));
    is(host_of($d), 'cb', 'in either order');
    unlink $wl->definition_path($_) for qw(both both2);
    TenantFixture::alloc($f, 'exact', hosts => [ 'ca', 'cb', 'cc' ], @BIG, @DISK, labels => [ 'gpu=a100', 'gpu=h100' ]);
    $d = define($wl, 'exact', 'x1', needing('x1', 'gpu=h100'));
    is(host_of($d), 'cc', 'name=value: exactly that label');
    $d = define($wl, 'exact', 'x2', needing('x2', 'gpu=a100'));
    is(host_of($d), 'cb', 'and the other value');
    is_deeply($d->{needs}, ['gpu=a100'], 'the stored definition names the need');
    # the audit's labels count, and the union of the two
    unlink $wl->definition_path($_) for qw(x1 x2);
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'cc'), 'labels');
    audit_label($f, 'cc', 'gpu=h100');
    $d = define($wl, 'exact', 'x3', needing('x3', 'gpu=h100'));
    is(host_of($d), 'cc', 'a label that comes from the audit counts');
    audit_label($f, 'ca', 'gpu=a100');
    label($f, 'ca', 'nvme');
    $d = define($wl, 'exact', 'x4', needing('x4', 'gpu=a100'));
    is(host_of($d), 'ca', 'audit and operator labels are one set: ca (audit) and cb (operator) both carry gpu=a100; ca has fewer machines');
    unlink $wl->definition_path($_) for qw(x3 x4);
    # the other rules still hold among the hosts that carry the needs: memory, drain
    %LIMIT = (ca => 10000, cb => 5000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    label($f, 'ca', 'gpu=a100');
    label($f, 'cb', 'gpu=a100');
    audit_label($f, 'ca');
    $d = define($wl, 'exact', 'm1', needing('m1', 'gpu=a100'));
    is(host_of($d), 'ca', 'among the hosts that carry it, the one with the most memory left');
    $f->{reg}->host_set(TenantFixture::mac_of($f, 'ca'), 'drain', '{}');
    $d = define($wl, 'exact', 'm2', needing('m2', 'gpu=a100'));
    is(host_of($d), 'cb', 'a draining host that carries it is passed over');
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'ca'), 'drain');
    # without needs the labels change nothing
    unlink $wl->definition_path($_) for qw(m1 m2);
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    @got = map { host_of(define($wl, 'exact', "n$_", TenantFixture::tdef("n$_"))) } 1 .. 3;
    is_deeply(\@got, [ 'ca', 'cb', 'cc' ], 'a definition without needs: placed as before, labels or not');
    ok(!exists decode_json(TenantFixture::slurp($wl->definition_path('n1')))->{needs}, 'and stores no needs');
    # a workload of several VMs: every VM goes where the needs are met
    unlink $wl->definition_path($_) for qw(n1 n2 n3);
    my $multi = needing('multi', 'gpu=a100');
    $multi->{vms} = [ map { my %v = %{ TenantFixture::tdef('multi')->{vms}[0] }; $v{name} = "multi-$_"; \%v } 1 .. 4 ];
    $d = define($wl, 'exact', 'multi', $multi);
    is_deeply([ map { $_->{compute_host} } @{ $d->{vms} } ], [ 'ca', 'cb', 'ca', 'cb' ], 'every VM of the workload is on a host that carries the need');
    # needs and apart_from together
    unlink $wl->definition_path('multi');
    TenantFixture::alloc($f, 'exact', hosts => [ 'ca', 'cb', 'cc' ], @BIG, @DISK, labels => [ 'gpu=a100', 'gpu=h100' ]);
    define($wl, 'exact', 'db', needing('db', 'gpu=a100'));
    my $web = needing('web', 'gpu=a100');
    $web->{apart_from} = ['db'];
    $d = define($wl, 'exact', 'web', $web);
    isnt(host_of($d), host_of(decode_json(TenantFixture::slurp($wl->definition_path('db')))), 'needs with apart_from: on the other host that carries it');
    my $app = needing('app', 'gpu=a100');
    $app->{apart_from} = [ 'db', 'web' ];
    my $e = err_of(sub { define($wl, 'exact', 'app', $app) });
    is(msg($e), 'the machine cannot be kept apart from db, web now; the HPS operator has the detail', 'the hosts that carry the need all carry a named workload: apart');
}

#--- no candidate
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => [ 'gpu', 'nvme' ]);
    label($f, 'ca', 'nvme');
    @{ $f->{log} } = ();
    my $e = err_of(sub { define($wl, 'acme', 'nope', needing('nope', 'gpu')) });
    is(kind($e), 'refused', 'no host carries the need: refused');
    is(msg($e), 'no machine with gpu has room now; the HPS operator has the detail', 'the tenant is told only that');
    unlike(msg($e), qr/\bca\b|\bcb\b|nvme|10000/, 'no host, no other label, no figure');
    ok(!stored($wl, 'nope'), 'nothing is stored');
    my ($line) = events($f, qr/no host can take VM nope-vm/);
    ok($line, 'the detail is logged') or diag join "\n", @{ $f->{log} };
    like($line, qr/\(label\): ca: lacks the label gpu \(needs\); cb: lacks the label gpu \(needs\)/, 'the log says why for each host');
    like($line, qr/\(by tester\)/, 'with the acting user');
    ok(!HPS::Log::is_secret($line), 'and is not withheld by hps-log');
    is(scalar(events($f, qr/no host can take/)), 1, 'one event');
    $e = err_of(sub { define($wl, 'acme', 'nope', needing('nope', 'gpu', 'nvme')) });
    is(msg($e), 'no machine with gpu, nvme has room now; the HPS operator has the detail', 'two needs: both are named, in the order given');
    # the need is carried but there is no room on the host that carries it
    label($f, 'cb', 'gpu');
    %LIMIT = (ca => 10000, cb => 500, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    @{ $f->{log} } = ();
    $e = err_of(sub { define($wl, 'acme', 'nope', needing('nope', 'gpu')) });
    is(msg($e), 'no machine with gpu has room now; the HPS operator has the detail', 'it is carried but has no room: the same text');
    ($line) = events($f, qr/no host can take VM nope-vm/);
    like($line, qr/\(room\): ca: lacks the label gpu \(needs\); cb: memory 0 MiB committed and 1024 MiB requested exceed the 500 MiB it gives guests/, 'the log tells the two reasons apart');
    # the only host that carries it is not usable
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    $f->{reg}->host_set(TenantFixture::mac_of($f, 'cb'), 'powered_off_at', 1000);
    $e = err_of(sub { define($wl, 'acme', 'nope', needing('nope', 'gpu')) });
    is(msg($e), 'no machine with gpu has room now; the HPS operator has the detail', 'the only host that carries it is powered off: the same text');
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'cb'), 'powered_off_at');
    # a limit that cannot be read on the host that carries it is a failure, as before
    %LIMIT = (ca => 10000, cb => undef, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    $e = err_of(sub { define($wl, 'acme', 'nope', needing('nope', 'gpu')) });
    is(kind($e), 'failed', 'the limit of the host that carries it cannot be read: failed');
    is(msg($e), 'the workload could not be placed; the HPS operator has the detail', 'with the one generic line');
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 1, 'sch-002' => 1);
    my $d = define($wl, 'acme', 'yes', needing('yes', 'gpu'));
    is(host_of($d), 'cb', 'and when it is there: placed');
}

#--- one host in the allocation: with needs, that host must carry them
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'solo', host => 'sch-001', labels => [ 'gpu', 'nvme' ]);
    label($f, 'sch-001', 'nvme');
    @{ $f->{log} } = ();
    my $e = err_of(sub { define($wl, 'solo', 's1', needing('s1', 'gpu')) });
    is(kind($e), 'refused', 'one host that lacks the need: refused');
    is(msg($e), 'no machine with gpu has room now; the HPS operator has the detail', 'with the same text');
    ok(!stored($wl, 's1'), 'nothing stored');
    my ($line) = events($f, qr/no host can take VM s1-vm of tenant solo \(label\)/);
    like($line, qr/sch-001: lacks the label gpu \(needs\)/, 'the log names the host and the need') or diag join "\n", @{ $f->{log} };
    like($line, qr/\(by tester\)/, 'and the user');
    my $d = define($wl, 'solo', 's2', needing('s2', 'nvme'));
    is_deeply($d->{needs}, ['nvme'], 'one host that carries it: defined, the need kept');
    ok(!exists $d->{vms}[0]{compute_host}, 'and as before: a local leg, no compute_host');
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'on that host');
    $d = define($wl, 'solo', 's3', TenantFixture::tdef('s3'));
    ok(!exists $d->{needs}, 'without needs: as before');
    label($f, 'sch-001');
    $d = define($wl, 'solo', 's4', TenantFixture::tdef('s4'));
    is_deeply($d->{vms}[0]{disks}[0]{legs}, [ { host => 'sch-001', pool => 'lab' } ], 'a host with no labels, no needs: as before');
    audit_label($f, 'sch-001', 'gpu=a100');
    $d = define($wl, 'solo', 's5', needing('s5', 'gpu'));
    is_deeply($d->{needs}, ['gpu'], 'a label from the audit meets it');
    # a thin host (the VM names its host)
    TenantFixture::alloc($f, 'thin', host => 'tch-001', @DISK, labels => ['gpu']);
    $e = err_of(sub { define($wl, 'thin', 't1', needing('t1', 'gpu')) });
    is(kind($e), 'refused', 'a thin single host that lacks the need: refused');
    label($f, 'tch-001', 'gpu');
    $d = define($wl, 'thin', 't1', needing('t1', 'gpu'));
    is($d->{vms}[0]{compute_host}, 'tch-001', 'and when it carries it: the VM names it, as before');
    # one host with apart_from and needs
    my $x = needing("s6", "gpu");
    $x->{apart_from} = ['s2'];
    $e = err_of(sub { define($wl, 'solo', 's6', $x) });
    is(msg($e), 'the machine cannot be kept apart from s2 now; the HPS operator has the detail', 'one host, needs met, apart_from not');
}

#--- a label changed later moves nothing; define checks again
{
    my ($f, $wl) = fresh();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK, labels => ['gpu']);
    label($f, 'ca', 'gpu');
    my $d = define($wl, 'acme', 'web', needing('web', 'gpu'));
    is(host_of($d), 'ca', 'placed on the host that carries it');
    my $before = TenantFixture::slurp($wl->definition_path('web'));
    label($f, 'ca');
    $f->{reg}->host_unset(TenantFixture::mac_of($f, 'ca'), 'labels');
    is(TenantFixture::slurp($wl->definition_path('web')), $before, 'the label is removed: the stored definition is as it was');
    my $e = err_of(sub { define($wl, 'acme', 'web', needing('web', 'gpu'), replace => 1) });
    is(msg($e), 'no machine with gpu has room now; the HPS operator has the detail', 'a replace is a define: it checks again');
    is(TenantFixture::slurp($wl->definition_path('web')), $before, 'and the stored one is kept');
    # the allocation changes: an old definition is not looked at again either
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], @BIG, @DISK);
    is(TenantFixture::slurp($wl->definition_path('web')), $before, 'an allocation that no longer lists the label moves nothing');
}

#--- an operator's define: the host is named, needs are checked against it
{
    my ($f, $wl) = fresh();
    my $x = TenantFixture::odef('opw', undef);
    $x->{needs} = ['gpu'];
    my $e = err_of(sub { $wl->define('opw', js($x)) });
    is(kind($e), 'refused', 'an operator define on a host that lacks a need: refused');
    is(msg($e), 'VM opw-vm is on compute host sch-001, which lacks the label gpu (needs)', 'the operator is told the host and the need');
    ok(!stored($wl, 'opw'), 'nothing stored');
    @{ $f->{log} } = ();
    label($f, 'sch-001', 'nvme');
    $e = err_of(sub { $wl->define('opw', js($x)) });
    like(msg($e), qr/lacks the label gpu/, 'other labels do not help');
    like((events($f, qr/define opw refused/))[0] // '', qr/lacks the label gpu \(needs\)/, 'and the refusal is an event');
    label($f, 'sch-001', 'gpu=a100');
    my $r = $wl->define('opw', js($x));
    ok($r->{written}, 'the host carries it (gpu=a100 meets gpu): accepted');
    is_deeply(decode_json(TenantFixture::slurp($wl->definition_path('opw')))->{needs}, ['gpu'], 'the key is stored');
    $x->{needs} = ['gpu=h100'];
    $e = err_of(sub { $wl->define('opw', js($x), replace => 1) });
    like(msg($e), qr/lacks the label gpu=h100/, 'name=value needs exactly that');
    $x->{needs} = [ 'gpu', 'nvme' ];
    $e = err_of(sub { $wl->define('opw', js($x), replace => 1) });
    like(msg($e), qr/lacks the label nvme/, 'every need is checked');
    $x->{needs} = [ 'gpu', 'zone=1', 'ssd' ];
    $e = err_of(sub { $wl->define('opw', js($x), replace => 1) });
    like(msg($e), qr/lacks the labels zone=1, ssd/, 'the needs it lacks are listed');
    # a host elsewhere: the VM's leg names it
    $x->{needs} = ['gpu'];
    $x->{vms}[0]{disks}[0]{legs} = [ { host => 'sch-002', pool => 'lab' } ];
    $e = err_of(sub { $wl->define('opw', js($x), replace => 1) });
    like(msg($e), qr/VM opw-vm is on compute host sch-002, which lacks the label gpu/, 'the host the definition names is the one checked');
    $f->{reg}->host_set($TenantFixture::MAC2, 'labels_audit', ['gpu']);
    $r = $wl->define('opw', js($x), replace => 1);
    ok($r->{written}, 'and an audit label there meets it');
    # the shape of the key, the operator's own checks
    for my $bad ([ [], qr/non-empty list of labels/ ], [ 'gpu', qr/non-empty list/ ], [ ['GPU'], qr/not a label/ ], [ [ 'a', 'a' ], qr/twice/ ], [ [5], qr/not a label/ ]) {
        $x->{needs} = $bad->[0];
        $e = err_of(sub { $wl->define('opw', js($x), replace => 1) });
        like(msg($e), $bad->[1], 'operator define: ' . js($bad->[0]) . ' refused');
    }
    # a definition without needs is not looked at
    delete $x->{needs};
    $r = $wl->define('opw', js($x), replace => 1);
    ok($r->{written}, 'without needs: no label is looked at');
    # a tenant-labelled operator define is checked the same
    TenantFixture::alloc($f, 'acme', hosts => ['sch-001']);
    my $t = TenantFixture::odef('optw', 'acme');
    $t->{needs} = ['ssd'];
    $e = err_of(sub { $wl->define('optw', js($t)) });
    like(msg($e), qr/which lacks the label ssd/, 'a define that carries a tenant label: checked against the host it names');
}

done_testing;
