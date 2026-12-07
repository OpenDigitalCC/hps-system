#!/usr/bin/env perl
# Step 13, S13-1: hps-bootstrap build. The image builds from a held package set with no network, the build is
# repeatable, and a changed package set gives a changed version. debootstrap and mksquashfs are shims (the real
# ones need root); the held set is made of real .deb files of fake packages (t/lib/BootstrapFixture.pm).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Copy qw(copy);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use BootstrapFixture;
use HPS::Bootstrap::Image;

plan skip_all => 'dpkg-deb is needed to make the fake packages' unless system('dpkg-deb --version > /dev/null 2>&1') == 0;

my $root = tempdir(CLEANUP => 1);
my $cli  = "$Bin/../bin/hps-bootstrap";
my $shim = BootstrapFixture::shims("$root/shim");
my $n = 0;

# run(\@args, %env): (exit code, combined output)
sub run {
    my ($args, %env) = @_;
    local %ENV = (%ENV, PATH => "$shim:$ENV{PATH}", HPS_BOOTSTRAP_NO_ROOT_CHECK => 1, SHIM_LOG => "$root/shim.log", %env);
    delete $ENV{HPS_RESOURCES};
    my $out = `$^X $cli build @$args 2>&1`;
    return ($? >> 8, $out);
}

sub slurp { my ($f) = @_; open(my $fh, '<:raw', $f) or die "$f: $!"; local $/; my $t = <$fh>; close $fh; return $t }

my $set = "$root/debs";
BootstrapFixture::make_set($set);

