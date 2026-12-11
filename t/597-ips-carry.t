#!/usr/bin/env perl
# New code and package sets for the boot server of a layer host (docs/BOOTSTRAP.md, "New code and package sets for a boot server on a layer host"):
# the source side (hps-node carry-publish, HPS::CarryIn::publish, with the real HPS::CnhPublish on fixture trees), the verb of the receiving side
# (HPS::Bootstrap::Deploy::ips_carry with a fake runner) and, between them, the whole path with the real layer script bootstrap-ips-carry: the
# manifest is published here, the script fetches it through a shim of curl that serves the source's resources, and hps-bootstrap image-import then
# finds the sets in the place the script laid them. The layer script's own cases are scripts/tests/test_bsl4_24_ips_carry.bats.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use JSON::PP;
use HPS::Registry;
use HPS::CarryIn;
use HPS::CnhPublish;
use HPS::Bootstrap::Deploy;

my $root = tempdir('icarry.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_BOOTSTRAP_NO_SYSLOG} = 1;
$ENV{HPS_NODE_NO_SYSLOG} = 1;
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl2' ]);
$reg->host_set('525400aabb03', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);

sub spew { my ($f, $t) = @_; make_path($f =~ m{^(.*)/[^/]+$}); open(my $h, '>', $f) or die "$f: $!"; print {$h} $t; close $h }
sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or die "$f: $!"; local $/; my $t = <$h>; close $h; return $t }
sub run_sh { my ($cmd) = @_; my $rc = system("$cmd > $root/out 2> $root/err < /dev/null"); return ($rc >> 8, slurp("$root/out"), slurp("$root/err")) }

# ---- the source: a tree, a package set, the layer image sets (image-export makes them)
my $sys = "$root/sys";
my $src = "$root/src";
spew("$sys/scripts/run-hps.sh", "#!/bin/sh\n# the new code\n");
chmod 0755, "$sys/scripts/run-hps.sh";
spew("$sys/lib/a.pm", "a\n");
spew("$sys/.git/HEAD", "ref\n");
spew("$sys/tmp/scratch", "scratch\n");
spew("$sys/log/old.log", "log\n");
spew("$src/packages/debian-bsl/13.7/a.deb", "deb one\n");
spew("$src/packages/debian-bsl/13.7/b.deb", "deb two\n");
my $pub0 = HPS::CnhPublish->new(resources => $src, system => $sys);
$pub0->index_dir('debian-bsl:13.7');
# the image sets
my ($VER, $ID) = ('0123456789ab', 'cafe0002');
{
    my $d = "$src/bootstrap/$VER";
    my %c = (vmlinuz => "kernel $VER", initrd => "initrd $VER", 'rootfs.squashfs' => "rootfs $VER" . ('x' x 100), 'packages.list' => "pkg\t1\tamd64\n");
    spew("$d/$_", $c{$_}) for keys %c;
    my %files = map { ($_ => { size => length $c{$_}, sha256 => sha256_hex($c{$_}) }) } keys %c;
    my $m = JSON::PP->new->canonical->pretty->encode({ schema => 'hps-bootstrap/1', version => $VER, files => \%files });
    spew("$d/manifest.json", $m);
    $c{'manifest.json'} = $m;
    spew("$d/SHA256SUMS", join('', map { sha256_hex($c{$_}) . "  $_\n" } qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json)));
    my $body = "docker archive $ID";
    spew("$src/packages/cnh/hps-container-$ID.tar", $body);
    spew("$src/packages/cnh/hps-container-$ID.tar.sha256", sha256_hex($body) . "  hps-container-$ID.tar\n");
}
{
    my ($rc, $out, $err) = run_sh("HPS_RESOURCES=$src $^X $Bin/../bin/hps-bootstrap image-export --apply");
    is($rc, 0, 'image-export makes the layer image set and the container archive set') or diag $err;
}

# ---- the source side: carry-publish
my @log;
my $ci = HPS::CarryIn->new(registry => $reg, runner => bless({}, 'NoRunner'), publisher => HPS::CnhPublish->new(resources => $src, system => $sys),
    logger => sub { push @log, "$_[0] $_[1]" }, by => 'op1');
my $r = $ci->publish(dry_run => 1, packages => [ 'debian-bsl:13.7' ]);
is($r->{rc}, 0, 'a dry run is rc 0');
like($r->{lines}[-1], qr/^CARRY-PUBLISH dry-run files=4 bytes=\d+ tarball=[0-9a-f]{64} package_sets=1 package_files=3 package_bytes=\d+$/, 'the dry run says the files, bytes and sets');
is(scalar(my @none = (glob("$src/packages/cnh/manifest-*"), glob("$src/packages/cnh/hps-system-*"))), 0, 'a dry run publishes nothing');
is(scalar(@log), 0, 'and logs no event');

