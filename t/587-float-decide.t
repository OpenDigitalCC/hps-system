#!/usr/bin/env perl
# The decision of the floating boot server (HPS::Float::decide, docs/adr/0013-the-boot-server-floats.md, piece 3): every action, every
# tie-break, the lone-host rule with an injected clock, the hold mark and the switch off. No network and no systemd: the function takes
# the own state, the peers, the probe's and the router's results, the clock, the settings and its memory.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;

my $T0 = 1_000_000;
sub own {
    my (%o) = @_;
    return { host => 'b', rank => 100, role => 'warm', generation => 40, ready => 'yes', has_key => 1, replica_ok => 1, srv_ok => 0,
        replica_generation => 40, srv_generation => 0, %o };
}
sub peer {
    my ($host, $role, %o) = @_;
    return { host => $host, role => $role, generation => 40, rank => 100, ready => 'yes', heard => $T0, boot_id => 'x', %o };
}
sub set {
    my (%o) = @_;
    return { switch => 'on', held => 0, beacon => 2, takeover_seconds => 20, lone_wait_seconds => 120, election_wait => 10, router => '192.0.2.1', others => 2, %o };
}
sub dec {
    my ($now, $own, $peers, $s, $m, %x) = @_;
    return HPS::Float::decide(own => $own, peers => $peers, now => $now, settings => $s, mem => $m, %x);
}
sub is_dec {
    my ($r, $action, $reason_re, $what) = @_;
    is($r->{action}, $action, "$what: $action");
    like($r->{reason}, $reason_re, "$what: the reason") if defined $reason_re;
}

# ---- the switch off: nothing is decided
{
    my $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 500, own(), [], set(switch => 'off'), $m), 'stay-warm', qr/\Aswitch-off\z/, 'off, warm, no one heard for ages');
    is_dec(dec($T0 + 500, own(role => 'active'), [ peer('a', 'active', generation => 99, heard => $T0 + 500) ], set(switch => 'off'), $m), 'stay-active', qr/\Aswitch-off\z/,
        'off, active, a better active instance heard: no demotion');
}

# ---- an active or a starting beacon heard: nothing starts
{
    my $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 100, own(), [ peer('a', 'active', heard => $T0 + 95) ], set(), $m), 'stay-warm', qr/\Aactive-heard host=a generation=40\z/, 'an active beacon 5 s old');
    is_dec(dec($T0 + 100, own(), [ peer('a', 'starting', heard => $T0 + 98) ], set(), $m), 'stay-warm', qr/\Astarting-heard host=a\b/, 'a starting beacon');
    is_dec(dec($T0 + 130, own(), [ peer('a', 'active', heard => $T0 + 111) ], set(), $m), 'stay-warm', qr/active-heard/, '19 s: still heard');
    # an old boot id of the same host does not hide the new one
    is_dec(dec($T0 + 130, own(), [ peer('a', 'active', heard => $T0 + 100, boot_id => 'old'), peer('a', 'warm', heard => $T0 + 129, boot_id => 'new') ], set(), $m),
        'wait', qr/\Asettling\z|\Aprobe-needed\z/, 'the newest beacon of a host counts: it is warm now, the old active one is 30 s old');
}

# ---- the active one is gone: the bound, the probe, the election
{
    my $m = HPS::Float::new_mem($T0);
    my @warm = (peer('c', 'warm', heard => $T0 + 3));
    is_dec(dec($T0 + 3, own(), \@warm, set(), $m), 'wait', qr/\Asettling\z/, 'heard a warm peer, no active one yet: settling');
    is_dec(dec($T0 + 19, own(), [ peer('c', 'warm', heard => $T0 + 19) ], set(), $m), 'wait', qr/\Asettling\z/, '19 s after the start');
    is_dec(dec($T0 + 20, own(), [ peer('c', 'warm', heard => $T0 + 20) ], set(), $m), 'wait', qr/\Aprobe-needed\z/, '20 s: the probe is asked for');
    my $r = dec($T0 + 20, own(), [ peer('c', 'warm', heard => $T0 + 20) ], set(), $m, probe => 1);
    is_dec($r, 'wait', qr/\Adhcp-answers\z/, 'the DHCP probe is answered: a boot server that is not a layer host serves');
    is($m->{last_signal}, $T0 + 20, '... and that counts as a signal');
    is_dec(dec($T0 + 39, own(), [ peer('c', 'warm', heard => $T0 + 39) ], set(), $m), 'wait', qr/\Asettling\z/, '... for another bound');
    $r = dec($T0 + 40, own(), [ peer('c', 'warm', heard => $T0 + 40) ], set(), $m, probe => 0);
    is_dec($r, 'takeover', qr/\Aelected generation=40 rank=100 candidates=b,c\z/, 'no signal and no answer: elected (host b before c on a tie)');
    is($r->{seed}, 1, '... with the seed from the replica');
    is($r->{election}{winner}, 'b', '... the election is reported');
    is_deeply($r->{election}{candidates}, [ 'b', 'c' ], '... with the candidates in order');
}

