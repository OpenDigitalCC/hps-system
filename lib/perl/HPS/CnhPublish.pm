package HPS::CnhPublish;
# Publish what a container host (CNH) needs to run a cluster IPS: a tarball of
# the hps-system tree and a manifest of the files to copy (the hps-system
# tarball, the NixOS pins the inner IPS will serve, packages such as the
# ctrl-exec tarball). The CNH fetches them with cnh-ips-bootstrap over the
# outer IPS's existing HTTP (docs/CONTAINER-HOST.md).
#
# Everything is written under <resources>/packages/cnh/, which lighttpd serves
# as /packages/cnh/:
#
#   hps-system-<sha16>.tar.gz     the tree, reproducible (sorted, mtime 0,
#                                 owner 0, gzip -n), .git, tmp/ and log/ left out
#   manifest-<sha256>.json        the manifest; <sha256> is the hash of the file
#   latest                        the sha256 of the newest manifest
#
# Manifest (schema hps-cnh-manifest/1, canonical JSON):
#   {"schema": "hps-cnh-manifest/1", "created_at": "<UTC>",
#    "source": {"hps_system_commit": "<rev or unknown>", "pins": [...]},
#    "files": [{"path", "url", "sha256", "size"}, ...]}
#   path: where the file goes under /var/lib/hps-ips on the CNH
#         (hps-system.tar.gz, srv/hps-resources/nixos/..., srv/hps-resources/packages/...,
#         srv/hps-resources/starter/<os>/<version>/...)
#   url:  its path under the IPS base URL (packages/..., nixos/...)
#
# A starter (--starter <os>/<version>, docs/STARTER.md "A nested IPS with no upstream") adds
# the parent's synced starter and its package repository, the two sets hps-starter verify
# checks: starter/<os>/<version>/ and packages/<os>/<version>/, each as the files its own
# manifest.json records plus manifest.json itself (listed last, as sync writes it last). The
# sets must verify clean on the parent first. The manifest is unchanged without it.
#
# A code-only manifest (publish_code_only, hps-cnh-publish --code-only) lists the tarball alone: no pin
# or starter; with --with-ctrl-exec it also lists the ctrl-exec tarball, with --package the files of
# each package set (below) and with --image the two files of a catalogue image (image_entries, verified). cnh-ips-bootstrap
# takes it as it is and leaves every file on the CNH it does not list (hps-node carry-in,
# docs/CONTAINER-HOST.md "Carrying new code to an inner boot server").
#
# A package set (--package NAME:VERSION or packages/<name>/<version>, a directory) is carried as the files its manifest.json
# records, then manifest.json itself (listed last, as for a starter set): a plain directory of .deb files that
# index_dir (hps-cnh-publish --index) described. The manifest is the record the starter package repositories
# use (a `files` map of name => {size, sha256}, read with HPS::Starter's check_files), schema hps-pkgset/1.
# The set must verify on this IPS before it is listed. Only names cnh-ips-bootstrap's path rule takes are
# carried (a-z A-Z 0-9 _ . + -): a file named with another character (a percent sign other than %3a) is refused with the reason; %3a and a tilde are made _ by --index.
#
# Every pin is verified with HPS::Pins before it is listed (a pin that fails
# verification is refused); symlinks inside a pin are refused. The firmware
# layers a pin's boot.json names (nixos/firmware/<file>, shared by pins) are
# listed with it, once per manifest.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use Digest::SHA ();
use File::Find ();
use File::Path ();
use POSIX qw(strftime);
use Time::HiRes ();
use HPS::FileHash ();
use HPS::Pins;
use HPS::Starter ();
use HPS::Event ();

package HPS::CnhPublish::Error {
    # kind: usage (2), refused (3), notfound (4), failed (1)
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

our $SCHEMA = 'hps-cnh-manifest/1';
my $PIN_RE  = qr/^[a-z0-9][a-z0-9.-]+\z/;
# The dispatcher tarball, and the API plugins (ctrl-exec-cli): hps-run sends
# every node call through the CLI, so without it an inner IPS runs no node
# script (IPS-31 #1, 2026-11-11).
my @DEFAULT_PACKAGES = ('packages/ctrl-exec/ctrl-exec-latest.tar.gz', 'packages/ctrl-exec/ctrl-exec-api-plugins-latest.deb');

sub new ($class, %opt) {
    my $self = {
        resources => $opt{resources} // $ENV{HPS_RESOURCES}
            // (($ENV{HPS_BASE} // '/srv') . '/hps-resources'),
        system    => $opt{system} // $ENV{HPS_SYSTEM_BASE} // '/srv/hps-system',
        now       => $opt{now} // sub { time },
        pins      => $opt{pins},
        registry  => $opt{registry},
        tar       => $opt{tar} // 'tar',
        logger    => $opt{logger} // \&_default_logger,
    };
    return bless $self, $class;
}

sub _fail ($kind, $msg) { die HPS::CnhPublish::Error->new($kind, $msg) }

sub out_dir ($self) { return "$self->{resources}/packages/cnh" }

sub _pins ($self) {
    $self->{pins} //= HPS::Pins->new(resources => $self->{resources},
        ($self->{registry} ? (registry => $self->{registry}) : ()));
    return $self->{pins};
}

# _sha256_file($file): the hex digest of a read whose byte count matched the
# file's size (HPS::FileHash repeats a short read once, with a warning); dies
# when the file cannot be read or the short read persists.
sub _sha256_file ($file) {
    my ($hex) = HPS::FileHash::sha256($file);
    die "cannot read $file: $!\n" unless defined $hex;
    return $hex;
}

sub _entry ($path, $url, $file) {
    return { path => $path, url => $url, sha256 => _sha256_file($file), size => -s $file };
}

