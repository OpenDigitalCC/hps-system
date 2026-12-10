#!/usr/bin/env perl
# Warm readiness (docs/adr/0013-the-boot-server-floats.md, piece 4): HPS::Float::Ready reads what a warm instance holds (the code, the image in
# the store, the resources) and the float daemon reports ready: yes only when those and the replica are there; ips-float shows what is missing.
# Fixtures only: files under a temporary directory, the daemon run once.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Float;
use HPS::Float::Ready;
use HPS::State::Receive;

my $tmp = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
sub spit { my ($p, $t, $m) = @_; make_path($p =~ s{/[^/]+\z}{}r); open(my $fh, '>', $p) or die "$p: $!"; print {$fh} $t; close $fh; chmod $m // 0644, $p }
sub free_port { require IO::Socket::INET; my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => 0) or die; my $p = $s->sockport; close $s; return $p }
sub slurp { open(my $fh, '<', $_[0]) or return ''; local $/; return scalar <$fh> }

my $sha = 'ab' x 32;
my $conf = "$tmp/bootstrap.conf";
spit($conf, "IPS_IMAGE=hps-ips:1\nIPS_IMAGE_SHA256=$sha\nIPS_IMAGE_ARCHIVE=/hps-persist/ips-image/x.tar\n");
my $st = "$tmp/state";
sub names { my ($r) = @_; return join(',', map { $_->[0] } @{ $r->{missing} }) }

# --- nothing there: the three are missing, each with its reason ------------------------------------------------------------------------
my $r = HPS::Float::Ready::check($st, conf => $conf);
is(names($r), 'code,image,resources', 'an empty state volume: code, image and resources are missing');
like($r->{missing}[0][1], qr/never put there/, '... each with its reason');

# --- the code --------------------------------------------------------------------------------------------------------------------------
spit("$st/ips-seed.meta", "generation=3\ncode_sha256=" . ('c1' x 32) . "\ncode_at=2026-12-10T10:00:00Z\n");
$r = HPS::Float::Ready::check($st, conf => $conf);
is(names($r), 'code,image,resources', 'a seed record and no hps-system: the code is still missing');
like($r->{missing}[0][1], qr/run-hps\.sh is not there/, '... and says why');
spit("$st/hps-system/scripts/run-hps.sh", "#!/bin/sh\n", 0755);
$r = HPS::Float::Ready::check($st, conf => $conf);
is(names($r), 'image,resources', 'the code is there');
is($r->{code}{id}, 'c1' x 8, '... its id is the first 16 digits of the tarball sha256');
spit("$st/ips-seed.meta", "hps_system_sha256=" . ('f2' x 32) . "\n");
is(HPS::Float::Ready::check($st, conf => $conf)->{code}{id}, 'f2' x 8, 'a seed record that has only hps_system_sha256 names the code too');

# --- the image -----------------------------------------------------------------------------------------------------------------------------
spit($conf . '.none', "HOST_NAME=x\n");
like(HPS::Float::Ready::check($st, conf => "$conf.none")->{missing}[0][1], qr/names no boot server image/, 'no image in bootstrap.conf: said');
like(HPS::Float::Ready::check($st, conf => $conf)->{missing}[0][1], qr/not loaded into the container store/, 'an image named and not loaded: said');
spit("$st/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=" . ('00' x 32) . "\nloaded=2026-12-10T10:00:00Z\n");
like(HPS::Float::Ready::check($st, conf => $conf)->{missing}[0][1], qr/another one than bootstrap\.conf names/, 'an image of another archive: not the one named');
spit("$st/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$sha\nloaded=2026-12-10T10:00:00Z\n");
$r = HPS::Float::Ready::check($st, conf => $conf);
is(names($r), 'resources', 'the image of bootstrap.conf is loaded');
is($r->{image}{id}, 'e5' x 32, '... with the id the store gave it');

