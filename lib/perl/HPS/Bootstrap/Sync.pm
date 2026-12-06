package HPS::Bootstrap::Sync;
# hps-bootstrap sync: fill the held package set of the bootstrap image from the Debian archive, through the
# cluster's proxy, with every signature verified (docs/BOOTSTRAP.md, "Filling the held set").
#
# What it does, in order (a failure at any step leaves the held set as it was and removes the work directory):
#   1. For each suite (<release>, <release>-updates on the mirror, <release>-security on the security mirror):
#      fetch InRelease and verify its signature with gpgv against the archive keyring; the Release text it
#      yields must name the suite as its Codename and must not be past Valid-Until.
#   2. Fetch each suite's main/binary-amd64/Packages.xz and check its size and sha256 against that Release.
#   3. Take the newest version of every package over the suites; resolve the closure of the image's package
#      list (and the optional extras) with HPS::Bootstrap::Image::closure, the one the build uses: a system
#      installed from NOTHING (the roots, every Essential and Priority: required package, and their
#      dependencies), not the boot server's own installed set. A package the index lacks is named; nothing is
#      fetched then.
#   4. Packages that are not Debian's (ctrl-exec-agent, ctrl-exec-common, the optional extras such as ssacli)
#      come from sets the boot server holds under <resources>/ (verified by the set's SHA256SUMS or the file's
#      .sha256), never from the network.
#   5. Fetch each .deb and check its size and sha256 against the signed index.
#   6. Fetch every InRelease again: when one differs from the first, an index changed during the sync: refused.
#   7. Write the new set (the .deb files, SHA256SUMS, SYNC.json) into <out>/sets/<stamp>/, carry over any file
#      a published image's manifest names that the new set no longer has, and switch <out>/debs to it with one
#      rename of a symlink.
# Dry run does 1 to 4 and prints what step 5 would fetch and its total size; it writes nothing.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename);
use File::Copy qw(copy);
use File::Path qw(make_path remove_tree);
use JSON::PP ();
use POSIX qw(strftime);
use Time::Local qw(timegm);
use HPS::FileHash;
use HPS::Starter ();
use HPS::Bootstrap::Image ();
use HPS::Vendor ();

our $ARCH = 'amd64';

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    my $self = bless {
        resources => $res,
        out       => $o{out} // "$res/bootstrap",
        tree      => $o{tree},
        proxy     => $o{proxy},
        mirror    => $o{mirror} // 'https://deb.debian.org/debian',
        security  => $o{security} // 'https://security.debian.org/debian-security',
        release   => $o{release} // 'trixie',
        keyring   => $o{keyring} // '/usr/share/keyrings/debian-archive-keyring.gpg',
        extras    => $o{extras} // '',
        local     => $o{local},
        gpgv      => $o{gpgv} // 'gpgv',
        xz        => $o{xz} // 'xz',
        curl      => $o{curl} // 'curl',
        now       => $o{now} // sub { time },
        say       => $o{say} // sub ($m) { print "hps-bootstrap: $m\n"; return },
        pid       => $$,
    }, $class;
    s{/+\z}{} for @{$self}{qw(mirror security)};
    fail_with(2, "the release '$self->{release}' is not a Debian suite name") unless $self->{release} =~ /^[a-z][a-z0-9-]{1,30}$/;
    fail_with(2, "the proxy '$self->{proxy}' must be http://<host>:<port>")
        if defined $self->{proxy} && length $self->{proxy} && $self->{proxy} !~ m{\Ahttp://[A-Za-z0-9][A-Za-z0-9.-]{0,252}:[0-9]{1,5}\z};
    $self->{proxy} = undef unless defined $self->{proxy} && length $self->{proxy};
    return $self;
}

sub say_ ($self, $m) { $self->{say}->($m); return }

