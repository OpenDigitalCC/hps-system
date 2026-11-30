#!/usr/bin/env perl
# hps-node carry-in (HPS::CarryIn): the order of the steps, each refusal and failure with what it says
# about the CNH's state, the dry run, the result lines and the event lines. The CNH is a fake runner
# that answers each node script from a queue; the publisher is a fake that records its calls.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::CarryIn;
use HPS::CnhPublish;
use HPS::Log;

my $mac = $StorageFixture::MAC;
my $TAR = 'a' x 64;
my $MAN = 'b' x 64;
my $OLD = 'c' x 64;
my $CE  = 'd' x 64;    # the sha256 of the ctrl-exec tarball the fake publisher carries
my $MAN16 = substr($MAN, 0, 16);    # events and logs carry 16 hex: a 64-hex run is withheld by hps-log

package PingCE {
    our @ISA = ('FakeCE');
    sub new { my ($c, %o) = @_; my $s = FakeCE::new($c, %o); $s->{ping} = exists $o{ping} ? $o{ping} : 1; return $s }
    sub ping { return $_[0]{ping} }
}
package FakePub {
    sub new { return bless { calls => [], opts => [], fail => $_[1], version => '0.14.10' }, $_[0] }
    sub _ce { my $s = shift; return { version => $s->{version}, entry => { path => 'srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz',
        url => 'packages/ctrl-exec/ctrl-exec-latest.tar.gz', sha256 => $CE, size => 700000 } } }
    sub publish_code_only {
        my ($s, %o) = @_;
        push @{ $s->{calls} }, 'publish';
        push @{ $s->{opts} }, $o{with_ctrl_exec} ? 1 : 0;
        die $s->{fail} if $s->{fail};
        return { sha256 => $MAN, manifest => '/x', url => "packages/cnh/manifest-$MAN.json", files => $o{with_ctrl_exec} ? 2 : 1, commit => 'f' x 40,
                 tarball => { path => 'hps-system.tar.gz', url => 'packages/cnh/hps-system-aaaaaaaaaaaaaaaa.tar.gz', sha256 => $TAR, size => 5000 },
                 ctrl_exec => $o{with_ctrl_exec} ? $s->_ce : undef, prune => $s->{prune},
                 ($s->{reused} ? (reused => 1, created_at => '2026-11-30T10:00:00Z') : ()) };
    }
    sub code_only_plan {
        my ($s, %o) = @_;
        push @{ $s->{calls} }, 'plan';
        push @{ $s->{opts} }, $o{with_ctrl_exec} ? 1 : 0;
        return { commit => 'unknown', tarball => { sha256 => $TAR, size => 5000, url => 'x' }, ctrl_exec => $o{with_ctrl_exec} ? $s->_ce : undef };
    }
}

# ctrl_exec => undef leaves the field out (a cnh-ips-show that predates it)
sub show_line { my %a = (run => 'recorded', image => 'docker.io/library/ips-hps:latest', iface => 'enp2s0', address => '10.15.0.1/24', tree => $OLD, applied => $OLD, ctrl_exec => '0.14.9', @_);
    return "IPS-STATE run=$a{run} image=$a{image} iface=$a{iface} address=$a{address} tree=$a{tree} applied=$a{applied}" . (defined $a{ctrl_exec} ? " ctrl_exec=$a{ctrl_exec}" : '') . "\n" }
