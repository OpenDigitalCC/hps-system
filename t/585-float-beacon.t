#!/usr/bin/env perl
# The beacon of the floating boot server (docs/adr/0013-the-boot-server-floats.md, piece 2): HPS::Float, the float key, the packet, what
# is dropped and why, the peers table, and the role a host reports. No network is used here; t/586-float-daemon.t runs the daemon.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Generation;

my $tmp = tempdir(CLEANUP => 1);
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }

# --- the key ---------------------------------------------------------------------------------------------
my $cfg = "$tmp/cfg";
make_path($cfg);
spit("$cfg/GENERATION", "5\n");
is(HPS::Float::read_key("$cfg/float.key"), undef, 'no key: read_key says undef');
is(HPS::Float::make_key($cfg), 1, 'make_key makes the key when it is missing');
my $key = HPS::Float::read_key("$cfg/float.key");
like($key, qr/\A[0-9a-f]{64}\z/, '... 32 random bytes in hex');
is(sprintf('%04o', (stat "$cfg/float.key")[2] & 07777), '0600', '... mode 0600');
is(HPS::Generation::current($cfg), 6, '... and the generation moved once');
is(HPS::Float::make_key($cfg), 0, 'a second call leaves the key as it is');
is(HPS::Float::read_key("$cfg/float.key"), $key, '... the same key');
is(HPS::Generation::current($cfg), 6, '... and the generation did not move');
ok(!glob("$cfg/.float.key.*"), 'no temporary file is left');
spit("$cfg/short.key", "abc\n");
is(HPS::Float::read_key("$cfg/short.key"), undef, 'a file that is not 64 hex digits is no key');
my $other = 'b' x 64;

# --- the packet -----------------------------------------------------------------------------------------------
my %f = (key => $key, cluster => 'lab', host => 'bsl1', role => 'warm', generation => 41, rank => 100, ready => 'yes', boot_id => 'aa11bb22', seq => 1);
my $p = HPS::Float::pack_beacon(%f);
like($p, qr/\AHPSFLOAT1\ncluster=lab\nhost=bsl1\nrole=warm\ngeneration=41\nrank=100\nready=yes\nboot_id=aa11bb22\nseq=1\nmac=[0-9a-f]{64}\n\z/, 'a beacon is the text form of the fields and a MAC');
unlike($p, qr/\Q$key\E/, '... the key is not in it');
cmp_ok(length $p, '<=', 512, '... and it is small');
my %seen;
my ($b, $why) = HPS::Float::unpack_beacon($p, key => $key, cluster => 'lab', seen => \%seen);
is_deeply($b, { map { $_ => $f{$_} } qw(cluster host role generation rank ready boot_id seq) }, 'a good beacon unpacks to its fields');
is($why, undef, '... with no reason');
($b, $why) = HPS::Float::unpack_beacon($p, key => $key, cluster => 'lab', seen => \%seen);
is($why, 'sequence', 'the same packet again does not advance the sequence: dropped');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, seq => 2), key => $key, cluster => 'lab', seen => \%seen);
ok($b && $b->{seq} == 2, 'a higher sequence is taken');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, seq => 1), key => $key, cluster => 'lab', seen => \%seen);
is($why, 'sequence', 'an older sequence is dropped');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, seq => 1, boot_id => 'cc33dd44'), key => $key, cluster => 'lab', seen => \%seen);
ok($b, 'the sequence is counted per host and boot id: a new boot id starts again');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, seq => 1, host => 'bsl2'), key => $key, cluster => 'lab', seen => \%seen);
ok($b, '... and per host');