# ---- the tie-breaks of the election: generation, then rank, then host name
{
    my $go = sub {
        my ($own, @peers) = @_;
        my $m = HPS::Float::new_mem($T0);
        for my $p (@peers) { $p->{heard} = $T0 + 30 if $p->{heard} == $T0 }
        return dec($T0 + 30, $own, \@peers, set(), $m, probe => 0);
    };
    my $r = $go->(own(generation => 40), peer('c', 'warm', generation => 41));
    is_dec($r, 'wait', qr/\Aelection-lost winner=c\z/, 'a peer with the higher generation wins');
    $r = $go->(own(generation => 41), peer('c', 'warm', generation => 40, rank => 1));
    is_dec($r, 'takeover', undef, 'the higher generation wins over the lower rank');
    $r = $go->(own(rank => 100), peer('c', 'warm', rank => 50));
    is_dec($r, 'wait', qr/winner=c\z/, 'on equal generations the lower rank wins');
    $r = $go->(own(rank => 50), peer('c', 'warm', rank => 100));
    is_dec($r, 'takeover', undef, '... this one with the lower rank');
    $r = $go->(own(host => 'c'), peer('a', 'warm'));
    is_dec($r, 'wait', qr/winner=a\z/, 'on equal generations and ranks the lower host name wins');
    $r = $go->(own(host => 'a'), peer('c', 'warm'));
    is_dec($r, 'takeover', undef, '... this one with the lower host name');
    $r = $go->(own(generation => 40), peer('c', 'warm', generation => 99, ready => 'no'));
    is_dec($r, 'takeover', undef, 'a warm instance that is not ready is a candidate only when no ready one exists (a higher generation does not matter)');
    $r = $go->(own(role => 'held', ready => 'no', replica_ok => 0, srv_ok => 1), peer('c', 'warm', generation => 3, ready => 'no'));
    is_dec($r, 'wait', qr/winner=c\z/, 'no ready instance: one that is not ready is chosen');
    $r = $go->(own(), peer('c', 'held'), peer('d', 'starting', heard => $T0 + 1));
    is_dec($r, 'takeover', qr/candidates=b\z/, 'held and starting instances are not candidates (a starting beacon 29 s old is no signal)');
    $r = $go->(own(role => 'held', ready => 'no', replica_ok => 0, srv_ok => 1), peer('c', 'held'));
    is_dec($r, 'wait', qr/\Ano-candidate\z/, 'an instance that holds no replica is no candidate: with nobody else there is none');
}

