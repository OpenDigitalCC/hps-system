package HPS::RefusalWatch;
# Repeated authorisation refusals (docs/LOGGING.md "Repeated refusals"): the
# boot server's auth hook logs each refusal as one line
#
#   DENY action=<a> script=<s> hosts=<h> source=<ip> peer_uid=<n> [operator=<name> [tenant=<t>]]: <reason>
#
# (tag hps-auth-hook, auth.warning). rsyslog files it in audit.log and also
# copies the DENY lines to ips/hps-auth-hook/<date>.log, which hps-issue-watch
# follows (HPS::IssueWatch). Every such line comes to feed().
#
# THE RULE. A refusal is counted for its operator (the operator= value), or,
# when the line names none (or one that is not a plain token), for its source=
# address. When THRESHOLD or more refusals of one key lie within the last WINDOW
# seconds (the line's own time), one event line is written:
#
#   HPS-ALERT pri=warning kind=auth subject=operator:<name>|source:<ip> state=refused <text>
#
# and no second one for that key until WINDOW seconds after the first. So a burst
# of 50 refusals is one alert, and a refusal run that goes on is one alert per
# WINDOW; the next alert needs THRESHOLD refusals within its own window. Nothing
# else is kept: no issue is opened (there is no end line to resolve one by; the
# event stays in `hps-log attention` for its window of one hour).
#
# The line is hostile text. Only plain tokens ([A-Za-z0-9_.@-], at most 64
# characters, and not a word HPS::Log::is_secret withholds) are taken into the
# alert: the operator, tenant and scripts; anything else is dropped, never
# copied. The alert text avoids the words the log withholds.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::Event ();
use HPS::Log ();

use constant THRESHOLD => 5;      # refusals of one operator (or source) ...
use constant WINDOW    => 600;    # ... within this many seconds raise one alert
use constant MAX_SCRIPTS => 5;    # distinct scripts named in the alert
use constant MAX_KEYS  => 2000;   # operators and sources remembered at once
use constant MAX_HITS  => 1000;   # refusals remembered for one of them

my $TOKEN_RE = qr/\A[A-Za-z0-9_.@-]{1,64}\z/;
my $SRC_RE   = qr/\A[A-Za-z0-9_.:-]{1,45}\z/;

# new(emit => sub ($level, $message)): where the alert line goes.
sub new ($class, %o) {
    return bless { emit => $o{emit} // sub { }, keys => {} }, $class;
}

sub _token ($v, $re = $TOKEN_RE) {
    # always one value: a bare return in a hash constructor would shift the pairs
    return (defined $v && $v =~ $re && !HPS::Log::is_secret($v)) ? $v : undef;
}

# parse($message): {operator, tenant, source, script} of a DENY line, each only
# when it is a plain token; undef when the message is not a DENY line.
sub parse ($message) {
    return unless defined $message;
    $message =~ /\A\s*DENY action=\S* script=(.*) hosts=.* source=(\S*) peer_uid=\S*((?: operator=\S+)?(?: tenant=\S+)?): /s
        or return;
    my ($script, $src, $tail) = ($1, $2, $3);
    my ($op) = $tail =~ /\boperator=(\S+)/;
    my ($tn) = $tail =~ /\btenant=(\S+)/;
    return {
        operator => _token($op), tenant => _token($tn),
        source => _token($src, $SRC_RE), script => _token($script),
    };
}

# feed($message, $epoch): the message of one filed hps-auth-hook line and its time.
# Returns the alert text when this line raised one, else undef.
sub feed ($self, $message, $now) {
    my $d = parse($message) or return;
    my ($key, $subject, $who) = defined $d->{operator}
        ? ("o:$d->{operator}", "operator:$d->{operator}", "operator $d->{operator}")
        : defined $d->{source}
            ? ("s:$d->{source}", "source:$d->{source}", "source $d->{source}")
            : ('s:-', 'source:unknown', 'an unknown source');
    my $k = $self->{keys}{$key} //= { hits => [], alerted => undef };
    push @{ $k->{hits} }, [ $now, $d->{script}, $d->{tenant} ];
    shift @{ $k->{hits} } while @{ $k->{hits} } > MAX_HITS;
    my @in = grep { $_->[0] > $now - WINDOW } @{ $k->{hits} };
    $k->{hits} = \@in;
    $self->_prune($now) if keys %{ $self->{keys} } > MAX_KEYS;
    return if @in < THRESHOLD;
    return if defined $k->{alerted} && $now - $k->{alerted} < WINDOW;
    $k->{alerted} = $now;
    my (%seen, @scripts);
    for my $h (@in) {
        my $s = $h->[1];
        next unless defined $s && !$seen{$s}++;
        push @scripts, $s;
        last if @scripts >= MAX_SCRIPTS;
    }
    my ($tenant) = grep { defined } map { $_->[2] } reverse @in;
    my $text = sprintf 'hps-auth: %d authorisation refusals for %s in %ds%s%s', scalar @in, $who, WINDOW,
        (defined $tenant ? " (tenant $tenant)" : ''),
        (@scripts ? '; asked for ' . join(',', @scripts) : '');
    HPS::Event::log_event($self->{emit}, pri => 'warning', kind => 'auth', subject => $subject,
        state => 'refused', text => $text);
    return $text;
}

# forget the keys with nothing in the window; if still too many, the oldest.
sub _prune ($self, $now) {
    my $m = $self->{keys};
    for my $key (keys %$m) {
        my $last = $m->{$key}{hits}[-1];
        delete $m->{$key} if !$last || $last->[0] <= $now - WINDOW;
    }
    if (keys %$m > MAX_KEYS) {
        my @old = sort { $m->{$a}{hits}[-1][0] <=> $m->{$b}{hits}[-1][0] } keys %$m;
        delete @{$m}{ @old[ 0 .. $#old - MAX_KEYS ] };
    }
    return;
}

1;
