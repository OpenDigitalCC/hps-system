package HPS::Labels;
# Labels on hosts (docs/TENANTS.md, "Labels"; docs/WORKLOADS.md, "needs"). A label is a reason to
# choose a machine: a capability (gpu, nvme) or a place (location=rack-a). It is `name` or
# `name=value`: the name is 1 to 32 of a-z 0-9 - starting with a letter, the value 1 to 32 of a-z 0-9 . _ -
# starting with a letter or digit.
#
# A host has two sets, both host keys, and its labels are their union:
#   labels_audit  what the onboarding audit derived (derive(); written by the audit path only, store_audit())
#   labels        what the operator set (hps-onboard label-add, label-remove)
# Nothing here probes a node. derive() reads only what the stored audit already holds (the PCI list the
# audit captured with lspci), through the rules in @AUDIT_RULES; a fact the audit does not hold gives no label.
#
# A need matches a label set when `name` is the name of a label there (with or without a value) or
# `name=value` is exactly one of them. An allocation lists the labels its tenant may ask for, a
# definition's `needs` names the labels it requires (HPS::Placement keeps the hosts that carry them).
# An allocation permits a need by another rule (permits): a bare `name` in the allocation stands for every value
# (it permits `name` and every `name=<value>`); `name=value` permits exactly that and not the bare name.
# A label changed on a host later moves and stops nothing: needs are checked at define only.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::AuditFacts ();

our $LABEL_RE = qr/\A([a-z][a-z0-9-]{0,31})(?:=([a-z0-9][a-z0-9._-]{0,31}))?\z/;
our $RULE     = 'name (a letter, then up to 31 of a-z 0-9 -) or name=value (the value 1 to 32 of a-z 0-9 . _ -, starting with a letter or digit)';

# valid($label): true for a plain string that is a label.
sub valid ($label) { return defined $label && !ref $label && $label =~ $LABEL_RE ? 1 : 0 }

# name($label): the name part of a valid label.
sub name ($label) { return $label =~ $LABEL_RE ? $1 : undef }

# matches($need, \@have): true when a need is met by a label set.
sub matches ($need, $have) {
    return 0 unless valid($need);
    my @same = $need =~ /=/ ? grep { $_ eq $need } @$have : grep { valid($_) && name($_) eq $need } @$have;
    return @same ? 1 : 0;
}

# permits($need, \@allowed): true when an allocation that lists @allowed permits the need. A listed `name` permits the
# need `name` and every `name=<value>`; a listed `name=value` permits exactly `name=value` and not the bare `name`.
# (How a need is met by a host's labels is matches(), unchanged.)
sub permits ($need, $allowed) {
    return 0 unless valid($need);
    return 1 if grep { defined && $_ eq $need } @$allowed;
    return 0 unless $need =~ /=/;
    my $n = name($need);
    return (grep { defined && valid($_) && $_ !~ /=/ && $_ eq $n } @$allowed) ? 1 : 0;
}

# missing(\@needs, \@have): the needs that the label set does not meet, in the order given.
sub missing ($needs, $have) { return grep { !matches($_, $have) } @$needs }

# union(\@a, \@b): the labels of both, each once, sorted.
sub union (@sets) {
    my %s = map { $_ => 1 } grep { valid($_) } map { @$_ } @sets;
    my @all = sort keys %s;
    return @all;
}

#--- derivation from the audit ---------------------------------------------------------
# Each rule is [name, sub ($audit) -> the list of labels the audit's facts give (none, one or several)]. The audit holds
# the PCI devices as `lspci -k -mm` text (key pci): slot "class" "vendor" "device" ... The rules are the only place a
# fact becomes a label. A rule that cannot decide gives no label; derive() drops any label that is not valid.
our @AUDIT_RULES = (
    [ gpu => \&_gpu_labels ],
    [ hw  => \&_hw_labels ],
);

# The reserved namespace: a label whose name starts with `hw-` is a hardware note derived from the audit and is
# refreshed at every audit. A person's own labels cannot take such a name (hps-onboard label-add refuses it).
our $RESERVED_PREFIX = 'hw-';
sub reserved ($label) { return defined $label && !ref $label && index($label, $RESERVED_PREFIX) == 0 ? 1 : 0 }

# pci_devices(\%audit): [{slot, class, vendor, device}] from the audit's lspci text.
sub pci_devices ($audit) {
    my @d;
    my $text = ref $audit eq 'HASH' && defined $audit->{pci} && !ref $audit->{pci} ? $audit->{pci} : '';
    for my $line (split /\n/, $text) {
        my ($slot, $class, $vendor, $device) = $line =~ /^(\S+)\s+"([^"]*)"\s+"([^"]*)"\s+"([^"]*)"/ or next;
        push @d, { slot => $slot, class => $class, vendor => $vendor, device => $device };
    }
    return @d;
}