# ---- a loser elects again when the winner's starting beacon does not follow in 10 seconds
{
    my $m = HPS::Float::new_mem($T0);
    my $hear = sub { my ($t) = @_; return [ peer('a', 'warm', heard => $t, rank => 10), peer('c', 'warm', heard => $t, rank => 200) ] };
    is_dec(dec($T0 + 30, own(), $hear->($T0 + 30), set(), $m, probe => 0), 'wait', qr/\Aelection-lost winner=a\z/, 'a (rank 10) wins');
    is_dec(dec($T0 + 39, own(), $hear->($T0 + 39), set(), $m, probe => 0), 'wait', qr/\Aelection-lost winner=a\z/, '9 s on: still waiting for a');
    my $r = dec($T0 + 40, own(), $hear->($T0 + 40), set(), $m, probe => 0);
    is_dec($r, 'takeover', qr/candidates=b,c\z/, '10 s on, no starting beacon: elected again without a: this one (rank 100) wins');
    # a starting beacon of the winner within the 10 seconds: nothing is started and the memory is cleared
    $m = HPS::Float::new_mem($T0);
    dec($T0 + 30, own(), $hear->($T0 + 30), set(), $m, probe => 0);
    is_dec(dec($T0 + 35, own(), [ peer('a', 'starting', heard => $T0 + 35, rank => 10), peer('c', 'warm', heard => $T0 + 35) ], set(), $m), 'stay-warm', qr/\Astarting-heard host=a\b/, 'the winner beacons starting');
    ok(!$m->{elect} && !%{ $m->{excluded} }, '... and the election is forgotten');
    # a host excluded stays out for the bound
    $m = HPS::Float::new_mem($T0);
    dec($T0 + 30, own(), $hear->($T0 + 30), set(), $m, probe => 0);
    dec($T0 + 40, own(), $hear->($T0 + 40), set(), $m, probe => 0);
    ok($m->{excluded}{a}, 'a is excluded after the round');
}

# ---- what the takeover says about the old active instance
{
    my $m = HPS::Float::new_mem($T0);
    dec($T0 + 2, own(), [ peer('a', 'active', generation => 44, heard => $T0 + 2) ], set(), $m);
    my $r = dec($T0 + 30, own(), [], set(), $m, probe => 0);
    is_dec($r, 'takeover', qr/candidates=b\z/, 'alone with a replica, after an active one was heard and went');
    is($r->{from}, 'a', 'the takeover names the instance it took over from');
    is($r->{from_generation}, 44, '... and its generation');
    is($r->{gone_since}, $T0 + 2, '... and the time of its last beacon');
}

# ---- hold, no key, no state, the backoff
{
    my $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 500, own(), [], set(held => 1), $m, probe => 0), 'held', qr/\Ahold-mark\z/, 'the hold mark: nothing starts');
    is_dec(dec($T0 + 500, own(), [ peer('a', 'active', heard => $T0 + 499) ], set(held => 1), $m), 'held', qr/\Ahold-mark\z/, '... also when an active instance is heard');
    $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 500, own(), [], set(held => 1, others => 0), $m, probe => 0), 'held', qr/\Ahold-mark\z/, '... also in a cluster of one layer host');
    is_dec(dec($T0 + 500, own(), [], set(held => 1), HPS::Float::new_mem($T0), probe => 0, router => 1), 'held', qr/\Ahold-mark\z/, '... and the lone host');
    is_dec(dec($T0 + 500, own(role => 'active'), [], set(held => 1), $m), 'stay-active', qr/\Aheld-running\z/, 'a held instance that serves goes on serving (a running container is not stopped)');
    is_dec(dec($T0 + 500, own(has_key => 0, ready => 'no'), [], set(), $m), 'held', qr/\Ano-key\z/, 'no float key: held');
    is_dec(dec($T0 + 500, own(role => 'held', replica_ok => 0, srv_ok => 0), [], set(), $m), 'held', qr/\Ano-state\z/, 'nothing to start from: held');
    $m = HPS::Float::new_mem($T0);
    $m->{retry_at} = $T0 + 515;
    is_dec(dec($T0 + 500, own(), [], set(others => 0), $m), 'wait', qr/\Aretry-backoff\z/, 'a start that failed is not decided again at once');
    is_dec(dec($T0 + 515, own(), [], set(others => 0), $m), 'start-alone', undef, '... and is after the backoff');
}

