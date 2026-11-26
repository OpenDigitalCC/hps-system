#!/usr/bin/env perl
# The DHCP guard (docs/DHCP-GUARD.md): settings, packet build and parse, foreign
# / own / allowed classification, the state machine, the guard file, and the loop's
# tick with its probe, dnsmasq restart and issue register injected; one real probe
# over loopback against a forked fake DHCP server.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use POSIX ();
use Socket qw(AF_INET SOCK_DGRAM inet_aton inet_ntoa pack_sockaddr_in unpack_sockaddr_in INADDR_ANY);
use HPS::DhcpGuard;
use HPS::Issues;

my $G = 'HPS::DhcpGuard';

#--- settings
is_deeply([ $G->can('mode')->(undef) ], [ 'report', undef ], 'mode: unset is report (the shipped default)');
is(($G->can('mode')->('enforce'))[0], 'enforce', 'mode enforce');
is(($G->can('mode')->(' OFF '))[0], 'off', 'mode off, any case, trimmed');
my ($m, $w) = $G->can('mode')->('block');
is($m, 'report', 'mode: an unknown word is report, never a guess that changes dnsmasq');
like($w, qr/dhcp_guard='block'/, 'and is warned about');
is_deeply([ $G->can('interval')->(undef) ], [ 60, undef ], 'interval: default 60');
is_deeply([ $G->can('interval')->('0') ], [ 0, undef ], 'interval: 0 idles');
is_deeply([ $G->can('interval')->('10') ], [ 10, undef ], 'interval: 10 is the least');
for my $bad ('9', '86401', 'x', '-1') {
    my ($v, $wn) = $G->can('interval')->($bad);
    is($v, 60, "interval '$bad': 60");
    like($wn, qr/dhcp_guard_interval_seconds='\Q$bad\E'/, "interval '$bad': warned");
}
is_deeply([ $G->can('allow_list')->(undef) ], [ [], undef ], 'allow: unset is empty');
is_deeply([ $G->can('allow_list')->('10.0.0.5, 10.0.0.6 10.0.0.5') ], [ [ '10.0.0.5', '10.0.0.6' ], undef ], 'allow: commas and spaces, no duplicates');
my ($al, $aw) = $G->can('allow_list')->('10.0.0.5 nope 300.1.1.1');
is_deeply($al, ['10.0.0.5'], 'allow: bad tokens dropped');
like($aw, qr/nope 300\.1\.1\.1/, 'and named');

#--- packets
my $mac = HPS::DhcpGuard::PROBE_MAC;
is($mac, '02:48:50:53:00:01', 'the probe MAC is locally administered and fixed');
my $d = HPS::DhcpGuard::build_discover(xid => 0xDEADBEEF);
is(length $d, 300, 'DISCOVER: 300 bytes');
is(unpack('C', $d), 1, 'DISCOVER: BOOTREQUEST');
is(unpack('N', substr($d, 4, 4)), 0xDEADBEEF, 'DISCOVER: xid');
is(unpack('n', substr($d, 10, 2)), 0x8000, 'DISCOVER: BROADCAST flag');
is(HPS::DhcpGuard::mac_text(substr($d, 28, 6)), $mac, 'DISCOVER: chaddr is the probe MAC');
is(substr($d, 236, 4), "\x63\x82\x53\x63", 'DISCOVER: magic cookie');
my $p = HPS::DhcpGuard::parse_dhcp($d);
is($p->{msg_type}, 1, 'DISCOVER parses back: type 1');
is($p->{chaddr}, $mac, 'and its chaddr');
is(unpack('H*', $p->{options}{61}), '01' . join('', split /:/, $mac), 'client id option is type 1 and the MAC');
is(HPS::DhcpGuard::parse_dhcp('short'), undef, 'a short packet is not DHCP');
is(HPS::DhcpGuard::parse_dhcp("\0" x 300), undef, 'no magic cookie: not DHCP');