$r = $ci->publish(packages => [ 'debian-bsl:13.7', "bsl-image:$VER", "ips-image:$ID" ]);
is($r->{rc}, 0, 'carry-publish is rc 0') or diag join("\n", @{ $r->{lines} });
my ($last) = $r->{lines}[-1];
like($last, qr/^CARRY-PUBLISH ok manifest=([0-9a-f]{64}) files=(\d+) bytes=(\d+) tarball=[0-9a-f]{64} commit=\S+ package_sets=3 package_files=\d+$/, 'the last line is CARRY-PUBLISH ok with the manifest sha256, files and bytes');
my ($sum, $nfiles) = $last =~ /manifest=([0-9a-f]{64}) files=(\d+)/;
is($nfiles, 1 + 3 + 7 + 3, 'the files are the tarball and the three sets (each with its manifest.json)') or diag $last;
ok(-f "$src/packages/cnh/manifest-$sum.json", 'the manifest is served at packages/cnh/manifest-<sha256>.json');
is(sha256_hex(slurp("$src/packages/cnh/manifest-$sum.json")), $sum, 'and its sha256 is its name');
my $doc = decode_json(slurp("$src/packages/cnh/manifest-$sum.json"));
is($doc->{schema}, 'hps-cnh-manifest/1', 'the manifest is the one carry-in makes');
ok(!grep({ $_->{path} =~ /ctrl-exec/ } @{ $doc->{files} }), 'no ctrl-exec tarball is carried');
is($doc->{files}[0]{path}, 'hps-system.tar.gz', 'the tarball is first');
my ($tar) = glob("$src/packages/cnh/hps-system-*.tar.gz");
my $list = `tar -tzf $tar`;
like($list, qr{^\./scripts/run-hps\.sh$}m, 'the tarball holds the tree');
unlike($list, qr{\.git|(^|/)tmp(/|$)|(^|/)log(/|$)}m, 'and leaves out .git, tmp and log, as the CNH path does');
ok(!grep({ /[0-9a-f]{64}/ } @log), 'no log or event line holds 64 hex digits') or diag join("\n", @log);
ok((grep { /HPS-EVENT pri=info kind=node subject=\S+ state=done hps-node carry-publish: by op1: manifest=[0-9a-f]{16} / } @log), 'one event line records the act');
ok(!grep({ /secret|passw|token|credential|psk|private|\bkey\b/i } @log), 'no word a log reader withholds');

my $again = $ci->publish(packages => [ 'debian-bsl:13.7', "bsl-image:$VER", "ips-image:$ID" ]);
like($again->{lines}[-1], qr/manifest=\Q$sum\E /, 'the same files give the same manifest');
ok((grep { /reused/ } @{ $again->{lines} }), '... and the line says it was reused');

my $bad = $ci->publish(packages => [ 'nosuch:1' ]);
is($bad->{rc}, 4, 'a set that is not there is exit 4');
like($bad->{lines}[-1], qr/^CARRY-PUBLISH refused step=publish .*nothing was published$/, 'and says nothing was published');
$bad = $ci->publish(packages => [ 'a:b:c' ]);
is($bad->{rc}, 2, 'a set argument that is not NAME:VERSION is exit 2');
{
    my $f = "$src/packages/debian-bsl/13.7/b.deb";
    my $keep = slurp($f);
    spew($f, "deb TWO\n");
    $bad = $ci->publish(packages => [ 'debian-bsl:13.7' ]);
    is($bad->{rc}, 3, 'a set file that differs from its manifest.json is exit 3');
    spew($f, $keep);
}

