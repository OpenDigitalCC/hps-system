#!/usr/bin/env perl
# The planned move of the floating boot server (docs/adr/0013-the-boot-server-floats.md, "The person's verbs"; docs/BOOTSTRAP.md, "The planned move").
#   1. the signed grant (HPS::Float::grant_make, grant_check) and the mark float.moving
#   2. the decision: a grant takes over at once, with no probe, no wait and no election; the mark holds the old instance
#   3. hps-bootstrap ips-float HOST --move (HPS::Float::Move through HPS::Bootstrap::Deploy): the plan, the refusals, the order of the calls, the
#      thaw of what it froze when a step fails, the last call
#   4. two daemons on loopback with shims: the old active host (the real bootstrap-ips-move --stop-active) and the warm one (the real --grant): the warm
#      one takes over with no probe, the old one is not started again, the marker ips-moved, the thaw through the container, the old srv/ archived
# Every wait is bounded; nothing runs a service.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(decode_json);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Freeze;
use HPS::Generation;
use HPS::Registry;
use HPS::State::Receive;
use HPS::Bootstrap::Deploy;

my $tmp = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
my $key = 'a1' x 32;
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }

# --- 1. the grant ------------------------------------------------------------------------------------------------------------------
my $T0 = 1_000_000;
my $g = HPS::Float::grant_make($key, host => 'b', from => 'a', generation => 40);
is_deeply([ sort keys %$g ], [qw(from generation host mac nonce)], 'a grant holds host, from, generation, nonce and a MAC');
like($g->{mac}, qr/\A[0-9a-f]{64}\z/, '... the MAC is HMAC-SHA256 in hex');
unlike(join(' ', %$g), qr/\Q$key\E/, '... and the key is not in it');
my %st = (%$g, until => $T0 + 120);
is_deeply([ HPS::Float::grant_check(\%st, key => $key, host => 'b', now => $T0) ], [1], 'a grant for this host, signed under the key, not expired: accepted');
is_deeply([ HPS::Float::grant_check(\%st, key => $key, host => 'b', now => $T0 + 119) ], [1], '... until the second before it runs out');
like((HPS::Float::grant_check(\%st, key => $key, host => 'b', now => $T0 + 120))[1], qr/expired/, '... and not at the end of the 120 seconds');
like((HPS::Float::grant_check(\%st, key => $key, host => 'c', now => $T0))[1], qr/is for b/, 'a grant for another host: refused');
like((HPS::Float::grant_check({ %st, generation => 41 }, key => $key, host => 'b', now => $T0))[1], qr/wrong MAC/, 'a changed generation: wrong MAC');
like((HPS::Float::grant_check({ %st, from => 'z' }, key => $key, host => 'b', now => $T0))[1], qr/wrong MAC/, 'a changed from: wrong MAC');
like((HPS::Float::grant_check(\%st, key => 'b2' x 32, host => 'b', now => $T0))[1], qr/wrong MAC/, 'another key: wrong MAC');
like((HPS::Float::grant_check({ %st, mac => 'zz' }, key => $key, host => 'b', now => $T0))[1], qr/malformed/, 'a MAC that is not 64 hex digits: malformed');
like((HPS::Float::grant_check({ map { $_ => $st{$_} } grep { $_ ne 'nonce' } keys %st }, key => $key, host => 'b', now => $T0))[1], qr/no nonce/, 'a field missing: named');
like((HPS::Float::grant_check(\%st, host => 'b', now => $T0))[1], qr/no key/, 'no key: nothing can be checked');
is((HPS::Float::grant_check(undef))[0], 0, 'no grant: not accepted');
spit("$tmp/g/float.grant", "host=b\nfrom=a\ngeneration=40\nnonce=$g->{nonce}\nmac=$g->{mac}\nuntil=" . ($T0 + 120) . "\n");
is_deeply(HPS::Float::grant_read("$tmp/g"), \%st, 'grant_read reads the file the layer script stores');
is(HPS::Float::moving_since("$tmp/g"), undef, 'no mark: not moving');
spit("$tmp/g/float.moving", "since=$T0\nby=bootstrap-ips-move\n");
is(HPS::Float::moving_since("$tmp/g"), $T0, 'the mark names the time');

