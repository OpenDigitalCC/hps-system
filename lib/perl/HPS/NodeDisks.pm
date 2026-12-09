package HPS::NodeDisks;
# The disk facts of a running host (hps-node disks HOST): the document the node script node-disks prints, as facts and as text.
#
# The text keeps the audit's own form (HPS::Onboard::_audit_disks: the by-id name, size and model, what blkid and `zpool import`
# show on the disk) and adds, under each disk, its serial, whether it is rotational, its partition table, and what uses it now: a
# mount, an array, an imported pool, a machine. Nothing here reads or writes the registry, and the stored audit is not touched.
use strict;
use warnings;
use feature qw(signatures);
no warnings qw(experimental::signatures);
use JSON::PP ();
use HPS::Onboard ();

# facts($doc): [{name, by_id => [..], size, model, serial, rotational, pttype, content => [..], in_use => [..]}] for each disk
sub facts ($doc) {
    return [] unless ref $doc eq 'HASH';
    my $bd = ref $doc->{block} eq 'HASH' && ref $doc->{block}{blockdevices} eq 'ARRAY' ? $doc->{block}{blockdevices} : [];
    my $map = HPS::Onboard::_by_id_map($doc->{disk_by_id});
    my @out;
    for my $d (grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'disk' } @$bd) {
        my $name  = $d->{name} // '';
        my $names = $map->{$name} // [];
        my @all   = ($d, _descendants($d));
        my @use;
        for my $x (@all) {
            for my $m (_mounts($x)) { push @use, "mounted at $m (" . ($x->{name} // '?') . ")" }
        }
        for my $x (@all) {
            next if $x == $d;
            my $t = $x->{type} // '';
            push @use, "$t " . ($x->{name} // '?') if $t =~ /^(?:raid\d*|md|lvm|crypt|dm)/ || $t =~ /^linear$/;
        }
        push @use, _md_use($doc->{mdstat}, $name, $names);
        push @use, _pool_use($doc->{zpool_status}, $name, $names);
        push @use, _guest_use($doc->{guests}, $name, $names);
        my %seen;
        push @out, {
            name       => $name,
            by_id      => [ grep { !/-part\d+$/ } @$names ],
            best_by_id => HPS::Onboard::_best_by_id($names),
            size       => $d->{size},
            model      => $d->{model},
            serial     => $d->{serial},
            rotational => _bool($d->{rota}),
            pttype     => $d->{pttype},
            content    => [ HPS::Onboard::_disk_content($name, $names, $doc) ],
            in_use     => [ grep { !$seen{$_}++ } @use ],
        };
    }
    return \@out;
}

sub _bool ($v) {
    return undef unless defined $v;
    return ($v eq '1' || $v eq 'true' || (ref $v && $v) ) ? JSON::PP::true : JSON::PP::false;
}

sub _descendants ($d) {
    my @r;
    for my $c (@{ ref $d->{children} eq 'ARRAY' ? $d->{children} : [] }) {
        next unless ref $c eq 'HASH';
        push @r, $c, _descendants($c);
    }
    return @r;
}

sub _mounts ($x) {
    my @m = ref $x->{mountpoints} eq 'ARRAY' ? @{ $x->{mountpoints} } : ();
    push @m, $x->{mountpoint} if defined $x->{mountpoint};
    return grep { defined $_ && length $_ } @m;
}

# md: a line of /proc/mdstat names its member partitions: "md0 : active raid1 sdb1[1] sda1[0]"
sub _md_use ($text, $name, $names) {
    my @r;
    for my $line (split /\n/, (defined $text && !ref $text ? $text : '')) {
        next unless $line =~ /^(md\S+)\s*:\s*(.*)$/;
        my ($md, $rest) = ($1, $2);
        push @r, "array $md" if $rest =~ /\b\Q$name\E(?:p?\d+)?\[\d+\]/;
    }
    return @r;
}

# imported pools: `zpool status -P` lists each device path under its pool
sub _pool_use ($text, $name, $names) {
    my (@r, $pool);
    for my $line (split /\n/, (defined $text && !ref $text ? $text : '')) {
        if ($line =~ /^\s*pool:\s*(\S+)/) { $pool = $1; next }
        next unless defined $pool && $line =~ m{(/dev/\S+)};
        push @r, "imported pool $pool" if _path_is_disk($1, $name, $names);
    }
    return @r;
}

sub _guest_use ($list, $name, $names) {
    my @r;
    for my $g (ref $list eq 'ARRAY' ? @$list : ()) {
        next unless ref $g eq 'HASH' && defined $g->{source};
        push @r, "machine $g->{domain}" if _path_is_disk($g->{source}, $name, $names);
    }
    return @r;
}

# does a /dev path name this disk or one of its partitions, by kernel name or by by-id name?
sub _path_is_disk ($path, $name, $names) {
    return 1 if $path =~ m{\A/dev/\Q$name\E(?:p?\d+)?\z};
    for my $n (@$names) {
        (my $base = $n) =~ s/-part\d+\z//;
        return 1 if $path =~ m{\A/dev/disk/by-id/\Q$base\E(?:-part\d+)?\z};
    }
    return 0;
}

# render($doc): the text
sub render ($doc) {
    my $f = facts($doc);
    my $out = "Disks (read now; the stored audit is not changed)\n";
    $out .= "  No disks reported.\n" unless @$f;
    for my $d (@$f) {
        $out .= "  /dev/disk/by-id/$d->{best_by_id}\n";
        $out .= "    size " . HPS::Onboard::_unk($d->{size}) . ", model " . HPS::Onboard::_unk($d->{model}) . "\n";
        $out .= "    serial " . HPS::Onboard::_unk($d->{serial}) . ", "
            . (!defined $d->{rotational} ? 'rotational unknown' : $d->{rotational} ? 'rotational' : 'not rotational (SSD or NVMe)')
            . ", partition table " . (defined $d->{pttype} && length $d->{pttype} ? $d->{pttype} : 'none') . "\n";
        $out .= @{ $d->{content} } ? join('', map { "    content: $_\n" } @{ $d->{content} }) : "    content: none seen (no blkid or zpool signature)\n";
        $out .= @{ $d->{in_use} } ? join('', map { "    in use: $_\n" } @{ $d->{in_use} }) : "    in use: no\n";
    }
    return $out;
}

1;
