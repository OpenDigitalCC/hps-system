package HPS::State::Receive;
# The receiving side of the copy of the IPS state (docs/STATE.md), and the
# manifest format both sides share. This file uses core Perl modules only and
# no other HPS module, with tar and coreutils as the only tools, so that it can
# be carried alone to a host that has nothing but the perl package. main() is
# the whole command line of the verbs receive, promote, archive, verify and
# status (bin/hps-state calls it; on a bare host:
#   perl -I<dir> -MHPS::State::Receive -e 'exit HPS::State::Receive::main(@ARGV)' -- status --root /srv/state ).
#
# THE MANIFEST
# ------------
# MANIFEST is the last member of the tar stream and of the unpacked tree. It is
# text, written as bytes, one line per entry then five trailer lines, every line
# ending in a newline:
#
#   HPS-STATE-MANIFEST 1
#   <kind> <size> <mode> <uid> <gid> <hash-or-target> <path>      (one per entry)
#   generation <N>
#   content <64 hex digits>
#   sender <name>
#   created <YYYY-MM-DDTHH:MM:SSZ>
#   sha256 <64 hex digits>
#
# Entry fields are separated by one space and none of them holds a space,
# because path, link target and sender name are percent-encoded: every byte
# other than A-Z a-z 0-9 and . _ / @ + = , : - is written as %XX (upper-case
# hex). A path or target is therefore never ambiguous, whatever it holds; a path
# that holds a newline is refused by the pack.
#   kind    f (regular file), d (directory) or l (symbolic link)
#   size    bytes of a file; - for d and l
#   mode    four octal digits: setuid, setgid and sticky bit, then owner, group,
#           other (a link's mode is recorded as found and never checked)
#   uid gid numeric owner and group
#   hash-or-target   for f the sha256 (64 hex digits); for l the link target,
#           encoded; - for d
#   path    relative to the state root, no leading /, no empty, . or .. part
# Entries are sorted by decoded path, bytewise, with no repeats; every path's
# parent is a listed directory. MANIFEST itself is not listed. The last line
# holds the sha256 of every byte above it (the line itself excluded).
#
# The receiver unpacks into incoming/, checks every entry on disk against the
# manifest (kind, size, mode, uid, gid, sha256 or target), checks that nothing
# is on disk that the manifest does not list, that the hash line is right, and
# that the generation in it equals the one named at begin and the content of the
# carried hps-config/GENERATION. Access control lists are neither carried nor
# checked (docs/STATE.md, "Known limits").
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA ();
use MIME::Base64 ();
use File::Path ();
use Fcntl qw(:flock);
use POSIX qw(strftime);
use Cwd ();
use JSON::PP ();
use Getopt::Long qw(GetOptionsFromArray);

use constant CHUNK_MAX => 1024 * 1024;
use constant KEEP_GENERATIONS => 2;
use constant HEADER => 'HPS-STATE-MANIFEST 1';

