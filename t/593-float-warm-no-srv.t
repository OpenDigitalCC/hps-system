#!/usr/bin/env perl
# A warm host that has never served becomes ready with no hand step (docs/adr/0013-the-boot-server-floats.md, piece 4 continued; docs/BOOTSTRAP.md,
# "Adding a warm host"). The fixture host holds a replica and NO srv/. The warm loop (HPS::Float::Warm::once) brings the code (the real
# bootstrap-ips-seed --code), the resources (the real bootstrap-ips-resources, into <state>/resources.warm because there is no srv/) and the image (a
# shim that writes the record bootstrap-ips-load writes); the float daemon (hps-ips-float --once) reports ready=no before and ready=yes after, and no
# srv/ was made. Then a --takeover seed and a --from-replica seed each make srv/ and move the resources into srv/hps-resources. Files are fetched
# through file:// URLs; the hooks are the scripts' own test hooks. Nothing waits and nothing runs a service.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use JSON::PP qw(decode_json);
use Digest::SHA ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::State::Receive;
use HPS::Float::Ready;
use HPS::Float::Warm;
use HPS::Registry;
use HPS::Issues;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
local $ENV{HPS_ISSUES_NO_SYSLOG} = 1;
my $ROOT = "$Bin/..";
my $tmp = tempdir(CLEANUP => 1);
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }
sub sha_of { open(my $fh, '<:raw', $_[0]) or die; return Digest::SHA->new(256)->addfile($fh)->hexdigest }

my $STATE = "$tmp/state";
my $PERSIST = "$tmp/persist";
my $PUB = "$tmp/pub";
my $key = 'a1' x 32;
my $IMG_SHA = 'ab' x 32;

# --- the host: a replica, no srv/ -----------------------------------------------------------------------------------------------
my $rep = "$STATE/replica/current";
spit("$rep/hps-config/GENERATION", "40\n");
spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
spit("$rep/hps-config/float.key", "$key\n", 0600);
spit("$rep/ctrl-exec/conf/dispatcher.conf", "fixture\n");
my $entries = HPS::State::Receive::scan_tree($rep);
for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, 40, 'hostA', HPS::State::Receive::utc_now()));
spit("$PERSIST/bootstrap.conf", "STATE_MOUNT=$STATE\nHOST_NAME=hostB\nIPS_FLOAT=on\nHOST_ADDRESS=192.0.2.9/24\nIPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$IMG_SHA\n");

