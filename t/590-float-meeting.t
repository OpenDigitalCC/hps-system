#!/usr/bin/env perl
# The meeting of two active instances and the returning instance (docs/adr/0013-the-boot-server-floats.md, piece 5), five float daemons on loopback.
#   hostA  active, generation 40: wins
#   hostB  active, generation 38: loses; ips_meeting_rule auto, ips_state_keep_archives 2 and two older archives
#   hostC  active, generation 38: loses; ips_meeting_rule person (the service address is the host's own address)
#   hostD  not active, holds an old srv/ (generation 20) and an old replica: a returning instance whose first new replica differs
#   hostE  not active, holds a srv/ and a replica of generation 40 with the same content: nothing is archived
# systemctl, ip, arping, the DHCP probe and the seed are shims; the new replica of the winner is put in place by this test (the push is not
# run here). Waits are bounded and pause; every daemon is bounded by --seconds and ended with TERM.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use POSIX ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Float::Archive;
use HPS::State::Receive;

my $tmp  = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
my $DAEMON = "$ROOT/bootstrap/scripts/hps-ips-float";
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

my $key = 'a1' x 32;
# the state a tree holds at a generation: the same files for the same generation, so that two trees at one generation hold one content
sub fill_tree {
    my ($tree, $gen, %x) = @_;
    spit("$tree/hps-config/GENERATION", "$gen\n");
    spit("$tree/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$tree/hps-config/float.key", "$key\n", 0600);
    my $cdb = "$tree/hps-config/clusters/lab/cluster.db";
    spit("$cdb/ips_float_takeover_seconds.json", "6\n");
    spit("$cdb/ips_float_beacon_seconds.json", "1\n");
    spit("$cdb/$_.json", "$x{cluster}{$_}\n") for sort keys %{ $x{cluster} // {} };
    spit("$tree/hps-config/clusters/lab/hosts/h$gen.db/HOSTNAME.json", "\"h$gen\"\n");
    spit("$tree/ctrl-exec/conf/c.conf", "same\n");
    spit("$tree/$_", $x{files}{$_}) for sort keys %{ $x{files} // {} };
}
sub seal {
    my ($rep, $gen) = @_;
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, $gen, 'winner', HPS::State::Receive::utc_now()));
}
# a replica of the state at $gen, current
sub put_replica {
    my ($dir, $gen) = @_;
    my $rep = "$dir/replica/gen-$gen";
    fill_tree($rep, $gen);
    seal($rep, $gen);
    my $l = "$dir/replica/current.new";
    unlink $l;
    symlink("gen-$gen", $l) or die;
    rename($l, "$dir/replica/current") or die;
}

