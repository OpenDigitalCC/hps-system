#!/usr/bin/env perl
# The float daemon of the bootstrap layer (bootstrap/scripts/hps-ips-float) and its reader (bootstrap/scripts/ips-float), on loopback
# (docs/adr/0013-the-boot-server-floats.md, piece 2). Each daemon listens on a port of its own and sends to the ports of the others, so
# no broadcast is needed. Every run is bounded by --seconds. Nothing is started or stopped: the role is only reported.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(decode_json);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::State::Receive;

my $tmp  = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
my $DAEMON = "$ROOT/bootstrap/scripts/hps-ips-float";
my $READER = "$ROOT/bootstrap/scripts/ips-float";
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }

# a free UDP port: bind to 0, read it, close
sub free_port {
    require IO::Socket::INET;
    my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die "no port: $!";
    my $p = $s->sockport;
    close $s;
    return $p;
}

spit("$tmp/bin/systemctl", "#!/bin/sh\necho active\nexit 0\n", 0755);
my $key_a = 'a1' x 32;
my $key_c = 'c3' x 32;

# the state of an active host: srv, live.holder, the float key
sub active_state {
    my ($dir, $key, $gen) = @_;
    spit("$dir/srv/hps-config/GENERATION", "$gen\n");
    spit("$dir/srv/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$dir/srv/hps-config/float.key", "$key\n", 0600);
    spit("$dir/live.holder", "host=hostA\nboot_id=x\ngeneration=$gen\nsince=2026-12-10T10:00:00Z\n");
}
# the state of a warm host: a replica that verifies and holds the key
sub warm_state {
    my ($dir, $key, $gen) = @_;
    my $rep = "$dir/replica/current";
    spit("$rep/hps-config/GENERATION", "$gen\n");
    spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$rep/hps-config/float.key", "$key\n", 0600);
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, $gen, 'hostA', HPS::State::Receive::utc_now()));
}
# what a warm host needs besides the replica to be ready (HPS::Float::Ready): the code, the image in the store and the resources, as fixtures
our $IMG_SHA = 'ab' x 32;
sub warm_ready {
    my ($dir) = @_;
    spit("$dir/ips-seed.meta", "generation=40\ncode_sha256=" . ('c1' x 32) . "\ncode_at=2026-12-10T10:00:00Z\n");
    spit("$dir/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
    spit("$dir/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$IMG_SHA\nloaded=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a\nat=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/set-a.want", "D\tset-a\nF\tset-a/f.bin\t5\n");
    spit("$dir/srv/hps-resources/set-a/f.bin", "12345");
}
active_state("$tmp/a", $key_a, 41);
warm_state("$tmp/b", $key_a, 40);
warm_ready("$tmp/b");
warm_state("$tmp/c", $key_c, 40);    # another cluster's key: its beacons are dropped by A and B
warm_ready("$tmp/c");
spit("$tmp/persist/bootstrap.conf", "IPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n");

my ($pa, $pb, $pc) = (free_port(), free_port(), free_port());
sub start_daemon {
    my ($name, $host, $port, $rank, @send) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$name.err");
        open(STDOUT, '>', "$tmp/$name.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/bin/systemctl", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', 4, '--state', "$tmp/$name", '--table', "$tmp/$name.json", '--host', $host, '--bridge', 'br-test',
            '--rank', $rank, '--listen', "127.0.0.1:$port", map({ ('--send', "127.0.0.1:$_") } @send)) or exit 127;
    }
    return $pid;
}
my @pids = (
    start_daemon('a', 'hostA', $pa, 100, $pb, $pc),
    start_daemon('b', 'hostB', $pb, 200, $pa, $pc),
    start_daemon('c', 'hostC', $pc, 300, $pa, $pb),
);
for my $pid (@pids) { waitpid($pid, 0); is($? >> 8, 0, 'a daemon leaves with 0 after --seconds') }

# what A holds
my $ta = HPS::Float::peers_read("$tmp/a.json");
ok($ta, 'A wrote its table');
is($ta->{role}, 'active', 'A reports active: live.holder and an active unit');
is($ta->{generation}, 41, '... with the generation of srv');
is($ta->{ready}, 'yes', '... ready');
is($ta->{rank}, 100, '... and its rank');
is($ta->{key}, 'yes', '... and that it holds a key (never the key)');
my %pa = map { $_->{host} => $_ } @{ $ta->{peers} };
is_deeply([ sort keys %pa ], ['hostB'], 'A heard B, and not itself and not C (another key)');
is($pa{hostB}{role}, 'warm', 'B is warm');
is($pa{hostB}{generation}, 40, '... with the generation of its replica');
is($pa{hostB}{rank}, 200, '... and its rank');
is($pa{hostB}{ready}, 'yes', '... ready');
cmp_ok($pa{hostB}{seq}, '>=', 2, '... and its sequence advanced');
cmp_ok($ta->{dropped}{mac}, '>=', 2, 'A counted the beacons of C as dropped for their MAC');

