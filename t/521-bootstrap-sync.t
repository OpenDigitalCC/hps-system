#!/usr/bin/env perl
# hps-bootstrap sync (HPS::Bootstrap::Sync) against a fake signed Debian archive served from files: good and bad
# signatures, a tampered index and package, a missing dependency, an index that changes mid-sync, a proxy that refuses,
# the carry-over of a published image's packages, the swap, and a dry run that writes nothing.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use JSON::PP;
use HPS::Bootstrap::Sync;
use HPS::Bootstrap::Image;
use SyncFixture;

for my $t (qw(gpg gpgv xz dpkg-deb)) {
    plan skip_all => "$t is not installed" unless grep { -x "$_/$t" } split /:/, $ENV{PATH};
}
my $root = tempdir('bsync.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
my $fx = SyncFixture->new($root);
$fx->add(mirror => trixie =>
    { name => 'bash', version => '5.2-1', priority => 'required', depends => 'libc6' },
    { name => 'libc6', version => '2.41-1' },
    { name => 'tang', version => '11-1', depends => 'jose, libc6' },
    { name => 'jose', version => '1.0-1', depends => 'libc6' },
    { name => 'podman', version => '5.4-1', depends => 'crun | runc, libc6' },
    { name => 'crun', version => '1.20-1', depends => 'libc6' },
    { name => 'unwanted', version => '1-1' },
);
$fx->add(mirror => 'trixie-updates' => { name => 'libc6', version => '2.41-2' });
$fx->add(security => 'trixie-security' => { name => 'jose', version => '1.0-1+deb13u1', depends => 'libc6' });
$fx->build;

# the sets the boot server holds: ctrl-exec (two files, SHA256SUMS) and the optional vendor tool
my $res = "$root/res";
make_path("$res/packages/ctrl-exec/0.14.24", "$res/vendor/hpe");
for my $p ([ 'ctrl-exec-agent', '0.14.24', 'libc6, ctrl-exec-common', 'amd64', 'packages/ctrl-exec/0.14.24' ],
           [ 'ctrl-exec-common', '0.14.24', undef, 'all', 'packages/ctrl-exec/0.14.24' ],
           [ 'ctrl-exec-agent-plugins', '0.3.30', undef, 'all', 'packages/ctrl-exec/0.14.24' ],
           [ 'ssacli', '6.60-8.0', undef, 'amd64', 'vendor/hpe' ]) {
    my ($rel) = $fx->deb('localsrc', { name => $p->[0], version => $p->[1], depends => $p->[2], arch => $p->[3] });
    # HPE names its file NAME-VERSION_ARCH.deb
    my $base = $rel =~ s{.*/}{}r;
    $base =~ s/^ssacli_/ssacli-/ if $p->[4] =~ m{^vendor/};
    my $dst = "$res/$p->[4]/$base";
    system('cp', $fx->base_dir('localsrc') . "/$rel", $dst) == 0 or die;
    # a vendor package carries its checksum beside it (hps-vendor add), any other set a SHA256SUMS
    my $sumfile = $p->[4] =~ m{^vendor/} ? "$dst.sha256" : "$res/$p->[4]/SHA256SUMS";
    open(my $s, '>>', $sumfile) or die;
    printf {$s} "%s  %s\n", sha256_hex(SyncFixture::slurp($dst)), ($dst =~ s{.*/}{}r);
    close $s;
}
my $tree = "$root/tree";
make_path("$tree/bootstrap-image");
open(my $pf, '>', "$tree/bootstrap-image/packages") or die;
print {$pf} "tang\npodman\nctrl-exec-agent\nctrl-exec-common\n";
close $pf;
open(my $lf, '>', "$tree/bootstrap-image/local-packages") or die;
print {$lf} "ctrl-exec-agent packages/ctrl-exec\nctrl-exec-common packages/ctrl-exec\n";
close $lf;

my @said;
our $tick = 0;
sub sync_args {
    my (%o) = @_;
    return (resources => $res, out => "$root/out", tree => $tree, mirror => $fx->url('mirror'), security => $fx->url('security'),
        release => 'trixie', keyring => "$root/keyring.gpg", say => sub { push @said, $_[0] }, now => sub { 1796558400 + 60 * ++$main::tick }, %o);
}
sub try_sync {
    my (%o) = @_;
    my $run = delete $o{run} // {};
    @said = ();
    my $r = eval { HPS::Bootstrap::Sync->new(sync_args(%o))->run(%$run) };
    return ($r, $@);
}
sub names_in { my ($d) = @_; opendir(my $dh, $d) or return (); my @n = sort grep { /\.deb$/ } readdir $dh; closedir $dh; return @n }
sub out_untouched { return !-e "$root/out/debs" && !-d "$root/out/sets" ? 1 : (!-d "$root/out/sets" || !grep { /partial|^\.sync/ } do { opendir(my $d, "$root/out/sets"); readdir $d }) }

# --- a dry run: what would be fetched and the total, nothing written
my ($r, $e) = try_sync(run => { dry_run => 1 });
ok($r && $r->{dry_run}, 'a dry run succeeds') or diag(ref $e ? $e->{msg} : $e);
is($r->{fetch}, 6, 'it would fetch the six Debian packages the closure needs (not the ones from local sets, not the unwanted one)');
ok($r->{bytes} > 0, 'and says the total size');
ok(!-e "$root/out/debs" && !-e "$root/out/sets", 'nothing is written: no set, no link');
ok(!-e "$root/out/.sync-$$", 'and no work directory is left');
ok((grep { /fetch libc6 2\.41-2 / } @said) && (grep { /fetch jose 1\.0-1\+deb13u1 / } @said), 'the newest version of each is the one named: libc6 from -updates, jose from -security');
ok(!(grep { /unwanted|ssacli/ } @said), 'a package nobody needs is not named, and the extra is not wanted unless a key names it');

# --- a real sync
($r, $e) = try_sync();
ok($r && $r->{stamp}, 'a real sync succeeds') or diag(ref $e ? $e->{msg} : $e);
my $debs = "$root/out/debs";
ok(-l $debs, 'debs is a link to the new set');
my @n = names_in($debs);
is_deeply([ grep { !/^(?:ctrl-exec)/ } @n ], [ qw(bash_5.2-1_amd64.deb crun_1.20-1_amd64.deb jose_1.0-1+deb13u1_amd64.deb libc6_2.41-2_amd64.deb podman_5.4-1_amd64.deb tang_11-1_amd64.deb) ],
    'the set holds the newest version of every package of the closure and nothing else of the archive');
ok((grep { /^ctrl-exec-agent_0\.14\.24/ } @n) && (grep { /^ctrl-exec-common_0\.14\.24/ } @n), 'ctrl-exec-agent and ctrl-exec-common come from the local set');
ok(!(grep { /ssacli/ } @n), 'the optional extra is not in the default set');
my $sums = SyncFixture::slurp("$debs/SHA256SUMS");
my $ok = 1;
for my $l (split /\n/, $sums) { my ($h, $f) = split /\s+/, $l; $ok = 0 unless sha256_hex(SyncFixture::slurp("$debs/$f")) eq $h }
ok($ok && scalar(split /\n/, $sums) == scalar @n, 'SHA256SUMS lists every file with its sha256');
my $rec = decode_json(SyncFixture::slurp("$debs/SYNC.json"));
is(scalar @{ $rec->{suites} }, 3, 'SYNC.json records the three suites');
like($rec->{suites}[0]{date}, qr/^Sun, 06 Dec 2026/, 'with the date of each Release');
like($rec->{suites}[0]{release_sha256}, qr/^[0-9a-f]{64}$/, 'and the sha256 of each verified Release');
my $held = HPS::Bootstrap::Image->new(debs => [$debs], tree => $tree)->plan;
is_deeply($held->{missing}, [], 'the build accepts the set: its closure is complete') or diag(explain $held->{missing});

# --- the extra named by the cluster key joins the roots
($r, $e) = try_sync(extras => 'ssacli=vendor/hpe');
ok($r, 'a sync with an extra from the vendor directory succeeds') or diag(ref $e ? $e->{msg} : $e);
ok(-f "$debs/ssacli-6.60-8.0_amd64.deb", 'the extra is in the set, from vendor/hpe');
is_deeply(decode_json(SyncFixture::slurp("$debs/SYNC.json"))->{extra_roots}, ['ssacli'], 'and recorded as an extra root');
$held = HPS::Bootstrap::Image->new(debs => [$debs], tree => $tree)->plan;
ok((grep { $_->{name} eq 'ssacli' } @{ $held->{install} }), 'the build then installs it');
my ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=packages/nowhere');
ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 3 && $bad_extra_e->{msg} =~ /not there/, 'an extra whose directory is not there is refused');
# the vendor reference follows the vendor rules: exactly one verified file, with its .sha256
{
    my $d = "$res/vendor/hpe";
    my $f = "$d/ssacli-6.60-8.0_amd64.deb";
    my $keep = SyncFixture::slurp($f);
    my $sum = SyncFixture::slurp("$f.sha256");
    SyncFixture::spit($f, $keep . "\0");
    ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=vendor/hpe');
    ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 3 && $bad_extra_e->{msg} =~ /vendor\/hpe: ssacli-6\.60-8\.0_amd64\.deb: sha256 differs/,
        'a vendor package whose bytes do not match its .sha256 is refused') or diag(ref $bad_extra_e ? $bad_extra_e->{msg} : $bad_extra_e);
    SyncFixture::spit($f, $keep);
    unlink "$f.sha256";
    ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=vendor/hpe');
    ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 3 && $bad_extra_e->{msg} =~ /no checksum file/, 'a vendor package with no .sha256 is refused');
    SyncFixture::spit("$f.sha256", $sum);
    SyncFixture::spit("$d/ssacli-6.70-1.0_amd64.deb", $keep);
    SyncFixture::spit("$d/ssacli-6.70-1.0_amd64.deb.sha256", $sum);
    ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=vendor/hpe');
    ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 3 && $bad_extra_e->{msg} =~ /more than one file matches/, 'two versions in the vendor directory are refused (exactly one)');
    unlink "$d/ssacli-6.70-1.0_amd64.deb", "$d/ssacli-6.70-1.0_amd64.deb.sha256";
    ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=vendor/nowhere');
    ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 3 && $bad_extra_e->{msg} =~ /vendor\/nowhere/, 'a vendor directory that is not there is refused');
    ($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=vendor/hpe/sub');
    ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 2, 'a vendor reference is vendor/VENDOR and nothing deeper');
    ($r, $e) = try_sync(extras => 'ssacli=vendor/hpe');
    ok($r, 'with the vendor directory whole again the sync succeeds') or diag(ref $e ? $e->{msg} : $e);
}
($bad_extra_r, $bad_extra_e) = try_sync(extras => 'ssacli=../x');
ok(!$bad_extra_r && ref $bad_extra_e && $bad_extra_e->{code} == 2, 'an extra directory with .. is refused');

