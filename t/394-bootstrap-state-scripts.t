#!/usr/bin/env perl
# The two node scripts of the bootstrap layer that take the copy of the IPS state:
# bootstrap/scripts/ips-state-receive and ips-state-status (docs/STATE.md, "On the bootstrap layer"),
# against a temporary state root. The mounted check is replaced by the test hook
# HPS_TEST_ONLY_STATE_MOUNTED; one test runs without it and sees the real check refuse.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Copy qw(copy);
use JSON::PP qw(decode_json);
use MIME::Base64 qw(encode_base64);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::State;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP  = tempdir(CLEANUP => 1);
my $ROOT = "$Bin/..";
my $N    = 0;

sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }
sub spit {
    my ($p, $t) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!";
    print {$fh} $t;
    close $fh;
    chmod 0664, $p;
}

# The scripts as they are installed: beside hps-state (a link to the real one, which finds its library).
my $BIN = "$TMP/sbin";
make_path($BIN);
for my $s (qw(ips-state-receive ips-state-status)) {
    copy("$ROOT/bootstrap/scripts/$s", "$BIN/$s") or die "$s: $!";
    chmod 0755, "$BIN/$s";
}
symlink("$ROOT/bin/hps-state", "$BIN/hps-state") or die "link: $!";

my $PERSIST = "$TMP/persist";
my $STATE   = "$TMP/state";
make_path($PERSIST, $STATE);
sub conf { spit("$PERSIST/bootstrap.conf", $_[0]) }
conf("# the bootstrap layer\nSTATE_DEVICE=/dev/sda4\nSTATE_MOUNT=$STATE\n");

