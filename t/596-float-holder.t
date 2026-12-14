#!/usr/bin/env perl
# The pre-takeover probe of the float daemon asks hps-dhcp-guard holder for the container's address on its bridge, as well as the DHCP probe
# (an HPS boot server's dnsmasq ignores the DHCP probe): three clusters of two daemons on loopback, each with a guard shim whose holder
# verb answers as the cluster says. The active instance (hostA) stops beaconing after three seconds; hostB is the warm one.
#   held  : the holder verb exits 1 with a MAC: hostB starts nothing and logs the reason with the address and the MAC
#   free  : the holder verb exits 0: hostB takes over as before (and the holder was asked for IPS_CONTAINER_ADDRESS on the bridge)
#   error : the holder verb exits 2: counted as the DHCP probe's could-not-run is: no answer, hostB takes over
# The three clusters run side by side; every daemon is bounded by --seconds.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::State::Receive;

my $tmp    = tempdir(CLEANUP => 1);
my $ROOT   = "$Bin/..";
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
our $IMG_SHA = 'ab' x 32;
sub cluster_keys {
    my ($tree) = @_;
    # A paired second boot server host in the registry: with none, a daemon that has not yet heard a beacon is a single-layer host and starts
    # alone at once (HPS::Float::decide, 'single-layer-host'), so a hostA that was slow to start made hostB start, meet hostA and start again.
    # With one, hostB waits for the lone wait (120 s) unless it hears hostA, which is what the test is about.
    spit("$tree/hps-config/clusters/lab/hosts/peer.db/TYPE.json", "\"BSL\"\n");
    spit("$tree/hps-config/clusters/lab/hosts/peer.db/HOSTNAME.json", "\"peer\"\n");
    spit("$tree/hps-config/clusters/lab/hosts/peer.db/ctrl_exec_paired_at.json", "\"x\"\n");
    spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_takeover_seconds.json", "6\n"); spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "1\n") }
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
    spit("$dir/ips-seed.meta", "generation=$gen\ncode_sha256=" . ('c1' x 32) . "\ncode_at=2026-12-10T10:00:00Z\n");
    spit("$dir/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
    spit("$dir/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$IMG_SHA\nloaded=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a\nat=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/set-a.want", "D\tset-a\nF\tset-a/f.bin\t5\n");
    spit("$dir/srv/hps-resources/set-a/f.bin", "12345");
}

# cluster => [ holder exit, holder output line, extra conf ]
my %cl = (
    held  => { rc => 1, out => 'hps-dhcp-guard: 192.0.2.10 is answered for on br-test by 02:AA:BB:CC:DD:01', conf => "IPS_ADDRESS=192.0.2.10\n" },
    free  => { rc => 0, out => 'hps-dhcp-guard: no machine answers ARP for 192.0.2.11 on br-test (2 tries)', conf => "IPS_ADDRESS=192.0.2.10\nIPS_CONTAINER_ADDRESS=192.0.2.11/24\n" },
    error => { rc => 2, out => 'hps-dhcp-guard: holder check of 192.0.2.10 on br-test could not run: no arp', conf => "IPS_ADDRESS=192.0.2.10\n" },
);
my %h;
for my $c (sort keys %cl) {
    for my $n (qw(hostA hostB)) {
        my $dir = "$tmp/$c/$n";
        $h{$c}{$n} = { dir => $dir, port => free_port() };
        if ($n eq 'hostA') { active_state($dir, 40) } else { warm_state($dir, 40) }
        spit("$tmp/$c/$n.conf", "IPS_FLOAT=on\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n$cl{$c}{conf}");
        spit("$tmp/$c/shim/systemctl-$n", <<"SH", 0755);
#!/bin/sh
echo "systemctl \$*" >> $tmp/$c/$n.calls
case "\$1" in
  is-active) if [ -e $tmp/$c/$n.unit ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  start) : > $tmp/$c/$n.unit; printf 'host=$n\\nboot_id=x\\ngeneration=40\\nsince=2026-12-10T10:00:00Z\\n' > $dir/live.holder; exit 0 ;;
  stop) rm -f $tmp/$c/$n.unit $dir/live.holder; exit 0 ;;
esac
exit 0
SH
        spit("$tmp/$c/shim/seed-$n", "#!/bin/sh\necho \"seed \$*\" >> $tmp/$c/$n.calls\nmkdir -p $dir/srv\ncp -a $dir/replica/current/hps-config $dir/srv/\nexit 0\n", 0755);
        spit("$tmp/$c/shim/guard-$n", "#!/bin/sh\necho \"guard \$*\" >> $tmp/$c/$n.calls\ncase \"\$1\" in\n  holder) echo '$cl{$c}{out}'; exit $cl{$c}{rc} ;;\nesac\nexit 0\n", 0755);
        spit("$tmp/$c/shim/arping-$n", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$c/$n.calls\nexit 1\n", 0755);
        spit("$tmp/$c/$n.calls", '');
    }
    spit("$tmp/$c/hostA.unit", '');
}

