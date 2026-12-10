package HPS::Float;
# The beacon of the floating boot server (docs/adr/0013-the-boot-server-floats.md, "Discovery"): the float key, the packet, the
# check of a received packet and the table of the peers heard. Core modules only (Digest::SHA, JSON::PP, Fcntl), so that the float
# daemon of the bootstrap layer can load it with nothing but the perl package. This module decides nothing: it makes and reads
# the key, packs and unpacks a beacon, and keeps the table.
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