# what is dropped
my $fresh = sub { return (key => $key, cluster => 'lab', seen => {}) };
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, key => $other), $fresh->());
is($why, 'mac', 'a MAC made under another key: mac');
($b, $why) = HPS::Float::unpack_beacon($p =~ s/generation=41/generation=99/r, $fresh->());
is($why, 'mac', 'a field changed after the MAC was made: mac');
($b, $why) = HPS::Float::unpack_beacon($p =~ s/mac=[0-9a-f]{64}\n//r, $fresh->());
is($why, 'malformed', 'no MAC line: malformed');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, cluster => 'other'), $fresh->());
is($why, 'cluster', 'the name of another cluster under the same key: cluster');
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, cluster => 'other', key => $other), $fresh->());
is($why, 'mac', 'another cluster has another key: mac');
($b, $why) = HPS::Float::unpack_beacon('', $fresh->());
is($why, 'malformed', 'an empty packet: malformed');
($b, $why) = HPS::Float::unpack_beacon("GET / HTTP/1.0\r\n\r\n", $fresh->());
is($why, 'malformed', 'a packet of another protocol: malformed');
($b, $why) = HPS::Float::unpack_beacon($p . ('x' x 600), $fresh->());
is($why, 'malformed', 'an oversized packet: malformed');
($b, $why) = HPS::Float::unpack_beacon($p =~ s/role=warm/role=boss/r, $fresh->());
is($why, 'malformed', 'a role that is not one of the four: malformed');
($b, $why) = HPS::Float::unpack_beacon($p, key => undef, cluster => 'lab', seen => {});
is($why, 'mac', 'a host with no key checks nothing: every packet is dropped');
my %seen2;
HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, key => $other, seq => 50), key => $key, cluster => 'lab', seen => \%seen2);
($b, $why) = HPS::Float::unpack_beacon(HPS::Float::pack_beacon(%f, seq => 3), key => $key, cluster => 'lab', seen => \%seen2);
ok($b, 'a dropped packet does not move the sequence of the host');
for my $bad ([ host => 'a b' ], [ role => 'x' ], [ generation => 'x' ], [ ready => 'maybe' ], [ seq => '' ], [ cluster => "a\nb" ]) {
    ok(!eval { HPS::Float::pack_beacon(%f, $bad->[0] => $bad->[1]); 1 }, "pack_beacon refuses $bad->[0] = '" . ($bad->[1] =~ s/\n/\\n/r) . "'");
}
ok(!eval { HPS::Float::pack_beacon(%f, key => 'short'); 1 }, 'pack_beacon refuses a key that is not 64 hex digits');

# --- the peers table ---------------------------------------------------------------------------------------------
my $t = HPS::Float::new_table();
my $now = 1_800_000_000;
HPS::Float::peers_note($t, { cluster => 'lab', host => 'bsl2', role => 'active', generation => 41, rank => 100, ready => 'yes', boot_id => 'x1', seq => 7 }, $now - 5);
HPS::Float::peers_note($t, { cluster => 'lab', host => 'bsl3', role => 'warm', generation => 40, rank => 200, ready => 'yes', boot_id => 'x2', seq => 3 }, $now - 100);
HPS::Float::peers_drop($t, 'mac');
HPS::Float::peers_drop($t, 'mac');
HPS::Float::peers_drop($t, 'sequence');
HPS::Float::peers_forget($t, $now, 20);
is_deeply([ map { $_->{host} } values %{ $t->{peers} } ], ['bsl2'], 'a peer not heard for longer than the keep time is forgotten');
my $file = "$tmp/run/ips-float.json";
HPS::Float::peers_write($t, $file, updated => $now, role => 'warm', generation => 41, ready => 'yes', host => 'bsl1', cluster => 'lab', key => 'yes', interval => 2);
ok(-f $file, 'the table is written, and its directory made');
ok(!glob("$file.*"), '... with no temporary file left');
my $text = do { open(my $fh, '<', $file) or die; local $/; <$fh> };
unlike($text, qr/\Q$key\E|[0-9a-f]{64}/, '... and it holds no key and no MAC');
my $d = HPS::Float::peers_read($file, $now + 3);
is($d->{role}, 'warm', 'peers_read: the role');
is($d->{dropped}{mac}, 2, '... the dropped by reason');
is($d->{dropped}{sequence}, 1, '... all of them');
is($d->{peers}[0]{host}, 'bsl2', '... the peer');
is($d->{peers}[0]{age}, 8, '... with its age at the time of reading');
is($d->{table_age}, 3, '... and the age of the table');
is(HPS::Float::peers_read("$tmp/none.json"), undef, 'no table: undef');