# a local set whose file does not match its checksum, or has none
{
    my $d = "$res/packages/ctrl-exec/0.14.24";
    my $f = "$d/ctrl-exec-common_0.14.24_all.deb";
    my $keep = SyncFixture::slurp($f);
    SyncFixture::spit($f, $keep . "\0");
    my ($r2, $e2) = try_sync();
    ok(!$r2 && ref $e2 && $e2->{code} == 3 && $e2->{msg} =~ /ctrl-exec-common.*has sha256 .* says/, 'a package of a local set that does not match its SHA256SUMS is refused');
    SyncFixture::spit($f, $keep);
    my $sums = SyncFixture::slurp("$d/SHA256SUMS");
    (my $without = $sums) =~ s/^.*ctrl-exec-common.*\n//m;
    SyncFixture::spit("$d/SHA256SUMS", $without);
    ($r2, $e2) = try_sync();
    ok(!$r2 && ref $e2 && $e2->{code} == 3 && $e2->{msg} =~ /ctrl-exec-common.* has no checksum/, 'a package of a local set with no checksum is refused: not Debian\'s, so only on a checksum');
    SyncFixture::spit("$d/SHA256SUMS", $sums);
}

# --- the held set is as it was after a failure
my $live = readlink $debs;
sub unchanged { return readlink($debs) eq $live && !grep { /partial/ } do { opendir(my $d, "$root/out/sets"); readdir $d } }

