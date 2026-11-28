#!/usr/bin/env perl
# The DHCP guard (docs/DHCP-GUARD.md): settings, packet build and parse, foreign
# / own / allowed classification, the state machine, and the loop's tick with its
# probe and issue register injected; one real probe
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
is(($G->can('mode')->('report'))[0], 'report', 'mode report');
is(($G->can('mode')->(' OFF '))[0], 'off', 'mode off, any case, trimmed');
my ($m, $w) = $G->can('mode')->('block');
is($m, 'report', 'mode: an unknown word is report');
like($w, qr/dhcp_guard='block'/, 'and is warned about');
my ($em, $ew) = $G->can('mode')->('enforce');
is($em, 'report', 'mode: a value of an earlier release is an unknown word too');
like($ew, qr/dhcp_guard='enforce'/, 'and is warned about');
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
is(scalar HPS::DhcpGuard::parse_dhcp('short'), undef, 'a short packet is not DHCP');
is(scalar HPS::DhcpGuard::parse_dhcp("\0" x 300), undef, 'no magic cookie: not DHCP');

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
is(scalar HPS::DhcpGuard::arp_mac($arp, '10.0.0.9', 'eth1'), 'aa:bb:cc:dd:ee:ff', 'arp: the MAC of a complete entry');
is(scalar HPS::DhcpGuard::arp_mac($arp, '10.0.0.9', 'eth2'), undef, 'arp: another interface');
is(scalar HPS::DhcpGuard::arp_mac($arp, '10.0.0.8', 'eth1'), undef, 'arp: an incomplete entry');

#--- the state machine
my $T = 1_800_000_000;
my $F = { kind => 'foreign', servers => [ { server => '10.0.0.9', yiaddr => '10.0.0.77', mac => 'aa:bb:cc:dd:ee:ff', iface => 'eth1' } ] };
my $C = { kind => 'clean' };
my $E = { kind => 'error', error => 'no route' };
sub run {
    my ($s, @obs) = @_;
    my @all;
    for my $ob (@obs) { my ($ns, @a) = HPS::DhcpGuard::step($s, $ob, now => $T++); $s = $ns; push @all, @a }
    return ($s, @all);
}
sub acts { return join ',', map { $_->{act} } @_ }

{
    my ($s, @a) = run(HPS::DhcpGuard::new_state(), $F);
    is(acts(@a), 'foreign', 'a foreign probe: the issue action');
    ok($a[0]{new}, 'the first sight of a server is new');
    ($s, @a) = run($s, $F);
    ok(!$a[0]{new}, 'the next sight is not new');
    ($s, @a) = run($s, $C, $C);
    is(acts(@a), '', 'two clean probes: nothing');
    is_deeply([ sort keys %{ $s->{foreign} } ], ['10.0.0.9'], 'the server is still remembered');
    ($s, @a) = run($s, $C);
    is(acts(@a), 'resolve', 'the third consecutive clean probe resolves');
    is($a[0]{server}, '10.0.0.9', 'the foreign server\'s issue');
    is_deeply($s->{foreign}, {}, 'nothing remembered');
}
{
    my ($s) = run(HPS::DhcpGuard::new_state(), $F, $C, $C, $F, $C, $C);
    is($s->{clean_streak}, 2, 'a foreign probe resets the clean count');
    is_deeply([ sort keys %{ $s->{foreign} } ], ['10.0.0.9'], 'and the server stays');
}
{
    my ($s, @a) = run(HPS::DhcpGuard::new_state(), $C, $C, $C);
    is(acts(@a), '', 'clean probes with no foreign server: no action at all');
}
{
    my ($s, @a) = run(HPS::DhcpGuard::new_state(), $E, $E);
    is($s->{error_streak}, 2, 'probes that could not run are counted');
    is(acts(@a), '', 'no issue before the third');
    ($s, @a) = run($s, $E);
    is(acts(@a), 'blind', 'the third in a row raises the cannot-probe issue');
    ($s, @a) = run($s, $E);
    is(acts(@a), '', 'a fourth does not raise it again');
    ($s, @a) = run($s, $C);
    is(acts(@a), 'unblind', 'a probe that runs again resolves it');
    is($s->{error_streak}, 0, 'and resets the count');
}
{
    my ($s) = run(HPS::DhcpGuard::new_state(), $F, $C, $C, $E, $C);
    is_deeply($s->{foreign}, {}, 'an error between clean probes neither counts nor resets them');
}
{
    my $s0 = HPS::DhcpGuard::new_state();
    my ($s) = run($s0, $F);
    is_deeply($s0, HPS::DhcpGuard::new_state(), 'step copies the state, never changes the argument');
}