# ---- the verb of the receiving side
my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call {
        my ($s, %c) = @_;
        push @calls, \%c;
        return { rc => 0, stdout => $main::FLOAT{ $c{mac} } // '{}', stderr => '' } if $c{script} eq 'ips-float';
        return { rc => ($main::RC // 0), stdout => ($main::OUT // ''), stderr => '' };
    }
}
my @elog;
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new, logger => sub { push @elog, "$_[0] $_[1]" });
sub refused {
    my ($code, $re, $what, $sub) = @_;
    my $n = grep { $_->{script} ne 'ips-float' } @calls;    # a read of a peer's float report is no change
    my $ok = eval { $sub->(); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH', "refused: $what");
    is($e->{code}, $code, "$what: exit $code") if ref $e eq 'HASH';
    like($e->{msg}, $re, "$what: the message names it") if ref $e eq 'HASH';
    is(scalar(grep { $_->{script} ne 'ips-float' } @calls), $n, "$what: no call reached the host");
}
my $FROM = 'http://192.0.2.9:8080';
refused(3, qr/does not know which layer host/, 'the cluster names no active host', sub { $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum) });
$reg->cluster_set('c1', 'ips_active_host', 'bsl1');
refused(3, qr/is not the layer host this boot server runs on \(bsl1/, 'a host that is not the active one', sub { $d->ips_carry(host => 'bsl2', from => $FROM, manifest => $sum) });
refused(3, qr/not a bootstrap layer host/, 'a host that is not TYPE BSL', sub { $d->ips_carry(host => 'tch1', from => $FROM, manifest => $sum) });
refused(4, qr/no host named nobody/, 'no such host', sub { $d->ips_carry(host => 'nobody', from => $FROM, manifest => $sum) });
for my $from ('http://carry.example', 'http://carry.example:8080', 'http://192.0.2.9/x', 'http://192.0.2.9:8080/', 'https://192.0.2.9', 'http://user@192.0.2.9',
    'http://user:pw@192.0.2.9:80', 'http://192.0.2.9:0', 'http://192.0.2.9:99999', 'http://192.0.2.9:080', 'http://192.0.2.256', 'ftp://192.0.2.9', '192.0.2.9', 'http://192.0.2.9?x=1') {
    refused(2, qr/--from is http:\/\/A\.B\.C\.D\[:PORT\]/, "--from $from", sub { $d->ips_carry(host => 'bsl1', from => $from, manifest => $sum) });
}
for my $m ('abc', substr($sum, 0, 63), "${sum}0", uc($sum), 'g' . substr($sum, 1)) {
    refused(2, qr/--manifest is 64 lowercase hex digits/, '--manifest ' . substr($m, 0, 12), sub { $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $m) });
}
refused(2, qr/--from and --manifest are required/, 'no --from', sub { $d->ips_carry(host => 'bsl1', manifest => $sum) });

$r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum);
is($calls[-1]{script}, 'bootstrap-ips-carry', 'the verb runs the layer script bootstrap-ips-carry');
is("@{ $calls[-1]{args} }", "--from $FROM --manifest $sum", 'a dry run: --from and --manifest, no --apply');
is(scalar(@elog), 0, 'a dry run writes no event line');
$main::OUT = "IPS-CARRY manifest=" . substr($sum, 0, 16) . " files=4 bytes=10 sets=1 code=replaced restart=scheduled done\n";
$r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1);
is("@{ $calls[-1]{args} }", "--from $FROM --manifest $sum --apply", '--apply is passed');
is("@{ $r->{notes} }" =~ /ips-status bsl1/ ? 1 : 0, 1, 'the verb says how to check');
$r = $d->ips_carry(host => '525400aabb01', from => $FROM, manifest => $sum, apply => 1, no_restart => 1);
is("@{ $calls[-1]{args} }", "--from $FROM --manifest $sum --no-restart --apply", '--no-restart goes before --apply; a MAC names the host as well');
is(scalar(@{ $r->{notes} }), 0, 'with --no-restart there is no note about the restart');
is(scalar(@elog), 2, 'each --apply writes one event line');
like($elog[0], qr/^info HPS-EVENT pri=info kind=boot subject=bsl1 state=done hps-bootstrap ips-carry bsl1: by \S+: manifest=\Q@{[ substr($sum, 0, 16) ]}\E from \Q$FROM\E$/, 'the event line carries 16 hex digits');
ok(!grep({ /[0-9a-f]{64}/ } @elog), 'and no 64 hex digits');
ok(!grep({ /secret|passw|token|credential|psk|private|\bkey\b/i } @elog), 'and no word a log reader withholds');
{
    local $main::RC = 3;
    local $main::OUT = '';
    $r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1);
    is($r->{rc}, 3, 'the exit code of the script is the verb\'s');
    like($elog[-1], qr/^warning HPS-ALERT pri=warning kind=boot subject=bsl1 state=refused .*: exit 3$/, 'a refusal is an event of its own');
}

