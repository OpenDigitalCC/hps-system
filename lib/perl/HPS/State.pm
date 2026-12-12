package HPS::State;
# The sending side of the copy of the IPS state (docs/STATE.md): the state set,
# its MANIFEST, the pack into one tar stream cut into chunks, and the push of
# those chunks through a transport the caller supplies. The receiving side and
# the MANIFEST format are in HPS::State::Receive.
#
# The set, from the IPS state root (in the container /srv):
#   hps-config/   without a directory named jobs, services or .lock at any depth,
#                 without lock files (names ending .lock) and the temporary files
#                 the writers leave while they write (see is_temp)
#   ctrl-exec/conf/  all of it
#   ctrl-exec/state/ all of it but runs/ and locks/ (run records and locks)
#   hps-config/GENERATION is in hps-config; MANIFEST is added by the pack.
# Regular files, directories and symbolic links are carried; any other kind of
# file in the set (socket, device, fifo) makes the pack fail with its path.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA ();
use Fcntl ();
use JSON::PP ();
use Time::HiRes ();
use MIME::Base64 ();
use File::Copy ();
use File::Path ();
use File::Temp ();
use Sys::Hostname ();
use HPS::Generation;
use HPS::Freeze ();
use HPS::Event ();
use HPS::Issues ();
use HPS::State::Receive;

# A chunk travels base64-encoded inside the raw input of one ctrl-exec run, and ctrl-exec refuses an
# input over 1,048,576 bytes (its max_input_bytes default). 512 KiB raw is about 700 KiB of base64;
# the largest raw chunk that still fits is 786,432, and 700,000 is the limit this module sets.
use constant CHUNK_SIZE => 512 * 1024;
use constant CHUNK_MAX_RAW => 700_000;
use constant TRIES => 5;

# The rules of the set are in HPS::State::Receive (core modules only), so that the bootstrap layer, which carries that module and
# not this one, compares a tree with the set by the same rules (HPS::Float::Archive).
sub is_temp ($name) { return HPS::State::Receive::is_temp($name) }

# in_set($rel, $is_dir): is the entry (path relative to the state root) in the set?
sub in_set ($rel, $is_dir) { return HPS::State::Receive::in_set($rel, $is_dir) }

# _copy_set($root, $stage): the set copied to $stage, owners, modes and times kept where the process may.
sub _copy_set ($root, $stage) {
    my @dirs;
    my $walk;
    $walk = sub ($rel) {
        my $src = "$root/$rel";
        my @st = lstat $src or die "cannot stat $src: $!\n";
        my ($islink, $isdir, $isfile) = (-l _, -d _, -f _);
        die "a path that holds a newline is refused: " . HPS::State::Receive::enc($rel) . "\n" if $rel =~ /\n/;
        if ($islink) {
            my $t = readlink $src;
            symlink($t, "$stage/$rel") or die "cannot link $stage/$rel: $!\n";
            die "link $rel has a target that leaves the tree\n" if HPS::State::Receive::link_escapes($rel, $t);
        }
        elsif ($isdir) {
            mkdir("$stage/$rel", 0700) or die "cannot create $stage/$rel: $!\n";
            push @dirs, [ $rel, @st[2, 4, 5, 8, 9] ];
            opendir(my $dh, $src) or die "cannot read $src: $!\n";
            my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            for my $n (@n) {
                my $c = "$rel/$n";
                my @cs = lstat "$root/$c" or next;    # gone since the listing
                next unless in_set($c, -d _ && !-l _);
                $walk->($c);
            }
            return;
        }
        elsif ($isfile) {
            File::Copy::copy($src, "$stage/$rel") or die "cannot copy $src: $!\n";
        }
        else {
            die "unsupported kind of file (not a regular file, directory or link) in the set: $rel\n";
        }
        return if $islink;
        chown($st[4], $st[5], "$stage/$rel");    # only as root, and then it works
        chmod($st[2] & 07777, "$stage/$rel");
        utime($st[8], $st[9], "$stage/$rel");
        return;
    };
    my $found = 0;
    for my $top (qw(hps-config ctrl-exec)) {
        next unless -d "$root/$top" && !-l "$root/$top";
        $found++;
        $walk->($top);
    }
    die "no hps-config directory under $root\n" unless -d "$stage/hps-config";
    for my $d (reverse @dirs) {
        my ($rel, $mode, $uid, $gid, $at, $mt) = @$d;
        chown($uid, $gid, "$stage/$rel");
        chmod($mode & 07777, "$stage/$rel");
        utime($at, $mt, "$stage/$rel");
    }
    return;
}

sub _remove ($path) {
    File::Path::remove_tree($path, { error => \my $err }) if -e $path || -l $path;
    return;
}