sub start_daemon {
    my ($c, $n, $seconds) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$c/$n.err");
        open(STDOUT, '>', "$tmp/$c/$n.out");
        my $other = $n eq 'hostA' ? 'hostB' : 'hostA';
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/$c/shim/systemctl-$n", HPS_FLOAT_SEED => "$tmp/$c/shim/seed-$n",
            HPS_GUARD => "$tmp/$c/shim/guard-$n", HPS_FLOAT_ARPING => "$tmp/$c/shim/arping-$n", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', $seconds, '--state', $h{$c}{$n}{dir}, '--table', "$tmp/$c/$n.json", '--host', $n, '--bridge', 'br-test',
            '--rank', 100, '--conf', "$tmp/$c/$n.conf", '--listen', "127.0.0.1:$h{$c}{$n}{port}", '--send', "127.0.0.1:$h{$c}{$other}{port}") or exit 127;
    }
    return $pid;
}
my %pid;
for my $c (sort keys %cl) {
    $pid{"$c/hostA"} = start_daemon($c, 'hostA', 3);
    $pid{"$c/hostB"} = start_daemon($c, 'hostB', 17);
}
for my $k (sort keys %pid) { waitpid($pid{$k}, 0); is($? >> 8, 0, "$k leaves with 0 after --seconds") }

sub calls { my ($c) = @_; return [ grep { length } split /\n/, slurp("$tmp/$c/hostB.calls") ] }
sub starts { my ($c) = @_; return scalar grep { /\Asystemctl start .*hps-ips\.service\z/ } @{ calls($c) } }
my $word = qr/secret|passw|token|credential|psk|private|\bkey\b/i;

# held: another machine answers for the address
is(starts('held'), 0, 'held: hostB started nothing');
is(scalar(grep { /\Aseed / } @{ calls('held') }), 0, '... and seeded nothing');
ok(scalar(grep { $_ eq 'guard holder --iface br-test --ip 192.0.2.10' } @{ calls('held') }), '... it asked the holder check for IPS_ADDRESS on the bridge');
like(slurp("$tmp/held/hostB.err"), qr/decision: wait \(address-answers ip=192\.0\.2\.10 mac=02:aa:bb:cc:dd:01\)/, '... and logged the reason with the address and the MAC');
unlike(slurp("$tmp/held/hostB.err"), qr/decision: takeover/, '... no takeover decision');
my $tj = HPS::Float::peers_read("$tmp/held/hostB.json");
is($tj->{decision}{action}, 'wait', '... its last decision is wait');
unlike(join("\n", grep { /address-answers|holder/ } split /\n/, slurp("$tmp/held/hostB.err")), $word, '... and the new log lines hold none of the withheld words');

# free: nobody else answers
is(starts('free'), 1, 'free: hostB took over as before');
ok(scalar(grep { $_ eq 'guard holder --iface br-test --ip 192.0.2.11' } @{ calls('free') }), '... the holder check was for IPS_CONTAINER_ADDRESS (no prefix)');
ok(scalar(grep { /\Aguard probe / } @{ calls('free') }), '... and the DHCP probe was made too');
like(slurp("$tmp/free/hostB.err"), qr/decision: takeover \(elected generation=40 rank=100 candidates=hostB\)/, '... by the election');

# error: the holder check could not run
is(starts('error'), 1, 'error: hostB took over (could not run is no answer)');
like(slurp("$tmp/error/hostB.err"), qr/the holder check of 192\.0\.2\.10 could not run \(exit 2\): it counts as no answer/, '... and logged that');

done_testing;
