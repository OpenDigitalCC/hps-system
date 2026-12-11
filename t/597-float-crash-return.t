#!/usr/bin/env perl
# A host that was active and came back after a crash (docs/adr/0013-the-boot-server-floats.md, "Two active instances meet"; docs/BOOTSTRAP.md,
# "The floating boot server", the returning instance): its unit stopped with no stop-post, so the holder mark <state>/live.holder is still
# there. Four float daemons on loopback, shims for systemctl, the guard, arping and the seed:
#   hostA  active (unit running, holder mark), generation 40; its mark stays and its receiver refuses
#   hostB  crash return with hostA heard: holder mark, no unit, srv/ generation 30, replica generation 20. The mark is removed, the receiver
#          accepts again, it is not ready ("missing replica") until a replica arrives, and then srv/ is archived once (ips-met, returning)
#   hostC  crash return alone: holder mark, no unit, srv/ generation 30, no peer heard. After the lone wait it starts from srv/ as it did
#          and archives nothing
# The state names another paired layer host, so no instance is a single-layer-host start.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Float::Archive;
use HPS::State::Receive;

my $tmp    = tempdir(CLEANUP => 1);
my $DAEMON = "$Bin/../bootstrap/scripts/hps-ips-float";
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }
sub pause { select(undef, undef, undef, $_[0]) }
sub wait_for { my ($what, $secs) = @_; my $end = time + $secs; while (time < $end) { return 1 if $what->(); pause(0.25) } return $what->() ? 1 : 0 }
sub free_port {
    require IO::Socket::INET;
    my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die "no port: $!";
    my $p = $s->sockport;
    close $s;
    return $p;
}

my $key    = 'a1' x 32;
my $IMGSHA = 'ab' x 32;
sub fill_tree {
    my ($tree, $gen) = @_;
    spit("$tree/hps-config/GENERATION", "$gen\n");
    spit("$tree/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$tree/hps-config/float.key", "$key\n", 0600);
    spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_takeover_seconds.json", "6\n");
    spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "1\n");
    spit("$tree/hps-config/clusters/lab/cluster.db/ips_lone_wait_seconds.json", "10\n");
    spit("$tree/hps-config/clusters/lab/hosts/h$gen.db/HOSTNAME.json", "\"h$gen\"\n");
    # another paired layer host: the cluster is not one of a single layer host, so a lone instance waits and an instance hears the others
    spit("$tree/hps-config/clusters/lab/hosts/other.db/TYPE.json", "\"BSL\"\n");
    spit("$tree/hps-config/clusters/lab/hosts/other.db/HOSTNAME.json", "\"other\"\n");
    spit("$tree/hps-config/clusters/lab/hosts/other.db/ctrl_exec_paired_at.json", "\"2026-12-01T00:00:00Z\"\n");
}
sub put_replica {
    my ($dir, $gen) = @_;
    my $rep = "$dir/replica/gen-$gen";
    fill_tree($rep, $gen);
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, $gen, 'hostA', HPS::State::Receive::utc_now()));
    my $l = "$dir/replica/current.new";
    unlink $l;
    symlink("gen-$gen", $l) or die;
    rename($l, "$dir/replica/current") or die;
}
# what a warm instance holds besides the replica: the code, the image and the resources
sub warm_extras {
    my ($dir) = @_;
    spit("$dir/ips-seed.meta", "generation=20\ncode_sha256=" . ('c1' x 32) . "\ncode_at=2026-12-10T10:00:00Z\n");
    spit("$dir/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
    spit("$dir/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$IMGSHA\nloaded=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a\nat=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/set-a.want", "D\tset-a\nF\tset-a/f.bin\t5\n");
    spit("$dir/srv/hps-resources/set-a/f.bin", "12345");
}

my %d = (hostA => { srv => 40, unit => 1 }, hostB => { srv => 30, replica => 20 }, hostC => { srv => 30, replica => 20 });
make_path("$tmp/shim");
for my $h (sort keys %d) {
    my $dir = "$tmp/$h";
    @{ $d{$h} }{qw(dir port)} = ($dir, free_port());
    fill_tree("$dir/srv", $d{$h}{srv});
    put_replica($dir, $d{$h}{replica}) if $d{$h}{replica};
    warm_extras($dir);
    spit("$dir/live.holder", "host=$h\nboot_id=x\ngeneration=$d{$h}{srv}\nsince=2026-12-10T10:00:00Z\n");    # the mark of an earlier run
    spit("$tmp/$h.unit", '') if $d{$h}{unit};
    spit("$tmp/$h.conf", "IPS_FLOAT=on\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMGSHA\n");
    spit("$tmp/shim/systemctl-$h", <<"SH", 0755);
#!/bin/sh
echo "systemctl \$*" >> $tmp/$h.calls
case "\$1" in
  is-active) if [ -e $tmp/$h.unit ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  start) : > $tmp/$h.unit; printf 'host=$h\\nboot_id=y\\ngeneration=30\\nsince=2026-12-10T11:00:00Z\\n' > $dir/live.holder; exit 0 ;;
  stop) rm -f $tmp/$h.unit $dir/live.holder; exit 0 ;;
