#!/usr/bin/env perl
# hps-workload move with no --to for a tenant's workload (HPS::Workload::Move, HPS::Placement): the host is chosen
# among the allocation's hosts with the current one left out, by the rule of define (fewest of the tenant's VMs,
# then most memory left, then name), and the stored definition's apart_from and needs hold; --to is held to the same
# rules (the allocation, apart_from, needs); no candidate is a refusal that says why for each host, and changes
# nothing.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload::Move;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub mv { my ($wl, $name, %o) = @_; return HPS::Workload::Move::move($wl, $name, %o) }
sub host_of { my ($wl, $n) = @_; return MoveFixture::def_of($wl, $n)->{vms}[0]{compute_host} }
sub rec_host { my ($f, $n) = @_; return MoveFixture::rec_of($f, $n)->{vms}{"$n-vm"}{host} }

#--- spread: the host with the fewest of the tenant's VMs, the current host left out
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'web');     # ca
    MoveFixture::stopped($wl, 'api');     # cb
    MoveFixture::stopped($wl, 'old');     # cc
    is_deeply([ map { host_of($wl, $_) } qw(web api old) ], [ qw(ca cb cc) ], 'three workloads on three hosts');
    $sim->reset;
    my $r = mv($wl, 'web');
    is($r->{to}, 'tch-001', 'no --to: the host with none of the tenant\'s VMs');
    is(host_of($wl, 'web'), 'tch-001', 'it is in the stored definition');
    is(rec_host($f, 'web'), 'tch-001', 'and the record');
    like(join("\n", MoveFixture::events($f, qr/move web: placed/)), qr/move web: placed web on tch-001 for tenant acme \(by tester\)/, 'the placement is logged as a move, not a define');
    $r = mv($wl, 'api');
    is($r->{to}, 'ca', 'then api (cb is left out): ca, which web left, has none');
    is_deeply([ map { host_of($wl, $_) } qw(web api old) ], [ qw(tch-001 ca cc) ], 'the others stay');
}

#--- memory: the most memory left breaks a tie in the count
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'web');
    $MoveFixture::LIMIT{cb} = 2000;
    $MoveFixture::LIMIT{cc} = 9000;
    $MoveFixture::LIMIT{'tch-001'} = 500;
    my $r = mv($wl, 'web');
    is($r->{to}, 'cc', 'among hosts with none: the one that has room, and the most of it');
}

#--- apart_from: a host that carries a VM of a named workload is not a candidate
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'api');     # ca
    MoveFixture::stopped($wl, 'web', apart_from => ['api']);    # ca is not a candidate at define; cb
    is(host_of($wl, 'web'), 'cb', 'web is kept off the host of api at define');
    MoveFixture::stopped($wl, 'pad');     # fewest: cc
    MoveFixture::stopped($wl, 'pad2');    # tch-001
    # counts: ca 1 (api), cb 1 (web), cc 1, tch-001 1; without apart_from web would go to cc (name order after cb)
    my $r = mv($wl, 'web');
    is($r->{to}, 'cc', 'moved off cb to the next host by name, never ca (api is there)');
    isnt(host_of($wl, 'web'), 'ca', 'it did not go to ca');
    # api itself on cb? web now cc; moving web again: ca carries api, so tch-001 or cb
    $r = mv($wl, 'web');
    is($r->{to}, 'cb', 'again: the hosts left are cb and tch-001 (ca has api); cb is first by name');
}