# --- the version and the plan, with nothing written
my ($rc, $out) = run(["--debs $set", "--out $root/o1", '--dry-run']);
is($rc, 0, 'dry run of a complete set') or diag($out);
my ($v1) = $out =~ /^BOOTSTRAP-PLAN (\w{12}) inputs=(\w{64}) packages=(\d+)$/m;
ok($v1, 'prints BOOTSTRAP-PLAN with a 12-digit version');
ok(!-e "$root/o1", 'a dry run writes nothing (no output directory)');
my ($rc2, $out2) = run(["--debs $set", "--out $root/o1", '--dry-run']);
my ($v1b) = $out2 =~ /^BOOTSTRAP-PLAN (\w{12})/m;
is($v1b, $v1, 'the same inputs give the same version');
my $set_copy = "$root/debs-copy";
system('cp', '-r', $set, $set_copy);
my ($v1c) = (run(["--debs $set_copy", "--out $root/o1", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
is($v1c, $v1, 'the version does not depend on where the held set is');

my $set2 = "$root/debs2";
BootstrapFixture::make_set($set2, version => { tang => '1.0-2' });
my ($v2) = (run(["--debs $set2", "--out $root/o1", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
ok($v2 && $v2 ne $v1, 'a package of another version gives another version');
my $set3 = "$root/debs3";
BootstrapFixture::make_set($set3, extra => { 'extra-pkg' => '' }, deps => { tang => 'libfake, extra-pkg' });
my ($v3) = (run(["--debs $set3", "--out $root/o1", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
ok($v3 && $v3 ne $v1, 'a package added to the closure gives another version');

# a changed HPS file gives another version: a copy of the tree with one script changed
my $tree = "$root/tree";
system('cp', '-r', "$Bin/..", $tree) == 0 or die;
my ($v4) = (run(["--debs $set", "--out $root/o1", "--tree $tree", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
is($v4, $v1, 'a copy of the tree gives the same version');
open(my $fh, '>>', "$tree/bootstrap/scripts/state-key") or die;
print {$fh} "# changed\n";
close $fh;
my ($v5) = (run(["--debs $set", "--out $root/o1", "--tree $tree", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
ok($v5 && $v5 ne $v1, 'a changed script of the image gives another version');
open($fh, '>>', "$tree/bootstrap-image/overlay/etc/fstab") or die;
print {$fh} "# changed\n";
close $fh;
my ($v6) = (run(["--debs $set", "--out $root/o1", "--tree $tree", '--dry-run']))[1] =~ /^BOOTSTRAP-PLAN (\w{12})/m;
ok($v6 && $v6 ne $v5, 'a changed overlay file gives another version');
system('rm', '-rf', $tree);

# --- the held set is verified, and what it lacks is named
($rc, $out) = run(["--debs $set", "--out $root/o1", '--dry-run']);
my $miss = "$root/debs-missing";
BootstrapFixture::make_set($miss, omit => [qw(qemu-system-x86 tang)]);
($rc, $out) = run(["--debs $miss", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a held set that lacks packages the list names is refused');
like($out, qr/lacks 2 package\(s\)/, 'says how many');
like($out, qr/^\s+qemu-system-x86 \(needed by the package list\)$/m, 'names qemu-system-x86');
like($out, qr/^\s+tang \(needed by the package list\)$/m, 'names tang');
my $nolib = "$root/debs-nolib";
BootstrapFixture::make_set($nolib, omit => ['libfake']);
($rc, $out) = run(["--debs $nolib", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a dependency the held set lacks is refused');
like($out, qr/^\s+libfake \(needed by \S+\)$/m, 'names the dependency and what needs it');

my $bad = "$root/debs-bad";
system('cp', '-r', $set, $bad);
open($fh, '>>', "$bad/tang_1.0-1_all.deb") or die;
print {$fh} 'x';
close $fh;
($rc, $out) = run(["--debs $bad", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a file that does not match its checksum is refused');
like($out, qr/tang_1\.0-1_all\.deb does not match its checksum/, 'names the file');
my $unl = "$root/debs-unlisted";
system('cp', '-r', $set, $unl);
copy("$unl/tang_1.0-1_all.deb", "$unl/another_1.0-1_all.deb");
($rc, $out) = run(["--debs $unl", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a file the checksums do not list is refused');
like($out, qr/another_1\.0-1_all\.deb/, 'names it');
my $nosum = "$root/debs-nosum";
system('cp', '-r', $set, $nosum);
unlink "$nosum/SHA256SUMS";
($rc, $out) = run(["--debs $nosum", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a held set with no checksums is refused');
my $mj = "$root/debs-manifest";
BootstrapFixture::make_set($mj, sums => 'manifest.json');
($rc, $out) = run(["--debs $mj", "--out $root/o1", '--dry-run']);
is($rc, 0, 'a manifest.json (hps-pkgset/1) serves as the checksums') or diag($out);
($rc, $out) = run(["--debs $root/nowhere", "--out $root/o1", '--dry-run']);
is($rc, 4, 'a held directory that is not there is exit 4');

# the newest of two held versions is the one used
my $newer = "$root/debs-newer";
BootstrapFixture::make_set($newer, version => { tang => '1.0-3' });
($rc, $out) = run(["--debs $set", "--debs $newer", "--out $root/o-newer"]);
is($rc, 0, 'a held set of two directories with two versions of tang builds') or diag($out);
my ($nv) = $out =~ /^BOOTSTRAP (\w{12})/m;
isnt($nv, $v1, 'the version is another');
like(slurp("$root/o-newer/$nv/packages.list"), qr/^tang\t1\.0-3\tall$/m, 'the newest version of tang is the one in the image');
unlike(slurp("$root/o-newer/$nv/packages.list"), qr/^tang\t1\.0-1/m, 'and the older one is not');
($rc, $out) = run(["--debs $newer", "--debs $set", "--out $root/o-newer2"]);
like($out, qr/^BOOTSTRAP $nv /m, 'the order of the directories does not change the version');
is(HPS::Bootstrap::Image::version_cmp('1.0-10', '1.0-9'), 1, 'version order: 1.0-10 after 1.0-9');
is(HPS::Bootstrap::Image::version_cmp('1.0~rc1', '1.0'), -1, 'version order: ~ sorts before');
is(HPS::Bootstrap::Image::version_cmp('1:0.1', '9.9'), 1, 'version order: the epoch wins');
is(HPS::Bootstrap::Image::version_cmp('2.10', '2.9'), 1, 'version order: numbers, not text');
is(HPS::Bootstrap::Image::version_cmp('1.0-1', '1.0-1'), 0, 'version order: equal');
is(HPS::Bootstrap::Image::version_cmp('1.0+deb13u1', '1.0'), 1, 'version order: a + suffix is after');
is_deeply([ HPS::Bootstrap::Image::dep_groups('a (>= 1), b:any | c [amd64], d [i386], e [!amd64], f <!nocheck>') ],
    [ ['a'], [ 'b', 'c' ], ['f'] ], 'dependency text: versions, qualifiers, architecture and profiles');

# forbidden packages: no sshd, no ZFS
my $ssh = "$root/debs-ssh";
BootstrapFixture::make_set($ssh, extra => { 'openssh-server' => '' }, deps => { curl => 'libfake, openssh-server' });
($rc, $out) = run(["--debs $ssh", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a package that pulls in sshd is refused');
like($out, qr/no sshd, no ZFS\): openssh-server \(openssh-server is wanted by curl\)/, 'names the package and what wants it');
my $zfs = "$root/debs-zfs";
BootstrapFixture::make_set($zfs, extra => { 'zfsutils-linux' => '' }, deps => { jq => 'libfake, zfsutils-linux' });
($rc, $out) = run(["--debs $zfs", "--out $root/o1", '--dry-run']);
is($rc, 3, 'a package that pulls in ZFS is refused');
like($out, qr/zfsutils-linux/, 'names it');

# --- the build (shims)
my $o = "$root/out";
($rc, $out) = run(["--debs $set", "--out $o"]);
is($rc, 0, 'the build succeeds') or diag($out);
my ($bv, $bsha, $bfiles) = $out =~ /^BOOTSTRAP (\w{12}) sha256=(\w{64}) bootstrap\/\w{12}\/ files=(\d+)$/m;
is($bv, $v1, 'the version of the build is the version of the plan');
is($bfiles, 6, 'six files');
my $dir = "$o/$bv";
is_deeply([ sort grep { !/^\.\.?$/ } do { opendir(my $d, $dir); readdir $d } ], [ sort qw(initrd manifest.json packages.list rootfs.squashfs SHA256SUMS vmlinuz) ], 'the files published');
is(slurp("$dir/vmlinuz"), 'kernel', 'the kernel is the package\'s');
like(slurp("$dir/initrd"), qr/^initrdefivarfs-in-it$/, 'the initrd is the package\'s, made again in the tree because the overlay brings efivarfs for it');
my @leftover = grep { !/^\.\.?$/ && $_ ne $bv } do { opendir(my $d, $o); readdir $d };
is_deeply(\@leftover, [], 'nothing else is left in the output directory (the work directory is removed)');
is(system("cd $dir && sha256sum --quiet -c SHA256SUMS"), 0, 'SHA256SUMS verifies every file');
like(slurp("$dir/SHA256SUMS"), qr/^$bsha  rootfs\.squashfs$/m, 'and holds the sha256 of the image');
my $mf = JSON::PP->new->decode(slurp("$dir/manifest.json"));
is($mf->{version}, $bv, 'manifest: the version');
is($mf->{schema}, 'hps-bootstrap/1', 'manifest: the schema');
is($mf->{kernel}, '6.12.0-hps', 'manifest: the kernel version');
is($mf->{files}{'rootfs.squashfs'}{sha256}, $bsha, 'manifest: the sha256 of the image');
is(scalar @{ $mf->{packages} }, 67, 'manifest: every package');
ok((grep { $_->{name} eq 'tang' && $_->{version} eq '1.0-1' && $_->{sha256} =~ /^[0-9a-f]{64}$/ } @{ $mf->{packages} }), 'manifest: a package with its version and its file\'s sha256');
my @pl = split /\n/, slurp("$dir/packages.list");
is(scalar @pl, 67, 'packages.list: one line per package');
ok((grep { $_ eq "tang\t1.0-1\tall" } @pl), 'packages.list: name, version, architecture');

my $log = slurp("$root/shim.log");
like($log, qr/^debootstrap --variant=minbase --arch=amd64 --no-check-gpg --components=main --include=apt,.*tang.* trixie \S+\/tree file:\/\/\S+\/repo$/m, 'debootstrap: minbase, no gpg check, the package list, a file:// repository');
unlike($log, qr{https?://|ftp://}, 'no network address is given to any tool');
like($log, qr/^mksquashfs \S+\/tree \S+\/rootfs\.squashfs -noappend -comp xz -b 1M -all-time 1767225600 -mkfs-time 1767225600 -reproducible$/m, 'mksquashfs: fixed time, reproducible');
unlike($log, qr/^mksquashfs .*-all-root/m, 'mksquashfs: no -all-root (the agent user must keep its group on /etc/ctrl-exec-agent)');
like($log, qr/^chroot \S+\/tree update-initramfs -c -k 6.12.0-hps$/m, 'the initrd is made again in the tree with the overlay\'s modules');

# the contents of the image
my $x = "$root/x";
make_path($x);
system('tar', '-xf', "$dir/rootfs.squashfs", '-C', $x) == 0 or die;
for my $f (qw(state-key state-key-remote key-server-setup key-server-remote ips-state-receive ips-state-status disk-show hps-state timesync-config vm-define vm-start vm-stop vm-status net-bridge-ensure bootstrap-deploy bootstrap-slot-write layer-init layer-network bootstrap-ips-prepare vm-seed-write host-reserve-apply)) {
    ok(-x "$x/usr/local/sbin/$f", "/usr/local/sbin/$f is in the image");
}
ok(-x "$x/usr/local/sbin/agent-setup" && -x "$x/usr/local/sbin/bootstrap-agent", 'agent-setup (its --pair-only is the pairing request of the image) and bootstrap-agent are in the image');
ok(-f "$x/usr/local/lib/perl/HPS/State/Receive.pm", 'hps-state\'s receiver module is where hps-state looks');
ok(-f "$x/etc/systemd/system/hps-state-unlock.service" && -f "$x/etc/systemd/system/hps-state.target", 'the state units are in /etc/systemd/system');
ok(!-e "$x/usr/local/share/doc", 'no document is in the image: a change of text must not change the version');
is(readlink("$x/etc/systemd/system/multi-user.target.wants/hps-state-unlock.service"), '/etc/systemd/system/hps-state-unlock.service', 'the unlock unit is enabled');
is(readlink("$x/etc/systemd/system/sysinit.target.wants/hps-timesync.service"), '/etc/systemd/system/hps-timesync.service', 'the timesync unit is enabled');
is(readlink("$x/etc/systemd/system/multi-user.target.wants/hps-agent-pair.service"), '/etc/systemd/system/hps-agent-pair.service', 'the agent pairing unit is enabled');
is(readlink("$x/etc/systemd/system/multi-user.target.wants/systemd-networkd.service"), '/usr/lib/systemd/system/systemd-networkd.service', 'networkd is enabled');
is(readlink("$x/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service"), '/usr/lib/systemd/system/systemd-timesyncd.service', 'timesyncd is enabled by the WantedBy of its own unit');
for my $u (qw(apt-daily.timer apt-daily.service apt-daily-upgrade.timer apt-daily-upgrade.service)) {
    is(readlink("$x/etc/systemd/system/$u"), '/dev/null', "$u is masked");
}
ok(!-e "$x/etc/systemd/system/multi-user.target.wants/ssh.service" && !-e "$x/usr/sbin/sshd", 'no sshd');
like(slurp("$x/etc/apt/apt.conf.d/99hps-no-periodic"), qr/APT::Periodic::Enable "0"/, 'apt\'s periodic jobs are off');
like(slurp("$x/etc/fstab"), qr{^LABEL=hps-persist /hps-persist ext4 .*nofail}m, 'fstab mounts the persistent partition by label, nofail');
ok(-d "$x/hps-persist", '/hps-persist exists');
like(slurp("$x/etc/systemd/system/hps-state-unlock.service.d/10-persist.conf"), qr/RequiresMountsFor=\/hps-persist/, 'the unlock waits for the persistent partition');
like(slurp("$x/etc/apt/sources.list"), qr/^# none/, 'apt has no package source (not the build repository)');
unlike(slurp("$x/etc/apt/sources.list"), qr/file:/, 'and no file:// address');
unlike(slurp("$x/etc/resolv.conf"), qr/nameserver/, 'the build host\x27s resolver is not in the image');
is(slurp("$x/etc/hostname"), "hps-bootstrap\n", 'the build host\x27s name is not in the image');
is(slurp("$x/etc/hps-bootstrap-release"), "HPS_BOOTSTRAP_VERSION=$bv\nHPS_BOOTSTRAP_INPUTS=" . $mf->{inputs_sha256} . "\n", 'the image carries its version');
is(-s "$x/etc/machine-id", 0, 'machine-id is empty');
ok(!-e "$x/tmp/leftover", '/tmp is emptied');
is_deeply([ glob("$x/boot/*") ], [], '/boot is empty (the kernel and initrd are beside the image)');
my $sc = slurp("$x/etc/ctrl-exec-agent/scripts.conf");
like($sc, qr{^ips-state-receive = /usr/local/sbin/ips-state-receive profile=bootstrap input=raw$}m, 'scripts.conf: ips-state-receive');
like($sc, qr{^ips-state-status = /usr/local/sbin/ips-state-status profile=bootstrap$}m, 'scripts.conf: ips-state-status');
like($sc, qr{^disk-show = /usr/local/sbin/disk-show profile=bootstrap$}m, 'scripts.conf: disk-show');
is(scalar(() = $sc =~ /^[a-z]/mg), 32, "scripts.conf: the scripts of the allowlist (7 of the layer, 25 node scripts) and no others");
my $ac = slurp("$x/etc/ctrl-exec-agent/agent.conf");
like($ac, qr{^script_path = /usr/local/sbin:}m, 'agent.conf: a script path with /usr/local/sbin');
like($ac, qr/^\[profile bootstrap\]\nrun_as = root\nno_new_privileges = yes\ncaps = CAP_SYS_ADMIN/m, 'agent.conf: the bootstrap profile');
like($ac, qr/\[profile default\]\nrun_as = nobody/, 'agent.conf: the profile that was there stays');
my ($before_profile) = $ac =~ /^(.*?)\[profile default\]/s;
like($before_profile, qr/script_path/, 'agent.conf: script_path is a top-level key (before the first profile)');

# the caps and the path are the ones agent-setup uses
my $as = slurp("$Bin/../bootstrap/scripts/agent-setup");
my ($caps) = $as =~ /^NODE_CAPS="([^"]+)"/m;
is($HPS::Bootstrap::Image::NODE_CAPS, $caps, 'the capabilities of the bootstrap profile are agent-setup\'s');
my ($spath) = $as =~ /^SCRIPT_PATH="([^"]+)"/m;
is($HPS::Bootstrap::Image::SCRIPT_PATH, $spath, 'and the script path');

# --- repeatable
($rc, $out) = run(["--debs $set", "--out $o"]);
is($rc, 0, 'a second build of the same version is not an error');
like($out, qr/version $bv is built already; nothing is changed/, 'it says the version is built');
like($out, qr/^BOOTSTRAP $bv sha256=$bsha .* unchanged$/m, 'and prints the same sha256');
($rc, $out) = run(["--debs $set", "--out $o", '--rebuild-check']);
is($rc, 0, 'a rebuild gives the same bytes') or diag($out);
like($out, qr/rebuild of version $bv: the same bytes/, 'and says so');
my ($rc_b, $out_b) = run(["--debs $set", "--out $root/out-b"]);
my ($bv_b, $bsha_b) = $out_b =~ /^BOOTSTRAP (\w{12}) sha256=(\w{64})/m;
is($bv_b, $bv, 'a build in another directory has the same version');
is($bsha_b, $bsha, 'and the same bytes');
($rc, $out) = run(["--debs $set", "--out $o", '--rebuild-check'], SHIM_RANDOM => 1);
is($rc, 3, 'a rebuild that gives other bytes is refused');
like($out, qr/gives other bytes .* not reproducible here/, 'and says the build is not reproducible');
is(slurp("$dir/rootfs.squashfs") ne '' ? file_sha("$dir/rootfs.squashfs") : '', $bsha, 'the published image is left as it was');
sub file_sha { my ($f) = @_; require Digest::SHA; return Digest::SHA->new(256)->addfile($f, 'b')->hexdigest }
my $o_rand = "$root/out-rand";
($rc, $out) = run(["--debs $set", "--out $o_rand"], SHIM_RANDOM => 1);
my ($rsha) = $out =~ /sha256=(\w{64})/;
isnt($rsha, $bsha, 'a build that has a random file differs (the shim), so the test above tests something');
# a published version that no longer verifies is not trusted
open($fh, '>>', "$dir/initrd") or die;
print {$fh} 'x';
close $fh;
($rc, $out) = run(["--debs $set", "--out $o"]);
is($rc, 3, 'a published version that does not verify is refused, not replaced');
like($out, qr/does not verify \(initrd differs\)/, 'naming the file');

# the caller's umask is not in the image
{
    my $o_um = "$root/out-umask";
    local %ENV = (%ENV, PATH => "$shim:$ENV{PATH}", HPS_BOOTSTRAP_NO_ROOT_CHECK => 1, SHIM_LOG => "$root/shim.log");
    my $t = `sh -c 'umask 077; $^X $cli build --debs $set --out $o_um' 2>&1`;
    my ($usha) = $t =~ /sha256=(\w{64})/;
    is($usha, $bsha, 'a build under umask 077 gives the same bytes: the build sets its own umask');
}
my ($rb) = run(["--debs $set", "--out $root/out-never-built", '--rebuild-check']);
is($rb, 4, '--rebuild-check of a version that is not published is exit 4, before any build');

# --- failures leave nothing behind
my $o_fail = "$root/out-fail";
($rc, $out) = run(["--debs $set", "--out $o_fail"], SHIM_FAIL => 1);
is($rc, 1, 'a failing debootstrap fails the build');
like($out, qr/debootstrap failed \(7\)/, 'with its exit code');
my @left = grep { !/^\.\.?$/ } do { opendir(my $d, $o_fail); readdir $d };
is(scalar(@left), 1, 'and leaves no work directory and no version, only the log of the failure');
like($left[0], qr/^failed-\d{8}T\d{6}Z-\d+\.log$/, 'named failed-<stamp>.log');
like($out, qr/the log of debootstrap is kept in \Q$o_fail\E\/\Q$left[0]\E/, 'and the error names its path');
like(slurp("$o_fail/$left[0]"), qr/E: shim: the cause of the failure is in this log/, 'it is debootstrap/debootstrap.log of the failed tree: the cause');
my $wk = "$root/work-mounted";
open($fh, '>', "$root/mountinfo") or die;
print {$fh} "100 1 8:1 / $wk/tree/proc rw - proc proc rw\n";
close $fh;
($rc, $out) = run(["--debs $set", "--out $root/out-mnt", "--work $wk"], SHIM_FAIL => 1, HPS_MOUNTINFO => "$root/mountinfo");
like($out, qr/is left in place: it still has a mount under it \($wk\/tree\/proc\)/, 'a work directory with a mount under it is not removed');
ok(-d $wk, 'and is still there');

# --- the image is refused when the tree is wrong
my %cases = (
    'two kernels'       => [ { two_kernels => 1 }, qr/more than one kernel/ ],
    'no OVMF file'      => [ { no_ovmf => 1 }, qr/ovmf package does not hold \/usr\/share\/OVMF\/OVMF_CODE_4M\.fd/ ],
    'no agent.conf'     => [ { no_agent_conf => 1 }, qr/left no \/etc\/ctrl-exec-agent\/agent\.conf/ ],
    'no timesyncd unit' => [ { no_timesyncd_unit => 1 }, qr/the unit systemd-timesyncd\.service is not in the image/ ],
    'an sshd'           => [ { sshd_in => 1 }, qr/has an sshd/ ],
);
for my $c (sort keys %cases) {
    my ($opt, $re) = @{ $cases{$c} };
    my $d = "$root/debs-case-" . ++$n;
    BootstrapFixture::make_set($d, %$opt);
    ($rc, $out) = run(["--debs $d", "--out $root/out-case$n"]);
    is($rc, 3, "$c: refused");
    like($out, $re, "$c: says why");
    ok(!-e "$root/out-case$n/.work-$$" && !grep({ /^\.work/ } do { opendir(my $dh, "$root/out-case$n"); readdir $dh }), "$c: no work directory left");
}

# --- the tools and the user
{
    local $ENV{PATH} = '/usr/bin:/bin';
    my ($r, $t) = run(["--debs $set", "--out $root/out-notool"], PATH => '/usr/bin:/bin');
    is($r, 4, 'no debootstrap or mksquashfs: exit 4');
    like($t, qr/debootstrap is not installed here/, 'names the tool and the package');
    like($t, qr/mksquashfs is not installed here \(Debian package squashfs-tools\)/, 'and every other one that is missing, at once');
    ($r, $t) = run(["--debs $set", "--out $root/out-notool", '--dry-run'], PATH => '/usr/bin:/bin');
    is($r, 4, 'a dry run checks the tools too: exit 4');
    like($t, qr/debootstrap is not installed here.*\n.*mksquashfs is not installed here/, 'and names both');
}
SKIP: {
    skip 'run as root: the root check cannot be shown', 2 if $> == 0;
    local %ENV = (%ENV, PATH => "$shim:$ENV{PATH}");
    delete $ENV{HPS_BOOTSTRAP_NO_ROOT_CHECK};
    my $t = `$^X $cli build --debs $set --out $root/out-nonroot 2>&1`;
    is($? >> 8, 3, 'not as root: refused');
    like($t, qr/built as root/, 'says so');
}

# --- usage
($rc, $out) = run(['--dry-run', '--rebuild-check', "--debs $set"]);
is($rc, 2, '--dry-run with --rebuild-check is a usage error');
{
    my $t = `$^X $cli nonsense 2>&1`;
    is($? >> 8, 2, 'an unknown verb is a usage error');
    like($t, qr/sync, build, deploy, state-key, key-server and disk-show/, 'and says what there is');
}

# --- the package index debootstrap reads: every stanza, the last too, is followed by a blank line
{
    my $img = HPS::Bootstrap::Image->new(debs => [$set], tree => "$Bin/..", out => "$root/out-index");
    my $inst = $img->summary->{plan}{install};
    my $repo = "$root/repo-index";
    $img->make_repo($repo, $inst);
    my $pk = slurp("$repo/dists/trixie/main/binary-amd64/Packages");
    like($pk, qr/\n\n\z/, 'the generated Packages ends with a blank line (debootstrap does not see a last stanza without one)');
    unlike($pk, qr/\n\n\n/, 'and has no other empty line');
    is(scalar(() = $pk =~ /^Package: /mg), scalar(@$inst), 'its stanza count is the number of packages to install');
    is(scalar(grep { length } split /\n\n/, $pk), scalar(@$inst), 'each stanza ends at a blank line');
}

# --- debootstrap is told the whole closure: it does not follow Provides, and the tree is checked against the closure
{
    # bash depends on a virtual name a package outside the roots provides: only the closure puts the provider in the tree
    my $virt = "$root/debs-virtual";
    BootstrapFixture::make_set($virt, extra => { 'abi-provider' => '' }, provides => { 'abi-provider' => 'abi-virtual' },
        deps => { bash => 'libfake, abi-virtual' });
    my ($vrc, $vout) = run(["--debs $virt", "--out $root/out-virtual"]);
    is($vrc, 0, 'a package that depends on a virtual name builds: its provider is in the closure and so in the tree') or diag($vout);
    my $log = slurp("$root/shim.log");
    like(($log =~ /^(debootstrap .*)$/mg)[-1], qr/--include=\S*abi-provider/, 'the provider is named to debootstrap');
    my $inc = ($log =~ /^debootstrap .*--include=(\S+)/mg)[-1];
    my $img = HPS::Bootstrap::Image->new(debs => [$virt], tree => "$Bin/..", out => "$root/out-virtual2");
    is_deeply([ sort split /,/, $inc ], [ map { $_->{name} } @{ $img->summary->{plan}{install} } ],
        'every package of the closure is in --include, and nothing else');
    my ($drc, $dout) = run(["--debs $virt", "--out $root/out-dropped"], SHIM_DROP => 'abi-provider');
    is($drc, 3, 'a tree that lacks a package of the closure is refused');
    like($dout, qr/not the closure the build worked out:\n  not installed: abi-provider\b/, 'naming the package');
    ok(!-d "$root/out-dropped/" || !grep({ /^[0-9a-f]{12}$/ } do { opendir(my $d, "$root/out-dropped"); readdir $d }), 'and publishes nothing');
}

done_testing;