# make_pack(root => DIR, sender => NAME, chunk_size => BYTES, tmpdir => DIR, only_manifest => 0|1,
#      hooks => { after_copy => sub ($try) })
# Returns {generation, manifest, stream, size, sha256, chunks, chunk_size, workdir, cleanup => sub}.
# The staging copy is removed in every outcome; the workdir with the stream is removed by cleanup
# (and at once on a failure).
sub make_pack (%a) {
    my $root = $a{root} // '/srv';
    my $size = $a{chunk_size} // CHUNK_SIZE;
    die "chunk_size must be 1 to " . CHUNK_MAX_RAW . " bytes\n" unless $size =~ /\A[0-9]+\z/ && $size >= 1 && $size <= CHUNK_MAX_RAW;
    my $cfg = "$root/hps-config";
    die "no hps-config directory under $root\n" unless -d $cfg;
    my $work = File::Temp::tempdir('.hps-state-pack.XXXXXX', DIR => $a{tmpdir} // $root);
    my $stage = "$work/stage";
    my $out = eval { _pack($root, $cfg, $work, $stage, $size, \%a) };
    my $err = $@;
    _remove($stage);
    if (!$out) {
        _remove($work);
        die $err;
    }
    $out->{workdir} = $work;
    $out->{cleanup} = sub { _remove($work) };
    return $out;
}

sub _pack ($root, $cfg, $work, $stage, $size, $a) {
    my $gen;
    for my $try (1 .. TRIES) {
        my $g1 = HPS::Generation::current($cfg);
        _remove($stage);
        mkdir $stage, 0700 or die "cannot create $stage: $!\n";
        _copy_set($root, $stage);
        $a->{hooks}{after_copy}->($try) if $a->{hooks} && $a->{hooks}{after_copy};
        my $g2 = HPS::Generation::current($cfg);
        if ($g1 == $g2) { $gen = $g1; last }
        _remove($stage);
    }
    die "the state did not hold still: GENERATION changed during each of " . TRIES . " copies\n" unless defined $gen;
    unless (-e "$stage/hps-config/GENERATION") {    # the counter was never moved: the copy says 0
        open(my $z, '>', "$stage/hps-config/GENERATION") or die "cannot write the GENERATION of the copy: $!\n";
        print {$z} "0\n";
        close $z;
        chmod 0664, "$stage/hps-config/GENERATION";
    }
    my $carried = HPS::State::Receive::tree_generation($stage) // 0;
    die "the copy holds GENERATION $carried, not $gen\n" unless $carried == $gen;
    my $entries = HPS::State::Receive::scan_tree($stage);
    for my $p (keys %$entries) {
        my $e = $entries->{$p};
        $e->{sha} = HPS::State::Receive::sha_file("$stage/$p") if $e->{kind} eq 'f';
    }
    my $sender = $a->{sender} // Sys::Hostname::hostname();
    my $mtext = HPS::State::Receive::manifest_text($entries, $gen, $sender, HPS::State::Receive::utc_now());
    my %out = (generation => $gen, manifest => $mtext, content_sha256 => HPS::State::Receive::parse_manifest($mtext)->{content});
    return \%out if $a->{only_manifest};
    open(my $m, '>:raw', "$stage/MANIFEST") or die "cannot write the MANIFEST: $!\n";
    print {$m} $mtext or die "cannot write the MANIFEST: $!\n";
    close $m or die "cannot write the MANIFEST: $!\n";
    my $stream = "$work/stream.tar";
    my @members = ((grep { -e "$stage/$_" } qw(hps-config ctrl-exec)), 'MANIFEST');
    system('tar', '--create', '--numeric-owner', '-f', $stream, '-C', $stage, '--', @members) == 0
        or die "tar could not pack the staging copy\n";
    my $bytes = -s $stream;
    my $sha = HPS::State::Receive::sha_file($stream);
    my $chunks = int(($bytes + $size - 1) / $size) || 1;
    @out{qw(stream size sha256 chunks chunk_size)} = ($stream, $bytes, $sha, $chunks, $size);
    return \%out;
}

# targets($reg, exclude => [mac...]): the hosts the boot server sends its state to: a registry host
# whose TYPE (a comma list of role words) holds BSL, the bootstrap layer of a disk host, and that is
# paired (the host key ctrl_exec_paired_at, the test HPS::Placement::host_state and the autostart use).
# Sorted by host name (the registry HOSTNAME, the MAC when there is none), then MAC. Each is
# {mac, name}. The boot server has no host record of its own with the role, so it never lists itself;
# exclude names a host key to leave out all the same. The host named by the cluster key ips_active_host (the layer host the
# boot server runs on, ADR 0013) is left out too: a boot server never sends to its own host.
# A host whose key ips_state_target is off (hps-bootstrap ips-state-target HOST --off --apply) is left out as well: it runs a boot server
# of another cluster and refuses every copy. off_hosts lists those (same shape), so that the status can name them and the monitor can
# resolve what was opened for them.
sub targets ($reg, %o) { return _bsl_hosts($reg, %o, want_off => 0) }

# off_hosts($reg, %o): the paired hosts of type BSL that are not state targets because the host key ips_state_target is off.
sub off_hosts ($reg, %o) { return _bsl_hosts($reg, %o, want_off => 1) }

sub _bsl_hosts ($reg, %o) {
    my %skip = map { $_ => 1 } @{ $o{exclude} // [] };
    my $active = eval { $reg->cluster_get($reg->active_cluster, 'ips_active_host') };
    $active = undef unless defined $active && length $active;
    my @t;
    for my $mac ($reg->host_list_all) {
        next if $skip{$mac};
        my $type = eval { $reg->host_get($mac, 'TYPE') };
        next unless defined $type;
        $type =~ s/\s+//g;    # the same reading of TYPE as HPS::Placement::is_compute_host (on main)
        next unless $type =~ /\A[A-Z]+(?:,[A-Z]+)*\z/ && grep { $_ eq 'BSL' } split /,/, $type;
        next unless $reg->host_exists($mac, 'ctrl_exec_paired_at');
        my $name = eval { $reg->host_get($mac, 'HOSTNAME') };
        my $n = defined $name && length $name ? $name : $mac;
        next if defined $active && ($n eq $active || $mac eq $active);
        my $off = eval { $reg->host_get($mac, 'ips_state_target') };
        next if (defined $off && $off =~ s/\s+//gr eq 'off' ? 1 : 0) != ($o{want_off} ? 1 : 0);
        push @t, { mac => $mac, name => $n };
    }
    my @sorted = sort { $a->{name} cmp $b->{name} || $a->{mac} cmp $b->{mac} } @t;
    return @sorted;
}

# float_instances($reg, %o): the state targets that are float instances of this cluster: the host key ips_float is on (written by
# hps-bootstrap ips-float HOST --enable --apply, off by --disable --apply). The warm loop supplies only these, --move names only one of them,
# and refuse_holder counts only these as "another instance exists". The state push (targets) is not narrowed by it.
sub float_instances ($reg, %o) {
    return grep { my $v = eval { $reg->host_get($_->{mac}, 'ips_float') }; defined $v && $v =~ s/\s+//gr eq 'on' } targets($reg, %o);
}

# count_external($root): the files of ctrl-exec/conf and ctrl-exec/state are written by ctrl-exec itself (a pairing,
# an approval, a certificate renewal, the operators file), not by HPS, so no HPS writer can count them. This
# does it for them: it takes the path, mode and sha256 of every entry (not the times: a touch is no change) of that part of the set, and
# when they differ from the ones it took last time (kept in hps-config/.ctrl-exec-fingerprint, which is not in
# the set) it moves the counter once. The first call, with no fingerprint, moves it once. Called before every
# push and by every pass of hps-state-sync. Returns 1 when it moved the counter, 0 when not; with no ctrl-exec
# directory under the root it does nothing.
sub count_external ($root) {
    my $cfg = "$root/hps-config";
    return 0 unless -d "$root/ctrl-exec" && -d $cfg;
    my @lines;
    my $walk;
    $walk = sub ($rel) {
        my @st = lstat "$root/$rel" or return;
        my $dir = -d _ && !-l _;
        my $kind = $dir ? 'd' : -l _ ? 'l' : 'f';
        my $sha = $kind eq 'f' ? (eval { HPS::State::Receive::sha_file("$root/$rel") } // 'unreadable') : $kind eq 'l' ? (readlink("$root/$rel") // '') : '-';
        CORE::push @lines, join(' ', HPS::State::Receive::enc($rel), $kind, $st[2] & 07777, $sha);
        return unless $dir;
        opendir(my $dh, "$root/$rel") or return;
        my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $n (@n) {
            my $c = "$rel/$n";
            my @cs = lstat "$root/$c" or next;
            next unless in_set($c, -d _ && !-l _);
            $walk->($c);
        }
        return;
    };
    $walk->('ctrl-exec');
    my $sum = Digest::SHA::sha256_hex(join("\n", @lines) . "\n");
    my $file = "$cfg/.ctrl-exec-fingerprint";
    my $old;
    if (open(my $fh, '<', $file)) { local $/; $old = <$fh>; close $fh; $old =~ s/\s+\z// if defined $old }
    return 0 if defined $old && $old eq $sum;
    my $n = HPS::Generation::bump($cfg);
    return 0 unless defined $n;    # the counter could not be moved: leave the old fingerprint, try again next time
    if (open(my $fh, '>', $file)) { print {$fh} "$sum\n"; close $fh; chmod 0664, $file }
    return 1;
}

# manifest(root => DIR, sender => NAME): the MANIFEST a pack would make now.
sub manifest (%a) {
    my $p = make_pack(%a, only_manifest => 1);
    my $t = $p->{manifest};
    $p->{cleanup}->();
    return $t;
}

# push(root => DIR, send => sub ($action, \@args, $input) -> {ok, text}, sender => NAME, chunk_size => BYTES)
# begin <generation> <chunks> <stream sha256>; chunk <generation> <index> (base64 as input);
# commit <generation>. The first refusal stops the push and is returned with the receiver's text.
# Returns {ok, text, generation, chunks, held}; held is 1 when the receiver already held this copy.
sub push (%a) {
    my $send = $a{send};
    die "push needs a transport (send => sub)\n" unless ref $send eq 'CODE';
    my $p = eval { make_pack(%a) };
    return { ok => 0, text => "pack failed: " . ($@ =~ s/\s+\z//r) } unless $p;
    my $r = eval { _push($send, $p) };
    my $err = $@;
    $p->{cleanup}->();
    return { ok => 0, text => "push failed: " . ($err =~ s/\s+\z//r) } unless $r;
    return $r;
}

sub _push ($send, $p) {
    my $g = $p->{generation};
    my %res = (generation => $g, chunks => $p->{chunks});
    my $r = $send->('begin', [ $g, $p->{chunks}, $p->{sha256}, $p->{content_sha256} ], '');
    return { %res, ok => 0, text => $r->{text} } unless $r->{ok};
    return { %res, ok => 1, held => 1, text => $r->{text} } if ($r->{text} // '') =~ /\Aalready held/;
    open(my $fh, '<:raw', $p->{stream}) or die "cannot read $p->{stream}: $!\n";
    for my $i (0 .. $p->{chunks} - 1) {
        my $buf = '';
        my $got = read($fh, $buf, $p->{chunk_size});
        die "cannot read the stream: $!\n" unless defined $got;
        my $c = $send->('chunk', [ $g, $i ], MIME::Base64::encode_base64($buf, ''));
        return { %res, ok => 0, text => $c->{text} } unless $c->{ok};
    }
    close $fh;
    my $c = $send->('commit', [$g], '');
    return { %res, ok => $c->{ok} ? 1 : 0, text => $c->{text} };
}

#--- the push to the targets (docs/STATE.md, "The boot server sends its state") ----------------------

# The record the sender keeps of one target, host key state_generation (JSON object, in no copy):
#   generation, content_sha256, confirmed_at (epoch): the last copy the target confirmed
#   last_error, failed_at (epoch): the last failure, removed by the next confirmation
#   behind_since (epoch): when hps-state-sync first saw the target behind; kept while it is, removed by
#   the next confirmation
sub record_get ($reg, $mac) {
    my $r = eval { $reg->host_get_json($mac, 'state_generation') };
    return ref $r eq 'HASH' ? $r : {};
}

sub record_put ($reg, $mac, $rec) {
    $reg->host_set_uncounted($mac, 'state_generation', $rec);
    return;
}

sub _confirmed ($reg, $t, $gen, $content, $now) {
    record_put($reg, $t->{mac}, { generation => $gen + 0, content_sha256 => $content, confirmed_at => $now + 0 });
    return;
}

# The longest wait between two tries of a target that keeps refusing (seconds), and the first one is one interval.
use constant BACKOFF_MAX => 300;

# backoff_delay($interval, $refusals): the wait after the n-th consecutive refusal: one interval, doubled each
# time, at most 300 seconds.
sub backoff_delay ($interval, $n) {
    my $d = $interval;
    for (2 .. $n) { $d *= 2; last if $d >= BACKOFF_MAX }
    return $d > BACKOFF_MAX ? BACKOFF_MAX : $d;
}

# _failed($reg, $t, $text, $now, refusal => 1, interval => S): the failure of a target is recorded and what
# it last confirmed is kept. A refusal (the target answered and then refused a step) is also counted: refusals
# is the number of consecutive refusals for the same reason (a different reason starts again at 1) and
# next_try_at when a pass may try again (backoff_delay); a failure that is no refusal (no answer, a volume that
# is not mounted) leaves the count as it was. A confirmation (_confirmed) writes a new record and so resets it.
sub _failed ($reg, $t, $text, $now, %x) {
    my $old = record_get($reg, $t->{mac});
    my %rec = (generation => 0, last_error => $text, failed_at => $now + 0);
    for my $k (qw(generation content_sha256 confirmed_at behind_since refusals refusal_reason next_try_at)) {
        $rec{$k} = $old->{$k} if defined $old->{$k};
    }
    if ($x{refusal}) {
        my $same = defined $old->{refusal_reason} && $old->{refusal_reason} eq $text;
        my $n = $same ? ($old->{refusals} // 0) + 1 : 1;
        @rec{qw(refusals refusal_reason next_try_at)} = ($n, $text, $now + backoff_delay($x{interval} // 15, $n));
    }
    record_put($reg, $t->{mac}, \%rec);
    return;
}

sub _last_line ($text) {
    return unless defined $text;
    my @l = grep { /\S/ } split /\n/, $text;
    return @l ? $l[-1] =~ s/\s+\z//r : undef;
}

# unreadable($root): the first path of the state set that this process cannot read, relative to the
# root, or undef when it can read the whole set. A push that cannot read a file would send a copy that
# lacks it, or none.
sub unreadable ($root) {
    my $found;
    my $walk;
    $walk = sub ($rel) {
        return if defined $found;
        my $abs = "$root/$rel";
        my @st = lstat $abs or return;
        return if -l _;
        if (-d _) {
            my $dh;
            if (!opendir($dh, $abs)) { $found = $rel; return }
            my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
            closedir $dh;
            for my $n (@n) {
                my $c = "$rel/$n";
                my @cs = lstat "$root/$c" or next;
                next unless in_set($c, -d _ && !-l _);
                $walk->($c);
            }
        }
        elsif (-f _) {
            my $fh;
            if (!open($fh, '<:raw', $abs)) { $found = $rel; return }
            close $fh;
        }
        return;
    };
    for my $top (qw(hps-config ctrl-exec)) {
        next unless -d "$root/$top" && !-l "$root/$top";
        $walk->($top);
    }
    return $found;
}

# The one lock of a push run (hps-config/.state-push.lock, a lock file: not in the set). A second run
# waits for it up to lock_wait seconds (default 600), then says another push is running. Waiting is the
# choice because a push queued by a new key has to run after the one that was already running, which may
# have packed the state before the key existed.
sub _push_lock ($cfg, $wait, $sleep) {
    open(my $fh, '>>', "$cfg/.state-push.lock") or return (undef, "cannot open $cfg/.state-push.lock: $!");
    my $end = time + $wait;
    while (!flock($fh, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
        return (undef, "another push is running (waited $wait s)") if time >= $end;
        $sleep->(0.25);
    }
    return ($fh, undef);
}

# _remote_status($runner, $mac): {ok, mounted, generation, content_sha256, text}: ips-state-status --json.
sub _remote_status ($runner, $mac) {
    my $r = eval { $runner->call(mac => $mac, script => 'ips-state-status', args => ['--json'], input => undef) };
    return { ok => 0, text => 'the node call failed: ' . ($@ =~ s/\s+\z//r) } unless $r;
    if ($r->{rc} != 0) {
        return { ok => 0, text => 'ips-state-status exited ' . $r->{rc} . ': ' . (_last_line($r->{stderr}) // _last_line($r->{stdout}) // 'no output') };
    }
    my $j = eval { JSON::PP->new->decode($r->{stdout} // '') };
    return { ok => 0, text => 'ips-state-status gave no JSON answer' } unless ref $j eq 'HASH';
    my $cur = ref $j->{current} eq 'HASH' ? $j->{current} : undef;
    return { ok => 1, mounted => ($j->{mounted} ? 1 : 0), generation => ($cur ? $cur->{generation} : undef),
        content_sha256 => ($cur ? $cur->{content_sha256} : undef), holder => ($j->{holder} ? 1 : 0) };
}

# replica_setaside(registry => $reg, runner => $runner, root => DIR, name => HOST|MAC, apply => 0|1, by => WHO, logger => sub ($level, $line),
#                  now => sub): the verb hps-state replica-setaside (docs/STATE.md, "A replica that is ahead"). Returns {exit, lines => [..]}:
# exit 0 done, dry run, or nothing to set aside; 1 the host could not be asked or refused; 3 refused here with nothing changed (not a target,
# the host holds the boot server, the state is frozen and --apply was given).
sub replica_setaside (%a) {
    my ($reg, $runner) = @a{qw(registry runner)};
    my $cfg = "$a{root}/hps-config";
    my $now = $a{now} // sub { time };
    my $done = sub ($exit, @lines) { return { exit => $exit, lines => [@lines] } };
    my ($t) = grep { $_->{name} eq $a{name} || $_->{mac} eq $a{name} } targets($reg);
    return $done->(3, "$a{name} is not a state target (a paired host of type BSL that is not the host the boot server runs on): nothing changed") unless $t;
    my $gen = eval { HPS::Generation::current($cfg) };
    return $done->(1, ($@ =~ s/\s+\z//r)) unless defined $gen;
    my $st = _remote_status($runner, $t->{mac});
    return $done->(1, "$t->{name}: cannot ask it: $st->{text}") unless $st->{ok};
    return $done->(3, "$t->{name}: its state volume is not mounted: nothing changed") unless $st->{mounted};
    return $done->(3, "$t->{name} holds the boot server (it never receives a copy): nothing changed") if $st->{holder};
    my $held = $st->{generation};
    return $done->(0, "$t->{name} holds no replica: nothing to set aside") unless defined $held;
    return $done->(0, "$t->{name} holds generation $held, this boot server is at generation $gen: the replica is not ahead, nothing to set aside")
        unless $held > $gen;
    my $frozen = HPS::Freeze::refusal($cfg);
    my $what = "$t->{name} holds generation $held, this boot server is at generation $gen";
    unless ($a{apply}) {
        return $done->(0, "$what: dry run",
            "would move its replica (generation $held) to archive/<UTC time>-gen$held-setaside on $t->{name}, which keeps it whole; nothing is merged",
            "the next push then sends generation $gen as a first copy; run again with --apply",
            (defined $frozen ? "the state is frozen now: --apply is refused until hps-state thaw" : ()));
    }
    return $done->(3, "$frozen: nothing changed") if defined $frozen;
    my $r = eval { $runner->call(mac => $t->{mac}, script => 'ips-state-receive', args => [ 'setaside', $held, $gen ], input => '.') };
    return $done->(1, "$t->{name}: the node call failed: " . ($@ =~ s/\s+\z//r)) unless $r;
    my $text = _last_line($r->{stdout}) // _last_line($r->{stderr}) // "exit $r->{rc}";
    return $done->(1, "$t->{name}: not set aside: $text") unless $r->{rc} == 0;
    my ($archive) = $text =~ m{\bas archive/(\S+?)(?:;|\z)};
    $archive //= 'unknown';
    my $by = length($a{by} // '') ? $a{by} : (HPS::Event::acting_user('unknown') // 'unknown');
    $by =~ s/[^A-Za-z0-9._\@-]/_/g;
    # what the sender recorded of this target no longer describes it: the refusals and the back-off end here
    my $rec = record_get($reg, $t->{mac});
    delete @$rec{qw(refusals refusal_reason next_try_at last_error failed_at)};
    $rec->{generation} = 0;
    delete @$rec{qw(content_sha256 confirmed_at)};
    record_put($reg, $t->{mac}, $rec);
    my $logger = $a{logger} // \&HPS::Issues::_default_logger;
    my @out = ("$what: $text");
    my $ok = eval {
        HPS::Event::log_event($logger, pri => 'warning', kind => 'issue', subject => $t->{name}, state => 'done',
            text => "hps-state replica-setaside: host=$t->{name} generation_held=$held generation_own=$gen archive=$archive by=$by");
        my $issues = HPS::Issues->new(registry => $reg, logger => $logger, now => $now);
        $issues->open_issue(kind => 'state-setaside', fields => { host => $t->{name}, archive => $archive, generation_held => $held, generation_own => $gen, by => $by },
            key_fields => [ 'host', 'archive' ], severity => 'warning', by => "operator $by",
            summary => "$t->{name}: the replica of generation $held was set aside for generation $gen, asked by $by",
            detail => "replica set aside on $t->{name}: generation $held is kept in archive/$archive, the boot server is at generation $gen; what the other boot server changed is not merged");
        1;
    };
    CORE::push @out, 'the issue state-setaside could not be opened: ' . ($@ =~ s/\s+\z//r) unless $ok;
    CORE::push @out, "the next push sends the state of this boot server (generation $gen or later, the issue counts) to $t->{name} (hps-state-sync queues it within one interval; or run hps-state push --target $t->{name})";
    return $done->(0, @out);
}

# _sender($runner, $mac): the transport of one target for _push: ips-state-receive through the runner.
sub _sender ($runner, $mac) {
    return sub ($action, $args, $input) {
        my $r = eval {
            $runner->call(mac => $mac, script => 'ips-state-receive', args => [ $action, @$args ],
                # The receiver is declared input=raw, and ctrl-exec refuses a run of such a script that
                # carries no input field ("exactly one input field is required, got 0"). begin and commit
                # have nothing to send, so they carry one filler byte; the receiver reads its input for
                # chunk only.
                input => (defined $input && length $input ? $input : '.'));
        };
        return { ok => 0, text => 'the node call failed: ' . ($@ =~ s/\s+\z//r) } unless $r;
        my $text = _last_line($r->{stdout}) // _last_line($r->{stderr}) // "exit $r->{rc}";
        return { ok => ($r->{rc} == 0 ? 1 : 0), text => $text };
    };
}

# push_all(registry => $reg, runner => $runner, root => DIR, names => [host name or MAC ...], sender => NAME,
#          chunk_size => BYTES, tmpdir => DIR, lock_wait => S, now => sub, sleep => sub)
# Sends the state to every target (HPS::State::targets), or to those named. The runner is the object of
# HPS::Storage::Runner::HpsRun: ->call(mac, script, args, input) -> {rc, stdout, stderr}. For each target
# its ips-state-status is asked; one that holds this generation with the content last confirmed for it is
# left alone; for the others one pack is made (once for the whole run) and sent (begin, each chunk, commit).
# A target that fails does not stop the others. The outcome of each is written to its host record
# (state_generation). Returns {ok, generation, text, results => [{name, mac, state, generation, text}]}
# where state is held (it held the copy already, or a pack of this run says so), sent or failed. ok is 1 when
# every target holds the generation (and when there is no target), 0 otherwise, also when the run could not
# start (no process can read the whole set, another push does not end).
sub push_all (%a) {
    my ($reg, $runner) = @a{qw(registry runner)};
    my $root  = $a{root} // '/srv';
    my $cfg   = "$root/hps-config";
    my $now   = $a{now} // sub { time };
    my $sleep = $a{sleep} // sub ($s) { Time::HiRes::sleep($s) };
    my $interval = $a{interval} // 15;
    my $force = $a{force} || ($a{names} && @{ $a{names} }) ? 1 : 0;
    my @t = targets($reg);
    if ($a{names} && @{ $a{names} }) {
        my @want;
        for my $n (@{ $a{names} }) {
            my ($t) = grep { $_->{name} eq $n || $_->{mac} eq $n } @t;
            return { ok => 0, generation => undef, results => [], text => "no target named $n (a paired host of type BSL)" } unless $t;
            CORE::push @want, $t unless grep { $_->{mac} eq $t->{mac} } @want;
        }
        @t = @want;
    }
    return { ok => 1, generation => undef, results => [], text => 'no target: no paired host of type BSL' } unless @t;
    my ($lock, $why) = _push_lock($cfg, $a{lock_wait} // 600, $sleep);
    return { ok => 0, generation => undef, results => [], text => $why } unless $lock;
    my $bad = unreadable($root);
    return { ok => 0, generation => undef, results => [],
        text => "cannot read $bad: hps-state push runs as the user that can read the whole state set (root); nothing was sent" }
        if defined $bad;
    count_external($root);
    my $gen = eval { HPS::Generation::current($cfg) };
    return { ok => 0, generation => undef, results => [], text => ($@ =~ s/\s+\z//r) } unless defined $gen;
    my ($pack, $pack_err);
    my $need_pack = sub {
        return $pack if $pack;
        return if defined $pack_err;
        $pack = eval { make_pack(root => $root, sender => $a{sender}, chunk_size => $a{chunk_size}, tmpdir => $a{tmpdir}) };
        $pack_err = $pack ? '' : 'pack failed: ' . ($@ =~ s/\s+\z//r);
        return $pack;
    };
    my @res;
    for my $t (@t) {
        my %r = (name => $t->{name}, mac => $t->{mac}, state => 'failed', generation => undef);
        my $fail = sub ($text, %x) {
            $r{text} = $text;
            _failed($reg, $t, $text, $now->(), interval => $interval, %x);
            CORE::push @res, { %r };
            return;
        };
        # A target that keeps refusing is left alone until next_try_at (an operator who names it, and a key that
        # is waiting, ask for it and are not held back).
        if (!$force) {
            my $b = record_get($reg, $t->{mac});
            if (defined $b->{next_try_at} && $b->{next_try_at} > $now->()) {
                CORE::push @res, { %r, state => 'skipped', text => "backing off after $b->{refusals} refusal" . ($b->{refusals} == 1 ? '' : 's')
                    . ": next try in " . ($b->{next_try_at} - $now->()) . " s; it said: $b->{last_error}" };
                next;
            }
        }
        my $st = _remote_status($runner, $t->{mac});
        if (!$st->{ok}) { $fail->($st->{text}); next }
        if (!$st->{mounted}) { $fail->('its state volume is not mounted'); next }
        my $rec = record_get($reg, $t->{mac});
        if (defined $st->{generation} && $st->{generation} == $gen && defined $st->{content_sha256}
            && defined $rec->{content_sha256} && ($rec->{generation} // -1) == $gen && $rec->{content_sha256} eq $st->{content_sha256}) {
            _confirmed($reg, $t, $gen, $st->{content_sha256}, $now->());
            CORE::push @res, { %r, state => 'held', generation => $gen, text => "already holds generation $gen" };
            next;
        }
        my $p = $need_pack->();
        if (!$p) { $fail->($pack_err); next }
        my $out = eval { _push(_sender($runner, $t->{mac}), $p) };
        if (!$out) { $fail->('push failed: ' . ($@ =~ s/\s+\z//r)); next }
        if (!$out->{ok}) { $fail->($out->{text} // 'refused', refusal => 1); next }
        _confirmed($reg, $t, $p->{generation}, $p->{content_sha256}, $now->());
        CORE::push @res, { %r, state => ($out->{held} ? 'held' : 'sent'), generation => $p->{generation}, text => $out->{text} };
    }
    $pack->{cleanup}->() if $pack;
    my $ok = !grep { $_->{state} eq 'failed' || $_->{state} eq 'skipped' } @res;
    return { ok => $ok ? 1 : 0, generation => ($pack ? $pack->{generation} : $gen), results => \@res,
        text => $ok ? 'every target holds the generation' : 'a target does not hold the generation' };
}

# report(registry => $reg, root => DIR, now => sub): the state of the copy as the boot server knows it:
# {generation, targets => [{name, mac, generation, confirmed_at, age, behind, last_error, failed_at, error_age}]}.
# generation is the counter now; each target's is the one it last confirmed (0 when none); age and
# error_age are seconds, undef when there is no time.
sub report (%a) {
    my $reg = $a{registry};
    my $now = ($a{now} // sub { time })->();
    my $gen = HPS::Generation::current("$a{root}/hps-config");
    my @t;
    for my $t (targets($reg)) {
        my $rec = record_get($reg, $t->{mac});
        my $held = $rec->{generation} // 0;
        CORE::push @t, { name => $t->{name}, mac => $t->{mac}, generation => $held + 0,
            content_sha256 => $rec->{content_sha256}, confirmed_at => $rec->{confirmed_at},
            age => (defined $rec->{confirmed_at} ? $now - $rec->{confirmed_at} : undef),
            behind => ($held < $gen ? $gen - $held : 0),
            last_error => $rec->{last_error}, failed_at => $rec->{failed_at},
            error_age => (defined $rec->{failed_at} ? $now - $rec->{failed_at} : undef),
            refusals => $rec->{refusals}, next_try_at => $rec->{next_try_at},
            next_try_in => (defined $rec->{next_try_at} ? $rec->{next_try_at} - $now : undef) };
    }
    my $r = { generation => $gen, targets => \@t, not_targets => [ map { { name => $_->{name}, mac => $_->{mac} } } off_hosts($reg) ] };
    # While the state is frozen (HPS::Freeze): since when, by whom and why, and whether each target holds the
    # frozen generation (level). Left out when it is not frozen.
    if (my $f = HPS::Freeze::info("$a{root}/hps-config")) {
        $r->{frozen} = { since => $f->{since}, since_iso => HPS::Freeze::iso($f->{since}), by => $f->{by},
            (defined $f->{reason} && length $f->{reason} ? (reason => $f->{reason}) : ()) };
        $_->{level} = $_->{behind} ? 0 : 1 for @t;
        $r->{level} = (@t && !grep { !$_->{level} } @t) ? 1 : 0;
    }
    return $r;
}

sub _age ($s) {
    return 'never' unless defined $s;
    $s = 0 if $s < 0;
    return "$s s" if $s < 120;
    return int($s / 60) . ' min' if $s < 7200;
    return int($s / 3600) . ' h' if $s < 172800;
    return int($s / 86400) . ' days';
}

sub report_text ($r) {
    my @l = ("generation: $r->{generation}");
    if (my $f = $r->{frozen}) {
        CORE::push @l, "frozen: since $f->{since_iso} by $f->{by}" . (defined $f->{reason} ? " (reason $f->{reason})" : '')
            . ($r->{level} ? '; every target holds the frozen generation' : '; not every target holds the frozen generation');
    }
    CORE::push @l, 'targets: none (no paired host of type BSL)' unless @{ $r->{targets} };
    for my $t (@{ $r->{targets} }) {
        # No record at all (never confirmed, never failed): the record of a target is not part of the copy, so a boot server that has just taken over
        # or been seeded has made no push yet and knows nothing of what the target holds
        my $fresh = !defined $t->{confirmed_at} && !defined $t->{failed_at} && !$t->{generation};
        my $line = $fresh
            ? "$t->{name} ($t->{mac}): not yet confirmed by this boot server (no push has been made from it; it is at generation $r->{generation})"
              . (!$r->{frozen} ? '' : $t->{level} ? ', level with the frozen generation' : ', not level with the frozen generation')
            : "$t->{name} ($t->{mac}): holds generation $t->{generation}"
              . ($t->{behind} ? ", $t->{behind} behind" : ', in step')
              . (!$r->{frozen} ? '' : $t->{level} ? ', level with the frozen generation' : ', not level with the frozen generation')
              . '; last confirmed ' . (defined $t->{age} ? _age($t->{age}) . ' ago' : 'never');
        CORE::push @l, $line;
        CORE::push @l, "  last error (" . _age($t->{error_age}) . " ago): $t->{last_error}" if defined $t->{last_error};
        if (defined $t->{next_try_in}) {
            CORE::push @l, "  refused $t->{refusals} time" . ($t->{refusals} == 1 ? '' : 's') . " in a row; "
                . ($t->{next_try_in} > 0 ? "next try in $t->{next_try_in} s" : 'next try is due');
        }
    }
    CORE::push @l, "$_->{name} ($_->{mac}): not a state target (ips_state_target off)" for @{ $r->{not_targets} // [] };
    return join("\n", @l) . "\n";
}

1;
