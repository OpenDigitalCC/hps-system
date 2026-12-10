package HPS::Bootstrap::ImageSet;
# hps-bootstrap image-export and image-import (docs/BOOTSTRAP.md, "A boot server that receives everything by carry-in").
#
# An inner boot server that is fed by carry-in only (hps-node carry-in, docs/CONTAINER-HOST.md "Carrying a package set") holds no
# published layer image (<resources>/bootstrap/<12 hex>/) and no boot server container archive (<resources>/packages/cnh/
# hps-container-<id>.tar and its .sha256). Both travel as ordinary package sets, which the container host's own scripts carry
# unchanged, and the code of the inner boot server puts them in place:
#
#   export (on the boot server that holds them): packages/bsl-image/<version>/  from bootstrap/<version>/
#                                                 vmlinuz initrd rootfs.squashfs packages.list SHA256SUMS
#                                                 image-manifest.json   (the image's own manifest.json: a set's manifest.json
#                                                 is the set's own record, so the image's travels under this name)
#                                               packages/ips-image/<id>/  from packages/cnh/hps-container-<id>.tar and .sha256
#   import (on the inner boot server):            the reverse, after every file is checked.
#
# The manifest.json of a set is written by HPS::CnhPublish::index_dir, the code of hps-cnh-publish --index, which keeps every name
# it is given and is refused here when it would change one. Files are hard linked where the filesystem allows and copied where it
# does not, so a set costs no space beside the image it came from.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use JSON::PP ();
use File::Copy ();
use File::Path ();
use HPS::CnhPublish ();
use HPS::Starter ();
use HPS::FileHash ();
use HPS::Bootstrap::Deploy ();

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

our $IMAGE_SET   = 'bsl-image';
our $ARCHIVE_SET = 'ips-image';
# the files of an image that its manifest.json records, and the names of the whole image
our @RECORDED = qw(vmlinuz initrd rootfs.squashfs packages.list);
our @IMAGE    = (@RECORDED, 'manifest.json', 'SHA256SUMS');
# in the set, the image's manifest.json is image-manifest.json
our $SET_MANIFEST = 'image-manifest.json';
our @SET_IMAGE    = map { $_ eq 'manifest.json' ? $SET_MANIFEST : $_ } @IMAGE;

sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    return bless { resources => $res, now => $o{now} // sub { time }, sha => {} }, $class;
}

# ---- small helpers -----------------------------------------------------------------------------------------------------------------

sub _sha ($self, $f) {
    return $self->{sha}{$f} //= do {
        my ($hex) = HPS::FileHash::sha256($f);
        fail_with(1, "cannot read $f") unless defined $hex;
        $hex;
    };
}