# a signature by another key
$fx->release('trixie', key => 'bad');
($r, $e) = try_sync();
ok(!$r && ref $e && $e->{code} == 3 && $e->{msg} =~ /signature .* does not verify/, 'a signature that does not verify is refused (exit 3)');
ok(unchanged(), 'the held set is as it was');
$fx->release('trixie');

# a Release altered after signing
{
    my $f = $fx->base_dir('mirror') . '/dists/trixie/InRelease';
    my $t = SyncFixture::slurp($f);
    (my $x = $t) =~ s/Codename: trixie/Codename: trixiX/;
    SyncFixture::spit($f, $x);
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{code} == 3, 'an InRelease changed after signing is refused');
    SyncFixture::spit($f, $t);
}

# a signed Release of another suite
$fx->release('trixie', codename => { trixie => 'bookworm' });
($r, $e) = try_sync();
ok(!$r && ref $e && $e->{msg} =~ /names the Codename 'bookworm', not trixie/, 'a signed Release that names another suite is refused');
$fx->release('trixie');

# expired
$fx->release('trixie-updates', valid_until => 'Sun, 01 Nov 2026 12:00:00 UTC');
($r, $e) = try_sync();
ok(!$r && ref $e && $e->{msg} =~ /past Valid-Until/, 'a Release past Valid-Until is refused');
$fx->release('trixie-updates');

