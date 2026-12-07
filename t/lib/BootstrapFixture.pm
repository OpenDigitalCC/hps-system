package BootstrapFixture;
# A fake held package set and shims of debootstrap and mksquashfs, for the tests of hps-bootstrap build.
# The packages are real .deb files (dpkg-deb -b) of one name each from bootstrap-image/packages, with a
# little content where the build looks for it (a kernel, the OVMF files, units, agent.conf). The shim
# debootstrap reads the Packages index the build wrote, checks each file against its SHA256, unpacks it and
# writes the dpkg status; the shim mksquashfs writes a tar of the tree. No root, no network.
use strict;
use warnings;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP;
use Digest::SHA qw(sha256_hex);
use FindBin qw($Bin);

our $TREE = "$Bin/..";
my $CACHE = tempdir(CLEANUP => 1);     # a package built once is copied afterwards: dpkg-deb is the slow part

sub write_file {
    my ($f, $text, $mode) = @_;
    make_path(($f =~ m{^(.*)/[^/]+$})[0]);
    open(my $fh, '>', $f) or die "$f: $!";
    print {$fh} $text;
    close $fh;
    chmod $mode, $f if $mode;
    return;
}

sub names {
    my @n;
    open(my $fh, '<', "$TREE/bootstrap-image/packages") or die $!;
    while (my $l = <$fh>) {
        $l =~ s/\s*#.*$//;
        $l =~ s/^\s+|\s+$//g;
        push @n, $l if length $l;
    }
    close $fh;
    return @n;
}

# package content by name: { path => text }
sub content_of {
    my ($name, %o) = @_;
    my %c;
    if ($name eq 'linux-image-amd64') {
        %c = ('boot/vmlinuz-6.12.0-hps' => 'kernel', 'boot/initrd.img-6.12.0-hps' => 'initrd');
        $c{'boot/vmlinuz-6.12.1-hps'} = 'second kernel' if $o{two_kernels};
        $c{'boot/initrd.img-6.12.1-hps'} = 'second initrd' if $o{two_kernels};
    }
    elsif ($name eq 'ovmf') {
        %c = ('usr/share/OVMF/OVMF_CODE_4M.fd' => 'code', 'usr/share/OVMF/OVMF_VARS_4M.fd' => 'vars') unless $o{no_ovmf};
    }
    elsif ($name eq 'ctrl-exec-agent') {
        %c = ('usr/bin/ctrl-exec-agent' => "#!/bin/sh\n", 'etc/ctrl-exec-agent/agent.conf' => "# agent\nport = 7443\n\n[profile default]\nrun_as = nobody\n") unless $o{no_agent_conf};
    }
    elsif ($name eq 'systemd') {
        %c = map { ("usr/lib/systemd/system/$_" => "[Unit]\nDescription=x\n\n[Install]\nWantedBy=multi-user.target\n") } qw(systemd-networkd.service);
        $c{'usr/lib/systemd/system/systemd-networkd-wait-online.service'} = "[Install]\nWantedBy=network-online.target\n";
        $c{'usr/lib/systemd/system/systemd-network-generator.service'} = "[Install]\nWantedBy=sysinit.target\n";
    }
    elsif ($name eq 'systemd-timesyncd') {
        %c = ('usr/lib/systemd/system/systemd-timesyncd.service' => "[Install]\nWantedBy=sysinit.target\nAlias=dbus-org.freedesktop.timesync1.service\n") unless $o{no_timesyncd_unit};
    }
    elsif ($name eq 'libvirt-daemon-system') {
        %c = ('usr/lib/systemd/system/libvirtd.service' => "[Install]\nWantedBy=multi-user.target\n");
    }
    elsif ($name eq 'openssh-server') {
        %c = ('usr/sbin/sshd' => 'sshd');
    }
    $c{'usr/sbin/sshd'} = 'sshd' if $o{sshd_in} && $name eq 'bash';
    return %c;
}

