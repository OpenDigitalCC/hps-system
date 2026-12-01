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
use MIME::Base64 ();
use File::Copy ();
use File::Path ();
use File::Temp ();
use Sys::Hostname ();
use HPS::Generation;
use HPS::State::Receive;

# A chunk travels base64-encoded inside the raw input of one ctrl-exec run, and ctrl-exec refuses an
# input over 1,048,576 bytes (its max_input_bytes default). 512 KiB raw is about 700 KiB of base64;
# the largest raw chunk that still fits is 786,432, and 700,000 is the limit this module sets.
use constant CHUNK_SIZE => 512 * 1024;
use constant CHUNK_MAX_RAW => 700_000;
use constant TRIES => 5;

my %EXCLUDED_DIR = map { $_ => 1 } qw(jobs services .lock);
my @TEMP = (
    qr/\.[0-9]+\.tmp\z/,                  # registry, issue and generation writers: <file>.<pid>.tmp
    qr/\A\.tmp\.[0-9]+\.[0-9a-f]+\z/,     # keysafe: .tmp.<pid>.<hex>
    qr/\.tmp\.[0-9]+\z/,                  # workload network files: <file>.tmp.<pid>
    qr/\.tmp-[0-9]+\z/,                   # <file>.tmp-<pid>
    qr/\A\.tmp-.+\.[0-9]+\z/,             # jobs: .tmp-<file>.<pid>
);

sub is_temp ($name) { return scalar grep { $name =~ $_ } @TEMP }

# in_set($rel, $is_dir): is the entry (path relative to the state root) in the set?
sub in_set ($rel, $is_dir) {
    my @p = split m{/}, $rel;
    if ($p[0] eq 'hps-config') {
        return 1 if @p == 1;
        return 0 if grep { $EXCLUDED_DIR{$_} } @p[1 .. $#p - ($is_dir ? 0 : 1)];
        return 0 if $is_dir ? $EXCLUDED_DIR{ $p[-1] } : $p[-1] =~ /\.lock\z/ || is_temp($p[-1]);
        # What the sender records of its own pushes (push_all) is no part of what it sends: the copy of
        # a generation then has one content however many targets were sent to and in whatever order.
        return 0 if !$is_dir && $p[-1] eq 'state_generation.json' && @p == 6 && $p[1] eq 'clusters' && $p[3] eq 'hosts';
        return 1;
    }
    if ($p[0] eq 'ctrl-exec') {
        return 1 if @p == 1;
        return 0 unless $p[1] eq 'conf' || $p[1] eq 'state';
        return 0 if @p >= 3 && $p[1] eq 'state' && ($p[2] eq 'runs' || $p[2] eq 'locks');
        return 1;
    }
    return 0;
}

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
# exclude names a host key to leave out all the same.
sub targets ($reg, %o) {
    my %skip = map { $_ => 1 } @{ $o{exclude} // [] };
    my @t;
    for my $mac ($reg->host_list_all) {
        next if $skip{$mac};
        my $type = eval { $reg->host_get($mac, 'TYPE') };
        next unless defined $type && grep { $_ eq 'BSL' } split /\s*,\s*/, $type;
        next unless $reg->host_exists($mac, 'ctrl_exec_paired_at');
        my $name = eval { $reg->host_get($mac, 'HOSTNAME') };
        push @t, { mac => $mac, name => (defined $name && length $name ? $name : $mac) };
    }
    return sort { $a->{name} cmp $b->{name} || $a->{mac} cmp $b->{mac} } @t;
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

1;
