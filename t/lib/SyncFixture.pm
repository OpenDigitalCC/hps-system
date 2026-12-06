package SyncFixture;
# A fake Debian archive laid out as the real one (dists/<suite>/InRelease, Release, main/binary-amd64/Packages.xz,
# pool/main/...), signed with a throw-away key, served from files (file:// bases), for t/521-bootstrap-sync.t.
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Temp qw(tempdir);

sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or die "$f: $!"; local $/; my $t = <$h>; close $h; return $t }
sub spit { my ($f, $t) = @_; open(my $h, '>:raw', $f) or die "$f: $!"; print {$h} $t; close $h }
sub sh { my @c = @_; system(@c) == 0 or die "failed: @c\n" }

# new(root): makes <root>/gnupg and the keyring <root>/keyring.gpg; a second key for a wrong signature
sub new {
    my ($class, $root, %o) = @_;
    my $self = bless { root => $root, pk => {}, date => 'Sun, 06 Dec 2026 12:00:00 UTC', valid => 'Sun, 13 Dec 2026 12:00:00 UTC' }, $class;
    $self->{keys} = [ map { $self->genkey($_) } qw(good bad) ];
    sh('sh', '-c', "GNUPGHOME=$root/gnupg-good gpg --batch --quiet --export > $root/keyring.gpg");
    sh('sh', '-c', "GNUPGHOME=$root/gnupg-bad gpg --batch --quiet --export > $root/keyring-bad.gpg");
    return $self;
}

sub genkey {
    my ($self, $n) = @_;
    my $h = "$self->{root}/gnupg-$n";
    make_path($h);
    chmod 0700, $h;
    sh('sh', '-c', "GNUPGHOME=$h gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-generate-key 'hps test $n <t\@example.org>' rsa2048 sign never > /dev/null 2>&1");
    return $n;
}

# add(suite => [ {name, version, depends, priority, essential, arch} ]): packages of a suite; base is mirror|security
sub add {
    my ($self, $base, $suite, @pk) = @_;
    $self->{suites}{$suite} = { base => $base, pk => [ @{ $self->{suites}{$suite}{pk} // [] }, @pk ] };
    return $self;
}

sub base_dir { my ($self, $base) = @_; return "$self->{root}/$base" }
sub url { my ($self, $base) = @_; return 'file://' . $self->base_dir($base) }

sub deb {
    my ($self, $base, $p) = @_;
    my $arch = $p->{arch} // 'amd64';
    my $name = $p->{name};
    my $rel = "pool/main/" . substr($name, 0, 1) . "/$name/${name}_$p->{version}_$arch.deb";
    my $dst = $self->base_dir($base) . "/$rel";
    my $tmp = "$self->{root}/tmp-$name-$p->{version}";
    make_path("$tmp/DEBIAN", "$tmp/usr/share/doc/$name");
    spit("$tmp/usr/share/doc/$name/note", "$name $p->{version}\n");
    my %c = (Package => $name, Version => $p->{version}, Architecture => $arch, Maintainer => 'test <t@example.org>',
        Description => "test package $name", Section => 'misc', Priority => $p->{priority} // 'optional');
    $c{Depends} = $p->{depends} if defined $p->{depends};
    $c{Essential} = 'yes' if $p->{essential};
    $c{Provides} = $p->{provides} if defined $p->{provides};
    spit("$tmp/DEBIAN/control", join('', map { "$_: $c{$_}\n" } sort keys %c));
    make_path($dst =~ s{/[^/]+\z}{}r);
    sh('dpkg-deb', '--root-owner-group', '-b', $tmp, $dst) if !-e $dst;
    sh('rm', '-rf', $tmp);
    return ($rel, \%c);
}

# build(): writes every suite: pool, Packages.xz, Release, InRelease (signed by key good)
sub build {
    my ($self, %o) = @_;
    for my $suite (sort keys %{ $self->{suites} }) {
        my $s = $self->{suites}{$suite};
        my $d = $self->base_dir($s->{base}) . "/dists/$suite";
        make_path("$d/main/binary-amd64");
        my $pk = '';
        for my $p (@{ $s->{pk} }) {
            my ($rel, $c) = $self->deb($s->{base}, $p);
            my $f = $self->base_dir($s->{base}) . "/$rel";
            my %c = (%$c, Filename => $rel, Size => -s $f, SHA256 => sha256_hex(slurp($f)));
            $pk .= join('', map { "$_: $c{$_}\n" } sort keys %c) . "\n";
        }
        spit("$d/main/binary-amd64/Packages", $pk);
        sh('sh', '-c', "xz -9 -c $d/main/binary-amd64/Packages > $d/main/binary-amd64/Packages.xz");
        $self->release($suite, %o);
    }
    return $self;
}

sub release {
    my ($self, $suite, %o) = @_;
    my $s = $self->{suites}{$suite};
    my $d = $self->base_dir($s->{base}) . "/dists/$suite";
    my $px = slurp("$d/main/binary-amd64/Packages.xz");
    my $pl = slurp("$d/main/binary-amd64/Packages");
    my $text = "Origin: Test\nLabel: Test\nSuite: stable\nCodename: " . ($o{codename}{$suite} // $suite) . "\nDate: " . ($o{date} // $self->{date}) . "\n"
        . (defined $o{valid_until} ? "Valid-Until: $o{valid_until}\n" : "Valid-Until: $self->{valid}\n")
        . "Architectures: amd64\nComponents: main\nSHA256:\n"
        . sprintf(" %s %d main/binary-amd64/Packages.xz\n", sha256_hex($px), length $px)
        . sprintf(" %s %d main/binary-amd64/Packages\n", sha256_hex($pl), length $pl);
    spit("$d/Release", $text);
    my $key = $o{key} // 'good';
    unlink "$d/InRelease";
    sh('sh', '-c', "GNUPGHOME=$self->{root}/gnupg-$key gpg --batch --quiet --yes --clearsign -o $d/InRelease $d/Release");
    return;
}

1;