# ---- the lone-host rule, with the clock injected
{
    my $m = HPS::Float::new_mem($T0);
    my $s = set(lone_wait_seconds => 120);
    is_dec(dec($T0, own(), [], $s, $m), 'wait', qr/\Alone-wait\z/, 'a host that has heard nobody waits from its start');
    is_dec(dec($T0 + 119, own(), [], $s, $m), 'wait', qr/\Alone-wait\z/, '... 119 s');
    is_dec(dec($T0 + 120, own(), [], $s, $m), 'wait', qr/\Aprobe-needed\z/, '... 120 s: the DHCP probe first');
    is_dec(dec($T0 + 120, own(), [], $s, $m, probe => 1), 'wait', qr/\Adhcp-answers\z/, '... a boot server answers: it does not start');
    $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 120, own(), [], $s, $m, probe => 0), 'wait', qr/\Arouter-check-needed\z/, '... no answer to the probe: the router is asked');
    my $r = dec($T0 + 120, own(), [], $s, $m, probe => 0, router => 1);
    is_dec($r, 'start-alone', qr/\Arouter-answers\z/, '... the router answers: start alone');
    is($r->{seed}, 1, '... seeded from the replica (srv/ holds none)');
    $r = dec($T0 + 120, own(srv_ok => 1, srv_generation => 40), [], $s, $m, probe => 0, router => 1);
    is($r->{seed}, 0, '... no seed when srv/ is as new as the replica');
    $r = dec($T0 + 120, own(srv_ok => 1, srv_generation => 39), [], $s, $m, probe => 0, router => 1);
    is($r->{seed}, 1, '... a seed when the replica is newer than srv/');
    $r = dec($T0 + 120, own(role => 'held', replica_ok => 0, ready => 'no', srv_ok => 1), [], $s, $m, probe => 0, router => 1);
    is_dec($r, 'start-alone', qr/router-answers/, '... a host with srv/ and no replica starts from srv/');
    is($r->{seed}, 0, '... with no seed');
    $r = dec($T0 + 120, own(), [], $s, $m, probe => 0, router => 0);
    is_dec($r, 'refuse-no-router', qr/\Ano-answer-from-router 192\.0\.2\.1\z/, '... no answer from the router: nothing starts');
    $r = dec($T0 + 135, own(), [], $s, $m, probe => 0, router => 0);
    is_dec($r, 'refuse-no-router', undef, '... and the daemon asks again (it passes undef once its try is 15 s old)');
    is_dec(dec($T0 + 135, own(), [], $s, $m, probe => 0), 'wait', qr/\Arouter-check-needed\z/, '... which is what undef asks for');
    $r = dec($T0 + 120, own(), [], set(router => undef), $m, probe => 0);
    is_dec($r, 'start-alone', qr/\Ano-router-set\z/, 'no network_upstream_router: start after the wait');
    is($r->{issue}, 'ips-lone-no-router', '... and the issue ips-lone-no-router is named');
    is_dec(dec($T0 + 119, own(), [], set(router => undef), HPS::Float::new_mem($T0)), 'wait', qr/\Alone-wait\z/, '... not before the wait');
    # a short wait is the setting
    is_dec(dec($T0 + 10, own(), [], set(lone_wait_seconds => 10), HPS::Float::new_mem($T0), probe => 0, router => 1), 'start-alone', qr/router-answers/, 'ips_lone_wait_seconds is the wait');
    # a cluster of one layer host starts at once
    $r = dec($T0, own(), [], set(others => 0), HPS::Float::new_mem($T0));
    is_dec($r, 'start-alone', qr/\Asingle-layer-host\z/, 'a cluster of one layer host: no wait');
    # once an instance is heard the host is not lone: the takeover rules hold
    $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 5, own(), [ peer('c', 'warm', heard => $T0 + 5) ], $s, $m), 'wait', qr/\Asettling\z/, 'a warm peer heard at 5 s: the lone-host rule is over');
    is_dec(dec($T0 + 125, own(), [], $s, $m), 'wait', qr/\Aprobe-needed\z/, '... and it stays over when the peer is gone');
}

