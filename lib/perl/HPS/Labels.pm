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
# A label changed on a host later moves and stops nothing: needs are checked at define only.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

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

# missing(\@needs, \@have): the needs that the label set does not meet, in the order given.
sub missing ($needs, $have) { return grep { !matches($_, $have) } @$needs }

# union(\@a, \@b): the labels of both, each once, sorted.
sub union (@sets) {
    my %s = map { $_ => 1 } grep { valid($_) } map { @$_ } @sets;
    my @all = sort keys %s;
    return @all;
}

#--- derivation from the audit ---------------------------------------------------------
# Each rule is [label, sub ($audit) -> true when the audit's facts give the label]. The audit holds the PCI
# devices as `lspci -k -mm` text (key pci): slot "class" "vendor" "device" ... The rules are the only place a
# fact becomes a label. A rule that cannot decide gives no label.
our @AUDIT_RULES = (
    [ gpu => \&_has_gpu ],
);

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
my $GPU_VENDOR    = qr/\bNVIDIA\b|\[AMD\/ATI\]|\bAdvanced Micro Devices\b|\bATI Technologies\b/i;

sub _has_gpu ($audit) {
    return scalar grep { $_->{class} =~ $DISPLAY_CLASS && $_->{vendor} =~ $GPU_VENDOR } pci_devices($audit);
}

# derive(\%audit): the labels the audit gives, sorted.
sub derive ($audit) {
    return () unless ref $audit eq 'HASH';
    my @l = map { $_->[1]->($audit) ? $_->[0] : () } @AUDIT_RULES;
    my @ok = sort grep { valid($_) } @l;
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
