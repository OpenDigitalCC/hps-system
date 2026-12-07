package HPS::Bootstrap::Image;
# The bootstrap image of a disk host (plans/steps-12-14-design.md, step 13): one squashfs root image with the
# kernel and initrd beside it, built from a HELD set of Debian 13 packages with no network.
#
#   HPS::Bootstrap::Image->new(debs => [DIR...], tree => HPS_SYSTEM_TREE, out => DIR, ...)
#     ->plan     the held set verified, the closure of the image's package list, the version
#     ->build    plan, then debootstrap from the held files, the overlay, the squashfs, the publish
#
# The held set is a directory (more than one may be named) of .deb files and either a SHA256SUMS or a
# manifest.json (schema hps-pkgset/1, as `hps-cnh-publish --index` writes). The Packages and Release index
# debootstrap needs is written from the files themselves, in a view under the work directory.
#
# The version is the first 12 hex digits of the sha256 of the INPUTS: the packages the image holds (name,
# version, architecture, sha256), every HPS file that goes into it (path, content, mode) and the build
# format below. The same inputs give the same version; a changed package or file gives a changed version.
# The bytes are made the same by a fixed time stamp (SOURCE_DATE_EPOCH, mksquashfs -all-time), a fixed sort
# order and the removal of the files a package install writes with a time or a random value (the list in
# volatile_paths); what the build cannot control is named in docs/BOOTSTRAP.md, and a rebuild that gives other
# bytes for an existing version is refused, not published over it.
#
# Errors are died with a hash {code, msg}: 3 refused (the held set does not verify, a package is missing, a
# forbidden package, a version already published with other bytes), 4 something named is not there, 1 failed.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename dirname);
use File::Copy qw(copy move);
use File::Find ();
use File::Path qw(make_path remove_tree);
use JSON::PP ();
use POSIX qw(strftime);
use HPS::FileHash;

our $BUILD_FORMAT = 2;      # raise it when a change of the build steps changes what an image holds
our $SUITE        = 'trixie';
our $ARCH         = 'amd64';
our $EPOCH        = 1767225600;     # 2026-01-01 00:00:00 UTC: every time stamp of the image
our $NODE_CAPS    = 'CAP_SYS_ADMIN,CAP_SYSLOG,CAP_SYS_RAWIO,CAP_DAC_OVERRIDE,CAP_DAC_READ_SEARCH,CAP_FOWNER,CAP_CHOWN,CAP_FSETID,CAP_MKNOD,CAP_SYS_MODULE,CAP_NET_ADMIN,CAP_NET_RAW,CAP_NET_BIND_SERVICE,CAP_KILL,CAP_SETUID,CAP_SETGID,CAP_SYS_RESOURCE,CAP_SYS_NICE,CAP_IPC_LOCK,CAP_SYS_BOOT,CAP_SYS_PTRACE,CAP_LINUX_IMMUTABLE';
# the Perl modules hps-dhcp-guard loads (hps-ips.service probes for another boot server before it starts)
our @GUARD_MODULES = map { "HPS::$_" } qw(DhcpGuard Event Issues Registry Registry::Keys Generation ClusterConfig Log);
# the units of the layer that are files of this tree (the others come from packages)
our @UNITS = qw(hps-state.target hps-state-unlock.service hps-network.service hps-layer-init.service hps-bridges.service
    hps-ips.service hps-reserve-refresh.service hps-reserve-refresh.timer hps-agent-pair.service);

our $SCRIPT_PATH  = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';

# What the image must not hold (design: no sshd, no ZFS).
our $FORBIDDEN = qr/^(?:openssh-server|zfs[a-z0-9-]*|libzfs[0-9a-z]*|libzpool[0-9a-z]*|libnvpair[0-9a-z]*|libuutil[0-9a-z]*|spl(?:-[a-z0-9-]+)?)$/;

# Files a package install leaves with a time or a random value; removed from the tree before the image is made.
sub volatile_paths { return qw(
    var/cache/ldconfig/aux-cache var/lib/systemd/random-seed var/lib/dbus/machine-id
    var/log/alternatives.log var/log/dpkg.log var/log/bootstrap.log var/log/apt
    var/cache/apt/pkgcache.bin var/cache/apt/srcpkgcache.bin var/lib/apt/lists
    var/cache/debconf/config.dat-old var/cache/debconf/templates.dat-old var/lib/dpkg/status-old var/lib/dpkg/diversions-old
    var/lib/dpkg/statoverride-old var/lib/dpkg/available-old root/.bash_history tmp run
) }

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

sub new ($class, %o) {
    my $self = bless {
        debs  => $o{debs} || [],
        tree  => $o{tree},
        out   => $o{out},
        work  => $o{work},
        say   => $o{say} || sub ($m) { print "hps-bootstrap: $m\n"; return },
        epoch => $o{epoch} // $EPOCH,
        mountinfo => $o{mountinfo} || $ENV{HPS_MOUNTINFO} || '/proc/self/mountinfo',
    }, $class;
    return $self;
}

sub say_ ($self, $m) { $self->{say}->($m); return }