sub boot_line { my %a = (files => 2, fetched => 2, present => 0, @_); return "BOOTSTRAP $MAN files=$a{files} fetched=$a{fetched} present=$a{present} replaced=0\n" }
sub restart_line { my $t = shift // $TAR; return "IPS restarted image=docker.io/library/ips-hps:latest iface=enp2s0 address=10.15.0.1/24 tree=$t\n" }

sub mk {
    my (%o) = @_;
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($mac, 'TYPE', $o{type} // 'CNH');
    $f->{reg}->host_set($mac, 'HOSTNAME', 'cnh-001');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', '10.1.2.3');
    my %out = (
        # the first ask is before the restart, the second after it
        'cnh-ips-show'      => [show_line(%{ $o{show} || {} }), show_line(%{ $o{show2} || {} }, ctrl_exec => exists $o{after} ? $o{after} : '0.14.10')],
        'cnh-ips-bootstrap' => boot_line(%{ $o{boot} || {} }),
        'cnh-ips-restart'   => restart_line($o{tree}),
        'cnh-ips-run'       => "IPS running image=x iface=enp2s0 address=10.15.0.1/24\n",
        'cnh-ips-status'    => "IPS ready address=10.15.0.1\n",
        %{ $o{out} || {} },
    );
    my $ce = PingCE->new(out => \%out, rc => $o{rc} || {}, err => $o{err} || {}, (exists $o{ping} ? (ping => $o{ping}) : ()));
    my @log;
    my $pub = FakePub->new($o{pubfail});
    my $now = 1_800_000_000;
    my $ci = HPS::CarryIn->new(host => $o{host} // 'cnh-001', registry => $f->{reg}, runner => $ce, publisher => $pub,
        logger => sub { push @log, "$_[0] $_[1]" }, now => sub { $now }, sleep => sub { $now += $_[0] },
        by => 'op1', wait => $o{wait} // 20);
    return ($ci, $ce, $pub, \@log);
}
sub scripts { return join ' ', $_[0]->scripts }
sub last_line { return $_[0]{lines}[-1] }
sub events { return grep { /HPS-(?:EVENT|ALERT) / } @{ $_[0] } }

# --- the happy path: order, result line, events
{
    my ($ci, $ce, $pub, $log) = mk();
    my $r = $ci->run;
    is($r->{rc}, 0, 'ok: exit 0');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart cnh-ips-status cnh-ips-show', 'steps in order: show, bootstrap, restart, status, show (the version after the restart)');
    is_deeply($pub->{calls}, ['publish'], 'one publish, before the bootstrap');
    is_deeply($pub->{opts}, [1], 'ctrl-exec is carried by default');
    my @c = $ce->calls;
    is_deeply($c[1]{args}, ['http://10.1.2.3', $MAN], 'bootstrap gets this IPS as base and the manifest hash');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=2 fetched=2 restarted=yes", 'the last line');
    like($r->{lines}[-2], qr/^CARRY-IN check cnh-001: files=verified\(bootstrap, sha256\) container_tree=match status=ready ctrl_exec=0\.14\.10$/, 'the check line says which proofs hold');
    my @ev = events($log);
    is(scalar @ev, 2, 'two event lines: started and done');
    like($ev[0], qr/HPS-EVENT pri=info kind=node subject=cnh-001 state=started hps-node carry-in cnh-001: by op1: manifest=$MAN16 tarball=/, 'started: who, which CNH, manifest');
    like($ev[1], qr/HPS-EVENT pri=info kind=node subject=cnh-001 state=done .*by op1: manifest=$MAN16 .*restarted=yes/, 'done');
    ok(!(grep { HPS::Log::is_secret($_) } @ev), 'no event line is withheld as a secret');
    ok(!(grep { /\b(?:failed|refused|denied|error)\b/i } @ev), 'no ok event reads as an error');
}

# --- the CNH answers late: polled, bounded
{
    my ($ci, $ce) = mk(out => { 'cnh-ips-status' => ["IPS not ready: http: no 200\n", "IPS not ready: http: no 200\n", "IPS ready address=10.15.0.1\n"] },
        rc => { 'cnh-ips-status' => [1, 1, 0] });
    my $r = $ci->run;
    is($r->{rc}, 0, 'a late answer is waited for');
    is(scalar(grep { $_ eq 'cnh-ips-status' } $ce->scripts), 3, 'three asks');
}
{
    my ($ci, $ce, $pub, $log) = mk(out => { 'cnh-ips-status' => "IPS not ready: http: no 200\n" }, rc => { 'cnh-ips-status' => 1 }, wait => 12);
    my $r = $ci->run;
    is($r->{rc}, 1, 'never answers: failed (1)');
    like(last_line($r), qr/^CARRY-IN failed cnh-001 step=answer the inner boot server did not answer within 12s .*restarted and shows the new tree.*a retry fetches nothing/, 'says it was restarted, shows the new tree, and what a retry does');
    my @asks = grep { $_ eq 'cnh-ips-status' } $ce->scripts;
    ok(@asks >= 3 && @asks <= 5, 'bounded number of asks (' . scalar(@asks) . ')');
    my @ev = events($log);
    like($ev[-1], qr/HPS-ALERT pri=warning kind=node subject=cnh-001 state=failed /, 'a failure is a warning event');
}

# --- refusals before anything is published or called to change
{
    my ($ci, $ce, $pub, $log) = mk(type => 'SCH');
    my $r = $ci->run;
    is($r->{rc}, 3, 'not a CNH: refused (3)');
    like(last_line($r), qr/^CARRY-IN refused cnh-001 step=host .*is not a container host \(TYPE 'SCH'/, 'names the type');
    is(scalar($ce->calls), 0, 'no node call');
    is(scalar @{ $pub->{calls} }, 0, 'nothing published');
    like((events($log))[-1], qr/pri=notice kind=node subject=cnh-001 state=refused .*by op1/, 'a refusal is a notice event with who');
}
{
    my ($ci, $ce, $pub) = mk(type => 'SCH,CNH');
    is($ci->run->{rc}, 0, 'a host with TYPE SCH,CNH is a CNH');
}
{
    my ($ci, $ce, $pub) = mk(ping => 0);
    my $r = $ci->run;
    is($r->{rc}, 3, 'does not answer: refused (3)');
    like(last_line($r), qr/step=ping .*does not answer.*nothing was changed/, 'says so');
    is(scalar($ce->calls), 0, 'no node script called');
    is(scalar @{ $pub->{calls} }, 0, 'nothing published');
}
{
    my ($ci) = mk(host => 'no-such-host');
    my $r = $ci->run;
    is($r->{rc}, 4, 'unknown host: not found (4)');
}
{
    my ($ci, $ce, $pub) = mk(show => { run => 'absent', image => '-', iface => '-', address => '-' });
    my $r = $ci->run;
    is($r->{rc}, 3, 'no record and none given: refused (3)');
    like(last_line($r), qr/step=restart no run arguments are recorded on cnh-001 and none were given: give --image .* once .*nothing was changed/, 'names the options');
    is(scalar @{ $pub->{calls} }, 0, '... before anything is published');
    is(scripts($ce), 'cnh-ips-show', '... and before the bootstrap');
}
{
    my ($ci, $ce, $pub) = mk(show => { run => 'invalid', image => '-', iface => '-', address => '-' });
    my $r = $ci->run;
    is($r->{rc}, 3, 'an invalid record and none given: refused (3)');
    like(last_line($r), qr/recorded on cnh-001 are not valid/, 'says it is invalid');
}
{
    my ($ci, $ce, $pub) = mk(rc => { 'cnh-ips-show' => 3 }, out => { 'cnh-ips-show' => '' }, err => { 'cnh-ips-show' => "[cnh-ips-show] refused: /var/lib/hps-ips is not mounted (the CNH disk)\n" });
    my $r = $ci->run;
    is($r->{rc}, 3, 'the CNH disk is not mounted: refused (3)');
    like(last_line($r), qr/step=show .*is not mounted.*nothing was changed/, 'passes the node\'s words on');
}

# --- options: once, recorded by cnh-ips-run
{
    my ($ci, $ce, $pub) = mk(show => { run => 'absent', image => '-', iface => '-', address => '-' });
    my $r = $ci->run(image => 'docker.io/library/ips-hps:latest', iface => 'enp2s0', address => '10.15.0.1/24');
    is($r->{rc}, 0, 'no record + options: ok');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-run cnh-ips-status cnh-ips-show', 'cnh-ips-run (which records) replaces cnh-ips-restart');
    is_deeply(($ce->calls)[2]{args}, ['docker.io/library/ips-hps:latest', 'enp2s0', '10.15.0.1/24'], 'with the three values');
    like($r->{lines}[-2], qr/container_tree=unchecked status=ready/, 'the container tree is NOT claimed checked');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=2 fetched=2 restarted=yes", 'still ok');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-show' => 1 }, out => { 'cnh-ips-show' => '' }, err => { 'cnh-ips-show' => "not allowed: cnh-ips-show\n" });
    my $r = $ci->run;
    is($r->{rc}, 3, 'an image with no cnh-ips-show and no options: refused (3)');
    like(last_line($r), qr/predates the carry-in/, 'says the image is older');
    # The reply a real agent gives (seen on a container host built before the carry-in), in either stream.
    for my $where (qw(err out)) {
        my ($c2) = mk(rc => { 'cnh-ips-show' => 1 }, out => { 'cnh-ips-show' => $where eq 'out' ? "script not permitted: not in scripts.conf\n" : '' },
            err => { 'cnh-ips-show' => $where eq 'err' ? "script not permitted: not in scripts.conf\n" : '' });
        my $r2 = $c2->run(image => 'localhost/hps-container:latest', iface => 'ens4');
        is($r2->{rc}, 0, "the agent's own 'script not permitted' reply on std$where counts as an older image");
    }
    ($ci, $ce) = mk(rc => { 'cnh-ips-show' => 1 }, out => { 'cnh-ips-show' => '' }, err => { 'cnh-ips-show' => "not allowed: cnh-ips-show\n" });
    $r = $ci->run(image => 'localhost/hps-container:latest', iface => 'ens4');
    is($r->{rc}, 0, 'an older image with the options given: carried through cnh-ips-run');
    is((($ce->calls)[2]{args})->[0], 'localhost/hps-container:latest', 'cnh-ips-run called');
    is(scalar(@{ (($ce->calls)[2]{args}) }), 2, 'without an address when none was given');
}
for my $bad ([image => 'a;b'], [image => 'Bad Image'], [iface => '../x'], [address => '10.0.0.1'], [address => '10.0.0.256/24']) {
    my ($ci, $ce, $pub) = mk();
    my $r = $ci->run(image => 'x/y:1', iface => 'e1', address => '10.0.0.1/24', @$bad);
    is($r->{rc}, 2, "hostile option $bad->[0]=$bad->[1]: usage (2)");
    is(scalar($ce->calls), 0, '... no node call');
}
{
    my ($ci) = mk();
    is($ci->run(image => 'x:1')->{rc}, 2, '--image without --iface is usage');
    ($ci) = mk();
    is($ci->run(restart => 0, image => 'x:1', iface => 'e1')->{rc}, 2, 'run options with --no-restart are usage');
    ($ci) = mk(wait => 20);
    is($ci->run(wait => 'abc')->{rc}, 2, 'a bad --wait is usage');
}

# --- --no-restart
{
    my ($ci, $ce, $pub) = mk(show => { run => 'absent', image => '-', iface => '-', address => '-' });
    my $r = $ci->run(restart => 0);
    is($r->{rc}, 0, '--no-restart needs no run arguments');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap', 'show and bootstrap only');
    like($r->{lines}[-2], qr/restart=skipped.*old code/, 'the check line says the container still has the old code');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=2 fetched=2 restarted=no", 'restarted=no');
    like($r->{lines}[-2], qr/ctrl_exec=pending\(--no-restart\)/, 'ctrl-exec carried but not running: nothing claimed');
    ok(!(grep { /^CARRY-IN ctrl-exec .*before=/ } @{ $r->{lines} }), 'no before/after line without a restart');
}

# --- failures after the fetch say what state the CNH is in
{
    my ($ci, $ce, $pub) = mk(rc => { 'cnh-ips-bootstrap' => 3 }, out => { 'cnh-ips-bootstrap' => '' },
        err => { 'cnh-ips-bootstrap' => "[cnh-ips-bootstrap] refused: not enough space on /var/lib/hps-ips: 1 bytes\n" });
    my $r = $ci->run;
    is($r->{rc}, 3, 'bootstrap refuses (space): refused (3)');
    like(last_line($r), qr/step=bootstrap .*refused the manifest \(nothing fetched, nothing changed; the old container keeps running the old code\): .*not enough space/, 'passes the refusal on and says nothing changed');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap', 'no restart after a refused fetch');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-bootstrap' => 1 }, out => { 'cnh-ips-bootstrap' => '' }, err => { 'cnh-ips-bootstrap' => "[cnh-ips-bootstrap] 1 of 1 files did not verify\n" });
    my $r = $ci->run;
    is($r->{rc}, 1, 'a failed fetch: failed (1)');
    like(last_line($r), qr/step=bootstrap .*files are NOT in place.*a retry resumes.*old container keeps running the old code/, 'says the files are not in place and a retry resumes');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap', 'no restart');
}
{
    my ($ci, $ce) = mk(out => { 'cnh-ips-bootstrap' => "BOOTSTRAP $OLD files=1 fetched=0 present=1 replaced=0\n" });
    my $r = $ci->run;
    is($r->{rc}, 1, 'bootstrap applied another manifest: failed');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap', 'no restart');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-restart' => 1 }, out => { 'cnh-ips-restart' => '' }, err => { 'cnh-ips-restart' => "[cnh-ips-restart] unit did not become active\n" });
    my $r = $ci->run;
    is($r->{rc}, 1, 'restart fails: failed (1)');
    like(last_line($r), qr/step=restart cnh-ips-restart exited 1: .*the new files are in place on cnh-001.*may be stopped or still on the old code.*a retry finds the files present, fetches nothing/, 'says the new files are in place, the container may be stopped, and what a retry does');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart', 'no status wait after a failed restart');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-restart' => 3 }, out => { 'cnh-ips-restart' => '' }, err => { 'cnh-ips-restart' => "[cnh-ips-restart] refused: image x is not loaded\n" });
    my $r = $ci->run;
    is($r->{rc}, 3, 'restart refused: refused (3)');
    like(last_line($r), qr/refused, nothing changed: the new files are in place.*old container keeps running the old code/, 'files in place, old container running');
}
{
    my ($ci, $ce, $pub, $log) = mk(tree => $OLD);
    my $r = $ci->run;
    ok(!(grep { HPS::Log::is_secret($_) } events($log)), 'a failure event naming two hashes is not withheld (16 hex each)');
    is($r->{rc}, 1, 'the restarted container shows another tree: failed (1)');
    like(last_line($r), qr/step=restart the restarted container's hps-system tree is $OLD, the manifest's tarball is $TAR/, 'says which hash it saw');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart', 'no status wait');
}
{
    my ($ci, $ce) = mk(tree => '-');
    my $r = $ci->run;
    is($r->{rc}, 1, 'a container with no tree marker is not claimed to run the new code');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-restart' => 1 }, out => { 'cnh-ips-restart' => '' }, err => { 'cnh-ips-restart' => "not allowed: cnh-ips-restart\n" });
    my $r = $ci->run;
    is($r->{rc}, 3, 'the image has no cnh-ips-restart: refused (3) after the fetch');
    like(last_line($r), qr/has no cnh-ips-restart; the new files are in place on cnh-001 and the old container keeps running the old code: give --image/, 'says so and what to do');
}
{
    my ($ci, $ce, $pub) = mk(pubfail => HPS::CnhPublish::Error->new('refused', 'the tree is not there'));
    my $r = $ci->run;
    is($r->{rc}, 3, 'a publish refusal: refused (3)');
    like(last_line($r), qr/step=publish the tree is not there: nothing was changed on cnh-001/, 'nothing changed');
    is(scripts($ce), 'cnh-ips-show', 'no bootstrap');
}
{
    my ($ci, $ce) = mk(rc => { 'cnh-ips-status' => 1 }, out => { 'cnh-ips-status' => '' }, err => { 'cnh-ips-status' => "not allowed: cnh-ips-status\n" });
    my $r = $ci->run;
    is($r->{rc}, 0, 'an image with no cnh-ips-status still completes');
    like($r->{lines}[-2], qr/container_tree=match status=unchecked/, '... but the answer is said to be unchecked');
}