# --- 2. the decision ---------------------------------------------------------------------------------------------------------------------
sub own { return { host => 'b', rank => 100, role => 'warm', generation => 40, ready => 'yes', has_key => 1, replica_ok => 1, srv_ok => 0, replica_generation => 40, srv_generation => 0, @_ } }
sub peer { my ($h, $r, %o) = @_; return { host => $h, role => $r, generation => 40, rank => 100, ready => 'yes', heard => $T0, boot_id => 'x', %o } }
sub set { return { switch => 'on', held => 0, moving => 0, beacon => 2, takeover_seconds => 20, lone_wait_seconds => 120, election_wait => 10, router => '192.0.2.1', others => 1, @_ } }
sub dec { my ($now, $own, $peers, $s, %x) = @_; return HPS::Float::decide(own => $own, peers => $peers, now => $now, settings => $s, mem => ($x{mem} // HPS::Float::new_mem($T0)), grant => $x{grant}) }
my $grant = { from => 'a', generation => 40 };
my $r = dec($T0 + 3, own(), [ peer('a', 'warm', heard => $T0 + 2) ], set(), grant => $grant);
is($r->{action}, 'takeover', 'a grant and no active beacon: takeover');
like($r->{reason}, qr/\Agrant from=a generation=40\z/, '... the reason names the grant');
ok($r->{move} && $r->{seed}, '... marked as a move, with the seed');
is($r->{from}, 'a', '... from the host the grant names');
is($r->{election}{winner}, 'b', '... and no election was needed');
$r = dec($T0 + 3, own(), [], set(), grant => $grant);
is($r->{action}, 'takeover', 'no peer heard at all: the grant still takes over (the active one is stopping)');
$r = dec($T0 + 3, own(), [ peer('a', 'active', heard => $T0 + 1) ], set(), grant => $grant);
is($r->{action}, 'wait', 'the old active one still beacons active (2 s ago): wait');
like($r->{reason}, qr/\Agrant-waiting-for-active host=a\z/, '... for it');
$r = dec($T0 + 3, own(), [ peer('a', 'starting', heard => $T0 + 1) ], set(), grant => $grant);
is($r->{action}, 'wait', 'a starting beacon: wait');
$r = dec($T0 + 12, own(), [ peer('a', 'active', heard => $T0 + 3) ], set(), grant => $grant);
is($r->{action}, 'takeover', 'its last active beacon is 9 seconds old (the window is 3 intervals + 1 = 7): takeover, no 20 second wait');
$r = dec($T0 + 3, own(replica_generation => 39, generation => 39), [], set(), grant => $grant);
like($r->{reason}, qr/\Agrant-generation-mismatch replica=39 grant=40\z/, 'a replica of another generation than the grant names: wait');
is($r->{action}, 'wait', '... wait');
$r = dec($T0 + 3, own(replica_ok => 0), [], set(), grant => $grant);
is($r->{reason}, 'no-state', 'no replica and no srv: held, whatever the grant');
$r = dec($T0 + 3, own(replica_ok => 0, srv_ok => 1, srv_generation => 40), [], set(), grant => $grant);
is($r->{reason}, 'grant-no-replica', 'only an srv/: the grant needs the replica');
$r = dec($T0 + 3, own(), [], set(held => 1), grant => $grant);
is($r->{action}, 'held', 'the hold mark beats a grant');
$r = dec($T0 + 3, own(), [], set(switch => 'off'), grant => $grant);
is($r->{action}, 'stay-warm', 'the switch off beats a grant');
$r = dec($T0 + 3, own(), [], set(), grant => undef);
isnt($r->{action}, 'takeover', 'with no grant the rules are those of the takeover wait (20 s, a probe): no takeover at 3 s');
# the mark
$r = dec($T0 + 9999, own(), [], set(moving => 1, others => 0));
is($r->{action}, 'held', 'the mark float.moving: held, even for a host that would start alone');
is($r->{reason}, 'moving', '... for that reason');
$r = dec($T0 + 9999, own(role => 'active'), [], set(moving => 1));
is($r->{action}, 'stay-active', 'the mark does not stop an instance that still serves');
$r = dec($T0 + 9999, own(), [ peer('a', 'warm', heard => $T0 + 9990) ], set(moving => 1), mem => HPS::Float::new_mem($T0));
is($r->{reason}, 'moving', 'a moving instance never joins an election');

# --- 3. the verb: HPS::Float::Move through Deploy::ips_float(move => 1) ----------------------------------------------------------------------
my $sroot = "$tmp/root";
my $cfg = "$sroot/hps-config";
spit("$cfg/GENERATION", "40\n");
spit("$cfg/float.key", "$key\n", 0600);
make_path("$cfg/clusters/lab/cluster.db", "$cfg/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $cfg, system_registry => "$cfg/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
our %mac = (hostA => '525400000011', hostB => '525400000012', hostC => '525400000013');
for my $n (sort keys %mac) {
    $reg->host_set($mac{$n}, TYPE => 'BSL');
    $reg->host_set($mac{$n}, HOSTNAME => $n);
    $reg->host_set($mac{$n}, ctrl_exec_paired_at => 1799999000);
}
# hostB is a float instance (ips-float HOST --enable --apply wrote ips_float on); hostC is a paired layer host that is not one
$reg->host_set($mac{hostB}, ips_float => 'on');
$reg->cluster_set('lab', 'ips_active_host', 'hostA');

my @ev;
our (%REP, $GRANT_RC, $STOP_RC, $STOP_SLEEP, $STALE);
sub current_gen { return HPS::Generation::current($cfg) }
sub good_report {
    my ($name) = @_;
    return { known => JSON::PP::true, stale => JSON::PP::false, role => 'warm', ready => 'yes', held => 'no', moving => 'no', switch => 'on', interval => 2,
        generation => defined $STALE ? $STALE : current_gen(), missing => [], peers => [ { host => 'hostA', role => 'active', age => 1, generation => 40 } ], %{ $REP{$name} // {} } };
}
{
    package FakeRunner;
    sub new { return bless {}, shift }
    sub call {
        my ($s, %c) = @_;
        my %byMac = reverse %main::mac;
        my $name = $byMac{ $c{mac} };
        push @ev, "call $name $c{script} @{ $c{args} }";
        if ($c{script} eq 'ips-float') { return { rc => 0, stdout => JSON::PP->new->encode(main::good_report($name)), stderr => '' } }
        if ($c{script} eq 'bootstrap-ips-move') {
            if ($c{args}[0] eq '--stop-active') { sleep($main::STOP_SLEEP) if $main::STOP_SLEEP; return { rc => $main::STOP_RC // 0, stdout => "IPS-MOVE stop-active\n", stderr => '' } }
            return { rc => $main::GRANT_RC // 0, stdout => "IPS-MOVE grant\n", stderr => '' };
        }
        die "unexpected script $c{script}";
    }
}
my $push_rc = 1;
my $push = sub {
    my ($names) = @_;
    push @ev, "push @$names";
    my $gen = current_gen();
    return { ok => 0, results => [ { name => $names->[0], state => 'failed', text => 'refused' } ], text => 'a target does not hold the generation' } unless $push_rc;
    return { ok => 1, generation => $gen, results => [ { name => $names->[0], state => 'sent', generation => $gen, text => 'sent' } ], text => 'every target holds the generation' };
};
sub move {
    my (%o) = @_;
    @ev = ();
    my $dep = HPS::Bootstrap::Deploy->new(registry => $reg, runner => FakeRunner->new, resources => "$tmp/none",
        move_opts => { root => $sroot, out => sub { push @ev, "out $_[0]" }, sleep => sub { push @ev, "sleep $_[0]" }, push => $push, stop_bound => 1, %{ delete $o{opts} // {} } });
    my $res = eval { $dep->ips_float(host => ($o{host} // 'hostB'), move => 1, %o) };
    return ($res, $@);
}
sub refused_with { my ($why, $re, %o) = @_; my ($res, $e) = move(%o); ok(!$res && ref $e eq 'HASH' && $e->{code} == 3 && $e->{msg} =~ $re, "refused: $why") or diag(ref $e ? $e->{msg} : $e); is(scalar(grep { /\Apush|FREEZE/ } @ev), 0, '... before anything was done') }
sub text { return join "\n", map { s/\Aout //r } grep { /\Aout / } @ev }

# the dry run
my ($res, $e) = move();
is($res && $res->{rc}, 0, 'a dry run is answered');
my $plan = text();
my $G0 = current_gen();
like($plan, qr/the boot server moves from hostA \(this one\) to hostB, which is warm and ready and hears hostA; the state is at generation $G0\b/, '... it prints the plan: from, to, generation');
like($plan, qr/1\. the state is frozen \(hps-state freeze --reason move\)/, '... the freeze');
like($plan, qr/2\. the state is pushed to hostB and the call waits until hostB reports/, '... the push and the wait');
like($plan, qr/3\. a signed grant is given to hostB .* runs out in 120 seconds/, '... the grant');
like($plan, qr/4\. the layer host hostA is asked to stop hps-ips\.service .* the last call and it ends this boot server/, '... the stop, the last call');
like($plan, qr/5\. the float daemon of hostB .* takes over at once \(bootstrap-ips-seed --takeover\), starts the container frozen and thaws/, '... the takeover and the thaw');
like($plan, qr/6\. hostA becomes warm; .* archived/, '... the old host');
like($plan, qr/DRY RUN nothing was changed/, '... and says it changed nothing');
is(join('|', grep { /\Acall/ } @ev), "call hostB ips-float --json", '... the only call is the read of the float report of hostB');
ok(!HPS::Freeze::info($cfg), '... nothing was frozen');
is(current_gen(), $G0, '... and the generation is as it was');

# the refusals
refused_with('the host that runs the boot server', qr/hostA is the layer host this boot server runs on/, host => 'hostA');
{
    # the registry refuses an unknown name first
    my ($r3, $e3) = move(host => 'nobody');
    ok(!$r3 && ref $e3 eq 'HASH' && $e3->{code} == 4, 'a host that is not in the registry: refused (exit 4)');
}
refused_with('a state target that is not a float instance (ips_float unset)', qr/hostC is not a float instance of this cluster \(the host key ips_float is not on: hps-bootstrap ips-float hostC --enable --apply/, host => 'hostC', apply => 1);
$reg->host_set($mac{hostC}, ips_float => 'off');
refused_with('a state target with ips_float off', qr/hostC is not a float instance of this cluster/, host => 'hostC', apply => 1);
$reg->host_unset($mac{hostC}, 'ips_float');
local %REP = (hostB => { role => 'active' });
refused_with('an active instance', qr/hostB is active, not warm/, apply => 1);
local %REP = (hostB => { role => 'held' });
refused_with('a held role', qr/hostB is held, not warm/, apply => 1);
local %REP = (hostB => { ready => 'no', missing => [ { item => 'resources', why => 'no complete delivery is recorded' } ] });
refused_with('not ready', qr/hostB is not ready \(resources: no complete delivery is recorded\)/, apply => 1);
local %REP = (hostB => { held => 'yes' });
refused_with('the hold mark', qr/hostB is held \(hps-bootstrap ips-float hostB --release/, apply => 1);
local %REP = (hostB => { moving => 'yes' });
refused_with('moving', qr/hostB is moving away/, apply => 1);
local %REP = (hostB => { switch => 'off' });
refused_with('the switch off', qr/IPS_FLOAT is off on hostB/, apply => 1);
local %REP = (hostB => { peers => [] });
refused_with('an active instance it does not hear', qr/hostB does not hear the active instance on hostA/, apply => 1);
local %REP = (hostB => { peers => [ { host => 'hostA', role => 'active', age => 30 } ] });
refused_with('an active beacon that is old', qr/does not hear the active instance/, apply => 1);
local %REP = (hostB => { known => JSON::PP::false });
refused_with('a daemon with no table', qr/has written no table/, apply => 1);
local %REP = (hostB => { stale => JSON::PP::true });
refused_with('a stale table', qr/is stale: it is not running/, apply => 1);
local %REP = ();
spit("$cfg/FREEZE", "since=1\nby=person\nreason=maintenance\n");
refused_with('a freeze that is a person\'s', qr/frozen since .*reason maintenance\): a freeze that is not a move is a person's/, apply => 1);
unlink "$cfg/FREEZE";
$reg->cluster_set('lab', 'ips_active_host', '');
refused_with('no ips_active_host', qr/does not know which layer host it runs on/, apply => 1);
$reg->cluster_set('lab', 'ips_active_host', 'hostA');
rename("$cfg/float.key", "$cfg/float.key.hold");
refused_with('no float key', qr/float key of this boot server cannot be read/, apply => 1);
rename("$cfg/float.key.hold", "$cfg/float.key");
make_path("$cfg/clusters/lab/hosts");

# the move, applied
$G0 = current_gen();
($res, $e) = move(apply => 1);
is($res && $res->{rc}, 0, 'apply: the move is answered, exit 0') or diag($e);
my @calls = grep { /\A(?:call hostB bootstrap|call hostA bootstrap|push|out move: next)/ } @ev;
my $G1 = $G0 + 1;
is(current_gen(), $G1, 'the freeze moved the generation once');
my $fz = HPS::Freeze::info($cfg);
is($fz && $fz->{reason}, 'move', 'the state is frozen with the reason move');
my $ixf = (grep { $ev[$_] =~ /\Aout move: frozen since/ } 0 .. $#ev)[0];
my $ixp = (grep { $ev[$_] eq 'push hostB' } 0 .. $#ev)[0];
my $ixc = (grep { $ev[$_] =~ /\Acall hostB ips-float --json/ && $_ > ($ixp // 0) } 0 .. $#ev)[0];
my $ixg = (grep { $ev[$_] =~ /\Acall hostB bootstrap-ips-move --grant/ } 0 .. $#ev)[0];
my $ixn = (grep { $ev[$_] =~ /\Aout move: next, hostA is asked to stop/ } 0 .. $#ev)[0];
my $ixk = (grep { $ev[$_] =~ /\Aout move: check with: hps-bootstrap ips-float hostB/ } 0 .. $#ev)[0];
my $ixs = (grep { $ev[$_] =~ /\Acall hostA bootstrap-ips-move --stop-active --apply\z/ } 0 .. $#ev)[0];
ok(defined $ixf && defined $ixp && defined $ixc && defined $ixg && defined $ixn && defined $ixk && defined $ixs, 'every step happened');
ok($ixf < $ixp && $ixp < $ixc && $ixc < $ixg && $ixg < $ixn && $ixn < $ixs && $ixk < $ixs, 'in this order: freeze, push, confirm, grant, what will happen and how to check, stop');
is(scalar(grep { /\Acall/ } @ev[ $ixs + 1 .. $#ev ]), 0, 'the stop call is the last call: nothing is called after it');
like($ev[$ixg], qr/\Acall hostB bootstrap-ips-move --grant --from hostA --generation $G1 --nonce ([0-9a-f]{32}) --mac ([0-9a-f]{64}) --apply\z/, 'the grant is given to hostB, naming hostA and the frozen generation');
my ($nonce, $mac) = $ev[$ixg] =~ /--nonce (\S+) --mac (\S+)/;
is_deeply([ HPS::Float::grant_check({ host => 'hostB', from => 'hostA', generation => $G1, nonce => $nonce, mac => $mac, until => time + 100 }, key => $key, host => 'hostB') ], [1],
    '... and it is signed under the float key for hostB');
like(text(), qr/check with: hps-bootstrap ips-float hostB/, 'the output says how to check');
like(text(), qr/That ends this boot server and this session/, '... and what will happen');
unlink "$cfg/FREEZE";
HPS::Generation::bump($cfg);

# a move that was frozen already for a move (an earlier try) goes on
spit("$cfg/FREEZE", "since=1\nby=person\nreason=move\n");
($res, $e) = move(apply => 1);
is($res && $res->{rc}, 0, 'a state already frozen for a move: the move goes on');
like(text(), qr/frozen for a move already/, '... and says so');
unlink "$cfg/FREEZE";

# a push that never confirms: thawed again, nothing stopped
my $gen0 = current_gen();
$push_rc = 0;
($res, $e) = move(apply => 1);
ok(!$res && ref $e eq 'HASH' && $e->{code} == 1, 'a push that hostB does not take: the move fails (exit 1)');
like($e->{msg} // '', qr/did not take the generation \d+ in 5 tries/, '... naming it');
is(scalar(grep { $_ eq 'push hostB' } @ev), 5, '... after 5 tries');
is(scalar(grep { /\Asleep 3\z/ } @ev), 4, '... with a pause between them');
ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
is(scalar(grep { /\Acall .* bootstrap-ips-move/ } @ev), 0, '... no grant and no stop call');
like(text(), qr/the state is thawed again \(thawed\): nothing was moved/, '... and it says so');
$push_rc = 1;
HPS::Generation::bump($cfg);

# a target that does not report the generation
$STALE = 1;
($res, $e) = move(apply => 1);
ok(!$res && $e->{msg} =~ /does not report generation \d+ as a warm, ready instance \(generation 1, role warm, ready yes\)/, 'a target that reports another generation: the move fails');
is(scalar(grep { /\Asleep 3\z/ } @ev), 9, '... after 10 looks with a pause between them');
ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
is(scalar(grep { /\Acall .* bootstrap-ips-move/ } @ev), 0, '... no grant and no stop call');
undef $STALE;

# a grant that hostB refuses
$GRANT_RC = 3;
($res, $e) = move(apply => 1);
ok(!$res && $e->{msg} =~ /the grant could not be given to hostB \(exit 3\)/, 'a grant that is refused: the move fails');
ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
is(scalar(grep { /\Acall .*--stop-active/ } @ev), 0, '... and the stop call is not made');
$GRANT_RC = 0;

# a stop call that takes longer than the bound: no failure, the state stays frozen
$STOP_SLEEP = 3;
($res, $e) = move(apply => 1);
is($res && $res->{rc}, 0, 'a stop call that does not answer in the bound: not a failure');
like(text(), qr/no answer from the stop call within 1 seconds: the unit is going down/, '... and it says so');
ok(HPS::Freeze::info($cfg), '... the state stays frozen (the new instance thaws it)');
undef $STOP_SLEEP;
unlink "$cfg/FREEZE";
HPS::Generation::bump($cfg);

# a stop call that is refused: nothing is moving, so the state is thawed
$STOP_RC = 3;
($res, $e) = move(apply => 1);
is($res && $res->{rc}, 1, 'a stop call that is refused: exit 1');
like(text(), qr/the stop call was refused \(exit 3\)/, '... and it says so');
ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
undef $STOP_RC;

# the push by a user that cannot read the whole state set (ips-admin through the operator API): the state-push job of the root job runner,
# through bin/hps-state-push-queued, as `hps-state push` is run there. The user is simulated by the "unreadable" hook of HPS::Float::Move.
{
    my $jobs = "$tmp/jobs";
    my $fakeq = "$tmp/fake-push-queued";
    my $qlog = "$tmp/fake-push-queued.log";
    my $qmode = "$tmp/fake-push-queued.mode";
    spit($qmode, "ok\n");
    spit($fakeq, "#!/bin/bash\necho \"\$*\" >> $qlog\nmode=\$(cat $qmode)\ngen=\$(cat $cfg/GENERATION)\n"
        . "case \"\$mode\" in\n"
        . "  ok) echo '{\"ok\":true,\"generation\":'\"\$gen\"',\"results\":[{\"name\":\"hostB\",\"state\":\"sent\",\"generation\":'\"\$gen\"',\"text\":\"sent\"}],\"text\":\"every target holds the generation\"}' ;;\n"
        . "  fail) echo '{\"ok\":false,\"results\":[{\"name\":\"hostB\",\"state\":\"failed\",\"text\":\"refused\"}],\"text\":\"a target does not hold the generation\"}'; exit 1 ;;\n"
        . "  bump1|bump2) n=\${mode#bump}; gen=\$((gen + n)); echo \$gen > $cfg/GENERATION\n"
        . "     echo '{\"ok\":true,\"generation\":'\"\$gen\"',\"results\":[{\"name\":\"hostB\",\"state\":\"sent\",\"generation\":'\"\$gen\"',\"text\":\"sent\"}],\"text\":\"every target holds the generation\"}' ;;\n"
        . "  chase) gen=\$((gen + 1)); echo \$gen > $cfg/GENERATION\n"
        . "     echo '{\"ok\":true,\"generation\":'\"\$gen\"',\"results\":[{\"name\":\"hostB\",\"state\":\"sent\",\"generation\":'\"\$gen\"',\"text\":\"sent\"}],\"text\":\"every target holds the generation\"}'\n"
        . "     echo \$((gen + 1)) > $cfg/GENERATION ;;\n"
        . "  timeout) echo 'hps-state: push: job 1 did not finish within 960s' >&2; exit 124 ;;\n"
        . "esac\n", 0755);
    my %q = (unreadable => sub { 'ctrl-exec/conf/dispatcher.key' }, jobs_dir => $jobs, queued_program => $fakeq, push => undef);

    # the dry run refuses (exit 3, before anything is done) where the apply could not push
    my ($rq, $eq) = move(apply => 0, opts => { %q });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 3 && $eq->{msg} =~ m{cannot read ctrl-exec/conf/dispatcher\.key of the state set and cannot queue the push: the job queue \Q$jobs\E/new is not writable}, 'a user that cannot read the state set and has no job queue: the dry run refuses (exit 3)') or diag(ref $eq ? $eq->{msg} : $eq);
    ok(!HPS::Freeze::info($cfg), '... nothing was frozen');
    ($rq, $eq) = move(apply => 1, opts => { %q });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 3, '... and the apply refuses the same, before the freeze');
    ok(!HPS::Freeze::info($cfg), '... nothing was frozen');
    make_path("$jobs/new");
    ($rq, $eq) = move(apply => 0, opts => { %q, queued_program => "$tmp/no-such-program" });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 3 && $eq->{msg} =~ /program that queues the push is not there/, 'a queue but no program: the dry run refuses (exit 3)');

    # a user that can read it all pushes in this process, as before
    ($rq, $eq) = move(apply => 0, opts => { %q, unreadable => sub { undef } });
    is($rq && $rq->{rc}, 0, 'a user that can read the whole state set: the dry run passes, with no job queue needed');
    unlike(text(), qr/job runner/, '... and the plan does not name the queue');

    # the dry run with the queue
    ($rq, $eq) = move(apply => 0, opts => { %q });
    is($rq && $rq->{rc}, 0, 'a user that cannot read the state set, with a job queue: the dry run passes') or diag($eq);
    like(text(), qr/2\. the state is pushed to hostB .*queued as the state-push job and run by the root job runner/, '... and the plan says who runs the push');

    # the apply: the push goes by hps-state-push-queued --json --target hostB
    unlink $qlog;
    $G0 = current_gen();
    ($rq, $eq) = move(apply => 1, opts => { %q });
    is($rq && $rq->{rc}, 0, 'the apply through the queued push: exit 0') or diag($eq);
    is(slurp($qlog), "--json --target hostB\n", '... the push ran as hps-state-push-queued --json --target hostB, once');
    is(scalar(grep { $_ eq 'push hostB' } @ev), 0, '... and not in this process');
    ok(scalar(grep { /\Acall hostA bootstrap-ips-move --stop-active --apply\z/ } @ev), '... and the move went on to the stop call');
    unlink "$cfg/FREEZE";
    HPS::Generation::bump($cfg);

    # a queued push that fails: tried 5 times, thawed again, nothing moved
    spit($qmode, "fail\n");
    unlink $qlog;
    ($rq, $eq) = move(apply => 1, opts => { %q });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 1 && $eq->{msg} =~ /did not take the generation \d+ in 5 tries: .*a target does not hold the generation/, 'a queued push that fails: the move fails (exit 1)') or diag(ref $eq ? $eq->{msg} : $eq);
    is(scalar(split /\n/, slurp($qlog)), 5, '... after 5 tries');
    ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
    is(scalar(grep { /\Acall .* bootstrap-ips-move/ } @ev), 0, '... no grant and no stop call');
    like(text(), qr/the state is thawed again \(thawed\): nothing was moved/, '... and it says so');
    HPS::Generation::bump($cfg);

    # a queued push whose job does not finish: one try (a retry cannot help), thawed again
    spit($qmode, "timeout\n");
    unlink $qlog;
    ($rq, $eq) = move(apply => 1, opts => { %q });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 1 && $eq->{msg} =~ /did not take the generation \d+ in 1 try: .*exit 124: hps-state: push: job 1 did not finish/, 'a push job that does not finish: the move fails (exit 1)') or diag(ref $eq ? $eq->{msg} : $eq);
    is(scalar(split /\n/, slurp($qlog)), 1, '... after one try');
    ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
    HPS::Generation::bump($cfg);

    # the failure line separates the answer's text from the line of each target
    spit($qmode, "fail\n");
    ($rq, $eq) = move(apply => 1, opts => { %q });
    like($eq->{msg} // '', qr/a target does not hold the generation; hostB: failed: refused\z/, 'the failure line has a separator between the text and the target line');
    HPS::Generation::bump($cfg);

    # a push that moves the generation (the job counts what ctrl-exec wrote): the generation it delivered is the one the move carries
    for my $n (1, 2) {
        spit($qmode, "bump$n\n");
        unlink $qlog;
        $G0 = current_gen();
        ($rq, $eq) = move(apply => 1, opts => { %q });
        is($rq && $rq->{rc}, 0, "a push that moves the generation by $n: the move goes through") or diag(ref $eq ? $eq->{msg} : $eq);
        my $GD = $G0 + 1 + $n;    # the freeze gives +1, the job +n
        is(current_gen(), $GD, '... the boot server is at the delivered generation');
        like(text(), qr/the push delivered generation $GD, not the @{[ $G0 + 1 ]} the freeze gave/, '... and the output says so');
        like(text(), qr/hostB holds generation $GD \(pushed\)/, '... the target holds the delivered generation');
        my ($gl) = grep { /\Acall hostB bootstrap-ips-move --grant/ } @ev;
        like($gl // '', qr/--generation $GD --nonce/, '... and the grant carries it');
        is(scalar(grep { /\Acall hostA bootstrap-ips-move --stop-active --apply\z/ } @ev), 1, '... and the stop call follows');
        unlink "$cfg/FREEZE";
        HPS::Generation::bump($cfg);
    }

    # a generation that keeps moving: the tries are used, the state is thawed again, nothing is granted
    spit($qmode, "chase\n");
    unlink $qlog;
    ($rq, $eq) = move(apply => 1, opts => { %q });
    ok(!$rq && ref $eq eq 'HASH' && $eq->{code} == 1 && $eq->{msg} =~ /did not take the generation \d+ in 5 tries: the push delivered generation \d+ and this boot server is at \d+ now/, 'a generation that keeps moving: the move fails (exit 1)') or diag(ref $eq ? $eq->{msg} : $eq);
    is(scalar(split /\n/, slurp($qlog)), 5, '... after 5 rounds');
    ok(!HPS::Freeze::info($cfg), '... the state is thawed again');
    is(scalar(grep { /\Acall .* bootstrap-ips-move/ } @ev), 0, '... no grant and no stop call');
    HPS::Generation::bump($cfg);
    spit($qmode, "ok\n");
}
{
    my ($r4, $e4) = eval { HPS::Bootstrap::Deploy->new(registry => $reg, runner => FakeRunner->new, resources => "$tmp/none")->ips_float(host => 'hostB', move => 1, enable => 1); };
    is($@->{code}, 2, '--move goes with no other option but --apply');
}

# --- 4. two daemons and the real layer script ------------------------------------------------------------------------------------------------------
my $DAEMON = "$ROOT/bootstrap/scripts/hps-ips-float";
my $MOVE = "$ROOT/bootstrap/scripts/bootstrap-ips-move";
my $IMG_SHA = 'ab' x 32;
sub free_port { require IO::Socket::INET; my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die; my $p = $s->sockport; close $s; return $p }
sub cluster_keys { my ($tree) = @_; spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_takeover_seconds.json", "6\n"); spit("$tree/hps-config/clusters/lab/cluster.db/ips_float_beacon_seconds.json", "1\n") }
sub active_state {
    my ($dir, $gen) = @_;
    spit("$dir/srv/hps-config/GENERATION", "$gen\n");
    spit("$dir/srv/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$dir/srv/hps-config/float.key", "$key\n", 0600);
    cluster_keys("$dir/srv");
    spit("$dir/live.holder", "host=hostA\nboot_id=x\ngeneration=$gen\nsince=2026-12-10T10:00:00Z\n");
    spit("$dir/ips.env", "IFACE=br-test\nADDRESS=192.0.2.5/24\n");
}
sub warm_state {
    my ($dir, $gen, %o) = @_;
    my $rep = "$dir/replica/current";
    spit("$rep/hps-config/GENERATION", "$gen\n");
    spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
    spit("$rep/hps-config/float.key", "$key\n", 0600);
    spit("$rep/hps-config/FREEZE", "since=1\nby=test\nreason=move\n") if $o{frozen};
    cluster_keys($rep);
    my $entries = HPS::State::Receive::scan_tree($rep);
    for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
    spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, $gen, 'hostA', HPS::State::Receive::utc_now()));
}
sub warm_ready {
    my ($dir) = @_;
    spit("$dir/ips-seed.meta", "generation=40\ncode_sha256=" . ('c1' x 32) . "\ncode_at=2026-12-10T10:00:00Z\n");
    spit("$dir/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
    spit("$dir/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$IMG_SHA\nloaded=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a\nat=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-resources/.ips-resources/set-a.want", "D\tset-a\nF\tset-a/f.bin\t5\n");
    spit("$dir/srv/hps-resources/set-a/f.bin", "12345");
}
my %d = (hostA => { rank => 100 }, hostB => { rank => 200 });
for my $h (sort keys %d) {
    my $dir = "$tmp/d/$h";
    $d{$h}{dir} = $dir;
    $d{$h}{port} = free_port();
    make_path($dir, "$tmp/shim", "$tmp/persist-$h");
    if ($h eq 'hostA') { active_state($dir, 40) }
    else { warm_state($dir, 41, frozen => 1); warm_ready($dir) }
    my $conf = "IPS_FLOAT=on\nHOST_NAME=$h\nSTATE_MOUNT=$dir\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n";
    spit("$tmp/persist-$h/bootstrap.conf", $conf);
    spit("$tmp/$h.conf", $conf);
    spit("$tmp/shim/systemctl-$h", <<"SH", 0755);
#!/bin/sh
echo "systemctl \$*" >> $tmp/$h.calls
case "\$1" in
  is-active) if [ -e $tmp/$h.unit ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  start) : > $tmp/$h.unit; printf 'host=$h\\nboot_id=x\\ngeneration=41\\nsince=2026-12-10T10:00:00Z\\n' > $dir/live.holder; exit 0 ;;
  stop) rm -f $tmp/$h.unit $dir/live.holder; exit 0 ;;
esac
exit 0
SH
    spit("$tmp/shim/seed-$h", "#!/bin/sh\necho \"seed \$*\" >> $tmp/$h.calls\nmkdir -p $dir/srv\ncp -a $dir/replica/current/hps-config $dir/srv/\nexit 0\n", 0755);
    spit("$tmp/shim/guard-$h", "#!/bin/sh\necho \"guard \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/arping-$h", "#!/bin/sh\necho \"arping \$*\" >> $tmp/$h.calls\nexit 1\n", 0755);
    spit("$tmp/shim/ip-$h", "#!/bin/sh\necho \"ip \$*\" >> $tmp/$h.calls\nexit 0\n", 0755);
    spit("$tmp/shim/ipsop-$h", "#!/bin/sh\necho \"ipsop \$*\" >> $tmp/$h.calls\nrm -f $dir/srv/hps-config/FREEZE\nexit 0\n", 0755);
    spit("$tmp/shim/sdrun-$h", "#!/bin/sh\nwhile [ \"\$1\" != -- ]; do shift; done\nshift\nexec \"\$@\"\n", 0755);
    spit("$tmp/$h.calls", '');
}
spit("$tmp/hostA.unit", '');
sub start_daemon {
    my ($h, $seconds) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$h.err");
        open(STDOUT, '>', "$tmp/$h.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist-$h", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_IP => "$tmp/shim/ip-$h", HPS_FLOAT_IPSOP => "$tmp/shim/ipsop-$h",
            HPS_FLOAT_SECONDS => 1);
        exec($DAEMON, 'run', '--seconds', $seconds, '--state', $d{$h}{dir}, '--table', "$tmp/$h.json", '--host', $h, '--bridge', 'br-test',
            '--rank', $d{$h}{rank}, '--conf', "$tmp/$h.conf", '--listen', "127.0.0.1:$d{$h}{port}",
            map({ ('--send', "127.0.0.1:$d{$_}{port}") } grep { $_ ne $h } sort keys %d)) or exit 127;
    }
    return $pid;
}
sub layer {    # the real layer script on a host, with its hooks
    my ($h, @args) = @_;
    my $pid = open(my $p, '-|') // die;
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist-$h", HPS_IPS_DIR => $d{$h}{dir}, HPS_IPSCMD_NO_ROOT_CHECK => 1, HPS_IPSCMD_STATE_MOUNTED => 1,
            HPS_IPSCMD_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_IPSCMD_SYSTEMD_RUN => "$tmp/shim/sdrun-$h", HPS_MOVE_STOP_DELAY => 5);
        exec { $MOVE } $MOVE, @args or exit 127;
    }
    local $/;
    my $o = <$p>;
    close $p;
    return ($? >> 8, $o // '');
}
sub pause { select(undef, undef, undef, $_[0]) }

my %pid = map { $_ => start_daemon($_, 70) } sort keys %d;
pause(4);    # both beacon; hostA is active, hostB is warm and sees it
my $grant_g = HPS::Float::grant_make($key, host => 'hostB', from => 'hostA', generation => 41);
my ($rc, $out) = layer('hostB', '--grant', '--from', 'hostA', '--generation', 41, '--nonce', $grant_g->{nonce}, '--mac', 'ff' x 32, '--apply');
is($rc, 0, 'the layer script stores a grant (it does not check the MAC: the float daemon does)');
pause(2);
like(slurp("$tmp/hostB.err"), qr/the grant in .*float\.grant is not taken: the grant has a wrong MAC/, 'hostB refuses a grant with a wrong MAC');
ok(!-e "$d{hostB}{dir}/float.grant", '... and removes it');
is(scalar(grep { /\Aseed/ } @{ [ split /\n/, slurp("$tmp/hostB.calls") ] }), 0, '... it seeded nothing');
($rc, $out) = layer('hostB', '--grant', '--from', 'hostA', '--generation', 41, '--nonce', $grant_g->{nonce}, '--mac', $grant_g->{mac}, '--apply');
is($rc, 0, 'the layer script stores the signed grant') or diag($out);
like(slurp("$d{hostB}{dir}/float.grant"), qr/\Ahost=hostB\nfrom=hostA\ngeneration=41\nnonce=$grant_g->{nonce}\nmac=$grant_g->{mac}\nuntil=\d+\n\z/, '... in the file the daemon reads');
pause(2);
is(scalar(grep { /\Aseed/ } split /\n/, slurp("$tmp/hostB.calls")), 0, 'hostB waits while hostA still beacons active');
like(slurp("$tmp/hostB.err"), qr/decision: wait \(grant-waiting-for-active host=hostA\)/, '... and says it waits for it');
($rc, $out) = layer('hostA', '--stop-active');
is($rc, 0, 'the stop call on hostA: a dry run');
like($out, qr/IPS-MOVE stop-active host=hostA dry-run/, '... says so');
ok(!-e "$d{hostA}{dir}/float.moving", '... and makes no mark');
($rc, $out) = layer('hostA', '--stop-active', '--apply');
is($rc, 0, 'the stop call on hostA: --apply') or diag($out);
like($out, qr/IPS-MOVE stop-active host=hostA done/, '... done');
like(slurp("$d{hostA}{dir}/float.moving"), qr/\Asince=\d+\nby=bootstrap-ips-move\n\z/, '... the mark is made');
($rc, $out) = layer('hostA', '--stop-active', '--apply');
is($rc, 3, 'a second stop call is refused (no holder file now)');
pause(2);
my $rb = HPS::Float::peers_read("$tmp/hostB.json");
my $ca = slurp("$tmp/hostA.calls");
unlike($ca, qr/^systemctl start/m, 'hostA never started its unit again');
like($ca, qr/^systemctl stop --no-block hps-ips\.service/m, 'its unit was stopped (by the timer of the layer script, here a shim)');
# Until the move is complete on both sides, polled (bound 50 s; it was a fixed pause of 9 s, after which the daemons left at 16 s whatever they had
# done, so a loaded machine could find hostB still "starting"); then the daemons are ended, which are ours.
{
    my $end = time + 50;
    my $done = sub {
        my $tbl = HPS::Float::peers_read("$tmp/hostB.json");
        my $tla = HPS::Float::peers_read("$tmp/hostA.json");
        return ($tbl && ($tbl->{role} // '') eq 'active' && scalar(grep { /\Aipsop hps-state thaw\z/ } split /\n/, slurp("$tmp/hostB.calls"))
            && !-e "$d{hostA}{dir}/float.moving" && $tla && ($tla->{moving} // '') eq 'no' && slurp("$tmp/hostA.err") =~ /the move is done: hostB is active/) ? 1 : 0;
    };
    until ($done->() || time >= $end) { pause(0.5) }
    kill 'TERM', $pid{$_} for sort keys %pid;
}
waitpid($pid{$_}, 0) for sort keys %pid;
my @cb = split /\n/, slurp("$tmp/hostB.calls");
is(scalar(grep { /\Aseed --takeover --apply\z/ } @cb), 1, 'hostB seeded with --takeover once');
is(scalar(grep { /\Asystemctl start .*hps-ips\.service/ } @cb), 1, '... and started the unit once');
is(scalar(grep { /\Aguard probe/ } @cb), 0, '... with no DHCP probe');
my $eb = slurp("$tmp/hostB.err");
like($eb, qr/decision: takeover \(grant from=hostA generation=41\)/, 'hostB decided on the grant');
like($eb, qr/planned move \(a signed grant from hostA\): beacons starting/, '... and logged it as a planned move');
like($eb, qr/^\[hps-ips-float\] HPS-ISSUE open kind=ips-moved host=hostB from=hostA generation=41 seconds=\d+ severity=warning$/m, 'the marker ips-moved is logged') or diag($eb);
unlike($eb, qr/kind=ips-takeover/, '... and not the marker of a takeover');
unlike($eb, qr/\Q$key\E/, 'no key in the log');
ok(!-e "$d{hostB}{dir}/float.grant", 'the grant is used up');
ok(!-e "$d{hostB}{dir}/float.thaw", 'the record of the thaw is gone: it was done');
is(scalar(grep { /\Aipsop hps-state thaw\z/ } @cb), 1, 'hostB thawed through its container once (ips-op hps-state thaw)');
like($eb, qr/the boot server is thawed through its container \(hps-state thaw\): the move is complete/, '... and said so');
ok(!-e "$d{hostB}{dir}/srv/hps-config/FREEZE", 'the freeze of the move is gone');
my $tb = HPS::Float::peers_read("$tmp/hostB.json");
is($tb->{role}, 'active', 'hostB ends active');
my $ea = slurp("$tmp/hostA.err");
like($ea, qr/the unit is stopped for a planned move|hps-ips\.service is stopped for a planned move/, 'hostA noted the planned stop');
like($ea, qr/the service address 192\.0\.2\.5\/24 is removed from br-test/, '... took the service address off the bridge');
like($ea, qr/the move is done: hostB is active/, '... and saw the move done');
ok(!-e "$d{hostA}{dir}/float.moving", '... and removed its mark');
my $ta = HPS::Float::peers_read("$tmp/hostA.json");
isnt($ta->{role}, 'active', 'hostA is not active');
is($ta->{moving}, 'no', '... and not moving any more');
like($ea, qr/a srv\/ of generation 40 is held and this instance is no longer active/, 'hostA notes its srv/ as one of a returning instance');

# --- 5. the thaw that does not work: retried every pause, up to the tries, then the marker ips-move-frozen --------------------------------------
# One active daemon with a record float.thaw and a freeze of reason move; its container thaw (the ips-op shim) always fails. The pause and the tries
# are short here (the daemon's defaults are 15 seconds and 10 tries).
{
    my $h = 'hostF';
    my $dir = "$tmp/d/$h";
    make_path($dir, "$tmp/persist-$h");
    active_state($dir, 41);
    spit("$dir/live.holder", "host=$h\nboot_id=x\ngeneration=41\nsince=2026-12-10T10:00:00Z\n");
    spit("$dir/srv/hps-config/FREEZE", "since=1\nby=test\nreason=move\n");
    spit("$dir/float.thaw", "host=$h\nfrom=hostA\ngeneration=41\nthaw_until=" . (time + 600) . "\n");
    my $conf = "IPS_FLOAT=on\nHOST_NAME=$h\nSTATE_MOUNT=$dir\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\nIPS_OP=no\n";
    spit("$tmp/persist-$h/bootstrap.conf", $conf);
    spit("$tmp/$h.conf", $conf);
    spit("$tmp/$h.unit", '');
    spit("$tmp/shim/systemctl-$h", "#!/bin/sh\necho \"systemctl \$*\" >> $tmp/$h.calls\ncase \"\$1\" in\n  is-active) if [ -e $tmp/$h.unit ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;\nesac\nexit 0\n", 0755);
    for my $s (qw(seed guard arping ip)) { spit("$tmp/shim/$s-$h", "#!/bin/sh\necho \"$s \$*\" >> $tmp/$h.calls\nexit 0\n", 0755) }
    spit("$tmp/shim/ipsop-$h", "#!/bin/sh\necho \"ipsop \$* float_thaw=\$HPS_IPSOP_FLOAT_THAW\" >> $tmp/$h.calls\nexit 1\n", 0755);
    spit("$tmp/$h.calls", '');
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/$h.err");
        open(STDOUT, '>', "$tmp/$h.out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => "$tmp/persist-$h", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl-$h", HPS_FLOAT_SEED => "$tmp/shim/seed-$h",
            HPS_GUARD => "$tmp/shim/guard-$h", HPS_FLOAT_ARPING => "$tmp/shim/arping-$h", HPS_FLOAT_IP => "$tmp/shim/ip-$h", HPS_FLOAT_IPSOP => "$tmp/shim/ipsop-$h",
            HPS_FLOAT_SECONDS => 1, HPS_FLOAT_THAW_PAUSE => 1, HPS_FLOAT_THAW_TRIES => 3);
        exec($DAEMON, 'run', '--seconds', 9, '--state', $dir, '--table', "$tmp/$h.json", '--host', $h, '--bridge', 'br-test', '--rank', 100,
            '--conf', "$tmp/$h.conf", '--listen', '127.0.0.1:' . free_port()) or exit 127;
    }
    waitpid($pid, 0);
    my @c = split /\n/, slurp("$tmp/$h.calls");
    my $ee = slurp("$tmp/$h.err");
    is(scalar(grep { /\Aipsop hps-state thaw / } @c), 3, 'a thaw that fails is tried 3 times (the tries of the test), not more') or diag($ee);
    is(scalar(grep { /\Aipsop hps-state thaw float_thaw=1\z/ } @c), 3, '... each time as the fixed command, with the direct form of ips-op set (IPS_OP=no on the host does not matter)');
    like($ee, qr/^\[hps-ips-float\] HPS-ISSUE open kind=ips-move-frozen host=hostF generation=41 tries=3 severity=warning$/m, 'then the marker ips-move-frozen is logged');
    like($ee, qr/the boot server serves frozen; a person runs hps-state thaw/, '... with the line that says what a person does');
    ok(!-e "$dir/float.thaw", '... and the record is given up');
    ok(-e "$dir/srv/hps-config/FREEZE", '... the freeze stays');
    unlike($ee, qr/kind=ips-moved/, '... and no marker ips-moved was logged');
}

done_testing;