sub _slurp ($f) {
    open(my $fh, '<:raw', $f) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

sub _json ($f) {
    my $t = _slurp($f);
    return unless defined $t;
    my $d = eval { JSON::PP->new->decode($t) };
    return ref $d eq 'HASH' ? $d : undef;
}

# _sums($file): { name => sha256 } from a SHA256SUMS; dies (3) on a line that is not '<sha256>  <name>' and on a name twice
sub _sums ($file) {
    my $t = _slurp($file) // fail_with(3, "$file cannot be read");
    my %s;
    for my $l (split /\n/, $t) {
        $l =~ /\A([0-9a-f]{64})\s+\*?(\S+)\z/ or fail_with(3, "$file: a line that is not '<sha256>  <file>': $l");
        fail_with(3, "$file lists $2 twice") if exists $s{$2};
        $s{$2} = $1;
    }
    return \%s;
}

sub _plain ($f) { return -f $f && !-l $f }

# _same($self, $a, $b): the two paths hold the same bytes (one inode, or one size and one hash)
sub _same ($self, $a, $b) {
    my @a = stat $a;
    my @b = stat $b;
    return 0 unless @a && @b;
    return 1 if $a[0] == $b[0] && $a[1] == $b[1];
    return 0 unless $a[7] == $b[7];
    return $self->_sha($a) eq $self->_sha($b) ? 1 : 0;
}

# _place($src, $dst): a hard link where the filesystem allows, else a copy. Returns 'link' or 'copy'. $dst must not exist.
sub _place ($src, $dst) {
    return 'link' if link($src, $dst);
    File::Copy::copy($src, $dst) or fail_with(1, "cannot copy $src to $dst: $!");
    chmod 0644, $dst;
    return 'copy';
}

sub _names_in ($dir) {
    opendir(my $dh, $dir) or return;
    my @n = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh;
    return @n;
}

# the rule of a set file name: what hps-cnh-publish --index keeps as it is (HPS::CnhPublish::index_dir renames %3a and ~ to _) and
# what cnh-ips-bootstrap carries
sub _name_kept ($n) {
    return 0 if $n =~ /%3[aA]|~/;
    return $n =~ /\A[A-Za-z0-9_][A-Za-z0-9_.+-]*\z/ && $n ne 'manifest.json' && $n !~ /\.part\z/ ? 1 : 0;
}

sub _publish_error ($e) {
    return $e unless ref $e && eval { $e->isa('HPS::CnhPublish::Error') };
    my %code = (usage => 2, refused => 3, notfound => 4, failed => 1);
    return { code => $code{ $e->kind } // 1, msg => $e->message };
}

# ---- what the boot server holds ----------------------------------------------------------------------------------------------------

# published_images(): the versions under bootstrap/ that hold a manifest.json, newest first (the order of deploy)
sub published_images ($self) {
    my $root = "$self->{resources}/bootstrap";
    my @v = grep { /\A[0-9a-f]{12}\z/ && !-l "$root/$_" && -d "$root/$_" && -f "$root/$_/manifest.json" } _names_in($root);
    return sort { (stat "$root/$b/manifest.json")[9] <=> (stat "$root/$a/manifest.json")[9] || $b cmp $a } @v;
}

# archives(): [ id, path, sha256, mtime ] newest first, as ips-image reads them
sub archives ($self) {
    return HPS::Bootstrap::Deploy->new(resources => $self->{resources}, registry => 1, runner => 1)->archives;
}

# verify_image($dir, $manifest_name, $version): the problems of an image directory (the published one, or the files of a set), as a
# list of lines. Every file named in SHA256SUMS and in the manifest is read and hashed; the checker of the manifest is
# HPS::Starter's check_files.
sub verify_image ($self, $dir, $mname, $version) {
    my @bad;
    for my $n (@RECORDED, $mname, 'SHA256SUMS') {
        push @bad, "$n: missing or not a plain file" unless _plain("$dir/$n");
    }
    return @bad if @bad;
    my $sums = eval { _sums("$dir/SHA256SUMS") };
    return (ref $@ eq 'HASH' ? $@->{msg} : "$@") unless $sums;
    for my $n (@RECORDED, 'manifest.json') {
        push @bad, "SHA256SUMS does not list $n" unless exists $sums->{$n};
    }
    for my $n (sort keys %$sums) {
        push @bad, "SHA256SUMS lists $n, which is not part of an image" unless grep { $_ eq $n } @IMAGE;
    }
    return @bad if @bad;
    for my $n (@RECORDED, 'manifest.json') {
        my $f = $n eq 'manifest.json' ? "$dir/$mname" : "$dir/$n";
        push @bad, "$n: sha256 differs from SHA256SUMS" unless $self->_sha($f) eq $sums->{$n};
    }
    my $m = _json("$dir/$mname");
    if (ref $m ne 'HASH' || ref $m->{files} ne 'HASH') {
        push @bad, "$mname does not parse as a manifest of an image";
        return @bad;
    }
    push @bad, "$mname is of version " . ($m->{version} // 'none') . ", not $version" unless ($m->{version} // '') eq $version;
    for my $n (@RECORDED) {
        my $e = $m->{files}{$n};
        push @bad, "$mname records no size and sha256 for $n" unless ref $e eq 'HASH' && ($e->{size} // '') =~ /\A[0-9]+\z/ && ($e->{sha256} // '') =~ /\A[0-9a-f]{64}\z/;
    }
    return @bad if @bad;
    my $c = HPS::Starter->new(resources => $self->{resources})->check_files($dir, { map { ($_ => $m->{files}{$_}) } @RECORDED });
    push @bad, @$c;
    return @bad;
}

# sha_of_archive_record($file): the 64 hex digits an archive's .sha256 holds
sub sha_record ($file) {
    my $t = _slurp($file);
    return unless defined $t;
    my ($sha) = $t =~ /\b([0-9a-f]{64})\b/;
    return $sha;
}

# ---- export --------------------------------------------------------------------------------------------------------------------------

# export(image => VERSION, archive => ID, apply => 0|1): the two package sets. Returns { apply, sets => [ { name, version, rel, files =>
# [ [name, bytes, how] ], bytes, state } ], tokens => [ 'bsl-image:V', 'ips-image:ID' ] }. state: create (dry run), created, unchanged,
# completed. Refused (3): a source that does not verify; a set already there that differs; a name hps-cnh-publish --index would rename.
# Not found (4): no published image, no published archive.
sub export ($self, %o) {
    my $res = $self->{resources};
    fail_with(2, "--image is 12 hex digits: $o{image}") if defined $o{image} && $o{image} !~ /\A[0-9a-f]{12}\z/;
    fail_with(2, "--archive is the hex id of hps-container-<id>.tar (at most 32 digits): $o{archive}") if defined $o{archive} && $o{archive} !~ /\A[0-9a-f]{1,32}\z/;
    my @pub = $self->published_images;
    my $ver;
    if (defined $o{image}) {
        fail_with(4, "bootstrap/$o{image} is not published (hps-bootstrap build)") unless grep { $_ eq $o{image} } @pub;
        $ver = $o{image};
    }
    else {
        fail_with(4, 'no bootstrap image is published (hps-bootstrap build)') unless @pub;
        $ver = $pub[0];
    }
    my @arch = $self->archives;
    my $pick;
    if (defined $o{archive}) {
        ($pick) = grep { $_->[0] eq $o{archive} } @arch;
        fail_with(4, "hps-container-$o{archive}.tar is not published (with a .sha256) in packages/cnh") unless $pick;
    }
    else {
        fail_with(4, 'no container image archive is published: packages/cnh holds no hps-container-<id>.tar with a .sha256') unless @arch;
        $pick = $arch[0];
    }
    my ($id, $apath, $asha) = @$pick;
    fail_with(3, "the archive id $id is longer than 32 characters: it cannot be the version of a package set") if length $id > 32;

    # the sources are checked before anything is written
    my $idir = "$res/bootstrap/$ver";
    my @bad = $self->verify_image($idir, 'manifest.json', $ver);
    fail_with(3, "bootstrap/$ver does not verify:\n  " . join("\n  ", @bad)) if @bad;
    fail_with(3, "hps-container-$id.tar: sha256 differs from its .sha256") unless $self->_sha($apath) eq $asha;

    my @sets = (
        { name => $IMAGE_SET, version => $ver, files => [ map { [ $_, ($_ eq $SET_MANIFEST ? "$idir/manifest.json" : "$idir/$_") ] } @SET_IMAGE ] },
        { name => $ARCHIVE_SET, version => $id, files => [ [ "hps-container-$id.tar", $apath ], [ "hps-container-$id.tar.sha256", "$apath.sha256" ] ] },
    );
    my @out;
    for my $s (@sets) {
        for my $f (@{ $s->{files} }) {
            fail_with(3, "$s->{name}:$s->{version}: hps-cnh-publish --index would change the name $f->[0]") unless _name_kept($f->[0]);
        }
        push @out, $self->_export_set($s, $o{apply});
    }
    return { apply => ($o{apply} ? 1 : 0), sets => \@out, tokens => [ map { "$_->{name}:$_->{version}" } @out ] };
}

sub _export_set ($self, $s, $apply) {
    my $res = $self->{resources};
    my $rel = "packages/$s->{name}/$s->{version}";
    my $dir = "$res/$rel";
    my %want = map { ($_->[0] => $_->[1]) } @{ $s->{files} };
    my $bytes = 0;
    $bytes += -s $_->[1] for @{ $s->{files} };
    my $r = { name => $s->{name}, version => $s->{version}, rel => $rel, bytes => $bytes, state => 'create',
              files => [ map { [ $_->[0], -s $_->[1], 'new' ] } @{ $s->{files} } ] };
    my $have_manifest = 0;
    if (-e $dir || -l $dir) {
        fail_with(3, "$rel is not a directory") if -l $dir || !-d $dir;
        my @present = grep { $_ ne 'manifest.json' && $_ !~ /\Amanifest\.json\.tmp-/ } _names_in($dir);
        for my $n (@present) {
            fail_with(3, "$rel holds $n, which is not part of this set: the set is not replaced") unless exists $want{$n};
        }
        my $equal = 0;
        for my $f (@{ $r->{files} }) {
            my $p = "$dir/$f->[0]";
            next unless -e $p || -l $p;
            fail_with(3, "$rel/$f->[0] differs from $want{ $f->[0] }: the set is not replaced") unless _plain($p) && $self->_same($p, $want{ $f->[0] });
            $f->[2] = 'present';
            $equal++;
        }
        $have_manifest = -e "$dir/manifest.json" ? 1 : 0;
        if ($have_manifest) {
            fail_with(3, "$rel has a manifest.json but lacks a file: remove the set and export again") if $equal != @{ $r->{files} };
            my $m = _json("$dir/manifest.json");
            fail_with(3, "$rel/manifest.json is not a package set record (hps-pkgset/1): the set is not replaced")
                unless ref $m eq 'HASH' && ($m->{schema} // '') eq 'hps-pkgset/1' && ref $m->{files} eq 'HASH';
            my @recorded = sort keys %{ $m->{files} };
            fail_with(3, "$rel/manifest.json records other files than this image's: the set is not replaced") unless join("\0", @recorded) eq join("\0", sort keys %want);
            my $bad = HPS::Starter->new(resources => $res)->check_files($dir, $m->{files});
            fail_with(3, "$rel does not verify (" . join('; ', @$bad) . ')') if @$bad;
            $r->{state} = 'unchanged';
            return $r;
        }
    }
    return $r unless $apply;
    File::Path::make_path($dir) unless -d $dir;
    for my $f (@{ $r->{files} }) {
        next if $f->[2] eq 'present';
        $f->[2] = _place($want{ $f->[0] }, "$dir/$f->[0]");
    }
    my $idx = eval { HPS::CnhPublish->new(resources => $res, now => $self->{now})->index_dir("$s->{name}:$s->{version}") };
    die _publish_error($@) unless $idx;
    fail_with(3, "hps-cnh-publish --index changed the names " . join(', ', map { "$_->[0] to $_->[1]" } @{ $idx->{renamed} })) if @{ $idx->{renamed} };
    $r->{state} = $r->{state} eq 'create' && grep({ $_->[2] eq 'present' } @{ $r->{files} }) ? 'completed' : 'created';
    return $r;
}

# ---- import --------------------------------------------------------------------------------------------------------------------------

# _read_set($name, $version): the verified files of the set packages/<name>/<version>, or the problems. Returns (\%files, \@problems).
sub _verify_set ($self, $name, $version) {
    my $res = $self->{resources};
    my $rel = "packages/$name/$version";
    my $dir = "$res/$rel";
    my @bad;
    my $m = _plain("$dir/manifest.json") ? _json("$dir/manifest.json") : undef;
    return (undef, ["$rel has no manifest.json (hps-node carry-in lists it last: the set is not complete)"]) unless $m;
    return (undef, ["$rel/manifest.json is not an hps-pkgset/1 record"]) unless ($m->{schema} // '') eq 'hps-pkgset/1' && ref $m->{files} eq 'HASH' && %{ $m->{files} };
    push @bad, "$rel/manifest.json is of the set " . ($m->{name} // 'none') . ':' . ($m->{version} // 'none') . ", not $name:$version"
        unless ($m->{name} // '') eq $name && ($m->{version} // '') eq $version;
    my @recorded = sort keys %{ $m->{files} };
    for my $n (@recorded) {
        my $e = $m->{files}{$n};
        push @bad, "$rel: the record of $n has no size and sha256" unless ref $e eq 'HASH' && ($e->{size} // '') =~ /\A[0-9]+\z/ && ($e->{sha256} // '') =~ /\A[0-9a-f]{64}\z/;
        push @bad, "$rel: $n is a symlink or not a plain file" unless _plain("$dir/$n");
    }
    for my $n (_names_in($dir)) {
        next if $n eq 'manifest.json';
        push @bad, "$rel holds $n, which its manifest.json does not record" unless exists $m->{files}{$n};
    }
    return (undef, \@bad) if @bad;
    my $c = HPS::Starter->new(resources => $res)->check_files($dir, $m->{files});
    return (undef, [ map { "$rel: $_" } @$c ]) if @$c;
    my $want = $name eq $IMAGE_SET ? [ sort @SET_IMAGE ] : [ sort "hps-container-$version.tar", "hps-container-$version.tar.sha256" ];
    push @bad, "$rel records " . join(' ', @recorded) . ", not " . join(' ', @$want) if join("\0", @recorded) ne join("\0", @$want);
    return (undef, \@bad) if @bad;
    if ($name eq $IMAGE_SET) {
        push @bad, map { "$rel: $_" } $self->verify_image($dir, $SET_MANIFEST, $version);
    }
    else {
        my $sha = sha_record("$dir/hps-container-$version.tar.sha256");
        push @bad, "$rel/hps-container-$version.tar.sha256 holds no sha256" unless defined $sha;
        push @bad, "$rel/hps-container-$version.tar: sha256 differs from its .sha256" if defined $sha && $self->_sha("$dir/hps-container-$version.tar") ne $sha;
    }
    return (undef, \@bad) if @bad;
    return ({ %{ $m->{files} } }, []);
}

# import(apply => 0|1): the sets packages/bsl-image/* and packages/ips-image/*, verified, then put in place. Returns { apply, items => [ {
# kind => image|archive, path, source, files => [..], bytes, state } ] }. state: place (dry run), placed, unchanged, completed. Refused
# (3): a set that does not verify (nothing is placed then), a version already in place whose content differs. Not found (4): no set.
sub import_sets ($self, %o) {
    my $res = $self->{resources};
    my (@img, @arc);
    for my $pair ([ $IMAGE_SET, \@img, qr/\A[0-9a-f]{12}\z/ ], [ $ARCHIVE_SET, \@arc, qr/\A[0-9a-f]{1,32}\z/ ]) {
        my ($name, $list, $re) = @$pair;
        my $base = "$res/packages/$name";
        for my $v (_names_in($base)) {
            next if !-d "$base/$v" || -l "$base/$v";
            push @$list, $v;
        }
        my @odd = grep { $_ !~ $re } @$list;
        fail_with(3, "packages/$name/$odd[0] is not a " . ($name eq $IMAGE_SET ? '12 hex digit image version' : 'hex archive id (at most 32 digits)')) if @odd;
    }
    fail_with(4, 'no package set packages/bsl-image/* or packages/ips-image/* is held (hps-node carry-in --package bsl-image:VERSION ...)') unless @img || @arc;
    my @problems;
    for my $pair ((map { [ $IMAGE_SET, $_ ] } @img), (map { [ $ARCHIVE_SET, $_ ] } @arc)) {
        my (undef, $bad) = $self->_verify_set(@$pair);
        push @problems, @$bad;
    }
    fail_with(3, "a package set does not verify, and nothing is placed:\n  " . join("\n  ", @problems)) if @problems;
    # every refusal first (what is in place and differs), then the placing: a refusal leaves nothing placed
    my @items;
    push @items, $self->_import_image($_, 0) for @img;
    push @items, $self->_import_archive($_, 0) for @arc;
    return { apply => 0, items => \@items } unless $o{apply};
    @items = ();
    push @items, $self->_import_image($_, 1) for @img;
    push @items, $self->_import_archive($_, 1) for @arc;
    return { apply => 1, items => \@items };
}

sub _import_image ($self, $ver, $apply) {
    my $res = $self->{resources};
    my $src = "$res/packages/$IMAGE_SET/$ver";
    my $root = "$res/bootstrap";
    my $dst = "$root/$ver";
    my %map = map { ($_ => ($_ eq $SET_MANIFEST ? 'manifest.json' : $_)) } @SET_IMAGE;    # set name => image name
    my $bytes = 0;
    $bytes += -s "$src/$_" for @SET_IMAGE;
    my $r = { kind => 'image', path => "bootstrap/$ver/", source => "packages/$IMAGE_SET/$ver", files => [ map { [ $map{$_}, -s "$src/$_" ] } @SET_IMAGE ], bytes => $bytes, state => 'place' };
    if (-e $dst || -l $dst) {
        fail_with(3, "bootstrap/$ver exists and is not a directory") if -l $dst || !-d $dst;
        my %have = map { ($_ => 1) } _names_in($dst);
        for my $n (sort keys %have) {
            fail_with(3, "bootstrap/$ver holds $n, which the image in packages/$IMAGE_SET/$ver does not: version $ver is in place with other content and is not replaced")
                unless grep { $_ eq $n } @IMAGE;
        }
        for my $s (@SET_IMAGE) {
            my $n = $map{$s};
            fail_with(3, "bootstrap/$ver lacks $n: version $ver is in place incompletely and is not replaced") unless $have{$n};
            fail_with(3, "bootstrap/$ver/$n differs from packages/$IMAGE_SET/$ver/$s: version $ver is in place with other content and is not replaced")
                unless _plain("$dst/$n") && $self->_same("$dst/$n", "$src/$s");
        }
        $r->{state} = 'unchanged';
        return $r;
    }
    return $r unless $apply;
    File::Path::make_path($root) unless -d $root;
    my $tmp = "$root/.import-$ver-$$";
    File::Path::remove_tree($tmp) if -e $tmp;
    mkdir $tmp or fail_with(1, "cannot make $tmp: $!");
    my $copied = 0;
    my $ok = eval {
        for my $s (@SET_IMAGE) {
            $copied++ if _place("$src/$s", "$tmp/$map{$s}") eq 'copy';
        }
        if ($copied) {
            # a copy is read back: SHA256SUMS of the image is the check
            my $sums = _sums("$tmp/SHA256SUMS");
            for my $n (sort keys %$sums) {
                my ($hex) = HPS::FileHash::sha256("$tmp/$n");
                die { code => 1, msg => "the copy of $n differs from SHA256SUMS" } unless defined $hex && $hex eq $sums->{$n};
            }
        }
        rename($tmp, $dst) or die { code => 3, msg => "bootstrap/$ver could not be put in place ($!): another one appeared, or the directory cannot be written" };
        1;
    };
    my $err = $@;
    if (!$ok) {
        File::Path::remove_tree($tmp);
        die $err;
    }
    $r->{state} = 'placed';
    return $r;
}

sub _import_archive ($self, $id, $apply) {
    my $res = $self->{resources};
    my $src = "$res/packages/$ARCHIVE_SET/$id";
    my $out = "$res/packages/cnh";
    my $tar = "hps-container-$id.tar";
    my $sum = "$tar.sha256";
    my $r = { kind => 'archive', path => "packages/cnh/$tar", source => "packages/$ARCHIVE_SET/$id", files => [ [ $tar, -s "$src/$tar" ], [ $sum, -s "$src/$sum" ] ], bytes => (-s "$src/$tar") + (-s "$src/$sum"), state => 'place' };
    my @todo = ($tar, $sum);
    my $have = 0;
    for my $n ($tar, $sum) {
        next unless -e "$out/$n" || -l "$out/$n";
        fail_with(3, "packages/cnh/$n differs from packages/$ARCHIVE_SET/$id/$n: archive $id is in place with other content and is not replaced")
            unless _plain("$out/$n") && $self->_same("$out/$n", "$src/$n");
        $have++;
        @todo = grep { $_ ne $n } @todo;
    }
    if (!@todo) { $r->{state} = 'unchanged'; return $r }
    fail_with(3, "packages/cnh holds $sum but not $tar") if $have && $todo[0] eq $tar;
    $r->{state} = 'completed' if $have;
    return $r unless $apply;
    File::Path::make_path($out) unless -d $out;
    for my $n (@todo) {
        my $tmp = "$out/.import-$n.$$";
        unlink $tmp;
        _place("$src/$n", $tmp);
        rename($tmp, "$out/$n") or do { unlink $tmp; fail_with(1, "cannot put packages/cnh/$n in place: $!") };
    }
    $r->{state} = $have ? 'completed' : 'placed';
    return $r;
}

1;