# ---- small file helpers -------------------------------------------------------------------------------
sub slurp ($f) {
    open(my $fh, '<:raw', $f) or fail_with(4, "cannot read $f: $!");
    local $/;
    my $t = <$fh>;
    close $fh or fail_with(1, "cannot read $f: $!");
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

# a list file: one entry a line, # starts a comment, blank lines skipped
sub list_file ($f) {
    my @out;
    for my $l (split /\n/, slurp($f)) {
        $l =~ s/\s*#.*$//;
        $l =~ s/^\s+|\s+$//g;
        push @out, $l if length $l;
    }
    return @out;
}

# ---- Debian version order (dpkg's algorithm) ----------------------------------------------------------
sub _order ($c) {
    return 0 if !defined $c || $c eq '';
    return -1 if $c eq '~';
    return ord($c) if $c =~ /^[A-Za-z]$/;
    return ord($c) + 256;
}

sub _cmp_part ($x, $y) {
    $x //= '';
    $y //= '';
    while (length $x || length $y) {
        my ($an) = $x =~ /^(\D*)/;
        my ($bn) = $y =~ /^(\D*)/;
        $x = substr($x, length $an);
        $y = substr($y, length $bn);
        my @x = split //, $an;
        my @y = split //, $bn;
        while (@x || @y) {
            my $r = _order($x[0]) <=> _order($y[0]);
            return $r if $r;
            shift @x;
            shift @y;
        }
        my ($ad) = $x =~ /^(\d*)/;
        my ($bd) = $y =~ /^(\d*)/;
        $x = substr($x, length $ad);
        $y = substr($y, length $bd);
        my $r = ($ad || 0) <=> ($bd || 0);
        return $r if $r;
    }
    return 0;
}

sub _split_version ($v) {
    my ($epoch, $rest) = $v =~ /^(\d+):(.*)$/ ? ($1, $2) : (0, $v);
    my ($up, $rev) = $rest =~ /^(.*)-([^-]*)$/ ? ($1, $2) : ($rest, '');
    return ($epoch, $up, $rev);
}

sub version_cmp ($va, $vb) {
    my @x = _split_version($va);
    my @y = _split_version($vb);
    return ($x[0] <=> $y[0]) || _cmp_part($x[1], $y[1]) || _cmp_part($x[2], $y[2]);
}

# ---- the held set ---------------------------------------------------------------------------------------
# checksums_of($dir): { file name => sha256 } from SHA256SUMS, else manifest.json
sub checksums_of ($dir) {
    my %sum;
    if (-f "$dir/SHA256SUMS") {
        for my $l (split /\n/, slurp("$dir/SHA256SUMS")) {
            next if $l =~ /^\s*(?:#|$)/;
            $l =~ /^([0-9a-f]{64})\s+\*?(\S+)$/ or fail_with(3, "$dir/SHA256SUMS: a line that is not '<sha256>  <file>': $l");
            fail_with(3, "$dir/SHA256SUMS lists $2 twice") if exists $sum{$2};
            $sum{$2} = $1;
        }
    }
    elsif (-f "$dir/manifest.json") {
        my $m = eval { JSON::PP->new->decode(slurp("$dir/manifest.json")) };
        fail_with(3, "$dir/manifest.json does not parse") unless ref $m eq 'HASH' && ref $m->{files} eq 'HASH';
        for my $n (keys %{ $m->{files} }) {
            my $h = $m->{files}{$n}{sha256};
            fail_with(3, "$dir/manifest.json: no sha256 for $n") unless defined $h && $h =~ /^[0-9a-f]{64}$/;
            $sum{$n} = $h;
        }
    }
    else {
        fail_with(3, "$dir holds neither SHA256SUMS nor manifest.json: the files of a held set are checked against one of them");
    }
    return \%sum;
}

# control_of($deb): the control fields of a package, continuation lines joined with a space
sub control_of ($deb) {
    open(my $fh, '-|', 'dpkg-deb', '-f', $deb) or fail_with(1, "cannot run dpkg-deb: $!");
    my (%c, $last);
    while (my $l = <$fh>) {
        chomp $l;
        if ($l =~ /^\s+(.*)$/ && defined $last) { $c{$last} .= ' ' . $1; next }
        if ($l =~ /^([A-Za-z0-9-]+):\s*(.*)$/) { $last = $1; $c{$last} = $2; next }
    }
    close $fh or fail_with(3, "$deb is not a Debian package that dpkg-deb can read");
    return \%c;
}

# load_set(): verify every file of every held directory against its checksums, then index the packages.
# Returns { pkgs => { name => [ {name, version, arch, file, path, sha256, size, control} sorted newest first ] },
#          files => n }.
sub load_set ($self) {
    fail_with(2, 'no held package directory named') unless @{ $self->{debs} };
    my (%by_name, %seen_file, $n);
    for my $dir (@{ $self->{debs} }) {
        fail_with(4, "the held package directory $dir is not there") unless -d $dir;
        my $sum = checksums_of($dir);
        opendir(my $dh, $dir) or fail_with(4, "cannot read $dir: $!");
        my @debs = sort grep { /\.deb$/ } readdir $dh;
        closedir $dh;
        my @unlisted = grep { !exists $sum->{$_} } @debs;
        fail_with(3, "$dir holds files its checksums do not list: " . join(' ', @unlisted)) if @unlisted;
        my %have = map { $_ => 1 } @debs;
        my @gone = grep { /\.deb$/ && !$have{$_} } sort keys %$sum;
        fail_with(3, "$dir lacks files its checksums list: " . join(' ', @gone)) if @gone;
        for my $f (@debs) {
            my $path = "$dir/$f";
            my $hex = file_sha($path);
            fail_with(3, "$path does not match its checksum (found $hex, listed $sum->{$f})") unless $hex eq $sum->{$f};
            if (my $prev = $seen_file{$f}) {
                fail_with(3, "$f is in two held directories with different content") unless $prev eq $hex;
                next;
            }
            $seen_file{$f} = $hex;
            my $c = control_of($path);
            my ($name, $ver, $arch) = @{$c}{qw(Package Version Architecture)};
            fail_with(3, "$path has no Package, Version and Architecture") unless defined $name && defined $ver && defined $arch;
            fail_with(3, "$f is for architecture $arch, not $ARCH or all") unless $arch eq $ARCH || $arch eq 'all';
            push @{ $by_name{$name} }, { name => $name, version => $ver, arch => $arch, file => $f, path => $path,
                                         sha256 => $hex, size => -s $path, control => $c };
            $n++;
        }
    }
    for my $name (keys %by_name) {
        @{ $by_name{$name} } = sort { version_cmp($b->{version}, $a->{version}) } @{ $by_name{$name} };
    }
    return { pkgs => \%by_name, files => $n || 0 };
}

# ---- the closure -----------------------------------------------------------------------------------------
# dep_groups($text): [ [name, name...], ... ] from a Depends or Pre-Depends value; versions, architecture
# qualifiers and build profiles dropped, a dependency restricted away from amd64 dropped.
sub dep_groups ($text) {
    my @groups;
    return @groups unless defined $text && length $text;
    for my $g (split /\s*,\s*/, $text) {
        my @alts;
        for my $alt (split /\s*\|\s*/, $g) {
            $alt =~ s/^\s+|\s+$//g;
            next unless length $alt;
            if ($alt =~ /\[([^\]]*)\]/) {
                my @r = split ' ', $1;
                my $neg = grep { /^!/ } @r;
                my $has = grep { $_ eq $ARCH || $_ eq 'linux-any' || $_ eq 'any' } @r;
                next if $neg ? scalar(grep { $_ eq "!$ARCH" } @r) : !$has;
            }
            $alt =~ s/\s*[<\[(].*$//;
            $alt =~ s/:\w+$//;
            push @alts, $alt if length $alt;
        }
        push @groups, \@alts if @alts;
    }
    return @groups;
}

# plan(): the held set verified and the closure. Returns { set, roots, install => [records by name],
# missing => [ 'a | b' ... ], forbidden => [...] }.
sub plan ($self) {
    my $tree = $self->{tree} or fail_with(2, 'no hps-system tree named');
    my $set = $self->load_set;
    my @roots = list_file("$tree/bootstrap-image/packages");
    fail_with(4, "$tree/bootstrap-image/packages names no package") unless @roots;
    # extras a sync recorded (cluster key bootstrap_extra_packages) are roots too
    for my $dir (@{ $self->{debs} }) {
        next unless -f "$dir/SYNC.json";
        my $rec = eval { JSON::PP->new->decode(slurp("$dir/SYNC.json")) };
        next unless ref $rec eq 'HASH' && ref $rec->{extra_roots} eq 'ARRAY';
        for my $x (@{ $rec->{extra_roots} }) { push @roots, $x unless grep { $_ eq $x } @roots }
    }
    my $r = closure($set->{pkgs}, \@roots);
    return { set => $set, roots => \@roots, %$r };
}

# closure(\%pkgs, \@roots): what a system installed from nothing needs, from an index of packages
# { name => [ {name, version, control, ...} newest first ] }: the roots, every Essential and Priority: required
# package, and the Pre-Depends and Depends of each (the first alternative that is held, else a provider of a
# virtual name). hps-bootstrap sync uses it too, so that what it fetches is what the build asks for.
# Returns { install => [records], needed_by, missing => [ {name, needed_by} ], forbidden => [names] }.
sub closure ($pkgs_in, $roots) {
    my @roots = @$roots;
    my %pkgs = %$pkgs_in;
    my %prov;
    for my $name (sort keys %pkgs) {
        my $p = $pkgs{$name}[0];
        for my $pr (split /\s*,\s*/, $p->{control}{Provides} // '') {
            $pr =~ s/\s*\(.*$//;
            $pr =~ s/:\w+$//;
            push @{ $prov{$pr} }, $name if length $pr;
        }
    }
    my (%in, @queue, %missing, %needed_by);
    my $want = sub ($name, $by) {
        return if $in{$name};
        $in{$name} = 1;
        push @queue, $name;
        $needed_by{$name} = $by;
    };
    for my $r (@roots) {
        if ($pkgs{$r}) { $want->($r, 'the package list') }
        else { $missing{$r} = 'the package list' }
    }
    for my $name (sort keys %pkgs) {
        my $c = $pkgs{$name}[0]{control};
        $want->($name, 'Essential') if ($c->{Essential} // '') eq 'yes';
        $want->($name, 'Priority: required') if ($c->{Priority} // '') eq 'required';
    }
    while (defined(my $name = shift @queue)) {
        my $c = $pkgs{$name}[0]{control};
        for my $g (dep_groups(join(', ', grep { defined && length } @{$c}{qw(Pre-Depends Depends)}))) {
            my $found;
            for my $alt (@$g) {
                if ($in{$alt} || $pkgs{$alt}) { $found = $alt; last }
                if ($prov{$alt}) { ($found) = grep { $in{$_} } @{ $prov{$alt} }; $found //= $prov{$alt}[0]; last }
            }
            if (defined $found) { $want->($found, $name); next }
            $missing{ join(' | ', @$g) } //= $name;
        }
    }
    my @install = map { $pkgs{$_}[0] } sort grep { $pkgs{$_} } keys %in;
    my @forbidden = grep { $_->{name} =~ $FORBIDDEN } @install;
    return { install => \@install, needed_by => \%needed_by,
             missing => [ map { { name => $_, needed_by => $missing{$_} } } sort keys %missing ],
             forbidden => [ map { $_->{name} } @forbidden ] };
}

# ---- the files HPS puts into the image ------------------------------------------------------------------------
# hps_files(): [ { src, dest (absolute in the image), mode } ] in a fixed order.
sub hps_files ($self) {
    my $t = $self->{tree};
    my @f;
    my $add = sub ($src, $dest, $mode) {
        fail_with(4, "$src is not there: the image cannot be made from this tree") unless -f $src;
        push @f, { src => $src, dest => $dest, mode => $mode };
    };
    my @boot = qw(state-key state-key-remote key-server-setup key-server-remote ips-state-receive ips-state-status timesync-config boot-disk-layout bootstrap-slot-write
        disk-show bootstrap-deploy bootstrap-ips-prepare layer-init layer-network agent-setup bootstrap-agent);
    $add->("$t/bootstrap/scripts/$_", "/usr/local/sbin/$_", 0755) for @boot;
    $add->("$t/bin/hps-state", '/usr/local/sbin/hps-state', 0755);
    $add->("$t/lib/perl/HPS/State/Receive.pm", '/usr/local/lib/perl/HPS/State/Receive.pm', 0644);
    # the reader of bootstrap.conf, the container launcher of the boot server, and the DHCP guard with the modules it loads
    $add->("$t/bootstrap/lib/hps-conf.sh", '/usr/local/lib/hps-bootstrap/hps-conf.sh', 0644);
    $add->("$t/node-manager/nixos-26/boot/hps-ips-launch.sh", '/usr/local/sbin/hps-ips-launch', 0755);
    $add->("$t/bin/hps-dhcp-guard", '/usr/local/sbin/hps-dhcp-guard', 0755);
    $add->("$t/lib/perl/$_.pm" =~ s{::}{/}gr, "/usr/local/lib/perl/$_.pm" =~ s{::}{/}gr, 0644) for @GUARD_MODULES;
    $add->("$t/node-manager/nixos-26/scripts/$_", "/usr/local/sbin/$_", 0755) for list_file("$t/bootstrap-image/node-scripts");
    for my $u (@UNITS) {
        $add->("$t/bootstrap/units/$u", "/etc/systemd/system/$u", 0644);
    }
    my $ov = "$t/bootstrap-image/overlay";
    my @ov;
    if (-d $ov) {
        File::Find::find({ no_chdir => 1, wanted => sub { push @ov, $File::Find::name if -f $_ && !-l $_ } }, $ov);
    }
    for my $p (sort @ov) {
        (my $rel = $p) =~ s/^\Q$ov\E//;
        $add->($p, $rel, ((stat $p)[2] & 0111) ? 0755 : 0644);
    }
    return @f;
}

# The inputs text that the version is the digest of.
sub inputs_text ($self, $plan, $files) {
    my @l = ("hps-bootstrap-image/$BUILD_FORMAT", "suite=$SUITE arch=$ARCH epoch=$self->{epoch}");
    push @l, map { join(' ', 'package', @{$_}{qw(name version arch sha256)}) } @{ $plan->{install} };
    push @l, map { sprintf('file %s %s %04o', $_->{dest}, file_sha($_->{src}), $_->{mode}) } @$files;
    for my $f (qw(allowlist)) {
        push @l, sprintf('file bootstrap/%s %s', $f, file_sha("$self->{tree}/bootstrap/$f"));
    }
    for my $f (qw(packages units masks node-scripts)) {
        push @l, sprintf('file bootstrap-image/%s %s', $f, file_sha("$self->{tree}/bootstrap-image/$f"));
    }
    return join("\n", @l) . "\n";
}

# summary(): plan + version, no write
sub summary ($self) {
    my $plan = $self->plan;
    my @files = $self->hps_files;
    my $text = $self->inputs_text($plan, \@files);
    my $digest = sha256_hex($text);
    return { plan => $plan, files => \@files, inputs => $text, inputs_sha256 => $digest, version => substr($digest, 0, 12) };
}

# refuse_if_unbuildable($plan): the held set must give a complete image
sub refuse_if_unbuildable ($self, $plan) {
    if (@{ $plan->{missing} }) {
        my $m = join("\n", map { "  $_->{name} (needed by $_->{needed_by})" } @{ $plan->{missing} });
        fail_with(3, "the held package set lacks " . scalar(@{ $plan->{missing} }) . " package(s) the image needs; the build fetches nothing:\n$m");
    }
    if (@{ $plan->{forbidden} }) {
        fail_with(3, 'the image would hold a package it must not (no sshd, no ZFS): ' . join(' ', @{ $plan->{forbidden} })
            . ' (' . join(', ', map { "$_ is wanted by $plan->{needed_by}{$_}" } @{ $plan->{forbidden} }) . ')');
    }
    return;
}

# ---- the package repository view for debootstrap ----------------------------------------------------------------
sub packages_stanza ($p) {
    my %c = %{ $p->{control} };
    my @order = qw(Package Source Version Architecture Maintainer Installed-Size Depends Pre-Depends Recommends Suggests Conflicts Breaks Replaces Provides Essential Priority Section Multi-Arch Description);
    my %seen;
    my @l;
    for my $k (@order, sort keys %c) {
        next if $seen{$k}++ || !defined $c{$k} || $k =~ /^(Filename|Size|SHA256|MD5sum|SHA1)$/;
        push @l, "$k: $c{$k}";
    }
    push @l, "Filename: pool/main/$p->{file}", "Size: $p->{size}", "SHA256: $p->{sha256}";
    return join("\n", @l) . "\n";
}

sub make_repo ($self, $dir, $install) {
    my $rel = "dists/$SUITE/main/binary-$ARCH";
    make_path("$dir/pool/main", "$dir/$rel");
    for my $p (@$install) {
        my $dest = "$dir/pool/main/$p->{file}";
        link($p->{path}, $dest) or copy($p->{path}, $dest) or fail_with(1, "cannot place $p->{path} in the repository view: $!");
    }
    # every stanza, the last too, is followed by a blank line: debootstrap's reader does not see a last stanza without one
    my $pk = join("\n", map { packages_stanza($_) } sort { $a->{name} cmp $b->{name} } @$install) . "\n";
    spit("$dir/$rel/Packages", $pk);
    my $gz = "$dir/$rel/Packages.gz";
    system('sh', '-c', 'gzip -9 -n -c "$1" > "$2"', 'gz', "$dir/$rel/Packages", $gz) == 0 or fail_with(1, 'cannot compress the Packages index');
    my $date = strftime('%a, %d %b %Y %H:%M:%S UTC', gmtime($self->{epoch}));
    my @sums = map { sprintf(" %s %d main/binary-%s/%s", file_sha("$dir/$rel/$_"), -s "$dir/$rel/$_", $ARCH, $_) } qw(Packages Packages.gz);
    spit("$dir/dists/$SUITE/Release", join("\n",
        'Origin: HPS', 'Label: HPS held set', "Suite: $SUITE", "Codename: $SUITE", "Date: $date",
        "Architectures: $ARCH", 'Components: main', 'Description: the held package set of the bootstrap image',
        'SHA256:', @sums) . "\n");
    return;
}

# ---- tools --------------------------------------------------------------------------------------------------------
sub find_tool ($name) {
    for my $d (split /:/, $ENV{PATH} // '') {
        return "$d/$name" if length $d && -x "$d/$name" && !-d "$d/$name";
    }
    return;
}

# check_build_tools(): debootstrap and mksquashfs, every one that is missing named at once (exit 4)
sub check_build_tools ($self) {
    my %pkg = (debootstrap => 'debootstrap', mksquashfs => 'squashfs-tools');
    my @m = map { "$_ is not installed here (Debian package $pkg{$_})" } grep { !find_tool($_) } qw(debootstrap mksquashfs);
    return unless @m;
    fail_with(4, join("\n", @m) . "\nthe image is built where they are, as root");
}

# check_installed($tree, $plan): the packages installed in the tree (its dpkg status) are exactly the closure the build
# worked out, by name. The build does not trust debootstrap's own resolution; a difference is refused, naming it.
sub check_installed ($self, $tree, $plan) {
    my %have = map { $_->[0] => 1 } $self->installed_list($tree);
    my %want = map { $_->{name} => 1 } @{ $plan->{install} };
    my @missing = sort grep { !$have{$_} } keys %want;
    my @extra = sort grep { !$want{$_} } keys %have;
    return unless @missing || @extra;
    fail_with(3, 'the packages installed in the tree are not the closure the build worked out:'
        . (@missing ? "\n  not installed: " . join(' ', @missing) : '')
        . (@extra ? "\n  installed but not in the closure: " . join(' ', @extra) : ''));
}

# keep_failure_log($debootstrap_log, $fallback): the log copied to <out>/failed-<stamp>.log (the fallback, the
# runner's own output, when debootstrap wrote none); the path, or undef when it could not be kept
sub keep_failure_log ($self, $src, $fallback) {
    $src = $fallback unless -s $src;
    return unless -s $src && defined $self->{out} && -d $self->{out};
    my $dest = "$self->{out}/failed-" . strftime('%Y%m%dT%H%M%SZ', gmtime) . "-$$.log";
    return copy($src, $dest) ? $dest : undef;
}

sub run_logged ($self, $log, $env, @cmd) {
    my $pid = fork();
    fail_with(1, "cannot fork: $!") unless defined $pid;
    if (!$pid) {
        open(STDIN, '<', '/dev/null') or exit 127;
        open(STDOUT, '>>', $log) or exit 127;
        open(STDERR, '>&', \*STDOUT) or exit 127;
        $ENV{$_} = $env->{$_} for keys %$env;
        exec { $cmd[0] } @cmd;
        exit 127;
    }
    waitpid($pid, 0);
    return $? >> 8;
}

sub tail_of ($f, $n = 12) {
    return '' unless -f $f;
    my @l = split /\n/, slurp($f);
    @l = @l[ -$n .. -1 ] if @l > $n;
    return join("\n", map { "  $_" } @l);
}

# ---- the build ---------------------------------------------------------------------------------------------------------
sub mounts_under ($self, $dir) {
    return () unless -r $self->{mountinfo};
    my @m;
    for my $l (split /\n/, slurp($self->{mountinfo})) {
        my @f = split ' ', $l;
        next unless defined $f[4];
        push @m, $f[4] if $f[4] eq $dir || index($f[4], "$dir/") == 0;
    }
    return @m;
}

sub scrub_work ($self, $work) {
    return unless defined $work && -d $work;
    if (my @m = $self->mounts_under($work)) {
        $self->say_("the work directory $work is left in place: it still has a mount under it (@m); unmount it, then remove the directory");
        return;
    }
    remove_tree($work);
    return;
}

sub build ($self, %o) {
    my $s = $self->summary;
    my $plan = $s->{plan};
    $self->say_(sprintf('held set verified: %d package files; the image holds %d packages (the closure of %d named)',
        $plan->{set}{files}, scalar(@{ $plan->{install} }), scalar(@{ $plan->{roots} })));
    $self->refuse_if_unbuildable($plan);
    my $version = $s->{version};
    my $out = $self->{out} or fail_with(2, 'no output directory named');
    my $pub = "$out/$version";
    $self->say_("version $version (inputs sha256 $s->{inputs_sha256})");
    if ($o{dry_run}) {
        $self->check_build_tools;
        return { %$s, published => 0, dry_run => 1 };
    }
    fail_with(4, "version $version is not published in $out: nothing to compare a rebuild with") if $o{rebuild_check} && !-f "$pub/rootfs.squashfs";

    if (-d $pub && !$o{rebuild_check}) {
        my $bad = $self->verify_published($pub);
        fail_with(3, "$pub exists but does not verify ($bad): remove it to build again") if defined $bad;
        $self->say_("version $version is built already; nothing is changed");
        return { %$s, published => 0, unchanged => 1, sha256 => file_sha("$pub/rootfs.squashfs"), dir => $pub };
    }
    $self->check_build_tools;
    fail_with(3, 'the image is built as root (debootstrap makes device nodes and mounts /proc); run it on the boot server, or set HPS_BOOTSTRAP_NO_ROOT_CHECK for a test with shims')
        if $> != 0 && !$ENV{HPS_BOOTSTRAP_NO_ROOT_CHECK};

    make_path($out);
    my $work = $self->{work} ? $self->{work} : "$out/.work-$$";
    fail_with(3, "the work directory $work exists already") if -e $work;
    make_path($work);
    my $result;
    my $old_umask = umask 022;     # file modes are part of the image: not the caller's umask
    my $ok = eval { $result = $self->_build_in($work, $s, $pub, \%o); 1 };
    my $err = $ok ? undef : $@;
    umask $old_umask;
    $self->scrub_work($work);
    die $err if defined $err;
    return $result;
}

sub verify_published ($self, $pub) {
    return 'no SHA256SUMS' unless -f "$pub/SHA256SUMS";
    my $n = 0;
    for my $l (split /\n/, slurp("$pub/SHA256SUMS")) {
        my ($h, $f) = $l =~ /^([0-9a-f]{64})\s+(\S+)$/ or return "bad line in SHA256SUMS";
        return "$f is missing" unless -f "$pub/$f";
        return "$f differs" unless file_sha("$pub/$f") eq $h;
        $n++;
    }
    return 'SHA256SUMS lists no file' unless $n;
    for my $f (qw(vmlinuz initrd rootfs.squashfs manifest.json packages.list)) {
        return "$f is not in SHA256SUMS" unless -f "$pub/$f";
    }
    return;
}

sub _build_in ($self, $work, $s, $pub, $o) {
    my $plan = $s->{plan};
    my $t = $self->{tree};
    my $repo = "$work/repo";
    my $tree = "$work/tree";
    my $log = "$work/build.log";
    $self->make_repo($repo, $plan->{install});
    $self->say_('repository view written; debootstrap from it (no network: file:// only)');
    # debootstrap resolves dependencies itself from its --include roots and does not follow Provides (a package that
    # depends on a virtual name is left without it), so it is told the whole closure the build worked out: every
    # package of it is a root, and what it resolves is a subset of what it was given. About 310 names, 7 kB
    my $include = join(',', map { $_->{name} } @{ $plan->{install} });
    my $rc = $self->run_logged($log, { SOURCE_DATE_EPOCH => $self->{epoch}, LC_ALL => 'C', TZ => 'UTC', DEBIAN_FRONTEND => 'noninteractive' },
        'debootstrap', '--variant=minbase', "--arch=$ARCH", '--no-check-gpg', '--components=main', "--include=$include",
        $SUITE, $tree, "file://$repo");
    if ($rc) {
        # the work directory goes with the error, and the cause is in debootstrap's own log inside it: keep it
        my $kept = $self->keep_failure_log("$tree/debootstrap/debootstrap.log", $log);
        fail_with(1, "debootstrap failed ($rc):\n" . tail_of($log) . (defined $kept ? "\nthe log of debootstrap is kept in $kept" : ''));
    }
    fail_with(1, 'debootstrap left no tree') unless -d $tree;
    $self->check_installed($tree, $plan);
    $self->say_('base system installed');

    $self->apply_files($tree, $s->{files});
    $self->write_generated($tree, $s);
    $self->rebuild_initrd($tree, $log);
    $self->check_tree($tree, $plan);
    my ($kernel, $vmlinuz, $initrd) = $self->take_kernel($tree, $work);
    $self->scrub_volatile($tree);

    # No -all-root: the owners the packages gave are kept. ctrl-exec-agent.service runs as the user ctrl-exec-agent and reads
    # /etc/ctrl-exec-agent (root:ctrl-exec-agent 0750, agent.conf and scripts.conf 0640); all root made them root:root and the
    # agent exited 78 "cannot read ... (Permission denied)" at every start. The build runs as root, so no file is owned by
    # the account of the builder.
    my $sq = "$work/rootfs.squashfs";
    $rc =$self->run_logged($log, {}, 'mksquashfs', $tree, $sq, '-noappend', '-comp', 'xz', '-b', '1M',
        '-all-time', $self->{epoch}, '-mkfs-time', $self->{epoch}, '-reproducible');
    fail_with(1, "mksquashfs failed ($rc):\n" . tail_of($log)) unless !$rc && -s $sq;
    my $sq_sha = file_sha($sq);
    $self->say_("rootfs.squashfs sha256 $sq_sha");

    if ($o->{rebuild_check}) {
        fail_with(4, "$pub is not built: nothing to compare with") unless -f "$pub/rootfs.squashfs";
        my $had = file_sha("$pub/rootfs.squashfs");
        if ($had ne $sq_sha) {
            fail_with(3, "the rebuild of version $s->{version} gives other bytes (published $had, rebuilt $sq_sha): the build is not reproducible here; docs/BOOTSTRAP.md lists what can differ");
        }
        $self->say_("rebuild of version $s->{version}: the same bytes");
        return { %$s, published => 0, rebuilt_same => 1, sha256 => $sq_sha, dir => $pub };
    }

    my $new = "$work/publish";
    make_path($new);
    move($vmlinuz, "$new/vmlinuz") or fail_with(1, "cannot place vmlinuz: $!");
    move($initrd, "$new/initrd") or fail_with(1, "cannot place initrd: $!");
    move($sq, "$new/rootfs.squashfs") or fail_with(1, "cannot place the image: $!");
    my @installed = $self->installed_list($tree);
    spit("$new/packages.list", join('', map { "$_->[0]\t$_->[1]\t$_->[2]\n" } @installed));
    my %held = map { ("$_->{name}\t$_->{version}" => $_) } map { @$_ } values %{ $plan->{set}{pkgs} };
    my @pk = map { { name => $_->[0], version => $_->[1], arch => $_->[2], sha256 => ($held{"$_->[0]\t$_->[1]"} || {})->{sha256} } } @installed;
    my %files = map { ($_ => { size => -s "$new/$_", sha256 => file_sha("$new/$_") }) } qw(vmlinuz initrd rootfs.squashfs packages.list);
    my $manifest = JSON::PP->new->canonical->pretty->encode({
        schema => 'hps-bootstrap/1', version => $s->{version}, inputs_sha256 => $s->{inputs_sha256}, suite => $SUITE, arch => $ARCH,
        kernel => $kernel, source_date_epoch => $self->{epoch}, files => \%files, packages => \@pk });
    spit("$new/manifest.json", $manifest);
    spit("$new/SHA256SUMS", join('', map { file_sha("$new/$_") . "  $_\n" } qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json)));
    chmod 0644, map { "$new/$_" } qw(vmlinuz initrd rootfs.squashfs packages.list manifest.json SHA256SUMS);
    fail_with(3, "version $s->{version} appeared in $self->{out} while it was built: not replaced") if -d $pub;
    move($new, $pub) or fail_with(1, "cannot publish $pub: $!");
    system('chown', '-R', '--reference=' . $self->{out}, $pub) if $> == 0;
    $self->say_("published $pub");
    my $nfiles = 6;
    return { %$s, published => 1, sha256 => $sq_sha, dir => $pub, files_n => $nfiles, kernel => $kernel };
}

sub apply_files ($self, $tree, $files) {
    for my $f (@$files) {
        my $dest = "$tree$f->{dest}";
        make_path(dirname($dest));
        copy($f->{src}, $dest) or fail_with(1, "cannot copy $f->{src} to $dest: $!");
        chmod $f->{mode}, $dest;
    }
    make_path("$tree/hps-persist", "$tree/boot");
    return;
}

sub unit_path ($tree, $unit) {
    for my $d (qw(etc/systemd/system usr/lib/systemd/system lib/systemd/system)) {
        return "$d/$unit" if -f "$tree/$d/$unit";
    }
    return;
}

sub wanted_by ($path) {
    my $in = 0;
    my @w;
    for my $l (split /\n/, slurp($path)) {
        if ($l =~ /^\[(.+)\]\s*$/) { $in = $1 eq 'Install'; next }
        push @w, split(' ', $1) if $in && $l =~ /^WantedBy=(.*)$/;
    }
    return @w;
}

sub write_generated ($self, $tree, $s) {
    my $t = $self->{tree};
    # the version the image carries (derived from its inputs, so the image's bytes do not depend on the clock)
    make_path("$tree/etc");
    spit("$tree/etc/hps-bootstrap-release", "HPS_BOOTSTRAP_VERSION=$s->{version}\nHPS_BOOTSTRAP_INPUTS=$s->{inputs_sha256}\n");
    # units enabled: a symlink in <target>.wants for each WantedBy
    for my $u (list_file("$t/bootstrap-image/units")) {
        my $p = unit_path($tree, $u) or fail_with(3, "the unit $u is not in the image (no package or file of it): the build is refused");
        my @w = wanted_by("$tree/$p");
        fail_with(3, "the unit $u has no [Install] WantedBy= in the image: it cannot be enabled") unless @w;
        for my $w (@w) {
            my $d = "$tree/etc/systemd/system/$w.wants";
            make_path($d);
            my $link = "$d/$u";
            unlink $link;
            symlink("/$p", $link) or fail_with(1, "cannot enable $u: $!");
        }
    }
    for my $u (list_file("$t/bootstrap-image/masks")) {
        my $link = "$tree/etc/systemd/system/$u";
        unlink $link;
        symlink('/dev/null', $link) or fail_with(1, "cannot mask $u: $!");
    }
    # what debootstrap takes from the build host or points at the build repository is replaced by constants: the
    # layer has no package source (apt is never to reach for one) and no resolver of its own (it uses addresses and
    # mDNS), and its host name is set at deployment
    make_path("$tree/etc/apt");
    spit("$tree/etc/apt/sources.list", "# none: the packages of the bootstrap layer are the packages of its image (hps-bootstrap build)\n");
    if (-d "$tree/etc/apt/sources.list.d") {
        unlink glob("$tree/etc/apt/sources.list.d/*");
    }
    unlink "$tree/etc/resolv.conf";
    spit("$tree/etc/resolv.conf", "# none: the bootstrap layer uses addresses and mDNS\n");
    spit("$tree/etc/hostname", "hps-bootstrap\n");
    # the agent: scripts.conf from the allowlist, the profile in agent.conf
    my $conf = "$tree/etc/ctrl-exec-agent/agent.conf";
    fail_with(3, 'the ctrl-exec-agent package left no /etc/ctrl-exec-agent/agent.conf in the image: the allowlist cannot be wired in') unless -f $conf;
    my (@lines, %profiles);
    for my $l (list_file("$t/bootstrap/allowlist")) {
        my ($name, @opts) = split ' ', $l;
        fail_with(3, "allowlist: '$name' is not a script name") unless $name =~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
        fail_with(3, "the allowlist names $name but the image has no /usr/local/sbin/$name") unless -x "$tree/usr/local/sbin/$name";
        push @lines, "$name = /usr/local/sbin/$name" . (@opts ? ' ' . join(' ', @opts) : '');
        for my $o (@opts) { $profiles{$1} = 1 if $o =~ /^profile=(.+)$/ }
    }
    spit("$tree/etc/ctrl-exec-agent/scripts.conf", "# written by hps-bootstrap build from bootstrap/allowlist; changes are replaced at the next image\n" . join('', map { "$_\n" } @lines));
    chmod 0640, "$tree/etc/ctrl-exec-agent/scripts.conf";
    my $text = slurp($conf);
    my ($top, $rest) = ('', '');
    unless ($text =~ /^\s*script_path\s*=/m) { $top = "script_path = $SCRIPT_PATH\n" }
    for my $p (sort keys %profiles) {
        next if $text =~ /^\[profile \Q$p\E\]/m;
        $rest .= "\n[profile $p]\nrun_as = root\nno_new_privileges = yes\ncaps = $NODE_CAPS\n";
    }
    if (length $top || length $rest) {
        if ($text =~ /^(.*?)(^\[.*)\z/ms) { $text = $1 . $top . $2 } else { $text .= $top }
        $text .= $rest;
        spit($conf, $text);
    }
    return;
}

sub check_tree ($self, $tree, $plan) {
    fail_with(3, 'the image has an sshd (usr/sbin/sshd): the design has none') if -e "$tree/usr/sbin/sshd";
    my @zfs = glob("$tree/usr/lib/modules/*/*/zfs.ko* $tree/lib/modules/*/*/zfs.ko*");
    fail_with(3, 'the image holds a ZFS kernel module: the design has none') if @zfs;
    my $env = "$tree/etc/default/hps-bootstrap";
    fail_with(3, 'the image has no /etc/default/hps-bootstrap') unless -f $env;
    for my $l (split /\n/, slurp($env)) {
        next unless $l =~ m{^(HPS_OVMF_(?:CODE|VARS))=(/\S+)$};
        fail_with(3, "the image's ovmf package does not hold $2 (named by $1 in /etc/default/hps-bootstrap)") unless -e "$tree$2";
    }
    return;
}

# rebuild_initrd: the initrd was made when the kernel package was configured, before the overlay was laid. When the overlay brings
# modules for it (etc/initramfs-tools/modules), it is made again, in the tree, with the build's fixed time.
sub rebuild_initrd ($self, $tree, $log) {
    my $m = "$tree/etc/initramfs-tools/modules";
    return unless -f $m;
    open(my $fh, '<', $m) or fail_with(1, "cannot read $m: $!");
    my @mods = grep { !/^\s*(?:#|$)/ } <$fh>;
    close $fh;
    return unless @mods;
    my @k = sort glob("$tree/boot/vmlinuz-*");
    return unless @k == 1;
    (my $ver = basename($k[0])) =~ s/^vmlinuz-//;
    my $rc = $self->run_logged($log, { SOURCE_DATE_EPOCH => $self->{epoch}, LC_ALL => 'C', TZ => 'UTC' },
        'chroot', $tree, 'update-initramfs', '-c', '-k', $ver);
    fail_with(1, "update-initramfs for $ver failed ($rc):\n" . tail_of($log)) if $rc;
    $self->say_("initrd made again for $ver, with the modules of etc/initramfs-tools/modules");
    return;
}

sub take_kernel ($self, $tree, $work) {
    my @k = sort glob("$tree/boot/vmlinuz-*");
    fail_with(3, 'the image holds no kernel (/boot/vmlinuz-*): linux-image-amd64 did not install one') unless @k;
    fail_with(3, 'the image holds more than one kernel (' . join(' ', map { basename($_) } @k) . '): there is one version in the held set') if @k > 1;
    (my $ver = basename($k[0])) =~ s/^vmlinuz-//;
    my $initrd = "$tree/boot/initrd.img-$ver";
    fail_with(3, "the image holds no initrd for kernel $ver (/boot/initrd.img-$ver): initramfs-tools made none") unless -f $initrd;
    my $keep = "$work/boot-out";
    make_path($keep);
    move($k[0], "$keep/vmlinuz") or fail_with(1, "cannot take the kernel out: $!");
    move($initrd, "$keep/initrd") or fail_with(1, "cannot take the initrd out: $!");
    for my $f (glob("$tree/boot/*")) { remove_tree($f) }
    return ($ver, "$keep/vmlinuz", "$keep/initrd");
}

sub scrub_volatile ($self, $tree) {
    for my $p (volatile_paths()) {
        my $f = "$tree/$p";
        if (-d $f && !-l $f) {
            for my $c (glob("$f/* $f/.[!.]*")) { remove_tree($c) }
        }
        elsif (-e $f || -l $f) { unlink $f }
    }
    spit("$tree/etc/machine-id", '') if -e "$tree/etc/machine-id";
    return;
}

# installed_list($tree): [ [name, version, arch] ] from the tree's dpkg status, sorted
sub installed_list ($self, $tree) {
    my $st = "$tree/var/lib/dpkg/status";
    fail_with(3, 'the image has no /var/lib/dpkg/status') unless -f $st;
    my @out;
    for my $stanza (split /\n\n+/, slurp($st)) {
        my %f;
        for my $l (split /\n/, $stanza) { $f{$1} = $2 if $l =~ /^([A-Za-z0-9-]+):\s*(.*)$/ }
        next unless defined $f{Package} && ($f{Status} // '') =~ /\binstalled$/ && ($f{Status} // '') !~ /not-installed|config-files/;
        push @out, [ $f{Package}, $f{Version} // '', $f{Architecture} // '' ];
    }
    my @bad = grep { $_->[0] =~ $FORBIDDEN } @out;
    fail_with(3, 'the image holds a package it must not (no sshd, no ZFS): ' . join(' ', map { $_->[0] } @bad)) if @bad;
    my @sorted = sort { $a->[0] cmp $b->[0] } @out;
    return @sorted;
}

1;
