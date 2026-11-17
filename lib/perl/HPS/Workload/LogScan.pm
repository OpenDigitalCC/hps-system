package HPS::Workload::LogScan;
# A bounded, single-pass reader of the IPS's log files for hps-workload report. Read-only.
#
# HPS::Log answers "the newest N lines of one source that match one word", which for a word that
# is rare in a large log means reading every file back to the byte budget: on the lab (a 24 MB
# ips/hps day file and 3-8 MB compressed day files of every host) one report spent minutes in
# those scans (17 November 2026: ips_log alone 48 s, a 7 MB .gz read line by line 9 s). This
# reader differs in three ways:
#   - a time window: only the day files that can hold a line newer than the cutoff are opened
#     (names carry the date), so yesterday's compressed file is read and last week's is not;
#   - one pass per file for every word at once: the file is read in 1 MiB blocks, a single
#     alternation regex finds a hit, and only the hit's line is parsed (HPS::Log's own parsers,
#     level rule and redaction are used, so a line is read exactly as hps-log reads it);
#   - a byte cap on a plain file (its newest MAX_PLAIN bytes), so a huge file stays bounded.
# Nothing is written, nothing is cached, no index is kept.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use POSIX qw(strftime);
use IO::Uncompress::Gunzip ();
use HPS::Log ();

use constant BLOCK     => 1 << 20;
use constant MAX_PLAIN => 64 * 1024 * 1024;    # the newest bytes of one plain file
use constant MAX_HITS  => 2000;                # lines kept per file

sub _date_of ($path) { return $path =~ m{(\d{4}-\d\d-\d\d)[^/]*\z} ? $1 : undef }

# day_files($dir, $cutoff): [path, year, month] of <date>.log[.gz] in $dir whose day is the
# cutoff's day or later, newest first.
sub day_files ($dir, $cutoff) {
    my $cd = strftime('%Y-%m-%d', gmtime $cutoff);
    return grep { my $d = _date_of($_->[0]); defined $d && $d ge $cd } HPS::Log::_day_files($dir);
}

# view_files($log_dir, $name, $cutoff): the view's files that can hold a line newer than the cutoff
# (the live file always; a rotated file by the date in its name), newest first, as [path].
sub view_files ($log_dir, $name, $cutoff) {
    my $cd = strftime('%Y-%m-%d', gmtime $cutoff);
    return grep { my $d = _date_of($_->[0]); !defined $d || $d ge $cd } HPS::Log::view_files($log_dir, $name);
}

# word_re(@words): a name matches only as a whole token: not inside another word, a hex string or a path
# ("t0" is not in "st0-app", "0x0)/Pci(0x1,0x0)" or "t0x"; "t0-app" is not in "st0-app-x"). A token is bounded by characters that
# cannot be part of a name, [A-Za-z0-9_.-]; a full stop that ends a sentence is allowed after it.
sub word_re (@words) {
    my $alt = join '|', map { quotemeta } @words;
    return qr/(?<![A-Za-z0-9_.-])(?:$alt)(?![A-Za-z0-9_-])(?!\.[A-Za-z0-9_-])/;
}

# scan($files, $parse, $words, $cutoff, $source): the parsed records (as HPS::Log shows them: time,
# epoch, host, tag, message, level, redacted, event fields) of every line that holds one of $words,
# is newer than $cutoff and parses; newest first per file, files in the order given.
sub scan ($files, $parse, $words, $cutoff, $source) {
    return () unless @$words;
    my $re = word_re(@$words);
    my @out;
    for my $f (@$files) {
        my ($path, @ym) = @$f;
        my @hits = _hits($path, $re);
        my @recs;
        for my $line (@hits) {
            my $rec = $parse->($line, @ym) or next;
            next if $rec->{epoch} < $cutoff;
            push @recs, HPS::Log::_entry($rec, $source);
        }
        push @out, reverse @recs;
    }
    return @out;
}

# _hits($path, $re): the lines of the file that match, oldest first, at most MAX_HITS (the newest).
sub _hits ($path, $re) {
    my ($fh, $skip_partial);
    my $gz = $path =~ /\.gz\z/ ? 1 : 0;
    if ($gz) {
        $fh = IO::Uncompress::Gunzip->new($path, BlockSize => BLOCK) or return ();
    }
    else {
        open($fh, '<:raw', $path) or return ();
        my $size = -s $fh;
        if (defined $size && $size > MAX_PLAIN) { seek($fh, $size - MAX_PLAIN, 0); $skip_partial = 1 }
    }
    my (@hits, $tail);
    $tail = '';
    while (1) {
        my $chunk;
        my $n = $gz ? $fh->read($chunk, BLOCK) : read($fh, $chunk, BLOCK);
        last unless $n;
        $chunk = $tail . $chunk;
        my $i = rindex($chunk, "\n");
        if ($i < 0) { $tail = $chunk; next }
        $tail = substr($chunk, $i + 1);
        $chunk = substr($chunk, 0, $i + 1);
        if ($skip_partial) {    # the first line of a seeked read is a fragment
            my $nl = index($chunk, "\n");
            $chunk = $nl < 0 ? '' : substr($chunk, $nl + 1);
            $skip_partial = 0;
        }
        while ($chunk =~ /$re/g) {
            my $s = rindex($chunk, "\n", $-[0]) + 1;
            my $e = index($chunk, "\n", $+[0]);
            $e = length $chunk if $e < 0;
            push @hits, substr($chunk, $s, $e - $s);
            pos($chunk) = $e;
        }
        splice(@hits, 0, @hits - MAX_HITS) if @hits > MAX_HITS * 2;
    }
    if (length $tail && !$skip_partial && $tail =~ $re) { push @hits, $tail }
    splice(@hits, 0, @hits - MAX_HITS) if @hits > MAX_HITS;
    return @hits;
}

1;