my %d = (
    hostA => { rank => 100, srv => 40 },
    hostB => { rank => 100, srv => 38, replica => 30, cluster => { ips_state_keep_archives => 2 }, holder => 1, haddr => '192.0.2.9/24' },
    hostC => { rank => 100, srv => 38, replica => 30, cluster => { ips_meeting_rule => '"person"' }, holder => 1, haddr => '192.0.2.5/24' },
    hostD => { rank => 100, srv => 20, replica => 10, haddr => '192.0.2.11/24' },
    hostE => { rank => 100, srv => 40, replica => 40, haddr => '192.0.2.12/24' },
);
make_path("$tmp/shim");
for my $h (sort keys %d) {
    my $dir = "$tmp/$h";
    $d{$h}{dir} = $dir;
    $d{$h}{port} = free_port();
    my $active = $h =~ /\A host[ABC] \z/x ? 1 : 0;
    fill_tree("$dir/srv", $d{$h}{srv}, cluster => $d{$h}{cluster});
    spit("$dir/srv/hps-resources/set-a/big.bin", "RESOURCES$h" x 100);
    put_replica($dir, $d{$h}{replica}) if $d{$h}{replica};
    if ($active) {
        spit("$dir/live.holder", "host=$h\nboot_id=x\ngeneration=$d{$h}{srv}\nsince=2026-12-10T10:00:00Z\n");
        spit("$tmp/$h.unit", '');
        spit("$dir/ips.env", "IMAGE=hps-ips:1\nIFACE=br-test\nADDRESS=192.0.2.5/24\nHOST=$h\n");
    }
    spit("$tmp/$h.conf", "IPS_FLOAT=on\nHOST_ADDRESS=" . ($d{$h}{haddr} // '192.0.2.9/24') . "\n");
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
    spit("$tmp/shim/seed-$h", "#!/bin/sh\necho \"seed \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/guard-$h", "#!/bin/sh\necho \"guard \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/arping-$h", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$h.calls\nexit 1\n", 0755);
    spit("$tmp/shim/ip-$h", "#!/bin/sh\necho \"ip \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/$h.calls", '');
}
# two archives hostB made earlier (the oldest must go: it keeps 2). Their winner generation (99) is above any replica here, so the daemon never writes
# their difference reports: it writes those of the pending archives one by one, newest first, every 5 seconds, so with a lower number the report of
# gen2 appeared a few seconds after the newest one's and the reader check "diff no" depended on how fast the test ran.
for my $a (['20250101T000000Z-gen1', 1], ['20250102T000000Z-gen2', 2]) {
    spit("$d{hostB}{dir}/archive/$a->[0]/hps-config/GENERATION", "$a->[1]\n");
    spit("$d{hostB}{dir}/archive/$a->[0].meta", "host=hostB\ngeneration=$a->[1]\nwinner=hostA\nwinner_generation=99\nhow=meeting\nrule=auto\narchived=2025-01-01T00:00:00Z\nsize=2\nresources=none\n");
}
my $res_inode = (stat "$d{hostB}{dir}/srv/hps-resources/set-a/big.bin")[1];

sub start_daemon {
    my ($h, $seconds) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$h.err");
        open(STDOUT, '>', "$tmp/$h.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_IP => "$tmp/shim/ip-$h", HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', $seconds, '--state', $d{$h}{dir}, '--table', "$tmp/$h.json", '--host', $h, '--bridge', 'br-test',
            '--rank', $d{$h}{rank}, '--conf', "$tmp/$h.conf", '--listen', "127.0.0.1:$d{$h}{port}",
            map({ ('--send', "127.0.0.1:$d{$_}{port}") } grep { $_ ne $h } sort keys %d)) or exit 127;
    }
    return $pid;
}
my %pid = map { $_ => start_daemon($_, 45) } sort keys %d;

sub archives_of { my ($h) = @_; return grep { $_->{ours} } HPS::Float::Archive::list($d{$h}{dir}) }
# the losers archive their srv/ once the unit has stopped
ok(wait_for(sub { scalar(grep { $_->{name} =~ m{-gen38\z} } archives_of('hostB')) >= 1 && scalar(archives_of('hostC')) >= 1 }, 20), 'both losers archived their srv/');

sub calls { my ($h) = @_; return [ grep { length } split /\n/, slurp("$tmp/$h.calls") ] }

# --- hostB: the loser with the rule auto ------------------------------------------------------------------------------------------
my ($newest) = reverse archives_of('hostB');
like($newest->{name}, qr/\A\d{8}T\d{6}Z-gen38\z/, 'hostB: the archive is named <UTC time>-gen<N>, N its own generation');
ok(-f "$d{hostB}{dir}/archive/$newest->{name}/hps-config/GENERATION", '... and holds its srv/');
is(slurp("$d{hostB}{dir}/archive/$newest->{name}/hps-config/GENERATION"), "38\n", '... at generation 38');
ok(!-e "$d{hostB}{dir}/srv/hps-config", 'hostB: srv/ holds no state any more');
is((stat "$d{hostB}{dir}/srv/hps-resources/set-a/big.bin")[1], $res_inode, '... the resources were moved back into srv/hps-resources, not copied and not archived');
ok(!-e "$d{hostB}{dir}/archive/$newest->{name}/hps-resources", '... the archive holds none');
my $meta = HPS::Float::Archive::meta_read("$d{hostB}{dir}/archive/$newest->{name}.meta");
is($meta->{host}, 'hostB', 'hostB: the .meta names the host');
is("$meta->{generation} $meta->{winner} $meta->{winner_generation} $meta->{how} $meta->{rule}", '38 hostA 40 meeting auto', '... both generations, the winner, what it was and the rule');
ok(!-e "$d{hostB}{dir}/archive/20250101T000000Z-gen1" && !-e "$d{hostB}{dir}/archive/20250101T000000Z-gen1.meta", 'hostB: the oldest archive beyond ips_state_keep_archives=2 was removed');
ok(-d "$d{hostB}{dir}/archive/20250102T000000Z-gen2", '... the next one is kept');
like(slurp("$tmp/hostB.err"), qr/ips-met: another active boot server \(met-active host=hostA generation=40\) beats this one/, 'hostB logged the meeting');
like(slurp("$tmp/hostB.err"), qr/^\[hps-ips-float\] HPS-ISSUE open kind=ips-met host=hostB with=hostA how=meeting generation_own=38 generation_with=40 archive=\Q$d{hostB}{dir}\E\/archive\/\Q$newest->{name}\E severity=warning$/m,
    '... one marker line of the issue ips-met that names the archive path');
is(scalar(() = slurp("$tmp/hostB.err") =~ /HPS-ISSUE open kind=ips-met/g), 1, '... once');
ok(scalar(grep { $_ eq 'ip addr del 192.0.2.5/24 dev br-test' } @{ calls('hostB') }), 'hostB removed the service address from the bridge (it differs from the host\'s own 192.0.2.9)');
my @cb = @{ calls('hostB') };
my ($si) = grep { $cb[$_] =~ /\Asystemctl stop / } 0 .. $#cb;
my ($ai) = grep { $cb[$_] =~ /\Aip addr del / } 0 .. $#cb;
ok(defined $si && defined $ai && $si < $ai, '... after the unit was stopped');
ok(!-e "$d{hostB}{dir}/float.hold", 'hostB with the rule auto: no hold mark');

# --- hostC: the rule person; its service address is its own address ----------------------------------------------------------------------
my ($cn) = reverse archives_of('hostC');
ok($cn, 'hostC archived its srv/ as well');
ok(-e "$d{hostC}{dir}/float.hold", 'hostC with ips_meeting_rule=person: the hold mark is made');
is(HPS::Float::Archive::meta_read("$d{hostC}{dir}/archive/$cn->{name}.meta")->{rule}, 'person', '... and the .meta records the rule');
is(scalar(grep { /\Aip addr del / } @{ calls('hostC') }), 0, 'hostC: the service address is the host\'s own address: none was removed');
like(slurp("$tmp/hostC.err"), qr/is the host's own address: kept on br-test/, '... and the log says so');
like(slurp("$tmp/hostC.err"), qr/the hold mark \Q$d{hostC}{dir}\E\/float\.hold is made \(ips_meeting_rule=person\)/, 'hostC logged the hold');

# --- the winner and the one that was not touched ------------------------------------------------------------------------------------------
is(scalar(grep { /\Asystemctl stop / } @{ calls('hostA') }), 0, 'hostA kept serving: its unit was not stopped');
ok(!-e "$d{hostA}{dir}/archive", '... and it archived nothing');
unlike(slurp("$tmp/hostA.err"), qr/kind=ips-met/, '... and raised no ips-met');

# --- the winner's push arrives: the replicas become generation 40 -----------------------------------------------------------------------------
# hostD and hostE already hold srv/ from an earlier time: hostD has an old replica, hostE one equal to its srv/
ok(!-e "$d{hostB}{dir}/archive/$newest->{name}.diff", 'before the replica of the winner arrives there is no report');
like(slurp("$tmp/hostE.err"), qr/a srv\/ of generation 40 is held and this instance is not active/, 'hostE and hostD noted that they hold a srv/ and are not active');
put_replica($d{$_}{dir}, 41) for qw(hostB hostC hostD);    # the winner's state is at 41 by now
# hostE's replica did not change and equals its srv/: the daemon finds that out as soon as it hears the winner
ok(wait_for(sub { -e "$d{hostB}{dir}/archive/$newest->{name}.diff" && -e "$d{hostC}{dir}/archive/$cn->{name}.diff" }, 20), 'the reports of hostB and hostC are written once the winner\'s replica is there');
my $diff = slurp("$d{hostB}{dir}/archive/$newest->{name}.diff");
like($diff, qr/^only-archive hps-config\/clusters\/lab\/hosts\/h38\.db\/HOSTNAME\.json$/m, 'the report names a file that exists only in the archive');
like($diff, qr/^only-replica hps-config\/clusters\/lab\/hosts\/h41\.db\/HOSTNAME\.json$/m, '... a file only in the replica');
like($diff, qr/^differ hps-config\/GENERATION$/m, '... and one that differs');
unlike($diff, qr/RESOURCES|same\n|\Q$key\E/, '... and holds no content');
like(slurp("$tmp/hostB.err"), qr/difference report \S+\.diff: only-archive=\d+ only-replica=\d+ differ=\d+/, 'hostB logged the report');

# --- the returning instance ---------------------------------------------------------------------------------------------------------------
ok(wait_for(sub { scalar(archives_of('hostD')) >= 1 }, 20), 'hostD (a returning instance) archived its old srv/ when the first new replica came');
my ($dn) = archives_of('hostD');
like($dn->{name}, qr/-gen20\z/, '... named for its own generation');
my $dm = HPS::Float::Archive::meta_read("$d{hostD}{dir}/archive/$dn->{name}.meta");
is("$dm->{how} $dm->{winner} $dm->{winner_generation}", 'returning hostA 41', '... the .meta says it came back, who the winner is and the replica\'s generation');
ok(wait_for(sub { -e "$d{hostD}{dir}/archive/$dn->{name}.diff" }, 10), '... with a report of what differs');
like(slurp("$tmp/hostD.err"), qr/^\[hps-ips-float\] HPS-ISSUE open kind=ips-met host=hostD with=hostA how=returning generation_own=20 generation_with=41 archive=\Q$d{hostD}{dir}\E\/archive\/\Q$dn->{name}\E severity=warning$/m,
    '... and one marker line of ips-met');
is(scalar(grep { /\Aip addr del / } @{ calls('hostD') }), 0, 'hostD never held the address: none is removed');
ok(!-e "$d{hostD}{dir}/float.hold", '... and a returning instance is not held');

pause(2);    # hostE has had every chance to act
ok(!-e "$d{hostE}{dir}/archive", 'hostE: equal generation and equal content: nothing is archived');
like(slurp("$tmp/hostE.err"), qr/returning instance: srv\/ \(generation 40\) holds what the replica holds: nothing is archived/, '... and it says so');
unlike(slurp("$tmp/hostE.err"), qr/kind=ips-met/, '... and raises no issue');
ok(-f "$d{hostE}{dir}/srv/hps-config/GENERATION", '... its srv/ is as it was');

# --- the reader ----------------------------------------------------------------------------------------------------------------------------------
{
    local $ENV{HPS_FLOAT_TABLE} = "$tmp/hostB.json";
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/shim/systemctl-hostB";
    open(my $p, '-|', "$ROOT/bootstrap/scripts/ips-float") or die;
    local $/;
    my $out = <$p>;
    close $p;
    like($out, qr/^float: archives 2$/m, 'ips-float lists the archives: the one kept and the new one');
    like($out, qr/^float: archive 20250102T000000Z-gen2 generation 2 size 2 diff no$/m, '... each with its generation, size and whether a report exists');
    like($out, qr/^float: archive \Q$newest->{name}\E generation 38 size \d+ diff yes$/m, '... the newest has its report');
    like($out, qr/^float: role warm$/m, 'hostB is warm now');
    open(my $pj, '-|', "$ROOT/bootstrap/scripts/ips-float", '--json') or die;
    my $json = <$pj>;
    close $pj;
    like($json, qr/"archives" : \[/, '--json has the archives');
}
{
    local $ENV{HPS_FLOAT_TABLE} = "$tmp/hostC.json";
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/shim/systemctl-hostC";
    open(my $p, '-|', "$ROOT/bootstrap/scripts/ips-float") or die;
    local $/;
    my $out = <$p>;
    close $p;
    like($out, qr/^float: role held$/m, 'hostC is held (the person rule)');
    like($out, qr/^float: switch on   hold yes$/m, '... and says so');
}

kill 'TERM', $pid{$_} for keys %pid;
for my $h (sort keys %pid) {
    my $end = time + 10;
    my $w = 0;
    while (time < $end) { $w = waitpid($pid{$h}, POSIX::WNOHANG()); last if $w == $pid{$h}; pause(0.2) }
    kill 'KILL', $pid{$h} if $w != $pid{$h};
}
unlike(slurp("$tmp/$_.err"), qr/\Q$key\E/, "no key in the log of $_") for sort keys %d;

done_testing;