# --- the boot server's published files --------------------------------------------------------------------------------------------
make_path("$PUB/packages/cnh", "$PUB/packages/ips-resources", "$tmp/tree/scripts");
spit("$tmp/tree/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
spit("$tmp/tree/README", "code\n");
my $tar = "$PUB/packages/cnh/hps-system-0123456789abcdef.tar.gz";
system('tar', '-czf', $tar, '-C', "$tmp/tree", '.') == 0 or die 'tar';
my ($TSHA, $TSIZE) = (sha_of($tar), -s $tar);
spit("$PUB/packages/f.bin", "twelve bytes");
spit("$PUB/packages/g.bin", "another file of the set");
my $fl = sub { my ($f) = @_; return join("\t", 'F', 'core', "packages/$f", -s "$PUB/packages/$f", sha_of("$PUB/packages/$f"), '0644') . "\n" };
my $man = "# hps ips-resources manifest 1\n# set core files 2 links 0 dirs 1 bytes 1\nD\tcore\tdistros\n" . $fl->('f.bin') . $fl->('g.bin');
spit("$tmp/man.tsv", $man);
my ($MSHA, $MSIZE) = (sha_of("$tmp/man.tsv"), length $man);
spit("$PUB/packages/ips-resources/manifest-$MSHA.tsv", $man);

# --- shims and hooks -------------------------------------------------------------------------------------------------------------------
spit("$tmp/shim/systemctl", "#!/bin/sh\nexit 3\n", 0755);
spit("$tmp/shim/hps-state", "#!/bin/sh\nexit 0\n", 0755);
my %hook = (HPS_PERSIST => $PERSIST, HPS_IPS_DIR => $STATE, HPS_IPSCMD_NO_ROOT_CHECK => 1, HPS_IPSCMD_ALLOW_FILE_URL => 1, HPS_IPSCMD_STATE_MOUNTED => 1,
    HPS_IPSCMD_SYSTEMCTL => "$tmp/shim/systemctl", HPS_IPSCMD_STATE => "$tmp/shim/hps-state");
sub run_cmd {
    my ($env, @cmd) = @_;
    my $pid = open(my $p, '-|') // die;
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        %ENV = (PATH => $ENV{PATH}, %$env);
        exec { $cmd[0] } @cmd or exit 127;
    }
    local $/;
    my $out = <$p>;
    close $p;
    return ($? >> 8, $out // '');
}

# the float daemon, one round, and what ips-float then reports
sub free_port { require IO::Socket::INET; my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die; my $p = $s->sockport; close $s; return $p }
sub report {
    my $port = free_port();
    my ($rc, $out) = run_cmd({ HPS_PERSIST => $PERSIST, HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl", HPS_FLOAT_SECONDS => 1 },
        "$ROOT/bootstrap/scripts/hps-ips-float", 'run', '--once', '--state', $STATE, '--table', "$tmp/table.json", '--host', 'hostB', '--bridge', 'br-test',
        '--conf', "$PERSIST/bootstrap.conf", '--listen', "127.0.0.1:$port", '--send', "127.0.0.1:$port");
    die "the daemon failed: $out" if $rc;
    (my $rc2, $out) = run_cmd({ HPS_FLOAT_TABLE => "$tmp/table.json", HPS_FLOAT_SYSTEMCTL => "$tmp/shim/systemctl", HPS_IPS_DIR => $STATE, HPS_PERSIST => $PERSIST },
        "$ROOT/bootstrap/scripts/ips-float", '--json');
    return decode_json($out);
}

# --- the fake of the library the loop calls: the real seed and resources scripts, a shim for the load ------------------------------------------
{
    package FakeDeploy;
    sub new { return bless { calls => [] }, shift }
    sub ips_float { my ($s, %o) = @_; my $r = main::report(); return { rc => 0, stdout => JSON::PP->new->encode($r), stderr => '' } }
    sub archives { return ([ 'x', '/p', $IMG_SHA, 1 ]) }
    sub code_tarball { return { id => substr($TSHA, 0, 16) } }
    sub resources_id { return $MSHA }
    sub ips_image { my ($s, %o) = @_; push @{ $s->{calls} }, 'image'; return { rc => 0, stdout => '', stderr => '' } }
    sub ips_load {
        my ($s, %o) = @_;
        push @{ $s->{calls} }, 'load';
        main::spit("$STATE/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$IMG_SHA\nloaded=2026-12-10T10:00:00Z\n");
        return { rc => 0, stdout => '', stderr => '' };
    }
    sub ips_seed {
        my ($s, %o) = @_;
        die 'not --code' unless $o{code} && $o{apply};
        push @{ $s->{calls} }, 'seed-code';
        my ($rc, $out) = main::run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-seed", '--code', '--system-url', "file://$tar", '--system-sha256', $TSHA, '--system-size', $TSIZE, '--apply');
        return { rc => $rc, stdout => $out, stderr => '' };
    }
    sub ips_resources {
        my ($s, %o) = @_;
        die 'not --all' unless $o{all} && $o{apply};
        push @{ $s->{calls} }, 'resources';
        my ($rc, $out) = main::run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-resources", '--base-url', "file://$PUB",
            '--manifest-url', "file://$PUB/packages/ips-resources/manifest-$MSHA.tsv", '--manifest-sha256', $MSHA, '--manifest-size', $MSIZE, '--set', 'core', '--apply');
        return { rc => $rc, stdout => $out, stderr => '' };
    }
}

# --- before: warm, not ready, no srv/ --------------------------------------------------------------------------------------------------------
my $r0 = report();
is($r0->{role}, 'warm', 'the host holds a verified replica with the key: it is warm');
is($r0->{ready}, 'no', '... and is not ready: ready=no');
is_deeply([ sort map { $_->{item} } @{ $r0->{missing} } ], [qw(code image resources)], '... missing the code, the image and the resources');
ok(!-e "$STATE/srv", '... and it has no srv/');

# --- the loop alone ---------------------------------------------------------------------------------------------------------------------------
my $base = "$tmp/boot/hps-config";
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->host_set('525400000012', TYPE => 'BSL');
$reg->host_set('525400000012', HOSTNAME => 'hostB');
$reg->host_set('525400000012', ctrl_exec_paired_at => 1799999000);
$reg->host_set('525400000012', ips_float => 'on');    # a float instance: what hps-bootstrap ips-float HOST --enable --apply records
my $issues = HPS::Issues->new(registry => $reg, now => sub { 1_800_000_000 }, logger => sub { });
my @log;
my $d = FakeDeploy->new;
my $r = HPS::Float::Warm::once(registry => $reg, deploy => $d, issues => $issues, interval => 300, now => sub { 1_800_000_000 }, mem => {},
    logger => sub { push @log, "$_[0] $_[1]" });
is($r->{action}, 'passed', 'one pass of the warm loop');
is_deeply($r->{failed}, {}, '... nothing failed: the code seed and the resources delivery work with no srv/');
is_deeply($r->{done}{hostB}, [qw(image code resources)], '... the image, the code and the resources were brought');
ok(!-e "$STATE/srv", '... and no srv/ was made for the delivery');
ok(-x "$STATE/hps-system/scripts/run-hps.sh", 'the code is in hps-system/');
like(slurp("$STATE/ips-seed.meta"), qr/^code_sha256=\Q$TSHA\E$/m, '... and ips-seed.meta records it');
is(slurp("$STATE/resources.warm/packages/f.bin"), 'twelve bytes', 'the resources are in resources.warm/');
ok(-e "$STATE/resources.warm/.ips-resources/complete", '... with the delivery record');
my $r1 = report();
is($r1->{ready}, 'yes', 'the daemon now reports ready=yes: by the loop alone');
is_deeply($r1->{missing}, [], '... nothing is missing');
is($r1->{has}{resources}, $MSHA, '... and it holds the manifest of the boot server');
my $res = HPS::Float::Ready::resources($STATE);
is($res->{manifest}, $MSHA, 'HPS::Float::Ready reads the record where the resources are');
# a missing file in resources.warm is seen
rename("$STATE/resources.warm/packages/g.bin", "$STATE/g.hold") or die;
my ($none, $why) = HPS::Float::Ready::resources($STATE);
like($why, qr/1 of the files of the sets are not there: packages\/g\.bin/, 'a file missing from resources.warm makes the host not ready');
rename("$STATE/g.hold", "$STATE/resources.warm/packages/g.bin") or die;
# a second pass with everything held does nothing
$d = FakeDeploy->new;
$r = HPS::Float::Warm::once(registry => $reg, deploy => $d, issues => $issues, interval => 300, now => sub { 1_800_000_300 }, mem => {}, logger => sub { });
is_deeply($d->{calls}, [], 'a second pass sends nothing: the ids are the same');

# --- the seeds make srv/ and take the resources with them -----------------------------------------------------------------------------------------
my $before = join "\n", map { "$_ " . sha_of("$STATE/resources.warm/$_") } sort qw(packages/f.bin packages/g.bin);
my ($rc, $out) = run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-seed", '--takeover');
is($rc, 0, 'a --takeover dry run');
like($out, qr/resources\.warm .* is moved to srv\/hps-resources/, '... says the resources move');
ok(!-e "$STATE/srv", '... and makes nothing');
($rc, $out) = run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-seed", '--takeover', '--apply');
is($rc, 0, 'a --takeover seed with --apply');
ok(-d "$STATE/srv/hps-config", '... makes srv/ from the replica');
ok(!-e "$STATE/resources.warm", '... resources.warm is gone');
is(join("\n", map { "$_ " . sha_of("$STATE/srv/hps-resources/$_") } sort qw(packages/f.bin packages/g.bin)), $before, '... and srv/hps-resources holds the same files');
ok(-e "$STATE/srv/hps-resources/.ips-resources/complete", '... with the delivery record');
my $r2 = HPS::Float::Ready::resources($STATE);
is($r2->{manifest}, $MSHA, 'HPS::Float::Ready finds the resources in srv/hps-resources now');
ok(!-e "$STATE/srv.prev", '... and no srv.prev came of it (there was no srv)');

# --from-replica takes them as well
remove_tree("$STATE/srv", "$STATE/srv.prev");
make_path("$STATE/resources.warm/packages", "$STATE/resources.warm/.ips-resources");
spit("$STATE/resources.warm/packages/f.bin", "twelve bytes");
spit("$STATE/resources.warm/.ips-resources/complete", "manifest_sha256=$MSHA\nsets=core\nat=x\n");
($rc, $out) = run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-seed", '--from-replica', '--ips-generation', '40', '--apply');
is($rc, 0, 'a --from-replica seed with --apply');
is(slurp("$STATE/srv/hps-resources/packages/f.bin"), 'twelve bytes', '... moves resources.warm to srv/hps-resources');
ok(!-e "$STATE/resources.warm", '... and leaves none behind');

# --- a srv/ that holds resources keeps them; resources.warm is left and said ------------------------------------------------------------------
make_path("$STATE/resources.warm");
spit("$STATE/resources.warm/stray", "x");
($rc, $out) = run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-seed", '--takeover', '--apply');
is($rc, 0, 'a seed where srv/ already holds resources');
is(slurp("$STATE/srv/hps-resources/packages/f.bin"), 'twelve bytes', '... keeps them');
like($out, qr/resources\.warm is left where it is/, '... and says resources.warm is left');

# --- with srv/ the resources go where they always went --------------------------------------------------------------------------------------------
remove_tree("$STATE/resources.warm");
($rc, $out) = run_cmd(\%hook, "$ROOT/bootstrap/scripts/bootstrap-ips-resources", '--base-url', "file://$PUB",
    '--manifest-url', "file://$PUB/packages/ips-resources/manifest-$MSHA.tsv", '--manifest-sha256', $MSHA, '--manifest-size', $MSIZE, '--set', 'core', '--apply');
is($rc, 0, 'ips-resources on a host with srv/');
ok(!-e "$STATE/resources.warm", '... writes no resources.warm');

done_testing;
