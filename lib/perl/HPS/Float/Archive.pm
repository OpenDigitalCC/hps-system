package HPS::Float::Archive;
# The archive of a srv/ that lost (docs/adr/0013-the-boot-server-floats.md, "Two active instances meet", "A returning instance"; docs/STATE.md,
# "After a split"). Core modules and HPS::State::Receive only, so that the float daemon of the bootstrap layer can load it.
#
# <state>/srv is the state of the boot server that ran on this host. When two active instances meet and this one loses, or when a host that was
# active comes back and the replica it then receives is not what its srv/ holds, srv/ is moved (a rename on the one volume) to
#   <state>/archive/<UTC time>-gen<N>          e.g. 20261210T101500Z-gen12
# and the receiver's setaside (HPS::State::Receive, docs/STATE.md, "A replica that is ahead") moves a replica that is ahead of the serving boot
# server to <state>/archive/<UTC time>-gen<N>-setaside with a .meta of the same form (how=setaside), so that it is listed and pruned here.
# beside it are
#   <state>/archive/<name>.meta                host, both generations, the winner's host, the time, the rule, what the archive holds
#   <state>/archive/<name>.diff                the report of the difference (diff_write), made when the winner's replica has arrived
# srv/hps-resources is large and is not state: it is moved back into the fresh, otherwise empty srv/ (a rename) so that the next seed
# (bootstrap-ips-seed, which keeps srv/hps-resources across a seed) and the next delivery of resources find it where they always do.
#
# The report names paths only, never content. It compares the files of the state set (HPS::State::Receive::in_set: hps-config and
# ctrl-exec, without what the copy leaves out) of the archive with the replica: by size, then sha256. Nothing is merged.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use File::Path ();
use POSIX ();
use HPS::State::Receive ();

sub dir ($state) { return "$state/archive" }

sub _name ($state, $gen, $now) {
    my $base = POSIX::strftime('%Y%m%dT%H%M%SZ', gmtime $now);
    my $name = "$base-gen$gen";
    my $n = 1;
    $name = "$base-gen$gen-" . ++$n while -e dir($state) . "/$name" || -l dir($state) . "/$name";
    return $name;
}

sub _spit ($file, $text) {
    my $tmp = "$file.$$.tmp";
    open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
    my $ok = eval { print {$fh} $text or die "cannot write $tmp\n"; close $fh or die "cannot write $tmp\n"; chmod(0644, $tmp); rename($tmp, $file) or die "cannot put $file in place: $!\n"; 1 };
    my $e = $@;
    unlink $tmp unless $ok;
    die $e unless $ok;
    return;
}

# meta_read($file): the key=value lines as a hash, empty when there is no file
sub meta_read ($file) {
    open(my $fh, '<:raw', $file) or return {};
    my %m;
    while (my $l = <$fh>) {
        chomp $l;
        $m{$1} = $2 if $l =~ /\A([a-z_]+)=(.*)\z/;
    }
    close $fh;
    return \%m;
}

