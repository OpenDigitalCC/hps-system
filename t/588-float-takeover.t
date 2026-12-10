#!/usr/bin/env perl
# The decision loop of the float daemon on loopback (docs/adr/0013-the-boot-server-floats.md, piece 3): five daemons, each with a port of
# its own. The active one stops beaconing after three seconds; of the warm ones exactly one reaches "takeover": it runs the seed
# (bootstrap-ips-seed --takeover --apply) and `systemctl start hps-ips.service`, then beacons active. The others do not start anything:
# one holds the hold mark (and has the best rank), one has the switch off. The seed, systemctl, the DHCP probe and arping are shims; the
# bound is the lowest the cluster key allows (6 s). Every run is bounded by --seconds; nothing busy-waits.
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
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }

sub free_port {
    require IO::Socket::INET;
    my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die "no port: $!";
    my $p = $s->sockport;
    close $s;
    return $p;
}

my $key = 'a1' x 32;
sub cluster_keys { my ($tree) = @_; spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_takeover_seconds.json", "6\n"); spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "1\n") }
sub active_state {
    my ($dir, $gen) = @_;
    spit("$dir/srv/hps-config/GENERATION", "$gen\n");
    spit("$dir/srv/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$dir/srv/hps-config/float.key", "$key\n", 0600);
    cluster_keys("$dir/srv");
    spit("$dir/live.holder", "host=hostA\nboot_id=x\ngeneration=$gen\nsince=2026-12-10T10:00:00Z\n");
}
sub warm_state {
    my ($dir, $gen) = @_;
    my $rep = "$dir/replica/current";
    spit("$rep/hps-config/GENERATION", "$gen\n");
    spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$rep/hps-config/float.key", "$key\n", 0600);
    cluster_keys($rep);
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

# each daemon: a state directory, shims of its own that record what they are asked, a conf with the switch
my %d = (
    hostA => { rank => 100, on => 1 }, hostB => { rank => 100, on => 1 }, hostC => { rank => 200, on => 1 },
    hostD => { rank => 1, on => 1, hold => 1 }, hostE => { rank => 900, on => 0 },
);
for my $h (sort keys %d) {
    my $dir = "$tmp/$h";
    $d{$h}{dir} = $dir;
    $d{$h}{port} = free_port();
    make_path($dir, "$tmp/shim");
    if ($h eq 'hostA') { active_state($dir, 40) } else { warm_state($dir, 40) }
    warm_ready($dir) unless $h eq 'hostA';
    spit("$tmp/$h.conf", "IPS_FLOAT=" . ($d{$h}{on} ? 'on' : 'off') . "\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n");
    spit("$dir/float.hold", "held\n") if $d{$h}{hold};
    spit("$tmp/shim/systemctl-$h", <<"SH", 0755);
#!/bin/sh
echo "systemctl \$*" >> $tmp/$h.calls
case "\$1" in
  is-active) if [ -e $tmp/$h.unit ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  start) : > $tmp/$h.unit; printf 'host=$h\\nboot_id=x\\ngeneration=40\\nsince=2026-12-10T10:00:00Z\\n' > $dir/live.holder; exit 0 ;;
  stop) rm -f $tmp/$h.unit $dir/live.holder; exit 0 ;;
esac
exit 0
SH
    spit("$tmp/shim/seed-$h", <<"SH", 0755);
#!/bin/sh
echo "seed \$*" >> $tmp/$h.calls
mkdir -p $dir/srv
cp -a $dir/replica/current/hps-config $dir/srv/
exit 0
SH
    spit("$tmp/shim/guard-$h", "#!/bin/sh\necho \"guard \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/arping-$h", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$h.calls\nexit 1\n", 0755);
    spit("$tmp/$h.calls", '');
}
spit("$tmp/hostA.unit", '');    # the active instance's unit runs

sub start_daemon {
    my ($h, $seconds) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$h.err");
        open(STDOUT, '>', "$tmp/$h.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', $seconds, '--state', $d{$h}{dir}, '--table', "$tmp/$h.json", '--host', $h, '--bridge', 'br-test',
            '--rank', $d{$h}{rank}, '--conf', "$tmp/$h.conf", '--listen', "127.0.0.1:$d{$h}{port}",
            map({ ('--send', "127.0.0.1:$d{$_}{port}") } grep { $_ ne $h } sort keys %d)) or exit 127;
    }
    return $pid;
}
my %pid = map { $_ => start_daemon($_, $_ eq 'hostA' ? 3 : 17) } sort keys %d;
waitpid($pid{hostA}, 0);
is($? >> 8, 0, 'the active instance stops beaconing: its daemon leaves after 3 s');
delete $pid{hostA};
for my $h (sort keys %pid) { waitpid($pid{$h}, 0); is($? >> 8, 0, "$h leaves with 0 after --seconds") }

