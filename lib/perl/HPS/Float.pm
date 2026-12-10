package HPS::Float;
# The beacon of the floating boot server (docs/adr/0013-the-boot-server-floats.md, "Discovery"): the float key, the packet, the
# check of a received packet and the table of the peers heard. Core modules only (Digest::SHA, JSON::PP, Fcntl), so that the float
# daemon of the bootstrap layer can load it with nothing but the perl package. It makes and reads the key, packs and unpacks a
# beacon, keeps the table and holds the one function that decides what this host does (decide, below: no network, no systemd).
#
# The float key: <config base>/float.key, 64 hex digits (32 random bytes), mode 0600, made once by the boot server at its start when
# it is missing (make_key). It is inside the replicated state set (hps-config/), so every instance holds it, and making it moves
# the generation once.
#
# The beacon: a text datagram of at most MAX_BYTES, "HPSFLOAT1" then one name=value line per field, the last line mac=<hex>, the
# HMAC-SHA256 of everything before it under the key. Fields: cluster, host, role (active, warm, starting, held), generation, rank,
# ready (yes, no), boot_id, seq. A packet with a wrong or missing MAC, the name of another cluster, or a sequence that does not
# advance for its (host, boot id) is dropped and counted (unpack_beacon names the reason; peers_drop counts it).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use File::Path ();
use JSON::PP ();
use HPS::Generation ();

use constant PORT      => 7447;
use constant MAGIC     => 'HPSFLOAT1';
use constant MAX_BYTES => 512;
use constant DEFAULT_BEACON_SECONDS => 2;

our @ROLES  = qw(active warm starting held);
our @FIELDS = qw(cluster host role generation rank ready boot_id seq);
our @REASONS = qw(malformed mac cluster sequence);

my %SHAPE = (
    cluster    => qr/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/,
    host       => qr/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/,
    role       => qr/\A(?:active|warm|starting|held)\z/,
    generation => qr/\A[0-9]{1,15}\z/,
    rank       => qr/\A[0-9]{1,6}\z/,
    ready      => qr/\A(?:yes|no)\z/,
    boot_id    => qr/\A[A-Za-z0-9-]{1,64}\z/,
    seq        => qr/\A[0-9]{1,15}\z/,
);

#--- the key ----------------------------------------------------------------------------

sub key_path ($cfg) { return "$cfg/float.key" }

# read_key($file): the 64 hex digits, or undef when the file is missing or holds anything else. The key is never printed or logged.
sub read_key ($file) {
    open(my $fh, '<:raw', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return unless defined $t && $t =~ /\A([0-9a-f]{64})\n?\z/;
    return $1;
}

# make_key($cfg, urandom => PATH): 1 when the key was made now, 0 when one is there already (left as it is). Mode 0600, written
# beside the name and renamed, and the generation of the state moves once.
sub make_key ($cfg, %o) {
    my $file = key_path($cfg);
    return 0 if -e $file || -l $file;
    die "no config directory $cfg\n" unless -d $cfg;
    my $src = $o{urandom} // '/dev/urandom';
    open(my $r, '<:raw', $src) or die "cannot read $src: $!\n";
    my $n = read($r, my $raw, 32);
    close $r;
    die "cannot read 32 random bytes from $src\n" unless defined $n && $n == 32;
    my $tmp = "$cfg/.float.key.$$.tmp";
    unlink $tmp;
    sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600) or die "cannot create $tmp: $!\n";
    my $ok = eval {
        print {$fh} unpack('H*', $raw), "\n" or die "cannot write the float key\n";
        close $fh or die "cannot write the float key\n";
        chmod(0600, $tmp) or die "cannot chmod $tmp: $!\n";
        rename($tmp, $file) or die "cannot put the float key in place: $!\n";
        1;
    };
    my $e = $@;
    unlink $tmp unless $ok;
    die $e unless $ok;
    HPS::Generation::bump($cfg, ($o{logger} ? (logger => $o{logger}) : ()));
    return 1;
}

#--- the packet -------------------------------------------------------------------------

sub _mac ($key, $body) { return Digest::SHA::hmac_sha256_hex($body, pack('H*', $key)) }

sub _body (%f) { return MAGIC . "\n" . join('', map { "$_=$f{$_}\n" } @FIELDS) }