# run($script_dir, $script, $stdin, \%env, @args): ($exit, $stdout, $stderr)
sub run {
    my ($dir, $script, $in, $env, @args) = @_;
    my $f = "$TMP/io.$$." . ++$N;
    spit("$f.in", $in // '');
    my $pid = fork() // die;
    if (!$pid) {
        open(STDIN, '<', "$f.in");
        open(STDOUT, '>', "$f.out");
        open(STDERR, '>', "$f.err");
        %ENV = (PATH => $ENV{PATH}, HPS_PERSIST => $PERSIST, HPS_STATE_NO_SYSLOG => 1, %{ $env // {} });
        exec("$dir/$script", @args) or exit 127;
    }
    waitpid($pid, 0);
    my @r = ($? >> 8, slurp("$f.out") // '', slurp("$f.err") // '');
    unlink "$f.in", "$f.out", "$f.err";
    return @r;
}
my %MOUNTED = (HPS_TEST_ONLY_STATE_MOUNTED => 1);
my %NOT     = (HPS_TEST_ONLY_STATE_MOUNTED => 0);
sub rcv { my ($in, $env, @a) = @_; return run($BIN, 'ips-state-receive', $in, $env, @a) }
sub sts { my ($env, @a) = @_; return run($BIN, 'ips-state-status', '', $env, @a) }
sub tree_list {
    my @l;
    open(my $p, '-|', 'find', $STATE, '-mindepth', '1') or die;
    while (<$p>) { chomp; push @l, $_ }
    close $p;
    return join "\n", sort @l;
}

my $H64 = 'a' x 64;

# --- arguments ----------------------------------------------------------------------------------
for my $bad (
    [], ['frobnicate'], ['begin'], ['begin', 1, 2, $H64], ['begin', 'x', 1, $H64, $H64],
    ['begin', 1, 0, $H64, $H64], ['begin', 1, 'x', $H64, $H64], ['begin', 1, 1, 'a' x 63, $H64], ['begin', 1, 1, $H64, 'a' x 65],
    ['begin', 1, 1, 'A' x 64, $H64], ['begin', 1, 1, $H64, $H64, 'extra'], ['begin', '1;ls', 1, $H64, $H64],
    ['chunk'], ['chunk', 1], ['chunk', 'x', 0], ['chunk', 1, 'x'], ['chunk', 1, 0, 'extra'], ['chunk', 1, '-1'],
    ['commit'], ['commit', 'x'], ['commit', 1, 2], ['commit', '-1'], ['commit', '1 2'],
    ['setaside'], ['setaside', 1], ['setaside', 'x', 1], ['setaside', 1, 'x'], ['setaside', 1, 2, 3], ['setaside', '-1', 1],
) {
    my ($rc, $out, $err) = rcv('', \%MOUNTED, @$bad);
    is($rc, 2, 'refused as usage (2): ' . join(' ', map { length > 12 ? substr($_, 0, 12) . '..' : $_ } @$bad));
    is($out, '', '... with no output');
}
is(tree_list(), '', 'no bad call wrote anything under the state root');

# --- the volume is not mounted -----------------------------------------------------------------------
{
    my ($rc, $out, $err) = rcv('', \%NOT, 'begin', 3, 1, $H64, $H64);
    is($rc, 3, 'not mounted: refused (3)');
    is($out, '', '... no output');
    is(scalar(() = $err =~ /\n/g), 1, '... one line');
    like($err, qr/not mounted at \Q$STATE\E/, '... that says the volume is not mounted, and where');
    is(tree_list(), '', '... and nothing was written');
    ($rc, $out, $err) = rcv('', {}, 'commit', 3);
    is($rc, 3, 'without the hook the real check runs and refuses a directory that is no mount point');
    like($err, qr/not mounted/, '... the same words');
    is(tree_list(), '', '... nothing was written');
}

# --- the configuration -----------------------------------------------------------------------------------
{
    my %cases = (
        'a line that is not NAME=value'       => "STATE_MOUNT=$STATE\nthis is not a setting\n",
        'a line that would run something'     => "STATE_MOUNT=\$(touch $TMP/pwned)\n",
        'STATE_MOUNT twice'                   => "STATE_MOUNT=$STATE\nSTATE_MOUNT=$STATE\n",
        'STATE_MOUNT of /'                    => "STATE_MOUNT=/\n",
        'a relative STATE_MOUNT'              => "STATE_MOUNT=state\n",
        'a STATE_MOUNT that climbs'           => "STATE_MOUNT=$STATE/../x\n",
    );
    for my $name (sort keys %cases) {
        conf($cases{$name});
        my ($rc, $out, $err) = rcv('', \%MOUNTED, 'commit', 3);
        is($rc, 3, "$name: refused (3)");
        is($out, '', '... no output');
        ok(!-e "$TMP/pwned", '... nothing was executed');
        my ($rc2) = sts(\%MOUNTED);
        is($rc2, 3, "$name: ips-state-status refuses it too");
    }
    conf("STATE_MOUNT=\"$STATE\"\n");
    my ($rc, $out) = rcv('', \%MOUNTED, 'begin', 3, 1, $H64, $H64);
    is($rc, 0, 'a quoted value is read') or diag $out;
    rcv('', \%MOUNTED, 'commit', 3);    # leaves a refusal behind that cleans incoming
    make_path("$STATE");
    unlink "$PERSIST/bootstrap.conf";
    ($rc, my $o, my $e) = rcv('', \%NOT, 'commit', 3);
    is($rc, 3, 'no configuration file: the default root is used, and the volume is not mounted there');
    like($e, qr{/var/lib/hps-ips}, '... and it names the default');
    conf("STATE_DEVICE=/dev/sda4\nSTATE_MOUNT=$STATE\n");
    system('rm', '-rf', "$STATE/incoming", "$STATE/replica", "$STATE/.receive.lock");
    is(tree_list(), '', 'the state root is clean again');
}

# --- setaside through the script ------------------------------------------------------------------------------------
{
    my ($rc, $out, $err) = rcv('', \%MOUNTED, 'setaside', 5, 1);
    is($rc, 1, 'setaside with no replica held: the receiver refused (1)');
    like($out, qr/\Arefused: no replica is held/, '... and says so on standard output');
    ($rc, $out, $err) = rcv('', \%NOT, 'setaside', 5, 1);
    is($rc, 3, 'setaside on a volume that is not mounted: refused here (3)');
    is($out, '', '... no output');
    system('rm', '-rf', "$STATE/incoming", "$STATE/replica", "$STATE/archive", "$STATE/.receive.lock");
    is(tree_list(), '', 'the state root is clean again');
}

# --- hps-state is not found ---------------------------------------------------------------------------------------
{
    my $lone = "$TMP/lone";
    make_path($lone);
    copy("$ROOT/bootstrap/scripts/ips-state-receive", "$lone/ips-state-receive");
    chmod 0755, "$lone/ips-state-receive";
    SKIP: {
        skip '/usr/local/sbin/hps-state exists on this machine', 2 if -x '/usr/local/sbin/hps-state';
        my ($rc, $out, $err) = run($lone, 'ips-state-receive', '', \%MOUNTED, 'commit', 3);
        is($rc, 1, 'no hps-state beside the script or in /usr/local/sbin: failed (1)');
        like($err, qr/hps-state is not beside this script or in \/usr\/local\/sbin/, '... and says where it looked');
    }
}

# --- a whole copy -----------------------------------------------------------------------------------------------------------
my $src = "$TMP/src";
spit("$src/hps-config/GENERATION", "11\n");
spit("$src/hps-config/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n");
spit("$src/hps-config/clusters/lab/hosts/525400000001.db/STATE.json", "\"READY\"\n");
spit("$src/hps-config/blob.bin", join('', map { sprintf("%08d line of a file that is cut into chunks\n", $_) } 1 .. 1500));

my $before = tree_list();
{
    my ($rc, $out, $err) = sts(\%MOUNTED);
    is($rc, 0, 'status of an empty state root answers');
    like($out, qr/\Astate volume: mounted at \Q$STATE\E\n/, '... the first line says mounted');
    like($out, qr/replica current: none/, '... and nothing is held yet');
    is(tree_list(), $before, 'status wrote nothing');
}

my $pack = HPS::State::make_pack(root => $src, sender => 'ips-a', chunk_size => 4096, tmpdir => $TMP);
cmp_ok($pack->{chunks}, '>', 3, 'the copy is cut into several chunks');
my $g = $pack->{generation};
{
    my ($rc, $out) = rcv('', \%MOUNTED, 'begin', $g, $pack->{chunks}, $pack->{sha256}, $pack->{content_sha256});
    is($rc, 0, 'begin') or diag $out;
    is($out, "begin: generation $g, $pack->{chunks} chunks\n", '... its last line is the receiver\'s');
    open(my $fh, '<:raw', $pack->{stream}) or die;
    my $all_ok = 1;
    for my $i (0 .. $pack->{chunks} - 1) {
        read($fh, my $buf, $pack->{chunk_size});
        my ($c, $o) = rcv(encode_base64($buf, ''), \%MOUNTED, 'chunk', $g, $i);
        $all_ok = 0 unless $c == 0 && $o eq "chunk $i stored\n";
    }
    close $fh;
    ok($all_ok, 'every chunk is stored, the standard input passed through');
    my ($c, $o) = rcv('', \%MOUNTED, 'commit', $g);
    is($c, 0, 'commit');
    like($o, qr/\Acommit: generation $g is now replica\/current \(\d+ entries\)\n\z/, '... the receiver\'s line, and nothing after it');
    ok(-l "$STATE/replica/current", 'replica/current is under the state root');
    ok(!-e "/var/lib/hps-ips/replica", 'and not under the default root');
}
{
    my ($rc, $out, $err) = sts(\%MOUNTED);
    like($out, qr/replica current: generation $g, received 20/, 'status text names the generation');
    ($rc, $out, $err) = sts(\%MOUNTED, '--json');
    is($rc, 0, 'status --json');
    my $j = eval { decode_json($out) };
    ok($j, '... is JSON') or diag $out;
    is($j->{mounted}, JSON::PP::true, '... mounted is true');
    is($j->{state_root}, $STATE, '... and names the root');
    is($j->{current}{generation}, $g, '... the generation held');
    is($j->{current}{content_sha256}, $pack->{content_sha256}, '... and the content hash of what it holds');
    my $listing = tree_list();
    sts(\%MOUNTED, '--json');
    is(tree_list(), $listing, 'status changes nothing');

    ($rc, $out, $err) = sts(\%NOT, '--json');
    is($rc, 0, 'status of a volume that is not mounted answers (0)');
    $j = decode_json($out);
    is_deeply($j, { mounted => JSON::PP::false, state_root => $STATE }, '... mounted false, and only that');
    ($rc, $out) = sts(\%NOT);
    is($out, "state volume: not mounted at $STATE\n", '... text says so');
    ($rc, $out, $err) = sts(\%MOUNTED, '--bogus');
    is($rc, 2, 'an unknown argument is a usage error');
}
{
    my ($rc, $out) = rcv('', \%MOUNTED, 'begin', $g, $pack->{chunks}, $pack->{sha256}, $pack->{content_sha256});
    is($rc, 0, 'the same copy again');
    like($out, qr/\Aalready held/, '... is already held');
    ($rc, $out) = rcv('', \%MOUNTED, 'begin', $g - 1, 1, $H64, $H64);
    is($rc, 1, 'a lower generation: the receiver refuses (1)');
    like($out, qr/\Arefused: .*lower/, '... and its line is on standard output');
}
$pack->{cleanup}->();

# --- the holder: <state>/live.holder (docs/adr/0013-the-boot-server-floats.md) ----------------------------------
{
    my $g2 = 77;
    my ($rc, $out) = sts(\%MOUNTED);
    like($out, qr/^holder=no$/m, 'status: holder=no while live.holder is not there');
    ($rc, $out) = sts(\%MOUNTED, '--json');
    my $j = decode_json($out);
    is($j->{holder}, JSON::PP::false, '... json: holder is false');
    is_deeply($j->{holder_file}, {}, '... and holder_file is empty');
    spit("$STATE/live.holder", "host=bsl1\nboot_id=0123-abcd\ngeneration=$g2\nsince=2026-12-10T10:00:00Z\nother=ignored\n");
    ($rc, $out) = sts(\%MOUNTED);
    like($out, qr/^holder=yes host=bsl1 boot_id=0123-abcd generation=$g2 since=2026-12-10T10:00:00Z$/m, 'status: holder=yes and the fields of the file');
    unlike($out, qr/other=/, '... and no field it does not know');
    ($rc, $out) = sts(\%MOUNTED, '--json');
    $j = decode_json($out);
    is($j->{holder}, JSON::PP::true, '... json: holder is true');
    is_deeply($j->{holder_file}, { host => 'bsl1', boot_id => '0123-abcd', generation => $g2, since => '2026-12-10T10:00:00Z' }, '... and holder_file holds the four fields');
    ($rc, $out) = rcv('', \%MOUNTED, 'begin', 999, 1, $H64, $H64);
    is($rc, 1, 'a holder receives nothing: begin is refused (1)');
    like($out, qr/live\.holder exists/, '... and the line names the file');
    ($rc, $out) = sts(\%NOT, '--json');
    is_deeply(decode_json($out), { mounted => JSON::PP::false, state_root => $STATE }, 'a volume that is not mounted has no holder member');
    unlink "$STATE/live.holder";
}

done_testing;