#--- status
like(HPS::DhcpGuard::status_text((run(HPS::DhcpGuard::new_state(), $F))[0], mode => 'report', interval => 60, allow => [], iface => 'eth1', own_ip => '10.0.0.1'),
    qr/mode: report.*foreign servers: \n  10\.0\.0\.9 mac=aa:bb:cc:dd:ee:ff/s, 'status names the foreign server with its MAC');

#--- the tick: settings, probe, issues, state
{
    my $dir = tempdir(CLEANUP => 1);
    my $idir = tempdir(CLEANUP => 1);
    my @log;
    my %set = (mode => 'report', interval => 60, allow => [], iface => 'eth1', own_ip => '10.0.0.1', warnings => []);
    my @probes;
    my $now = $T;
    my $issues = HPS::Issues->new(dir => $idir, now => sub { $now }, logger => sub { push @log, "$_[0] $_[1]" });
    my $mk = sub { HPS::DhcpGuard->new(services_dir => $dir, issues => $issues, settings => sub { return +{ %set } },
        probe => sub { shift @probes }, find_mac => sub { 'aa:bb:cc:dd:ee:ff' }, now => sub { $now++ }, logger => sub { push @log, "$_[0] $_[1]" }, @_) };
    my $g = $mk->();
    my $offer = { offers => [ { server => '10.0.0.9', yiaddr => '10.0.0.77', from => '10.0.0.9' } ] };
    my $none  = { offers => [ { server => '10.0.0.1', yiaddr => '10.0.0.78', from => '10.0.0.1' } ] };

    @probes = ($none);
    $g->tick;
    is(scalar($issues->list), 0, 'a clean probe: no issue');
    @probes = ($offer);
    $g->tick;
    my @open = $issues->list;
    is(scalar @open, 1, 'a foreign server: one issue');
    is($open[0]{key}, 'dhcp-foreign-server:10.0.0.9', 'keyed by the foreign server');
    is($open[0]{fields}{mac}, 'aa:bb:cc:dd:ee:ff', 'with its MAC');
    is($open[0]{fields}{iface}, 'eth1', 'and the interface');
    is($open[0]{severity}, 'warning', 'severity warning');
    like($open[0]{summary}, qr/10\.0\.0\.9.*mac aa:bb:cc:dd:ee:ff.*boot request before this IPS/, 'the summary says what the stray server can do');
    ok((grep { /HPS-ALERT.*state=warning/ } @log), 'a new foreign server is one event line');
    ok(-f "$dir/dhcp-guard.json", 'the state file is written');
    my @files = glob("$dir/*");
    is_deeply([ map { s{.*/}{}r } @files ], ['dhcp-guard.json'], 'and it is the only file the guard writes');

    @probes = ($offer);
    $g->tick;
    is(scalar($issues->list), 1, 'a repeat sighting adds to the issue');
    is(($issues->list)[0]{seen}, 2, 'seen counts up');

    @probes = ($none, $none);
    $g->tick; $g->tick;
    is(scalar($issues->list), 1, 'two clean probes: still open');
    @probes = ($none);
    $g->tick;
    is(scalar($issues->list), 0, 'the third resolves the issue');
    my ($res) = $issues->list(all => 1);
    is($res->{resolution}{by}, 'dhcp-guard', 'by the guard');

    # state survives a new process
    @probes = ($offer);
    $mk->()->tick;
    @probes = ($none, $none);
    my $g2 = $mk->();
    $g2->tick; $g2->tick;
    is(scalar($issues->list), 1, 'a restarted guard keeps counting from the state file');
    @probes = ($none);
    $g2->tick;
    is(scalar($issues->list), 0, 'and resolves on the third');

    # the cannot-probe issue and its end
    @probes = ({ error => 'cannot send the DISCOVER out of eth1: Network is unreachable' }) x 3;
    $g2->tick for 1 .. 3;
    my ($bl) = $issues->list;
    is($bl->{kind}, 'dhcp-guard-blind', 'three probes that cannot run: the cannot-probe issue');
    is($bl->{key}, 'dhcp-guard-blind:eth1', 'keyed by the interface');
    @probes = ($none);
    $g2->tick;
    is(scalar($issues->list), 0, 'a probe that runs again resolves it');

    # off and interval 0: no probe at all
    my $calls = 0;
    for my $idle ({ mode => 'off' }, { interval => 0 }) {
        my %saved = %set;
        %set = (%set, %$idle);
        my $g5 = $mk->(probe => sub { $calls++; return +{ offers => [] } });
        my $r = $g5->tick;
        ok(!defined $r->{obs}, 'idle (' . join(',', %$idle) . '): no observation');
        %set = %saved;
    }
    is($calls, 0, 'off and interval 0: no probe is sent');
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
