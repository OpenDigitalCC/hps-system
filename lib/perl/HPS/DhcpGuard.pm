package HPS::DhcpGuard;
# The DHCP guard (docs/DHCP-GUARD.md): looks for another DHCP server on the
# provisioning network and reports it. A second server can answer a node's boot
# request before the IPS does and so take the node. The guard only probes and
# reports: it opens an issue naming the stray server's address and MAC, and
# resolves it when the server has been gone for 3 probes. It changes nothing in
# dnsmasq.
#
# Pure parts (unit-tested, no I/O): the settings (mode, interval, allow list),
# build_discover, parse_dhcp, offer_server, classify, summarise, arp_mac, step
# (the state machine) and status_text. I/O parts: probe (one DHCPDISCOVER and
# the offers heard), find_mac, and the class (state file, issue register, log).
#
# State machine (step): a probe that hears a foreign server opens (or adds to)
# an issue; 3 consecutive clean probes resolve it. A probe that could not run
# changes nothing else, is counted, and after 3 in a row raises its own issue.
# Core Perl only.

use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Socket qw(AF_INET SOCK_DGRAM SOL_SOCKET SO_BROADCAST SO_REUSEADDR
    inet_aton inet_ntoa pack_sockaddr_in unpack_sockaddr_in INADDR_ANY);
use IO::Select ();
use JSON::PP ();
use POSIX ();
use Time::HiRes ();
use HPS::Event ();
use HPS::Issues ();
use HPS::Registry ();

# Core Socket does not export SO_BINDTODEVICE; 25 is its value on Linux (asm-generic/socket.h).
use constant SO_BINDTODEVICE => 25;
use constant PROBE_MAC      => '02:48:50:53:00:01';
use constant LISTEN_SECS    => 3;
use constant CLEAN_NEEDED   => 3;    # consecutive clean probes that resolve a foreign-server issue
use constant ERRORS_NEEDED  => 3;    # consecutive probes that could not run before the blind issue
use constant DEFAULT_MODE   => 'report';
use constant DEFAULT_INTERVAL => 60;
use constant MIN_INTERVAL   => 10;
use constant MAX_INTERVAL   => 86400;
use constant KIND_FOREIGN   => 'dhcp-foreign-server';
use constant KIND_BLIND     => 'dhcp-guard-blind';
use constant STATE_VERSION  => 1;

our @MODES = qw(report off);

#--- settings -----------------------------------------------------------------

# mode($raw): (mode, warning). Unset is report; an unknown value is report too
# and says so.
sub mode ($raw) {
    return (DEFAULT_MODE, undef) unless defined $raw && length $raw;
    my $v = lc $raw;
    $v =~ s/\A\s+|\s+\z//g;
    return ($v, undef) if grep { $_ eq $v } @MODES;
    return (DEFAULT_MODE, "dhcp_guard='$raw' is not report or off; using " . DEFAULT_MODE);
}

# interval($raw): (seconds, warning). 0 idles the loop; 10..86400 is used; unset
# is the default silently; anything else is the default and a warning.
sub interval ($raw) {
    return (DEFAULT_INTERVAL, undef) unless defined $raw && length $raw;
    my $v = $raw;
    $v =~ s/\A\s+|\s+\z//g;
    return (0, undef) if $v =~ /\A0+\z/;
    return ($v + 0, undef) if $v =~ /\A[1-9][0-9]*\z/ && $v >= MIN_INTERVAL && $v <= MAX_INTERVAL;
    return (DEFAULT_INTERVAL, "dhcp_guard_interval_seconds='$raw' is not 0 or " . MIN_INTERVAL . '..' . MAX_INTERVAL . '; using ' . DEFAULT_INTERVAL);
}

# allow_list($raw): (\@addresses, warning). Addresses separated by commas and/or
# spaces; a token that is not an IPv4 address is dropped and named in the warning.
sub allow_list ($raw) {
    return ([], undef) unless defined $raw && $raw =~ /\S/;
    my (@ok, @bad);
    for my $t (grep { length } split /[\s,]+/, $raw) {
        if (valid_ip($t)) { push @ok, $t } else { push @bad, $t }
    }
    my %seen;
    @ok = grep { !$seen{$_}++ } @ok;
    return (\@ok, @bad ? "dhcp_guard_allow: not an IPv4 address, ignored: " . join(' ', @bad) : undef);
}