#--- apart_from leaves nothing: no candidate, and the detail says why for each host
{
    my ($f, $wl, $sim) = MoveFixture::setup(hosts => [ 'ca', 'cb' ]);
    MoveFixture::stopped($wl, 'api');     # ca
    MoveFixture::stopped($wl, 'web', apart_from => ['api']);    # cb
    $sim->reset;
    my $before = $js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web') ]);
    my $e = MoveFixture::err_of(sub { mv($wl, 'web') });
    is(MoveFixture::kind($e), 'refused', 'no candidate: refused');
    like(MoveFixture::msg($e), qr/no host can take VM web \(apart\): ca: carries a VM of api \(apart_from\)/, 'with the host that has room and why not it');
    is(scalar(() = $sim->calls), 0, 'with no node called');
    is($js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web') ]), $before, 'and nothing changed');
    $e = MoveFixture::err_of(sub { mv($wl, 'web', to => 'ca') });
    like(MoveFixture::msg($e), qr/VM web-vm is on compute host ca, which carries a VM of api \(apart_from\)/, '--to a host that carries one is held to apart_from too');
}

#--- needs: only a host that carries every label
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20, labels => [ 'gpu', 'zone=1' ]);
    my $lab = sub { my ($h, @l) = @_; $f->{reg}->host_set(MoveFixture::mac($f, $h), 'labels', [@l]) };
    $lab->('ca', 'gpu');
    $lab->('cc', 'gpu', 'zone=1');
    MoveFixture::stopped($wl, 'busy');    # ca has none of the tenant's VMs... it takes ca by name
    MoveFixture::stopped($wl, 'web', needs => ['gpu']);
    is(host_of($wl, 'web'), 'cc', 'web needs gpu: cc (ca carries busy)');
    $lab->('cb', 'gpu');
    my $r = mv($wl, 'web');
    is($r->{to}, 'cb', 'no --to: of the other hosts with gpu, the one with fewer VMs of the tenant (cb) over ca');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'cb'), 'labels');
    $r = mv($wl, 'web');
    is($r->{to}, 'cc', 'cb lost the label: the other hosts that have it are ca (it carries busy) and cc: cc');
    $f->{reg}->host_unset(MoveFixture::mac($f, 'ca'), 'labels');
    $sim->reset;
    my $before = $js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web') ]);
    my $e = MoveFixture::err_of(sub { mv($wl, 'web') });
    like(MoveFixture::msg($e), qr/no host can take VM web \(label\): .*ca: lacks the label gpu \(needs\)/, 'no other host has the label: refused, naming what each lacks');
    is(scalar(() = $sim->calls), 0, 'no node called');
    is($js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web') ]), $before, 'nothing changed');
    $e = MoveFixture::err_of(sub { mv($wl, 'web', to => 'cb') });
    like(MoveFixture::msg($e), qr/VM web-vm is on compute host cb, which lacks the label gpu \(needs\)/, '--to a host without the label is refused');
}

#--- one host in the allocation: nowhere to go
{
    my ($f, $wl, $sim) = MoveFixture::setup(hosts => ['ca']);
    MoveFixture::stopped($wl, 'web');
    my $e = MoveFixture::err_of(sub { mv($wl, 'web') });
    like(MoveFixture::msg($e), qr/no other host of the allocation can take workload 'web': ca: the workload is on it/, 'one host: no other host to go to');
    $e = MoveFixture::err_of(sub { mv($wl, 'web', to => 'cb') });
    like(MoveFixture::msg($e), qr/'cb' is not one of the compute hosts of the allocation of tenant acme \(ca\)/, '--to another host: not one of the allocation');
}

#--- no host has the room
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'web');
    $MoveFixture::LIMIT{$_} = 100 for qw(cb cc tch-001);
    my $e = MoveFixture::err_of(sub { mv($wl, 'web') });
    like(MoveFixture::msg($e), qr/no host can take VM web \(room\): cb: memory 0 MiB committed and 1024 MiB requested exceed the 100 MiB it gives guests; cc: /, 'every host is named with why');
    $MoveFixture::LIMIT{cb} = undef;
    $MoveFixture::LIMIT{cc} = undef;
    $MoveFixture::LIMIT{'tch-001'} = undef;
    $e = MoveFixture::err_of(sub { mv($wl, 'web') });
    is(MoveFixture::kind($e), 'failed', 'no limit can be read: failed, not a guess');
}

#--- the room counts what the other definitions commit, and not the workload itself
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    MoveFixture::stopped($wl, 'web');
    MoveFixture::stopped($wl, 'api');    # cb
    $MoveFixture::LIMIT{cb} = 2048;
    my $e = MoveFixture::err_of(sub { mv($wl, 'web', to => 'cb') });
    ok(!$e, 'cb gives 2048 MiB, api commits 1024 there and web asks 1024: it fits') or diag MoveFixture::msg($e);
    MoveFixture::stopped($wl, 'third', mem => 1024);
    $MoveFixture::LIMIT{cb} = 3071;
    $e = MoveFixture::err_of(sub { mv($wl, 'third', to => 'cb') });
    like(MoveFixture::msg($e), qr/host 'cb' has no room: memory 2048 MiB committed and 1024 MiB requested exceed the 3071 MiB it gives guests/, 'with 2048 committed it does not');
}

done_testing;