# size_of($dir): the bytes of the regular files below $dir (links and other kinds are not followed or counted)
sub size_of ($root) {
    my ($sum, @todo) = (0, $root);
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

# archive_srv($state, host => NAME, generation => N, winner => NAME, winner_generation => N, how => meeting|returning, rule => auto|person, now => EPOCH)
# Moves <state>/srv to <state>/archive/<time>-gen<N>, makes a new srv/ that holds srv/hps-resources only (moved, never copied), writes the
# .meta. Returns { name, path, meta }. Dies, saying what was and was not done, when a rename fails; srv/ is then where it was or in the archive.
sub archive_srv ($state, %o) {
    my $srv = "$state/srv";
    die "there is no $srv to archive\n" unless -d $srv && !-l $srv;
    my $now = $o{now} // time;
    my $gen = $o{generation} // 0;
    my $name = _name($state, $gen, $now);
    my $arch = dir($state);
    File::Path::make_path($arch) unless -d $arch;
    my $dest = "$arch/$name";
    my @st = stat $srv;
    rename($srv, $dest) or die "cannot move $srv to $dest: $!\n";
    mkdir($srv, 0755) or die "srv/ was moved to $dest but a new $srv cannot be made: $!\n";
    chmod($st[2] & 07777, $srv);
    chown($st[4], $st[5], $srv);
    my $res = '';
    if (-d "$dest/hps-resources" && !-l "$dest/hps-resources") {
        if (rename("$dest/hps-resources", "$srv/hps-resources")) { $res = 'kept' }
        else { $res = "left in the archive ($!)" }
    }
    my %meta = (
        host => $o{host} // '-', generation => $gen, winner => $o{winner} // '-', winner_generation => $o{winner_generation} // 0,
        how => $o{how} // 'meeting', rule => $o{rule} // 'auto', archived => HPS::State::Receive::utc_now($now), size => size_of($dest),
        resources => ($res eq '' ? 'none' : $res),
    );
    my @order = qw(host generation winner winner_generation how rule archived size resources);
    _spit("$arch/$name.meta", join('', map { "$_=$meta{$_}\n" } @order));
    return { name => $name, path => $dest, meta => \%meta, resources => $res };
}

# tree_set($root): { path => { kind, size, target } } of the entries of the state set under $root (hps-config, ctrl-exec), a directory
# not followed when it is a link. Entries of an unusual kind (a socket a stopped daemon left) are skipped.
sub tree_set ($root) {
    my %e;
    my @todo = grep { -d "$root/$_" && !-l "$root/$_" } qw(hps-config ctrl-exec);
    while (defined(my $rel = shift @todo)) {
        opendir(my $dh, "$root/$rel") or next;
        my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $n (@n) {
            my $p = "$rel/$n";
            my @st = lstat("$root/$p") or next;
            my $isl = -l _;
            my $isd = -d _;
            my $isf = -f _;
            next unless HPS::State::Receive::in_set($p, $isd && !$isl ? 1 : 0);
            if ($isl) { $e{$p} = { kind => 'l', target => scalar readlink("$root/$p") } }
            elsif ($isd) { push @todo, $p }
            elsif ($isf) { $e{$p} = { kind => 'f', size => $st[7] } }
        }
    }
    return \%e;
}

# compare($a_root, $b_root): { only_a => [paths], only_b => [paths], differ => [paths] } of the state set of the two trees, sorted. A file
# is the same when its size and sha256 are; a link when its target is; a path that is a file on one side and a link on the other differs.
sub compare ($a, $b) {
    my ($ea, $eb) = (tree_set($a), tree_set($b));
    my (@oa, @ob, @df);
    for my $p (sort keys %{ { %$ea, %$eb } }) {
        my ($x, $y) = ($ea->{$p}, $eb->{$p});
        if (!$y) { push @oa, $p; next }
        if (!$x) { push @ob, $p; next }
        if ($x->{kind} ne $y->{kind}) { push @df, $p; next }
        if ($x->{kind} eq 'l') { push @df, $p if $x->{target} ne $y->{target}; next }
        if ($x->{size} != $y->{size}) { push @df, $p; next }
        my ($sa, $sb) = (eval { HPS::State::Receive::sha_file("$a/$p") }, eval { HPS::State::Receive::sha_file("$b/$p") });
        push @df, $p unless defined $sa && defined $sb && $sa eq $sb;
    }
    return { only_a => \@oa, only_b => \@ob, differ => \@df };
}

# same_set($a_root, $b_root): 1 when the two trees hold the same state set
sub same_set ($a, $b) {
    my $c = compare($a, $b);
    return !@{ $c->{only_a} } && !@{ $c->{only_b} } && !@{ $c->{differ} } ? 1 : 0;
}

# diff_write($state, $name): the report <state>/archive/<name>.diff of the archive against <state>/replica/current: one line per path, by
# path only: "only-archive PATH", "only-replica PATH", "differ PATH" (paths percent-encoded as the MANIFEST writes them), then a line of
# counts. Returns { only_archive, only_replica, differ } as numbers. Dies when there is no archive or no replica.
sub diff_write ($state, $name) {
    my $arch = dir($state) . "/$name";
    die "there is no archive $arch\n" unless -d $arch;
    my $cur = "$state/replica/current";
    die "there is no replica $cur to compare with\n" unless -d $cur;
    my $c = compare($arch, $cur);
    my $meta = meta_read("$arch.meta");
    my $text = "# archive $name (generation " . ($meta->{generation} // '?') . ") against the replica of the winner "
        . ($meta->{winner} // '-') . " (generation " . (eval { HPS::State::Receive::tree_generation($cur) } // '?') . "): paths of the state set, no content\n";
    $text .= "only-archive " . HPS::State::Receive::enc($_) . "\n" for @{ $c->{only_a} };
    $text .= "only-replica " . HPS::State::Receive::enc($_) . "\n" for @{ $c->{only_b} };
    $text .= "differ " . HPS::State::Receive::enc($_) . "\n" for @{ $c->{differ} };
    my %n = (only_archive => scalar @{ $c->{only_a} }, only_replica => scalar @{ $c->{only_b} }, differ => scalar @{ $c->{differ} });
    $text .= "# only-archive=$n{only_archive} only-replica=$n{only_replica} differ=$n{differ}\n";
    _spit("$arch.diff", $text);
    return \%n;
}

# pending_diffs($state): the names of the archives made by this code (with a .meta) that have no .diff yet, newest last
sub pending_diffs ($state) {
    return grep { !-e dir($state) . "/$_.diff" } map { $_->{name} } grep { $_->{ours} } list($state);
}

# list($state): the archives, oldest first: { name, generation, size (bytes or undef), diff (yes|no), ours (1 when this code made it), host, winner, archived }
sub list ($state) {
    my $arch = dir($state);
    opendir(my $dh, $arch) or return ();
    my @names = sort grep { $_ ne '.' && $_ ne '..' && -d "$arch/$_" && !-l "$arch/$_" } readdir $dh;
    closedir $dh;
    my @out;
    for my $n (@names) {
        my $ours = -f "$arch/$n.meta" ? 1 : 0;
        my $m = $ours ? meta_read("$arch/$n.meta") : {};
        my ($g) = $n =~ /-gen([0-9]+)(?:-setaside)?(?:-[0-9]+)?\z/;
        push @out, { name => $n, ours => $ours, generation => $m->{generation} // $g // 0, size => $m->{size}, diff => (-e "$arch/$n.diff" ? 'yes' : 'no'),
            host => $m->{host}, winner => $m->{winner}, archived => $m->{archived}, how => $m->{how} };
    }
    return @out;
}

# prune($state, keep => N): removes, oldest first, the archives this code made beyond the newest N (N at least 1), each with its .meta and
# .diff. An archive with no .meta (the receiver's `hps-state archive` makes them) is never counted or removed here. Returns the names removed.
sub prune ($state, %o) {
    my $keep = $o{keep} // 3;
    $keep = 1 if $keep < 1;
    my @ours = grep { $_->{ours} } list($state);
    my @gone;
    while (@ours > $keep) {
        my $a = shift @ours;
        my $p = dir($state) . "/$a->{name}";
        File::Path::remove_tree($p);
        unlink "$p.meta", "$p.diff";
        push @gone, $a->{name};
    }
    return @gone;
}

1;
