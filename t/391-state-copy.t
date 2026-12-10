#!/usr/bin/env perl
# The copy of the IPS state between two directories on one machine (docs/STATE.md): the state set,
# MANIFEST, pack, push through a transport that runs `bin/hps-state receive` as a separate process,
# and the receiver verbs verify, status, promote and archive. A refused copy leaves replica/current
# pointing at the same, still whole, generation.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use File::Find ();
use Digest::SHA qw(sha256_hex);
use MIME::Base64 qw(encode_base64);
use POSIX ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Generation;
use HPS::State;
use HPS::State::Receive;

local $ENV{HPS_STATE_NO_SYSLOG} = 1;
my $TMP  = tempdir(CLEANUP => 1);
my $BIN  = "$Bin/../bin/hps-state";
my $N    = 0;

sub slurp { open(my $fh, '<:raw', $_[0]) or return; local $/; return scalar <$fh> }
sub spit {
    my ($p, $t, $mode) = @_;
    make_path($p =~ s{/[^/]+\z}{}r);
    open(my $fh, '>:raw', $p) or die "$p: $!"; print {$fh} $t; close $fh;
    chmod $mode, $p if defined $mode;
}

# run($stdin, @cmd): ($exit, $stdout_and_stderr)
sub run {
    my ($in, @cmd) = @_;
    my $f = "$TMP/io.$$." . ++$N;
    spit("$f.in", $in // '');
    my $pid = fork() // die;
    if (!$pid) {
        open(STDIN, '<', "$f.in");
        open(STDOUT, '>', "$f.out");
        open(STDERR, '>&', \*STDOUT);
        exec(@cmd) or exit 127;
    }
    waitpid($pid, 0);
    my $out = slurp("$f.out") // '';
    unlink "$f.in", "$f.out";
    return ($? >> 8, $out);
}

sub state { my ($root, @a) = @_; return run('', $^X, $BIN, @a, '--root', $root) }

# transport($recv_root, filter => sub ($action, $args, \$input) -> undef | {ok,text}): runs bin/hps-state receive.
sub transport {
    my ($recv, %o) = @_;
    return sub {
        my ($action, $args, $input) = @_;
        if ($o{filter}) {
            my $r = $o{filter}->($action, $args, \$input);
            return $r if $r;
        }
        my ($rc, $out) = run($input, $^X, $BIN, 'receive', '--root', $recv, $action, @$args);
        $out =~ s/\s+\z//;
        return { ok => $rc == 0 ? 1 : 0, text => $out };
    };
}

# The source state: what a boot server's /srv holds, small.
sub make_source {
    my ($root) = @_;
    my $h = "$root/hps-config";
    spit("$h/GENERATION", "7\n", 0664);
    spit("$h/system.db/ACTIVE_CLUSTER.json", "\"lab\"\n", 0664);
    spit("$h/os.db/x86_64_nixos_26.os/.os_id", "x86_64:nixos:26\n", 0664);
    spit("$h/clusters/lab/cluster.db/network_dhcp_ip.json", "\"10.0.0.1\"\n", 0664);
    spit("$h/clusters/lab/hosts/525400000001.db/STATE.json", "\"READY\"\n", 0664);
    spit("$h/clusters/lab/hosts/525400000001.db/with space and %.json", "\"odd name\"\n", 0664);
    spit("$h/clusters/lab/workloads/w1.json", "{\"vms\":[]}\n", 0664);
    spit("$h/clusters/lab/workloads/.w1.run.lock", '', 0660);
    spit("$h/clusters/lab/workloads/.define.lock", '', 0660);
    spit("$h/clusters/lab/issues/0001.json", "{}\n", 0664);
    spit("$h/clusters/lab/issues/.lock", '', 0664);
    spit("$h/clusters/lab/keysafe/525400000001/zfs-enc.key", ('k' x 32), 0600);
    chmod 0700, "$h/clusters/lab/keysafe", "$h/clusters/lab/keysafe/525400000001";
    spit("$h/clusters/lab/bin-like", "#!/bin/sh\n", 0755);
    spit("$h/extra/boot.txt", "tftp\n", 0644);
    mkdir "$h/clusters/lab/empty";
    mkdir "$h/clusters/lab/setgid";
    chmod 02775, "$h/clusters/lab/setgid";
    symlink('system.db/ACTIVE_CLUSTER.json', "$h/active-link") or die;
    # left out
    spit("$h/clusters/lab/jobs/new/j1.json", "{}\n");
    spit("$h/clusters/lab/services/dns_hosts", "x\n");
    spit("$h/system.db/.lock/ACTIVE_CLUSTER.lock", "pid:1\n");
    spit("$h/clusters/lab/hosts/525400000001.db/.lock/STATE.lock", "pid:1\n");
    spit("$h/system.db/ACTIVE_CLUSTER.json.12345.tmp", "t\n");
    spit("$h/clusters/lab/keysafe/525400000001/.tmp.123.abcdef012345", "t\n", 0600);
    spit("$h/services/supervisord.conf", "x\n");
    spit("$h/.GENERATION.lock", '', 0664);
    spit("$h/.GENERATION.99.tmp", "9\n", 0664);
    # ctrl-exec
    spit("$root/ctrl-exec/conf/ca.pem", "ca\n", 0644);
    spit("$root/ctrl-exec/conf/dispatcher.key", "dk\n", 0600);
    spit("$root/ctrl-exec/state/agents/a1.json", "{}\n", 0644);
    spit("$root/ctrl-exec/state/pairing/p1.json", "{}\n", 0644);
    spit("$root/ctrl-exec/state/other/o1.json", "{}\n", 0644);
    spit("$root/ctrl-exec/state/runs/r1.json", "{}\n", 0644);
    spit("$root/ctrl-exec/state/locks/l1.lock", "\n", 0644);
    spit("$root/elsewhere/not-state", "x\n");
    return;
}

my @ABSENT_RE = (qr{(?:\A|/)(?:jobs|services|\.lock)(?:/|\z)}, qr{\.lock\z}, qr{\.[0-9]+\.tmp\z}, qr{/\.tmp\.[0-9]+\.[0-9a-f]+\z},
    qr{\Actrl-exec/state/(?:runs|locks)(?:/|\z)}, qr{\Aelsewhere});

# snapshot($dir): { path => "kind mode size-or-target sha" } for everything under $dir except MANIFEST.
sub snapshot {
    my ($dir, $skip_absent) = @_;
    my %s;
    my $e = HPS::State::Receive::scan_tree($dir);
    for my $p (keys %$e) {
        next if $skip_absent && grep { $p =~ $_ } @ABSENT_RE;
        my $r = $e->{$p};
        $s{$p} = join ' ', $r->{kind}, sprintf('%04o', $r->{mode} & ($r->{kind} eq 'l' ? 0 : 07777)),
            $r->{kind} eq 'f' ? ($r->{size}, sha256_hex(slurp("$dir/$p"))) : $r->{kind} eq 'l' ? $r->{target} : '-';
    }
    return \%s;
}

sub leftover { opendir(my $dh, $_[0]) or return 0; my @l = grep { /^\.hps-state-pack\./ } readdir $dh; closedir $dh; return scalar @l }

sub cur { my ($recv) = @_; return -l "$recv/replica/current" ? readlink("$recv/replica/current") : undef }
sub whole { my ($recv) = @_; my ($rc) = state($recv, 'verify', 'replica/current'); return $rc == 0 }

# push($src, $recv, %o)
sub do_push {
    my ($src, $recv, %o) = @_;
    return HPS::State::push(root => $src, sender => 'ips-a', send => transport($recv, %{ $o{t} // {} }), chunk_size => $o{chunk_size});
}

# refused_keeps($label, $recv, $before, $result): the push was refused, current is as before and whole.
sub refused_keeps {
    my ($label, $recv, $before, $r) = @_;
    ok(!$r->{ok}, "$label: refused") or diag "got: $r->{text}";
    is(cur($recv), $before, "$label: replica/current is the same generation");
    ok(whole($recv), "$label: and still whole");
    return $r;
}

my $src  = "$TMP/src";
my $recv = "$TMP/recv";
make_path($src, $recv);
make_source($src);

# --- units ----------------------------------------------------------------------------
is(HPS::State::Receive::dec(HPS::State::Receive::enc("a b\tc%d\x{e9}/x-y_z.0")), "a b\tc%d\x{e9}/x-y_z.0", 'encoding round trips');
is(HPS::State::Receive::enc("a b/c"), 'a%20b/c', 'a space is encoded');
ok(!defined HPS::State::Receive::dec('a b'), 'a space is not valid in an encoded field');
ok(HPS::State::Receive::link_escapes('a/b', '../../x'), 'a link out of the tree escapes');
ok(HPS::State::Receive::link_escapes('a/b', '/etc/passwd'), 'an absolute link escapes');
ok(!HPS::State::Receive::link_escapes('a/b', '../c'), 'a link inside the tree does not');
ok(HPS::State::in_set('hps-config/clusters/lab/hosts/x.db/k.json', 0), 'a registry file is in the set');
ok(!HPS::State::in_set('hps-config/clusters/lab/jobs', 1), 'a jobs directory is out');
ok(!HPS::State::in_set('ctrl-exec/state/runs', 1), 'ctrl-exec/state/runs is out');
ok(HPS::State::in_set('ctrl-exec/state/agents', 1), 'ctrl-exec/state/agents is in');
ok(HPS::State::in_set('hps-config/extra/boot.txt', 0), 'a plain directory beside clusters/ is in');

# --- manifest verb ----------------------------------------------------------------------
my ($rc, $mtext) = state($src, 'manifest');
is($rc, 0, 'hps-state manifest runs');
my $m = eval { HPS::State::Receive::parse_manifest($mtext) };
ok($m, 'the manifest parses') or diag $@;
is($m->{generation}, 7, 'the manifest carries the generation');
my @paths = @{ $m->{order} };
is_deeply(\@paths, [ sort @paths ], 'entries are sorted by path');
ok((grep { $_ eq 'hps-config/clusters/lab/hosts/525400000001.db/with space and %.json' } @paths), 'a path with spaces and a percent is listed');
like($mtext, qr{ hps-config/clusters/lab/hosts/525400000001\.db/with%20space%20and%20%25\.json\n}, '... encoded');
ok(!(grep { my $p = $_; grep { $p =~ $_ } @ABSENT_RE } @paths), 'no excluded path is listed');
is($m->{entries}{'hps-config/clusters/lab/setgid'}{mode}, 02775, 'the setgid bit is recorded');
is($m->{entries}{'hps-config/active-link'}{kind}, 'l', 'a link is carried as a link');
is($m->{entries}{'ctrl-exec/state/other'}{kind}, 'd', 'another directory under ctrl-exec/state is carried');
ok(!exists $m->{entries}{'ctrl-exec/state/runs'} && !exists $m->{entries}{'ctrl-exec/state/locks'}, 'ctrl-exec/state/runs and locks are out');
ok(exists $m->{entries}{'hps-config/clusters/lab/empty'}, 'an empty directory is carried');
ok(!leftover($src), 'no staging directory is left by the manifest verb');

{ my ($c, $o) = state($src, 'generation'); is($o, "7\n", 'hps-state generation --root prints the counter') }

# --- a whole copy ---------------------------------------------------------------------------
my $p7 = HPS::State::make_pack(root => $src, sender => "ips-a", chunk_size => 4096, tmpdir => $TMP);
my $r = HPS::State::_push(transport($recv), $p7);
ok($r->{ok}, 'first push accepted') or diag $r->{text};
cmp_ok($r->{chunks}, '>', 3, 'the stream was cut into several chunks');
is(cur($recv), 'gen-7', 'replica/current is gen-7');
ok(whole($recv), 'the copy verifies');
is_deeply(snapshot("$recv/replica/current"), snapshot($src, 1), 'the two trees are equal file by file (excluded names aside)');
for my $gone (qw(jobs services .lock)) {
    my @f; File::Find::find({ no_chdir => 1, wanted => sub { push @f, $File::Find::name if (split m{/}, $File::Find::name)[-1] eq $gone } }, "$recv/replica/current");
    is(scalar @f, 0, "no '$gone' directory in the copy");
}
ok(!-e "$recv/replica/current/ctrl-exec/state/runs" && !-e "$recv/replica/current/ctrl-exec/state/locks", 'ctrl-exec/state/runs and locks are not in the copy');
ok(-f "$recv/replica/current/ctrl-exec/state/agents/a1.json", 'ctrl-exec/state/agents is');
ok(-f "$recv/replica/current/MANIFEST", 'MANIFEST is in the copy');
is(slurp("$recv/replica/current/hps-config/GENERATION"), "7\n", 'GENERATION is in the copy');
ok(!leftover($src), 'no staging directory is left behind');
{
    my ($c, $o) = state($recv, 'status');
    like($o, qr/replica current: generation 7, received 20/, 'status names the current generation and when it was received');
    ($c, $o) = state($recv, 'status', '--json');
    my $j = JSON::PP::decode_json($o);
    is($j->{current}{generation}, 7, 'status --json: current');
    ok(!defined $j->{live} && !defined $j->{previous} && !@{ $j->{incoming} }, 'status --json: no live, no previous, no leftover');
}

$r = HPS::State::_push(transport($recv), $p7);
$p7->{cleanup}->();
{
    sleep 2;    # a pack made in another second has another created time and another stream hash
    my $again = do_push($src, $recv, chunk_size => 4096);
    ok($again->{ok} && $again->{held}, 'a second pack of the same generation, made later, is already held') or diag $again->{text};
    my @acts;
    my $held = HPS::State::push(root => $src, sender => 'ips-b', send => transport($recv, filter => sub { push @acts, $_[0]; return }));
    is_deeply(\@acts, ['begin'], '... and the sender sends no chunk (a different sender name does not matter)');
    ok($held->{ok} && $held->{held}, '... and counts it a success');
    is(cur($recv), 'gen-7', '... nothing was written');
}
ok($r->{ok} && $r->{held}, 'the same state again: already held');
like($r->{text}, qr/^already held/, '... and the receiver says so');
is(cur($recv), 'gen-7', '... nothing changed');

# --- refusals ------------------------------------------------------------------------------------
# a new generation to send
spit("$src/hps-config/clusters/lab/cluster.db/network_dhcp_ip.json", "\"10.0.0.2\"\n", 0664);
spit("$src/hps-config/GENERATION", "8\n", 0664);

my $p8 = HPS::State::make_pack(root => $src, sender => "ips-a", chunk_size => 4096, tmpdir => $TMP);
my $nchunks = $p8->{chunks};
cmp_ok($nchunks, '>', 3, 'the test stream has several chunks');

# send_stream($stream, $gen, %o): begin, chunks, commit by hand
sub send_stream {
    my ($stream, $gen, %o) = @_;
    my $bytes = slurp($stream);
    my $cs = $o{chunk_size} // 4096;
    my $n  = int((length($bytes) + $cs - 1) / $cs) || 1;
    my $mf = qx(tar -xOf '$stream' MANIFEST 2>/dev/null);
    my $content = $o{content_begin} // (eval { HPS::State::Receive::parse_manifest($mf)->{content} } // ('c' x 64));
    return HPS::State::_push(transport($recv, %{ $o{t} // {} }),
        { generation => $o{gen_begin} // $gen, chunks => $n, sha256 => sha256_hex($bytes), content_sha256 => $content,
          stream => $stream, chunk_size => $cs });
}

# cut after every chunk
for my $k (0 .. $nchunks - 1) {
    my $t = { filter => sub { my ($a, $args) = @_; return $a eq 'chunk' && $args->[1] >= $k ? { ok => 1, text => 'dropped' } : undef } };
    my $res = send_stream($p8->{stream}, 8, t => $t);
    refused_keeps("a stream cut after $k chunks", $recv, 'gen-7', $res);
    like($res->{text}, qr/missing|hash/, '... for the missing chunk');
    ok(!-e "$recv/incoming/8.partial" && !-e "$recv/incoming/8.tree", '... and the incoming tree of that generation is gone');
}

# a changed chunk
{
    my $t = { filter => sub { my ($a, $args, $in) = @_;
        return unless $a eq 'chunk' && $args->[1] == 1;
        my $b = MIME::Base64::decode_base64($$in); substr($b, 10, 1) = chr(ord(substr($b, 10, 1)) ^ 1);
        $$in = encode_base64($b, ''); return } };
    my $res = send_stream($p8->{stream}, 8, t => $t);
    refused_keeps('a changed chunk', $recv, 'gen-7', $res);
    like($res->{text}, qr/stream hash/, '... the stream hash names it');
}

# streams built by hand from the pack: mutate the unpacked tree, retar
sub unpack_stream {
    my ($stream, $name) = @_;
    my $d = "$TMP/$name";
    remove_tree($d); make_path($d);
    system('tar', '-xpf', $stream, '-C', $d) == 0 or die;
    return $d;
}
sub retar {
    my ($d, $name, @extra) = @_;
    my $s = "$TMP/$name.tar";
    unlink $s;
    my @m = grep { $_ ne 'MANIFEST' && -e "$d/$_" } qw(hps-config ctrl-exec);
    push @m, 'MANIFEST' if -e "$d/MANIFEST";
    system('tar', '-cf', $s, @extra, '-C', $d, '--', @m) == 0 or die;
    return $s;
}
sub rewrite_manifest {   # new manifest text for the tree, as the pack would write it
    my ($d, %o) = @_;
    my $e = HPS::State::Receive::scan_tree($d);
    $e->{$_}{sha} = HPS::State::Receive::sha_file("$d/$_") for grep { $e->{$_}{kind} eq 'f' } keys %$e;
    spit("$d/MANIFEST", HPS::State::Receive::manifest_text($e, $o{gen} // 8, 'ips-a', '2026-12-01T00:00:00Z'));
}

{   # control: a hand-built stream with a fresh manifest is accepted by the receiver (so the refusals below are the mutation)
    my $d = unpack_stream($p8->{stream}, 'ctl');
    rewrite_manifest($d);
    my $res = send_stream(retar($d, 'ctl'), 8);
    ok($res->{ok}, 'control: a hand-built stream with a valid manifest is accepted') or diag $res->{text};
    # put gen 7 back as current for the refusals that follow
    my $back = do { local $ENV{HPS_STATE_NO_SYSLOG} = 1; 1 };
    remove_tree("$recv/replica/gen-8", "$recv/replica/gen-8.meta");
    unlink "$recv/replica/current";
    symlink('gen-7', "$recv/replica/current");
    is(cur($recv), 'gen-7', 'control: back at gen-7');
}

{   my $d = unpack_stream($p8->{stream}, 'nomf'); unlink "$d/MANIFEST";
    refused_keeps('a missing MANIFEST', $recv, 'gen-7', send_stream(retar($d, 'nomf'), 8)); }
{   my $d = unpack_stream($p8->{stream}, 'badhash');
    my $t = slurp("$d/MANIFEST"); $t =~ s/(sha256 )[0-9a-f]{4}/${1}0000/; spit("$d/MANIFEST", $t);
    my $res = send_stream(retar($d, 'badhash'), 8);
    refused_keeps('a MANIFEST with a wrong hash line', $recv, 'gen-7', $res);
    like($res->{text}, qr/hash line/, '... says so'); }
{   my $d = unpack_stream($p8->{stream}, 'changed');
    spit("$d/hps-config/clusters/lab/workloads/w1.json", "{\"vms\":[1]}\n", 0664);   # same size, other content after the manifest was made
    my $res = send_stream(retar($d, 'changed'), 8);
    refused_keeps('a file changed after the manifest was made', $recv, 'gen-7', $res);
    like($res->{text}, qr{w1\.json}, '... names the file'); }
{   my $d = unpack_stream($p8->{stream}, 'extra');
    spit("$d/hps-config/extra.json", "x\n", 0664);
    my $res = send_stream(retar($d, 'extra'), 8);
    refused_keeps('an extra file', $recv, 'gen-7', $res);
    like($res->{text}, qr{extra\.json}, '... names it'); }
{   my $d = unpack_stream($p8->{stream}, 'mgen'); rewrite_manifest($d, gen => 9);
    my $res = send_stream(retar($d, 'mgen'), 8);
    refused_keeps('a generation in the manifest that is not the one named at begin', $recv, 'gen-7', $res);
    like($res->{text}, qr/generation 9/, '... says so'); }
{   my $d = unpack_stream($p8->{stream}, 'fgen'); spit("$d/hps-config/GENERATION", "5\n", 0664); rewrite_manifest($d, gen => 8);
    my $res = send_stream(retar($d, 'fgen'), 8);
    refused_keeps('a carried GENERATION that is not the manifest generation', $recv, 'gen-7', $res);
    like($res->{text}, qr/GENERATION/, '... says so'); }
{   my $res = send_stream($p8->{stream}, 8, gen_begin => 9);
    refused_keeps('a wrong generation at begin', $recv, 'gen-7', $res); }
{   my $res = send_stream($p8->{stream}, 8, gen_begin => 6);
    refused_keeps('a lower generation', $recv, 'gen-7', $res);
    like($res->{text}, qr/lower/, '... says so'); }
{   my $d = unpack_stream($p8->{stream}, 'dots'); spit("$d/hps-config/extra.json", "x\n", 0664);
    my $s = retar($d, 'dots', '-P', '--transform', 's,^hps-config/extra.json$,../evil.json,');
    my $res = send_stream($s, 8);
    refused_keeps('a path with ..', $recv, 'gen-7', $res);
    like($res->{text}, qr/unsafe path/, '... says so');
    ok(!-e "$recv/evil.json" && !-e "$TMP/evil.json", '... and nothing was written outside'); }
{   my $d = unpack_stream($p8->{stream}, 'abs'); spit("$d/hps-config/extra.json", "x\n", 0664);
    my $s = retar($d, 'abs', '-P', '--transform', "s,^hps-config/extra.json\$,$TMP/abs-evil.json,");
    my $res = send_stream($s, 8);
    refused_keeps('an absolute path', $recv, 'gen-7', $res);
    ok(!-e "$TMP/abs-evil.json", '... and nothing was written there'); }
{   my $d = unpack_stream($p8->{stream}, 'lnk'); symlink('../../../outside', "$d/hps-config/out-link") or die;
    rewrite_manifest($d);
    my $res = send_stream(retar($d, 'lnk'), 8);
    refused_keeps('a link whose target leaves the tree', $recv, 'gen-7', $res);
    like($res->{text}, qr/leaves the tree/, '... says so'); }
{   my $d = unpack_stream($p8->{stream}, 'thru'); symlink('../ctrl-exec', "$d/hps-config/up") or die;
    rewrite_manifest($d);
    my $res = send_stream(retar($d, 'thru'), 8);
    ok($res->{ok}, "a link whose target stays inside the tree is accepted") or diag $res->{text};
    remove_tree("$recv/replica/gen-8", "$recv/replica/gen-8.meta");
    unlink "$recv/replica/current"; symlink('gen-7', "$recv/replica/current"); }
{   my $d = unpack_stream($p8->{stream}, 'hard'); link("$d/hps-config/extra/boot.txt", "$d/hps-config/extra/boot2.txt") or die;
    my $res = send_stream(retar($d, 'hard'), 8);
    refused_keeps('a hard link in the stream', $recv, 'gen-7', $res); }

# the content hash
{   my $d = unpack_stream($p8->{stream}, 'split'); spit("$d/hps-config/extra/boot.txt", "tfTp\n", 0644);
    spit("$d/hps-config/GENERATION", "7\n", 0664); rewrite_manifest($d, gen => 7);
    my $res = send_stream(retar($d, 'split'), 7);
    refused_keeps('the same generation with other content (a split)', $recv, 'gen-7', $res);
    like($res->{text}, qr/same generation and differ/, '... says the two states differ at one generation'); }
{   my $res = send_stream($p8->{stream}, 8, content_begin => 'd' x 64);
    refused_keeps('a content hash at begin that is not the manifest\'s', $recv, 'gen-7', $res);
    like($res->{text}, qr/content hash/, '... says so'); }
{   my $d = unpack_stream($p8->{stream}, 'cline');
    my $t = slurp("$d/MANIFEST"); $t =~ s/^(content )[0-9a-f]{64}$/$1 . ('e' x 64)/me;
    $t =~ s/^sha256 .*\n\z//m; $t .= 'sha256 ' . sha256_hex($t) . "\n";
    spit("$d/MANIFEST", $t);
    my $res = send_stream(retar($d, 'cline'), 8);
    refused_keeps('a content line that is not the hash of the entries', $recv, 'gen-7', $res);
    like($res->{text}, qr/content hash/, '... says so'); }
{   my $m = HPS::State::Receive::parse_manifest(slurp("$TMP/ctl/MANIFEST"));
    like($m->{content}, qr/\A[0-9a-f]{64}\z/, 'the manifest carries a content hash');
    my $e = HPS::State::Receive::scan_tree("$TMP/ctl");
    $e->{$_}{sha} = HPS::State::Receive::sha_file("$TMP/ctl/$_") for grep { $e->{$_}{kind} eq 'f' } keys %$e;
    my $a = HPS::State::Receive::manifest_text($e, 8, 'one', '2026-12-01T00:00:00Z');
    my $b = HPS::State::Receive::manifest_text($e, 8, 'two', '2027-01-01T00:00:00Z');
    isnt($a, $b, 'two manifests of one state with another sender and time differ');
    is(HPS::State::Receive::parse_manifest($a)->{content}, HPS::State::Receive::parse_manifest($b)->{content}, '... and have one content hash'); }

# receiver action refusals
{
    my ($rc2, $o) = run('', $^X, $BIN, 'receive', '--root', $recv, 'begin', '8', '4', 'a' x 64, 'b' x 64);
    is($rc2, 0, 'begin accepted');
    ok(-d "$recv/incoming/8.partial", '... the partial exists');
    my %c = (ok => sub { run(encode_base64('abc', ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '0') });
    is(($c{ok}->())[0], 0, 'a chunk is accepted');
    is(($c{ok}->())[0], 0, 'the same chunk twice is accepted');
    ok(-d "$recv/incoming/8.partial", '... the partial is still there');
    my ($rc3, $o3) = run(encode_base64('abc', ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '4');
    isnt($rc3, 0, 'an index out of range is refused'); like($o3, qr/out of range/, '... says so');
    run('', $^X, $BIN, 'receive', '--root', $recv, 'begin', '8', '4', 'a' x 64, 'b' x 64);
    ($rc3, $o3) = run(encode_base64('abc', ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '9', '0');
    isnt($rc3, 0, 'a chunk for another generation is refused'); like($o3, qr/no begin/, '... says so');
    run('', $^X, $BIN, 'receive', '--root', $recv, 'begin', '8', '4', 'a' x 64, 'b' x 64);
    ($rc3, $o3) = run('not base64 !!', $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '0');
    isnt($rc3, 0, 'bad base64 is refused'); like($o3, qr/base64/, '... says so');
    run('', $^X, $BIN, 'receive', '--root', $recv, 'begin', '8', '4', 'a' x 64, 'b' x 64);
    ($rc3, $o3) = run(encode_base64('x' x (1024 * 1024 + 1), ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '0');
    isnt($rc3, 0, 'a chunk over 1 MiB decoded is refused'); like($o3, qr/1 MiB/, '... says so');
    run('', $^X, $BIN, 'receive', '--root', $recv, 'begin', '8', '4', 'a' x 64, 'b' x 64);
    run(encode_base64('abc', ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '0');
    ($rc3, $o3) = run(encode_base64('abd', ''), $^X, $BIN, 'receive', '--root', $recv, 'chunk', '8', '0');
    isnt($rc3, 0, 'the same index with other content is refused');
    is(cur($recv), 'gen-7', 'replica/current untouched by all of that');
    ok(whole($recv), '... and whole');
}

# an older .partial is removed by the next begin
make_path("$recv/incoming/3.partial", "$recv/incoming/4.tree");
spit("$recv/incoming/3.partial/chunk-0000000", 'x');
$r = do_push($src, $recv, chunk_size => 4096);
ok($r->{ok}, 'push of generation 8 accepted') or diag $r->{text};
ok(!-e "$recv/incoming/3.partial" && !-e "$recv/incoming/4.tree", 'the next begin removed the older partial and tree');
is(cur($recv), 'gen-8', 'replica/current is gen-8');
ok(whole($recv), '... whole');

# three pushes keep two generations
spit("$src/hps-config/clusters/lab/cluster.db/network_dhcp_ip.json", "\"10.0.0.3\"\n", 0664);
spit("$src/hps-config/GENERATION", "9\n", 0664);
$r = do_push($src, $recv, chunk_size => 4096);
ok($r->{ok}, 'push of generation 9 accepted');
ok(-d "$recv/replica/gen-8" && -d "$recv/replica/gen-9" && !-e "$recv/replica/gen-7", 'three pushes keep the two newest generations');
ok(!-e "$recv/replica/gen-7.meta", '... and the old one is gone with its meta file');
is(cur($recv), 'gen-9', 'current is gen-9');
{
    my ($c, $o) = state($recv, 'status');
    like($o, qr/replica before: generation 8/, 'status shows the generation before');
}

# damaged replica fails verify
{
    spit("$recv/replica/gen-9/hps-config/extra/boot.txt", "tfTp\n", 0644);
    my ($c, $o) = state($recv, 'verify', 'replica/current');
    isnt($c, 0, 'verify fails on a changed file'); like($o, qr/boot\.txt/, '... naming it');
    spit("$recv/replica/gen-9/hps-config/extra/boot.txt", "tftp\n", 0644);
    ok(whole($recv), 'and passes again when the file is as it was');
}

# a push to a holder is refused
{
    spit("$recv/live/.holder", "x\n");
    my $before = cur($recv);
    spit("$src/hps-config/GENERATION", "10\n", 0664);
    my $res = do_push($src, $recv, chunk_size => 4096);
    refused_keeps('a push to a host that holds the IPS', $recv, $before, $res);
    like($res->{text}, qr/holds the IPS/, '... says so');
    unlink "$recv/live/.holder";
}

# a push to a holder is refused on the file hps-ips-launch writes, and the text names it
{
    spit("$recv/live.holder", "host=h\nboot_id=b\ngeneration=9\nsince=2026-12-10T10:00:00Z\n");
    my $before = cur($recv);
    spit("$src/hps-config/GENERATION", "10\n", 0664);
    my $res = do_push($src, $recv, chunk_size => 4096);
    refused_keeps('a push to a host with live.holder', $recv, $before, $res);
    like($res->{text}, qr/live\.holder exists/, '... names live.holder');
    unlink "$recv/live.holder";
}

# an unsupported kind of file in the set
{
    my $fifo = "$src/hps-config/clusters/lab/a-fifo";
    POSIX::mkfifo($fifo, 0600) or die;
    my $res = do_push($src, $recv, chunk_size => 4096);
    refused_keeps('a fifo in the set', $recv, 'gen-9', $res);
    like($res->{text}, qr{a-fifo}, '... the pack fails naming the path');
    ok(!leftover($src), '... and leaves no staging directory');
    unlink $fifo;
    my ($c, $o) = state($src, 'manifest');
}

# a state that keeps changing during the pack
{
    my $calls = 0;
    my $res = HPS::State::push(root => $src, sender => 'ips-a', send => transport($recv),
        hooks => { after_copy => sub { $calls++; HPS::Generation::bump("$src/hps-config") } });
    ok(!$res->{ok}, 'a state that changes on every copy is refused');
    is($calls, 5, '... after five tries');
    like($res->{text}, qr/did not hold still/, '... saying the state did not hold still');
    ok(!leftover($src), '... with no staging directory left');
    $calls = 0;
    $res = HPS::State::push(root => $src, sender => 'ips-a', send => transport($recv),
        hooks => { after_copy => sub { $calls++; HPS::Generation::bump("$src/hps-config") if $calls < 3 } });
    ok($res->{ok}, 'a state that settles after two changes is sent') or diag $res->{text};
    is($calls, 3, '... on the third try');
    is(cur($recv), 'gen-' . HPS::Generation::current("$src/hps-config"), '... at the generation it settled on');
}

# --- promote ------------------------------------------------------------------------------------------
{
    my $r2 = "$TMP/promote";
    make_path($r2);
    my ($c, $o) = state($r2, 'promote');
    is($c, 0, 'promote with no replica exits 0'); like($o, qr/no replica held: nothing changed/, '... and says it changed nothing');
    ok(!-e "$r2/live", '... no live made');

    # a replica at gen 9, copied from $recv
    make_path("$r2/replica");
    system('cp', '-a', "$recv/replica/gen-9", "$r2/replica/gen-9") == 0 or die;
    system('cp', '-a', "$recv/replica/gen-9.meta", "$r2/replica/gen-9.meta") == 0 or die;
    symlink('gen-9', "$r2/replica/current") or die;
    ($c, $o) = state($r2, 'promote');
    is($c, 0, 'promote with no live exits 0'); like($o, qr/no live; copied replica\/gen-9 to live \(generation 9\)/, '... copies');
    is_deeply(snapshot("$r2/live"), snapshot("$r2/replica/gen-9"), 'live equals the replica file by file');
    is(slurp("$r2/live/hps-config/GENERATION"), "9\n", 'live holds generation 9');
    ok(!-e "$r2/archive", 'no archive was made');

    ($c, $o) = state($r2, 'promote');
    like($o, qr/keeping live: its generation 9 is not lower/, 'promote keeps live that is level');
    spit("$r2/live/hps-config/GENERATION", "12\n", 0664);
    ($c, $o) = state($r2, 'promote');
    like($o, qr/keeping live: its generation 12/, 'promote keeps live that is newer');
    ok(!-e "$r2/archive", '... no archive');

    spit("$r2/live/hps-config/GENERATION", "4\n", 0664);
    spit("$r2/live/marker", "old live\n");
    ($c, $o) = state($r2, 'promote');
    is($c, 0, 'promote over an older live exits 0');
    like($o, qr/archived live generation 4 as archive\/\d{8}T\d{6}Z-gen4; copied replica\/gen-9 to live/, '... archives and copies');
    my @arch = glob("$r2/archive/*-gen4");
    is(scalar @arch, 1, 'one archive');
    is(slurp("$arch[0]/marker"), "old live\n", '... it holds the old live');
    is(slurp("$r2/live/hps-config/GENERATION"), "9\n", 'live is the replica again');
    ok(!-e "$r2/live/marker", '... without the old file');

    # a damaged replica is not promoted
    spit("$r2/live/hps-config/GENERATION", "2\n", 0664);
    spit("$r2/replica/gen-9/hps-config/extra/boot.txt", "damaged\n", 0644);
    ($c, $o) = state($r2, 'promote');
    isnt($c, 0, 'a replica that does not verify is not promoted'); like($o, qr/does not verify/, '... says so');
    is(slurp("$r2/live/hps-config/GENERATION"), "2\n", '... live is as it was');
    ok(!-e "$r2/live.new.$$", '... and no half copy is left');
    is(scalar(grep { /live\.new/ } glob("$r2/*")), 0, '... in the root');

    # archive verb
    ($c, $o) = state($r2, 'archive');
    is($c, 0, 'archive exits 0'); like($o, qr{archived live as archive/\d{8}T\d{6}Z-gen2}, '... moves live');
    ok(!-e "$r2/live", '... live is gone');
    like($o, qr{archive/\d{8}T\d{6}Z-gen4}, '... and lists the archives');
    ($c, $o) = state($r2, 'archive');
    like($o, qr/no live to archive/, 'archive with no live says so');
    is(scalar(() = glob("$r2/archive/*")), 2, '... and without --keep nothing is removed');
    ($c, $o) = state($r2, 'archive', '--keep', '1');
    is(scalar(() = glob("$r2/archive/*")), 1, '--keep 1 leaves the newest archive');
    }

# --- the receiver alone: Receive.pm carried to a host with no hps-system tree -------------------------
{
    make_path("$TMP/carried/HPS/State");
    system('cp', "$Bin/../lib/perl/HPS/State/Receive.pm", "$TMP/carried/HPS/State/Receive.pm") == 0 or die;
    my ($c, $o) = run('', $^X, '-I' . "$TMP/carried", '-MHPS::State::Receive', '-e', 'exit HPS::State::Receive::main(@ARGV)', '--', 'status', '--root', $recv);
    is($c, 0, 'the receiver module runs alone, with no other HPS module');
    like($o, qr/replica current: generation/, '... and answers status');
    ($c, $o) = run('', $^X, '-I' . "$TMP/carried", '-MHPS::State::Receive', '-e', 'exit HPS::State::Receive::main(@ARGV)', '--', 'verify', '--root', $recv, 'replica/current');
    is($c, 0, '... and verifies a copy');
    my @uses = grep { /^\s*use\s+HPS::/ } split /\n/, slurp("$Bin/../lib/perl/HPS/State/Receive.pm");
    is(scalar @uses, 0, '... because it uses no HPS module');
}

done_testing;