esac
exit 0
SH
    spit("$tmp/shim/seed-$h", "#!/bin/sh\necho \"seed \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/guard-$h", "#!/bin/sh\necho \"guard \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/arping-$h", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/ip-$h", "#!/bin/sh\necho \"ip \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/$h.calls", '');
}
my $dead = free_port();    # hostC sends to a port nobody listens on: it hears no one

sub start_daemon {
    my ($h, $seconds, @to) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$h.err");
        open(STDOUT, '>', "$tmp/$h.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_IP => "$tmp/shim/ip-$h", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', $seconds, '--state', $d{$h}{dir}, '--table', "$tmp/$h.json", '--host', $h, '--bridge', 'br-test',
            '--rank', 100, '--conf', "$tmp/$h.conf", '--listen', "127.0.0.1:$d{$h}{port}", map({ ('--send', "127.0.0.1:$_") } @to)) or exit 127;
    }
    return $pid;
}
sub calls { my ($h) = @_; return [ grep { length } split /\n/, slurp("$tmp/$h.calls") ] }
sub archives_of { my ($h) = @_; return grep { $_->{ours} } HPS::Float::Archive::list($d{$h}{dir}) }
sub table { my ($h) = @_; return HPS::Float::peers_read("$tmp/$h.json") }
# a push as the receiver sees it: begin of a generation (valid arguments; the answer says whether the mark refused it)
sub begin_text {
    my ($h, $gen) = @_;
    return HPS::State::Receive::receive($d{$h}{dir}, 'begin', [ $gen, 1, 'a' x 64, 'b' x 64 ])->{text};
}

# before any daemon runs, the receiver refuses on the mark alone (the unit is not looked at)
like(begin_text('hostB', 41), qr/live\.holder exists/, 'hostB: the mark of the crashed run makes the receiver refuse');

my %pid = (
    hostA => start_daemon('hostA', 40, $d{hostB}{port}),
    hostB => start_daemon('hostB', 40, $d{hostA}{port}),
    hostC => start_daemon('hostC', 30, $dead),
);

# --- hostB: crash return with an active peer ---------------------------------------------------------------------------------------------
ok(wait_for(sub { !-e "$d{hostB}{dir}/live.holder" }, 20), 'hostB: the holder mark is removed once it hears the active host and its unit is not running');
like(slurp("$tmp/hostB.err"), qr/the holder mark \S+live\.holder of an earlier run is there, the unit is not running and another instance is active: this instance is a returning one/,
    '... and the log says why');
