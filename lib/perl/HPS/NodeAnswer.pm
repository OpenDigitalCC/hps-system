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

1;