# make_set($dir, %o): the held set in $dir. Options: omit => [names], extra => { name => depends-text },
# version => { name => v }, deps => { name => 'a, b' }, provides => { name => 'virtual' }, sums => 'SHA256SUMS'|'manifest.json', plus content flags.
sub make_set {
    my ($dir, %o) = @_;
    make_path($dir);
    my %omit = map { $_ => 1 } @{ $o{omit} || [] };
    my @all = grep { !$omit{$_} } names();
    my %deps = %{ $o{deps} || {} };
    push @all, 'libfake' unless $omit{libfake};
    push @all, keys %{ $o{extra} || {} };
    my %sum;
    for my $n (@all) {
        my $v = ($o{version} || {})->{$n} // '1.0-1';
        my %c = content_of($n, %o);
        my $dep = $deps{$n} // ($n eq 'libfake' ? undef : 'libfake');
        $dep = $o{extra}{$n} if exists $o{extra}{$n};
        my $arch = $n eq 'libfake' ? 'amd64' : 'all';
        my $ctl = "Package: $n\nVersion: $v\nArchitecture: $arch\nMaintainer: t <t\@example.org>\nDescription: fake $n\n";
        $ctl .= "Depends: $dep\n" if defined $dep && length $dep;
        $ctl .= "Essential: yes\nPriority: required\n" if $n eq 'bash' && !$o{no_essential};
        $ctl .= "Provides: fake-virtual\n" if $n eq 'dash';
        $ctl .= "Provides: $o{provides}{$n}\n" if $o{provides} && $o{provides}{$n};
        my $file = "${n}_${v}_$arch.deb";
        my $key = sha256_hex(join("\0", $ctl, map { ($_, $c{$_}) } sort keys %c));
        my $cached = "$CACHE/$key.deb";
        if (!-f $cached) {
            my $stage = tempdir(CLEANUP => 1);
            for my $p (keys %c) { write_file("$stage/$p", $c{$p}) }
            make_path("$stage/DEBIAN");
            write_file("$stage/DEBIAN/control", $ctl);
            system('sh', '-c', 'dpkg-deb --root-owner-group -Zgzip -b "$1" "$2" > /dev/null', 'x', $stage, $cached) == 0 or die "dpkg-deb failed for $n";
        }
        link($cached, "$dir/$file") or system('cp', $cached, "$dir/$file") == 0 or die "cannot place $file";
        open(my $fh, '<:raw', "$dir/$file") or die;
        local $/;
        $sum{$file} = sha256_hex(<$fh>);
        close $fh;
    }
    if (($o{sums} || 'SHA256SUMS') eq 'manifest.json') {
        write_file("$dir/manifest.json", JSON::PP->new->canonical->encode({ schema => 'hps-pkgset/1', files => { map { ($_ => { size => 1, sha256 => $sum{$_} }) } keys %sum } }));
    }
    else {
        write_file("$dir/SHA256SUMS", join('', map { "$sum{$_}  $_\n" } sort keys %sum));
    }
    return \%sum;
}