# --- the resources -------------------------------------------------------------------------------------------------------------------------------
like($r->{missing}[0][1], qr/no complete delivery is recorded/, 'no record of a complete delivery: said');
my $rec = "$st/srv/hps-resources/.ips-resources";
spit("$rec/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a,set-b\nat=2026-12-10T10:00:00Z\n");
spit("$rec/set-a.want", "D\tset-a\nF\tset-a/one\t5\nL\tset-a/ln\tone\n");
spit("$rec/set-b.want", "F\tset-b/two\t5\nF\tset-b/three\t5\nF\tset-b/four\t5\nF\tset-b/five\t5\nF\tset-b/six\t5\nF\tset-b/seven\t5\n");
$r = HPS::Float::Ready::check($st, conf => $conf);
like($r->{missing}[0][1], qr/\A9 of the files of the sets are not there: set-a, set-a\/one, set-a\/ln, set-b\/two, set-b\/three, and 4 more\z/, 'a delivery recorded and its files not there: counted, five named');
make_path("$st/srv/hps-resources/set-a", "$st/srv/hps-resources/set-b");
spit("$st/srv/hps-resources/set-a/one", "12345");
symlink('one', "$st/srv/hps-resources/set-a/ln");
spit("$st/srv/hps-resources/set-b/$_", "12345") for qw(two three four five six);
$r = HPS::Float::Ready::check($st, conf => $conf);
like($r->{missing}[0][1], qr/\A1 of the files of the sets are not there: set-b\/seven\z/, 'one file short: that file is named');
spit("$st/srv/hps-resources/set-b/seven", "12345");
$r = HPS::Float::Ready::check($st, conf => $conf);
is(names($r), '', 'every file, directory and link of the sets is there: nothing is missing');
is($r->{resources}{manifest}, 'd4' x 32, '... and the manifest of the delivery is known');
spit("$rec/set-b.want", "F\t../../../etc/passwd\t5\nF\t/etc/passwd\t5\n");
is(names(HPS::Float::Ready::check($st, conf => $conf)), '', 'a record that names a path outside hps-resources is not followed');

# --- the ips-image set and a set with nothing to supply ---------------------------------------------------------------------------------------------
# a delivery whose sets leave out an empty set (a boot server with no image archive or no nix cache supplies the rest) is complete: ready asks only
# for the files of the sets the record names
spit("$rec/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a,set-b\nat=2026-12-10T10:00:00Z\n");
spit("$rec/set-b.want", "F\tset-b/two\t5\n");
is(names(HPS::Float::Ready::check($st, conf => $conf)), '', 'a delivery of the sets that had something (no ips-image, no nix-cache in its record) is complete');
# a delivery that names ips-image: its archive and .sha256 have to be there
spit("$rec/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a,set-b,ips-image\nat=2026-12-10T10:00:00Z\n");
spit("$rec/ips-image.want", "F\tpackages/cnh/hps-container-bbbb2222.tar\t5\nF\tpackages/cnh/hps-container-bbbb2222.tar.sha256\t5\n");
$r = HPS::Float::Ready::check($st, conf => $conf);
like($r->{missing}[0][1], qr{\A2 of the files of the sets are not there: packages/cnh/hps-container-bbbb2222\.tar, packages/cnh/hps-container-bbbb2222\.tar\.sha256\z}, 'a host that lacks the ips-image files is told so, as for any set');
spit("$st/srv/hps-resources/packages/cnh/hps-container-bbbb2222.tar", "12345");
spit("$st/srv/hps-resources/packages/cnh/hps-container-bbbb2222.tar.sha256", "12345");
is(names(HPS::Float::Ready::check($st, conf => $conf)), '', 'with the archive and its .sha256 there, nothing is missing');
spit("$rec/complete", "manifest_sha256=" . ('d4' x 32) . "\nsets=set-a,set-b\nat=2026-12-10T10:00:00Z\n");
unlink "$rec/ips-image.want";