sub calls { my ($h) = @_; return [ grep { length } split /\n/, slurp("$tmp/$h.calls") ] }
sub starts { my ($h) = @_; return scalar grep { /\Asystemctl start .*hps-ips\.service\z/ } @{ calls($h) } }
sub seeds { my ($h) = @_; return scalar grep { /\Aseed / } @{ calls($h) } }

# exactly one of the others took over: the best rank of the ready warm instances that take part (hostB), and nobody else
is(starts('hostB'), 1, 'hostB (the lowest rank that takes part) started hps-ips.service once');
is(seeds('hostB'), 1, '... after one seed');
is_deeply([ grep { /\Aseed / } @{ calls('hostB') } ], ['seed --takeover --apply'], '... which is bootstrap-ips-seed --takeover --apply');
my @c = @{ calls('hostB') };
my ($si) = grep { $c[$_] =~ /\Aseed / } 0 .. $#c;
my ($ti) = grep { $c[$_] =~ /\Asystemctl start / } 0 .. $#c;
cmp_ok($si, '<', $ti, '... and the seed came first');
ok(scalar(grep { /\Aguard probe / } @c), '... and the DHCP probe was made before');
is(starts($_), 0, "$_ started nothing") for qw(hostC hostD hostE);
is(seeds($_), 0, "$_ seeded nothing") for qw(hostC hostD hostE);
is(starts('hostA'), 0, 'hostA was never started again');

my $tb = HPS::Float::peers_read("$tmp/hostB.json");
is($tb->{role}, 'active', 'hostB ends active (a holder file and an active unit)');
is($tb->{switch}, 'on', '... switch on');
is($tb->{decision}{action}, 'stay-active', '... its last decision is stay-active');
ok($tb->{election} && $tb->{election}{winner} eq 'hostB', '... and its last election named it');
like(slurp("$tmp/hostB.err"), qr/decision: takeover \(elected generation=40 rank=100 candidates=hostB,hostC,hostE\)/, 'hostB logged the election and its candidates (not the held hostD)');
like(slurp("$tmp/hostB.err"), qr/^\[hps-ips-float\] HPS-ISSUE open kind=ips-takeover host=hostB from=hostA generation_from=40 generation_to=40 seconds=\d+ severity=warning$/m,
    'hostB logged the marker line of the issue ips-takeover');
unlike(slurp("$tmp/hostB.err"), qr/\Q$key\E/, 'no key in the log');

my $tc = HPS::Float::peers_read("$tmp/hostC.json");
is($tc->{role}, 'warm', 'hostC stays warm');
is($tc->{decision}{action}, 'stay-warm', '... its last decision: stay-warm');
like($tc->{decision}{reason}, qr/\A(?:active|starting)-heard host=hostB\b/, '... because it hears hostB');
my %seen = map { $_->{host} => $_ } @{ $tc->{peers} };
is($seen{hostB}{role}, 'active', '... and hostB beacons active');

my $td = HPS::Float::peers_read("$tmp/hostD.json");
is($td->{role}, 'held', 'hostD (the hold mark, rank 1) beacons held');
is($td->{held}, 'yes', '... and says so');
is($td->{decision}{action}, 'held', '... its decision is held');
is($td->{decision}{reason}, 'hold-mark', '... because of the mark');
ok(!grep({ $_->{election} } ($td)), '... and it took part in no election');
my $tb_peers = { map { $_->{host} => $_ } @{ $tb->{peers} } };
is($tb_peers->{hostD}{role}, 'held', 'hostB heard hostD as held, so it was no candidate');

my $te = HPS::Float::peers_read("$tmp/hostE.json");
is($te->{switch}, 'off', 'hostE has the switch off');
is($te->{decision}{action}, 'stay-warm', '... and its decision is stay-warm (the daemon reports only)');
is($te->{decision}{reason}, 'switch-off', '... because of the switch');
unlike(slurp("$tmp/hostE.err"), qr/decision: (?:takeover|start-alone)/, '... and its log holds no takeover');

# the reader prints the new lines
{
    local $ENV{HPS_FLOAT_TABLE} = "$tmp/hostB.json";
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/shim/systemctl-hostB";
    open(my $p, '-|', "$ROOT/bootstrap/scripts/ips-float") or die;
    local $/;
    my $out = <$p>;
    close $p;
    like($out, qr/^float: switch on   hold no$/m, 'ips-float prints the switch and the hold');
    like($out, qr/^float: decision stay-active \(serving\) \d+s ago$/m, '... the last decision with its reason and time');
    like($out, qr/^float: election winner hostB candidates hostB,hostC,hostE \d+s ago$/m, '... and the last election');
}

done_testing;
