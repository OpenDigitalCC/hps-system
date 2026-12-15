package HPS::AuditFacts;
# The facts a person needs to choose a role for an audited machine, read from the stored hps-audit/1 document
# (docs/OPERATOR.md, "Adopt, audit, role"). Pure functions: no
# registry, no node, nothing is probed. A fact the audit does not hold is undef (unknown), never a guess.
#
# facts(\%audit) returns
#   machine   {vendor, product, serial}
#   cpu       {model, sockets, logical, virt}   virt: 1 when the CPU flags carry vmx or svm, 0 when the flags are
#                                               there and carry neither, undef when the audit holds no flags
#   memory_mib
#   disks     [{name, by_id, size_bytes, size, kind, model, transport, removable, read_only, data_candidate, content}]
#             kind: nvme, ssd, hdd, usb, unknown. data_candidate: a whole disk a pool may use: not read-only,
#             not removable, not on a USB transport.
#   disk_count, data_disk_count, largest_data_disk_bytes
#   nics      [{ifname, mac, driver, speed_mbps, physical}]  (physical ones only)
#   max_nic_mbps
#   gpus      [{slot, vendor, device, discrete}]  display-class PCI devices (lspci class names)
#   sections  {cpu, memory, block, nics, pci}: 1 when the audit holds the section at all
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use List::Util ();

my %UNIT = (K => 1024, M => 1024**2, G => 1024**3, T => 1024**4, P => 1024**5);

# _num($text): bytes of "447.1G", "512M", "1T" (1024 units, as lsblk prints them) or of a plain number of bytes;
# undef when it is neither.
sub _num ($t) {
    return unless defined $t && !ref $t && $t =~ /\A\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTP])?i?B?\s*\z/i;
    my ($n, $u) = ($1, $2);
    return int($n * ($u ? $UNIT{ uc $u } : 1) + 0.5);
}

sub _lscpu ($cpu, $name) {
    return unless ref $cpu eq 'HASH' && ref $cpu->{lscpu} eq 'ARRAY';
    for my $e (@{ $cpu->{lscpu} }) {
        next unless ref $e eq 'HASH' && defined $e->{field};
        (my $f = $e->{field}) =~ s/:\s*$//;
        return $e->{data} if $f eq $name;
    }
    return;
}

# lsblk -J gives booleans as true/false or "1"/"0" by version; a decoded JSON boolean stringifies as 1 or 0.
sub _truthy ($v) { return defined $v && "$v" =~ /\A(?:1|true|yes)\z/i ? 1 : 0 }

sub _by_id ($text) {
    my %map;
    for my $line (split /\n/, (defined $text && !ref $text ? $text : '')) {
        next unless $line =~ /\s(\S+)\s+->\s+\.\.\/\.\.\/(\S+)\s*$/;
        push @{ $map{$2} }, $1;
    }
    return \%map;
}

sub _best_by_id ($names) {
    my @n = grep { !/-part\d+$/ } @{ $names // [] };
    my ($pref) = grep { /^(?:ata|scsi|nvme|usb|virtio)-/ } @n;
    return $pref // $n[0];
}

sub _content ($a, $name) {
    my @found;
    for my $line (split /\n/, (defined $a->{blkid} && !ref $a->{blkid} ? $a->{blkid} : '')) {
        next unless $line =~ m{^/dev/\Q$name\E(?:p?[0-9]+)?:\s*(.*)$};
        my ($type) = $1 =~ /\bTYPE="([^"]*)"/;
        push @found, $type // 'signature';
    }
    my $zp = defined $a->{zpool_import} && !ref $a->{zpool_import} ? $a->{zpool_import} : '';
    push @found, 'zpool' if $zp =~ m{\b\Q$name\E(?:p?[0-9]+)?\b};
    my %u = map { $_ => 1 } @found;
    return [ sort keys %u ];
}