# what B holds
my $tb = HPS::Float::peers_read("$tmp/b.json");
is($tb->{role}, 'warm', 'B reports warm: a verified replica and the key');
is($tb->{generation}, 40, '... the generation of replica/current');
is_deeply([ map { $_->{host} } @{ $tb->{peers} } ], ['hostA'], 'B heard A');
is($tb->{peers}[0]{role}, 'active', '... active');

# C holds another key: it heard nobody, and said so
my $tc = HPS::Float::peers_read("$tmp/c.json");
is(scalar @{ $tc->{peers} }, 0, 'C heard nobody: the others hold another key');
cmp_ok($tc->{dropped}{mac}, '>=', 2, '... and counted what it dropped');

# the key is never printed, logged or written to a table
for my $f (qw(a.err a.out b.err b.out c.err c.out a.json b.json c.json)) {
    my $t = slurp("$tmp/$f");
    ok($t !~ /\Q$key_a\E|\Q$key_c\E/, "no key in $f");
}

# the reader
sub reader {
    my @args = @_;
    local $ENV{HPS_FLOAT_TABLE} = "$tmp/a.json";
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/bin/systemctl";
    open(my $p, '-|', $READER, @args) or die;
    local $/;
    my $out = <$p>;
    close $p;
    return ($? >> 8, $out);
}
my ($rc, $out) = reader();
is($rc, 0, 'ips-float answers (0)');
like($out, qr/^float: unit hps-ips-float\.service active$/m, '... the unit');
like($out, qr/^float: role active/m, '... the role');
like($out, qr/^float: generation 41   ready yes   rank 100$/m, '... generation, readiness and rank');
like($out, qr/^float: host hostA   cluster lab   key yes$/m, '... host, cluster, key');
like($out, qr/^float: peers 1$/m, '... the number of peers');
like($out, qr/^float: peer hostB role warm generation 40 rank 200 ready yes seq \d+ age \d+s$/m, '... and the peer with its age');
($rc, $out) = reader('--json');
my $j = eval { decode_json($out) };
ok($j, '--json is JSON') or diag $out;
is($j->{role}, 'active', '... role');
is($j->{peers}[0]{host}, 'hostB', '... peers');
ok(exists $j->{peers}[0]{age}, '... with an age');
($rc, $out) = reader('--bogus');
is($rc, 2, 'an unknown argument is a usage error (2)');
{
    local $ENV{HPS_FLOAT_TABLE} = "$tmp/none.json";
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/bin/systemctl";
    open(my $p, '-|', $READER) or die;
    local $/;
    my $o = <$p>;
    close $p;
    like($o, qr/^float: role not known$/m, 'no table: the role is not known');
    like($o, qr/^float: peers 0$/m, '... and no peer');
}

# a host with no key sends nothing and says so once
make_path("$tmp/d/srv/hps-config");
{
    my $pd = free_port();
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/d.err");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/bin/systemctl", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, '--once', '--state', "$tmp/d", '--table', "$tmp/d.json", '--host', 'hostD', '--bridge', 'br-test', '--listen', "127.0.0.1:$pd", '--send', "127.0.0.1:$pa") or exit 127;
    }
    waitpid($pid, 0);
    is($? >> 8, 0, 'a host with no key: one round, 0');
    my $td = HPS::Float::peers_read("$tmp/d.json");
    is($td->{role}, 'held', '... reports held');
    is($td->{key}, 'no', '... with no key');
    like(slurp("$tmp/d.err"), qr/no float key/, '... and says so');
}

# refusals
for my $bad (['--host', 'a b'], ['--bridge', 'eth0'], ['--rank', 'x'], ['--state', 'relative']) {
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/bin/systemctl");
        exec($DAEMON, '--once', '--host', 'h', '--table', "$tmp/x.json", @$bad) or exit 127;
    }
    waitpid($pid, 0);
    is($? >> 8, ($bad->[0] eq '--rank' ? 2 : 3), "a bad $bad->[0] is refused");
}

done_testing;
