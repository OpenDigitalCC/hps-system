package StateNodes;
# Fake bootstrap layers for the tests of the push of the IPS state (HPS::State::push_all): a runner
# object with the call() of HPS::Storage::Runner::HpsRun that answers ips-state-status and
# ips-state-receive for each MAC from the receiver of HPS::State::Receive in a directory of its own, in
# this process. It keeps every call, refuses an input over the 1,048,576 bytes ctrl-exec accepts, and can
# be told to refuse or fail a step of one target.
use strict;
use warnings;
use JSON::PP ();
use File::Path qw(make_path);
use HPS::State::Receive;

our $CE_LIMIT = 1_048_576;

# new(base => DIR): the receiver of a MAC is DIR/<mac>.
sub new {
    my ($class, %o) = @_;
    return bless { base => $o{base}, calls => [], refuse => {}, unmounted => {}, down => {}, largest => 0, junk => {} }, $class;
}

sub root_of { my ($self, $mac) = @_; return "$self->{base}/$mac" }

# refuse($mac, $action, $text, $rc): the receiver of that MAC answers that action with this line and exit
# code (default 1) instead of doing it. $action may be 'status' (a failure of ips-state-status).
sub refuse { my ($self, $mac, $action, $text, $rc) = @_; $self->{refuse}{$mac}{$action} = [ $text, $rc // 1 ]; return }
sub allow  { my ($self, $mac, $action) = @_; delete $self->{refuse}{$mac}{$action}; return }

sub calls { return @{ $_[0]{calls} } }
sub calls_of { my ($self, $mac, $script) = @_; return grep { $_->{mac} eq $mac && (!defined $script || $_->{script} eq $script) } @{ $self->{calls} } }
sub count_action { my ($self, $mac, $action) = @_; return scalar grep { ($_->{script} eq 'ips-state-receive') && $_->{args}[0] eq $action } $self->calls_of($mac) }
sub reset_calls { $_[0]{calls} = []; $_[0]{largest} = 0; return }

sub call {
    my ($self, %c) = @_;
    push @{ $self->{calls} }, { mac => $c{mac}, script => $c{script}, args => [ @{ $c{args} // [] } ],
        input_len => defined $c{input} ? length $c{input} : undef };
    my $input = $c{input};
    # As ctrl-exec does for a script declared input=raw: a run with no input field is refused.
    return { rc => 1, stdout => '',
        stderr => "invalid input: script takes input=raw: exactly one input field is required, got 0\n" }
        if $c{script} eq 'ips-state-receive' && !(defined $input && length $input);
    if (defined $input) {
        $self->{largest} = length $input if length $input > $self->{largest};
        return { rc => 1, stdout => '', stderr => "the run was refused: input is over $CE_LIMIT bytes\n" } if length $input > $CE_LIMIT;
    }
    return { rc => 1, stdout => '', stderr => "no registered agent for $c{mac}\n" } if $self->{down}{ $c{mac} };
    my $root = $self->root_of($c{mac});
    make_path($root);
    if ($c{script} eq 'ips-state-status') {
        if (my $r = $self->{refuse}{ $c{mac} }{status}) { return { rc => $r->[1], stdout => '', stderr => "$r->[0]\n" } }
        return { rc => 0, stdout => "this is not json\n", stderr => '' } if $self->{junk}{ $c{mac} };
        my $s = HPS::State::Receive::status($root);
        $s->{mounted} = $self->{unmounted}{ $c{mac} } ? JSON::PP::false : JSON::PP::true;
        $s->{state_root} = $root;
        $s->{holder} = -e "$root/live.holder" ? JSON::PP::true : JSON::PP::false;
        return { rc => 0, stdout => JSON::PP->new->canonical->encode($s) . "\n", stderr => '' };
    }
    if ($c{script} eq 'ips-state-receive') {
        my ($action, @args) = @{ $c{args} };
        if (my $r = $self->{refuse}{ $c{mac} }{$action}) { return { rc => $r->[1], stdout => "$r->[0]\n", stderr => '' } }
        return { rc => 3, stdout => '', stderr => "[ips-state-receive] refused: the state volume is not mounted\n" } if $self->{unmounted}{ $c{mac} };
        my $r = HPS::State::Receive::receive($root, $action, \@args, $input // '');
        (my $t = $r->{text}) =~ s/\s+/ /g;
        return { rc => $r->{ok} ? 0 : 1, stdout => "$t\n", stderr => '' };
    }
    return { rc => 127, stdout => '', stderr => "no such script $c{script}\n" };
}

1;