unlike(begin_text('hostB', 41), qr/live\.holder/, '... and the receiver no longer refuses for the mark');
is(scalar(grep { /\Asystemctl start / } @{ calls('hostB') }), 0, 'hostB started nothing');
ok(wait_for(sub { (table('hostB') // {})->{ready} }, 10), 'hostB wrote its table');
is(table('hostB')->{ready}, 'no', 'hostB: not ready (its replica is older than the srv/ it served; the code, the image and the resources are all there)');
is_deeply(table('hostB')->{missing}, ['replica'], '... what is missing is the replica');
like(table('hostB')->{missing_why}{replica}, qr/no replica has been received since this host stopped serving \(it holds generation 20, its srv\/ is generation 30\)/, '... with a plain line');
ok(!-e "$d{hostB}{dir}/archive", 'hostB: srv/ is kept until a replica has arrived');
ok(-f "$d{hostB}{dir}/srv/hps-config/GENERATION", '... it is still there');

put_replica($d{hostB}{dir}, 41);    # the next push lands
ok(wait_for(sub { scalar(archives_of('hostB')) >= 1 }, 20), 'hostB: the first replica received archives the old srv/');
my ($an) = archives_of('hostB');
like($an->{name}, qr/\A\d{8}T\d{6}Z-gen30\z/, '... named <UTC time>-gen<N> with its own generation');
my $m = HPS::Float::Archive::meta_read("$d{hostB}{dir}/archive/$an->{name}.meta");
is("$m->{how} $m->{winner} $m->{winner_generation}", 'returning hostA 41', '... the .meta says it came back');
ok(wait_for(sub { (table('hostB') // {})->{ready} eq 'yes' }, 10), 'hostB: ready after the replica arrived');
is_deeply(table('hostB')->{missing}, [], '... and nothing is missing');
pause(2);
is(scalar(() = slurp("$tmp/hostB.err") =~ /HPS-ISSUE open kind=ips-met host=hostB with=hostA how=returning generation_own=30 generation_with=41 /g), 1, '... one marker line of ips-met');
is(scalar(@{ [ archives_of('hostB') ] }), 1, '... and one archive');
ok(!-e "$d{hostB}{dir}/live.holder", 'hostB: no mark came back');

# --- hostA: the unit runs, the mark stays, the receiver refuses ---------------------------------------------------------------------------
ok(-e "$d{hostA}{dir}/live.holder", 'hostA: the mark of a running unit stays');
like(begin_text('hostA', 41), qr/live\.holder exists/, '... and its receiver refuses');
ok(!-e "$d{hostA}{dir}/archive", '... nothing was archived');
unlike(slurp("$tmp/hostA.err"), qr/an earlier run is there/, '... and the crash-return line was not logged');

# --- hostC: crash return alone ---------------------------------------------------------------------------------------------------------------
ok(wait_for(sub { scalar(grep { /\Asystemctl start / } @{ calls('hostC') }) >= 1 }, 25), 'hostC (alone): started its unit, as it did');
like(slurp("$tmp/hostC.err"), qr/decision: start-alone \(no-router-set\)/, '... by the lone-host rule, after its wait');
is(scalar(grep { /\Aseed / } @{ calls('hostC') }), 0, '... from its srv/ (the replica is older: no seed)');
ok(!-e "$d{hostC}{dir}/archive", '... nothing was archived');
unlike(slurp("$tmp/hostC.err"), qr/an earlier run is there|kind=ips-met/, '... no crash-return line and no issue');
ok(-e "$d{hostC}{dir}/live.holder", '... the mark is the new run\'s');

waitpid($pid{$_}, 0) for sort keys %pid;
my $word = qr/secret|passw|token|credential|psk|private|\bkey\b/i;
unlike(join("\n", grep { /holder mark|no replica has been received/ } split /\n/, slurp("$tmp/hostB.err")), $word, 'the new log lines hold none of the withheld words');
unlike(table('hostB')->{missing_why}{replica} // '', $word, '... nor the plain line');

done_testing;
