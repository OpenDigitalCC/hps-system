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
my $MAN16 = substr($MAN, 0, 16);    # events and logs carry 16 hex: a 64-hex run is withheld by hps-log

package PingCE {
    our @ISA = ('FakeCE');
    sub new { my ($c, %o) = @_; my $s = FakeCE::new($c, %o); $s->{ping} = exists $o{ping} ? $o{ping} : 1; return $s }
    sub ping { return $_[0]{ping} }
}
package FakePub {
    sub new { return bless { calls => [], fail => $_[1] }, $_[0] }
    sub publish_code_only {
        my $s = shift;
        push @{ $s->{calls} }, 'publish';
        die $s->{fail} if $s->{fail};
        return { sha256 => $MAN, manifest => '/x', url => "packages/cnh/manifest-$MAN.json", files => 1, commit => 'f' x 40,
                 tarball => { path => 'hps-system.tar.gz', url => 'packages/cnh/hps-system-aaaaaaaaaaaaaaaa.tar.gz', sha256 => $TAR, size => 5000 } };
    }
    sub code_only_plan {
        my ($s, %o) = @_;
        push @{ $s->{calls} }, 'plan';
        return { commit => 'unknown', tarball => { sha256 => $TAR, size => 5000, url => 'x' } };
    }
}

sub show_line { my %a = (run => 'recorded', image => 'docker.io/library/ips-hps:latest', iface => 'enp2s0', address => '10.15.0.1/24', tree => $OLD, applied => $OLD, @_);
    return "IPS-STATE run=$a{run} image=$a{image} iface=$a{iface} address=$a{address} tree=$a{tree} applied=$a{applied}\n" }
sub boot_line { return "BOOTSTRAP $MAN files=1 fetched=1 present=0 replaced=0\n" }
sub restart_line { my $t = shift // $TAR; return "IPS restarted image=docker.io/library/ips-hps:latest iface=enp2s0 address=10.15.0.1/24 tree=$t\n" }

sub mk {
    my (%o) = @_;
    my $f = StorageFixture::setup();
    $f->{reg}->host_set($mac, 'TYPE', $o{type} // 'CNH');
    $f->{reg}->host_set($mac, 'HOSTNAME', 'cnh-001');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', '10.1.2.3');
    my %out = (
        'cnh-ips-show'      => show_line(%{ $o{show} || {} }),
        'cnh-ips-bootstrap' => boot_line(),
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
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-restart cnh-ips-status', 'steps in order: show, bootstrap, restart, status');
    is_deeply($pub->{calls}, ['publish'], 'one publish, before the bootstrap');
    my @c = $ce->calls;
    is_deeply($c[1]{args}, ['http://10.1.2.3', $MAN], 'bootstrap gets this IPS as base and the manifest hash');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=1 fetched=1 restarted=yes", 'the last line');
    like($r->{lines}[-2], qr/^CARRY-IN check cnh-001: files=verified\(bootstrap, sha256\) container_tree=match status=ready$/, 'the check line says which proofs hold');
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
    is(scripts($ce), 'cnh-ips-show cnh-ips-bootstrap cnh-ips-run cnh-ips-status', 'cnh-ips-run (which records) replaces cnh-ips-restart');
    is_deeply(($ce->calls)[2]{args}, ['docker.io/library/ips-hps:latest', 'enp2s0', '10.15.0.1/24'], 'with the three values');
    like($r->{lines}[-2], qr/container_tree=unchecked status=ready/, 'the container tree is NOT claimed checked');
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=1 fetched=1 restarted=yes", 'still ok');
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
    is(last_line($r), "CARRY-IN ok cnh-001 manifest=$MAN files=1 fetched=1 restarted=no", 'restarted=no');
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
    is(last_line($r), "CARRY-IN dry-run cnh-001 files=1 tarball=$TAR bytes=0 restart=yes", 'the last line');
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

done_testing;