# a Packages.xz that is not what the Release says
{
    my $f = $fx->base_dir('mirror') . '/dists/trixie/main/binary-amd64/Packages.xz';
    my $t = SyncFixture::slurp($f);
    SyncFixture::spit($f, $t . 'x');
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{code} == 3 && $e->{msg} =~ /Packages\.xz is \d+ bytes, its signed Release says/, 'an index of another size than its signed Release is refused');
    SyncFixture::spit($f, substr($t, 0, -1) . (substr($t, -1) eq 'a' ? 'b' : 'a'));
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{msg} =~ /has sha256 .* its signed Release says/, 'an index of the same size and other bytes is refused');
    SyncFixture::spit($f, $t);
}
ok(unchanged(), 'the held set is as it was after the index refusals');

# a .deb that is not what the index says
{
    my $f = $fx->base_dir('mirror') . '/pool/main/t/tang/tang_11-1_amd64.deb';
    my $t = SyncFixture::slurp($f);
    SyncFixture::spit($f, $t . "\0");
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{code} == 3 && $e->{msg} =~ /tang 11-1: the file is \d+ bytes/, 'a package of another size than its index is refused, named');
    my $u = $t;
    substr($u, 100, 1) = substr($u, 100, 1) eq 'A' ? 'B' : 'A';
    SyncFixture::spit($f, $u);
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{msg} =~ /tang 11-1: the file has sha256/, 'a package of the same size and other bytes is refused');
    SyncFixture::spit($f, $t);
}
ok(unchanged(), 'the held set is as it was after the package refusals');

# a missing dependency
{
    my $f = $fx->base_dir('mirror') . '/dists/trixie/main/binary-amd64/Packages';
    my $t = SyncFixture::slurp($f);
    my $fx2 = SyncFixture->can('release');
    (my $x = $t) =~ s/Depends: jose, libc6/Depends: jose, libnothere, libc6/;
    SyncFixture::spit($f, $x);
    system('sh', '-c', "xz -9 -c $f > $f.xz") == 0 or die;
    $fx->release('trixie');
    ($r, $e) = try_sync();
    ok(!$r && ref $e && $e->{code} == 3 && $e->{msg} =~ /lacks 1 package.*\n  libnothere \(needed by tang\)/s, 'a dependency the index lacks is named with what needs it');
    ok(unchanged(), 'nothing was fetched and the held set is as it was');
    ok((!-d "$root/out/sets" || !grep { /partial/ } do { opendir(my $d, "$root/out/sets"); readdir $d }), 'no partial set is left');
    SyncFixture::spit($f, $t);
    system('sh', '-c', "xz -9 -c $f > $f.xz") == 0 or die;
    $fx->release('trixie');
}

# an index that changes while the packages are fetched
{
    my $hook = "$root/hook.sh";
    my $flag = "$root/hook.flag";
    my $inr = $fx->base_dir('mirror') . '/dists/trixie/InRelease';
    my $newer = "$root/InRelease.newer";
    $fx->release('trixie', date => 'Sun, 06 Dec 2026 13:00:00 UTC');
    system('cp', $inr, $newer) == 0 or die;
    $fx->release('trixie');
    SyncFixture::spit($hook, "#!/bin/sh\nfor a in \"\$@\"; do case \"\$a\" in *.deb) if [ ! -e $flag ]; then touch $flag; cp $newer $inr; fi ;; esac; done\nexec curl \"\$@\"\n");
    chmod 0755, $hook;
    unlink $flag;
    ($r, $e) = try_sync(curl => $hook);
    ok(!$r && ref $e && $e->{code} == 3 && $e->{msg} =~ /index of trixie changed during the sync/, 'an index that changes during the sync is refused');
    ok(unchanged(), 'the held set is as it was');
    $fx->release('trixie');
}

