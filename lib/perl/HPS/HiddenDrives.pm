package HPS::HiddenDrives;
# The physical drives a storage controller holds and does not present to the OS
# as a disk (a masked hpsa device, a RAID member, a drive behind a controller
# that lists it to smartctl and to the enclosure but not to the kernel's block
# layer). Presence and visibility only: no serial number, WWN, firmware
# revision, SMART data or capability of such a drive is read, kept or shown.
#
# Sources, in this order (each one is recorded, with its result, in the list):
#   kernel   the driver's own device messages (hpsa: added/removed/masked),
#            read from the stored dmesg and from the device lines the node kept
#            before it trimmed the log (audit key hidden_sources.kernel_lines)
#   smartctl what the node's read-only identity queries (smartctl --scan,
#            -d cciss,N / -d megaraid,N -i) found: audit key
#            hidden_sources.smartctl, already stripped of identifiers
#   sysfs    SAS end devices the kernel knows and has no SCSI target for
#   ses      enclosure slots with a drive in them and no SCSI device
# The node script (node-manager/nixos-26/audit/hps-audit.sh) collects the last
# three; this module reads the kernel source, merges all four into one record
# per drive and renders the result. derive() is a pure function of an audit
# document, so an audit stored before the check gets its list at display time
# from the kernel messages it holds.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

my %WHY_TEXT = (
    masked        => 'masked by the driver',
    member        => 'member of a logical volume',
    hot_spare     => 'hot spare',
    unconfigured  => 'unconfigured',
    unknown       => 'not presented, reason unknown',
);

sub _trim ($s) { return '' unless defined $s; $s =~ s/^\s+//; $s =~ s/\s+\z//; return $s }

# "Samsung SSD 870 EVO" and "samsung  ssd 870": one comparable form.
sub _norm_model ($m) { my $n = lc _trim($m); $n =~ s/\s+/ /g; return $n }

# One name for two spellings of a model: the kernel cuts a model at 16 characters,
# so one may be the start of the other.
sub _same_model ($x, $y) {
    my ($p, $q) = (_norm_model($x), _norm_model($y));
    return 0 unless length $p >= 4 && length $q >= 4;
    return 1 if $p eq $q;
    my ($s, $l) = length $p < length $q ? ($p, $q) : ($q, $p);
    return index($l, $s) == 0 ? 1 : 0;
}

sub human_size ($bytes) {
    return '' unless defined $bytes && !ref $bytes && $bytes =~ /^\d+\z/ && $bytes > 0;
    return sprintf('%.0f GB', $bytes / 1e9) if $bytes < 1e12;
    my $t = sprintf('%.1f', $bytes / 1e12);
    $t =~ s/\.0\z//;
    return "$t TB";
}

# ---- the kernel source ---------------------------------------------------------

# parse_kernel(\@lines): {records => {key => {...}}, hosts => {host => pci}} for the
# hpsa device messages in the lines, the last message about a device deciding its
# state. A line is "[time] hpsa 0000:03:00.0: scsi 0:0:1:0: masked Direct-Access
# HP EG0300FCVBF PHYS DRV SSDSmartPathCap- En- Exp=0".
sub parse_kernel ($lines) {
    my (%dev, %host_pci, @order);
    for my $line (grep { defined && !ref } @{ $lines // [] }) {
        next unless $line =~ /\bhpsa (\S+): scsi (\d+):(\d+):(\d+):(\d+): (added|removed|masked)\s+(\S+)\s+(.*?)\s*$/;
        my ($pci, $h, $b, $t, $l, $state, $type, $rest) = ($1, $2, $3, $4, $5, $6, $7, $8);
        $rest =~ s/\s+SSDSmartPathCap.*\z//;
        my ($vendor, $model, $descr) = ('', '', '');
        if ($rest =~ /^(\S+)\s+(.+?)\s+(PHYS DRV|RAID-\S+|RAID|[Cc]ontroller|[Ee]nclosure|\S+)\z/) { ($vendor, $model, $descr) = ($1, $2, $3) }
        elsif ($rest =~ /^(\S+)\s+(.+)\z/) { ($vendor, $model) = ($1, $2) }
        $host_pci{$h} = $pci;
        my $key = "$pci $h:$b:$t:$l";
        push @order, $key unless $dev{$key};
        $dev{$key} = { pci => $pci, host => $h, address => "$h:$b:$t:$l", target => $t + 0, state => $state, type => $type,
                       vendor => _trim($vendor), model => _trim($model), descr => _trim($descr) };
    }
    return { records => \%dev, order => \@order, hosts => \%host_pci };
}

sub _is_physical ($d) { return ($d->{type} eq 'Direct-Access' || $d->{descr} =~ /PHYS/) ? 1 : 0 }

# ---- merge -----------------------------------------------------------------------

sub _lsblk_disks ($a) {
    my $bd = ref $a->{block} eq 'HASH' && ref $a->{block}{blockdevices} eq 'ARRAY' ? $a->{block}{blockdevices} : [];
    return grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'disk' } @$bd;
}

sub _pci_names ($a) {
    my %n;
    for my $line (split /\n/, (defined $a->{pci} && !ref $a->{pci} ? $a->{pci} : '')) {
        my ($slot, @q) = $line =~ /^(\S+)\s+"([^"]*)"\s+"([^"]*)"\s+"([^"]*)"/ or next;
        next unless $q[0] =~ /RAID|SAS|SATA|Serial Attached|Non-Volatile|Mass storage|SCSI/i;
        $slot =~ s/^[0-9a-f]{4}://i;
        $n{lc $slot} = "$q[1] $q[2]";
    }
    return \%n;
}

