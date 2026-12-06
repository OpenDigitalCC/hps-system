package HPS::Vendor;
# The vendor tools the boot server carries for its nodes: proprietary programs that are
# not part of the repository and not part of a node image (docs/STORAGE-CONTROLLER.md).
# They sit under <resources>/vendor/<vendor>/<file> with <file>.sha256 beside each, are
# served at /vendor/<vendor>/<file>, and a node fetches one over http from the boot
# server and checks it against the sha256 the operator tool hands it.
#
# A file without a checksum file is not a vendor tool: find() and check() refuse it, and
# add() never writes a file it could not verify. Nothing here changes the bytes of a file.
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);
use Digest::SHA ();
use File::Basename ();
use File::Copy ();
use File::Path ();

package HPS::Vendor::Error {
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

my $NAME_RE   = qr/\A[a-z0-9][a-z0-9._+-]{0,127}\z/;
my $VENDOR_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;

sub _fail ($kind, $msg) { die HPS::Vendor::Error->new($kind, $msg) }

sub new ($class, %opt) {
    return bless {
        resources => $opt{resources} // $ENV{HPS_RESOURCES} // (($ENV{HPS_BASE} // '/srv') . '/hps-resources'),
    }, $class;
}

sub dir ($self, $vendor) {
    _fail('usage', "vendor name '$vendor' does not match $VENDOR_RE") unless $vendor =~ $VENDOR_RE;
    return "$self->{resources}/vendor/$vendor";
}

sub _sha256_file ($path) {
    open(my $fh, '<:raw', $path) or _fail('failed', "cannot read $path: $!");
    my $d = Digest::SHA->new(256);
    $d->addfile($fh);
    close $fh;
    return $d->hexdigest;
}

# The sha256 a .sha256 file holds: its first 64 hex digits (the form sha256sum writes).
sub _read_sum ($path) {
    open(my $fh, '<', $path) or _fail('failed', "cannot read $path: $!");
    my $line = <$fh> // '';
    close $fh;
    my ($hex) = $line =~ /\A([0-9a-fA-F]{64})(?:\s|\z)/;
    _fail('refused', "$path does not start with a 64-hex sha256") unless defined $hex;
    return lc $hex;
}

# check($vendor): every file of the vendor's directory has a .sha256 and its bytes match it;
# every .sha256 has its file. Returns [{name, sha256, ok, problem}]; dies refused when the
# directory is missing.
sub check ($self, $vendor) {
    my $dir = $self->dir($vendor);
    _fail('notfound', "$dir does not exist") unless -d $dir;
    opendir(my $dh, $dir) or _fail('failed', "cannot read $dir: $!");
    my @names = sort grep { !/\A\./ } readdir $dh;
    closedir $dh;
    my @rows;
    my %is_sum = map { $_ => 1 } grep { /\.sha256\z/ } @names;
    for my $n (@names) {
        if ($n =~ /\.sha256\z/) {
            (my $f = $n) =~ s/\.sha256\z//;
            push @rows, { name => $f, ok => 0, problem => "$n has no file $f" } unless -f "$dir/$f";
            next;
        }
        my $row = { name => $n, ok => 0 };
        if (!$is_sum{"$n.sha256"}) {
            $row->{problem} = 'no checksum file (a file without one is not served as a vendor tool)';
        }
        else {
            my $want = eval { _read_sum("$dir/$n.sha256") };
            if (!defined $want) { $row->{problem} = ref $@ ? $@->message : $@ }
            else {
                my $got = _sha256_file("$dir/$n");
                $row->{sha256} = $got;
                if ($got eq $want) { $row->{ok} = 1 } else { $row->{problem} = "sha256 differs from $n.sha256" }
            }
        }
        push @rows, $row;
    }
    return \@rows;
}

# find($vendor, $pattern): the one verified file of the vendor's directory whose name matches
# the pattern; {name, path, sha256}. Refused when none, when more than one, when it has no
# checksum file, or when its bytes do not match it.
sub find ($self, $vendor, $pattern) {
    my $dir = $self->dir($vendor);
    my $rows = eval { $self->check($vendor) };
    _fail('refused', "the vendor tool is not on this boot server: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r)) unless $rows;
    my @m = grep { $_->{name} =~ $pattern } @$rows;
    _fail('refused', "no file matching $pattern in $dir (hps-vendor add $vendor <file> --sha256 <hex>)") unless @m;
    _fail('refused', "more than one file matches $pattern in $dir (" . join(', ', map { $_->{name} } @m) . "): remove the older") if @m > 1;
    my $r = $m[0];
    _fail('refused', "$r->{name}: $r->{problem}") unless $r->{ok};
    return { name => $r->{name}, path => "$dir/$r->{name}", sha256 => $r->{sha256} };
}

# add($vendor, $file, sha256 => HEX): copy $file into the vendor directory under its own name and
# write <name>.sha256. The sha256 is required and is the one the operator holds from the vendor's
# own index (docs/STORAGE-CONTROLLER.md): a file whose bytes do not give it is refused and nothing is
# written. An existing file of that name with other bytes is refused (never replaced).
sub add ($self, $vendor, $file, %a) {
    my $want = $a{sha256};
    _fail('usage', 'add needs --sha256 (the checksum the vendor publishes); a file is never added unverified') unless defined $want;
    _fail('usage', '--sha256 is not 64 hex digits') unless $want =~ /\A[0-9a-fA-F]{64}\z/;
    $want = lc $want;
    my $name = File::Basename::basename($file);
    _fail('usage', "file name '$name' does not match $NAME_RE") unless $name =~ $NAME_RE && $name !~ /\.sha256\z/ && $name !~ /\.\./;
    _fail('notfound', "$file is not a file") unless -f $file;
    my $got = _sha256_file($file);
    _fail('refused', "sha256 of $file is $got, not $want: nothing was written") unless $got eq $want;
    my $dir = $self->dir($vendor);
    File::Path::make_path($dir, { mode => 0755 });
    my $dest = "$dir/$name";
    if (-e $dest) {
        _fail('refused', "$dest exists with other bytes: remove it first") unless _sha256_file($dest) eq $got;
    }
    else {
        my $tmp = "$dest.part.$$";
        File::Copy::copy($file, $tmp) or _fail('failed', "cannot copy $file to $tmp: $!");
        chmod 0644, $tmp;
        rename $tmp, $dest or do { unlink $tmp; _fail('failed', "cannot rename $tmp to $dest: $!") };
    }
    open(my $fh, '>', "$dest.sha256.part.$$") or _fail('failed', "cannot write the checksum file: $!");
    print {$fh} "$got  $name\n";
    close $fh or _fail('failed', "cannot write the checksum file: $!");
    chmod 0644, "$dest.sha256.part.$$";
    rename "$dest.sha256.part.$$", "$dest.sha256" or _fail('failed', "cannot rename the checksum file: $!");
    return { name => $name, path => $dest, sha256 => $got };
}

1;
