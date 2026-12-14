package HPS::Maintenance;
# The declared maintenance window (docs/OPERATOR.md, "Maintenance windows"): a record that a stop is planned,
# and nothing more. It changes no behaviour of the cluster: no issue is suppressed, nothing is stopped or started
# by it. A reader (the browser) shows it.
#
# Two cluster keys, each one JSON object of exactly the fields in @FIELDS:
#   maintenance_window   the open window; absent when none is open
#   maintenance_last     the last window that was closed
# An id is <YYYYMMDD>-<3 digit serial of that day>, as the issue ids are made (HPS::Issues). Only the open and the
# last window are kept, and the last one holds the highest id, so the serial follows from those two.
#
# Every write goes through the registry (it moves the generation) and refuses while the state is frozen: a window
# is opened before a freeze. A window whose until time has passed stays open in the record; the reader decides.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use POSIX qw(strftime);
use Time::Local qw(timegm);
use HPS::Event ();
use HPS::Freeze ();
use HPS::Registry ();

use constant KEY_OPEN => 'maintenance_window';
use constant KEY_LAST => 'maintenance_last';

# the fields of a record, in the order they are printed
our @FIELDS = qw(id reason scope hosts opened_at opened_by until closed_at closed_by);

my $REASON_RE = qr/\A[A-Za-z0-9_.-]{1,64}\z/;
my $HOST_RE   = qr/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/;
my $ID_RE     = qr/\A[0-9]{8}-[0-9]{3,6}\z/;

{
    package HPS::Maintenance::Error;
    use feature qw(signatures);
    no warnings 'experimental::signatures';
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

sub _fail ($kind, $msg) { die HPS::Maintenance::Error->new($kind, $msg) }

# new(registry =>, cluster =>, now => sub, logger => sub ($level, $msg))
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new;
    return bless {
        registry => $reg,
        cluster  => $opt{cluster} // $reg->active_cluster,
        now      => $opt{now} // sub { time },
        logger   => $opt{logger} // \&_default_logger,
    }, $class;
}

sub _default_logger ($level, $msg) {
    local $SIG{__WARN__} = sub { };
    system('logger', '-t', 'hps', '-p', "local0.$level", '--', $msg);
    return;
}

sub now ($self) { return $self->{now}->() }

sub iso ($epoch) { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $epoch) }

# check_reason($text): the reason token, or a usage error.
sub check_reason ($text) {
    _fail(usage => '--reason is 1 to 64 characters of letters, digits, _ . and -')
        unless defined $text && $text =~ $REASON_RE;
    return $text;
}

# parse_until($text): the epoch of a UTC time YYYY-MM-DDTHH:MM[:SS]Z, or a usage error.
sub parse_until ($text) {
    my $bad = '--until is a UTC time, YYYY-MM-DDTHH:MMZ (seconds are accepted), for example 2026-12-14T17:00Z';
    _fail(usage => $bad) unless defined $text && $text =~ /\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d)(?::(\d\d))?Z\z/;
    my ($y, $mo, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, $6 // 0);
    _fail(usage => $bad) if $mo < 1 || $mo > 12 || $d < 1 || $d > 31 || $h > 23 || $mi > 59 || $s > 59;
    my $epoch = eval { timegm($s, $mi, $h, $d, $mo - 1, $y) };
    _fail(usage => $bad) unless defined $epoch && iso($epoch) eq sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $y, $mo, $d, $h, $mi, $s);
    return $epoch;
}

# the stored record as the contract has it: every field present, in order, hosts an array
sub normalise ($rec) {
    return unless ref $rec eq 'HASH';
    my %r = map { $_ => $rec->{$_} } @FIELDS;
    $r{hosts} = [] unless ref $r{hosts} eq 'ARRAY';
    return \%r;
}

# encode($rec): the record as one JSON object, the fields in contract order; "null" for none
sub encode ($rec) {
    my $r = normalise($rec) or return 'null';
    my $js = JSON::PP->new->canonical->allow_nonref;
    return '{' . join(',', map { $js->encode($_) . ':' . $js->encode($r->{$_}) } @FIELDS) . '}';
}

# encode_show($show): {"open":<object|null>,"last":<object|null>}
sub encode_show ($show) {
    return '{"open":' . encode($show->{open}) . ',"last":' . encode($show->{last}) . '}';
}

sub _read ($self, $key) {
    my $rec = $self->{registry}->cluster_get_json($self->{cluster}, $key);
    return unless defined $rec;
    _fail(failed => "the cluster key $key does not hold a maintenance window") unless ref $rec eq 'HASH';
    return normalise($rec);
}

# show(): { open => record|undef, last => record|undef }
sub show ($self) {
    # scalars first: _read returns an empty list for a key that is not there, which would shorten a hash constructor
    my $open = $self->_read(KEY_OPEN);
    my $last = $self->_read(KEY_LAST);
    return { open => $open, last => $last };
}

# is_past($rec): true when the record has an until time that has passed (it is still open in the record)
sub is_past ($self, $rec) {
    return 0 unless ref $rec eq 'HASH' && defined $rec->{until} && !defined $rec->{closed_at};
    my $e = eval { parse_until($rec->{until}) } // return 0;
    return $e <= $self->now ? 1 : 0;
}

