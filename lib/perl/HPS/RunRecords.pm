package HPS::RunRecords;
# Retention of the ctrl-exec dispatcher's run records (docs/LOGGING.md "Run records").
#
# The dispatcher writes one <reqid>.json per node call into <state>/runs (on the
# boot server /srv/ctrl-exec/state/runs). It purges only when a status request
# arrives, so a boot server that never asks for one keeps every record. bin/hps-log-rotate
# calls prune() once per day with the cluster key run_records_keep_days.
#
# prune() looks at the plain files of that one directory whose names are
# <letters, digits, - or _>.json, never at a symlink, never in a subdirectory, and
# removes those whose mtime is older than the limit. The directory itself is
# never removed. The clock is injectable: now (epoch seconds).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use constant DEFAULT_KEEP => 7;
use constant KEY          => 'run_records_keep_days';

# keep_days($getter): (days, @warnings). $getter->($key) gives the stored value
# or undef. A whole number 1..3650 is used; 0 means keep for ever; unset gives
# 7; anything else (a negative number, text, 3651 and over) gives 7 and a warning.
sub keep_days ($getter) {
    my $raw = eval { $getter->(KEY) };
    return (DEFAULT_KEEP) unless defined $raw && length $raw;
    my $v = $raw =~ s/\A\s+|\s+\z//gr;
    return (0) if $v =~ /\A0+\z/;
    return ($v + 0) if $v =~ /\A[1-9][0-9]{0,3}\z/ && $v <= 3650;
    return (DEFAULT_KEEP, KEY . "='$raw' is not 0 or 1..3650; using " . DEFAULT_KEEP);
}

# prune(dir => $path, days => N, now => epoch, dry_run => 0|1): returns
# {removed, remaining, errors => [..]}. days 0 removes nothing. A directory that
# is missing or is a symlink is left alone (all counts 0).
sub prune (%o) {
    my %r = (removed => 0, remaining => 0, errors => []);
    my $dir  = $o{dir};
    my $days = $o{days} // DEFAULT_KEEP;
    return \%r unless defined $dir && length $dir && -d $dir && !-l $dir;
    my $cut = ($o{now} // time) - 86400 * $days;
    opendir(my $dh, $dir) or do { push @{ $r{errors} }, "cannot read $dir: $!"; return \%r };
    while (defined(my $n = readdir $dh)) {
        next unless $n =~ /\A[A-Za-z0-9_-]+\.json\z/;
        my $p = "$dir/$n";
        my @st = lstat $p or next;
        next unless -f _;    # a symlink or directory is not a record
        if ($days > 0 && $st[9] < $cut) {
            if ($o{dry_run}) { $r{removed}++; next }
            if (unlink $p) { $r{removed}++; next }
            push @{ $r{errors} }, "cannot delete $p: $!";
        }
        $r{remaining}++;
    }
    closedir $dh;
    return \%r;
}

1;