sub valid_ip ($ip) {
    return 0 unless defined $ip && $ip =~ /\A(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\z/;
    return (grep { $_ > 255 } ($1, $2, $3, $4)) ? 0 : 1;
}

#--- packets -------------------------------------------------------------------

sub mac_bytes ($mac) {
    (my $h = $mac) =~ s/[:\-]//g;
    die "not a MAC address: $mac\n" unless $h =~ /\A[0-9a-fA-F]{12}\z/;
    return pack('H12', $h);
}

sub mac_text ($bytes) { return join ':', map { sprintf '%02x', $_ } unpack('C*', $bytes) }

# build_discover(xid => N, mac => 'aa:..'): a BOOTP/DHCP DHCPDISCOVER, 300 bytes,
# BROADCAST flag set (a server answers to the broadcast address, so the probe
# needs no address of its own), chaddr and client id the probe MAC.
sub build_discover (%o) {
    my $xid = $o{xid} // 0;
    my $mac = mac_bytes($o{mac} // PROBE_MAC);
    my $pkt = pack('C4 N n n a4 a4 a4 a4 a16 a64 a128 a4',
        1, 1, 6, 0,           # op BOOTREQUEST, htype ethernet, hlen 6, hops 0
        $xid, 0, 0x8000,      # xid, secs, flags: BROADCAST
        "\0" x 4, "\0" x 4, "\0" x 4, "\0" x 4,    # ciaddr yiaddr siaddr giaddr
        $mac, '', '',         # chaddr, sname, file
        "\x63\x82\x53\x63");  # magic cookie
    my @prl = (1, 3, 6, 15, 28, 66, 67);
    $pkt .= pack('C3', 53, 1, 1);                               # DHCPDISCOVER
    $pkt .= pack('C C C a6', 61, 7, 1, $mac);                   # client identifier
    $pkt .= pack('C C C*', 55, scalar(@prl), @prl);             # parameter request list
    $pkt .= pack('C', 255);
    $pkt .= "\0" x (300 - length $pkt) if length $pkt < 300;
    return $pkt;
}

# parse_dhcp($packet): a hash of the fields and options, or undef when it is not
# a BOOTP/DHCP packet with the magic cookie.
sub parse_dhcp ($pkt) {
    return unless defined $pkt && length $pkt >= 240;
    my ($op, $htype, $hlen, $hops, $xid, $secs, $flags, $ciaddr, $yiaddr, $siaddr, $giaddr, $chaddr, $cookie)
        = unpack('C4 N n n a4 a4 a4 a4 a16 x64 x128 a4', $pkt);
    return unless $cookie eq "\x63\x82\x53\x63";
    my %opt;
    my $i = 240;
    my $len = length $pkt;
    while ($i < $len) {
        my $c = ord substr($pkt, $i, 1);
        $i++;
        next if $c == 0;
        last if $c == 255;
        last if $i >= $len;
        my $l = ord substr($pkt, $i, 1);
        $i++;
        last if $i + $l > $len;
        $opt{$c} //= substr($pkt, $i, $l);
        $i += $l;
    }
    my $hl = $hlen > 16 ? 16 : $hlen;
    return {
        op => $op, htype => $htype, hlen => $hlen, xid => $xid, flags => $flags,
        ciaddr => inet_ntoa($ciaddr), yiaddr => inet_ntoa($yiaddr), siaddr => inet_ntoa($siaddr), giaddr => inet_ntoa($giaddr),
        chaddr => mac_text(substr($chaddr, 0, $hl)),
        msg_type  => defined $opt{53} && length $opt{53} == 1 ? ord $opt{53} : undef,
        server_id => defined $opt{54} && length $opt{54} == 4 ? inet_ntoa($opt{54}) : undef,
        options => \%opt,
    };
}

# offer_server($parsed, $source_ip): the server of an offer: option 54, else the
# address the packet came from.
sub offer_server ($p, $src) { return $p->{server_id} // $src }

# is_probe_offer($parsed, $xid, $mac): a DHCPOFFER (op 2, type 2) to this probe.
sub is_probe_offer ($p, $xid, $mac = PROBE_MAC) {
    return 0 unless ref $p eq 'HASH';
    return $p->{op} == 2 && defined $p->{msg_type} && $p->{msg_type} == 2 && $p->{xid} == $xid
        && lc $p->{chaddr} eq lc $mac ? 1 : 0;
}

# classify($server, $own_ip, \@allow): own, allowed or foreign.
sub classify ($server, $own_ip, $allow = []) {
    return 'own' if defined $own_ip && $server eq $own_ip;
    return 'allowed' if grep { $_ eq $server } @$allow;
    return 'foreign';
}

# summarise(\@offers, $own_ip, \@allow): the verdict of one probe from the offers
# heard ({server, yiaddr, from}): foreign servers (one entry per address, the
# first offer's yiaddr), and the own and allowed servers that answered.
sub summarise ($offers, $own_ip, $allow = []) {
    my (%foreign, @order, %other);
    for my $o (@$offers) {
        my $c = classify($o->{server}, $own_ip, $allow);
        if ($c eq 'foreign') {
            next if $foreign{ $o->{server} };
            $foreign{ $o->{server} } = { server => $o->{server}, yiaddr => $o->{yiaddr}, from => $o->{from} };
            push @order, $o->{server};
        } else {
            $other{ $o->{server} } = $c;
        }
    }
    return { foreign => [ map { $foreign{$_} } @order ], other => \%other };
}

#--- the probe --------------------------------------------------------------------

# probe(iface =>, own_ip =>, allow => [], timeout =>, xid =>, mac =>, dest =>,
# dest_port =>, local_port =>): one DHCPDISCOVER and the offers heard in
# `timeout` seconds. Returns { offers => [{server, yiaddr, from}] } or
# { error => text } when it could not run (no socket, port taken, no route).
# Defaults are the real thing: broadcast to 255.255.255.255:67 from UDP 68 out of
# `iface`; the arguments dest, dest_port and local_port exist for the tests.
sub probe (%o) {
    my $timeout = $o{timeout} // LISTEN_SECS;
    my $xid     = $o{xid} // int(rand(0xFFFFFFFF));
    my $mac     = $o{mac} // PROBE_MAC;
    my $dest    = $o{dest} // '255.255.255.255';
    my $dport   = $o{dest_port} // 67;
    my $lport   = $o{local_port} // 68;
    my $sock;
    socket($sock, AF_INET, SOCK_DGRAM, 0) or return { error => "cannot open a UDP socket: $!" };
    setsockopt($sock, SOL_SOCKET, SO_REUSEADDR, pack('i', 1)) or return { error => "SO_REUSEADDR: $!" };
    setsockopt($sock, SOL_SOCKET, SO_BROADCAST, pack('i', 1)) or return { error => "SO_BROADCAST: $!" };
    if (defined $o{iface} && length $o{iface}) {
        setsockopt($sock, SOL_SOCKET, SO_BINDTODEVICE, pack('Z*', $o{iface}))
            or return { error => "cannot bind to interface $o{iface}: $!" };
    }
    bind($sock, pack_sockaddr_in($lport, INADDR_ANY)) or return { error => "cannot bind UDP $lport: $!" };
    my $to = inet_aton($dest) or return { error => "bad destination $dest" };
    my $pkt = build_discover(xid => $xid, mac => $mac);
    defined send($sock, $pkt, 0, pack_sockaddr_in($dport, $to)) or return { error => "cannot send the DISCOVER" . (defined $o{iface} ? " out of $o{iface}" : '') . ": $!" };
    my @offers;
    my $sel = IO::Select->new($sock);
    my $end = Time::HiRes::time() + $timeout;
    while ((my $left = $end - Time::HiRes::time()) > 0) {
        my @r = $sel->can_read($left);
        last unless @r;
        my $from = recv($sock, my $buf, 1500, 0);
        next unless defined $from && defined $buf && length $buf;
        my ($port, $addr) = unpack_sockaddr_in($from);
        my $src = inet_ntoa($addr);
        my $p = parse_dhcp($buf) or next;
        next unless is_probe_offer($p, $xid, $mac);
        push @offers, { server => offer_server($p, $src), yiaddr => $p->{yiaddr}, from => $src };
    }
    close $sock;
    return { offers => \@offers };
}

# arp_mac($arp_text, $ip, $iface): the MAC /proc/net/arp holds for $ip (on $iface
# when given), or undef.
sub arp_mac ($text, $ip, $iface = undef) {
    for my $line (split /\n/, $text // '') {
        my ($a, $type, $flags, $hw, $mask, $dev) = split ' ', $line;
        next unless defined $dev && $a eq $ip;
        next if defined $iface && length $iface && $dev ne $iface;
        next unless $flags =~ /\A0x[0-9a-f]+\z/i && hex($flags) & 2;
        next unless $hw =~ /\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i && $hw ne '00:00:00:00:00:00';
        return lc $hw;
    }
    return;
}

# find_mac($ip, $iface): the MAC of a server that just answered. An offer is a
# broadcast, so the kernel has no entry for the sender; one datagram to its
# discard port makes the kernel resolve it, then /proc/net/arp is read. Best
# effort: a server behind a relay has no MAC on this link, and undef is returned.
sub find_mac ($ip, $iface = undef, $arp_file = '/proc/net/arp') {
    my $read = sub {
        open(my $fh, '<', $arp_file) or return;
        local $/;
        my $t = <$fh>;
        close $fh;
        return arp_mac($t, $ip, $iface);
    };
    my $m = $read->();
    return $m if defined $m;
    my $s;
    if (socket($s, AF_INET, SOCK_DGRAM, 0)) {
        setsockopt($s, SOL_SOCKET, SO_BINDTODEVICE, pack('Z*', $iface)) if defined $iface && length $iface;
        my $a = inet_aton($ip);
        send($s, "\0", 0, pack_sockaddr_in(9, $a)) if $a;
        close $s;
    }
    for (1 .. 8) {
        Time::HiRes::sleep(0.125);
        $m = $read->();
        return $m if defined $m;
    }
    return;
}

#--- the holder check ------------------------------------------------------------------

# own_addresses(): this host's IPv4 addresses from `ip -o -4 addr show`, or undef when that
# could not be read. own_addresses_from_text($text) is the pure part.
sub own_addresses_from_text ($text) {
    my @a;
    for my $line (split /\n/, $text // '') {
        push @a, $1 if $line =~ /\binet\s+(\d{1,3}(?:\.\d{1,3}){3})(?:\/\d+)?\b/;
    }
    return \@a;
}

sub own_addresses () {
    my $pid = open(my $fh, '-|') // return;
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        exec('ip', '-o', '-4', 'addr', 'show') or POSIX::_exit(127);
    }
    local $/;
    my $t = <$fh>;
    close $fh;
    return if $? != 0;
    return own_addresses_from_text($t);
}

# arp_poke($ip, $iface): one datagram to the discard port, out of $iface, so that the kernel
# resolves $ip. Returns 1, or (undef, reason).
sub arp_poke ($ip, $iface) {
    my $s;
    socket($s, AF_INET, SOCK_DGRAM, 0) or return (undef, "cannot open a UDP socket: $!");
    if (defined $iface && length $iface) {
        setsockopt($s, SOL_SOCKET, SO_BINDTODEVICE, pack('Z*', $iface)) or return (undef, "cannot bind to interface $iface: $!");
    }
    my $a = inet_aton($ip) or return (undef, "bad address $ip");
    defined send($s, "\0", 0, pack_sockaddr_in(9, $a)) or return (undef, "cannot send toward $ip out of " . ($iface // 'any interface') . ": $!");
    close $s;
    return 1;
}

# arp_delete($ip, $iface): remove the kernel's ARP entry for $ip on $iface (SIOCDARP; needs root).
# True when removed or when there was none to remove.
sub arp_delete ($ip, $iface) {
    my $s;
    socket($s, AF_INET, SOCK_DGRAM, 0) or return 0;
    my $a = inet_aton($ip) or return 0;
    my $req = pack_sockaddr_in(0, $a) . ("\0" x 16) . pack('i', 0) . ("\0" x 16) . pack('Z16', $iface // '');
    my $ok = ioctl($s, 0x8953, $req);
    my $gone = $ok || $!{ENXIO};
    close $s;
    return $gone ? 1 : 0;
}

sub _read_arp_file ($file = '/proc/net/arp') {
    open(my $fh, '<', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# find_holder(ip =>, iface =>, tries =>, ...): does another machine answer ARP for $ip on $iface?
# Returns { state => 'free' | 'held' | 'here' | 'error', mac =>, error => }.
#   here   $ip is one of this host's own addresses (nothing is sent).
#   held   a complete ARP entry for $ip appeared that this check caused: mac is set.
#   free   no machine answered in any of the tries (default 2, about a second apart).
#   error  it could not run, or an entry from before the check exists, could not be removed and
#          never changed: nothing proves it still answers, nothing proves it does not.
# An entry that was complete before the first datagram is removed (arp_delete) first, so that
# any entry seen afterwards is one the kernel has just resolved. Injectable for the tests:
# own (arrayref or coderef), arp (coderef: the table text), send (coderef: $ip, $iface),
# del (coderef: $ip, $iface), pause, polls, step (seconds).
sub find_holder (%o) {
    my ($ip, $iface) = ($o{ip}, $o{iface});
    return { state => 'error', error => 'no IPv4 address given' } unless defined $ip && valid_ip($ip);
    return { state => 'error', error => 'no interface given' } unless defined $iface && length $iface;
    my $own = $o{own} // \&own_addresses;
    $own = $own->() if ref $own eq 'CODE';
    return { state => 'error', error => "cannot read this host's own addresses (ip -o -4 addr show)" } unless ref $own eq 'ARRAY';
    return { state => 'here' } if grep { $_ eq $ip } @$own;
    my $tries = $o{tries} // 2;
    my $pause = $o{pause} // 1;
    my $polls = $o{polls} // 8;
    my $step  = $o{step} // 0.125;
    my $arp   = $o{arp}  // sub { _read_arp_file() };
    my $send  = $o{send} // \&arp_poke;
    my $del   = $o{del}  // \&arp_delete;
    my $stale;       # the MAC of an entry from before, that could not be removed
    for my $try (1 .. $tries) {
        my $pre = arp_mac(scalar($arp->()), $ip, $iface);
        if (defined $pre) {
            if ($del->($ip, $iface)) { $stale = undef }
            else { $stale = $pre }
        }
        my ($ok, $why) = $send->($ip, $iface);
        return { state => 'error', error => $why // "cannot send toward $ip out of $iface" } unless $ok;
        for (1 .. $polls) {
            Time::HiRes::sleep($step) if $step > 0;
            my $m = arp_mac(scalar($arp->()), $ip, $iface);
            next unless defined $m;
            # with an entry that could not be removed, only a different MAC counts as an answer
            next if defined $stale && $m eq $stale;
            return { state => 'held', mac => $m };
        }
        Time::HiRes::sleep($pause) if $try < $tries && $pause > 0;
    }
    return { state => 'error', error => "an ARP entry for $ip ($stale) from before the check could not be removed and was not confirmed again" } if defined $stale;
    return { state => 'free' };
}

#--- the state machine -----------------------------------------------------------------

sub new_state () {
    return { version => STATE_VERSION, clean_streak => 0, error_streak => 0, blind => 0,
        foreign => {}, last_probe_at => undef, last_result => undef, last_error => undef };
}

# step(\%state, $obs, now =>): ($new_state, @actions). $obs is
#   { kind => 'clean' }
#   { kind => 'foreign', servers => [ {server, yiaddr, mac, iface} ] }
#   { kind => 'error', error => text }
# Actions: foreign (server, new, info), resolve (server, clean), blind (error,
# streak), unblind. The state is copied, not changed in place.
sub step ($state, $obs, %o) {
    my $now = $o{now} // time;
    my $s = JSON::PP::decode_json(JSON::PP::encode_json($state));    # deep copy
    my @act;
    $s->{last_probe_at} = $now;
    $s->{last_result} = $obs->{kind};
    if ($obs->{kind} eq 'error') {
        $s->{error_streak}++;
        $s->{last_error} = $obs->{error};
        if ($s->{error_streak} >= ERRORS_NEEDED && !$s->{blind}) {
            $s->{blind} = 1;
            push @act, { act => 'blind', error => $obs->{error}, streak => $s->{error_streak} };
        }
        return ($s, @act);
    }
    $s->{error_streak} = 0;
    $s->{last_error} = undef;
    if ($s->{blind}) {
        $s->{blind} = 0;
        push @act, { act => 'unblind' };
    }
    if ($obs->{kind} eq 'foreign') {
        $s->{clean_streak} = 0;
        for my $f (@{ $obs->{servers} }) {
            my $known = $s->{foreign}{ $f->{server} };
            my $rec = $known // { first_seen_at => $now };
            $rec->{last_seen_at} = $now;
            $rec->{mac}    = $f->{mac}    if defined $f->{mac};
            $rec->{iface}  = $f->{iface}  if defined $f->{iface};
            $rec->{yiaddr} = $f->{yiaddr} if defined $f->{yiaddr};
            $s->{foreign}{ $f->{server} } = $rec;
            push @act, { act => 'foreign', server => $f->{server}, new => $known ? 0 : 1, info => { %$rec } };
        }
        return ($s, @act);
    }
    # clean
    $s->{clean_streak}++;
    if (%{ $s->{foreign} } && $s->{clean_streak} >= CLEAN_NEEDED) {
        push @act, { act => 'resolve', server => $_, clean => $s->{clean_streak} } for sort keys %{ $s->{foreign} };
        $s->{foreign} = {};
    }
    return ($s, @act);
}

# status_text($state, %o): the lines `hps-dhcp-guard status` prints.
sub status_text ($s, %o) {
    my $iso = sub ($t) { return defined $t ? POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $t) : '-' };
    my @l;
    push @l, "mode: " . ($o{mode} // '-');
    push @l, "interval: " . (defined $o{interval} ? ($o{interval} ? "$o{interval}s" : '0 (idle)') : '-');
    push @l, "allow: " . (@{ $o{allow} // [] } ? join(',', @{ $o{allow} }) : '-');
    push @l, "interface: " . ($o{iface} // '-') . "  own address: " . ($o{own_ip} // '-');
    my @f = sort keys %{ $s->{foreign} // {} };
    push @l, 'last probe: ' . $iso->($s->{last_probe_at}) . ' result=' . ($s->{last_result} // '-')
        . ($s->{last_error} ? " error=$s->{last_error}" : '');
    push @l, 'clean probes in a row: ' . $s->{clean_streak} . (@f ? ' (the issue resolves at ' . CLEAN_NEEDED . ')' : '');
    push @l, 'probes that could not run in a row: ' . $s->{error_streak} . ' (issue at ' . ERRORS_NEEDED . ')  cannot probe: ' . ($s->{blind} ? 'yes' : 'no');
    push @l, 'foreign servers: ' . (@f ? '' : 'none');
    for my $f (@f) {
        my $r = $s->{foreign}{$f};
        push @l, "  $f" . ($r->{mac} ? " mac=$r->{mac}" : '') . ($r->{yiaddr} ? " offered=$r->{yiaddr}" : '')
            . " first=" . $iso->($r->{first_seen_at}) . " last=" . $iso->($r->{last_seen_at});
    }
    return join("\n", @l) . "\n";
}

#--- settings from the cluster ---------------------------------------------------------

# served_iface(): the interface this boot server serves on when the host that runs it has said so (the layer gives
# HPS_DHCP_IFACE to the container, scripts/run-hps.sh writes it to /run/hps-dhcp-iface), else undef. It stands before
# the cluster key network_dhcp_iface, which names the interface of the host the state was written on: after a cutover
# or a takeover the boot server runs on a host whose interface has another name. HPS_DHCP_IFACE_FILE names the file.
sub served_iface () {
    my $f = $ENV{HPS_DHCP_IFACE_FILE} // '/run/hps-dhcp-iface';
    open(my $fh, '<', $f) or return undef;
    my $v = <$fh> // '';
    close $fh;
    chomp $v;
    return $v =~ /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}\z/ ? $v : undef;
}

# settings_from_cluster([$cluster_config]): { mode, interval, allow, iface, own_ip,
# warnings } from the cluster keys, read afresh at each call.
sub settings_from_cluster ($cc = undef) {
    require HPS::ClusterConfig;
    $cc //= HPS::ClusterConfig->new(logger => sub { });
    my $get = sub ($k) { return eval { $cc->get($k) } };
    my @warn;
    my ($mode, $w1) = mode($get->('dhcp_guard'));
    my ($iv, $w2)   = interval($get->('dhcp_guard_interval_seconds'));
    my ($allow, $w3) = allow_list($get->('dhcp_guard_allow'));
    push @warn, grep { defined } $w1, $w2, $w3;
    return { mode => $mode, interval => $iv, allow => $allow,
        iface => (served_iface() // scalar $get->('network_dhcp_iface')), own_ip => scalar $get->('network_dhcp_ip'), warnings => \@warn };
}

# services_dir([$registry]): <cluster dir>/services of the active cluster.
sub services_dir ($reg = undef) {
    $reg //= HPS::Registry->new;
    return $reg->cluster_dir($reg->active_cluster) . '/services';
}

#--- the class: state file, issues, log ---------------------------------------------------

# new(services_dir =>, registry =>, issues =>, settings => sub, probe => sub,
# find_mac => sub, now => sub, logger => sub ($level, $msg)).
# settings returns { mode, interval, allow, iface, own_ip, warnings } (see
# settings_from_cluster).
sub new ($class, %o) {
    my $self = bless {
        dir      => $o{services_dir},
        registry => $o{registry},
        issues   => $o{issues},
        settings => $o{settings},
        probe    => $o{probe}    // \&probe,
        find_mac => $o{find_mac} // \&find_mac,
        now      => $o{now}      // sub { time },
        logger   => $o{logger}   // \&_default_logger,
        said     => {},
    }, $class;
    return $self;
}

sub _default_logger ($level, $msg) {
    return if $ENV{HPS_DHCP_GUARD_NO_SYSLOG};
    local $SIG{__WARN__} = sub { };
    system('logger', '-t', 'hps', '-p', "local0.$level", '--', $msg);
    return;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }
sub _now ($self) { return $self->{now}->() }
sub _event ($self, $pri, $state, $text, $subject = 'hps-dhcp-guard') {
    HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => $pri, kind => 'service', subject => $subject, state => $state, text => "hps-dhcp-guard: $text");
    return;
}
sub dir ($self)        { return $self->{dir} }
sub state_path ($self) { return $self->{dir} . '/dhcp-guard.json' }

sub _issues ($self) {
    return $self->{issues} //= HPS::Issues->new(registry => $self->{registry}, logger => sub ($l, $m) { $self->_log($l, $m) });
}

sub load_state ($self) {
    my $s = new_state();
    if (open(my $fh, '<:raw', $self->state_path)) {
        local $/;
        my $t = <$fh>;
        close $fh;
        my $d = eval { JSON::PP::decode_json($t) };
        if (ref $d eq 'HASH' && ($d->{version} // 0) == STATE_VERSION) {
            $s->{$_} = $d->{$_} for grep { exists $d->{$_} } keys %$s;
            $s->{foreign} = {} unless ref $s->{foreign} eq 'HASH';
        }
    }
    return $s;
}

sub save_state ($self, $s) {
    my $path = $self->state_path;
    my $tmp  = "$path.$$.tmp";
    open(my $fh, '>:raw', $tmp) or die "cannot write $tmp: $!\n";
    print {$fh} JSON::PP->new->canonical->pretty->encode($s);
    close $fh or die "cannot write $tmp: $!\n";
    rename($tmp, $path) or do { unlink $tmp; die "cannot rename $tmp: $!\n" };
    return;
}

# observe($set): one probe turned into an observation for step().
sub observe ($self, $set) {
    my $r = $self->{probe}->(iface => $set->{iface}, own_ip => $set->{own_ip}, allow => $set->{allow});
    return { kind => 'error', error => _one_line($r->{error}) } if $r->{error};
    my $sum = summarise($r->{offers}, $set->{own_ip}, $set->{allow});
    return { kind => 'clean', other => $sum->{other} } unless @{ $sum->{foreign} };
    my @servers;
    for my $f (@{ $sum->{foreign} }) {
        my $mac = eval { $self->{find_mac}->($f->{server}, $set->{iface}) };
        push @servers, { %$f, iface => $set->{iface}, (defined $mac ? (mac => $mac) : ()) };
    }
    return { kind => 'foreign', servers => \@servers, other => $sum->{other} };
}

sub _err_text ($e) { return _one_line(ref $e && $e->can('message') ? $e->message : "$e") }

sub _one_line ($t) {
    $t //= '';
    $t =~ s/[\x00-\x1f\x7f]+/ /g;
    $t =~ s/\A\s+|\s+\z//g;
    return length $t > 200 ? substr($t, 0, 200) : $t;
}

# tick(): one pass of the loop: read the settings, probe (unless mode off or
# interval 0), step the state machine, carry out its actions, save the state.
# Returns { state, obs, actions, mode, interval }; obs is undef when idle.
sub tick ($self) {
    my $set = $self->{settings}->();
    $self->_warn_once($_) for @{ $set->{warnings} // [] };
    my $s = $self->load_state;
    my $idle = $set->{mode} eq 'off' || !$set->{interval};
    my ($obs, @act);
    if (!$idle) {
        $obs = $self->observe($set);
        ($s, @act) = step($s, $obs, now => $self->_now);
        $self->_perform($set, $_) for @act;
    }
    $self->save_state($s);
    return { state => $s, obs => $obs, actions => \@act, mode => $set->{mode}, interval => $set->{interval} };
}

sub _warn_once ($self, $w) {
    return if $self->{said}{$w}++;
    $self->_event('warning', 'bad-setting', $w);
    return;
}

sub _perform ($self, $set, $a) {
    my $act = $a->{act};
    if ($act eq 'foreign') {
        my $i = $a->{info};
        my $sum = "another DHCP server $a->{server} answered on $set->{iface}"
            . ($i->{yiaddr} ? " (offered $i->{yiaddr})" : '')
            . ($i->{mac} ? " mac $i->{mac}" : '')
            . ": it can answer a node's boot request before this IPS does and take the node; find and remove it";
        eval {
            $self->_issues->open_issue(kind => KIND_FOREIGN, key_fields => ['server'], severity => 'warning',
                fields => { server => $a->{server}, iface => $set->{iface}, ($i->{mac} ? (mac => $i->{mac}) : ()), ($i->{yiaddr} ? (offered => $i->{yiaddr}) : ()) },
                summary => $sum, detail => "hps-dhcp-guard probe heard a DHCPOFFER from $a->{server}", by => 'hps-dhcp-guard');
            1;
        } or $self->_log('err', 'hps-dhcp-guard: cannot open the issue for ' . $a->{server} . ': ' . _err_text($@));
        $self->_event('warning', 'warning', "foreign DHCP server $a->{server} on $set->{iface}" . ($i->{mac} ? " mac $i->{mac}" : ''))
            if $a->{new};
    } elsif ($act eq 'resolve') {
        my $key = HPS::Issues::make_key(KIND_FOREIGN, { server => $a->{server} }, 'server');
        eval {
            $self->_issues->resolve_key($key, "no DHCP offer from $a->{server} in $a->{clean} probes", resolution => {
                by => 'dhcp-guard', action => 'hps-dhcp-guard probe', result => "no offer from $a->{server} in the last $a->{clean} probes on $set->{iface}" });
            1;
        } or $self->_log('err', 'hps-dhcp-guard: cannot resolve the issue for ' . $a->{server});
        $self->_event('notice', 'cleared', "foreign DHCP server $a->{server} gone ($a->{clean} clean probes)");
    } elsif ($act eq 'blind') {
        $self->_event('warning', 'failed', "cannot probe on $set->{iface}: $a->{error} ($a->{streak} in a row)");
        eval {
            $self->_issues->open_issue(kind => KIND_BLIND, key_fields => ['iface'], severity => 'warning',
                fields => { iface => $set->{iface} },
                summary => "the DHCP guard cannot probe on $set->{iface}: $a->{error}",
                detail => "$a->{streak} probes in a row could not run", by => 'hps-dhcp-guard');
            1;
        } or $self->_log('err', 'hps-dhcp-guard: cannot open the blind issue');
    } elsif ($act eq 'unblind') {
        my $key = HPS::Issues::make_key(KIND_BLIND, { iface => $set->{iface} }, 'iface');
        eval {
            $self->_issues->resolve_key($key, 'a probe ran again', resolution => {
                by => 'dhcp-guard', action => 'hps-dhcp-guard probe', result => "a probe ran on $set->{iface}" });
            1;
        };
        $self->_event('notice', 'ok', "probing on $set->{iface} works again");
    }
    return;
}

1;