# --- the dry run changes nothing
{
    my ($ci, $ce, $pub, $log) = mk(show => { tree => $TAR });
    my $r = $ci->run(dry_run => 1);
    is($r->{rc}, 0, 'dry run: ok');
    is(scripts($ce), 'cnh-ips-show', 'only the read-only show was called');
    is_deeply($pub->{calls}, ['plan'], 'the plan, not a publish');
    is(scalar(events($log)), 0, 'no event');
    my $all = join "\n", @{ $r->{lines} };
    like($all, qr/bytes to fetch: 0, the CNH already holds this tree/, 'same tree: 0 bytes');
    like($all, qr/cnh-ips-restart with the recorded arguments image=docker\.io\/library\/ips-hps:latest iface=enp2s0 address=10\.15\.0\.1\/24/, 'names the restart arguments');
    like($all, qr/free space on the CNH disk: not checked here/, 'says what it cannot tell');
    like($all, qr{would carry ctrl-exec: 0\.14\.10 as srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest\.tar\.gz sha256=$CE bytes=700000}, 'the dry run lists the ctrl-exec tarball with its version and size');
    like($all, qr/bytes to fetch for ctrl-exec: at most 700000, none when the CNH holds the same tarball/, '... and what would be fetched for it');
    is(last_line($r), "CARRY-IN dry-run cnh-001 files=2 tarball=$TAR bytes=700000 ctrl_exec=0.14.10 restart=yes", 'the last line');
    ($ci, $ce, $pub) = mk();
    $r = $ci->run(dry_run => 1);
    like(join("\n", @{ $r->{lines} }), qr/bytes to fetch: 5000, the tarball differs from the CNH's tree/, 'another tree: its size');
    ($ci, $ce, $pub) = mk(show => { run => 'absent', image => '-', iface => '-', address => '-' });
    $r = $ci->run(dry_run => 1);
    is($r->{rc}, 3, 'a dry run refuses for a missing record too');
    ($ci, $ce, $pub) = mk(show => { run => 'absent', tree => '-', image => '-', iface => '-', address => '-' });
    $r = $ci->run(dry_run => 1, restart => 0);
    like(join("\n", @{ $r->{lines} }), qr/cannot be read.*cnh-ips-bootstrap has no dry mode/, 'a tree it cannot read: says it cannot tell');
}

# --- ctrl-exec: the option, the lines, the version read after the restart
{
    my ($ci, $ce, $pub) = mk();
    my $r = $ci->run(ctrl_exec => 0);
    is($r->{rc}, 0, '--no-ctrl-exec: ok');
    is_deeply($pub->{opts}, [0], 'the publisher is told not to carry ctrl-exec');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart cnh-ips-status', 'no second show: no version is asked for what was not carried');
    ok(!(grep { /^CARRY-IN ctrl-exec / } @{ $r->{lines} }), 'no ctrl-exec line');
    like($r->{lines}[-2], qr/ctrl_exec=not-carried$/, 'the check line says it was not carried');
    my ($c2, $e2, $p2) = mk();
    my $d = $c2->run(dry_run => 1, ctrl_exec => 0);
    like(join("\n", @{ $d->{lines} }), qr/would not carry ctrl-exec \(--no-ctrl-exec\)/, 'the dry run says so');
    like(last_line($d), qr/^CARRY-IN dry-run cnh-001 files=1 tarball=$TAR bytes=5000 restart=yes$/, '... with files=1 and no ctrl_exec');
}
{
    my ($ci, $ce, $pub, $log) = mk();
    my $r = $ci->run;
    my ($pl) = grep { /^CARRY-IN published / } @{ $r->{lines} };
    like($pl, qr/ files=2 /, 'published: two files');
    my ($cl) = grep { /^CARRY-IN ctrl-exec cnh-001: carried=/ } @{ $r->{lines} };
    like($cl, qr/^CARRY-IN ctrl-exec cnh-001: carried=0\.14\.10 file=srv\/hps-resources\/packages\/ctrl-exec\/ctrl-exec-latest\.tar\.gz sha256=$CE bytes=700000 /, 'a line names the version carried and its size');
    my ($ul) = grep { /before=/ } @{ $r->{lines} };
    is($ul, 'CARRY-IN ctrl-exec cnh-001: carried=0.14.10 before=0.14.9 after=0.14.10 upgraded=yes', 'before and after were both read: upgraded=yes');
    my @ev = events($log);
    like($ev[0], qr/state=started .*files=2 ctrl_exec=0\.14\.10$/, 'the started event names the version carried');
    like($ev[1], qr/state=done .*restarted=yes ctrl_exec=0\.14\.10$/, 'the done event names the version running');
    ok(!(grep { HPS::Log::is_secret($_) } @ev), 'no event line is withheld as a secret');
}
{    # the far side already holds the tarball: bootstrap counts it present, and the carry-in says what bootstrap said
    my ($ci, $ce) = mk(boot => { files => 2, fetched => 1, present => 1 });
    my $r = $ci->run;
    is($r->{rc}, 0, 'one file already on the far side: ok');
    like(join("\n", @{ $r->{lines} }), qr/^CARRY-IN fetched cnh-001: BOOTSTRAP $MAN files=2 fetched=1 present=1 replaced=0$/m, "bootstrap's own count is passed on");
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=2 fetched=1 restarted=yes", 'fetched=1');
}
{    # the same version before and after: nothing was upgraded, and it says so
    my ($ci) = mk(show => { ctrl_exec => '0.14.10' });
    my $r = $ci->run;
    is($r->{rc}, 0, 'already at the carried version: ok');
    like(join("\n", @{ $r->{lines} }), qr/before=0\.14\.10 after=0\.14\.10 upgraded=no/, 'upgraded=no');
}
{    # the container is newer than the carried release: bring-up never downgrades
    my ($ci) = mk(show => { ctrl_exec => '0.15.0' }, after => '0.15.0');
    my $r = $ci->run;
    is($r->{rc}, 0, 'a newer container is not a failure');
    like(join("\n", @{ $r->{lines} }), qr/carried=0\.14\.10 before=0\.15\.0 after=0\.15\.0 upgraded=no/, 'upgraded=no');
}
{    # no version before the restart (container was stopped): the upgrade is not claimed, the version running is
    my ($ci) = mk(show => { ctrl_exec => '-' });
    my $r = $ci->run;
    is($r->{rc}, 0, 'no version before: ok');
    like(join("\n", @{ $r->{lines} }), qr/carried=0\.14\.10 before=unchecked after=0\.14\.10 upgraded=unknown/, 'the version running is named, an upgrade is not claimed');
}
{    # the container is still on the old version after the restart and it answered: failed
    my ($ci, $ce, $pub, $log) = mk(after => '0.14.9');
    my $r = $ci->run;
    is($r->{rc}, 1, 'still on the old ctrl-exec after the restart: failed (1)');
    like(last_line($r), qr/^CARRY-IN failed cnh-001 step=ctrl-exec .*reports ctrl-exec 0\.14\.9 after the restart, the carried release is 0\.14\.10 .*runs the new code, but it did not upgrade ctrl-exec/, 'says what was read and what it proves');
    ok(!(grep { /^CARRY-IN ok / } @{ $r->{lines} }), 'no ok line');
    like((events($log))[-1], qr/state=failed /, 'a warning event');
}
{    # an older container host (the show that has no ctrl_exec field, or no show at all)
    my ($ci, $ce) = mk(after => undef);
    my $r = $ci->run;
    is($r->{rc}, 0, 'a cnh-ips-show with no ctrl_exec field: ok');
    like($r->{lines}[-2], qr/status=ready ctrl_exec=unchecked$/, 'ctrl_exec=unchecked');
    like(join("\n", @{ $r->{lines} }), qr/after=unchecked upgraded=unknown \(the version after the restart was not read: nothing is claimed about it\)/, 'no upgrade is claimed');
    # no cnh-ips-show at all (the agent's real reply for a script scripts.conf does not list); run arguments given
    my $real = "script not permitted: not in scripts.conf\n";
    for my $where (qw(err out)) {
        my ($c2, $e2) = mk(rc => { 'cnh-ips-show' => 1 }, out => { 'cnh-ips-show' => $where eq 'out' ? $real : '' }, err => { 'cnh-ips-show' => $where eq 'err' ? $real : '' });
        my $r2 = $c2->run(image => 'localhost/hps-container:latest', iface => 'ens4');
        is($r2->{rc}, 0, "no cnh-ips-show (agent reply on std$where): carried, ok");
        like($r2->{lines}[-2], qr/status=ready ctrl_exec=unchecked$/, '... ctrl_exec=unchecked');
        like(join("\n", @{ $r2->{lines} }), qr/carried=0\.14\.10 before=unchecked after=unchecked upgraded=unknown/, '... and nothing claimed');
    }
}
{    # hostile text from the container is never echoed
    for my $bad ('0.14.10;touch$IFS/tmp/pwned`id`', ('9' x 40) . '.1.1', '0.14.10-extra', "0.14.10\x1b[31m", '$(id)') {
        my ($ci, $ce, $pub, $log) = mk(after => $bad);
        my $r = $ci->run;
        is($r->{rc}, 0, 'a reply that is not a version is not a failure');
        like($r->{lines}[-2], qr/status=ready ctrl_exec=unreadable$/, 'ctrl_exec=unreadable');
        my $all = join "\n", @{ $r->{lines} }, @$log;
        ok(index($all, 'pwned') < 0 && index($all, '$(id)') < 0 && index($all, 'extra') < 0 && index($all, "\x1b") < 0 && index($all, '9' x 10) < 0, 'none of it is in a line, an event or a log');
        like($all, qr/after=unreadable upgraded=unknown/, 'nothing is claimed');
    }
    my ($ci, $ce) = mk(show => { ctrl_exec => 'x;y' });
    my $r = $ci->run;
    is($r->{rc}, 0, 'hostile text before the restart: ok');
    like(join("\n", @{ $r->{lines} }), qr/before=unchecked after=0\.14\.10/, 'a before that is not a version reads as unchecked');
}
{    # the second ask fails
    my ($ci) = mk(rc => { 'cnh-ips-show' => [0, 1] }, err => { 'cnh-ips-show' => ['', "boom\n"] });
    my $r = $ci->run;
    is($r->{rc}, 0, 'the version ask fails after the restart: still ok');
    like($r->{lines}[-2], qr/ctrl_exec=unreadable$/, 'unreadable, not claimed');
}
{    # a publish that cannot carry ctrl-exec is refused before anything is changed
    my ($ci, $ce, $pub) = mk(pubfail => HPS::CnhPublish::Error->new('notfound', 'package packages/ctrl-exec/ctrl-exec-latest.tar.gz not found (use --no-ctrl-exec to carry the tree alone)'));
    my $r = $ci->run;
    is($r->{rc}, 4, 'no ctrl-exec tarball on this IPS: not found (4)');
    is(scripts($ce), 'cnh-ips-show', 'nothing was fetched');
}

{    # the prune that ends the publish is reported in one line, and a failed one says so
    my ($ci, $ce, $pub) = mk();
    $pub->{prune} = { manifests_removed => 2, trees_removed => 3, bytes => 4096, kept_manifests => 5, kept_trees => 6, unreadable => 0, not_ours => 1, dry_run => 0 };
    my $r = $ci->run;
    like(join("\n", @{ $r->{lines} }), qr/^CARRY-IN prune: removed 2 manifests and 3 trees, 4096 bytes freed \(kept 5 manifests, 6 trees; not ours 1\)$/m, 'the carry-in reports what the prune removed');
    ($ci, $ce, $pub) = mk();
    $pub->{prune} = { error => 'boom' };
    $r = $ci->run;
    is($r->{rc}, 0, 'a failed prune does not fail the carry-in');
    like(join("\n", @{ $r->{lines} }), qr/^CARRY-IN prune not done: boom \(the publish is not affected\)$/m, '... and says so');
}

{    # a publish that reused the newest code-only manifest says so, and the carry-in goes on
    my ($ci, $ce, $pub, $log) = mk();
    $pub->{reused} = 1;
    my $r = $ci->run;
    is($r->{rc}, 0, 'a reused manifest: the carry-in still succeeds');
    my $all = join("\n", @{ $r->{lines} });
    like($all, qr/^CARRY-IN reused cnh-001 manifest=$MAN files=2 .*identical to the newest code-only manifest, published 2026-11-30T10:00:00Z; no new manifest or tarball was written\)$/m, 'a reused line');
    unlike($all, qr/^CARRY-IN published /m, '... and no published line');
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart cnh-ips-status cnh-ips-show', 'fetch and restart go on as before');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=2 fetched=2 restarted=yes", 'same result line');
}

