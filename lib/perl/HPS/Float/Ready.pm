package HPS::Float::Ready;
# What a warm boot server instance holds, as the layer can tell (docs/adr/0013-the-boot-server-floats.md, piece 4). The beacon says ready: yes
# only when all four hold:
#   state      the replica verified and holds the float key (HPS::Float::local_state decides that; a missing one is named here as "state")
#   code       <state>/hps-system holds the scripts of a code the seed record (<state>/ips-seed.meta, code_sha256) names
#   image      bootstrap.conf names IPS_IMAGE and IPS_IMAGE_SHA256 and <state>/image-loaded (written by bootstrap-ips-load) records that the
#              archive of that sha256 is loaded into the container store, with the image id the store gave it
#   resources  <state>/srv/hps-resources/.ips-resources/complete (written by bootstrap-ips-resources when a delivery completed) names the
#              sets and the manifest, and every file, directory and link the sets' .want records list is there; on a host with no srv the
#              same record is read in <state>/resources.warm
# Core Perl only: the layer carries this module. check() reads files; it runs no program and writes nothing.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

our $MAX_NAMED = 5;    # the files named in a "resources" line; the rest are counted

sub _kv ($file) {
    my %c;
    open(my $fh, '<', $file) or return;
    while (my $l = <$fh>) {
        chomp $l;
        $c{$1} = $2 if $l =~ /\A([A-Za-z][A-Za-z0-9_]*)=(.*)\z/;
    }
    close $fh;
    return \%c;
}

sub _conf ($file) {
    my %c;
    open(my $fh, '<', $file) or return \%c;
    while (my $l = <$fh>) {
        chomp $l;
        $c{$1} = $2 if $l =~ /\A([A-Z][A-Z0-9_]*)="?([A-Za-z0-9_.\/:@%+, -]*)"?\z/;
    }
    close $fh;
    return \%c;
}

# code($state): { id (16 hex digits), sha256 } or undef and the reason
sub code ($state) {
    my $m = _kv("$state/ips-seed.meta");
    return (undef, 'no seed record (ips-seed.meta): the code was never put there') unless $m;
    my $sha = $m->{code_sha256} // $m->{hps_system_sha256};
    return (undef, 'the seed record names no code') unless defined $sha && $sha =~ /\A[0-9a-f]{64}\z/;
    return (undef, 'hps-system/scripts/run-hps.sh is not there') unless -x "$state/hps-system/scripts/run-hps.sh";
    return ({ sha256 => $sha, id => substr($sha, 0, 16) });
}

# image($state, $conf): { sha256, id } or undef and the reason
sub image ($state, $conf) {
    my ($name, $sha) = @{$conf}{qw(IPS_IMAGE IPS_IMAGE_SHA256)};
    return (undef, 'bootstrap.conf names no boot server image (ips-image)') unless defined $name && length $name && defined $sha && $sha =~ /\A[0-9a-f]{64}\z/;
    my $m = _kv("$state/image-loaded");
    return (undef, 'the image is not loaded into the container store (bootstrap-ips-load)')
        unless $m && defined $m->{archive_sha256} && defined $m->{image_id} && length $m->{image_id};
    return (undef, "the image loaded is another one than bootstrap.conf names (loaded $m->{archive_sha256}, named $sha)") unless $m->{archive_sha256} eq $sha;
    return (undef, "the image loaded is $m->{image}, bootstrap.conf names $name") unless !defined $m->{image} || $m->{image} eq $name;
    return ({ sha256 => $sha, id => $m->{image_id} });
}

# resources_root($state): the directory that holds the resources: <state>/srv/hps-resources, or <state>/resources.warm on a warm host that has
# no srv (bootstrap-ips-resources puts them there; the seed that makes srv moves them). srv/hps-resources wins when it holds a delivery record.
sub resources_root ($state) {
    my $srv = "$state/srv/hps-resources";
    return $srv if -e "$srv/.ips-resources/complete" || !-d "$state/resources.warm";
    return "$state/resources.warm";
}

# resources($state): { manifest, sets[] } or undef and the reason; a reason names the files that are not there
sub resources ($state) {
    my $root = resources_root($state);
    my $rec = "$root/.ips-resources";
    my $m = _kv("$rec/complete");
    return (undef, 'no complete delivery is recorded (ips-resources --all)') unless $m && defined $m->{manifest_sha256} && length($m->{sets} // '');
    my @sets = grep { /\A[a-z][a-z0-9-]{0,31}\z/ } split /,/, $m->{sets};
    my ($n, @gone) = (0);
    for my $s (@sets) {
        open(my $fh, '<', "$rec/$s.want") or do { push @gone, "(record of set $s)"; $n++; next };
        while (my $l = <$fh>) {
            chomp $l;
            my ($kind, $p) = split /\t/, $l;
            next unless defined $p && $kind =~ /\A[DLF]\z/ && $p !~ /(?:\A|\/)\.\.(?:\/|\z)/ && $p !~ m{\A/};
            my $f = "$root/$p";
            my $ok = $kind eq 'D' ? -d $f : $kind eq 'L' ? -l $f : -f $f;
            next if $ok;
            $n++;
            push @gone, $p if @gone < $MAX_NAMED;
        }
        close $fh;
    }
    return (undef, "$n of the files of the sets are not there: " . join(', ', @gone) . ($n > @gone ? ", and " . ($n - @gone) . ' more' : '')) if $n;
    return ({ manifest => $m->{manifest_sha256}, sets => \@sets });
}

# check($state, conf => FILE): { missing => [ [name, reason] ... ], code, image, resources } where the last three are the ids held (or undef)
sub check ($state, %o) {
    my $conf = _conf($o{conf} // '/hps-persist/bootstrap.conf');
    my (%r, @missing);
    for my $w (['code', sub { code($state) }], ['image', sub { image($state, $conf) }], ['resources', sub { resources($state) }]) {
        my ($v, $why) = $w->[1]->();
        $r{ $w->[0] } = $v;
        push @missing, [ $w->[0], $why ] unless $v;
    }
    $r{missing} = \@missing;
    return \%r;
}

1;