# pack_beacon(key => HEX, cluster =>, host =>, role =>, generation =>, rank =>, ready =>, boot_id =>, seq =>): the datagram.
sub pack_beacon (%f) {
    my $key = $f{key};
    die "pack_beacon: no key\n" unless defined $key && $key =~ /\A[0-9a-f]{64}\z/;
    for my $k (@FIELDS) {
        die "pack_beacon: $k is missing or malformed\n" unless defined $f{$k} && $f{$k} =~ $SHAPE{$k};
    }
    my $body = _body(%f);
    my $data = $body . 'mac=' . _mac($key, $body) . "\n";
    die "pack_beacon: the packet is over " . MAX_BYTES . " bytes\n" if length($data) > MAX_BYTES;
    return $data;
}

# _parse($data): (\%fields, $body, $mac) of a well formed packet, else the empty list
sub _parse ($data) {
    return if !defined $data || length($data) > MAX_BYTES || index($data, MAGIC . "\n") != 0;
    my @lines = split /\n/, $data, -1;
    return unless @lines >= 2 && $lines[-1] eq '';
    pop @lines;
    shift @lines;
    my $macline = pop @lines;
    return unless defined $macline && $macline =~ /\Amac=([0-9a-f]{64})\z/;
    my $mac = $1;
    return unless @lines == @FIELDS;
    my %f;
    for my $i (0 .. $#FIELDS) {
        # the lines come in the order of @FIELDS: the MAC covers exactly the bytes that were sent
        return unless $lines[$i] =~ /\A\Q$FIELDS[$i]\E=(.*)\z/;
        my $v = $1;
        return unless $v =~ $SHAPE{ $FIELDS[$i] };
        $f{ $FIELDS[$i] } = $v;
    }
    return (\%f, _body(%f), $mac);
}

# unpack_beacon($data, key => HEX, cluster => NAME, seen => \%seen): ($beacon) on a good packet, else (undef, $reason) with the
# reason one of malformed, mac, cluster, sequence. %seen keeps the last sequence of each "host/boot id" and is moved only by a
# packet that passed every check.
sub unpack_beacon ($data, %o) {
    my ($f, $body, $mac) = _parse($data);
    return (undef, 'malformed') unless $f;
    my $key = $o{key};
    return (undef, 'mac') unless defined $key && $key =~ /\A[0-9a-f]{64}\z/;
    my $want = _mac($key, $body);
    return (undef, 'mac') unless _same($want, $mac);
    return (undef, 'cluster') unless defined $o{cluster} && $f->{cluster} eq $o{cluster};
    my $seen = $o{seen} // {};
    my $id = "$f->{host}/$f->{boot_id}";
    return (undef, 'sequence') if defined $seen->{$id} && $f->{seq} <= $seen->{$id};
    $seen->{$id} = $f->{seq};
    return ($f);
}

# a comparison that takes the same time wherever the strings differ
sub _same ($a, $b) {
    return 0 unless defined $a && defined $b && length $a == length $b;
    my $d = 0;
    $d |= ord(substr($a, $_, 1)) ^ ord(substr($b, $_, 1)) for 0 .. length($a) - 1;
    return $d == 0 ? 1 : 0;
}

#--- the peers table ---------------------------------------------------------------------

sub new_table () { return { peers => {}, dropped => { map { $_ => 0 } @REASONS }, heard => 0 } }

# peers_note($table, $beacon, $now): the peer is recorded with the time it was last heard.
sub peers_note ($t, $b, $now) {
    my %p = %$b;
    $p{heard} = $now;
    $t->{peers}{"$b->{host}/$b->{boot_id}"} = \%p;
    $t->{heard}++;
    return;
}

sub peers_drop ($t, $reason) {
    $t->{dropped}{$reason}++;
    return;
}

# peers_forget($table, $now, $keep): peers not heard for more than $keep seconds are removed from the table
sub peers_forget ($t, $now, $keep) {
    for my $id (keys %{ $t->{peers} }) {
        delete $t->{peers}{$id} if $now - $t->{peers}{$id}{heard} > $keep;
    }
    return;
}