# --- who ran it: the caller's name from ctrl-exec when there is one
{
    local $ENV{ENVEXEC_CALLER_NAME} = 'alice.ops';
    local $ENV{SUDO_USER} = 'sudoer';
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($mac, 'TYPE', 'CNH');
    $f->{reg}->host_set($mac, 'HOSTNAME', 'cnh-001');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', '10.1.2.3');
    my $ce = PingCE->new(out => { 'cnh-ips-show' => [show_line(), show_line(ctrl_exec => '0.14.10')], 'cnh-ips-bootstrap' => boot_line(),
        'cnh-ips-restart' => restart_line(), 'cnh-ips-status' => "IPS ready address=10.15.0.1\n" });
    my @log;
    my $ci = HPS::CarryIn->new(host => 'cnh-001', registry => $f->{reg}, runner => $ce, publisher => FakePub->new,
        logger => sub { push @log, "$_[0] $_[1]" }, now => sub { 1_800_000_000 }, sleep => sub { }, wait => 20);
    is($ci->run->{rc}, 0, 'ok with no by given');
    like((events(\@log))[0], qr/by alice\.ops: manifest=/, 'the event names the caller from ENVEXEC_CALLER_NAME');
    unlike(join("\n", @log), qr/sudoer|by operator/, '... not the sudo user, not "operator"');
}
{
    delete local $ENV{ENVEXEC_CALLER_NAME};
    local $ENV{SUDO_USER} = 'sudoer';
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($mac, 'TYPE', 'SCH');
    my @log;
    my $ci = HPS::CarryIn->new(host => $mac, registry => $f->{reg}, runner => PingCE->new, publisher => FakePub->new, logger => sub { push @log, "$_[0] $_[1]" });
    $ci->run;
    like((events(\@log))[0], qr/by sudoer: refused at step host/, 'without a caller name the chain is what it was: SUDO_USER');
}

done_testing;
