package HPS::Bootstrap::Resources;
# The manifest of hps-bootstrap ips-resources: which files of <resources> a disk host's boot server container needs, as named sets
# (lib/ips-resource-sets.conf), made at call time on the boot server (docs/BOOTSTRAP.md, "Resources").
#
# Each set has a selector that is its "current" rule: it reads what the boot server already knows (the starter manifests, the pins
# the registry references, the newest layer image, the latest links, the image catalogue, the narinfo files) and never takes every
# historical copy. Every file is listed with its size, sha256 and mode; a symlink is listed as a symlink with its target.
#
# The sha256 of a file is never computed when the resource already carries it: the SHA256SUMS of a pin or a layer image, the
# manifest.json of a starter or a repository, the .sha256 of an image, the FileHash of a narinfo, the sha256 of a firmware layer in
# boot.json. A recorded sum is used while the file that records it is not older than the file it describes (images, narinfo and boot.json
# are the authority and are used as they are) and the recorded size is the size on disk. The rest is read from a cache keyed by
# path, size and mtime (<resources>/.ips-resources/sha-cache.tsv), and only what the cache lacks is hashed, at the lowest priority.
#
# Manifest (text, tab separated, one line each; paths are plain names under <resources>):
#   # hps ips-resources manifest 1
#   # set NAME files N links N dirs N bytes B
#   D  set  path
#   L  set  path  target
#   F  set  path  size  sha256  mode(0644|0755)
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use JSON::PP ();
use Digest::SHA ();
use File::Basename ();
use File::Glob ();
use HPS::FileHash ();
use HPS::Pins ();

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

# empty_with($msg): the boot server holds nothing for the set (exit 4 when the set is named; skipped with --all)
sub empty_with ($msg) { die { code => 4, msg => $msg, empty => 1 } }

# The trees create-config-lighttpd.sh aliases: only these can be fetched over HTTP.
my %SERVED   = map { $_ => 1 } qw(distros packages nixos starter bootstrap nix-cache images vendor);
my $COMP     = qr/[A-Za-z0-9_][A-Za-z0-9_.+@=,-]*/;
my $PATH_RE  = qr{\A$COMP(?:/$COMP)*\z};
my %SELECTOR = map { $_ => 1 } qw(links starter bootstrap-newest pins images nix-cache ips-image);
my $NIX32    = '0123456789abcdfghijklmnpqrsvwxyz';

# new(resources, registry, sets_file, cache_file, hasher): hasher is a test hook, a code ref (path) -> hex.
sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    return bless {
        resources  => $res,
        registry   => $o{registry},
        sets_file  => $o{sets_file} // (File::Basename::dirname(__FILE__) . '/../../../ips-resource-sets.conf'),
        cache_file => $o{cache_file} // "$res/.ips-resources/sha-cache.tsv",
        hasher     => $o{hasher},
        stats      => { recorded => 0, cached => 0, hashed => 0 },
        notes      => [],
    }, $class;
}

sub registry ($self) {
    return $self->{registry} //= do { require HPS::Registry; HPS::Registry->new };
}

