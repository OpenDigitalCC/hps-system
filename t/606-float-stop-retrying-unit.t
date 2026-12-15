#!/usr/bin/env perl
# A float daemon that decides stay-warm because it hears an active peer stops its own hps-ips.service when that unit is not serving
# (activating, which includes the wait for the next try, or failed): the unit of a loser is refused at its start by the holder check and
# retries every 15 seconds for ever otherwise (docs/BOOTSTRAP.md, "The decision loop"; docs/adr/0013-the-boot-server-floats.md). A unit that
# is active is not touched, and neither is one that is inactive. Three daemons on loopback with a shim of systemctl each; this test plays the
# active peer and sends its beacons. Every run is bounded by --seconds.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::State::Receive;
use IO::Socket::INET;
use Socket qw(pack_sockaddr_in inet_aton);

my $tmp    = tempdir( CLEANUP => 1 );
my $ROOT   = "$Bin/..";
my $DAEMON = "$ROOT/bootstrap/scripts/hps-ips-float";
sub spit { my ( $p, $t, $m ) = @_; make_path( $p =~ s{/[^/]+\z}{}r ); open( my $fh, '>', $p ) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open( my $fh, '<', $_[0] ) or return ''; local $/; return scalar <$fh> }

sub free_port {
    my $s = IO::Socket::INET->new( Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0 ) or die "no port: $!";
    my $p = $s->sockport;
    close $s;
    return $p;
}

my $key = 'a1' x 32;
my $gen = 40;
our $IMG_SHA = 'ab' x 32;