#--- the set -------------------------------------------------------------------------
# Which entries of a state root are in the set the copy carries (the rules; HPS::State::in_set calls this). It lives here so that a host
# with this module alone can tell the set from the rest of a tree.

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
        # Files whose writer does not move the counter and cannot be made to (docs/STATE.md, "What moves it"):
        # the boot loaders copied from the image and the pins at every start (tftp/); the known_hosts file that
        # ssh writes for a BMC console (bmc/known_hosts-<mac>); the fingerprint count_external keeps.
        return 0 if $p[1] eq 'tftp';
        return 0 if !$is_dir && @p >= 3 && $p[-2] eq 'bmc' && $p[-1] =~ /\Aknown_hosts-/;
        return 0 if @p == 2 && $p[1] eq '.ctrl-exec-fingerprint';
        return 0 if grep { $EXCLUDED_DIR{$_} } @p[1 .. $#p - ($is_dir ? 0 : 1)];
        return 0 if $is_dir ? $EXCLUDED_DIR{ $p[-1] } : $p[-1] =~ /\.lock\z/ || is_temp($p[-1]);
        # What the sender records of its own pushes (push_all) is no part of what it sends: the copy of
        # a generation then has one content however many targets were sent to and in whatever order.
        return 0 if !$is_dir && $p[-1] eq 'state_generation.json' && @p == 6 && $p[1] eq 'clusters' && $p[3] eq 'hosts';
        # The marker of a key whose copy to the other disk hosts is not confirmed (HPS::State::KeyWait): the
        # sender's own business, and it ends when the copy is confirmed.
        return 0 if !$is_dir && $p[-1] =~ /\.pending\z/ && grep { $_ eq 'keysafe' } @p[ 1 .. $#p - 1 ];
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

#--- the manifest -----------------------------------------------------------------

sub enc ($s) {
    $s =~ s/([^A-Za-z0-9._\/@+=,:-])/sprintf('%%%02X', ord $1)/ge;
    return $s;
}

sub dec ($s) {
    return unless $s =~ /\A(?:[A-Za-z0-9._\/@+=,:-]|%[0-9A-F]{2})*\z/;
    $s =~ s/%([0-9A-F]{2})/chr hex $1/ge;
    return $s;
}

sub sha_file ($path) {
    open(my $fh, '<:raw', $path) or die "cannot read $path: $!\n";
    my $d = Digest::SHA->new(256);
    $d->addfile($fh);
    close $fh;
    return $d->hexdigest;
}

sub parse_generation ($text) {
    return $text =~ /\A([0-9]+)\n?\z/ ? $1 + 0 : undef;
}

# The counter in a tree's hps-config/GENERATION: undef when there is no file;
# dies, naming the file, when it is not a plain non-negative integer.
sub tree_generation ($tree) {
    my $f = "$tree/hps-config/GENERATION";
    return unless -e $f || -l $f;
    open(my $fh, '<:raw', $f) or die "cannot read $f: $!\n";
    local $/;
    my $t = <$fh>;
    close $fh;
    my $n = defined $t ? parse_generation($t) : undef;
    die "$f is not a plain non-negative integer\n" unless defined $n;
    return $n;
}

# A link's target, read lexically: does it leave the tree the link is in?
sub link_escapes ($path, $target) {
    return 1 if $target =~ m{\A/} || $target eq '';
    my @dir = split m{/}, $path;
    pop @dir;
    my $depth = @dir;
    for my $c (split m{/}, $target) {
        next if $c eq '' || $c eq '.';
        if ($c eq '..') { return 1 if --$depth < 0 }
        else { $depth++ }
    }
    return 0;
}

sub safe_path ($path) {
    return 0 if !length $path || $path =~ m{\A/} || $path =~ /\n/;
    for my $c (split m{/}, $path, -1) { return 0 if $c eq '' || $c eq '.' || $c eq '..' }
    return 1;
}

# scan_tree($dir): { path => {kind, size, mode, uid, gid, target} } for every entry under $dir
# (never following a link), without a top-level MANIFEST. Dies, naming the path, on a kind
# that is neither a regular file, a directory nor a link, and on a name that holds a newline.
sub scan_tree ($dir) {
    my %e;
    my @todo = ('');
    while (@todo) {
        my $rel = shift @todo;
        my $full = length $rel ? "$dir/$rel" : $dir;
        opendir(my $dh, $full) or die "cannot read $full: $!\n";
        my @names = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $n (@names) {
            my $p = length $rel ? "$rel/$n" : $n;
            next if $p eq 'MANIFEST';
            die "a path that holds a newline is refused: " . enc($p) . "\n" if $p =~ /\n/;
            my @st = lstat("$dir/$p") or die "cannot stat $dir/$p: $!\n";
            my %r = (mode => $st[2] & 07777, uid => $st[4], gid => $st[5]);
            if (-l _) { %r = (%r, kind => 'l', target => readlink("$dir/$p")) }
            elsif (-d _) { %r = (%r, kind => 'd'); push @todo, $p }
            elsif (-f _) { %r = (%r, kind => 'f', size => $st[7]) }
            else { die "unsupported kind of file (not a regular file, directory or link): $p\n" }
            $e{$p} = \%r;
        }
    }
    return \%e;
}

sub utc_now ($t = time) { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $t) }

# The content hash: sha256 of the entry lines and the generation line, nothing else (not the sender,
# not the creation time), so two packs of one state have one content hash.
sub content_hash ($body, $generation) { return Digest::SHA::sha256_hex($body . "generation $generation\n") }

# manifest_text($entries, $generation, $sender, $created): $entries as scan_tree gives them, each
# file with its sha256 in {sha}.
sub manifest_text ($entries, $generation, $sender, $created) {
    my $body = '';
    for my $p (sort keys %$entries) {
        my $r = $entries->{$p};
        my @f = ($r->{kind}, $r->{kind} eq 'f' ? $r->{size} : '-', sprintf('%04o', $r->{mode}), $r->{uid}, $r->{gid},
            $r->{kind} eq 'f' ? $r->{sha} : $r->{kind} eq 'l' ? enc($r->{target}) : '-', enc($p));
        $body .= join(' ', @f) . "\n";
    }
    my $t = HEADER . "\n" . $body;
    $t .= "generation $generation\ncontent " . content_hash($body, $generation) . "\nsender " . enc($sender) . "\ncreated $created\n";
    $t .= 'sha256 ' . Digest::SHA::sha256_hex($t) . "\n";
    return $t;
}

# parse_manifest($text): the manifest as a hash {entries, order, generation, sender, created}, or
# dies with the reason (a refusal's text).
sub parse_manifest ($text) {
    die "MANIFEST is empty\n" unless defined $text && length $text;
    die "MANIFEST does not end in a newline\n" unless $text =~ /\n\z/;
    my @lines = split /\n/, $text, -1;
    pop @lines;
    die "MANIFEST is too short\n" if @lines < 7;
    my $last = $lines[-1];
    die "MANIFEST has no hash line\n" unless $last =~ /\Asha256 ([0-9a-f]{64})\z/;
    my $want = $1;
    my $above = substr($text, 0, length($text) - length($last) - 1);
    die "MANIFEST hash line is wrong\n" unless Digest::SHA::sha256_hex($above) eq $want;
    die "MANIFEST header is not " . HEADER . "\n" unless $lines[0] eq HEADER;
    my %m = (entries => {}, order => []);
    my ($g, $h, $s, $c) = @lines[-5 .. -2];
    die "MANIFEST has no generation line\n" unless $g =~ /\Ageneration ([0-9]+)\z/;
    $m{generation} = $1 + 0;
    die "MANIFEST has no content hash line\n" unless $h =~ /\Acontent ([0-9a-f]{64})\z/;
    $m{content} = $1;
    my $body = join('', map { "$_\n" } @lines[1 .. $#lines - 5]);
    die "MANIFEST content hash is not that of its entries and generation\n"
        unless content_hash($body, $m{generation}) eq $m{content};
    die "MANIFEST has no sender line\n" unless $s =~ /\Asender (\S+)\z/ && defined dec($1);
    $m{sender} = dec($1);
    die "MANIFEST has no created line\n" unless $c =~ /\Acreated ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z)\z/;
    $m{created} = $1;
    my $prev;
    for my $i (1 .. $#lines - 5) {
        my $l = $lines[$i];
        my @f = split / /, $l, -1;
        die "MANIFEST line " . ($i + 1) . " is not an entry\n" unless @f == 7;
        my ($k, $size, $mode, $uid, $gid, $h, $ep) = @f;
        my $path = dec($ep);
        die "MANIFEST line " . ($i + 1) . " has a bad path\n" unless defined $path && safe_path($path);
        die "MANIFEST line " . ($i + 1) . " has a bad kind\n" unless $k =~ /\A[fdl]\z/;
        die "MANIFEST: bad mode for $path\n" unless $mode =~ /\A[0-7]{4}\z/;
        die "MANIFEST: bad owner for $path\n" unless $uid =~ /\A[0-9]+\z/ && $gid =~ /\A[0-9]+\z/;
        my %r = (kind => $k, mode => oct($mode), uid => $uid + 0, gid => $gid + 0);
        if ($k eq 'f') {
            die "MANIFEST: bad size for $path\n" unless $size =~ /\A[0-9]+\z/;
            die "MANIFEST: bad sha256 for $path\n" unless $h =~ /\A[0-9a-f]{64}\z/;
            @r{qw(size sha)} = ($size + 0, $h);
        }
        elsif ($k eq 'd') {
            die "MANIFEST: a directory has a size or hash: $path\n" unless $size eq '-' && $h eq '-';
        }
        else {
            die "MANIFEST: a link has a size: $path\n" unless $size eq '-';
            my $t = dec($h);
            die "MANIFEST: bad link target for $path\n" unless defined $t && length $t;
            $r{target} = $t;
        }
        die "MANIFEST is not sorted without repeats at $path\n" if defined $prev && ($prev cmp $path) >= 0;
        $prev = $path;
        $m{entries}{$path} = \%r;
        push @{ $m{order} }, $path;
    }
    for my $p (@{ $m{order} }) {
        next unless $p =~ m{\A(.*)/[^/]+\z};
        my $par = $m{entries}{$1};
        die "MANIFEST: the directory of $p is not listed\n" unless $par && $par->{kind} eq 'd';
    }
    return \%m;
}

# check_tree($dir, expected_generation => N): check the tree on disk against its MANIFEST.
# Returns {generation, entries}; dies with one line naming the cause.
sub check_tree ($dir, %o) {
    my $mf = "$dir/MANIFEST";
    die "no MANIFEST in the copy\n" unless -f $mf && !-l $mf;
    open(my $fh, '<:raw', $mf) or die "cannot read MANIFEST: $!\n";
    local $/;
    my $text = <$fh>;
    close $fh;
    my $m = parse_manifest($text);
    die "MANIFEST generation $m->{generation} is not the generation $o{expected_generation} named at begin\n"
        if defined $o{expected_generation} && $m->{generation} != $o{expected_generation};
    die "MANIFEST content hash is not the one named at begin\n"
        if defined $o{expected_content} && $m->{content} ne $o{expected_content};
    my $disk = scan_tree($dir);
    for my $p (@{ $m->{order} }) {
        my $w = $m->{entries}{$p};
        die "link $p has a target that leaves the tree\n" if $w->{kind} eq 'l' && link_escapes($p, $w->{target});
        my $d = $disk->{$p} or die "missing from the copy: $p\n";
        die "$p is a $d->{kind}, MANIFEST says $w->{kind}\n" unless $d->{kind} eq $w->{kind};
        die "$p has owner $d->{uid}:$d->{gid}, MANIFEST says $w->{uid}:$w->{gid}\n"
            unless $d->{uid} == $w->{uid} && $d->{gid} == $w->{gid};
        if ($w->{kind} ne 'l') {
            die sprintf("%s has mode %04o, MANIFEST says %04o\n", $p, $d->{mode}, $w->{mode}) unless $d->{mode} == $w->{mode};
        }
        if ($w->{kind} eq 'f') {
            die "$p has size $d->{size}, MANIFEST says $w->{size}\n" unless $d->{size} == $w->{size};
            die "$p has changed (sha256 differs from MANIFEST)\n" unless sha_file("$dir/$p") eq $w->{sha};
        }
        elsif ($w->{kind} eq 'l') {
            die "link $p points at a different target than MANIFEST says\n" unless $d->{target} eq $w->{target};
        }
    }
    for my $p (sort keys %$disk) {
        die "not in MANIFEST: $p\n" unless exists $m->{entries}{$p};
    }
    my $g = $m->{entries}{'hps-config/GENERATION'};
    die "MANIFEST does not list hps-config/GENERATION\n" unless $g && $g->{kind} eq 'f';
    my $carried = tree_generation($dir);
    die "MANIFEST generation $m->{generation} is not that of the carried hps-config/GENERATION ($carried)\n"
        unless defined $carried && $carried == $m->{generation};
    return { generation => $m->{generation}, content => $m->{content}, entries => scalar @{ $m->{order} }, sender => $m->{sender}, created => $m->{created} };
}

#--- the receiver ----------------------------------------------------------------------

sub _refuse ($msg) { die { refused => $msg } }

sub _slurp ($f) {
    open(my $fh, '<:raw', $f) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

sub _spit ($f, $text) {
    my $tmp = "$f.$$.tmp";
    open(my $fh, '>:raw', $tmp) or die "cannot write $tmp: $!\n";
    print {$fh} $text or die "cannot write $tmp: $!\n";
    close $fh or die "cannot write $tmp: $!\n";
    rename($tmp, $f) or die "cannot rename $tmp to $f: $!\n";
    return;
}

sub _rm ($path) {
    return unless -e $path || -l $path;
    if (-d $path && !-l $path) { File::Path::remove_tree($path, { error => \my $err }) }
    else { unlink $path }
    return;
}

sub _mkdir ($d) { File::Path::make_path($d) unless -d $d; return }

sub _kv ($text) {
    my %h;
    for my $l (split /\n/, $text // '') { $h{$1} = $2 if $l =~ /\A(\S+) (.*)\z/ }
    return \%h;
}

# The generation held as replica/current: undef when none. Dies when the link is not one of ours.
sub _current ($root) {
    my $l = "$root/replica/current";
    return unless -l $l;
    my $t = readlink $l;
    die "replica/current does not point at a generation directory\n" unless defined $t && $t =~ /\Agen-([0-9]+)\z/;
    return { generation => $1 + 0, name => $t, dir => "$root/replica/$t",
        meta => _kv(_slurp("$root/replica/$t.meta")) };
}

sub _gens ($root) {
    my $d = "$root/replica";
    opendir(my $dh, $d) or return ();
    my @g = sort { $b <=> $a } map { /\Agen-([0-9]+)\z/ ? $1 + 0 : () } grep { -d "$d/$_" && !-l "$d/$_" } readdir $dh;
    closedir $dh;
    return @g;
}

sub _clean_incoming ($root, $gen) {
    _rm("$root/incoming/$gen.partial");
    _rm("$root/incoming/$gen.tree");
    return;
}

sub _lock ($root) {
    _mkdir($root);
    open(my $fh, '>>', "$root/.receive.lock") or die "cannot open $root/.receive.lock: $!\n";
    flock($fh, LOCK_EX) or die "cannot lock $root/.receive.lock: $!\n";
    return $fh;
}

# receive($root, $action, \@args, $input): {ok, text}. A refusal removes the incoming tree of its
# generation and leaves replica/current as it was.
sub receive ($root, $action, $args, $input = '') {
    my @a = @$args;
    my $lock = _lock($root);
    my $text = eval { _receive($root, $action, \@a, $input) };
    if (my $e = $@) {
        if (ref $e eq 'HASH' && defined $e->{refused}) {
            _clean_incoming($root, $a[0]) if defined $a[0] && $a[0] =~ /\A[0-9]+\z/;
            return { ok => 0, text => "refused: $e->{refused}" };
        }
        $e =~ s/\s+\z//;
        _clean_incoming($root, $a[0]) if defined $a[0] && $a[0] =~ /\A[0-9]+\z/;
        return { ok => 0, text => "failed: $e" };
    }
    return { ok => 1, text => $text };
}

sub _gen_arg ($v) {
    _refuse('the generation is not a non-negative integer') unless defined $v && $v =~ /\A[0-9]{1,15}\z/;
    return $v + 0;
}

sub _receive ($root, $action, $args, $input) {
    # <state>/live.holder is written by hps-ips-launch start and removed by its stop-post (ADR 0013); live/.holder is the older
    # stand-in and still refuses.
    _refuse('this host holds the IPS (live.holder exists); it never receives a copy') if -e "$root/live.holder";
    _refuse('this host holds the IPS (live/.holder exists); it never receives a copy') if -e "$root/live/.holder";
    return _begin($root, @$args) if $action eq 'begin';
    return _chunk($root, @$args, $input) if $action eq 'chunk';
    return _commit($root, @$args) if $action eq 'commit';
    return _setaside($root, @$args) if $action eq 'setaside';
    _refuse("unknown action '" . ($action // '') . "'");
}

sub _begin ($root, @a) {
    _refuse('begin takes <generation> <chunks> <stream sha256> <content sha256>') unless @a == 4;
    my $gen = _gen_arg($a[0]);
    my ($n, $sha, $content) = @a[1, 2, 3];
    _refuse('the content hash is not 64 hex digits') unless $content =~ /\A[0-9a-f]{64}\z/;
    _refuse('the chunk count is not a positive integer') unless $n =~ /\A[0-9]{1,7}\z/ && $n > 0;
    _refuse('the stream hash is not 64 hex digits') unless $sha =~ /\A[0-9a-f]{64}\z/;
    my $cur = _current($root);
    if ($cur) {
        _refuse("generation $gen is lower than the generation $cur->{generation} held") if $gen < $cur->{generation};
        if ($gen == $cur->{generation}) {
            return "already held: generation $gen, nothing written" if ($cur->{meta}{content_sha256} // '') eq $content;
            _refuse("generation $gen is held and the two states have the same generation and differ (a split)");
        }
    }
    _mkdir("$root/incoming");
    opendir(my $dh, "$root/incoming") or die "cannot read $root/incoming: $!\n";
    for my $e (grep { $_ ne '.' && $_ ne '..' } readdir $dh) { _rm("$root/incoming/$e") }
    closedir $dh;
    my $p = "$root/incoming/$gen.partial";
    mkdir $p or die "cannot create $p: $!\n";
    _spit("$p/meta", "generation $gen\nchunks $n\nsha256 $sha\ncontent $content\n");
    return "begin: generation $gen, $n chunks";
}

sub _partial ($root, $gen) {
    my $p = "$root/incoming/$gen.partial";
    _refuse("no begin was made for generation $gen") unless -d $p;
    my $m = _kv(_slurp("$p/meta"));
    _refuse("the begin of generation $gen is damaged") unless ($m->{generation} // '') eq $gen && ($m->{chunks} // '') =~ /\A[0-9]+\z/;
    return ($p, $m);
}

sub _chunk ($root, @a) {
    my $input = pop @a;
    _refuse('chunk takes <generation> <index>') unless @a == 2;
    my $gen = _gen_arg($a[0]);
    _refuse('the chunk index is not a non-negative integer') unless $a[1] =~ /\A[0-9]{1,7}\z/;
    my $i = $a[1] + 0;
    my ($p, $m) = _partial($root, $gen);
    _refuse("chunk index $i is out of range (0 to " . ($m->{chunks} - 1) . ')') if $i >= $m->{chunks};
    my $b64 = $input // '';
    $b64 =~ s/\s+//g;
    _refuse('the chunk is larger than 1 MiB') if length $b64 > int((CHUNK_MAX + 2) / 3) * 4;
    _refuse('the chunk is not valid base64') unless length $b64 && length($b64) % 4 == 0 && $b64 =~ m{\A[A-Za-z0-9+/]+={0,2}\z};
    my $bytes = MIME::Base64::decode_base64($b64);
    _refuse('the chunk is larger than 1 MiB') if length $bytes > CHUNK_MAX;
    my $f = sprintf('%s/chunk-%07d', $p, $i);
    if (-e $f) {
        _refuse("chunk $i was sent before with different content") unless _slurp($f) eq $bytes;
        return "chunk $i again, same content";
    }
    _spit($f, $bytes);
    return "chunk $i stored";
}

sub _commit ($root, @a) {
    _refuse('commit takes <generation>') unless @a == 1;
    my $gen = _gen_arg($a[0]);
    my ($p, $m) = _partial($root, $gen);
    my $stream = "$p/stream.tar";
    my $d = Digest::SHA->new(256);
    open(my $out, '>:raw', $stream) or die "cannot write $stream: $!\n";
    for my $i (0 .. $m->{chunks} - 1) {
        my $f = sprintf('%s/chunk-%07d', $p, $i);
        _refuse("chunk $i is missing ($m->{chunks} expected)") unless -f $f;
        my $b = _slurp($f);
        $d->add($b);
        print {$out} $b or die "cannot write $stream: $!\n";
    }
    close $out or die "cannot write $stream: $!\n";
    _refuse('the stream hash does not match the one named at begin') unless $d->hexdigest eq $m->{sha256};
    my $cur = _current($root);
    _refuse("generation $gen is lower than the generation $cur->{generation} held") if $cur && $gen < $cur->{generation};
    _check_stream($stream);
    my $tree = "$root/incoming/$gen.tree";
    mkdir $tree or die "cannot create $tree: $!\n";
    my $pid = fork() // die "cannot fork: $!\n";
    if (!$pid) {
        umask 0;
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', "$p/tar.err");
        exec('tar', '--extract', '--numeric-owner', '--preserve-permissions', '-f', $stream, '-C', $tree) or exit 127;
    }
    waitpid($pid, 0);
    if ($? != 0) {
        my $e = _slurp("$p/tar.err") // '';
        $e =~ s/\s+/ /g;
        _refuse("the stream does not unpack ($e)");
    }
    _refuse('the begin of generation ' . $gen . ' has no content hash') unless ($m->{content} // '') =~ /\A[0-9a-f]{64}\z/;
    my $r = eval { check_tree($tree, expected_generation => $gen, expected_content => $m->{content}) };
    if (!$r) { my $e = $@; $e =~ s/\s+\z//; _refuse($e) }
    _mkdir("$root/replica");
    my $dest = "$root/replica/gen-$gen";
    _rm($dest);
    rename($tree, $dest) or die "cannot move the tree to $dest: $!\n";
    _spit("$dest.meta", "generation $gen\nstream_sha256 $m->{sha256}\ncontent_sha256 $r->{content}\nreceived " . time . "\nsender $r->{sender}\n");
    my $new = "$root/replica/current.new.$$";
    unlink $new;
    symlink("gen-$gen", $new) or die "cannot make $new: $!\n";
    rename($new, "$root/replica/current") or do { unlink $new; die "cannot switch replica/current: $!\n" };
    _rm("$root/incoming/$gen.partial");
    my @g = _gens($root);
    for my $old (@g[KEEP_GENERATIONS .. $#g]) {
        next if $old == $gen;
        _rm("$root/replica/gen-$old");
        _rm("$root/replica/gen-$old.meta");
    }
    return "commit: generation $gen is now replica/current ($r->{entries} entries)";
}

sub _size_of ($dir) {
    my ($sum, @todo) = (0, $dir);
    while (defined(my $d = shift @todo)) {
        opendir(my $dh, $d) or next;
        my @n = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $n (@n) {
            my @st = lstat("$d/$n") or next;
            if (-l _) { next }
            elsif (-d _) { push @todo, "$d/$n" }
            elsif (-f _) { $sum += $st[7] }
        }
    }
    return $sum;
}

sub _setaside_name ($root, $gen) {
    my $base = utc_now() =~ s/[-:]//gr;
    my $name = "$base-gen$gen-setaside";
    my $n = 1;
    $name = "$base-gen$gen-setaside-" . ++$n while -e "$root/archive/$name" || -l "$root/archive/$name";
    return $name;
}

# setaside <held generation> <boot server generation>: the replica of a boot server that is ahead of the one that now serves is moved,
# whole, to archive/<UTC time>-gen<N>-setaside (a rename on the one volume), with a .meta in the form the float's archives have
# (HPS::Float::Archive), so that the next begin of the lower generation is accepted as a first copy. Refused unless replica/current
# holds exactly the generation named and it is higher than the boot server's. Any other replica/gen-K above the boot server's
# generation (the one before) goes the same way. Nothing is deleted and nothing is merged.
sub _setaside ($root, @a) {
    _refuse('setaside takes <held generation> <boot server generation>') unless @a == 2;
    my ($held, $boot) = (_gen_arg($a[0]), _gen_arg($a[1]));
    my $cur = _current($root);
    _refuse('no replica is held: nothing to set aside') unless $cur;
    _refuse("replica/current holds generation $cur->{generation}, not $held: nothing set aside") unless $cur->{generation} == $held;
    _refuse("the replica held is generation $held, not higher than the boot server's $boot: nothing to set aside") unless $held > $boot;
    my @go = ((grep { $_ != $held && $_ > $boot } _gens($root)), $held);
    _mkdir("$root/archive");
    my @said;
    for my $g (@go) {
        my $src = "$root/replica/gen-$g";
        my $name = _setaside_name($root, $g);
        my $dest = "$root/archive/$name";
        if (-d $src) {
            my $m = _kv(_slurp("$src.meta"));
            my $at = utc_now();
            my $size = _size_of($src);
            rename($src, $dest) or die "cannot move replica/gen-$g to archive/$name: $!\n";
            my %meta = (host => '-', generation => $g, winner => '-', winner_generation => $boot, how => 'setaside', rule => 'person',
                archived => $at, size => $size, resources => 'none', content_sha256 => $m->{content_sha256} // '-', sender => $m->{sender} // '-');
            _spit("$dest.meta", join('', map { "$_=$meta{$_}\n" } qw(host generation winner winner_generation how rule archived size resources content_sha256 sender)));
            _rm("$src.meta");
            push @said, "generation $g as archive/$name";
        }
        if ($g == $held) {
            unlink("$root/replica/current") or die "cannot remove replica/current: $!\n";
        }
    }
    return 'setaside: ' . join('; ', @said) . '; replica/current is now none';
}

# The stream before it is unpacked: only files, directories and links; no path that is absolute or
# holds .., none below a link, no link whose target leaves the tree.
sub _check_stream ($stream) {
    my @names = _tar_lines('--list', $stream);
    my @long  = _tar_lines('--list', '--verbose', $stream);
    _refuse('the stream cannot be listed') unless @names && @names == @long;
    my %link;
    for my $i (0 .. $#names) {
        my $n = $names[$i];
        (my $p = $n) =~ s{/\z}{};
        _refuse("the stream holds an unsafe path: " . enc($n)) if !safe_path($p);
        my $kind = substr($long[$i], 0, 1);
        _refuse("the stream holds an entry that is not a file, directory or link: " . enc($n)) unless $kind =~ /\A[-dl]\z/;
        my @parts = split m{/}, $p;
        for my $j (1 .. $#parts) {
            _refuse("the stream holds a path below a link: " . enc($n)) if $link{ join '/', @parts[0 .. $j - 1] };
        }
        if ($kind eq 'l') {
            $link{$p} = 1;
            my $t = $long[$i] =~ /\s\Q$n\E -> (.*)\z/s ? $1 : undef;
            _refuse("a link in the stream cannot be read: " . enc($n)) unless defined $t;
            _refuse("a link in the stream has a target that leaves the tree: " . enc($n)) if link_escapes($p, $t);
        }
    }
    return;
}

sub _tar_lines (@args) {
    my $pid = open(my $fh, '-|') // die "cannot fork: $!\n";
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        exec('tar', @args[0 .. $#args - 1], '--quoting-style=literal', '-f', $args[-1]) or exit 127;
    }
    my @l = <$fh>;
    close $fh;
    chomp @l;
    return @l;
}

#--- verify, status, promote, archive -------------------------------------------------------

sub live_generation ($root) {
    return undef unless -d "$root/live";    ## no critic (Subroutines::ProhibitExplicitReturnUndef)
    return tree_generation("$root/live") // 0;
}

sub _meta_time ($m) { return defined $m->{received} && $m->{received} =~ /\A[0-9]+\z/ ? utc_now($m->{received}) : undef }

sub status ($root) {
    my %s = (live => live_generation($root), current => undef, previous => undef, incoming => []);
    my $cur = _current($root);
    if ($cur) {
        $s{current} = { generation => $cur->{generation}, received => _meta_time($cur->{meta}),
            content_sha256 => $cur->{meta}{content_sha256} };
        my ($prev) = grep { $_ < $cur->{generation} } _gens($root);
        if (defined $prev) {
            $s{previous} = { generation => $prev, received => _meta_time(_kv(_slurp("$root/replica/gen-$prev.meta"))) };
        }
    }
    if (opendir(my $dh, "$root/incoming")) {
        $s{incoming} = [ sort grep { $_ ne '.' && $_ ne '..' } readdir $dh ];
        closedir $dh;
    }
    return \%s;
}

sub status_text ($s) {
    my $row = sub ($r) { $r ? "generation $r->{generation}, received " . ($r->{received} // 'at an unknown time') : 'none' };
    return join("\n",
        'live: ' . (defined $s->{live} ? "generation $s->{live}" : 'none'),
        'replica current: ' . $row->($s->{current}),
        'replica before: ' . $row->($s->{previous}),
        'incoming: ' . (@{ $s->{incoming} } ? 'leftover ' . join(', ', @{ $s->{incoming} }) : 'none')) . "\n";
}

sub _archive_name ($root, $gen) {
    my $base = utc_now() =~ s/[-:]//gr;
    my $name = "$base-gen$gen";
    my $n = 1;
    $name = "$base-gen$gen-" . ++$n while -e "$root/archive/$name";
    return $name;
}

sub _archive_live ($root) {
    my $gen = live_generation($root) // 0;
    _mkdir("$root/archive");
    my $name = _archive_name($root, $gen);
    rename("$root/live", "$root/archive/$name") or die "cannot move live to archive/$name: $!\n";
    return $name;
}

sub archives ($root) {
    opendir(my $dh, "$root/archive") or return ();
    my @a = sort grep { $_ ne '.' && $_ ne '..' && -d "$root/archive/$_" } readdir $dh;
    closedir $dh;
    return @a;
}

sub promote ($root) {
    my $lock = _lock($root);
    my $cur = _current($root);
    return "no replica held: nothing changed\n" unless $cur;
    my $live = live_generation($root);
    if (defined $live && $live >= $cur->{generation}) {
        return "keeping live: its generation $live is not lower than the replica's $cur->{generation}\n";
    }
    my $new = "$root/live.new.$$";
    _rm($new);
    mkdir $new or die "cannot create $new: $!\n";
    if (system('cp', '-a', '--', "$cur->{dir}/.", "$new/") != 0) {
        _rm($new);
        die "cannot copy replica/$cur->{name} to live\n";
    }
    my $r = eval { check_tree($new, expected_generation => $cur->{generation}) };
    if (!$r) {
        my $e = $@;
        _rm($new);
        $e =~ s/\s+\z//;
        die "the copy does not verify against its MANIFEST: $e\n";
    }
    my $said = defined $live ? 'archived live generation ' . $live . ' as archive/' . _archive_live($root) . '; ' : 'no live; ';
    rename($new, "$root/live") or die "cannot switch $new to live: $!\n";
    return $said . "copied replica/$cur->{name} to live (generation $cur->{generation})\n";
}

sub archive ($root, %o) {
    my $lock = _lock($root);
    my $said = '';
    if (-d "$root/live") { $said = 'archived live as archive/' . _archive_live($root) . "\n" }
    else { $said = "no live to archive\n" }
    my @a = archives($root);
    if (defined $o{keep}) {
        my @drop = @a[0 .. $#a - $o{keep}];
        @drop = () if $o{keep} >= @a;
        for my $d (@drop) { _rm("$root/archive/$d"); _rm("$root/archive/$d.meta"); _rm("$root/archive/$d.diff"); $said .= "removed archive/$d\n" }
        @a = archives($root);
    }
    return $said . join('', map { "archive/$_\n" } @a);
}

#--- the command line --------------------------------------------------------------------------

sub main (@argv) {
    my $verb = shift @argv // '';
    Getopt::Long::Configure('no_ignore_case', 'permute');
    my %o;
    unless (GetOptionsFromArray(\@argv, \%o, 'root=s', 'json', 'keep=i')) {
        print STDERR "hps-state: bad option\n";
        return 2;
    }
    my $root = $o{root};
    unless (defined $root && length $root) {
        print STDERR "hps-state: $verb needs --root DIR\n";
        return 2;
    }
    $root =~ s{(?<=.)/+\z}{};
    if ($verb eq 'receive') {
        my $action = shift @argv // '';
        my $input = '';
        if ($action eq 'chunk') {
            local $/;
            binmode STDIN;
            $input = scalar <STDIN>;
            $input = '' unless defined $input;
            $input = substr($input, 0, 2 * CHUNK_MAX) . 'x' if length $input > 2 * CHUNK_MAX;
        }
        my $r = receive($root, $action, \@argv, $input);
        my $t = $r->{text};
        $t =~ s/\s+/ /g;
        print "$t\n";
        return $r->{ok} ? 0 : 1;
    }
    if ($verb eq 'verify') {
        my $tree = shift @argv;
        unless (defined $tree && length $tree) { print STDERR "hps-state: verify needs a tree\n"; return 2 }
        $tree = "$root/$tree" unless $tree =~ m{\A/};
        $tree = Cwd::abs_path($tree) // $tree;
        my $r = eval { check_tree($tree) };
        if (!$r) { my $e = $@; $e =~ s/\s+\z//; print STDERR "hps-state: $tree does not verify: $e\n"; return 1 }
        print "ok: $tree is whole: generation $r->{generation}, $r->{entries} entries\n";
        return 0;
    }
    if ($verb eq 'status') {
        my $s = eval { status($root) };
        if (!$s) { my $e = $@; $e =~ s/\s+\z//; print STDERR "hps-state: $e\n"; return 1 }
        print $o{json} ? JSON::PP->new->canonical->pretty->encode($s) : status_text($s);
        return 0;
    }
    if ($verb eq 'promote' || $verb eq 'archive') {
        my $t = eval { $verb eq 'promote' ? promote($root) : archive($root, keep => $o{keep}) };
        if (!defined $t) { my $e = $@; $e =~ s/\s+\z//; print STDERR "hps-state: $e\n"; return 1 }
        print $t;
        return 0;
    }
    print STDERR "hps-state: unknown receiver verb '$verb'\n";
    return 2;
}

1;