sub offer {
    my (%o) = @_;
    my $pkt = pack('C4 N n n a4 a4 a4 a4 a16 a64 a128 a4', 2, 1, 6, 0, $o{xid}, 0, 0x8000,
        "\0" x 4, inet_aton($o{yiaddr} // '10.0.0.77'), "\0" x 4, "\0" x 4,
        HPS::DhcpGuard::mac_bytes($o{mac} // $mac), '', '', "\x63\x82\x53\x63");
    $pkt .= pack('C3', 53, 1, $o{type} // 2);
    $pkt .= pack('C C a4', 54, 4, inet_aton($o{server})) if defined $o{server};
    $pkt .= pack('C', 255);
    return $pkt;
}
my $o = HPS::DhcpGuard::parse_dhcp(offer(xid => 7, server => '10.0.0.9'));
is($o->{server_id}, '10.0.0.9', 'offer: option 54 is the server');
is($o->{yiaddr}, '10.0.0.77', 'offer: yiaddr');
is(HPS::DhcpGuard::offer_server($o, '10.0.0.200'), '10.0.0.9', 'offer_server: option 54 wins over the source');
my $o2 = HPS::DhcpGuard::parse_dhcp(offer(xid => 7));
is(HPS::DhcpGuard::offer_server($o2, '10.0.0.200'), '10.0.0.200', 'offer_server: without option 54, the source address');
ok(HPS::DhcpGuard::is_probe_offer($o, 7), 'an offer with the probe xid and MAC counts');
ok(!HPS::DhcpGuard::is_probe_offer($o, 8), 'another xid does not');
ok(!HPS::DhcpGuard::is_probe_offer(HPS::DhcpGuard::parse_dhcp(offer(xid => 7, mac => '02:00:00:00:00:09', server => '10.0.0.9')), 7), 'another client MAC does not');
ok(!HPS::DhcpGuard::is_probe_offer(HPS::DhcpGuard::parse_dhcp(offer(xid => 7, type => 5, server => '10.0.0.9')), 7), 'an ACK is not an offer');
my $trunc = substr(offer(xid => 7, server => '10.0.0.9'), 0, 245);
ok(defined HPS::DhcpGuard::parse_dhcp($trunc), 'a packet cut inside the options still parses (what is whole)');

#--- classification
is(HPS::DhcpGuard::classify('10.0.0.1', '10.0.0.1', []), 'own', 'the IPS itself is own');
is(HPS::DhcpGuard::classify('10.0.0.5', '10.0.0.1', ['10.0.0.5']), 'allowed', 'a server in the allow list is allowed');
is(HPS::DhcpGuard::classify('10.0.0.9', '10.0.0.1', ['10.0.0.5']), 'foreign', 'any other server is foreign');
my $sum = HPS::DhcpGuard::summarise([
    { server => '10.0.0.1', yiaddr => 'a', from => 'a' }, { server => '10.0.0.5', yiaddr => 'b', from => 'b' },
    { server => '10.0.0.9', yiaddr => '10.0.0.77', from => '10.0.0.9' }, { server => '10.0.0.9', yiaddr => 'x', from => 'x' } ], '10.0.0.1', ['10.0.0.5']);
is_deeply([ map { $_->{server} } @{ $sum->{foreign} } ], ['10.0.0.9'], 'summarise: one foreign entry per address');
is($sum->{foreign}[0]{yiaddr}, '10.0.0.77', 'summarise: the first offer is kept');
is_deeply($sum->{other}, { '10.0.0.1' => 'own', '10.0.0.5' => 'allowed' }, 'summarise: own and allowed named');
is(scalar @{ HPS::DhcpGuard::summarise([], '10.0.0.1')->{foreign} }, 0, 'no offers: nothing foreign');

#--- arp
my $arp = "IP address       HW type     Flags       HW address            Mask     Device\n10.0.0.9  0x1  0x2  aa:bb:cc:dd:ee:ff  *  eth1\n10.0.0.8  0x1  0x0  00:00:00:00:00:00  *  eth1\n";
is(HPS::DhcpGuard::arp_mac($arp, '10.0.0.9', 'eth1'), 'aa:bb:cc:dd:ee:ff', 'arp: the MAC of a complete entry');
is(HPS::DhcpGuard::arp_mac($arp, '10.0.0.9', 'eth2'), undef, 'arp: another interface');
is(HPS::DhcpGuard::arp_mac($arp, '10.0.0.8', 'eth1'), undef, 'arp: an incomplete entry');

#--- the guard file
like(HPS::DhcpGuard::conf_text(1), qr/^dhcp-ignore=tag:!known$/m, 'guarded: the dhcp-ignore line');
unlike(HPS::DhcpGuard::conf_text(0), qr/^[^#\n]/m, 'released: comments only');
ok(HPS::DhcpGuard::conf_is_guarded(HPS::DhcpGuard::conf_text(1)), 'conf_is_guarded reads the guarded text');
ok(!HPS::DhcpGuard::conf_is_guarded(HPS::DhcpGuard::conf_text(0)), 'and the released text');
ok(!HPS::DhcpGuard::conf_is_guarded("# dhcp-ignore=tag:!known\n"), 'a commented line is not a guard');
ok(!HPS::DhcpGuard::conf_is_guarded(undef), 'a missing file is not guarded');

#--- the state machine
my $T = 1_800_000_000;
my $F = { kind => 'foreign', servers => [ { server => '10.0.0.9', yiaddr => '10.0.0.77', mac => 'aa:bb:cc:dd:ee:ff', iface => 'eth1' } ] };
my $C = { kind => 'clean' };
my $E = { kind => 'error', error => 'no route' };
sub run {
    my ($s, $mode, @obs) = @_;
    my @all;
    for my $ob (@obs) { my ($ns, @a) = HPS::DhcpGuard::step($s, $ob, mode => $mode, now => $T++); $s = $ns; push @all, @a }
    return ($s, @all);
}
sub acts { return join ',', map { $_->{act} } @_ }

{
    my ($s, @a) = run(HPS::DhcpGuard::new_state(), 'enforce', $F);
    ok($s->{guarded}, 'enforce: one foreign probe guards at once');
    is(acts(@a), 'guard,foreign', 'enforce: guard, then the issue action');
    ok($a[1]{new}, 'the first sight of a server is new');
    ($s, @a) = run($s, 'enforce', $F);
    is(acts(@a), 'foreign', 'the next foreign probe: the issue only, no second guard');
    ok(!$a[0]{new}, 'and not new');
    ($s, @a) = run($s, 'enforce', $C, $C);
    ok($s->{guarded}, 'two clean probes: still guarded');
    is(acts(@a), '', 'and nothing happens');
    ($s, @a) = run($s, 'enforce', $C);
    ok(!$s->{guarded}, 'the third consecutive clean probe releases');
    is(acts(@a), 'release,resolve', 'release and resolve the issue');
    is($a[1]{server}, '10.0.0.9', 'the resolved issue is the foreign server\'s');
    is_deeply($s->{foreign}, {}, 'no foreign server remembered');
}
{
    my ($s) = run(HPS::DhcpGuard::new_state(), 'enforce', $F, $C, $C, $F, $C, $C);
    ok($s->{guarded}, 'a foreign probe resets the clean count');
    is($s->{clean_streak}, 2, 'two clean probes since');
}
{
    my $st = HPS::DhcpGuard::new_state();
    $st->{guarded} = 1;    # the IPS started guarded
    my ($s, @a) = run($st, 'enforce', $C);
    ok(!$s->{guarded}, 'the first clean probe releases a guard no foreign server set');
    is(acts(@a), 'release', 'and there is no issue to resolve');
}
{
    my $st = HPS::DhcpGuard::new_state();
    $st->{guarded} = 1;
    my ($s, @a) = run($st, 'enforce', $E, $E);
    ok($s->{guarded}, 'probes that could not run change nothing');
    is($s->{error_streak}, 2, 'and are counted');
    is(acts(@a), '', 'no issue before the third');
    ($s, @a) = run($s, 'enforce', $E);
    is(acts(@a), 'blind', 'the third in a row raises the cannot-probe issue');
    ok($s->{guarded}, 'the guard it started with is kept');
    ($s, @a) = run($s, 'enforce', $E);
    is(acts(@a), '', 'a fourth does not raise it again');
    ($s, @a) = run($s, 'enforce', $C);
    is(acts(@a), 'unblind,release', 'a probe that runs again resolves it');
    is($s->{error_streak}, 0, 'and resets the count');
}
{
    my ($s) = run(HPS::DhcpGuard::new_state(), 'enforce', $F, $C, $C, $E, $C);
    ok(!$s->{guarded}, 'an error between clean probes neither counts nor resets them');
}
{
    my ($s, @a) = run(HPS::DhcpGuard::new_state(), 'report', $F);
    ok(!$s->{guarded}, 'report: a foreign server never guards');
    is(acts(@a), 'foreign', 'report: the issue action only');
    ($s, @a) = run($s, 'report', $C, $C, $C);
    is(acts(@a), 'resolve', 'report: the issue resolves after 3 clean probes');
    ($s, @a) = run(HPS::DhcpGuard::new_state(), 'report', $E, $E, $E);
    is(acts(@a), 'blind', 'report: the cannot-probe issue is raised');
}
{
    my $st = HPS::DhcpGuard::new_state();
    $st->{guarded} = 1;
    my ($s, @a) = run($st, 'report', $E);
    ok(!$s->{guarded}, 'report lifts a guard left from enforce');
    is($a[0]{act}, 'release', 'with a release');
    my ($s2, @b) = run($st, 'off', { kind => 'idle', why => 'dhcp_guard=off' });
    ok(!$s2->{guarded}, 'off (idle) releases a guard');
    is(acts(@b), 'release', 'once');
    my ($s3, @c) = run($s2, 'off', { kind => 'idle', why => 'dhcp_guard=off' });
    is(acts(@c), '', 'and nothing more');
    ok(!defined $s3->{last_probe_at}, 'idle is not a probe');
}
{
    my $s0 = HPS::DhcpGuard::new_state();
    my ($s, @a) = run($s0, 'enforce', { kind => 'idle', why => 'interval 0' });
    is(acts(@a), '', 'idle with nothing guarded: nothing');
    is_deeply($s0, HPS::DhcpGuard::new_state(), 'step copies the state, never changes the argument');
}

#--- status
like(HPS::DhcpGuard::status_text($_ = (run(HPS::DhcpGuard::new_state(), 'enforce', $F))[0], mode => 'enforce', interval => 60, allow => [], iface => 'eth1', own_ip => '10.0.0.1', conf_path => '/x/dhcp_guard.conf', conf_guarded => 1),
    qr/state: GUARDED.*\n.*\n.*foreign servers: \n  10\.0\.0\.9 mac=aa:bb:cc:dd:ee:ff/s, 'status names the state and the foreign server with its MAC');

#--- the tick: settings, probe, issues, the file and the dnsmasq restart
{
    my $dir = tempdir(CLEANUP => 1);
    my $idir = tempdir(CLEANUP => 1);
    my @log;
    my @restarts;
    my %set = (mode => 'enforce', interval => 60, allow => [], iface => 'eth1', own_ip => '10.0.0.1', warnings => []);
    my @probes;
    my $now = $T;
    my $issues = HPS::Issues->new(dir => $idir, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
    my $g = HPS::DhcpGuard->new(services_dir => $dir, issues => $issues, settings => sub { return +{ %set } },
        probe => sub { shift @probes }, restart => sub { push @restarts, 1; return 0 },
        find_mac => sub { 'aa:bb:cc:dd:ee:ff' }, now => sub { $now++ }, logger => sub { push @log, "$_[0] $_[1]" });
    my $offer = { offers => [ { server => '10.0.0.9', yiaddr => '10.0.0.77', from => '10.0.0.9' } ] };
    my $none  = { offers => [ { server => '10.0.0.1', yiaddr => '10.0.0.78', from => '10.0.0.1' } ] };

    # the IPS started guarded (the generator's file)
    open(my $fh, '>', "$dir/dhcp_guard.conf") or die; print {$fh} HPS::DhcpGuard::conf_text(1); close $fh;
    @probes = ($none);
    $g->tick;
    ok(!HPS::DhcpGuard::conf_is_guarded($g->read_conf), 'tick 1: the first clean probe releases the file');
    is(scalar @restarts, 1, 'tick 1: dnsmasq restarted once');
    @probes = ($none);
    $g->tick;
    is(scalar @restarts, 1, 'tick 2: a clean probe while released restarts nothing');

    @probes = ($offer);
    my $r = $g->tick;
    ok(HPS::DhcpGuard::conf_is_guarded($g->read_conf), 'tick 3: a foreign server: the file is guarded');
    is(scalar @restarts, 2, 'tick 3: dnsmasq restarted');
    my @open = $issues->list;
    is(scalar @open, 1, 'one issue opened');
    is($open[0]{key}, 'dhcp-foreign-server:10.0.0.9', 'keyed by the foreign server');
    is($open[0]{fields}{mac}, 'aa:bb:cc:dd:ee:ff', 'with its MAC');
    is($open[0]{fields}{iface}, 'eth1', 'and the interface');
    is($open[0]{severity}, 'urgent', 'enforce: urgent');
    like($open[0]{summary}, qr/10\.0\.0\.9.*mac aa:bb:cc:dd:ee:ff.*boot request before this IPS/, 'the summary says what the stray server can do');
    ok((grep { /HPS-ALERT.*state=tripped/ } @log), 'the state change is one event line');
    ok(-f "$dir/dhcp-guard.json", 'the state file is written');

    @probes = ($offer);
    $g->tick;
    is(scalar @restarts, 2, 'a repeat sighting restarts nothing');
    is(scalar($issues->list), 1, 'and adds no issue (it adds to the open one)');
    is(($issues->list)[0]{seen}, 2, 'seen counts up');

    @probes = ($none, $none);
    $g->tick; $g->tick;
    ok(HPS::DhcpGuard::conf_is_guarded($g->read_conf), 'two clean probes: still guarded');
    @probes = ($none);
    $g->tick;
    ok(!HPS::DhcpGuard::conf_is_guarded($g->read_conf), 'the third releases the file');
    is(scalar @restarts, 3, 'and restarts dnsmasq');
    is(scalar($issues->list), 0, 'the issue is resolved');
    my ($res) = $issues->list(all => 1);
    is($res->{resolution}{by}, 'dhcp-guard', 'by the guard');

    # a restart that fails is retried at the next tick
    @probes = ($offer);
    my $fail = 1;
    my $g2 = HPS::DhcpGuard->new(services_dir => $dir, issues => $issues, settings => sub { return +{ %set } },
        probe => sub { shift @probes }, restart => sub { push @restarts, 1; return $fail ? 2 : 0 },
        find_mac => sub { undef }, now => sub { $now++ }, logger => sub { push @log, "$_[0] $_[1]" });
    $g2->tick;
    is($g2->load_state->{restart_pending}, 1, 'a failed restart is remembered');
    my $before = @restarts;
    $fail = 0;
    @probes = ($offer);
    $g2->tick;
    is(scalar @restarts, $before + 1, 'and retried at the next tick');
    is($g2->load_state->{restart_pending}, 0, 'then cleared');
    $issues->resolve_key('dhcp-foreign-server:10.0.0.9', 'test');

    # report: the issue, never the file
    %set = (%set, mode => 'report');
    open($fh, '>', "$dir/dhcp_guard.conf") or die; print {$fh} HPS::DhcpGuard::conf_text(0); close $fh;
    my $g3 = HPS::DhcpGuard->new(services_dir => tempdir(CLEANUP => 1), issues => $issues, settings => sub { return +{ %set } },
        probe => sub { shift @probes }, restart => sub { push @restarts, 1; 0 }, find_mac => sub { undef }, now => sub { $now++ }, logger => sub { });
    $before = @restarts;
    @probes = ($offer);
    $g3->tick;
    ok(!HPS::DhcpGuard::conf_is_guarded($g3->read_conf), 'report: the file stays released');
    is(scalar @restarts, $before, 'report: dnsmasq is not restarted');
    my ($ri) = $issues->list;
    is($ri->{severity}, 'warning', 'report: the issue is a warning');
    unlike($ri->{summary}, qr/enforce/, 'and does not mention enforce');
    $issues->resolve_key($ri->{key}, 'test');

    # the cannot-probe issue and its end
    @probes = ({ error => 'cannot send the DISCOVER out of eth1: Network is unreachable' }) x 3;
    $g3->tick for 1 .. 3;
    my ($bl) = $issues->list;
    is($bl->{kind}, 'dhcp-guard-blind', 'three probes that cannot run: the cannot-probe issue');
    is($bl->{key}, 'dhcp-guard-blind:eth1', 'keyed by the interface');
    @probes = ($none);
    $g3->tick;
    is(scalar($issues->list), 0, 'a probe that runs again resolves it');

    # off: no probe at all
    %set = (%set, mode => 'off');
    my $calls = 0;
    my $g5 = HPS::DhcpGuard->new(services_dir => $g3->dir, issues => $issues, settings => sub { return +{ %set } },
        probe => sub { $calls++; return +{ offers => [] } }, restart => sub { 0 }, find_mac => sub { undef }, now => sub { $now++ }, logger => sub { });
    $g5->tick;
    is($calls, 0, 'off: no probe is sent');

    # interval 0 releases the start guard and probes nothing
    %set = (%set, mode => 'enforce', interval => 0);
    my $d4 = tempdir(CLEANUP => 1);
    open($fh, '>', "$d4/dhcp_guard.conf") or die; print {$fh} HPS::DhcpGuard::conf_text(1); close $fh;
    my $g4 = HPS::DhcpGuard->new(services_dir => $d4, issues => $issues, settings => sub { return +{ %set } },
        probe => sub { die "probed while idle\n" }, restart => sub { push @restarts, 1; 0 }, find_mac => sub { undef }, now => sub { $now++ }, logger => sub { });
    $g4->tick;
    ok(!HPS::DhcpGuard::conf_is_guarded($g4->read_conf), 'interval 0: the guard the IPS started with is released, no probe');
}

#--- one real probe over loopback
{
    socket(my $srv, AF_INET, SOCK_DGRAM, 0) or die;
    bind($srv, pack_sockaddr_in(0, inet_aton('127.0.0.1'))) or die;
    my ($sport) = unpack_sockaddr_in(getsockname($srv));
    my $pid = fork();
    die unless defined $pid;
    if (!$pid) {
        my $rin = '';
        vec($rin, fileno($srv), 1) = 1;
        if (select(my $rout = $rin, undef, undef, 5)) {
            my $from = recv($srv, my $buf, 1500, 0);
            my $q = HPS::DhcpGuard::parse_dhcp($buf);
            send($srv, offer(xid => $q->{xid}, server => '10.9.9.9'), 0, $from) if $q && $q->{msg_type} == 1 && $q->{flags} == 0x8000;
        }
        POSIX::_exit(0);
    }
    my $r = HPS::DhcpGuard::probe(dest => '127.0.0.1', dest_port => $sport, local_port => 0, timeout => 3);
    waitpid($pid, 0);
    is_deeply([ map { $_->{server} } @{ $r->{offers} } ], ['10.9.9.9'], 'probe: the offer of a fake server is heard (option 54)');
    my $none = HPS::DhcpGuard::probe(dest => '127.0.0.1', dest_port => 9, local_port => 0, timeout => 0.3);
    is_deeply($none->{offers}, [], 'probe: no server, no offers');
    my $bad = HPS::DhcpGuard::probe(iface => 'no-such-if0', dest => '127.0.0.1', dest_port => 9, local_port => 0, timeout => 0.2);
    like($bad->{error}, qr/interface no-such-if0/, 'probe: an interface that cannot be bound is an error, not a clean result');
}

done_testing;