# ---- another machine answers for the boot server address (hps-dhcp-guard holder): the same hold-back as a DHCP answer
{
    my $held = 'ip=192.0.2.10 mac=02:aa:bb:cc:dd:01';
    my $m = HPS::Float::new_mem($T0);
    my $r = dec($T0 + 20, own(), [ peer('c', 'warm', heard => $T0 + 20) ], set(), $m, probe => $held);
    is_dec($r, 'wait', qr/\Aaddress-answers ip=192\.0\.2\.10 mac=02:aa:bb:cc:dd:01\z/, 'the holder check finds another machine: no takeover, the reason names address and MAC');
    unlike($r->{reason}, qr/secret|passw|token|credential|psk|private|\bkey\b/i, '... and the reason holds none of the words the log rules withhold');
    is($m->{last_signal}, $T0 + 20, '... and that counts as a signal, as a DHCP answer does');
    is_dec(dec($T0 + 39, own(), [ peer('c', 'warm', heard => $T0 + 39) ], set(), $m), 'wait', qr/\Asettling\z/, '... for another bound');
    $r = dec($T0 + 40, own(), [ peer('c', 'warm', heard => $T0 + 40) ], set(), $m, probe => 0);
    is_dec($r, 'takeover', qr/\Aelected /, 'the holder check free (and DHCP silent): takeover as before');
    # the lone host
    $m = HPS::Float::new_mem($T0);
    is_dec(dec($T0 + 120, own(), [], set(), $m, probe => $held), 'wait', qr/\Aaddress-answers ip=192\.0\.2\.10 mac=/, 'a lone host: held back by the address holder too');
    is_dec(dec($T0 + 120, own(), [], set(), $m, probe => 0), 'wait', qr/\Arouter-check-needed\z/, '... and free: the router is asked, as before');
    # a grant (planned move) takes over with no probe, whatever a probe would say
    $r = dec($T0 + 3, own(), [], set(), HPS::Float::new_mem($T0), grant => { from => 'a', generation => 40 }, probe => $held);
    is_dec($r, 'takeover', qr/\Agrant from=a generation=40\z/, 'a grant: the takeover stands, the probe is not looked at');
}

# ---- two active instances meet
{
    my $m = HPS::Float::new_mem($T0);
    my $me = own(role => 'active', generation => 40, rank => 100, host => 'b');
    is_dec(dec($T0 + 10, $me, [], set(), $m), 'stay-active', qr/\Aserving\z/, 'serving alone');
    my $r = dec($T0 + 10, $me, [ peer('a', 'active', generation => 41, heard => $T0 + 9) ], set(), $m);
    is_dec($r, 'demote', qr/\Amet-active host=a generation=41\z/, 'the higher generation stays: this one stops');
    is($r->{with}, 'a', '... naming the other');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'active', generation => 39, heard => $T0 + 9) ], set(), $m), 'stay-active', qr/\Amet-active-wins\z/, 'the lower generation stops: this one stays');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'active', rank => 50, heard => $T0 + 9) ], set(), $m), 'demote', undef, 'on a tie the lower rank stays (the other)');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'active', rank => 150, heard => $T0 + 9) ], set(), $m), 'stay-active', qr/met-active-wins/, '... (this one)');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'active', heard => $T0 + 9) ], set(), $m), 'demote', undef, 'on a tie of rank the lower host name stays (a, not b)');
    is_dec(dec($T0 + 10, own(role => 'active', host => 'a'), [ peer('b', 'active', heard => $T0 + 9) ], set(), $m), 'stay-active', qr/met-active-wins/, '... (this one, a)');
    is_dec(dec($T0 + 30, $me, [ peer('a', 'active', generation => 99, heard => $T0 + 9) ], set(), $m), 'stay-active', qr/\Aserving\z/, 'an active beacon 21 s old is no meeting');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'warm', generation => 99, heard => $T0 + 9) ], set(), $m), 'stay-active', qr/\Aserving\z/, 'a warm peer with a higher generation is no meeting');
    is_dec(dec($T0 + 10, $me, [ peer('a', 'active', generation => 41, heard => $T0 + 9) ], set(held => 1), $m), 'demote', undef, 'a hold mark does not keep an instance that lost a meeting');
}

# ---- a returning instance never starts while an active one is heard, whatever srv/ it holds
{
    my $m = HPS::Float::new_mem($T0);
    my $back = own(role => 'held', ready => 'no', replica_ok => 0, srv_ok => 1, srv_generation => 90, generation => 90);
    is_dec(dec($T0 + 2, $back, [ peer('a', 'active', generation => 41, heard => $T0 + 2) ], set(), $m), 'stay-warm', qr/active-heard/, 'a host with an old srv/ that hears an active one');
    is_dec(dec($T0 + 400, $back, [ peer('a', 'active', generation => 41, heard => $T0 + 399) ], set(), $m), 'stay-warm', qr/active-heard/, '... for as long as it hears it');
}

