package HPS::NodeAnswer;
# How HPS reads a node's answer. One place for the answer of a node that does not have a script, so that every refusal that names
# `hps-node bundle-refresh <host>` (migrate, grow-disk, a live edit of a machine, the carry-in) recognises the same wording.
#
# The dispatcher's own reply for a script its scripts.conf does not list (seen on the lab, 3 December 2026, from a node whose
# bundle predates the script) is: `script not permitted: not in scripts.conf`, exit 1. Older or other runners say `not allowed`,
# `unknown script` and so on, on stderr with nothing on stdout.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

# The dispatcher's wording, wherever the runner puts it (stdout or stderr).
my $DISPATCHER = qr/script not permitted|not in scripts\.conf/i;
# The other runners' wordings: only when the script itself said nothing on stdout (a script's own "not found" is not an absent script).
my $OTHER = qr/(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i;

# script_absent(\%result): 1 when the node answered that it does not have the script ({rc, stdout, stderr}), else 0. A result
# with exit 0 is never absent.
sub script_absent ($r) {
    return 0 unless $r && $r->{rc};
    return 1 if join("\n", $r->{stdout} // '', $r->{stderr} // '') =~ $DISPATCHER;
    return (!length($r->{stdout} // '') && ($r->{stderr} // '') =~ $OTHER) ? 1 : 0;
}

# The reason a node script gave for failing, from its stderr. A script under set -x ends with its cleanup trace ("+ iscsiadm ... -o
# delete"), which says nothing of why, so: the script's own marked failure line (<SCRIPT>-FAILED <subject> <reason>: VM-STATE-SAVE-FAILED,
# MIRROR-GROW-FAILED, VM-NIC-FAILED) when there is one, else the last line that is not a trace line ("+ ..."), else the last line. The
# marker word is dropped. The scripts put no secret in these lines (a name, a size, an iqn); the text is cut at 400 characters.

sub reason ($t) {
    my @l = grep { length } map { s/\r\z//r } split /\n/, ($t // '');
    my ($m) = reverse grep { /\A[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*-FAILED\s+\S/ } @l;
    my ($l) = defined $m ? ($m =~ s/\A\S+\s+//r) : (reverse grep { !/\A\+/ } @l);
    $l = $l[-1] unless defined $l;
    return 'no reason given' unless defined $l;
    $l =~ s/[^\x20-\x7e]/?/g;
    return length $l > 400 ? substr($l, 0, 400) . '...' : $l;
}

1;