# --- the daemon: a warm host reports ready only with all four --------------------------------------------------------------------------------
spit("$rec/set-b.want", "F\tset-b/two\t5\n");
my $key = 'a1' x 32;
my $rep = "$st/replica/current";
spit("$rep/hps-config/GENERATION", "40\n");
spit("$rep/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
spit("$rep/hps-config/float.key", "$key\n", 0600);
my $entries = HPS::State::Receive::scan_tree($rep);
for my $p (keys %$entries) { $entries->{$p}{sha} = HPS::State::Receive::sha_file("$rep/$p") if $entries->{$p}{kind} eq 'f' }
spit("$rep/MANIFEST", HPS::State::Receive::manifest_text($entries, 40, 'hostA', HPS::State::Receive::utc_now()));
spit("$tmp/systemctl", "#!/bin/sh\necho inactive\nexit 3\n", 0755);
sub run_daemon {
    my ($table) = @_;
    my $pid = fork() // die;
    if (!$pid) {
        open(STDERR, '>', "$tmp/err");
        open(STDOUT, '>', "$tmp/out");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => $tmp, HPS_FLOAT_SYSTEMCTL => "$tmp/systemctl");
        exec("$ROOT/bootstrap/scripts/hps-ips-float", 'run', '--once', '--state', $st, '--table', $table, '--host', 'hostB', '--bridge', 'br-test', '--rank', 100,
            '--conf', $conf, '--listen', "127.0.0.1:" . free_port()) or exit 127;
    }
    waitpid($pid, 0);
    return $? >> 8;
}
sub reader {
    my ($table, @a) = @_;
    local $ENV{HPS_FLOAT_TABLE} = $table;
    local $ENV{HPS_FLOAT_SYSTEMCTL} = "$tmp/systemctl";
    open(my $p, '-|', "$ROOT/bootstrap/scripts/ips-float", @a) or die;
    local $/;
    my $o = <$p>;
    close $p;
    return $o;
}
# the image of the store is lost: the record names another archive
spit("$st/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=" . ('00' x 32) . "\n");
is(run_daemon("$tmp/t1.json"), 0, 'the daemon ran once');
my $t = HPS::Float::peers_read("$tmp/t1.json");
is($t->{role}, 'warm', 'a verified replica with the key: warm');
is($t->{ready}, 'no', '... and not ready: the image is not the one named');
is_deeply($t->{missing}, ['image'], '... the table says what is missing');
like($t->{missing_why}{image}, qr/another one than bootstrap\.conf names/, '... and why');
my $out = reader("$tmp/t1.json");
like($out, qr/^float: generation 40   ready no   rank 100$/m, 'ips-float shows ready no');
like($out, qr/^float: missing image: the image loaded is another one than bootstrap\.conf names/m, '... and what is missing');
unlike($out, qr/float: warm ready/, '... and not that it is ready');
my $j = JSON::PP->new->decode(reader("$tmp/t1.json", '--json'));
is($j->{missing}[0]{item}, 'image', '--json: missing[] names the item');
is($j->{has}{code}, 'f2' x 8, '... and has holds the code id held');
spit("$st/image-loaded", "image=hps-ips:1\nimage_id=" . ('e5' x 32) . "\narchive_sha256=$sha\n");
is(run_daemon("$tmp/t2.json"), 0, 'the daemon ran again');
$t = HPS::Float::peers_read("$tmp/t2.json");
is($t->{ready}, 'yes', 'all four hold: ready yes');
is_deeply($t->{missing}, [], '... nothing is missing');
like(reader("$tmp/t2.json"), qr/^float: warm ready: the replica, the code, the image and the resources are there$/m, 'ips-float says so');
unlink "$st/hps-system/scripts/run-hps.sh";
is(run_daemon("$tmp/t3.json"), 0, 'once more, with the code gone');
$t = HPS::Float::peers_read("$tmp/t3.json");
is_deeply([ $t->{ready}, @{ $t->{missing} } ], [ 'no', 'code' ], 'ready no, the code is missing');

# the beacon carries the same flag
{
    my $d = HPS::Float::pack_beacon(key => $key, cluster => 'lab', host => 'hostB', role => 'warm', generation => 40, rank => 100, ready => $t->{ready}, boot_id => 'x', seq => 1);
    my $p = HPS::Float::unpack_beacon($d, key => $key, cluster => 'lab');
    is($p->{ready}, 'no', 'the beacon of that daemon says ready no');
}

done_testing;