# sets(): the declared sets in file order: [{name, selector, paths[], dirs[], purpose}]
sub sets ($self) {
    open(my $fh, '<', $self->{sets_file}) or fail_with(4, "cannot read $self->{sets_file}: $!");
    my (@s, %seen);
    while (my $l = <$fh>) {
        chomp $l;
        next if $l =~ /\A\s*(?:#|\z)/;
        my @f = split /\|/, $l, 5;
        fail_with(1, "$self->{sets_file}: a line that is not name|selector|paths|dirs|purpose: $l") unless @f == 5;
        my ($name, $sel, $paths, $dirs, $purpose) = @f;
        fail_with(1, "$self->{sets_file}: set name '$name' or selector '$sel' is not valid") unless $name =~ /\A[a-z][a-z0-9-]{0,31}\z/ && $SELECTOR{$sel};
        fail_with(1, "$self->{sets_file}: set $name is declared twice") if $seen{$name}++;
        push @s, { name => $name, selector => $sel, paths => [ split ' ', $paths ], dirs => [ split ' ', $dirs ], purpose => $purpose };
    }
    close $fh;
    return @s;
}

sub set_names ($self) { return map { $_->{name} } $self->sets }

# low_priority(): this process at the lowest priority for the hashing that has to be done; the priority it has.
sub low_priority ($self) {
    eval { setpriority(0, 0, 19) };
    return eval { getpriority(0, 0) };
}

#--- the sha256 of a file ------------------------------------------------------------------------------------------------------

sub _cache_load ($self) {
    return $self->{cache} if $self->{cache};
    my %c;
    if (open(my $fh, '<', $self->{cache_file})) {
        while (my $l = <$fh>) {
            chomp $l;
            my ($p, $sz, $mt, $sha) = split /\t/, $l;
            $c{"$p\t$sz\t$mt"} = $sha if defined $sha && $sha =~ /\A[0-9a-f]{64}\z/;
        }
        close $fh;
    }
    return $self->{cache} = \%c;
}

sub _cache_save ($self) {
    return unless $self->{cache_dirty};
    my $dir = File::Basename::dirname($self->{cache_file});
    unless (-d $dir || mkdir $dir) { push @{ $self->{notes} }, "the checksum cache $self->{cache_file} cannot be written: $!"; return }
    my $tmp = "$self->{cache_file}.$$.tmp";
    open(my $fh, '>', $tmp) or do { push @{ $self->{notes} }, "the checksum cache cannot be written: $!"; return };
    for my $k (sort keys %{ $self->{cache} }) {
        my ($p) = split /\t/, $k;
        next unless -e "$self->{resources}/$p";
        print {$fh} "$k\t$self->{cache}{$k}\n";
    }
    close $fh;
    rename $tmp, $self->{cache_file} or unlink $tmp;
    $self->{cache_dirty} = 0;
}

# _sha($rel, $size, $mtime, $known, $record_mtime): a recorded sum (when its record is not older than the file; an undef
# $record_mtime means the record is the authority), else the cache, else a hash of the file.
sub _sha ($self, $rel, $size, $mtime, $known, $rec_mtime) {
    if (defined $known && $known =~ /\A[0-9a-fA-F]{64}\z/ && (!defined $rec_mtime || $rec_mtime >= $mtime)) {
        $self->{stats}{recorded}++;
        return lc $known;
    }
    my $c   = $self->_cache_load;
    my $key = "$rel\t$size\t$mtime";
    if ($c->{$key}) { $self->{stats}{cached}++; return $c->{$key} }
    my $file = "$self->{resources}/$rel";
    my $hex  = $self->{hasher} ? $self->{hasher}->($file) : (HPS::FileHash::sha256($file))[0];
    fail_with(1, "$rel cannot be read for its sha256") unless defined $hex;
    $self->{stats}{hashed}++;
    $self->{cache_dirty} = 1;
    return $c->{$key} = $hex;
}

#--- entries -------------------------------------------------------------------------------------------------------------------

sub _check_path ($self, $rel) {
    fail_with(3, "$rel has a character or form the transfer does not carry (names of a-z A-Z 0-9 _ . + @ = , - and /, none starting with a dot)")
        unless $rel =~ $PATH_RE;
    my ($top) = split m{/}, $rel;
    fail_with(3, "$rel is not under a tree the web server serves ($top)") unless $SERVED{$top};
    fail_with(3, "$rel is denied by the web server (bootstrap/debs and bootstrap/sets are not served)") if $rel =~ m{\Abootstrap/(?:debs|sets)(?:/|\z)};
    return;
}

sub _emit ($self, $e) {
    my $key = "$e->{kind} $e->{path}";
    return if $self->{seen}{$key}++;
    push @{ $self->{out} }, $e;
    return;
}

# _file($set, $rel, size, known, rec_mtime): one regular file
sub _file ($self, $set, $rel, %o) {
    $self->_check_path($rel);
    my @st = lstat("$self->{resources}/$rel");
    fail_with(3, "$rel is not on this boot server (set $set)") unless @st;
    fail_with(3, "$rel is not a regular file (set $set)") unless -f _;
    fail_with(3, "$rel is $st[7] bytes on this boot server and its record says $o{size}: the record and the file disagree (set $set)")
        if defined $o{size} && $o{size} != $st[7];
    my $sha = $self->_sha($rel, $st[7], $st[9], $o{known}, $o{rec_mtime});
    $self->_emit({ kind => 'F', set => $set, path => $rel, size => $st[7], sha => $sha, mode => ($st[2] & 0111 ? '0755' : '0644') });
    return;
}

# _link($set, $rel): a symlink as a symlink, then the file it names (a link to a link is followed up to four times)
sub _link ($self, $set, $rel, $depth = 0) {
    $self->_check_path($rel);
    fail_with(3, "$rel names links more than four deep") if $depth > 4;
    my $t = readlink("$self->{resources}/$rel");
    fail_with(3, "$rel is a link that cannot be read") unless defined $t;
    fail_with(3, "$rel -> $t is not a relative target of plain names") unless $t =~ m{\A[A-Za-z0-9_.+@=,/-]+\z} && $t !~ m{\A/};
    my $d = File::Basename::dirname($rel);
    my @parts = $d eq '.' ? () : split m{/}, $d;
    for my $c (split m{/}, $t) {
        next if $c eq '' || $c eq '.';
        if ($c eq '..') { fail_with(3, "$rel -> $t climbs out of hps-resources") unless @parts; pop @parts }
        else { push @parts, $c }
    }
    my $resolved = join '/', @parts;
    $self->_emit({ kind => 'L', set => $set, path => $rel, target => $t });
    my @st = lstat("$self->{resources}/$resolved");
    fail_with(3, "$rel names $t, which is not on this boot server") unless @st;
    if (-l _) { $self->_link($set, $resolved, $depth + 1) }
    elsif (-f _) { $self->_file($set, $resolved) }
    else { fail_with(3, "$rel names $t, which is not a file") }
    return;
}

# _path_entry($set, $rel, $with_sum): a file or a link, and the .sha256 beside it when $with_sum
sub _path_entry ($self, $set, $rel, $with_sum = 0) {
    my @st = lstat("$self->{resources}/$rel");
    fail_with(3, "$rel is not on this boot server (set $set)") unless @st;
    if (-l _) { $self->_link($set, $rel) }
    elsif (-f _) { $self->_file($set, $rel) }
    else { fail_with(3, "$rel is not a file or a link (set $set)") }
    if ($with_sum && $rel !~ /\.sha256\z/ && lstat("$self->{resources}/$rel.sha256")) {
        $self->_path_entry($set, "$rel.sha256");
    }
    return;
}

# _walk($set, $dirrel, known => {path under dirrel => sha}, rec_mtime => N): every file and link under a directory, dot names left out
sub _walk ($self, $set, $dir, %o) {
    opendir(my $dh, "$self->{resources}/$dir") or fail_with(4, "$dir cannot be read: $!");
    my @n = sort grep { !/\A\./ } readdir $dh;
    closedir $dh;
    my $sub = $o{sub} // '';
    for my $n (@n) {
        my $rel = "$dir/$n";
        my $key = length $sub ? "$sub/$n" : $n;
        my @st  = lstat("$self->{resources}/$rel");
        if (-l _) { $self->_link($set, $rel) }
        elsif (-d _) { $self->_walk($set, $rel, %o, sub => $key) }
        elsif (-f _) { $self->_file($set, $rel, known => ($o{known} ? $o{known}{$key} : undef), rec_mtime => $o{rec_mtime}) }
        else { fail_with(3, "$rel is not a file, a link or a directory (set $set)") }
    }
    return;
}

sub _read ($file) {
    open(my $fh, '<', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# _sums($file): { name => sha } of a SHA256SUMS file, and its mtime
sub _sums ($file) {
    my $t = _read($file);
    return unless defined $t;
    my %s;
    for my $l (split /\n/, $t) { $s{$2} = $1 if $l =~ /\A([0-9a-f]{64})  (\S.*)\z/ }
    return (\%s, (stat $file)[9]);
}

#--- the selectors -------------------------------------------------------------------------------------------------------------

sub _sel_links ($self, $def) {
    my $set = $def->{name};
    for my $p (@{ $def->{paths} }) {
        my $glob = $p =~ /[*?\[]/;
        my @hit  = $glob ? (map { s{\A\Q$self->{resources}\E/}{}r } sort(File::Glob::bsd_glob("$self->{resources}/$p"))) : ($p);
        for my $h (@hit) {
            fail_with(3, "$h is not on this boot server (set $set)") unless lstat("$self->{resources}/$h");
            $self->_path_entry($set, $h, 1);
        }
    }
    for my $d (@{ $def->{dirs} }) {
        $self->_check_path($d);
        $self->_emit({ kind => 'D', set => $set, path => $d });
    }
    return;
}

# the layer image the boot server serves: the newest published (the rule of hps-bootstrap deploy and of debian_bootstrap_version)
sub _sel_bootstrap_newest ($self, $def) {
    my $root = "$self->{resources}/bootstrap";
    my @all;
    if (opendir(my $dh, $root)) { @all = readdir $dh; closedir $dh }
    my @v = grep { /\A[0-9a-f]{12}\z/ && -f "$root/$_/manifest.json" } @all;
    empty_with('no bootstrap image is published (hps-bootstrap build)') unless @v;
    my ($newest) = sort { (stat "$root/$b/manifest.json")[9] <=> (stat "$root/$a/manifest.json")[9] || $b cmp $a } @v;
    my ($sums, $smt) = _sums("$root/$newest/SHA256SUMS");
    push @{ $self->{notes} }, "bootstrap: image $newest, the newest of " . scalar(@v) . ' published; the others and the held debs are not delivered';
    $self->_walk($def->{name}, "bootstrap/$newest", known => $sums, rec_mtime => $smt);
    return;
}

sub _vcmp ($x, $y) {
    my @a = split /[.-]/, $x;
    my @b = split /[.-]/, $y;
    while (@a || @b) {
        my ($p, $q) = (shift(@a) // '0', shift(@b) // '0');
        my $c = ($p =~ /\A\d+\z/ && $q =~ /\A\d+\z/) ? $p <=> $q : $p cmp $q;
        return $c if $c;
    }
    return 0;
}

# a starter or a repository directory and its manifest.json: [manifest, mtime] or undef
sub _starter_manifest ($self, $kind, $os, $ver) {
    my $f = "$self->{resources}/$kind/$os/$ver/manifest.json";
    my $t = _read($f);
    return unless defined $t;
    my $m = eval { JSON::PP::decode_json($t) };
    return unless ref $m eq 'HASH' && ref $m->{files} eq 'HASH';
    return unless ($m->{schema} // '') eq ($kind eq 'starter' ? 'hps-starter/1' : 'hps-repo/1');
    return [ $m, (stat $f)[9] ];
}

sub _sel_starter ($self, $def) {
    my $set = $def->{name};
    my (%have, %named);
    my $root = "$self->{resources}/starter";
    if (opendir(my $od, $root)) {
        for my $os (sort grep { /\A[a-z][a-z0-9]{0,15}\z/ } readdir $od) {
            next unless opendir(my $vd, "$root/$os");
            for my $v (sort grep { /\A[0-9][0-9A-Za-z.-]{0,31}\z/ } readdir $vd) {
                $have{$os}{$v} = 1 if $self->_starter_manifest('starter', $os, $v);
            }
            closedir $vd;
        }
        closedir $od;
    }
    empty_with('no starter is synced on this boot server (hps-starter sync)') unless %have;
    my $reg = $self->registry;
    my @hosts = eval { $reg->host_list_all };
    fail_with(4, 'the host registry cannot be read, so the starters the hosts name are unknown: ' . ($@ =~ s/\s+\z//r)) if $@;
    for my $mac (@hosts) {
        my $id = eval { $reg->host_get($mac, 'os_id') } // '';
        $id =~ s/\s+\z//;
        $named{$1}{$2} = $mac if $id =~ /\Ax86_64:([a-z][a-z0-9]*):([0-9][0-9A-Za-z.-]*)\z/;
    }
    my @chosen;
    for my $os (sort keys %have) {
        my ($newest) = sort { _vcmp($b, $a) } keys %{ $have{$os} };
        my %v = ($newest => 'newest');
        for my $nv (keys %{ $named{$os} // {} }) {
            if ($have{$os}{$nv}) { $v{$nv} = $v{$nv} ? 'newest and named by a host' : 'named by a host' }
            else { push @{ $self->{notes} }, "starter: a host names $os $nv and no such starter is synced here" }
        }
        push @chosen, map { [ $os, $_, $v{$_} ] } sort { _vcmp($a, $b) } keys %v;
    }
    for my $c (@chosen) {
        my ($os, $ver, $why) = @$c;
        push @{ $self->{notes} }, "starter: $os $ver ($why)";
        for my $kind (qw(starter packages)) {
            my $m = $self->_starter_manifest($kind, $os, $ver);
            unless ($m) {
                push @{ $self->{notes} }, "starter: $os $ver has no " . ($kind eq 'starter' ? 'starter' : 'package repository') . " here (hps-starter sync $os)";
                next;
            }
            my ($man, $mt) = @$m;
            for my $rel (sort keys %{ $man->{files} }) {
                my $e = $man->{files}{$rel};
                $self->_file($set, "$kind/$os/$ver/$rel", size => $e->{size}, known => $e->{sha256}, rec_mtime => $mt);
            }
            $self->_file($set, "$kind/$os/$ver/manifest.json");
        }
    }
    return;
}

sub _sel_pins ($self, $def) {
    my $set  = $def->{name};
    my $res  = $self->{resources};
    my $pins = HPS::Pins->new(registry => $self->registry, resources => $res, logger => sub { });
    my $refs = eval { $pins->references };
    if (!$refs) {
        my $e = $@;
        fail_with(4, 'the pins the registry references cannot be read: ' . (ref $e && $e->can('message') ? $e->message : $e));
    }
    my @pins;
    for my $p (sort keys %$refs) {
        if ($p =~ /\A[a-z0-9][a-z0-9.-]+\z/ && -d "$res/nixos/$p" && !-l "$res/nixos/$p") { push @pins, $p }
        else { push @{ $self->{notes} }, "nixos-pins: $p is named by " . join(', ', @{ $refs->{$p} }) . ' and is not on this boot server' }
    }
    empty_with('no pin that latest, the cluster default or a host names is on this boot server (hps-pin-fetch)') unless @pins;
    for my $p (@pins) {
        push @{ $self->{notes} }, "nixos-pins: $p (" . join(', ', @{ $refs->{$p} }) . ')';
        my ($sums, $smt) = _sums("$res/nixos/$p/SHA256SUMS");
        $self->_walk($set, "nixos/$p", known => $sums, rec_mtime => $smt);
        for my $l (@{ $pins->layer_refs($p) }) {
            my $rel = $l->{path};
            fail_with(3, "pin $p: an extra initrd path that is not firmware/<file>: " . ($rel // '(none)')) unless defined $rel && !ref $rel && $rel =~ m{\Afirmware/$COMP\z};
            $self->_file($set, "nixos/$rel", size => $l->{size}, known => $l->{sha256});
        }
    }
    $self->_file($set, 'nixos/latest') if -f "$res/nixos/latest";
    return;
}

sub _sel_images ($self, $def) {
    my $set = $def->{name};
    my $dir = "$self->{resources}/images";
    opendir(my $dh, $dir) or ($!{ENOENT} ? empty_with('images holds no catalogue image (there is no images directory)') : fail_with(4, "images cannot be read: $!"));
    my @n = sort grep { /\A([a-z0-9][a-z0-9._-]{0,63})\.qcow2\z/ } readdir $dh;
    closedir $dh;
    my $n = 0;
    for my $f (@n) {
        my $base = $f =~ s/\.qcow2\z//r;
        my $t = _read("$dir/$base.sha256");
        my ($hex) = defined $t ? $t =~ /\A([0-9a-fA-F]{64})(?:\s|\z)/ : ();
        unless ($hex) { push @{ $self->{notes} }, "images: $f has no usable $base.sha256 beside it and is not delivered (workload create refuses it too)"; next }
        $self->_file($set, "images/$f", known => $hex);
        $self->_file($set, "images/$base.sha256");
        $n++;
    }
    empty_with('images holds no catalogue image (<name>.qcow2 with a <name>.sha256)') unless $n;
    return;
}

# nix32_hex($s): the hex of a Nix base-32 string (52 characters for a sha256)
sub nix32_hex ($s) {
    my $len = length $s;
    my $size = int($len * 5 / 8);
    my @h = (0) x ($size + 1);
    for my $n (0 .. $len - 1) {
        my $c = index($NIX32, substr($s, $len - $n - 1, 1));
        return if $c < 0;
        my $b = $n * 5;
        my ($i, $j) = ($b >> 3, $b & 7);
        $h[$i] |= ($c << $j) & 0xff;
        $h[$i + 1] |= $c >> (8 - $j) if $i + 1 < $size;
    }
    return unpack 'H*', pack 'C*', @h[ 0 .. $size - 1 ];
}

sub _sel_nix_cache ($self, $def) {
    my $set = $def->{name};
    my $dir = "$self->{resources}/nix-cache";
    opendir(my $dh, $dir) or ($!{ENOENT} ? empty_with('nix-cache holds no narinfo file (there is no nix-cache directory)') : fail_with(4, "nix-cache cannot be read: $!"));
    my @n = sort grep { /\A[0-9a-z]{32}\.narinfo\z/ } readdir $dh;
    closedir $dh;
    empty_with('nix-cache holds no narinfo file') unless @n;
    $self->_file($set, 'nix-cache/nix-cache-info') if -f "$dir/nix-cache-info";
    my $skipped = 0;
    for my $n (@n) {
        my $t = _read("$dir/$n") // next;
        my ($url)  = $t =~ /^URL:\s*(\S+)/m;
        my ($fh)   = $t =~ /^FileHash:\s*sha256:(\S+)/m;
        my ($fs)   = $t =~ /^FileSize:\s*([0-9]+)/m;
        my $hex    = defined $fh ? (length $fh == 64 ? lc $fh : nix32_hex($fh)) : undef;
        if (!defined $url || $url !~ m{\A$COMP(?:/$COMP)*\z} || !-f "$dir/$url") { $skipped++; next }
        $self->_file($set, "nix-cache/$n");
        $self->_file($set, "nix-cache/$url", size => $fs, known => $hex);
    }
    push @{ $self->{notes} }, "nix-cache: $skipped narinfo file(s) name a nar that is not there and are not delivered" if $skipped;
    return;
}

# the boot server's own container image archive: the one `hps-bootstrap ips-image HOST` takes with no --archive (the newest published
# hps-container-<id>.tar of packages/cnh with a readable .sha256, HPS::Bootstrap::Deploy::archives), and its .sha256. The code tarball
# hps-system-<id>.tar.gz of packages/cnh is made by the boot server at need (ips-seed) and is not part of the set.
sub _sel_ips_image ($self, $def) {
    require HPS::Bootstrap::Deploy;
    my @pub = HPS::Bootstrap::Deploy::archives({ resources => $self->{resources} });
    empty_with('no container image archive is published: packages/cnh holds no hps-container-<id>.tar with a .sha256') unless @pub;
    my ($id, $path, $sha) = @{ $pub[0] };
    push @{ $self->{notes} }, "ips-image: archive $id, the newest of " . scalar(@pub) . ' published; the others are not delivered';
    $self->_file($def->{name}, "packages/cnh/hps-container-$id.tar", known => $sha);
    $self->_file($def->{name}, "packages/cnh/hps-container-$id.tar.sha256");
    return;
}

#--- the manifest --------------------------------------------------------------------------------------------------------------

# manifest(sets => [names]): { text, sha256, size, sets => {name => {files, links, dirs, bytes}}, order, notes, stats, entries }
sub manifest ($self, %o) {
    my @defs = $self->sets;
    my %def  = map { $_->{name} => $_ } @defs;
    my %want = map { $_ => 1 } @{ $o{sets} // [] };
    for my $w (sort keys %want) {
        fail_with(2, "'$w' is not a set (" . join(', ', map { $_->{name} } @defs) . ')') unless $def{$w};
    }
    fail_with(2, 'no set named') unless %want;
    $self->low_priority;
    $self->{notes} = [];
    my (@entries, %sum, @order, @skipped);
    for my $d (grep { $want{ $_->{name} } } @defs) {
        local $self->{out}  = [];
        local $self->{seen} = {};
        my $m = '_sel_' . ($d->{selector} =~ s/-/_/gr);
        # with skip_empty (--all) a set the boot server holds nothing for is left out of the manifest and said so; a named set fails
        if ($o{skip_empty}) {
            my $nn = @{ $self->{notes} };
            eval { $self->$m($d); 1 } or do {
                my $e = $@;
                die $e unless ref $e eq 'HASH' && $e->{empty};
                splice @{ $self->{notes} }, $nn;
                push @skipped, [ $d->{name}, $e->{msg} ];
                push @{ $self->{notes} }, "$d->{name}: skipped, nothing to supply ($e->{msg})";
                next;
            };
        }
        else { $self->$m($d) }
        my @e = sort { $a->{path} cmp $b->{path} } @{ $self->{out} };
        my $s = $sum{ $d->{name} } = { files => 0, links => 0, dirs => 0, bytes => 0 };
        for my $e (@e) {
            if    ($e->{kind} eq 'F') { $s->{files}++; $s->{bytes} += $e->{size} }
            elsif ($e->{kind} eq 'L') { $s->{links}++ }
            else                      { $s->{dirs}++ }
        }
        push @order, $d->{name};
        push @entries, @e;
    }
    fail_with(4, 'the boot server holds nothing to supply for any set: ' . join('; ', map { "$_->[0]: $_->[1]" } @skipped)) unless @order;
    my $text = "# hps ips-resources manifest 1\n";
    $text .= "# set $_ files $sum{$_}{files} links $sum{$_}{links} dirs $sum{$_}{dirs} bytes $sum{$_}{bytes}\n" for @order;
    for my $e (@entries) {
        $text .= $e->{kind} eq 'F' ? join("\t", 'F', $e->{set}, $e->{path}, $e->{size}, $e->{sha}, $e->{mode}) . "\n"
              :  $e->{kind} eq 'L' ? join("\t", 'L', $e->{set}, $e->{path}, $e->{target}) . "\n"
              :                      join("\t", 'D', $e->{set}, $e->{path}) . "\n";
    }
    $self->_cache_save;
    return { text => $text, sha256 => Digest::SHA::sha256_hex($text), size => length($text), sets => \%sum, order => \@order, skipped => \@skipped,
             notes => $self->{notes}, stats => { %{ $self->{stats} } }, entries => \@entries };
}

# publish($manifest): write it under packages/ips-resources/ (served at /packages/ips-resources/), named by its sha256, by rename;
# manifests older than a day that are not this one are removed. Returns the path under <resources>.
sub publish ($self, $m) {
    my $dir = "$self->{resources}/packages/ips-resources";
    unless (-d $dir) {
        require File::Path;
        File::Path::make_path($dir);
    }
    my $name = "manifest-$m->{sha256}.tsv";
    my $tmp  = "$dir/.$name.$$.tmp";
    open(my $fh, '>', $tmp) or fail_with(1, "cannot write $dir: $!");
    print {$fh} $m->{text};
    close $fh or fail_with(1, "cannot write $dir: $!");
    chmod 0644, $tmp;
    rename $tmp, "$dir/$name" or fail_with(1, "cannot put $dir/$name in place: $!");
    if (opendir(my $dh, $dir)) {
        for my $f (grep { /\Amanifest-[0-9a-f]{64}\.tsv\z/ && $_ ne $name } readdir $dh) {
            unlink "$dir/$f" if time - (stat "$dir/$f")[9] > 86400;
        }
        closedir $dh;
    }
    return "packages/ips-resources/$name";
}

1;