# ---- the settings, from a state tree
{
    my $tmp = tempdir(CLEANUP => 1);
    my $t = "$tmp/srv";
    sub spit { my ($p, $c) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $c; close $fh }
    my $cl = "$t/hps-config/clusters/lab";
    is(HPS::Float::takeover_seconds($t, 'lab'), 20, 'ips_float_takeover_seconds defaults to 20');
    is(HPS::Float::lone_wait_seconds($t, 'lab'), 120, 'ips_lone_wait_seconds defaults to 120');
    is(HPS::Float::upstream_router($t, 'lab'), undef, 'network_upstream_router is unset');
    spit("$cl/cluster.db/ips_float_takeover_seconds.json", "6\n");
    is(HPS::Float::takeover_seconds($t, 'lab'), 6, 'takeover seconds: 6 is the lowest');
    spit("$cl/cluster.db/ips_float_takeover_seconds.json", "5\n");
    is(HPS::Float::takeover_seconds($t, 'lab'), 20, '... 5 is out of range');
    spit("$cl/cluster.db/ips_float_takeover_seconds.json", "\"600\"\n");
    is(HPS::Float::takeover_seconds($t, 'lab'), 600, '... 600 is the highest, a string is read');
    spit("$cl/cluster.db/ips_float_takeover_seconds.json", "601\n");
    is(HPS::Float::takeover_seconds($t, 'lab'), 20, '... 601 is out of range');
    spit("$cl/cluster.db/ips_lone_wait_seconds.json", "10\n");
    is(HPS::Float::lone_wait_seconds($t, 'lab'), 10, 'lone wait: 10 is the lowest');
    spit("$cl/cluster.db/ips_lone_wait_seconds.json", "3601\n");
    is(HPS::Float::lone_wait_seconds($t, 'lab'), 120, '... 3601 is out of range');
    spit("$cl/cluster.db/ips_lone_wait_seconds.json", "9\n");
    is(HPS::Float::lone_wait_seconds($t, 'lab'), 120, '... 9 is out of range');
    spit("$cl/cluster.db/network_upstream_router.json", "\"192.0.2.1\"\n");
    is(HPS::Float::upstream_router($t, 'lab'), '192.0.2.1', 'the router is an address');
    spit("$cl/cluster.db/network_upstream_router.json", "\"gateway\"\n");
    is(HPS::Float::upstream_router($t, 'lab'), undef, '... a name is not');
    # the layer hosts the state names
    is(HPS::Float::other_layer_hosts($t, 'lab', 'bsl1'), 0, 'no hosts in the registry: none');
    my $mk = sub { my ($mac, $type, $name, $paired) = @_; spit("$cl/hosts/$mac.db/TYPE.json", "\"$type\"\n"); spit("$cl/hosts/$mac.db/HOSTNAME.json", "\"$name\"\n"); spit("$cl/hosts/$mac.db/ctrl_exec_paired_at.json", "\"x\"\n") if $paired };
    $mk->('525400aabb01', 'BSL', 'bsl1', 1);
    is(HPS::Float::other_layer_hosts($t, 'lab', 'bsl1'), 0, 'this host alone');
    $mk->('525400aabb02', 'BSL,BASE', 'bsl2.lab.example', 1);
    is(HPS::Float::other_layer_hosts($t, 'lab', 'bsl1'), 1, 'a second paired host of TYPE BSL,BASE');
    $mk->('525400aabb03', 'TCH', 'tch1', 1);
    $mk->('525400aabb04', 'BSL', 'bsl3', 0);
    is(HPS::Float::other_layer_hosts($t, 'lab', 'bsl1'), 1, 'a TCH host and an unpaired BSL host are not counted');
    is(HPS::Float::other_layer_hosts($t, 'lab', 'bsl2'), 1, 'seen from the other host (a short name against a full one): the first');
    my $s = HPS::Float::settings($t, 'lab', 'bsl1', switch => 'on', held => 1);
    is_deeply([ @$s{qw(switch held takeover_seconds lone_wait_seconds others router beacon election_wait)} ], [ 'on', 1, 20, 120, 1, undef, 2, 10 ], 'settings() gathers them');
    is(HPS::Float::settings($t, 'lab', 'bsl1', switch => 'maybe')->{switch}, 'off', 'a switch that is not on is off');
}

done_testing;