sub warm_state {
    my ($dir) = @_;
    my $rep = "$dir/replica/current";
    spit( "$rep/hps-config/GENERATION", "$gen\n" );
    spit( "$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n" );
    spit( "$rep/hps-config/float.key", "$key\n", 0600 );
    spit( "$rep/hps-config/clusters/lab/cluster.db/ips_float_takeover_seconds.json", "6\n" );
    spit( "$rep/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "1\n" );
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p ( keys %$entries ) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit( "$rep/MANIFEST", HPS::State::Receive::manifest_text( $entries, $gen, 'hostA', HPS::State::Receive::utc_now() ) );
    spit( "$dir/ips-seed.meta", "generation=$gen\ncode_sha256=" . ( 'c1' x 32 ) . "\ncode_at=2026-12-10T10:00:00Z\n" );
    spit( "$dir/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755 );
    spit( "$dir/image-loaded", "image=hps-ips:1\nimage_id=" . ( 'e5' x 32 ) . "\narchive_sha256=$IMG_SHA\nloaded=2026-12-10T10:00:00Z\n" );
    spit( "$dir/srv/hps-resources/.ips-resources/complete", "manifest_sha256=" . ( 'd4' x 32 ) . "\nsets=set-a\nat=2026-12-10T10:00:00Z\n" );
    spit( "$dir/srv/hps-resources/.ips-resources/set-a.want", "D\tset-a\nF\tset-a/f.bin\t5\n" );
    spit( "$dir/srv/hps-resources/set-a/f.bin", "12345" );
}

# the three losers: what the unit says (the word of `systemctl is-active`) and what is expected of the daemon
my %d = (
    retry   => { unit => 'activating', stops => 1 },
    failed  => { unit => 'failed',     stops => 1 },
    serving => { unit => 'active',     stops => 0 },
    idle    => { unit => 'inactive',   stops => 0 },
);
for my $h ( sort keys %d ) {
    my $dir = "$tmp/$h";
    $d{$h}{dir}  = $dir;
    $d{$h}{port} = free_port();
    make_path( $dir, "$tmp/shim" );
    warm_state($dir);
    spit( "$tmp/$h.conf", "IPS_FLOAT=on\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n" );
    spit( "$tmp/$h.unit", "$d{$h}{unit}\n" );
    spit( "$tmp/shim/systemctl-$h", <<"SH", 0755 );
#!/bin/sh
echo "systemctl \$*" >> $tmp/$h.calls
case "\$1" in
  is-active) w=\$(cat $tmp/$h.unit); echo "\$w"; [ "\$w" = active ] && exit 0; exit 3 ;;
  stop) echo inactive > $tmp/$h.unit; exit 0 ;;
esac
exit 0
SH
    spit( "$tmp/shim/seed-$h",   "#!/bin/sh\necho \"seed \$*\" >> $tmp/$h.calls\nexit 0\n",   0755 );
    spit( "$tmp/shim/guard-$h",  "#!/bin/sh\necho \"guard \$*\" >> $tmp/$h.calls\nexit 0\n",  0755 );
    spit( "$tmp/shim/arping-$h", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$h.calls\nexit 1\n", 0755 );
    spit( "$tmp/$h.calls", '' );
}

sub start_daemon {
    my ( $h, $seconds ) = @_;
    my $pid = fork() // die;
    if ( !$pid ) {
        open( STDERR, '>', "$tmp/$h.err" );
        open( STDOUT, '>', "$tmp/$h.out" );
        %ENV = ( PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_SECONDS => 1 );
        exec( $DAEMON, 'run', '--seconds', $seconds, '--state', $d{$h}{dir}, '--table', "$tmp/$h.json", '--host', "lose-$h", '--bridge', 'br-test',
            '--rank', 100, '--conf', "$tmp/$h.conf", '--listen', "127.0.0.1:$d{$h}{port}" ) or exit 127;
    }
    return $pid;
}
my %pid = map { $_ => start_daemon( $_, 9 ) } sort keys %d;

# this process is the active peer hostA: one authenticated beacon a second to every daemon, for eight seconds
my $sock = IO::Socket::INET->new( Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0 ) or die;
for my $seq ( 1 .. 8 ) {
    my $data = HPS::Float::pack_beacon( key => $key, cluster => 'lab', host => 'hostA', role => 'active', generation => $gen, rank => 100, ready => 'yes',
        boot_id => '0123456789abcdef', seq => $seq );
    send( $sock, $data, 0, pack_sockaddr_in( $d{$_}{port}, inet_aton('127.0.0.1') ) ) for sort keys %d;
    sleep 1;
}
for my $h ( sort keys %pid ) { waitpid( $pid{$h}, 0 ); is( $? >> 8, 0, "$h: the daemon leaves with 0 after --seconds" ) }

sub calls { my ($h) = @_; return [ grep { length } split /\n/, slurp("$tmp/$h.calls") ] }
sub stops { my ($h) = @_; return scalar grep { /\Asystemctl stop .*hps-ips\.service\z/ } @{ calls($h) } }

for my $h ( sort keys %d ) {
    my $t = HPS::Float::peers_read("$tmp/$h.json");
    is( $t->{decision}{action}, 'stay-warm', "$h: decides stay-warm" );
    like( $t->{decision}{reason}, qr/\Aactive-heard host=hostA\b/, "$h: because it hears the active hostA" );
    is( stops($h), $d{$h}{stops}, "$h: hps-ips.service ($d{$h}{unit}) is stopped " . ( $d{$h}{stops} ? 'once' : 'never' ) );
    is( scalar( grep { /\Asystemctl start / } @{ calls($h) } ), 0, "$h: and it starts nothing" );
}
for my $h (qw(retry failed)) {
    like( slurp("$tmp/$h.err"), qr/^\[hps-ips-float\] an active instance is heard \(host=hostA\) and hps-ips\.service is $d{$h}{unit}, not serving: it is stopped/m, "$h: one log line says so" );
    is( scalar( () = slurp("$tmp/$h.err") =~ /not serving: it is stopped/g ), 1, "$h: and only once" );
}
for my $h (qw(serving idle)) { unlike( slurp("$tmp/$h.err"), qr/not serving: it is stopped/, "$h: no such log line" ) }
unlike( slurp("$tmp/$_.err"), qr/\Q$key\E/, "$_: no key in the log" ) for sort keys %d;

done_testing;
