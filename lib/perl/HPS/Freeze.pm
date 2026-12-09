package HPS::Freeze;
# The freeze of the IPS state (docs/STATE.md, "The freeze"): while the file FREEZE is in the config
# tree (the directory that holds GENERATION), every entry point that changes the state refuses with
# one line, and the generation does not move. Reads work, and so does the push of the state.
#
# The file is part of the state set (HPS::State::in_set carries it), so the copy a replica holds
# says whether its source was frozen. The freeze and the thaw are each one counted write, so one
# generation has one content: the generation that first holds the file is the frozen one.
#
# FREEZE is plain text, one key=value per line: since (epoch seconds), by (a plain name), reason (a
# plain token, may be absent). The Bash twin is hps_freeze_line in lib/hps-state.sh (the same text).
# Core modules only, so that HPS::State::Receive-side tools can read it on a host with nothing but perl.
#
# info($base): { since, by, reason } or undef when not frozen. A FREEZE file that cannot be read or
#   is damaged still means frozen (since 0, by "unknown"): the safe reading.
# refusal($base): the one line a refused entry point says, or undef when not frozen.
# check($base): dies with refusal($base) when frozen.
# freeze($base, by =>, reason =>, now =>): writes FREEZE (atomic) and moves the generation once.
# thaw($base): removes FREEZE and moves the generation once.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use POSIX ();
use HPS::Generation;

sub path ($base) { return "$base/FREEZE" }

sub info ($base) {
    my $f = path($base);
    return unless -e $f || -l $f;
    my %r = (since => 0, by => 'unknown');
    if (open(my $fh, '<:raw', $f)) {
        while (my $l = <$fh>) {
            $r{$1} = $2 if $l =~ /\A(since|by|reason)=([^\n]*)\n?\z/;
        }
        close $fh;
    }
    $r{since} = 0 unless $r{since} =~ /\A[0-9]+\z/;
    return \%r;
}

sub iso ($epoch) { return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($epoch)) }

sub describe ($i) {
    return 'frozen since ' . iso($i->{since}) . " by $i->{by}" . (defined $i->{reason} && length $i->{reason} ? " (reason $i->{reason})" : '');
}

sub refusal ($base) {
    my $i = info($base) // return;
    return 'refused: the state is ' . describe($i) . ': hps-state thaw ends the freeze';
}

sub check ($base) {
    my $r = refusal($base);
    die "$r\n" if defined $r;
    return 1;
}

sub _plain ($v, $what) {
    return unless defined $v && length $v;
    die "hps-state: $what is 1 to 64 of letters, digits and . _ @ -\n" unless $v =~ /\A[A-Za-z0-9._\@-]{1,64}\z/;
    return $v;
}

# freeze: returns ('frozen', $info) or ('already', $info) when it was frozen.
sub freeze ($base, %o) {
    my $by = _plain($o{by}, 'the name of who freezes') // 'unknown';
    my $reason = _plain($o{reason}, 'the reason');
    if (my $i = info($base)) { return ('already', $i) }
    my $since = $o{now} // time;
    my $text = "since=$since\nby=$by\n" . (defined $reason ? "reason=$reason\n" : '');
    my $tmp = path($base) . ".$$.tmp";
    open(my $fh, '>:raw', $tmp) or die "cannot write $tmp: $!\n";
    print {$fh} $text or die "cannot write $tmp: $!\n";
    close $fh or die "cannot write $tmp: $!\n";
    chmod 0664, $tmp;
    rename($tmp, path($base)) or do { my $e = $!; unlink $tmp; die "cannot place " . path($base) . ": $e\n" };
    defined HPS::Generation::bump($base) or die "the freeze is in place but the generation could not be moved\n";
    return ('frozen', info($base));
}

# thaw: returns 'thawed' or 'not frozen'.
sub thaw ($base) {
    return 'not frozen' unless info($base);
    unlink path($base) or die "cannot remove " . path($base) . ": $!\n";
    defined HPS::Generation::bump($base) or die "the freeze is removed but the generation could not be moved\n";
    return 'thawed';
}

1;
