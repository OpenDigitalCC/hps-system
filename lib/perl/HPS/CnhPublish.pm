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
# A code-only manifest (publish_code_only, hps-cnh-publish --code-only) lists the tarball alone: no pin,
# package, image or starter; with --with-ctrl-exec it also lists the ctrl-exec tarball. cnh-ips-bootstrap
# takes it as it is and leaves every file on the CNH it does not list (hps-node carry-in,
# docs/CONTAINER-HOST.md "Carrying new code to an inner boot server").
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
use HPS::FileHash ();
use HPS::Pins;
use HPS::Starter ();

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
sub image_entries ($self, $name) {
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
    return @e;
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

# system_tarball(out => DIR): write hps-system-<sha16>.tar.gz (into out_dir, or DIR); returns its entry.
sub system_tarball ($self, %o) {
    my $sys = $self->{system};
    _fail('notfound', "hps-system tree $sys has no scripts/run-hps.sh") unless -f "$sys/scripts/run-hps.sh";
    my $out = $o{out} // $self->out_dir;
    File::Path::make_path($out);
    my $tmp = "$out/.hps-system.tar.gz.tmp-$$";
    unlink $tmp;
    my @cmd = ($self->{tar}, '--sort=name', '--mtime=@0', '--owner=0', '--group=0', '--numeric-owner',
        '--anchored', '--exclude=./.git', '--exclude=./tmp', '--exclude=./log',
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
    File::Path::make_path($o{out});
    return { tarball => $self->system_tarball(out => $o{out}), commit => $self->_commit, ctrl_exec => $ce };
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
    my $tar    = $self->system_tarball;
    my $commit = $self->_commit;
    my $doc = {
        schema     => $SCHEMA,
        created_at => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())),
        source     => { hps_system_commit => $commit, pins => [], code_only => JSON::PP::true,
                        ($ce ? (ctrl_exec_version => $ce->{version}) : ()) },
        files      => [$tar, ($ce ? ($ce->{entry}) : ())],
    };
    my $json = JSON::PP->new->canonical->pretty->encode($doc);
    my $sha  = Digest::SHA::sha256_hex($json);
    my $name = "manifest-$sha.json";
    _write_atomic($self->out_dir . "/$name", $json);
    return { sha256 => $sha, manifest => $self->out_dir . "/$name", url => "packages/cnh/$name", files => scalar @{ $doc->{files} },
             commit => $commit, tarball => $tar, ctrl_exec => $ce };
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
        push @files, $self->package_entry($rel);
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
    return { sha256 => $sha, manifest => "$out/$name", url => "packages/cnh/$name", files => scalar @files };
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