# a floating pair: the restart is refused while a peer is warm and not held, or this host has IPS_FLOAT=on
{
    $reg->host_set('525400aabb02', 'ctrl_exec_paired_at', '2026-01-01T00:00:00Z');
    $main::OUT = "IPS-CARRY manifest=" . substr($sum, 0, 16) . " files=4 bytes=10 sets=1 code=replaced restart=scheduled done\n";
    my $n = @calls;
    $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1);
    is(scalar(grep { $_->{script} eq 'ips-float' } @calls[$n .. $#calls]), 0, 'a peer that is not a float instance (ips_float unset) is not asked');
    $reg->host_set('525400aabb02', 'ips_float', 'on');
    local %main::FLOAT = ('525400aabb02' => '{"role":"warm","held":"no","switch":"on"}');
    refused(3, qr/^nothing was changed: bsl2 is warm and not held.*hps-bootstrap ips-float bsl2 --hold --apply/, 'a warm peer that is not held', sub { $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1) });
    $r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum);
    is($calls[-1]{script}, 'bootstrap-ips-carry', 'a dry run is not refused');
    $r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1, no_restart => 1);
    is($calls[-1]{script}, 'bootstrap-ips-carry', '--no-restart is not refused: the code is only put in place');
    %main::FLOAT = ('525400aabb02' => '{"role":"warm","held":"yes","switch":"on"}');
    $r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1);
    is($calls[-1]{script}, 'bootstrap-ips-carry', 'a held warm peer does not refuse the restart');
    %main::FLOAT = ('525400aabb02' => '{"role":"starting","held":"no"}');
    $r = $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1);
    is($calls[-1]{script}, 'bootstrap-ips-carry', 'a peer that is not warm does not refuse it');
    $reg->host_set('525400aabb01', 'ips_float', 'on');
    refused(3, qr/bsl1 has IPS_FLOAT=on.*hps-bootstrap ips-float bsl1 --disable --apply/, 'this host has IPS_FLOAT=on', sub { $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1) });
    %main::FLOAT = ('525400aabb02' => '{"role":"warm","held":"no"}');
    refused(3, qr/bsl2 is warm and not held.*bsl1 has IPS_FLOAT=on.*--hold --apply.*--disable --apply/, 'both at once: one line names both', sub { $d->ips_carry(host => 'bsl1', from => $FROM, manifest => $sum, apply => 1) });
    $reg->host_set('525400aabb01', 'ips_float', 'off');
    $reg->host_unset('525400aabb02', 'ips_float');
    $reg->host_unset('525400aabb02', 'ctrl_exec_paired_at');
    %main::FLOAT = ();
    $main::OUT = '';
}

# the verb on the command line: its options and its usage
{
    my ($rc, $out, $err) = run_sh("$^X $Bin/../bin/hps-bootstrap ips-carry bsl1 --from http://carry.example --manifest $sum");
    is($rc, 2, 'hps-bootstrap ips-carry refuses a name as --from (exit 2)');
    like($err, qr/--from is http:\/\/A\.B\.C\.D\[:PORT\]/, '... and says what --from is');
    ($rc) = run_sh("$^X $Bin/../bin/hps-bootstrap ips-carry bsl1 --from $FROM --manifest $sum --bogus");
    is($rc, 2, 'an unknown option is a usage error');
    ($rc, $out, $err) = run_sh("$^X $Bin/../bin/hps-bootstrap --help");
    like($err, qr/hps-bootstrap ips-carry HOST --from http:\/\/A\.B\.C\.D\[:PORT\] --manifest HEX64 \[--no-restart\] \[--apply\]/, 'the usage names the verb');
}