sub disks ($a) {
    my $bd = ref $a->{block} eq 'HASH' && ref $a->{block}{blockdevices} eq 'ARRAY' ? $a->{block}{blockdevices} : [];
    my $map = _by_id($a->{disk_by_id});
    my @out;
    for my $d (grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'disk' } @$bd) {
        my $name = $d->{name} // next;
        my $tran = lc($d->{tran} // '');
        my $removable = _truthy($d->{rm});
        my $ro = _truthy($d->{ro});
        my $rota = $d->{rota};
        my $kind = $tran eq 'nvme' || $name =~ /^nvme/ ? 'nvme'
                 : $tran eq 'usb' ? 'usb'
                 : defined $rota && _truthy($rota) ? 'hdd'
                 : defined $rota && "$rota" =~ /\A(?:0|false)\z/i ? 'ssd'
                 : 'unknown';
        my $bytes = _num($d->{size});
        push @out, {
            name => $name, by_id => _best_by_id($map->{$name}), size_bytes => $bytes, size => $d->{size},
            kind => $kind, model => $d->{model}, transport => (length $tran ? $tran : undef),
            removable => $removable, read_only => $ro,
            data_candidate => ($ro || $removable || $tran eq 'usb' || !$bytes) ? 0 : 1,
            content => _content($a, $name),
        };
    }
    return @out;
}

sub nics ($a) {
    my $n = ref $a->{net} eq 'HASH' && ref $a->{net}{nics} eq 'ARRAY' ? $a->{net}{nics} : [];
    my @out;
    for my $e (grep { ref $_ eq 'HASH' } @$n) {
        next unless _truthy($e->{physical});
        my $s = $e->{speed};
        push @out, { ifname => $e->{ifname}, mac => $e->{mac}, driver => $e->{driver},
            speed_mbps => (defined $s && !ref $s && $s =~ /\A[0-9]+\z/ ? $s + 0 : undef), physical => 1 };
    }
    return @out;
}

sub gpus ($a) {
    my @out;
    my $text = defined $a->{pci} && !ref $a->{pci} ? $a->{pci} : '';
    for my $line (split /\n/, $text) {
        my ($slot, $class, $vendor, $device) = $line =~ /^(\S+)\s+"([^"]*)"\s+"([^"]*)"\s+"([^"]*)"/ or next;
        next unless $class =~ /\A(?:VGA compatible controller|3D controller|Display controller)\z/;
        push @out, { slot => $slot, vendor => $vendor, device => $device,
            discrete => ($vendor =~ /\bNVIDIA\b|\[AMD\/ATI\]|\bAdvanced Micro Devices\b|\bATI Technologies\b/i ? 1 : 0) };
    }
    return @out;
}

sub facts ($a) {
    return unless ref $a eq 'HASH';
    my $dmi = ref $a->{dmi} eq 'HASH' ? $a->{dmi} : {};
    my $flags = _lscpu($a->{cpu}, 'Flags');
    my $virt = defined $flags ? ($flags =~ /(?:\A|\s)(?:vmx|svm)(?:\s|\z)/ ? 1 : 0) : undef;
    my $kb = ref $a->{memory} eq 'HASH' ? $a->{memory}{MemTotal} : undef;
    my @disks = disks($a);
    my @data = grep { $_->{data_candidate} } @disks;
    my $largest = @data ? List::Util::max(map { $_->{size_bytes} } @data) : undef;
    my @nics = nics($a);
    my @speeds = grep { defined } map { $_->{speed_mbps} } @nics;
    my $fast = @speeds ? List::Util::max(@speeds) : undef;
    my $logical = _lscpu($a->{cpu}, 'CPU(s)');
    return {
        machine => { vendor => $dmi->{sys_vendor}, product => $dmi->{product_name}, serial => $dmi->{product_serial} },
        cpu => { model => scalar(_lscpu($a->{cpu}, 'Model name')), sockets => scalar(_lscpu($a->{cpu}, 'Socket(s)')),
                 logical => (defined $logical && $logical =~ /\A[0-9]+\z/ ? $logical + 0 : undef), virt => $virt },
        memory_mib => (defined $kb && !ref $kb && $kb =~ /\A[0-9]+\z/ ? int($kb / 1024) : undef),
        disks => \@disks, disk_count => scalar(@disks), data_disk_count => scalar(@data),
        largest_data_disk_bytes => $largest,
        nics => \@nics, max_nic_mbps => $fast,
        gpus => [ gpus($a) ],
        sections => {
            cpu => (defined $flags ? 1 : 0), memory => (defined $kb ? 1 : 0),
            block => (ref $a->{block} eq 'HASH' && ref $a->{block}{blockdevices} eq 'ARRAY' ? 1 : 0),
            nics => (ref $a->{net} eq 'HASH' && ref $a->{net}{nics} eq 'ARRAY' ? 1 : 0),
            pci => (defined $a->{pci} && !ref $a->{pci} && length $a->{pci} ? 1 : 0),
        },
    };
}

1;