# shims($dir): bin directory with debootstrap and mksquashfs; returns it. The environment decides:
# SHIM_LOG (a file the calls are appended to), SHIM_FAIL=1 (debootstrap fails), SHIM_RANDOM=1 (the tree gets a
# random file, so two builds differ).
sub shims {
    my ($dir) = @_;
    make_path($dir);
    write_file("$dir/debootstrap", <<'PERL', 0755);
#!/usr/bin/perl
use strict; use warnings; use Digest::SHA qw(sha256_hex);
open(my $log, '>>', $ENV{SHIM_LOG} || '/dev/null') or die;
print {$log} "debootstrap @ARGV\n";
if ($ENV{SHIM_FAIL}) {
    # what the real debootstrap leaves: its log in the target, which is the only record of the cause
    my @p = grep { !/^--/ } @ARGV;
    mkdir $p[1]; mkdir "$p[1]/debootstrap";
    open(my $dl, '>', "$p[1]/debootstrap/debootstrap.log") or die;
    print {$dl} "E: shim: the cause of the failure is in this log\n";
    close $dl;
    exit 7;
}
my @pos = grep { !/^--/ } @ARGV;
my ($suite, $target, $url) = @pos;
die "no file:// url: $url" unless $url =~ m{^file://(/.*)$};
my $repo = $1;
die "no --no-check-gpg" unless grep { $_ eq '--no-check-gpg' } @ARGV;
die "SOURCE_DATE_EPOCH not set" unless ($ENV{SOURCE_DATE_EPOCH} || '') =~ /^\d+$/;
open(my $rel, '<', "$repo/dists/$suite/Release") or die "no Release";
my $idx = "$repo/dists/$suite/main/binary-amd64/Packages";
open(my $pk, '<', $idx) or die "no Packages";
local $/ = "\n\n";
mkdir $target; mkdir "$target/var"; mkdir "$target/var/lib"; mkdir "$target/var/lib/dpkg";
open(my $st, '>', "$target/var/lib/dpkg/status") or die;
# What the real tool installs: the --include roots, every Essential and Priority: required package, and the real
# packages their Depends and Pre-Depends name (the first alternative that exists; a version or :arch is ignored).
# It does not follow Provides: a virtual name resolves to nothing. SHIM_DROP=name leaves one package out (a tool
# that installed less than asked).
my (%by, @order);
while (my $s = <$pk>) {
    next unless $s =~ /\n\n\z/;    # as the real reader: a last stanza with no blank line after it is not seen
    my %f = $s =~ /^([A-Za-z0-9-]+):\s*(.*)$/mg;
    next unless $f{Package};
    $by{ $f{Package} } = \%f;
    push @order, $f{Package};
}
my %want;
my @q = ((map { split /,/ } map { s/^--include=//r } grep { /^--include=/ } @ARGV), grep { ($by{$_}{Essential} // '') eq 'yes' || ($by{$_}{Priority} // '') eq 'required' } @order);
while (defined(my $n = shift @q)) {
    next if $want{$n} || !$by{$n};
    $want{$n} = 1;
    for my $g (split /\s*,\s*/, join(', ', grep { defined } @{ $by{$n} }{qw(Pre-Depends Depends)})) {
        for my $alt (split /\s*\|\s*/, $g) {
            $alt =~ s/\s*\(.*//; $alt =~ s/:\w+$//; $alt =~ s/^\s+|\s+$//g;
            if ($by{$alt}) { push @q, $alt; last }
        }
    }
}
delete $want{ $ENV{SHIM_DROP} } if $ENV{SHIM_DROP};
for my $name (@order) {
    next unless $want{$name};
    my %f = %{ $by{$name} };
    my $file = "$repo/$f{Filename}";
    open(my $fh, '<:raw', $file) or die "no $file"; my $data = do { local $/; <$fh> }; close $fh;
    die "bad SHA256 of $file" unless sha256_hex($data) eq $f{SHA256};
    system('dpkg-deb', '-x', $file, $target) == 0 or die "dpkg-deb -x $file";
    print {$st} "Package: $f{Package}\nStatus: install ok installed\nVersion: $f{Version}\nArchitecture: $f{Architecture}\n\n";
}
close $st;
for my $d (qw(tmp run)) { mkdir "$target/$d" }
open(my $o, '>', "$target/tmp/leftover") or die; print {$o} "x"; close $o;
mkdir "$target/etc"; mkdir "$target/etc/apt";
for my $h ([ 'resolv.conf', "nameserver 203.0.113.53\n" ], [ 'hostname', "buildhost\n" ], [ 'apt/sources.list', "deb file:///build/repo trixie main\n" ]) {
    open(my $hf, '>', "$target/etc/$h->[0]") or die; print {$hf} $h->[1]; close $hf;
}
open($o, '>', "$target/etc/machine-id") or die; print {$o} "0123456789abcdef\n"; close $o;
if ($ENV{SHIM_RANDOM}) { open(my $r, '>', "$target/var/random") or die; print {$r} rand(); close $r }
mkdir "$target/boot";
exit 0;
PERL
    write_file("$dir/chroot", <<'PERL', 0755);
#!/usr/bin/perl
use strict; use warnings;
open(my $log, '>>', $ENV{SHIM_LOG} || '/dev/null') or die;
print {$log} "chroot @ARGV\n";
my ($tree, $cmd, $c, $k, $ver) = @ARGV;
open(my $o, '>>', "$tree/boot/initrd.img-$ver") or die; print {$o} "efivarfs-in-it\n"; close $o;
exit 0;
PERL
    write_file("$dir/mksquashfs", <<'PERL', 0755);
#!/usr/bin/perl
use strict; use warnings;
open(my $log, '>>', $ENV{SHIM_LOG} || '/dev/null') or die;
print {$log} "mksquashfs @ARGV\n";
my ($src, $out) = @ARGV;
my $epoch = 0;
for my $i (0 .. $#ARGV) { $epoch = $ARGV[$i + 1] if $ARGV[$i] eq '-all-time' }
exit system('tar', '--sort=name', "--mtime=\@$epoch", '--owner=0', '--group=0', '--numeric-owner', '-cf', $out, '-C', $src, '.') >> 8;
PERL
    return $dir;
}

1;