# ---- the whole path: the layer script on a state volume, fed by the published manifest, then image-import
my $state = "$root/state";
my $shim = "$root/shim";
make_path("$state/srv", "$state/hps-system/scripts", "$root/persist", $shim);
spew("$state/hps-system/scripts/run-hps.sh", "#!/bin/sh\n# the old code\n");
chmod 0755, "$state/hps-system/scripts/run-hps.sh";
spew("$state/ips-seed.meta", "generation=40\n");
spew("$root/persist/bootstrap.conf", "HOST_NAME=bsl1\nIPS_IMAGE=hps-ips:1\nSTATE_MOUNT=$state\n");
spew("$shim/curl", <<'EOF');
#!/bin/bash
out="" url=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    --max-time | --proto | --max-redirs) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
f="$SERVE/${url#http://*/}"
[[ -f $f ]] || exit 22
cp -- "$f" "$out"
EOF
spew("$shim/systemctl", "#!/bin/bash\n[[ \$1 == is-active ]] && exit 0\n[[ \$1 == show ]] && { cat $root/since 2>/dev/null || echo 'Thu 2020-01-01 00:00:00 UTC'; exit 0; }\necho \"systemctl \$*\" >> $root/calls\n");
spew("$shim/systemd-run", "#!/bin/bash\necho \"systemd-run \$*\" >> $root/calls\n");
chmod 0755, "$shim/$_" for qw(curl systemctl systemd-run);
{
    local $ENV{SERVE} = $src;
    local $ENV{PATH} = "$shim:$ENV{PATH}";
    local $ENV{HPS_PERSIST} = "$root/persist";
    local $ENV{HPS_IPSCMD_NO_ROOT_CHECK} = 1;
    local $ENV{HPS_IPSCMD_STATE_MOUNTED} = 1;
    local $ENV{HPS_IPS_DIR} = $state;
    local $ENV{HPS_IPSCMD_SYSTEMCTL} = "$shim/systemctl";
    local $ENV{HPS_IPSCMD_SYSTEMD_RUN} = "$shim/systemd-run";
    my $script = "$Bin/../bootstrap/scripts/bootstrap-ips-carry";
    my ($rc, $out, $err) = run_sh("bash $script --from $FROM --manifest $sum");
    is($rc, 0, 'the layer script: a dry run') or diag "$out$err";
    like($out, qr/^IPS-CARRY manifest=\Q@{[ substr($sum, 0, 16) ]}\E files=$nfiles bytes=\d+ sets=3 code=differs restart=yes dry-run$/m, 'it says the plan');
    ok(!-e "$state/hps-system.prev" && !-e "$state/srv/hps-resources", 'and wrote nothing');
    ($rc, $out, $err) = run_sh("bash $script --from $FROM --manifest $sum --apply");
    is($rc, 0, 'the layer script: --apply') or diag "$out$err";
    like($out, qr/restart=scheduled done$/m, 'the restart is scheduled');
    like(slurp("$state/hps-system/scripts/run-hps.sh"), qr/the new code/, 'the new code is in place');
    like(slurp("$state/hps-system.prev/scripts/run-hps.sh"), qr/the old code/, 'the old code is kept as hps-system.prev');
    ok(!-e "$state/hps-system/.git" && !-e "$state/hps-system/tmp" && !-e "$state/hps-system/log" && -f "$state/hps-system/lib/a.pm", 'the tree holds the code and neither .git, tmp nor log');
    like(slurp("$state/ips-seed.meta"), qr/^code_sha256=[0-9a-f]{64}$/m, 'the record names the code');
    like(slurp("$root/calls"), qr/^systemd-run --quiet --collect --no-block --on-active=5s -- \S+ restart --no-block hps-ips\.service$/m, 'the restart is a timer of systemd-run');
    unlike(slurp("$root/calls"), qr/^systemctl restart/m, 'and is not run inline');
    ($rc, $out) = run_sh("bash $script --from $FROM --manifest $sum --apply");
    is($rc, 0, 'a repeat is exit 0');
    unlike($out, qr/nothing to do/, 'a repeat before the unit has started again is not a no-op: the carried code is staged');
    like($out, qr/code=same restart=scheduled done$/m, '... it schedules the restart');
    spew("$root/since", "Fri 2999-01-01 00:00:00 UTC\n");
    ($rc, $out) = run_sh("bash $script --from $FROM --manifest $sum --apply");
    is($rc, 0, 'a repeat after the unit has started again is exit 0');
    like($out, qr/nothing to do/, '... and a no-op that says so');
}
{
    my $res = "$state/srv/hps-resources";
    ok(-f "$res/packages/debian-bsl/13.7/a.deb" && -f "$res/packages/bsl-image/$VER/rootfs.squashfs" && -f "$res/packages/ips-image/$ID/hps-container-$ID.tar", 'the package sets are under srv/hps-resources/packages/');
    local $ENV{HPS_RESOURCES} = $res;
    my ($rc, $out, $err) = run_sh("$^X $Bin/../bin/hps-bootstrap image-import");
    is($rc, 0, 'image-import (dry run) works on the carried sets') or diag $err;
    like($out, qr/^bootstrap\/\Q$VER\E\/ files=6 .*\(would place\)$/m, 'it would place the layer image');
    ($rc, $out, $err) = run_sh("$^X $Bin/../bin/hps-bootstrap image-import --apply");
    is($rc, 0, 'image-import --apply works on the carried sets') or diag $err;
    is(slurp("$res/packages/cnh/hps-container-$ID.tar"), "docker archive $ID", 'the container archive is in packages/cnh');
    ok(-f "$res/bootstrap/$VER/rootfs.squashfs", 'and the layer image in bootstrap/');
}

done_testing;