sub _controller ($pci, $driver, $names, $kmodel) {
    my %c = (pci => $pci // 'unknown');
    $c{driver} = $driver if defined $driver && length $driver;
    my $short = defined $pci ? lc($pci) : '';
    $short =~ s/^[0-9a-f]{4}://;
    my $model = $names->{$short};
    $model = $kmodel if !defined $model && defined $kmodel && length $kmodel;
    $c{model} = $model if defined $model;
    return \%c;
}

sub _source_status ($src, $name) {
    # {name, status (ok | not available), reason, found}
    return { name => $name, status => 'not available', reason => 'the node did not report this source', found => 0 }
        unless ref $src eq 'HASH';
    my $st = defined $src->{status} && length $src->{status} ? $src->{status} : 'not available';
    return { name => $name, status => $st, (defined $src->{reason} && length $src->{reason} ? (reason => $src->{reason}) : ()), found => 0 };
}

# merge($audit): the structured list from the audit's kernel messages and node
# sources. Returns {count, drives => [...], sources => [...]}.
sub merge ($a) {
    my $hs = ref $a->{hidden_sources} eq 'HASH' ? $a->{hidden_sources} : {};
    my @klines = (@{ ref $hs->{kernel_lines} eq 'ARRAY' ? $hs->{kernel_lines} : [] }, @{ ref $a->{dmesg} eq 'ARRAY' ? $a->{dmesg} : [] });
    my %seen;
    @klines = grep { defined && !ref && !$seen{$_}++ } @klines;
    my $kern = parse_kernel(\@klines);
    my $names = _pci_names($a);

    # context from the kernel: controller models, logical volumes presented
    my (%kmodel, %lv_on, @kvisible);
    for my $key (@{ $kern->{order} }) {
        my $d = $kern->{records}{$key};
        next if $d->{state} eq 'removed';
        $kmodel{ $d->{pci} } = "$d->{vendor} $d->{model}" if $d->{descr} =~ /controller/i;
        $lv_on{ $d->{pci} } = 1 if $d->{descr} =~ /^RAID/;
        push @kvisible, $d if $d->{state} eq 'added' && _is_physical($d);
    }
    my @lsblk_lv = grep { ($_->{model} // '') =~ /LOGICAL VOLUME/i } _lsblk_disks($a);
    my $any_lv = (@lsblk_lv || keys %lv_on) ? 1 : 0;

    my @drives;
    my @masked = map { $kern->{records}{$_} } grep { my $d = $kern->{records}{$_}; $d->{state} eq 'masked' && _is_physical($d) } @{ $kern->{order} };
    for my $d (@masked) {
        my $why = 'masked';
        my $txt = $WHY_TEXT{masked} . ' (hpsa)';
        $txt .= '; the controller presents a logical volume, so it is probably a member or a spare' if $lv_on{ $d->{pci} } || (!keys %lv_on && @lsblk_lv);
        push @drives, {
            controller => _controller($d->{pci}, 'hpsa', $names, $kmodel{ $d->{pci} }),
            scsi_address => $d->{address}, bay => $d->{target},
            vendor => $d->{vendor}, model => $d->{model},
            why => $why, why_text => $txt, sources => ['kernel'],
        };
    }

    # smartctl: the drives the controller lists, less those the OS presents
    my @src;
    my $kst = @masked ? { name => 'kernel', status => 'ok', found => scalar @masked }
            : %{ $kern->{records} } ? { name => 'kernel', status => 'ok', found => 0, reason => 'the driver masked no device' }
            :                         { name => 'kernel', status => 'not available', found => 0,
                                        reason => 'no hpsa device message in the kernel log; the other controller drivers log no per-drive message of this kind' };
    push @src, $kst;

    my $sm = ref $hs->{smartctl} eq 'HASH' ? $hs->{smartctl} : undef;
    my $sst = _source_status($sm, 'smartctl');
    if ($sm && ref $sm->{drives} eq 'ARRAY') {
        my @vis = map { { vendor => $_->{vendor}, model => $_->{model} } } _lsblk_disks($a);
        @vis = map { { vendor => $_->{vendor}, model => $_->{model} } } @kvisible unless grep { length($_->{model} // '') } @vis;
        my @cand;
        for my $sd (grep { ref $_ eq 'HASH' } @{ $sm->{drives} }) {
            my $hit;
            for my $i (0 .. $#vis) {
                next unless defined $vis[$i]{model} && _same_model($vis[$i]{model}, $sd->{model} // '');
                $hit = $i; last;
            }
            if (defined $hit) { splice @vis, $hit, 1; next }
            push @cand, $sd;
        }
        for my $sd (@cand) {
            my ($k) = grep { !$_->{_paired} && _same_model($_->{model}, $sd->{model} // '') } @drives;
            my $pci = $sd->{pci} // (defined $sd->{host} && length $sd->{host} ? $kern->{hosts}{ $sd->{host} } : undef);
            if ($k) {
                $k->{_paired} = 1;
                push @{ $k->{sources} }, 'smartctl';
                $k->{index} = $sd->{index};
                $k->{size_bytes} = $sd->{size_bytes} if defined $sd->{size_bytes};
                $k->{transport} = $sd->{transport} if defined $sd->{transport} && length $sd->{transport};
                $k->{vendor} = $sd->{vendor} if !length($k->{vendor} // '') && length($sd->{vendor} // '');
                next;
            }
            my $lv = $any_lv;
            push @drives, {
                controller => _controller($pci, $sd->{driver}, $names, undef),
                (defined $sd->{index} ? (index => $sd->{index}) : ()),
                vendor => $sd->{vendor} // '', model => $sd->{model} // '',
                (defined $sd->{size_bytes} ? (size_bytes => $sd->{size_bytes}) : ()),
                (length($sd->{transport} // '') ? (transport => $sd->{transport}) : ()),
                why => 'unknown',
                why_text => $WHY_TEXT{unknown} . ($lv ? '; the controller presents a logical volume, so it is a member, a spare or unconfigured' : ''),
                sources => ['smartctl'], _paired => 1,
            };
        }
        $sst->{found} = scalar @cand;
        $sst->{listed} = scalar @{ $sm->{drives} };
    }
    push @src, $sst;

    # sysfs (SAS end devices without a SCSI target) and SES slots: they name a bay,
    # and they add a drive only when nothing else found one.
    for my $pair (['sysfs', 'drives'], ['ses', 'slots']) {
        my ($name, $field) = @$pair;
        my $s = ref $hs->{$name} eq 'HASH' ? $hs->{$name} : undef;
        my $st = _source_status($s, $name);
        if ($s && ref $s->{$field} eq 'ARRAY') {
            my @c = grep { ref $_ eq 'HASH' } @{ $s->{$field} };
            $st->{found} = scalar @c;
            if (@c && @drives == @c) {
                for my $i (0 .. $#c) {
                    push @{ $drives[$i]{sources} }, $name;
                    $drives[$i]{slot} = $c[$i]{slot} if defined $c[$i]{slot};
                    $drives[$i]{bay} = $c[$i]{bay} if !defined $drives[$i]{bay} && defined $c[$i]{bay};
                    $drives[$i]{enclosure} = $c[$i]{enclosure} if defined $c[$i]{enclosure};
                }
                $st->{note} = 'slots paired with the drives above in order';
            }
            elsif (@c && !@drives) {
                for my $c (@c) {
                    push @drives, { controller => _controller(undef, undef, $names, undef), vendor => '', model => '',
                                    (defined $c->{slot} ? (slot => $c->{slot}) : ()), (defined $c->{bay} ? (bay => $c->{bay}) : ()),
                                    (defined $c->{enclosure} ? (enclosure => $c->{enclosure}) : ()),
                                    why => 'unknown', why_text => $WHY_TEXT{unknown}, sources => [$name] };
                }
            }
            elsif (@c) { $st->{note} = scalar(@c) . " found, not matched with the other sources' " . scalar(@drives) }
        }
        push @src, $st;
    }

    for my $d (@drives) {
        delete $d->{_paired};
        my $sz = human_size($d->{size_bytes});
        $d->{size} = $sz if length $sz;
    }
    return { count => scalar @drives, drives => \@drives, sources => \@src };
}

# derive($audit): the hidden-drive list of an audit. The one the node and the
# intake stored (key hidden_drives) when there is one, else the list built now
# from the kernel messages in the document (from => kernel_messages).
sub derive ($a) {
    return { count => 0, drives => [], sources => [], from => 'none' } unless ref $a eq 'HASH';
    return { %{ $a->{hidden_drives} }, from => 'audit' } if ref $a->{hidden_drives} eq 'HASH' && ref $a->{hidden_drives}{drives} eq 'ARRAY';
    my $r = merge({ dmesg => $a->{dmesg}, pci => $a->{pci}, block => $a->{block} });
    $r->{from} = 'kernel_messages';
    return $r;
}

# annotate($audit): the audit with the key hidden_drives set (intake).
sub annotate ($a) {
    my $r = merge($a);
    delete $r->{from};
    $a->{hidden_drives} = $r;
    return $a;
}

# summary($audit): {count, from, predates}. predates is 1 when the audit holds no
# list of its own.
sub summary ($a) {
    my $d = derive($a);
    return { count => $d->{count}, from => $d->{from}, predates => ($d->{from} eq 'audit' ? 0 : 1) };
}

# ---- display ---------------------------------------------------------------------

sub _plural ($n) { return $n == 1 ? '1 drive' : "$n drives" }

# notice($audit): the one line near the top of the audit output; empty when none.
sub notice ($a) {
    my $s = summary($a);
    return '' unless $s->{count};
    return '  Hidden drives: ' . _plural($s->{count}) . ' behind the controller, not presented to the OS (listed under Disks)'
         . ($s->{from} eq 'audit' ? '' : ' [from the stored kernel messages]') . "\n";
}

sub _bay ($d) {
    my @p;
    push @p, "bay $d->{bay}" if defined $d->{bay} && length $d->{bay};
    push @p, "slot $d->{slot}" if defined $d->{slot} && length $d->{slot};
    push @p, "scsi $d->{scsi_address}" if defined $d->{scsi_address};
    push @p, "index $d->{index}" if defined $d->{index} && !@p;
    return @p ? join(', ', @p) : 'position unknown';
}

# render($audit, mac => $mac): the block shown in or directly after Disks.
sub render ($a, %o) {
    my $d = derive($a);
    my $mac = defined $o{mac} ? $o{mac} : '<mac>';
    my $out = '';
    my $asked = join('; ', map {
        my $s = $_;
        "$s->{name}: " . ($s->{status} eq 'ok' ? ($s->{found} ? "$s->{found} found" . (defined $s->{reason} ? " ($s->{reason})" : '') : defined $s->{reason} ? $s->{reason} : 'none found') : "not available" . (defined $s->{reason} ? " ($s->{reason})" : ''))
    } @{ $d->{sources} });
    if ($d->{from} ne 'audit') {
        if (!@{ $d->{sources} } || !grep { $_->{status} eq 'ok' } @{ $d->{sources} }) {
            return "Behind the controller, not presented to the OS: not checked\n"
                 . "  This audit predates the check and its kernel messages name no controller device.\n"
                 . "  hps-onboard reaudit $mac takes the audit again.\n";
        }
        $out .= 'Behind the controller, not presented to the OS: ' . ($d->{count} ? _plural($d->{count}) : 'none found')
              . " (from the stored kernel messages)\n";
        $out .= "  This audit predates the check; hps-onboard reaudit $mac takes it again and asks the controller as well.\n";
    }
    elsif ($d->{count}) {
        $out .= 'Behind the controller, not presented to the OS: ' . _plural($d->{count}) . "\n";
    }
    else {
        return "Behind the controller, not presented to the OS: none found. Asked: $asked\n";
    }
    for my $x (@{ $d->{drives} }) {
        my $model = join ' ', grep { length } ($x->{vendor}, $x->{model});
        $model = 'model unknown' unless length $model;
        my $size = defined $x->{size} ? $x->{size} : human_size($x->{size_bytes});
        my $c = $x->{controller} // {};
        $out .= '  ' . _bay($x) . ', ' . $model . ', ' . (length $size ? $size : 'size unknown')
              . (length($x->{transport} // '') ? ", $x->{transport}" : '') . ', ' . ($x->{why_text} // 'unknown')
              . "\n    controller " . ($c->{pci} // 'unknown') . (defined $c->{model} ? " $c->{model}" : '')
              . "; said by " . join(', ', @{ $x->{sources} // [] }) . "\n";
    }
    $out .= "  Asked: $asked\n" if $d->{from} eq 'audit';
    return $out;
}

1;