# --- what a host reports ------------------------------------------------------------------------------------------
my $st = "$tmp/state";
make_path("$st/srv/hps-config/system.db", "$st/srv/hps-config/clusters/lab/cluster.db");
spit("$st/srv/hps-config/GENERATION", "12\n");
spit("$st/srv/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
my %cache;
my $ls = HPS::Float::local_state($st, cache => \%cache);
is($ls->{role}, 'held', 'a host with no holder file and no replica is held');
is($ls->{ready}, 'no', '... and not ready');
spit("$st/live.holder", "host=bsl1\n");
$ls = HPS::Float::local_state($st, unit_active => 1, cache => \%cache);
is($ls->{role}, 'active', 'a holder file and an active unit: active');
is($ls->{ready}, 'no', '... but not ready while there is no key (it cannot sign)');
spit("$st/srv/hps-config/float.key", "$key\n", 0600);
$ls = HPS::Float::local_state($st, unit_active => 1, cache => \%cache);
is($ls->{role}, 'active', 'live.holder, an active unit and a key: active');
is($ls->{generation}, 12, '... with the generation of srv');
is($ls->{cluster}, 'lab', '... and the cluster of srv');
is($ls->{key}, $key, '... and the key of srv');
$ls = HPS::Float::local_state($st, unit_active => 0, cache => \%cache);
is($ls->{role}, 'held', 'live.holder with the unit not active: not active');
unlink "$st/live.holder";

# a replica that verifies
my $rep = "$st/replica/current";
make_path("$rep/hps-config/system.db");
spit("$rep/hps-config/GENERATION", "11\n");
spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
spit("$rep/hps-config/float.key", "$key\n", 0600);
$ls = HPS::Float::local_state($st, cache => {});
is($ls->{role}, 'held', 'a replica with no MANIFEST does not verify: held');
require HPS::State::Receive;
my $entries = HPS::State::Receive::scan_tree($rep);
for my $path (keys %$entries) { $entries->{$path}{sha} = HPS::State::Receive::sha_file("$rep/$path") if $entries->{$path}{kind} eq 'f' }
spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, 11, 'bsl9', HPS::State::Receive::utc_now()));
$ls = HPS::Float::local_state($st, cache => {});
is($ls->{role}, 'warm', 'a replica that verifies and holds the key: warm');
is($ls->{generation}, 11, '... with the generation of the replica');
is($ls->{ready}, 'yes', '... ready');
spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"changed\"\n");
$ls = HPS::Float::local_state($st, cache => {});
is($ls->{role}, 'held', 'a replica whose file differs from its MANIFEST does not verify: held');
spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
unlink "$rep/hps-config/float.key";
is(HPS::Float::local_state($st, cache => {})->{role}, 'held', 'a replica with no float key: held');

# --- the interval ---------------------------------------------------------------------------------------------------------
is(HPS::Float::beacon_seconds("$st/srv", 'lab'), 2, 'ips_float_beacon_seconds defaults to 2');
spit("$st/srv/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "5\n");
is(HPS::Float::beacon_seconds("$st/srv", 'lab'), 5, '... and is read from the tree');
spit("$st/srv/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "\"7\"\n");
is(HPS::Float::beacon_seconds("$st/srv", 'lab'), 7, '... also as a quoted number');
spit("$st/srv/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "0\n");
is(HPS::Float::beacon_seconds("$st/srv", 'lab'), 2, '... a value out of range gives the default');
is(HPS::Float::beacon_seconds(undef, undef), 2, '... and so does no tree');

done_testing;