# A display-class device from a discrete-GPU vendor. The management controller's own video (Matrox, ASPEED,
# the iLO's, a virtual one) is of another vendor and gives nothing.
my $DISPLAY_CLASS = qr/\A(?:VGA compatible controller|3D controller|Display controller)\z/;

# The short vendor word of a GPU vendor text, else undef.
sub _gpu_vendor ($vendor) {
    return 'nvidia' if $vendor =~ /\bNVIDIA\b/i;
    return 'amd'    if $vendor =~ /\[AMD\/ATI\]|\bAdvanced Micro Devices\b|\bATI Technologies\b/i;
    return;
}

# gpu_model($vendor, $device): the model word of one display device, `<vendor word>-<marketing name>`: the marketing name
# is the last square-bracketed part of the device text when it has one, else the device text; lower-cased, every run of
# characters outside a-z 0-9 one `-`, leading and trailing `-` removed, cut so that the value is at most 32 characters
# with no trailing `-`. undef when the text gives nothing valid.
sub gpu_model ($vendor, $device) {
    my $v = _gpu_vendor($vendor // '') // return;
    my $text = $device // '';
    my @br = $text =~ /\[([^\[\]]*)\]/g;
    my $name = @br && $br[-1] =~ /[A-Za-z0-9]/ ? $br[-1] : $text;
    my $w = lc $name;
    $w =~ s/[^a-z0-9]+/-/g;
    $w =~ s/\A-+|-+\z//g;
    return unless length $w;    # a device text that names nothing gives no label
    my $m = substr("$v-$w", 0, 32);
    $m =~ s/-+\z//;
    return unless length($m) && valid("gpu=$m");
    return $m;
}

# One label gpu=<model> for each model of display-class device of a GPU vendor (two of one model give it once).
sub _gpu_labels ($audit) {
    my %seen;
    for my $d (pci_devices($audit)) {
        next unless $d->{class} =~ $DISPLAY_CLASS && defined _gpu_vendor($d->{vendor});
        my $m = gpu_model($d->{vendor}, $d->{device});
        $seen{"gpu=$m"} = 1 if defined $m;
    }
    my @l = sort keys %seen;
    return @l;
}

# The hardware notes (HPS::AuditFacts): hw-virt (hardware virtualisation), hw-disks=N (the disks a pool may use,
# when there is one), hw-nvme (an NVMe disk), hw-nic10g (a physical NIC at 10 Gb/s or more). A GPU is the gpu=<model>
# label of the rule above. A fact the audit does not hold gives no label.
sub _hw_labels ($audit) {
    my $f = HPS::AuditFacts::facts($audit) or return ();
    my @l;
    push @l, 'hw-virt' if defined $f->{cpu}{virt} && $f->{cpu}{virt};
    push @l, 'hw-disks=' . $f->{data_disk_count} if $f->{sections}{block} && $f->{data_disk_count};
    push @l, 'hw-nvme' if grep { $_->{data_candidate} && $_->{kind} eq 'nvme' } @{ $f->{disks} };
    push @l, 'hw-nic10g' if defined $f->{max_nic_mbps} && $f->{max_nic_mbps} >= 10000;
    return @l;
}

# derive(\%audit): the labels the audit gives, each once, sorted.
sub derive ($audit) {
    return () unless ref $audit eq 'HASH';
    my @l = map { $_->[1]->($audit) } @AUDIT_RULES;
    my %u = map { $_ => 1 } grep { valid($_) } @l;
    my @ok = sort keys %u;
    return @ok;
}

#--- the host's two sets ------------------------------------------------------------------

sub _list ($reg, $mac, $key) {
    return () unless $reg->host_exists($mac, $key);
    my $v = eval { $reg->host_get_json($mac, $key) };
    return () unless ref $v eq 'ARRAY';
    my @ok = sort grep { valid($_) } @$v;    # a stored value that is not a label is not read as one
    return @ok;
}

# audit($reg, $mac), operator($reg, $mac), of($reg, $mac): the sorted labels of one set, and of both.
sub audit ($reg, $mac)    { return _list($reg, $mac, 'labels_audit') }
sub operator ($reg, $mac) { return _list($reg, $mac, 'labels') }
sub of ($reg, $mac)       { return union([ audit($reg, $mac) ], [ operator($reg, $mac) ]) }

# store_audit($reg, $mac): derive the labels from the host's stored audit and write them as labels_audit
# (an empty result removes the key). Only the audit path calls this (bin/hps-audit-labels, run when an audit
# is stored). Returns the labels. The operator's set is never touched.
sub store_audit ($reg, $mac) {
    my $audit = $reg->host_exists($mac, 'audit') ? eval { $reg->host_get_json($mac, 'audit') } : undef;
    my @l = derive($audit);
    if (@l) { $reg->host_set($mac, 'labels_audit', [@l]) }
    elsif ($reg->host_exists($mac, 'labels_audit')) { $reg->host_unset($mac, 'labels_audit') }
    return @l;
}

1;
