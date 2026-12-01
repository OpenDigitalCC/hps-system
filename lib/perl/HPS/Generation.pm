package HPS::Generation;
# The generation counter of the IPS state (docs/STATE.md): a plain
# non-negative integer in the file GENERATION at the top of the config tree
# (the directory that holds system.db and clusters/), found as the registry
# finds it: HPS_CONFIG_BASE, else /srv/hps-config. The Bash twin is
# hps_generation_read / hps_generation_bump in lib/hps-state.sh; both take the
# same lock file (.GENERATION.lock beside the counter) with flock.
#
# current($base): the counter; 0 when the file is missing; dies, naming the file,
# when it is there and is not a plain non-negative integer (never read as 0).
# bump($base, logger => sub ($level, $msg)): add one under the lock, by a
# temporary file and a rename in the same directory. A failure (including a
# damaged file, which is left as it was) is a warning through the logger and
# returns undef: the write that was counted has already succeeded and does not
# fail. Core modules only, so that HPS::State::Receive can use it on a host
# with nothing but perl.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Fcntl qw(:flock O_WRONLY O_CREAT O_EXCL);

sub default_base () { return $ENV{HPS_CONFIG_BASE} // '/srv/hps-config' }

sub path ($base) { return "$base/GENERATION" }

# The value of a GENERATION file's text, or undef when it is not one.
sub parse ($text) {
    return $text =~ /\A([0-9]+)\n?\z/ ? $1 + 0 : undef;
}

sub current ($base = default_base()) {
    my $file = path($base);
    return 0 unless -e $file || -l $file;
    open(my $fh, '<:raw', $file) or die "Cannot read $file: $!\n";
    local $/;
    my $text = <$fh>;
    close $fh;
    my $n = defined $text ? parse($text) : undef;
    die "$file is not a plain non-negative integer; it is left as it is\n" unless defined $n;
    return $n;
}

sub _warn ($logger, $msg) {
    if ($logger) { $logger->('warn', $msg); return }
    print STDERR "hps-state: $msg\n";
    return if $ENV{HPS_STATE_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', 'local0.warning', "hps-state: $msg");
    };
    return;
}

sub bump ($base = default_base(), %o) {
    my $file = path($base);
    my $new = eval { _bump($base, $file) };
    if (!defined $new) {
        my $e = $@ || "unknown failure\n";
        $e =~ s/\s+\z//;
        _warn($o{logger}, "generation not incremented ($file): $e");
        return;
    }
    return $new;
}

sub _bump ($base, $file) {
    my $lock = "$base/.GENERATION.lock";
    sysopen(my $lk, $lock, O_WRONLY | O_CREAT, 0664) or die "cannot open $lock: $!\n";
    flock($lk, LOCK_EX) or die "cannot lock $lock: $!\n";
    my $n = current($base) + 1;
    my @old = lstat $file;
    my $tmp = "$base/.GENERATION.$$.tmp";
    my $ok = eval {
        sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600) or die "cannot create $tmp: $!\n";
        print {$fh} "$n\n" or die "cannot write $tmp: $!\n";
        close $fh or die "cannot close $tmp: $!\n";
        if (@old) {
            chown($old[4], $old[5], $tmp) if $> == 0;
            chmod($old[2] & 07777, $tmp) or die "cannot chmod $tmp: $!\n";
        }
        else {
            my $gid = $> == 0 ? getgrnam('hps') : undef;
            chown(-1, $gid, $tmp) if defined $gid;
            chmod(0664, $tmp) or die "cannot chmod $tmp: $!\n";
        }
        rename($tmp, $file) or die "cannot rename $tmp to $file: $!\n";
        1;
    };
    my $err = $@;
    unlink $tmp unless $ok;
    close $lk;
    die $err unless $ok;
    return $n;
}

1;