# peers_write($table, $file, %meta): the table as JSON, beside the name and renamed (never half written). It holds no key. %meta:
# the daemon's own role, generation, ready, host, cluster, boot_id, key (yes or no), interval and the time.
sub peers_write ($t, $file, %meta) {
    (my $dir = $file) =~ s{/[^/]*\z}{};
    File::Path::make_path($dir) if length $dir && !-d $dir;
    my %peers = map { $_ => $t->{peers}{$_} } keys %{ $t->{peers} };
    my $doc = { %meta, dropped => $t->{dropped}, heard => $t->{heard}, peers => [ map { $peers{$_} } sort keys %peers ] };
    my $tmp = "$file.$$.tmp";
    open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
    my $ok = eval {
        print {$fh} JSON::PP->new->canonical->pretty->encode($doc) or die "cannot write $tmp\n";
        close $fh or die "cannot write $tmp\n";
        chmod(0644, $tmp);
        rename($tmp, $file) or die "cannot put $file in place: $!\n";
        1;
    };
    my $e = $@;
    unlink $tmp unless $ok;
    die $e unless $ok;
    return;
}

# peers_read($file, $now): the table as written, each peer with its age in seconds, or undef when there is no table. The table's
# own age is "table_age".
sub peers_read ($file, $now = time) {
    open(my $fh, '<:raw', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    my $d = eval { JSON::PP->new->decode($t) };
    return unless ref $d eq 'HASH';
    $d->{peers} = [] unless ref $d->{peers} eq 'ARRAY';
    for my $p (@{ $d->{peers} }) {
        $p->{age} = $now - ($p->{heard} // $now);
        $p->{age} = 0 if $p->{age} < 0;
    }
    $d->{table_age} = defined $d->{updated} ? $now - $d->{updated} : undef;
    return $d;
}

#--- what this host reports --------------------------------------------------------------

# local_state($state, unit_active => 0|1, cache => \%cache): { role, generation, ready, key, cluster, key_file }. The state is the
# state volume's mount point. The role is only reported in this part of the build (nothing here starts or stops anything):
#   active  <state>/live.holder exists and hps-ips.service is active; the generation and the key are those of <state>/srv
#   warm    <state>/replica/current verifies against its MANIFEST and holds the float key; its generation and its key
#   held    otherwise (generation 0 unless one of the two trees has one)
# The replica is verified (HPS::State::Receive::check_tree) once per generation and content it holds, and again when they change.
sub local_state ($state, %o) {
    my $cache = $o{cache} // {};
    my %r = (role => 'held', generation => 0, ready => 'no', key => undef, cluster => undef, tree => undef);
    my $srv = "$state/srv";
    my $cur = "$state/replica/current";
    if (-e "$state/live.holder" && $o{unit_active}) {
        $r{role} = 'active';
        $r{tree} = $srv;
        $r{ready} = 'yes';
    }
    elsif (-d $cur && _replica_ok($cur, $cache) && defined read_key("$cur/hps-config/float.key")) {
        $r{role} = 'warm';
        $r{tree} = $cur;
        $r{ready} = 'yes';
    }
    else {
        $r{tree} = -d $cur ? $cur : -d $srv ? $srv : undef;
    }
    if (defined $r{tree}) {
        $r{generation} = eval { HPS::Generation::current("$r{tree}/hps-config") } // 0;
        $r{key} = read_key("$r{tree}/hps-config/float.key");
        $r{cluster} = tree_cluster($r{tree});
    }
    $r{ready} = 'no' unless defined $r{key};
    # what each tree could start from (the decision, below): the replica that verified, and an srv that holds a key and a cluster name
    $r{replica_ok} = $r{role} eq 'warm' ? 1 : 0;
    $r{replica_generation} = $r{replica_ok} ? $r{generation} : 0;
    $r{srv_ok} = (defined read_key("$srv/hps-config/float.key") && defined tree_cluster($srv)) ? 1 : 0;
    $r{srv_generation} = $r{srv_ok} ? (eval { HPS::Generation::current("$srv/hps-config") } // 0) : 0;
    return \%r;
}

sub _replica_ok ($cur, $cache) {
    my @st = stat("$cur/MANIFEST") or return 0;
    my $id = join(':', $st[9], $st[7], $st[1]);
    return $cache->{ok} if defined $cache->{id} && $cache->{id} eq $id && defined $cache->{ok};
    require HPS::State::Receive;
    my $ok = eval { HPS::State::Receive::check_tree($cur); 1 } ? 1 : 0;
    @$cache{qw(id ok)} = ($id, $ok);
    return $ok;
}

# tree_cluster($tree): the name in <tree>/hps-config/system.db/ACTIVE_CLUSTER.json, or undef
sub tree_cluster ($tree) {
    my $v = _json_value("$tree/hps-config/system.db/ACTIVE_CLUSTER.json");
    return defined $v && !ref $v && $v =~ $SHAPE{cluster} ? $v : undef;
}

# beacon_seconds($tree, $cluster): ips_float_beacon_seconds of the cluster, 1..60, default 2
sub beacon_seconds ($tree, $cluster) {
    return DEFAULT_BEACON_SECONDS unless defined $tree && defined $cluster;
    my $v = _json_value("$tree/hps-config/clusters/$cluster/cluster.db/ips_float_beacon_seconds.json");
    return DEFAULT_BEACON_SECONDS unless defined $v && !ref $v && $v =~ /\A[0-9]{1,2}\z/ && $v >= 1 && $v <= 60;
    return $v + 0;
}

#--- the grant of a planned move ---------------------------------------------------------
#
# `hps-bootstrap ips-float HOST --move --apply` (docs/adr/0013-the-boot-server-floats.md, "The person's verbs") freezes the state, pushes it,
# and gives HOST a grant: the four fields host, from, generation and nonce, signed (HMAC-SHA256) under the float key. The layer script
# bootstrap-ips-move stores it on HOST as <state>/float.grant with until=<now + GRANT_SECONDS> by HOST's clock. The float daemon of HOST takes
# the grant when the MAC is right for its own host name, it has not expired, no active beacon is heard and the replica it holds has the generation
# the grant names; it then takes over at once (no takeover wait, no probe, no election). The old active host writes the mark float.moving
# before its unit is stopped, so that its own daemon does not start the unit again.

use constant GRANT_SECONDS => 120;
use constant MOVE_MARK_SECONDS => 600;     # a float.moving mark that no other instance has answered in this time is removed
use constant THAW_SECONDS => 900;          # the time after a move in which the daemon of the new active instance tries to thaw

sub grant_body (%f) { return "HPSFLOAT-GRANT1\nhost=$f{host}\nfrom=$f{from}\ngeneration=$f{generation}\nnonce=$f{nonce}\n" }

# grant_make($key, host =>, from =>, generation =>, nonce => HEX (default: 16 random bytes)): the signed grant { host, from, generation, nonce, mac }
sub grant_make ($key, %f) {
    die "grant_make: no key\n" unless defined $key && $key =~ /\A[0-9a-f]{64}\z/;
    $f{nonce} //= do { open(my $r, '<:raw', '/dev/urandom') or die "cannot read /dev/urandom\n"; read($r, my $b, 16); close $r; unpack('H*', $b) };
    for my $k (qw(host from)) { die "grant_make: $k is malformed\n" unless defined $f{$k} && $f{$k} =~ $SHAPE{host} }
    die "grant_make: generation is malformed\n" unless defined $f{generation} && $f{generation} =~ $SHAPE{generation};
    die "grant_make: nonce is malformed\n" unless $f{nonce} =~ /\A[0-9a-f]{8,64}\z/;
    return { host => $f{host}, from => $f{from}, generation => $f{generation}, nonce => $f{nonce}, mac => _mac($key, grant_body(%f)) };
}

sub _kv_file ($file) {
    my %c;
    open(my $fh, '<', $file) or return;
    while (my $l = <$fh>) {
        chomp $l;
        $c{$1} = $2 if $l =~ /\A([a-z_]+)=([^\s]*)\z/;
    }
    close $fh;
    return \%c;
}

# kv_read($file): the lower case key=value lines of a mark file (float.grant, float.moving, float.thaw) as a hash, or undef when it cannot be read
sub kv_read ($file) { return _kv_file($file) }

# grant_read($state): the grant file as stored (host, from, generation, nonce, mac, until), or undef
sub grant_read ($state) { return _kv_file("$state/float.grant") }

# grant_check($g, key =>, host =>, now =>): (1) when the grant is for $host, signed under $key and not expired; else (0, the reason)
sub grant_check ($g, %o) {
    return (0, 'no grant') unless ref $g eq 'HASH';
    for my $k (qw(host from generation nonce mac until)) { return (0, "the grant has no $k") unless defined $g->{$k} && length $g->{$k} }
    return (0, 'the grant is malformed') unless $g->{host} =~ $SHAPE{host} && $g->{from} =~ $SHAPE{host} && $g->{generation} =~ $SHAPE{generation}
        && $g->{nonce} =~ /\A[0-9a-f]{8,64}\z/ && $g->{mac} =~ /\A[0-9a-f]{64}\z/ && $g->{until} =~ /\A[0-9]{1,12}\z/;
    return (0, "the grant is for $g->{host}") unless defined $o{host} && $g->{host} eq $o{host};
    return (0, 'no key to check the grant') unless defined $o{key} && $o{key} =~ /\A[0-9a-f]{64}\z/;
    return (0, 'the grant has a wrong MAC') unless _same(_mac($o{key}, grant_body(%$g)), $g->{mac});
    return (0, 'the grant has expired') unless ($o{now} // time) < $g->{until};
    return (1);
}

# moving_since($state): the epoch in <state>/float.moving (the mark of the old active instance during a move), or undef when there is none
sub moving_since ($state) {
    return unless -e "$state/float.moving";
    my $m = _kv_file("$state/float.moving");
    return ($m && defined $m->{since} && $m->{since} =~ /\A[0-9]{1,12}\z/) ? $m->{since} + 0 : 0;
}

#--- the settings of the decision --------------------------------------------------------

use constant DEFAULT_TAKEOVER_SECONDS => 20;
use constant DEFAULT_LONE_WAIT_SECONDS => 120;
use constant DEFAULT_KEEP_ARCHIVES => 3;
use constant ELECTION_WAIT => 10;      # seconds a loser waits for the winner's "starting" beacon before it elects again without that host
use constant ROUTER_RETRY  => 15;      # seconds between two tries of the router check of a lone host that found no answer
use constant PROBE_TTL     => 5;       # seconds a DHCP probe result stands
use constant FAIL_BACKOFF  => 15;      # seconds before a takeover or a start that failed is decided again

sub _cluster_int ($tree, $cluster, $key, $min, $max, $def) {
    return $def unless defined $tree && defined $cluster;
    my $v = _json_value("$tree/hps-config/clusters/$cluster/cluster.db/$key.json");
    return $def unless defined $v && !ref $v && $v =~ /\A[0-9]{1,5}\z/ && $v >= $min && $v <= $max;
    return $v + 0;
}

# takeover_seconds($tree, $cluster): ips_float_takeover_seconds, 6..600, default 20
sub takeover_seconds ($tree, $cluster) { return _cluster_int($tree, $cluster, 'ips_float_takeover_seconds', 6, 600, DEFAULT_TAKEOVER_SECONDS) }

# lone_wait_seconds($tree, $cluster): ips_lone_wait_seconds, 10..3600, default 120
sub lone_wait_seconds ($tree, $cluster) { return _cluster_int($tree, $cluster, 'ips_lone_wait_seconds', 10, 3600, DEFAULT_LONE_WAIT_SECONDS) }

# meeting_rule($tree, $cluster): ips_meeting_rule, "auto" (the default) or "person": what the loser of a meeting of two active instances
# does after it has archived its srv/ (auto: becomes warm and takes the winner's push; person: the same, and stays held until released)
sub meeting_rule ($tree, $cluster) {
    return 'auto' unless defined $tree && defined $cluster;
    my $v = _json_value("$tree/hps-config/clusters/$cluster/cluster.db/ips_meeting_rule.json");
    return defined $v && !ref $v && $v eq 'person' ? 'person' : 'auto';
}

# keep_archives($tree, $cluster): ips_state_keep_archives, 1..20, default 3: how many archives of a srv/ this host keeps
sub keep_archives ($tree, $cluster) { return _cluster_int($tree, $cluster, 'ips_state_keep_archives', 1, 20, DEFAULT_KEEP_ARCHIVES) }

# upstream_router($tree, $cluster): network_upstream_router (an IPv4 address) or undef when it is not set or is not an address
sub upstream_router ($tree, $cluster) {
    return unless defined $tree && defined $cluster;
    my $v = _json_value("$tree/hps-config/clusters/$cluster/cluster.db/network_upstream_router.json");
    return unless defined $v && !ref $v && $v =~ /\A(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\z/;
    return $v;
}

# other_layer_hosts($tree, $cluster, $host): how many paired hosts of TYPE BSL, other than $host, the registry of $tree names (a host
# record with TYPE.json holding BSL in its comma list and ctrl_exec_paired_at.json present; the same test as HPS::State::targets)
sub other_layer_hosts ($tree, $cluster, $host) {
    return 0 unless defined $tree && defined $cluster;
    my $dir = "$tree/hps-config/clusters/$cluster/hosts";
    opendir(my $dh, $dir) or return 0;
    my $me = lc(($host // '') =~ s/\..*\z//r);
    my $n = 0;
    for my $e (sort readdir $dh) {
        next unless $e =~ /\A[^.].*\.db\z/;
        my $type = _json_value("$dir/$e/TYPE.json");
        next unless defined $type && !ref $type;
        (my $t = $type) =~ s/\s+//g;
        next unless grep { $_ eq 'BSL' } split /,/, $t;
        next unless -e "$dir/$e/ctrl_exec_paired_at.json";
        my $name = _json_value("$dir/$e/HOSTNAME.json");
        $name = $e =~ s/\.db\z//r unless defined $name && !ref $name && length $name;
        next if lc($name =~ s/\..*\z//r) eq $me;
        $n++;
    }
    closedir $dh;
    return $n;
}

# settings($tree, $cluster, $host, switch =>, held =>): the settings the decision takes, from the state the daemon holds
sub settings ($tree, $cluster, $host, %o) {
    my $router = upstream_router($tree, $cluster);
    return {
        switch => (($o{switch} // 'off') eq 'on' ? 'on' : 'off'),
        held => ($o{held} ? 1 : 0),
        moving => ($o{moving} ? 1 : 0),
        beacon => beacon_seconds($tree, $cluster),
        takeover_seconds => takeover_seconds($tree, $cluster),
        lone_wait_seconds => lone_wait_seconds($tree, $cluster),
        election_wait => ELECTION_WAIT,
        meeting_rule => meeting_rule($tree, $cluster),
        keep_archives => keep_archives($tree, $cluster),
        router => $router,
        others => other_layer_hosts($tree, $cluster, $host),
    };
}

#--- the decision ------------------------------------------------------------------------
#
# decide(own => \%own, peers => \@peers, probe => 0|1|undef, router => 0|1|undef, now => $epoch, settings => \%settings, mem => \%mem)
#
# Every rule of the float daemon is here, so that a test drives it with no network and no systemd (docs/adr/0013-the-boot-server-floats.md,
# "Takeover: self heal", "The lone-host rule", "Two active instances meet"; docs/BOOTSTRAP.md, "The floating boot server"). It returns
# { action, reason, ... } with one action of @ACTIONS and a reason that is a fixed text (the daemon logs a change of it):
#   stay-active       this instance serves and goes on serving
#   stay-warm         this instance does not start its container: an active or starting instance is heard, or the switch is off
#   wait              nothing to do yet (the reason says what is waited for, "probe-needed" and "router-check-needed" ask the daemon for a result)
#   takeover          this instance won the election: it beacons "starting", seeds from the replica, starts the unit
#   start-alone       the lone-host rule or a cluster of one layer host: it starts the unit (seed => 1 when the replica is to be copied to srv/)
#   refuse-no-router  a lone host found no answer from the upstream router: it starts nothing and is asked again
#   demote            this instance served and met an active instance that beats it: it stops its unit
#   held              the hold mark, or no key, or no state to start from: nothing is started
#
# own:      host, rank, role (active|warm|held, as local_state reports it), generation, ready (yes|no), has_key, replica_ok, srv_ok,
#           replica_generation, srv_generation
# peers:    the table's peers, each with host, role, generation, rank, ready and heard (the epoch it was heard)
# probe:    the DHCP probe of the bridge: 1 it was answered, 0 it was not (or could not run), undef it was not made (the result is asked for)
# router:   the ARP check of network_upstream_router: 1 answered, 0 no answer, undef not made
# settings: switch (on|off), held (0|1), moving (0|1: the mark float.moving, set while the instance is moved away from), beacon, takeover_seconds,
#           lone_wait_seconds, election_wait, router (address or undef), others (the number of other paired layer hosts the state names)
# grant:    a grant that grant_check accepted (from, generation): a planned move to this instance (the action takeover, with move => 1)
# mem:      the decision's own memory, kept by the caller between calls and changed here: start, last_signal, heard_any, excluded,
#           elect, last_active. A new one is new_mem($now).
sub new_mem ($now) { return { start => $now, last_signal => $now, heard_any => 0, excluded => {}, elect => undef, last_active => undef } }

our @ACTIONS = qw(stay-warm stay-active wait takeover start-alone refuse-no-router demote held);

sub _r ($action, $reason, %x) { return { action => $action, reason => $reason, %x } }

# beats($a, $b): 1 when instance $a precedes $b: the higher generation, then the lower rank, then the lower host name
sub beats ($a, $b) {
    return $a->{generation} > $b->{generation} ? 1 : 0 if $a->{generation} != $b->{generation};
    return $a->{rank} < $b->{rank} ? 1 : 0 if $a->{rank} != $b->{rank};
    return $a->{host} lt $b->{host} ? 1 : 0;
}

sub _latest_per_host ($own_host, $peers) {
    my %p;
    for my $x (@{ $peers // [] }) {
        next if $x->{host} eq $own_host;
        $p{ $x->{host} } = $x if !$p{ $x->{host} } || $x->{heard} > $p{ $x->{host} }{heard};
    }
    return map { $p{$_} } sort keys %p;
}

sub _seed_wanted ($own) {
    return 0 unless $own->{replica_ok};
    return 1 unless $own->{srv_ok};
    return ($own->{replica_generation} // 0) > ($own->{srv_generation} // 0) ? 1 : 0;
}

# The probe result of the daemon: 0 no answer, 1 a DHCP server answered, or a text "ip=A.B.C.D mac=M" when another machine answers for the
# boot server address (hps-dhcp-guard holder). Either true value holds the takeover back in the same way; the reason names which.
sub _probe_reason ($p) {
    return 'dhcp-answers' if $p eq '1';
    return "address-answers $p";
}

sub decide (%a) {
    my ($own, $now, $s, $m) = @a{qw(own now settings mem)};
    my $tk   = $s->{takeover_seconds}  // DEFAULT_TAKEOVER_SECONDS;
    my $lone = $s->{lone_wait_seconds} // DEFAULT_LONE_WAIT_SECONDS;
    my $ew   = $s->{election_wait}     // ELECTION_WAIT;
    my $win  = 3 * ($s->{beacon} // DEFAULT_BEACON_SECONDS) + 1;
    $m->{start} //= $now;
    $m->{last_signal} //= $m->{start};
    $m->{excluded} //= {};
    my @peers = _latest_per_host($own->{host}, $a{peers});
    $m->{heard_any} = 1 if @peers;
    for my $p (@peers) {
        next unless $p->{role} eq 'active' || $p->{role} eq 'starting';
        $m->{last_signal} = $p->{heard} if $p->{heard} > $m->{last_signal};
        $m->{last_active} = { host => $p->{host}, generation => $p->{generation}, at => $p->{heard} } if $p->{role} eq 'active';
    }

    # an instance that serves: the meeting of two active ones is the only thing that can move it
    if ($own->{role} eq 'active') {
        return _r('stay-active', 'switch-off') unless $s->{switch} eq 'on';
        my @act = grep { $_->{role} eq 'active' && $now - $_->{heard} <= $win } @peers;
        for my $p (sort { $a->{host} cmp $b->{host} } @act) {
            return _r('demote', "met-active host=$p->{host} generation=$p->{generation}", with => $p->{host}, with_generation => $p->{generation}) if beats($p, $own);
        }
        return _r('stay-active', 'met-active-wins') if @act;
        return _r('stay-active', $s->{held} ? 'held-running' : 'serving');
    }

    return _r('stay-warm', 'switch-off') unless $s->{switch} eq 'on';
    # this instance was active and its unit was stopped for a planned move (the mark float.moving): it starts nothing until another instance serves
    return _r('held', 'moving') if $s->{moving};
    return _r('held', 'hold-mark') if $s->{held};
    return _r('held', 'no-key') unless $own->{has_key};
    return _r('held', 'no-state') unless $own->{replica_ok} || $own->{srv_ok};
    return _r('wait', 'retry-backoff') if defined $m->{retry_at} && $now < $m->{retry_at};

    # a valid grant (a planned move, HPS::Float::grant_check, made by the daemon): this instance takes over at once, with no takeover wait, no
    # probe and no election, when no active or starting beacon is heard, it is ready, and its replica is the generation the grant names
    if (my $g = $a{grant}) {
        my @act = grep { ($_->{role} eq 'active' || $_->{role} eq 'starting') && $now - $_->{heard} <= $win } @peers;
        return _r('wait', 'grant-no-replica') unless $own->{replica_ok};
        return _r('wait', "grant-generation-mismatch replica=$own->{replica_generation} grant=$g->{generation}") if ($own->{replica_generation} // 0) != $g->{generation};
        return _r('wait', "grant-waiting-for-active host=$act[0]{host}") if @act;
        return _r('takeover', "grant from=$g->{from} generation=$g->{generation}", seed => 1, move => 1,
            election => { winner => $own->{host}, candidates => [ $own->{host} ], at => $now },
            from => $g->{from}, from_generation => $g->{generation}, gone_since => $m->{last_signal});
    }

    # an active or starting instance is heard: this one does not start its container
    my @sig = sort { $b->{heard} <=> $a->{heard} || $a->{host} cmp $b->{host} }
        grep { ($_->{role} eq 'active' || $_->{role} eq 'starting') && $now - $_->{heard} < $tk } @peers;
    if (@sig) {
        $m->{excluded} = {};
        $m->{elect} = undef;
        return _r('stay-warm', "$sig[0]{role}-heard host=$sig[0]{host} generation=$sig[0]{generation}");
    }

    # a host that has heard no other instance at all since its start
    if (!$m->{heard_any}) {
        return _r('start-alone', 'single-layer-host', seed => _seed_wanted($own)) if ($s->{others} // 0) == 0;
        return _r('wait', 'lone-wait') if $now - $m->{start} < $lone;
        return _r('wait', 'probe-needed') unless defined $a{probe};
        if ($a{probe}) {
            $m->{last_signal} = $now;
            return _r('wait', _probe_reason($a{probe}));
        }
        return _r('start-alone', 'no-router-set', seed => _seed_wanted($own), issue => 'ips-lone-no-router') unless defined $s->{router};
        return _r('wait', 'router-check-needed') unless defined $a{router};
        return _r('start-alone', 'router-answers', seed => _seed_wanted($own)) if $a{router};
        return _r('refuse-no-router', "no-answer-from-router $s->{router}");
    }

    # the active one is gone when neither signal came for the bound
    return _r('wait', 'settling') if $now - $m->{last_signal} < $tk;
    return _r('wait', 'probe-needed') unless defined $a{probe};
    if ($a{probe}) {
        $m->{last_signal} = $now;
        $m->{excluded} = {};
        $m->{elect} = undef;
        return _r('wait', _probe_reason($a{probe}));
    }
    for my $h (keys %{ $m->{excluded} }) { delete $m->{excluded}{$h} if $now - $m->{excluded}{$h} > $tk }

    # the election
    for (1 .. 64) {
        # the ready warm instances heard in the bound, this one included; an instance that is warm and not ready is a candidate only
        # when no ready one exists
        my @heard = grep { $_->{role} eq 'warm' && $now - $_->{heard} <= $tk && !$m->{excluded}{ $_->{host} } } @peers;
        my $me = { host => $own->{host}, generation => $own->{generation}, rank => $own->{rank}, self => 1 };
        my @cands = grep { $_->{ready} eq 'yes' } @heard;
        push @cands, $me if $own->{role} eq 'warm' && $own->{ready} eq 'yes';
        if (!@cands) {
            @cands = @heard;
            push @cands, $me if $own->{role} eq 'warm';
        }
        return _r('wait', 'no-candidate') unless @cands;
        my ($w) = sort { beats($a, $b) ? -1 : beats($b, $a) ? 1 : 0 } @cands;
        my %el = (winner => $w->{host}, candidates => [ map { $_->{host} } sort { beats($a, $b) ? -1 : 1 } @cands ], at => $now);
        if ($w->{self}) {
            $m->{elect} = undef;
            return _r('takeover', "elected generation=$w->{generation} rank=$w->{rank} candidates=" . join(',', @{ $el{candidates} }),
                seed => 1, election => \%el, from => ($m->{last_active} ? $m->{last_active}{host} : undef),
                from_generation => ($m->{last_active} ? $m->{last_active}{generation} : undef), gone_since => $m->{last_signal});
        }
        $m->{elect} = { host => $w->{host}, since => $now } unless $m->{elect} && $m->{elect}{host} eq $w->{host};
        return _r('wait', "election-lost winner=$w->{host}", election => \%el) if $now - $m->{elect}{since} < $ew;
        # the winner's "starting" beacon did not follow: elect again without it
        $m->{excluded}{ $w->{host} } = $now;
        $m->{elect} = undef;
    }
    return _r('wait', 'no-candidate');
}

sub _json_value ($file) {
    open(my $fh, '<:raw', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return unless defined $t;
    my $v = eval { JSON::PP->new->allow_nonref->decode($t) };
    return $v;
}

1;