# the tools: a missing one is named as missing, before any fetch, never as a signature that does not verify
{
    my $flag = "$root/curl-ran";
    my $spy = "$root/curl-spy";
    SyncFixture::spit($spy, "#!/bin/sh\ntouch $flag\nexec curl \"\$@\"\n");
    chmod 0755, $spy;
    unlink $flag;
    my ($r2, $e2) = try_sync(gpgv => "$root/no-such-gpgv", curl => $spy);
    ok(!$r2 && ref $e2 && $e2->{code} == 4 && $e2->{msg} eq 'gpgv is not installed on the boot server (Debian package gpgv)',
        'no gpgv: exit 4 and "gpgv is not installed on the boot server"') or diag(ref $e2 ? $e2->{msg} : $e2);
    unlike($e2->{msg}, qr/does not verify/, 'it is not reported as a signature that does not verify');
    ok(!-e $flag, 'and nothing was fetched');
    ($r2, $e2) = try_sync(gpgv => "$root/no-such-gpgv", run => { dry_run => 1 });
    ok(!$r2 && ref $e2 && $e2->{code} == 4, 'a dry run checks the tools too');
    ($r2, $e2) = try_sync(gpgv => "$root/no-such-gpgv", xz => "$root/no-such-xz", curl => "$root/no-such-curl", keyring => "$root/no-such.gpg", run => { dry_run => 1 });
    ok(!$r2 && ref $e2 && $e2->{code} == 4 && $e2->{msg} =~ /gpgv is not installed/ && $e2->{msg} =~ /curl is not installed/
        && $e2->{msg} =~ /xz is not installed/ && $e2->{msg} =~ /archive keyring \S+no-such\.gpg is not there/, 'every missing tool and the keyring are named at once');
    local $ENV{HPS_RESOURCES} = $res;
    local $ENV{HPS_CONFIG_BASE} = "$root/nocfg";
    local $ENV{HPS_SYSTEM_REGISTRY} = "$root/nocfg/system.db";
    my $o = `PATH=/usr/bin:/bin $^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap sync --out $root/outtool --proxy http://127.0.0.1:1 --keyring $root/no-such.gpg --dry-run 2>&1`;
    is($? >> 8, 4, 'the verb exits 4 for a missing keyring');
    like($o, qr/archive keyring .*no-such\.gpg is not there/, 'and names it');
}