sub slurp ($f) {
    open(my $fh, '<:raw', $f) or fail_with(4, "cannot read $f: $!");
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

sub spit ($f, $text) {
    open(my $fh, '>:raw', $f) or fail_with(1, "cannot write $f: $!");
    print {$fh} $text or fail_with(1, "cannot write $f: $!");
    close $fh or fail_with(1, "cannot write $f: $!");
    return;
}

sub file_sha ($f) {
    my ($hex) = HPS::FileHash::sha256($f);
    fail_with(4, "cannot read $f") unless defined $hex;
    return $hex;
}

sub suites ($self) {
    my $r = $self->{release};
    return (
        { name => $r,             base => $self->{mirror} },
        { name => "$r-updates",   base => $self->{mirror} },
        { name => "$r-security",  base => $self->{security} },
    );
}

# the proxy rule: every network address goes through the cluster's proxy; with none set, only file:// bases work
sub check_proxy ($self) {
    return if defined $self->{proxy};
    for my $b (@{$self}{qw(mirror security)}) {
        fail_with(3, "no proxy: the sync fetches only through the cluster's proxy (cluster key egress_proxy, or --proxy); $b is not a file:// address")
            unless $b =~ m{\Afile://};
    }
    return;
}

# tool_present($command): a command with a slash is a path, any other is looked up on PATH
sub tool_present ($cmd) {
    return $cmd =~ m{/} ? (-x $cmd && !-d $cmd ? 1 : 0) : (defined HPS::Bootstrap::Image::find_tool($cmd) ? 1 : 0);
}

# check_tools(): every tool the sync runs, and the archive keyring, named at once when they are not there (exit 4, the
# tool-missing status of the build verb); before any fetch
sub check_tools ($self) {
    my @m;
    push @m, "gpgv is not installed on the boot server (Debian package gpgv)" unless tool_present($self->{gpgv});
    push @m, "curl is not installed on the boot server (Debian package curl)" unless tool_present($self->{curl});
    push @m, "xz is not installed on the boot server (Debian package xz-utils)" unless tool_present($self->{xz});
    push @m, "the archive keyring $self->{keyring} is not there (Debian package debian-archive-keyring)" unless -r $self->{keyring};
    return unless @m;
    fail_with(4, @m == 1 ? $m[0] : scalar(@m) . " things the sync needs are missing on the boot server:\n  " . join("\n  ", @m));
}

# fetch($url, $dest): one file through the proxy (curl as hps-starter sync runs it); a refusal names the host
sub fetch ($self, $url, $dest) {
    $self->{starter} //= HPS::Starter->new(resources => $self->{work}, proxy => $self->{proxy}, curl => $self->{curl}, logger => sub { });
    eval { $self->{starter}->_fetch([ [ $url, $dest ] ]); 1 } or $self->fetch_failed($@);
    return;
}

# fetch_failed($error): a refused fetch as exit 1. A 405 from the proxy for an http:// address says what it means:
# the proxy takes CONNECT only (https) and does not relay plain http
sub fetch_failed ($self, $e) {
    my $m = ref $e && $e->can('message') ? $e->message : "$e";
    $m =~ s/\s+\z//;
    $m .= "\n  the proxy $self->{proxy} does not relay plain http (it answered 405): an https mirror is the answer"
        . ' (cluster keys bootstrap_debian_mirror and bootstrap_debian_security_mirror, or --mirror and --security-mirror, as https://host/path)'
        if defined $self->{proxy} && $m =~ /returned error: 405 \(http:\/\//;
    fail_with(1, $m);
}

sub fetch_many ($self, $pairs) {
    $self->{starter} //= HPS::Starter->new(resources => $self->{work}, proxy => $self->{proxy}, curl => $self->{curl}, logger => sub { });
    eval { $self->{starter}->_fetch($pairs); 1 } or $self->fetch_failed($@);
    return;
}

# release_of($suite, $tag): fetch InRelease, verify its signature, return the parsed Release
sub release_of ($self, $s, $tag) {
    my $in = "$self->{work}/$tag-$s->{name}.InRelease";
    my $txt = "$self->{work}/$tag-$s->{name}.Release";
    $self->fetch("$s->{base}/dists/$s->{name}/InRelease", $in);
    fail_with(4, "the archive keyring $self->{keyring} is not there (Debian package debian-archive-keyring)") unless -r $self->{keyring};
    unlink $txt;
    my $rc = system($self->{gpgv}, '--quiet', '--keyring', $self->{keyring}, '--output', $txt, $in);
    fail_with(4, "gpgv is not installed on the boot server (Debian package gpgv)") if $rc == -1;
    my $ok = $rc == 0 && -s $txt;
    if (!$ok) {
        unlink $txt;
        fail_with(3, "the signature of $s->{base}/dists/$s->{name}/InRelease does not verify against $self->{keyring}: nothing was fetched from it and the held set is as it was");
    }
    my $text = slurp($txt);
    my (%f, $sha_block);
    for my $l (split /\n/, $text) {
        if ($l =~ /^SHA256:\s*$/) { $sha_block = 1; next }
        if ($sha_block && $l =~ /^\s+([0-9a-f]{64})\s+(\d+)\s+(\S+)$/) { $f{files}{$3} = { sha256 => $1, size => $2 }; next }
        if ($l =~ /^([A-Za-z0-9-]+):\s*(.*)$/) { $sha_block = 0; $f{$1} = $2; next }
        $sha_block = 0 unless $l =~ /^\s/;
    }
    fail_with(3, "$s->{name}: its signed Release names the Codename '" . ($f{Codename} // '') . "', not $s->{name}") unless ($f{Codename} // '') eq $s->{name};
    if (defined $f{'Valid-Until'} && length $f{'Valid-Until'}) {
        my $t = _date($f{'Valid-Until'});
        fail_with(3, "$s->{name}: its Release is past Valid-Until ($f{'Valid-Until'})") if defined $t && $t < $self->{now}->();
    }
    $f{sha256} = sha256_hex($text);
    return \%f;
}

sub _date ($d) {
    my %m = (Jan => 0, Feb => 1, Mar => 2, Apr => 3, May => 4, Jun => 5, Jul => 6, Aug => 7, Sep => 8, Oct => 9, Nov => 10, Dec => 11);
    return unless $d =~ /^\w{3}, (\d+) (\w{3}) (\d{4}) (\d+):(\d+):(\d+)/ && exists $m{$2};
    return timegm($6, $5, $4, $1, $m{$2}, $3);
}

# index_of($suite, $release): the Packages of main, verified against the Release, parsed
sub index_of ($self, $s, $rel) {
    my $path = 'main/binary-' . $ARCH . '/Packages.xz';
    my $want = $rel->{files}{$path} or fail_with(3, "$s->{name}: its signed Release lists no $path");
    my $f = "$self->{work}/$s->{name}.Packages.xz";
    $self->fetch("$s->{base}/dists/$s->{name}/$path", $f);
    my $size = -s $f;
    fail_with(3, "$s->{name}: $path is $size bytes, its signed Release says $want->{size}: refused") unless defined $size && $size == $want->{size};
    my $sha = file_sha($f);
    fail_with(3, "$s->{name}: $path has sha256 $sha, its signed Release says $want->{sha256}: refused") unless $sha eq $want->{sha256};
    open(my $fh, '-|', $self->{xz}, '-dc', $f) or fail_with(1, "cannot run $self->{xz}: $!");
    local $/ = "";
    my @recs;
    while (my $stanza = <$fh>) {
        my (%c, $last);
        for my $l (split /\n/, $stanza) {
            if ($l =~ /^\s+(.*)$/ && defined $last) { $c{$last} .= ' ' . $1; next }
            if ($l =~ /^([A-Za-z0-9-]+):\s*(.*)$/) { $last = $1; $c{$1} = $2 }
        }
        next unless defined $c{Package} && defined $c{Version} && defined $c{Filename};
        next unless ($c{Architecture} // '') eq $ARCH || ($c{Architecture} // '') eq 'all';
        next unless ($c{SHA256} // '') =~ /^[0-9a-f]{64}$/ && ($c{Size} // '') =~ /^\d+$/;
        push @recs, { name => $c{Package}, version => $c{Version}, arch => $c{Architecture}, filename => $c{Filename},
                      sha256 => $c{SHA256}, size => $c{Size}, control => \%c, base => $s->{base}, suite => $s->{name} };
    }
    close $fh or fail_with(1, "$s->{name}: Packages.xz does not decompress");
    return \@recs;
}

# local sets: [ [name, dir] ] from bootstrap-image/local-packages and the extras
sub local_wanted ($self) {
    my @w;
    my $tree = $self->{tree};
    if (defined $tree && -f "$tree/bootstrap-image/local-packages") {
        @w = map { [ split ' ', $_, 2 ] } HPS::Bootstrap::Image::list_file("$tree/bootstrap-image/local-packages");
        for my $w (@w) { fail_with(4, "bootstrap-image/local-packages: a line is NAME DIRECTORY: " . join(' ', grep { defined } @$w)) unless @$w == 2 && $w->[1] !~ /\.\./ }
    }
    my @extra;
    for my $e (grep { length } split /[\s,]+/, $self->{extras}) {
        $e =~ m{\A([a-z0-9][a-z0-9.+-]{0,63})=([A-Za-z0-9_][A-Za-z0-9_./-]{0,200})\z} or fail_with(2, "bootstrap_extra_packages entry '$e' is NAME=DIRECTORY (a directory under the resources)");
        my ($name, $dir) = ($1, $2);
        fail_with(2, "bootstrap_extra_packages entry '$e': the directory has '..'") if $dir =~ /\.\./;
        fail_with(2, "bootstrap_extra_packages entry '$e': a vendor package is NAME=vendor/VENDOR (the vendor directory, hps-vendor add)")
            if $dir =~ m{\Avendor(?:/|\z)} && $dir !~ m{\Avendor/[a-z][a-z0-9-]{0,31}\z};
        push @extra, [ $name, $dir ];
    }
    return (\@w, \@extra);
}

# find_vendor($name, $vendor): the package of a vendor directory (<resources>/vendor/<vendor>, hps-vendor add), through
# HPS::Vendor->find: the one verified file, with its .sha256, whose bytes match it. No file, two files, no checksum or
# other bytes refuse the sync, as they refuse the node's fetch of it.
sub find_vendor ($self, $name, $vendor) {
    my $f = eval { HPS::Vendor->new(resources => $self->{resources})->find($vendor, qr/\A\Q$name\E[_-][0-9].*_(?:amd64|all)\.deb\z/) };
    if (!$f) {
        my $e = $@;
        fail_with(3, "$name=vendor/$vendor: " . (ref $e && $e->can('message') ? $e->message : "$e" =~ s/\s+\z//r));
    }
    my $ctl = HPS::Bootstrap::Image::control_of($f->{path});
    fail_with(3, "$f->{path} is for architecture " . ($ctl->{Architecture} // '?') . ", not $ARCH or all") unless ($ctl->{Architecture} // '') =~ /^(?:$ARCH|all)$/;
    return { name => $ctl->{Package}, version => $ctl->{Version}, arch => $ctl->{Architecture}, local => $f->{path},
             filename => $f->{name}, sha256 => $f->{sha256}, size => -s $f->{path}, control => $ctl, suite => 'local' };
}

sub find_local ($self, $name, $dir) {
    return $self->find_vendor($name, $1) if $dir =~ m{\Avendor/([a-z][a-z0-9-]{0,31})\z};
    my $base = "$self->{resources}/$dir";
    fail_with(3, "the set for $name is not there: $base") unless -d $base;
    my @cands;
    my @dirs = ($base);
    if (opendir(my $dh, $base)) { push @dirs, map { "$base/$_" } sort grep { !/^\./ && -d "$base/$_" } readdir $dh; closedir $dh }
    for my $d (@dirs) {
        opendir(my $dh, $d) or next;
        for my $f (readdir $dh) {
            next unless $f =~ /^\Q$name\E_(.+)_(amd64|all)\.deb$/ && -f "$d/$f";
            push @cands, { dir => $d, file => $f, version => $1 };
        }
        closedir $dh;
    }
    fail_with(3, "$base holds no $name .deb") unless @cands;
    @cands = sort { HPS::Bootstrap::Image::version_cmp($b->{version}, $a->{version}) } @cands;
    my $c = $cands[0];
    my $path = "$c->{dir}/$c->{file}";
    my ($want, $from);
    if (-f "$c->{dir}/SHA256SUMS") {
        for my $l (split /\n/, slurp("$c->{dir}/SHA256SUMS")) { $want = $1 if $l =~ /^([0-9a-f]{64})\s+\*?\Q$c->{file}\E$/ }
        $from = "$c->{dir}/SHA256SUMS";
    }
    if (!defined $want && -f "$path.sha256") {
        ($want) = slurp("$path.sha256") =~ /^([0-9a-f]{64})/;
        $from = "$path.sha256";
    }
    fail_with(3, "$path has no checksum (SHA256SUMS or $c->{file}.sha256 beside it): a package that is not Debian's is taken only with one") unless defined $want;
    my $got = file_sha($path);
    fail_with(3, "$path has sha256 $got, $from says $want: refused") unless $got eq $want;
    my $ctl = HPS::Bootstrap::Image::control_of($path);
    fail_with(3, "$path is for architecture " . ($ctl->{Architecture} // '?') . ", not $ARCH or all") unless ($ctl->{Architecture} // '') =~ /^(?:$ARCH|all)$/;
    return { name => $ctl->{Package}, version => $ctl->{Version}, arch => $ctl->{Architecture}, local => $path,
             filename => $c->{file}, sha256 => $got, size => -s $path, control => $ctl, suite => 'local' };
}

# plan(): steps 1 to 4. Returns { suites, install => [...], missing, bytes, fetch => [...] }
sub plan ($self) {
    $self->check_proxy;
    $self->check_tools;
    my (@suites, %pkgs);
    my $n = 0;
    for my $s ($self->suites) {
        my $rel = $self->release_of($s, 'a');
        my $recs = $self->index_of($s, $rel);
        push @suites, { name => $s->{name}, base => $s->{base}, date => $rel->{Date}, valid_until => $rel->{'Valid-Until'}, release_sha256 => $rel->{sha256} };
        for my $r (@$recs) { push @{ $pkgs{ $r->{name} } }, $r }
        $n += @$recs;
    }
    for my $name (keys %pkgs) {
        @{ $pkgs{$name} } = sort { HPS::Bootstrap::Image::version_cmp($b->{version}, $a->{version}) } @{ $pkgs{$name} };
    }
    my $tree = $self->{tree} or fail_with(2, 'no hps-system tree named');
    my @roots = HPS::Bootstrap::Image::list_file("$tree/bootstrap-image/packages");
    fail_with(4, "$tree/bootstrap-image/packages names no package") unless @roots;
    my ($lw, $extra) = $self->local_wanted;
    my @extra_roots;
    for my $w (@$lw, @$extra) {
        my ($name, $dir) = @$w;
        my $rec = $self->find_local($name, $dir);
        $pkgs{ $rec->{name} } = [ $rec ];    # the set the boot server holds wins over the archive
        push @extra_roots, $rec->{name} if grep { $_ eq $w } @$extra;
    }
    push @roots, grep { my $x = $_; !grep { $_ eq $x } @roots } @extra_roots;
    my $c = HPS::Bootstrap::Image::closure(\%pkgs, \@roots);
    if (@{ $c->{missing} }) {
        fail_with(3, 'the archive index lacks ' . scalar(@{ $c->{missing} }) . " package(s) the image needs; nothing was fetched:\n"
            . join("\n", map { "  $_->{name} (needed by $_->{needed_by})" } @{ $c->{missing} }));
    }
    if (@{ $c->{forbidden} }) {
        fail_with(3, 'the closure holds a package the image must not (no sshd, no ZFS): ' . join(' ', @{ $c->{forbidden} }));
    }
    my @fetch = grep { !$_->{local} } @{ $c->{install} };
    my $bytes = 0;
    $bytes += $_->{size} for @fetch;
    return { suites => \@suites, install => $c->{install}, fetch => \@fetch, bytes => $bytes, roots => \@roots,
             extra_roots => \@extra_roots, indexed => $n };
}

sub run ($self, %o) {
    my $out = $self->{out};
    make_path($out) unless -d $out;
    my $work = "$out/.sync-$self->{pid}";
    remove_tree($work);
    make_path($work) or fail_with(1, "cannot make $work: $!");
    $self->{work} = $work;
    my $r = eval { $self->_run(%o) };
    my $err = $@;
    remove_tree($work);
    die $err unless $r;
    return $r;
}

sub _run ($self, %o) {
    my $p = $self->plan;
    $self->say_(sprintf 'sync plan: %d package(s) in the closure, %d to fetch from the archive (%d bytes), %d from local sets; %d package stanzas read over %d suites',
        scalar @{ $p->{install} }, scalar @{ $p->{fetch} }, $p->{bytes}, scalar(@{ $p->{install} }) - scalar(@{ $p->{fetch} }), $p->{indexed}, scalar @{ $p->{suites} });
    if ($o{dry_run}) {
        $self->say_(sprintf '  fetch %s %s (%d bytes) from %s', $_->{name}, $_->{version}, $_->{size}, $_->{base}) for @{ $p->{fetch} };
        return { dry_run => 1, packages => scalar @{ $p->{install} }, fetch => scalar @{ $p->{fetch} }, bytes => $p->{bytes}, plan => $p };
    }
    my $stamp = strftime('%Y%m%dT%H%M%SZ', gmtime($self->{now}->()));
    my $sets = "$self->{out}/sets";
    make_path($sets);
    $stamp .= "-$self->{pid}" if -e "$sets/$stamp";    # two syncs in one second never share a name
    my $new = "$sets/$stamp.partial-$self->{pid}";
    remove_tree($new);
    make_path($new) or fail_with(1, "cannot make $new: $!");
    my $res = eval {
        # step 5: the archive's files, each against the signed index
        my @pairs;
        for my $r (@{ $p->{fetch} }) { push @pairs, [ "$r->{base}/$r->{filename}", "$new/" . basename($r->{filename}) ] }
        $self->fetch_many(\@pairs);
        for my $r (@{ $p->{fetch} }) {
            my $f = "$new/" . basename($r->{filename});
            my $size = -s $f;
            fail_with(3, "$r->{name} $r->{version}: the file is $size bytes, the signed index says $r->{size}: refused") unless defined $size && $size == $r->{size};
            my $sha = file_sha($f);
            fail_with(3, "$r->{name} $r->{version}: the file has sha256 $sha, the signed index says $r->{sha256}: refused") unless $sha eq $r->{sha256};
        }
        for my $r (grep { $_->{local} } @{ $p->{install} }) {
            copy($r->{local}, "$new/$r->{filename}") or fail_with(1, "cannot copy $r->{local}: $!");
            fail_with(3, "$r->{local} changed while it was copied") unless file_sha("$new/$r->{filename}") eq $r->{sha256};
        }
        # step 6: no index changed meanwhile
        for my $s (@{ $p->{suites} }) {
            my $again = $self->release_of({ name => $s->{name}, base => $s->{base} }, 'b');
            fail_with(3, "the index of $s->{name} changed during the sync (its Release is not the one the closure was worked out from): refused, the held set is as it was")
                unless $again->{sha256} eq $s->{release_sha256};
        }
        # a file a published image's manifest names stays
        my @kept = $self->carry_over($new);
        # step 7: the record and the swap
        my @files = sort grep { /\.deb$/ } do { opendir(my $dh, $new) or fail_with(1, "cannot read $new"); readdir $dh };
        spit("$new/SHA256SUMS", join('', map { sprintf("%s  %s\n", file_sha("$new/$_"), $_) } @files));
        my $bytes = 0;
        $bytes += -s "$new/$_" for @files;
        spit("$new/SYNC.json", JSON::PP->new->canonical->pretty->encode({
            schema => 'hps-pkgset/1', synced_at => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())), release => $self->{release},
            suites => $p->{suites}, roots => $p->{roots}, extra_roots => $p->{extra_roots}, packages => scalar(@files), bytes => $bytes,
            kept_for_published_images => \@kept,
        }));
        my $final = "$sets/$stamp";
        remove_tree($final) if -d $final;
        rename($new, $final) or fail_with(1, "cannot move $new to $final: $!");
        $self->swap($final, $stamp);
        $self->prune($sets, $stamp);
        { stamp => $stamp, packages => scalar(@files), fetched => scalar(@{ $p->{fetch} }), bytes => $bytes, dir => $final, kept => scalar @kept };
    };
    my $err = $@;
    remove_tree($new) if -d $new;
    die $err unless $res;
    return $res;
}

# carry_over($new): every file the manifests of the published images name that the new set lacks, from the set now live
sub carry_over ($self, $new) {
    my @kept;
    my $live = "$self->{out}/debs";
    for my $m (glob("$self->{out}/*/manifest.json")) {
        my $doc = eval { JSON::PP->new->decode(slurp($m)) };
        next unless ref $doc eq 'HASH' && ref $doc->{packages} eq 'ARRAY';
        for my $pk (@{ $doc->{packages} }) {
            my ($name, $ver, $arch, $sha) = @{$pk}{qw(name version arch sha256)};
            next unless defined $sha && $sha =~ /^[0-9a-f]{64}$/;
            (my $v = $ver) =~ s/^\d+://;
            my $file = "${name}_${v}_$arch.deb";
            next if -e "$new/$file";
            my $old = "$live/$file";
            if (-f $old && file_sha($old) eq $sha) {
                copy($old, "$new/$file") or fail_with(1, "cannot keep $file: $!");
                push @kept, $file;
            }
            else {
                $self->say_("warning: $file is named by the image at $m and is not in the live set: it cannot be kept");
            }
        }
    }
    my %seen;
    return grep { !$seen{$_}++ } @kept;
}

# swap: debs becomes a symlink to the new set, by one rename of a new symlink over the old name
sub swap ($self, $final, $stamp) {
    my $debs = "$self->{out}/debs";
    if (-d $debs && !-l $debs) {
        my $prev = "$self->{out}/sets/previous-$stamp";
        rename($debs, $prev) or fail_with(1, "cannot move the old $debs aside: $!");
    }
    my $tmp = "$self->{out}/.debs-link-$self->{pid}";
    unlink $tmp;
    symlink("sets/$stamp", $tmp) or fail_with(1, "cannot make the link $tmp: $!");
    rename($tmp, $debs) or do { my $e = $!; unlink $tmp; fail_with(1, "cannot switch $debs: $e") };
    return;
}

# prune: keep the live set and the two before it
sub prune ($self, $sets, $live) {
    opendir(my $dh, $sets) or return;
    my @old = sort grep { !/^\./ && $_ ne $live && -d "$sets/$_" && !/\.partial-/ } readdir $dh;
    closedir $dh;
    my @drop = @old > 2 ? @old[0 .. $#old - 2] : ();
    remove_tree("$sets/$_") for @drop;
    return;
}

1;