sub _check_frozen ($self) {
    my $base = eval { $self->{registry}->config_base };
    return unless defined $base && length $base;
    my $line = HPS::Freeze::refusal($base);
    _fail(refused => $line) if defined $line;
    return;
}

# _hosts(@names): the registry HOSTNAME of each name (the whole HOSTNAME or its first label); unknown: notfound
sub _hosts ($self, @names) {
    my $reg = $self->{registry};
    my %by;
    for my $key ($reg->host_list_all) {
        next unless $reg->host_exists($key, 'HOSTNAME');
        my $h = $reg->host_get($key, 'HOSTNAME');
        next unless defined $h && length $h;
        $by{ lc $h } //= $h;
        $by{ lc HPS::Registry::short_name($h) } //= $h;
    }
    my %seen;
    for my $n (@names) {
        my $h = $by{ lc $n } // _fail(notfound => "no host named $n in the registry; nothing written");
        $seen{$h} = 1;
    }
    return sort keys %seen;
}

sub _next_id ($self, @recs) {
    my $day = strftime('%Y%m%d', gmtime $self->now);
    my $max = 0;
    for my $r (grep { ref $_ eq 'HASH' && defined $_->{id} } @recs) {
        my ($d, $n) = split /-/, $r->{id};
        $max = $n + 0 if defined $n && $d eq $day && $n > $max;
    }
    return sprintf('%s-%03d', $day, $max + 1);
}

sub _event ($self, %f) {
    HPS::Event::log_event(sub ($l, $m) { $self->{logger}->($l, $m) }, pri => 'notice', kind => 'maintenance', %f);
    return;
}

sub scope_text ($rec) { return $rec->{scope} eq 'hosts' ? join(',', @{ $rec->{hosts} }) : 'all' }

# open_window(reason =>, scope => 'all'|[hosts], until => text, by =>): the record written.
sub open_window ($self, %o) {
    my $reason = check_reason($o{reason});
    my $scope = $o{scope} // 'all';
    my @names = ref $scope eq 'ARRAY' ? @$scope : ($scope eq 'all' ? () : split(/,/, $scope, -1));
    my $all = !@names && (ref $scope eq 'ARRAY' ? 0 : $scope eq 'all');
    _fail(usage => '--scope is all, or a comma-separated list of host names')
        if !$all && (!@names || grep { !/$HOST_RE/ } @names);
    my $until_epoch = defined $o{until} ? parse_until($o{until}) : undef;
    $self->_check_frozen;
    _fail(refused => 'the time given to --until is not in the future')
        if defined $until_epoch && $until_epoch <= $self->now;
    my @hosts = $all ? () : $self->_hosts(@names);
    my $open = $self->_read(KEY_OPEN);
    _fail(refused => 'a maintenance window is already open: ' . summary($open) . '; close it first (hps-maintenance close)') if $open;
    my $last = $self->_read(KEY_LAST);
    my $by = $o{by} // HPS::Event::acting_user('operator');
    my $rec = {
        id        => $self->_next_id($open, $last),
        reason    => $reason,
        scope     => $all ? 'all' : 'hosts',
        hosts     => [ @hosts ],
        opened_at => iso($self->now),
        opened_by => $by,
        until     => defined $until_epoch ? iso($until_epoch) : undef,
        closed_at => undef,
        closed_by => undef,
    };
    $self->{registry}->cluster_set($self->{cluster}, 'maintenance_window', $rec);
    $self->_event(subject => $rec->{id}, state => 'open',
        text => "hps-maintenance: opened $rec->{id} reason=$rec->{reason} scope=" . scope_text($rec) . " by=$by"
            . (defined $rec->{until} ? " until=$rec->{until}" : ''));
    return $rec;
}

# close_window(id =>, by =>): the record closed. Without an id the open window is closed; with one, only that window.
sub close_window ($self, %o) {
    _fail(usage => '--id is YYYYMMDD-NNN, the id of the open window') if defined $o{id} && $o{id} !~ $ID_RE;
    $self->_check_frozen;
    my $open = $self->_read(KEY_OPEN) // _fail(notfound => 'no maintenance window is open');
    _fail(refused => "the open window is $open->{id}, not $o{id}; nothing closed") if defined $o{id} && $o{id} ne $open->{id};
    my $by = $o{by} // HPS::Event::acting_user('operator');
    my %rec = (%$open, closed_at => iso($self->now), closed_by => $by);
    # the last record first: a stop between the two writes leaves the window open, and close is run again
    $self->{registry}->cluster_set($self->{cluster}, 'maintenance_last', \%rec);
    $self->{registry}->cluster_unset($self->{cluster}, 'maintenance_window');
    $self->_event(subject => $rec{id}, state => 'closed',
        text => "hps-maintenance: closed $rec{id} reason=$rec{reason} scope=" . scope_text(\%rec) . " by=$by");
    return \%rec;
}

# summary($rec): one phrase about a window, for a refusal
sub summary ($rec) {
    return "$rec->{id} reason=$rec->{reason} scope=" . scope_text($rec) . " since=$rec->{opened_at}"
        . " until=" . ($rec->{until} // '-');
}

1;