# the proxy
{
    my ($r2, $e2) = try_sync(mirror => 'http://127.0.0.1:9/debian');
    ok(!$r2 && ref $e2 && $e2->{code} == 3 && $e2->{msg} =~ /no proxy: the sync fetches only through the cluster's proxy/, 'an http archive with no proxy is refused: only the proxy is a way out');
    ($r2, $e2) = try_sync(mirror => 'http://127.0.0.1:9/debian', proxy => 'http://127.0.0.1:1');
    ok(!$r2 && ref $e2 && $e2->{code} == 1 && $e2->{msg} =~ /upstream refused or unreachable via proxy http:\/\/127\.0\.0\.1:1: host 127\.0\.0\.1/, 'a proxy that refuses is reported with the host and the proxy, exit 1');
    ok(unchanged(), 'the held set is as it was');
    # a proxy that takes CONNECT only answers an http:// address with 405
    my $deny = "$root/curl-405";
    SyncFixture::spit($deny, "#!/bin/sh\necho 'curl: (22) The requested URL returned error: 405' >&2\nexit 22\n");
    chmod 0755, $deny;
    ($r2, $e2) = try_sync(mirror => 'http://deb.example.test/debian', proxy => 'http://127.0.0.1:1', curl => $deny);
    ok(!$r2 && ref $e2 && $e2->{code} == 1 && $e2->{msg} =~ /does not relay plain http/ && $e2->{msg} =~ /an https mirror is the answer/,
        'a 405 from the proxy for an http mirror says the proxy does not relay plain http and an https mirror is the answer');
    ($r2, $e2) = try_sync(mirror => 'https://deb.example.test/debian', proxy => 'http://127.0.0.1:1', curl => $deny);
    ok(!$r2 && ref $e2 && $e2->{code} == 1 && $e2->{msg} !~ /does not relay plain http/, 'the same 405 for an https mirror is not blamed on plain http');
    my $dflt = HPS::Bootstrap::Sync->new(resources => $res);
    is($dflt->{mirror}, 'https://deb.debian.org/debian', 'the default mirror is https');
    is($dflt->{security}, 'https://security.debian.org/debian-security', 'the default security mirror is https');
    is(HPS::Bootstrap::Sync->new(resources => $res, mirror => 'http://m.example.test/debian')->{mirror}, 'http://m.example.test/debian', 'an http mirror a site sets is kept');
    ($r2, $e2) = try_sync(proxy => 'ftp://x');
    ok(!$r2 && ref $e2 && $e2->{code} == 2, 'a proxy that is not http://host:port is a usage error');
}

# the verb itself (bin/hps-bootstrap sync): dispatch, the proxy rule, the exit codes
{
    my $cli = "$Bin/../bin/hps-bootstrap";
    local $ENV{HPS_RESOURCES} = $res;
    local $ENV{HPS_CONFIG_BASE} = "$root/nocfg";
    local $ENV{HPS_SYSTEM_REGISTRY} = "$root/nocfg/system.db";
    my $o = `$^X -I$Bin/../lib/perl $cli sync --out $root/outcli --mirror http://127.0.0.1:9/debian 2>&1`;
    is($? >> 8, 3, 'the sync verb with an http archive and no proxy exits 3');
    like($o, qr/no proxy: the sync fetches only through the cluster's proxy/, 'and says why');
    $o = `$^X -I$Bin/../lib/perl $cli sync --out $root/outcli --mirror file://$root/mirror --security-mirror file://$root/security --keyring $root/keyring.gpg --dry-run 2>&1`;
    is($? >> 8, 3, 'against the fake archive the verb runs as far as the closure of the real package list, which the fake lacks');
    like($o, qr/the archive index lacks \d+ package/, 'and names them');
    $o = `$^X -I$Bin/../lib/perl $cli sync --bogus 2>&1`;
    is($? >> 8, 2, 'an unknown option is a usage error');
    ok(!-e "$root/outcli/debs", 'the refusals wrote no set');
}

# what a published image names stays
{
    my $old = names_in($debs) ? $debs : $debs;
    my $oldlive = readlink $debs;
    make_path("$root/out/aaaaaaaaaaaa");
    my $libc = "$debs/libc6_2.41-2_amd64.deb";
    my $oldsha = sha256_hex(SyncFixture::slurp($libc));
    SyncFixture::spit("$root/out/aaaaaaaaaaaa/manifest.json", encode_json({ version => 'aaaaaaaaaaaa',
        packages => [ { name => 'libc6', version => '2.41-2', arch => 'amd64', sha256 => $oldsha } ] }));
    # the archive moves on: libc6 3.0 in updates, and 2.41-2 is no longer indexed
    my $fxu = $fx->{suites}{'trixie-updates'};
    $fxu->{pk} = [ { name => 'libc6', version => '3.0-1' } ];
    $fx->{suites}{trixie}{pk} = [ grep { $_->{name} ne 'libc6' } @{ $fx->{suites}{trixie}{pk} } ];
    $fx->build;
    ($r, $e) = try_sync();
    ok($r, 'a sync after the archive moved on succeeds') or diag(ref $e ? $e->{msg} : $e);
    ok(-f "$debs/libc6_3.0-1_amd64.deb" && -f "$debs/libc6_2.41-2_amd64.deb", 'the new libc6 and the one the published image names are both in the set');
    is($r->{kept}, 1, 'one file was kept');
    ok(readlink($debs) ne $oldlive, 'debs points at the new set');
    ok(-d "$root/out/$oldlive" || -d "$root/out/sets/" . ($oldlive =~ s{^sets/}{}r), 'and the old set is still there');
}

# the swap: a plain directory where the link goes is moved aside once
{
    my $out2 = "$root/out2";
    make_path("$out2/debs");
    SyncFixture::spit("$out2/debs/marker", "old\n");
    my ($r2, $e2) = try_sync(out => $out2);
    ok($r2, 'a sync over a plain debs directory succeeds') or diag(ref $e2 ? $e2->{msg} : $e2);
    ok(-l "$out2/debs" && (grep { /^previous-/ } do { opendir(my $d, "$out2/sets"); readdir $d }), 'the old directory is kept as previous-<stamp> and debs is a link');
    # many syncs keep three sets
    for my $i (1 .. 4) { try_sync(out => $out2) }
    opendir(my $d, "$out2/sets");
    my @sets = grep { !/^\./ } readdir $d;
    ok(@sets <= 4, 'older sets are pruned (' . scalar(@sets) . ' left)');
}

done_testing;