# _check_rel($rel): a plain relative path, no '.', '..' or empty component.
sub _check_rel ($rel) {
    return 0 unless defined $rel && $rel =~ m{^[A-Za-z0-9_][A-Za-z0-9_.+/-]*\z};
    return 0 if $rel =~ m{//} || $rel =~ m{/\z};
    for my $seg (split m{/}, $rel) {
        return 0 if $seg eq '.' || $seg eq '..';
    }
    return 1;
}

# pin_entries($pin): manifest entries for every regular file of nixos/<pin>/,
# sorted by path. The pin must verify.
sub pin_entries ($self, $pin) {
    _fail('usage', "pin '" . ($pin // '') . "' must match ^[a-z0-9][a-z0-9.-]+\$")
        unless defined $pin && $pin =~ $PIN_RE;
    my $dir = "$self->{resources}/nixos/$pin";
    _fail('notfound', "Pin $pin does not exist under $self->{resources}/nixos") unless -d $dir;
    my $v = $self->_pins->verify_pin($pin);
    unless ($v->{ok}) {
        my $why = join('; ', map { "$_->{file}: $_->{reason}" } @{ $v->{failures} });
        _fail('refused', "Pin $pin does not verify ($why)");
    }
    my @files;
    File::Find::find({ no_chdir => 1, wanted => sub {
        my $f = $File::Find::name;
        return if $f eq $dir;
        _fail('refused', "Pin $pin holds a symlink: $f") if -l $f;
        push @files, $f if -f $f;
    } }, $dir);
    my @e;
    for my $f (sort @files) {
        my $rel = substr($f, length($dir) + 1);
        _fail('refused', "Pin $pin holds a file with an unusable name: $rel") unless _check_rel($rel);
        push @e, _entry("srv/hps-resources/nixos/$pin/$rel", "nixos/$pin/$rel", $f);
    }
    _fail('refused', "Pin $pin holds no files") unless @e;
    # Shared firmware layers (verified above with the pin).
    my %layer;
    for my $ref (@{ $self->_pins->layer_refs($pin) }) {
        my $rel = $ref->{path};
        next if $layer{$rel}++;
        my $f = "$self->{resources}/nixos/$rel";
        _fail('refused', "Pin $pin names firmware layer $rel, which is a symlink") if -l $f;
        push @e, _entry("srv/hps-resources/nixos/$rel", "nixos/$rel", $f);
    }
    return @e;
}

# package_entry($rel): one file under <resources>/packages/.
sub package_entry ($self, $rel) {
    _fail('usage', "package '" . ($rel // '') . "' must be a plain path under packages/")
        unless _check_rel($rel) && $rel =~ m{^packages/[^/]};
    _fail('refused', "package $rel is under packages/cnh/ (this tool's own output)") if $rel =~ m{^packages/cnh/};
    my $f = "$self->{resources}/$rel";
    # A "latest" link (ctrl-exec-latest.tar.gz -> ctrl-exec-0.14.7.tar.gz) is
    # published under the link's name with the target's content: the inner
    # IPS reads the link name. Only a link to a plain file name in the same
    # directory is accepted (lab 2026-11-11: the default package was refused).
    if (-l $f) {
        my $t   = readlink($f);
        my $dir = $f =~ s{/[^/]+\z}{}r;
        _fail('refused', "package $rel is a symlink to something other than a file beside it")
            unless defined $t && $t =~ m{^[A-Za-z0-9_][A-Za-z0-9_.+-]*\z} && !-l "$dir/$t" && -f "$dir/$t";
    }
    _fail('notfound', "package $rel not found under $self->{resources}") unless -f $f;
    return _entry("srv/hps-resources/$rel", $rel, $f);
}

# _set_rel($rel): ($name, $version) when $rel is packages/<name>/<version> of a package set, else empty.
sub _set_rel ($rel) {
    return unless defined $rel && $rel =~ m{\Apackages/([a-z][a-z0-9-]{0,31})/([0-9A-Za-z][0-9A-Za-z._+-]{0,31})\z};
    return if $1 eq 'cnh';
    return ($1, $2);
}

# package_arg($arg): the packages/NAME/VERSION path of a package set argument. A set is given as that path (direct use) or as
# NAME:VERSION (debian-bsl:13.7), the form the operator API takes: its argument filter allows no "/" except in an IPv4 CIDR.
# Both are held to the one pattern of _set_rel for NAME and VERSION; a NAME:VERSION that does not match it is a usage error. Any other
# argument (a plain file under packages/) is returned as it is.
sub package_arg ($arg) {
    return $arg unless defined $arg;
    if ($arg =~ /\A([^:\/]*):([^:\/]*)\z/) {
        my $rel = "packages/$1/$2";
        _fail('usage', "package set '" . ($arg =~ s/[^A-Za-z0-9._+:-]/?/gr) . "' must be NAME:VERSION (NAME a-z 0-9 -, VERSION 0-9 A-Z a-z . _ + -) or packages/NAME/VERSION")
            unless _set_rel($rel);
        return $rel;
    }
    _fail('usage', "package '" . ($arg =~ s/[^A-Za-z0-9._+:\/-]/?/gr) . "' has a ':' that is not NAME:VERSION") if $arg =~ /:/;
    return $arg;
}

# package_entries($rel): the manifest entries of one --package argument: a file under packages/ is one
# entry (package_entry); a directory packages/<name>/<version> is a package set (set_entries).
sub package_entries ($self, $rel) {
    $rel = package_arg($rel);
    return $self->set_entries($rel) if defined $rel && _check_rel($rel) && -d "$self->{resources}/$rel" && !-l "$self->{resources}/$rel";
    return $self->package_entry($rel);
}

# set_entries($rel): the files of the package set <resources>/<rel>, each verified against its manifest.json
# (size and sha256), then manifest.json. Refused: no manifest.json, a manifest that is not hps-pkgset/1, a
# file that is missing or differs, a symlink, a name the carry-in's path rule does not take.
sub set_entries ($self, $rel) {
    my ($name, $ver) = _set_rel($rel);
    _fail('usage', "package set '" . ($rel // '') . "' must be packages/<name>/<version> (name a-z 0-9 -, version 0-9 A-Z a-z . _ + -)")
        unless defined $name;
    my $dir = "$self->{resources}/$rel";
    my $mf  = "$dir/manifest.json";
    _fail('refused', "package set $rel has no manifest.json: run hps-cnh-publish --index $rel first") unless -f $mf && !-l $mf;
    my $m = eval { JSON::PP::decode_json(do { open(my $h, '<:raw', $mf) or die "$!\n"; local $/; <$h> }) };
    _fail('refused', "package set $rel: manifest.json is not valid JSON") unless ref $m eq 'HASH';
    _fail('refused', "package set $rel: manifest.json is not an hps-pkgset/1 record") unless ($m->{schema} // '') eq 'hps-pkgset/1' && ref $m->{files} eq 'HASH' && %{ $m->{files} };
    for my $n (sort keys %{ $m->{files} }) {
        _fail('refused', "package set $rel records a file with a name the carry-in cannot take: $n") unless _set_file_name_ok($n);
        my $e = $m->{files}{$n};
        _fail('refused', "package set $rel: the record of $n has no size and sha256") unless ref $e eq 'HASH' && defined $e->{size} && $e->{size} =~ /\A[0-9]+\z/ && ($e->{sha256} // '') =~ /\A[0-9a-f]{64}\z/;
        _fail('refused', "package set $rel: $n is a symlink") if -l "$dir/$n";
    }
    my $bad = HPS::Starter->new(resources => $self->{resources})->check_files($dir, $m->{files});
    _fail('refused', "package set $rel does not verify (" . join('; ', @$bad) . ')') if @$bad;
    return map { _entry("srv/hps-resources/$rel/$_", "$rel/$_", "$dir/$_") } ((sort keys %{ $m->{files} }), 'manifest.json');
}

# What cnh-ips-bootstrap's path rule takes of a file name: [A-Za-z0-9_][A-Za-z0-9_.+-]*, not manifest.json
# (that one closes the set), no .part.
sub _set_file_name_ok ($n) {
    return $n =~ /\A[A-Za-z0-9_][A-Za-z0-9_.+-]*\z/ && $n ne 'manifest.json' && $n !~ /\.part\z/ ? 1 : 0;
}

# index_dir($dir): describe the plain directory of .deb files <resources>/packages/<name>/<version> as a package
# set: write its manifest.json (hps-pkgset/1: name, version, created_at, files => {name => {size, sha256}}).
# A file name is made clean first: an encoded epoch (%3a, as apt-get --download-only names it, which breaks apt's
# handling of a local file) and a tilde (a stable-update version such as 3.83-2~deb13u1; apt reads the version from inside the
# package, not from the file name, and cnh-ips-bootstrap's path rule has no tilde) each become "_". It verifies nothing but names, sizes and hashes. Refused: not under
# <resources>/packages/<name>/<version>, a subdirectory, a symlink, a name cnh-ips-bootstrap cannot carry (a
# character outside a-z A-Z 0-9 _ . + - after the renames), two files with one clean name (the whole index is refused), an empty directory. Returns
# {dir, files, bytes, renamed => [[old, new]], manifest}.
sub index_dir ($self, $arg) {
    _fail('usage', 'a package set directory is required') unless defined $arg && length $arg;
    my $res = $self->{resources};
    (my $rel = package_arg($arg)) =~ s{\A\Q$res\E/}{};
    $rel =~ s{/\z}{};
    my ($name, $ver) = _set_rel($rel);
    _fail('usage', "'$arg' must be NAME:VERSION, packages/<name>/<version> or <resources>/packages/<name>/<version>") unless defined $name;
    my $dir = "$res/$rel";
    _fail('notfound', "package set directory $rel not found under $res") unless -d $dir && !-l $dir;
    opendir(my $dh, $dir) or _fail('failed', "$dir: $!");
    my @names = sort grep { $_ ne '.' && $_ ne '..' && $_ ne 'manifest.json' && $_ !~ /\Amanifest\.json\.tmp-/ } readdir $dh;
    closedir $dh;
    _fail('refused', "package set $rel holds no files") unless @names;
    my (%clean, @renamed);
    for my $n (@names) {
        _fail('refused', "package set $rel holds a symlink or a directory: $n") if -l "$dir/$n" || !-f "$dir/$n";
        (my $c = $n) =~ s/%3[aA]|~/_/g;
        _fail('refused', "package set $rel: '$n' has a name the carry-in cannot take (only a-z A-Z 0-9 _ . + - are carried, after %3a and ~ are made _): rename the file or leave the package out")
            unless _set_file_name_ok($c);
        _fail('refused', "package set $rel: '$n' and '$clean{$c}' have the same name once cleaned ($c)") if exists $clean{$c};
        $clean{$c} = $n;
    }
    for my $c (sort keys %clean) {
        my $n = $clean{$c};
        next if $n eq $c;
        rename("$dir/$n", "$dir/$c") or _fail('failed', "rename $dir/$n: $!");
        push @renamed, [ $n, $c ];
    }
    my (%files, $bytes);
    for my $c (sort keys %clean) {
        my $f = "$dir/$c";
        $files{$c} = { size => (-s $f) + 0, sha256 => _sha256_file($f) };
        $bytes += -s $f;
    }
    my $doc = { schema => 'hps-pkgset/1', name => $name, version => $ver,
                created_at => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())), files => \%files };
    _write_atomic("$dir/manifest.json", JSON::PP->new->canonical->pretty->encode($doc));
    return { dir => $dir, rel => $rel, files => scalar(keys %files), bytes => $bytes, renamed => \@renamed, manifest => "$dir/manifest.json" };
}

# starter_entries($spec): manifest entries for the synced starter and the package
# repository of "<os>/<version>" (the sets hps-starter verify checks). Both must be
# synced and verify clean, as HPS::Starter->verify reads them. For each set: every file
# its manifest.json records, then manifest.json itself last (it is the record that the
# set is complete). A symlink, an unusable name or a recorded file that is not there is
# refused. Files in the directory the manifest does not record are not carried.
sub starter_entries ($self, $spec) {
    _fail('usage', "starter '" . ($spec // '') . "' must be <os>/<version>, for example nixos/26.05")
        unless defined $spec && $spec =~ m{\A([a-z][a-z0-9]{0,15})/([0-9][0-9A-Za-z.-]{0,31})\z};
    my ($os, $ver) = ($1, $2);
    my $st = HPS::Starter->new(resources => $self->{resources});
    my $rows = eval { $st->verify($os, $ver) };
    unless ($rows) {
        my $e = $@;
        my ($kind, $msg) = ref $e && $e->can('kind') ? ($e->kind, $e->message) : ('failed', "$e");
        _fail($kind eq 'notfound' ? 'notfound' : 'refused', "starter $spec: hps-starter verify: $msg");
    }
    my %have = map { $_->{kind} => $_ } @$rows;
    for my $k (qw(starter repository)) {
        _fail('refused', "starter $spec: the $k is not synced on this IPS (hps-starter list); a nested IPS needs both") unless $have{$k};
    }
    my @e;
    for my $k (qw(starter repository)) {
        my $row = $have{$k};
        _fail('refused', "starter $spec: the $k does not verify (" . join('; ', @{ $row->{bad} }) . ')') if @{ $row->{bad} };
        my $sub = $k eq 'starter' ? 'starter' : 'packages';
        my $dir = "$self->{resources}/$sub/$os/$ver";
        my $m   = $st->read_manifest($dir);
        for my $rel ((sort keys %{ $m->{files} }), 'manifest.json') {
            _fail('refused', "starter $spec: the $k records a file with an unusable name: $rel") unless _check_rel($rel);
            my $f = "$dir/$rel";
            _fail('refused', "starter $spec: $sub/$os/$ver/$rel is a symlink") if -l $f;
            _fail('refused', "starter $spec: $sub/$os/$ver/$rel is not a regular file") unless -f $f;
            push @e, _entry("srv/hps-resources/$sub/$os/$ver/$rel", "$sub/$os/$ver/$rel", $f);
        }
    }
    return @e;
}

# image_entries($name): a catalogue image (<resources>/images/<name>.qcow2 and
# its .sha256), so an inner IPS can run disk-boot workloads (scale test probes,
# 2026-11-12). The image itself must not be a symlink.
#
# With verify => 1 (the code-only form) the real sha256 of the image must equal the one its .sha256 file records (the
# first 64-hex word of the file, as HPS::Workload reads it), else it is refused (3) naming the .qcow2 file.
sub image_entries ($self, $name, %o) {
    _fail('usage', "image '" . ($name // '') . "' must match ^[a-z0-9][a-z0-9._-]{0,63}\$")
        unless defined $name && $name =~ /\A[a-z0-9][a-z0-9._-]{0,63}\z/ && $name !~ /\.\./;
    my @e;
    for my $ext (qw(qcow2 sha256)) {
        my $rel = "images/$name.$ext";
        my $f   = "$self->{resources}/$rel";
        _fail('refused', "image file $rel is a symlink") if -l $f;
        _fail('notfound', "image file $rel not found under $self->{resources}") unless -f $f;
        push @e, _entry("srv/hps-resources/$rel", $rel, $f);
    }
    if ($o{verify}) {
        my $sum = "$self->{resources}/images/$name.sha256";
        open(my $fh, '<', $sum) or _fail('failed', "cannot read images/$name.sha256: $!");
        my $line = <$fh> // '';
        close $fh;
        my ($hex) = $line =~ /^([0-9a-fA-F]{64})(?:\s|\z)/;
        _fail('refused', "image file images/$name.sha256 does not start with a 64-hex sha256") unless defined $hex;
        _fail('refused', "image file images/$name.qcow2 has sha256 " . substr($e[0]{sha256}, 0, 16) . ", images/$name.sha256 records " . substr(lc $hex, 0, 16))
            unless lc $hex eq $e[0]{sha256};
    }
    return @e;
}

# _image_files(@name): the entries of the --image arguments of a code-only publish, each verified (image_entries,
# verify => 1), with the name it came from: [{name => NAME, entries => [..]}]; a repeated name is refused.
sub _image_files ($self, @names) {
    my (%seen, @out);
    for my $n (@names) {
        _fail('usage', "image " . ($n // '') . " given twice") if defined $n && $seen{$n}++;
        push @out, { name => $n, entries => [ $self->image_entries($n, verify => 1) ] };
    }
    return @out;
}

sub _commit ($self) {
    my $sys = $self->{system};
    return 'unknown' unless -e "$sys/.git";
    my $pid = open(my $fh, '-|') // return 'unknown';
    if ($pid == 0) {
        open(STDERR, '>', '/dev/null');
        exec('git', '-C', $sys, 'rev-parse', 'HEAD') or POSIX::_exit(127);
    }
    my $rev = <$fh>;
    close $fh;
    return 'unknown' unless defined $rev && $rev =~ /^([0-9a-f]{40})\s*$/;
    return $1;
}

# system_tarball(out => DIR): write hps-system-<sha16>.tar.gz (into out_dir, or DIR); returns its entry. The one function that makes the id of the code
# (hps-cnh-publish, carry-publish and carry-in, the cnh manifests, the warm loop, ips-seed --code, the id compared by ips-status): it leaves out
# .git, tmp, log, editor swap files and the marker .hps-cnh-tarball-sha256, so that a carried tree, the same tree running and the tree packed
# again have the same id.
sub system_tarball ($self, %o) {
    my $sys = $self->{system};
    _fail('notfound', "hps-system tree $sys has no scripts/run-hps.sh") unless -f "$sys/scripts/run-hps.sh";
    my $out = $o{out} // $self->out_dir;
    File::Path::make_path($out);
    my $tmp = "$out/.hps-system.tar.gz.tmp-$$";
    unlink $tmp;
    my @cmd = ($self->{tar}, '--sort=name', '--mtime=@0', '--owner=0', '--group=0', '--numeric-owner',
        '--anchored', '--exclude=./.git', '--exclude=./tmp', '--exclude=./log',
        # the marker that carry and seed write into an unpacked tree (the id of the tarball it came from): a tree that was unpacked from a
        # tarball and the same tree packed again have one id
        '--exclude=./.hps-cnh-tarball-sha256',
        '--exclude=*.sw?', '-I', 'gzip -n', '-C', $sys, '-cf', $tmp, '.');
    if (system(@cmd) != 0) {
        unlink $tmp;
        _fail('failed', "tar of $sys failed (exit " . ($? >> 8) . ')');
    }
    my $sha = _sha256_file($tmp);
    my $name = 'hps-system-' . substr($sha, 0, 16) . '.tar.gz';
    if (-f "$out/$name" && _sha256_file("$out/$name") eq $sha) {
        unlink $tmp;
    } else {
        rename($tmp, "$out/$name") or _fail('failed', "rename $tmp: $!");
    }
    return { path => 'hps-system.tar.gz', url => "packages/cnh/$name", sha256 => $sha, size => -s "$out/$name" };
}

# code_only_plan(out => DIR): what publish_code_only would publish, with nothing written under
# the served directory: the tarball is built into DIR (a scratch directory the caller removes)
# and returned with the tree's commit: {tarball => entry, commit}.
sub code_only_plan ($self, %o) {
    _fail('usage', 'code_only_plan needs a scratch directory (out)') unless defined $o{out};
    my $ce = $o{with_ctrl_exec} ? $self->ctrl_exec_entry : undef;
    my @pk = $self->_package_files(@{ $o{packages} // [] });
    my @im = $self->_image_files(@{ $o{images} // [] });
    File::Path::make_path($o{out});
    return { tarball => $self->system_tarball(out => $o{out}), commit => $self->_commit, ctrl_exec => $ce, packages => \@pk, images => \@im };
}

# _tar_out(@tar_args): what tar prints on stdout, or undef when it exits non-zero.
sub _tar_out ($self, @args) {
    my $pid = open(my $fh, '-|') // return;
    if ($pid == 0) {
        open(STDERR, '>', '/dev/null');
        exec($self->{tar}, @args) or POSIX::_exit(127);
    }
    my $out = do { local $/; <$fh> };
    close $fh;
    return if $?;
    return $out // '';
}

# ctrl_exec_version($file): the version of a ctrl-exec tarball, read the way bring-up reads it
# (lib/functions.d/ctrl-exec-functions.sh _ce_tarball_version): the top directory of the first
# entry must be ctrl-exec-X.Y.Z, and when the tarball holds <top>/VERSION it must say X.Y.Z too.
# Undef when it cannot be read: a version is never guessed from the file name.
sub ctrl_exec_version ($self, $file) {
    return unless defined $file && -f $file;
    my $list = $self->_tar_out('-tzf', $file) // return;
    my @names = split /\n/, $list;
    my $first = $names[0] // return;
    $first =~ s{\A\./}{};
    my ($top) = $first =~ m{\A([^/]*)};
    return unless defined $top && $top =~ /\Actrl-exec-([0-9]+\.[0-9]+\.[0-9]+)\z/;
    my $ver = $1;
    my ($vf) = grep { $_ eq "$top/VERSION" || $_ eq "./$top/VERSION" } @names;
    if (defined $vf) {
        my $t = $self->_tar_out('-xzOf', $file, $vf) // return;
        $t =~ s/\s+//g;
        return unless $t eq $ver;
    }
    return $ver;
}

# ctrl_exec_entry(): the manifest entry for the ctrl-exec release this IPS serves and the version
# read from it: {entry, version}. The entry is what a full publish lists for its default package
# (package_entry): path srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz, the NAME bring-up
# reads, with the content of the file the `latest` link names (a link is not a file a manifest can list,
# so it is carried as a regular file under the link's name, as a full publish does it). Refused when the
# tarball is not there or its version cannot be read. The api-plugins .deb is not carried: bring-up
# installs it only when ctrl-exec-cli is absent (ce_api_bring_up), so a copy would change nothing.
sub ctrl_exec_entry ($self) {
    my $rel = 'packages/ctrl-exec/ctrl-exec-latest.tar.gz';
    my $e   = $self->package_entry($rel);
    my $v   = $self->ctrl_exec_version("$self->{resources}/$rel");
    _fail('refused', "the version of $self->{resources}/$rel cannot be read (its top directory must be ctrl-exec-X.Y.Z and agree with its VERSION file), so bring-up would not upgrade from it")
        unless defined $v;
    return { entry => $e, version => $v };
}

# _package_files(@rel): the entries of the --package arguments of a code-only publish, each with the set it
# came from: [{set => REL, entries => [..]}]; a repeated argument is refused. A single file is a set of one
# (set is its path).
sub _package_files ($self, @rel) {
    my (%seen, @out);
    for my $r (map { package_arg($_) } @rel) {
        _fail('usage', "package $r given twice") if $seen{$r}++;
        push @out, { set => $r, entries => [ $self->package_entries($r) ] };
    }
    my %path;
    for my $p (@out) {
        for my $e (@{ $p->{entries} }) {
            _fail('usage', "package $p->{set}: $e->{path} is also listed by another option") if $path{ $e->{path} }++;
        }
    }
    return @out;
}

# publish_code_only(with_ctrl_exec => 0|1): the code-only form. The manifest lists the hps-system
# tarball and nothing else (no pin, no package, no image, no starter), so a publish needs no pin and
# a CNH that bootstraps it fetches one file. source.pins is empty and source.code_only true.
# With with_ctrl_exec the ctrl-exec tarball (ctrl_exec_entry) is the second file and
# source.ctrl_exec_version names its version; nothing else changes.
# cnh-ips-bootstrap accepts it as it is (schema hps-cnh-manifest/1, a non-empty files list
# holding hps-system.tar.gz) and never removes a file the manifest does not list, so what
# is on the CNH's disk (pins, starter sets, images, packages, state) is left as it is.
# `latest` is NOT moved: it names the newest full manifest, which a code-only one is not.
# Returns {sha256, manifest, url, files, commit, tarball, ctrl_exec}.
sub publish_code_only ($self, %o) {
    my $ce     = $o{with_ctrl_exec} ? $self->ctrl_exec_entry : undef;
    my @pk     = $self->_package_files(@{ $o{packages} // [] });
    my @im     = $self->_image_files(@{ $o{images} // [] });
    my %listed;
    for my $p (@pk) {
        $listed{ $_->{path} } = 1 for @{ $p->{entries} };
    }
    for my $i (@im) {
        for my $e (@{ $i->{entries} }) {
            _fail('usage', "image $i->{name}: $e->{path} is also listed by another option") if $listed{ $e->{path} }++;
        }
    }
    my $tar    = $self->system_tarball;
    my $commit = $self->_commit;
    my $doc = {
        schema     => $SCHEMA,
        created_at => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())),
        source     => { hps_system_commit => $commit, pins => [], code_only => JSON::PP::true,
                        ($ce ? (ctrl_exec_version => $ce->{version}) : ()),
                        (@pk ? (packages => [ map { $_->{set} } @pk ]) : ()),
                        (@im ? (images => [ map { $_->{name} } @im ]) : ()) },
        files      => [$tar, ($ce ? ($ce->{entry}) : ()), (map { @{ $_->{entries} } } @pk), (map { @{ $_->{entries} } } @im)],
    };
    # The manifest carries created_at, so its sha256 differs on every run. A repeat publish of the same
    # files (same tarball, same ctrl-exec entry) reuses the newest code-only manifest instead.
    if (my $prev = $self->_reusable_code_only($doc)) {
        my $p = $self->out_dir . "/manifest-$prev->{sha256}.json";
        utime(undef, undef, $p);    # a reused manifest is the current one: the prune's age rules must not take it
        return { sha256 => $prev->{sha256}, manifest => $p, url => "packages/cnh/manifest-$prev->{sha256}.json",
                 files => scalar @{ $doc->{files} }, commit => $commit, tarball => $tar, ctrl_exec => $ce, packages => \@pk, images => \@im,
                 reused => 1, created_at => $prev->{created_at}, prune => scalar($self->_auto_prune(%o)) };
    }
    my $json = JSON::PP->new->canonical->pretty->encode($doc);
    my $sha  = Digest::SHA::sha256_hex($json);
    my $name = "manifest-$sha.json";
    _write_atomic($self->out_dir . "/$name", $json);
    return { sha256 => $sha, manifest => $self->out_dir . "/$name", url => "packages/cnh/$name", files => scalar @{ $doc->{files} },
             commit => $commit, tarball => $tar, ctrl_exec => $ce, packages => \@pk, images => \@im, reused => 0, prune => scalar($self->_auto_prune(%o)) };
}

# _reusable_code_only($doc): the newest code-only manifest of the served directory (by modification time)
# when its files list and ctrl-exec version equal those of $doc and its bytes hash to its own name; else
# undef. Only the newest is compared: an older one that happens to match is not reused. The commit and
# created_at are not compared: the same bytes are the same code.
sub _reusable_code_only ($self, $doc) {
    my $dir = $self->out_dir;
    opendir(my $dh, $dir) or return;
    my ($best, $best_m);
    for my $n (readdir $dh) {
        next unless $n =~ /\Amanifest-([0-9a-f]{64})\.json\z/;
        # Sub-second modification time: two manifests written in the same second (a publish, a change, a publish back)
        # must still order by when they were written; whole seconds tied them and the name decided.
        my @st = Time::HiRes::lstat("$dir/$n");
        next unless @st && -f _;
        next if defined $best_m && ($st[9] < $best_m || ($st[9] == $best_m && $n lt $best));
        my $d = _read_manifest("$dir/$n", $1) or next;
        next unless ref $d->{source} eq 'HASH' && $d->{source}{code_only};
        ($best, $best_m) = ($n, $st[9]);
    }
    closedir $dh;
    return unless defined $best;
    my ($sha) = $best =~ /\Amanifest-([0-9a-f]{64})/;
    my $prev = _read_manifest("$dir/$best", $sha) or return;
    my $enc = JSON::PP->new->canonical;
    return unless $enc->encode($prev->{files}) eq $enc->encode($doc->{files});
    return unless ($prev->{source}{ctrl_exec_version} // '') eq ($doc->{source}{ctrl_exec_version} // '');
    return { sha256 => $sha, created_at => $prev->{created_at} };
}

# _read_manifest($file, $sha): the decoded manifest when its bytes hash to $sha and it is an hps-cnh-manifest/1.
sub _read_manifest ($file, $sha) {
    open(my $fh, '<:raw', $file) or return;
    my $text = do { local $/; <$fh> };
    close $fh;
    return unless defined $text && Digest::SHA::sha256_hex($text) eq $sha;
    my $d = eval { JSON::PP->new->decode($text) };
    return unless ref $d eq 'HASH' && ($d->{schema} // '') eq $SCHEMA && ref $d->{files} eq 'ARRAY';
    return $d;
}

# publish(pins => [...], packages => [...], images => [...], starters => [...]): writes the tarball
# and the manifest; returns {sha256, manifest, url, files}. packages defaults to
# the ctrl-exec tarball and the ctrl-exec API plugins package.
sub publish ($self, %o) {
    my @pins = @{ $o{pins} // [] };
    _fail('usage', 'at least one pin is required') unless @pins;
    my %seen;
    for my $p (@pins) {
        _fail('usage', "pin $p given twice") if $seen{$p}++;
    }
    my @starters = @{ $o{starters} // [] };
    my @packages = @{ $o{packages} // [] };
    @packages = @DEFAULT_PACKAGES unless @packages;
    # Every input is checked before anything is written.
    my (@files, %path);
    # A firmware layer two pins share is listed once.
    push @files, grep { !$path{ $_->{path} }++ } $self->pin_entries($_) for @pins;
    my %pk;
    for my $rel (@packages) {
        _fail('usage', "package $rel given twice") if $pk{$rel}++;
        push @files, $self->package_entries($rel);
    }
    my %im;
    for my $name (@{ $o{images} // [] }) {
        _fail('usage', "image $name given twice") if $im{$name}++;
        push @files, $self->image_entries($name);
    }
    my %st;
    my %listed = map { $_->{path} => 1 } @files;
    for my $spec (@starters) {
        _fail('usage', "starter $spec given twice") if $st{$spec}++;
        for my $e ($self->starter_entries($spec)) {
            _fail('usage', "starter $spec: $e->{path} is also listed by another option") if $listed{ $e->{path} }++;
            push @files, $e;
        }
    }
    unshift @files, $self->system_tarball;
    my $doc = {
        schema     => $SCHEMA,
        created_at => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())),
        source     => { hps_system_commit => $self->_commit, pins => [@pins], (@starters ? (starters => [@starters]) : ()) },
        files      => \@files,
    };
    my $json = JSON::PP->new->canonical->pretty->encode($doc);
    my $sha = Digest::SHA::sha256_hex($json);
    my $out = $self->out_dir;
    my $name = "manifest-$sha.json";
    _write_atomic("$out/$name", $json);
    _write_atomic("$out/latest", "$sha\n");
    return { sha256 => $sha, manifest => "$out/$name", url => "packages/cnh/$name", files => scalar @files,
             prune => scalar($self->_auto_prune(%o)) };
}

# --- prune ------------------------------------------------------------------------------------------
#
# packages/cnh/ gathers a tree tarball and a manifest from every publish, and nothing else removes
# them. prune() removes what no kept manifest needs. It deletes by NAME SHAPE, in this one directory:
#
#   manifest-<64 hex>.json         a manifest (a candidate)
#   hps-system-<16 hex>.tar.gz     a carried tree (a candidate)
#
# and by nothing else. A manifest also lists files outside this directory (pins, starter sets, images,
# packages): those are only ever read as text in a manifest and never named to unlink, because the one
# directory handle is <resources>/packages/cnh and every unlink is "$dir/$name" for a $name read from
# that directory that matched one of the two shapes and, at the moment of the unlink, is still a
# regular file (lstat: a symlink is not followed and not removed). No recursion.
#
# Kept, always:
#   - the manifest `latest` names, and every tree it lists;
#   - the newest KEEP readable manifests by modification time (default 5), and every tree they list;
#   - every manifest and every tree younger than DAYS days (default 7: the period run records are kept);
#   - every tree listed by any kept manifest, however old;
#   - a manifest that cannot be read as an hps-cnh-manifest/1 JSON document: left alone, with a note,
#     and never used to keep or delete another file;
#   - the image archives (hps-container-*.tar and their .sha256) and `latest`: never candidates;
#   - any other name, and any symlink or directory, counted as "not ours" and left alone.
#
# There is no record on the boot server of a container host fetching a manifest, so nothing here can
# tell that a fetch is in progress: the age rule (DAYS) is the only guard. A carry-in fetches within
# minutes of its publish, long inside any DAYS.
#
# Returns {manifests_removed, trees_removed, bytes, kept_manifests, kept_trees, unreadable, images,
# not_ours, removed => [names], notes => [...], errors => [...], dry_run}.
our $PRUNE_KEEP = 5;
our $PRUNE_DAYS = 7;

sub _prune_json ($file) {
    return unless open(my $fh, '<:raw', $file);
    my $size = -s $fh;
    return if !defined $size || $size > 16 * 1024 * 1024;
    my $text = do { local $/; <$fh> };
    close $fh;
    my $doc = eval { JSON::PP->new->decode($text) };
    return unless ref $doc eq 'HASH' && ($doc->{schema} // '') eq $SCHEMA && ref $doc->{files} eq 'ARRAY';
    my %trees;
    for my $f (@{ $doc->{files} }) {
        next unless ref $f eq 'HASH' && defined $f->{url} && !ref $f->{url};
        $trees{$1} = 1 if $f->{url} =~ m{\Apackages/cnh/(hps-system-[0-9a-f]{16}\.tar\.gz)\z};
    }
    return \%trees;
}

sub prune ($self, %o) {
    my $keep = $o{keep} // $PRUNE_KEEP;
    my $days = $o{days} // $PRUNE_DAYS;
    _fail('usage', "--keep must be a whole number from 0 to 9999") unless $keep =~ /\A[0-9]{1,4}\z/;
    _fail('usage', "--days must be a whole number from 0 to 99999") unless $days =~ /\A[0-9]{1,5}\z/;
    my $dry = $o{dry_run} ? 1 : 0;
    my $dir = $self->out_dir;
    _fail('refused', "prune: $dir is not $self->{resources}/packages/cnh") unless $dir eq "$self->{resources}/packages/cnh";
    my %r = (manifests_removed => 0, trees_removed => 0, bytes => 0, kept_manifests => 0, kept_trees => 0,
             unreadable => 0, images => 0, not_ours => 0, removed => [], notes => [], errors => [], dry_run => $dry);
    return \%r unless -e $dir || -l $dir;
    _fail('refused', "prune: $dir is a symlink or not a directory") if -l $dir || !-d $dir;
    opendir(my $dh, $dir) or _fail('failed', "prune: $dir: $!");
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh;

    my $now = $self->{now}->();
    my (%man, %tree);
    for my $n (@names) {
        my @st = lstat("$dir/$n") or next;
        my $reg = -f _ ? 1 : 0;    # of the lstat just made: a symlink is not a regular file
        if ($reg && $n =~ /\Amanifest-([0-9a-f]{64})\.json\z/) { $man{$n} = { mtime => $st[9], size => $st[7], sha => $1 } }
        elsif ($reg && $n =~ /\Ahps-system-[0-9a-f]{16}\.tar\.gz\z/) { $tree{$n} = { mtime => $st[9], size => $st[7] } }
        elsif ($reg && $n =~ /\Ahps-container-[A-Za-z0-9._-]+\.(?:tar|tar\.sha256|sha256)\z/) { $r{images}++ }
        elsif ($reg && $n eq 'latest') { }
        else { $r{not_ours}++ }
    }

    # latest: the manifest it names is kept. A latest that cannot be read as a hash stops the prune
    # (it would be a guess which manifest is the one in use).
    my $latest_name;
    if (-e "$dir/latest" || -l "$dir/latest") {
        my $l;
        if (-f "$dir/latest" && !-l "$dir/latest" && open(my $lh, '<:raw', "$dir/latest")) {
            local $/;
            $l = <$lh>;
            close $lh;
        }
        _fail('failed', "prune: $dir/latest is not a regular file holding a manifest sha256: nothing removed") unless defined $l && $l =~ /\A([0-9a-f]{64})\s*\z/;
        $latest_name = "manifest-$1.json";
    }

    my (%listed, @readable);
    for my $n (sort keys %man) {
        my $t = _prune_json("$dir/$n");
        if ($t) { $listed{$n} = $t; push @readable, $n }
        else { $r{unreadable}++; push @{ $r{notes} }, "$n cannot be read as an hps-cnh-manifest/1 document: left alone, and it keeps and removes nothing else" }
    }
    my $horizon = $days * 86400;
    my $young = sub ($m) { return $now - $m < $horizon ? 1 : 0 };
    my %keep_m;
    $keep_m{$latest_name} = 1 if defined $latest_name && $listed{$latest_name};
    my @newest = sort { $man{$b}{mtime} <=> $man{$a}{mtime} || $b cmp $a } @readable;
    $keep_m{$_} = 1 for @newest[0 .. ($keep < @newest ? $keep : scalar @newest) - 1];
    $keep_m{$_} = 1 for grep { $young->($man{$_}{mtime}) } @readable;
    my %keep_t;
    for my $m (keys %keep_m) { $keep_t{$_} = 1 for keys %{ $listed{$m} } }
    $keep_t{$_} = 1 for grep { $young->($tree{$_}{mtime}) } keys %tree;

    my @del = ((grep { !$keep_m{$_} } @readable), (grep { !$keep_t{$_} } sort keys %tree));
    $r{kept_manifests} = scalar(grep { $keep_m{$_} } @readable) + $r{unreadable};
    $r{kept_trees}     = scalar(grep { $keep_t{$_} } keys %tree);
    for my $n (@del) {
        my $is_m = $n =~ /\Amanifest-/ ? 1 : 0;
        my $size = $is_m ? $man{$n}{size} : $tree{$n}{size};
        unless ($dry) {
            # the name matched a shape above and is still a plain file now: nothing else is unlinked
            my @st = lstat("$dir/$n");
            unless (@st && -f _ && ($n =~ /\Amanifest-[0-9a-f]{64}\.json\z/ || $n =~ /\Ahps-system-[0-9a-f]{16}\.tar\.gz\z/)) {
                push @{ $r{errors} }, "$n is no longer a plain file: left alone";
                next;
            }
            unless (unlink "$dir/$n") {
                push @{ $r{errors} }, "$n: $!";
                next;
            }
        }
        $is_m ? $r{manifests_removed}++ : $r{trees_removed}++;
        $r{bytes} += $size;
        push @{ $r{removed} }, $n;
    }
    if (!$dry && ($r{manifests_removed} || $r{trees_removed})) {
        $self->_event('info', 'done', "hps-cnh-publish: pruned packages/cnh: manifests=$r{manifests_removed} trees=$r{trees_removed} bytes=$r{bytes}");
    }
    return \%r;
}

# prune_line($result): the one line a publish and --prune print.
sub prune_line ($r) {
    my $kept = "kept $r->{kept_manifests} manifests, $r->{kept_trees} trees; not ours $r->{not_ours}"
        . ($r->{unreadable} ? "; unreadable manifests left alone $r->{unreadable}" : '');
    my $what = "$r->{manifests_removed} manifests and $r->{trees_removed} trees, $r->{bytes} bytes";
    if ($r->{dry_run}) { return "prune (dry run): " . ($r->{manifests_removed} || $r->{trees_removed} ? "would remove $what" : 'nothing due') . " ($kept)" }
    return 'prune: ' . ($r->{manifests_removed} || $r->{trees_removed} ? "removed $what freed" : 'nothing due') . " ($kept)";
}

# _auto_prune(%publish_options): the prune that ends every publish. Never dies: a failure is logged at
# warning and returned as {error}; the publish it follows is not affected. no_prune skips it.
sub _auto_prune ($self, %o) {
    return if $o{no_prune};
    my $r = eval { $self->prune(keep => $o{keep}, days => $o{days}) };
    return $r if $r && !@{ $r->{errors} };
    my $e = $@;
    my $msg = $r ? join('; ', @{ $r->{errors} }) : (ref $e && $e->can('message') ? $e->message : "$e");
    $msg =~ s/\s+\z//;
    $self->_log('warning', "hps-cnh-publish: prune: $msg (the publish is not affected)");
    return $r // { error => $msg };
}

sub _short ($text) { $text =~ s/([0-9a-f]{16})[0-9a-f]{48,}/$1/g; return $text }

sub _log ($self, $level, $msg) { $self->{logger}->($level, _short($msg)); return }

sub _event ($self, $pri, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $self->{logger}->($l, $m) },
        pri => $pri, kind => 'log', subject => 'cnh-publish', state => $state, text => _short($text));
    return;
}

sub _default_logger ($level, $msg) {
    print STDERR "hps-cnh-publish: $msg\n" if $level eq 'warning';
    return if $ENV{HPS_NODE_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-cnh-publish: $msg");
    };
    return;
}

sub _write_atomic ($file, $text) {
    my $tmp = "$file.tmp-$$";
    open(my $fh, '>:raw', $tmp) or _fail('failed', "$tmp: $!");
    print {$fh} $text or _fail('failed', "$tmp: $!");
    close $fh or _fail('failed', "$tmp: $!");
    rename($tmp, $file) or _fail('failed', "rename $tmp: $!");
    return;
}

1;
