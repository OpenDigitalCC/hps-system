package HPS::FileHash;
# sha256 of a file that notices a short read. Digest::SHA's addfile ignores a read
# error and hashes whatever it got, so a read that stopped early gave a hash that
# matched nothing (the publish of 28 Nov 2026). This module counts the bytes it
# hashed and compares them with the file's size taken before and after the pass.
#
#   sha256($file, warn => $cb)          (hex, raw) of a pass whose byte count equals the
#                                       size before and after; () when the file cannot be
#                                       opened. A pass that is not consistent is repeated
#                                       ONCE, with a warning naming the file, both hashes
#                                       and both byte counts, when the second pass is
#                                       consistent; otherwise it dies with a message that
#                                       gives the file, the hash found, the bytes hashed
#                                       and the file size.
#   check($file, $expected, warn => $cb)
#                                       {ok, hex, bytes, size, message}: the file against an
#                                       expected hex digest. A size mismatch or a hash
#                                       mismatch hashes once more; when the second pass
#                                       agrees with the expected hash it passes and warns
#                                       (file, both hashes, both byte counts); otherwise
#                                       ok is 0 and message reads "sha256 <found>, expected
#                                       <expected>; hashed <n> of <size> bytes". An
#                                       unreadable file gives message "unreadable".
# $cb gets one text; the default writes it to STDERR.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA ();

use constant CHUNK => 1 << 20;

sub _warn_default ($msg) { warn "$msg\n"; return }

# _pass($file): {hex, raw, bytes, size_before, size_after, error}; undef when it cannot be opened.
sub _real_pass ($file) {
    open(my $fh, '<:raw', $file) or return;
    my $before = (stat $fh)[7];
    my $d = Digest::SHA->new(256);
    my ($bytes, $err) = (0, undef);
    my $buf;
    while (1) {
        my $n = read($fh, $buf, CHUNK);
        if (!defined $n) { $err = "read error: $!"; last }
        last if $n == 0;
        $d->add($buf);
        $bytes += $n;
    }
    my $after = (stat $fh)[7];
    close $fh;
    my $raw = $d->digest;
    return { hex => unpack('H*', $raw), raw => $raw, bytes => $bytes,
             size_before => $before // -1, size_after => $after // -1, error => $err };
}

our $PASS;    # a test replaces the reader: sub ($file) giving what _real_pass gives
sub _pass ($file) { return ($PASS // \&_real_pass)->($file) }

sub _consistent ($p) {
    return !defined $p->{error} && $p->{bytes} == $p->{size_before} && $p->{size_before} == $p->{size_after} ? 1 : 0;
}

sub _size ($p) { return $p->{size_after} == $p->{size_before} ? $p->{size_before} : "$p->{size_before} then $p->{size_after}" }

sub _detail ($p) {
    return "hashed $p->{bytes} of " . _size($p) . ' bytes' . (defined $p->{error} ? " ($p->{error})" : '');
}

sub sha256 ($file, %o) {
    my $warn = $o{warn} // \&_warn_default;
    my $p = _pass($file) or return;
    return ($p->{hex}, $p->{raw}) if _consistent($p);
    my $q = _pass($file) or return;
    if (_consistent($q)) {
        $warn->("$file: first pass gave sha256 $p->{hex} (" . _detail($p) . "); second pass gave $q->{hex} (" . _detail($q) . '); using the second');
        return ($q->{hex}, $q->{raw});
    }
    die "$file: sha256 $q->{hex} is not trustworthy, " . _detail($q) . "; the first pass gave $p->{hex} (" . _detail($p) . ")\n";
}

sub check ($file, $expected, %o) {
    my $warn = $o{warn} // \&_warn_default;
    my $p = _pass($file) or return { ok => 0, hex => undef, bytes => 0, size => undef, message => 'unreadable' };
    return { ok => 1, hex => $p->{hex}, bytes => $p->{bytes}, size => $p->{size_before}, message => '' }
        if _consistent($p) && $p->{hex} eq $expected;
    my $q = _pass($file) or return { ok => 0, hex => undef, bytes => 0, size => undef, message => 'unreadable' };
    if (_consistent($q) && $q->{hex} eq $expected) {
        $warn->("$file: first pass gave sha256 $p->{hex} (" . _detail($p) . "), expected $expected; second pass gave $q->{hex} (" . _detail($q) . '); passed on the second');
        return { ok => 1, hex => $q->{hex}, bytes => $q->{bytes}, size => $q->{size_before}, message => '' };
    }
    return { ok => 0, hex => $q->{hex}, bytes => $q->{bytes}, size => $q->{size_before},
             message => "sha256 $q->{hex}, expected $expected; " . _detail($q) };
}

1;
