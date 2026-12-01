package HPS::State::KeyWait;
# A new key is copied before it is used (docs/STATE.md, "A new key is copied before it is used"). The keysafe
# calls confirm() after it has written a new key file or a new stored secret and moved the generation counter;
# confirm() does not return until every target (HPS::State::targets) holds a generation that includes the
# write, or it refuses, naming the target. The key is not destroyed by a refusal.
#
#   - With no target the wait is skipped, with no log line and no file.
#   - Otherwise a state-push job is queued, or the one already queued is joined (a job that is only running
#     may have packed the state before the write, so it is not joined), and each target's host key
#     state_generation is read until it reaches the generation read after the counter moved, for up to
#     HPS_STATE_KEY_WAIT seconds (default 120, 1 to 86400). While nothing is queued or running and a target is
#     still behind, a new job is queued every 10 seconds.
#   - Inside the job runner (the environment names a job, HPS_RUNNER_JOB, which bin/hps-jobs sets) the push is
#     made in this process instead: the work lane holds one job at a time, so a job that waited for another
#     job in that lane would wait for itself.
#   - Until a target confirms, a marker file <key file>.pending holds the generation. The keysafe confirms
#     again, with the same wait, before it gives out a key that has the marker, so that a refused creation
#     cannot be turned into a use by asking again. The marker is not part of the state that is sent.
#
# confirm(registry => $reg, generation => N, marker => PATH, timeout => S, jobs => $jobs, push => sub,
#         in_job => 0|1, now => sub, sleep => sub, logger => sub): true when confirmed or nothing to wait for;
# dies with an HPS::Keysafe::Error (kind refused) when a target did not confirm in time.
# The options after marker are for tests; none of them turns the wait off.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Fcntl ();
use Time::HiRes ();
use HPS::State ();

use constant DEFAULT_WAIT   => 120;
use constant REQUEUE_EVERY  => 10;

# wait_seconds(): HPS_STATE_KEY_WAIT when it is a whole number of seconds from 1 to 86400, else 120.
sub wait_seconds () {
    my $v = $ENV{HPS_STATE_KEY_WAIT};
    return DEFAULT_WAIT unless defined $v && $v =~ /\A[0-9]{1,5}\z/ && $v >= 1 && $v <= 86400;
    return $v + 0;
}

sub _refuse ($msg) {
    require HPS::Keysafe;
    die HPS::Keysafe::Error->new('refused', $msg);
}

# unconfirmed($reg, $gen): the targets that do not hold the generation, with what they last said.
sub unconfirmed ($reg, $gen) {
    my @late;
    for my $t (HPS::State::targets($reg)) {
        my $rec = HPS::State::record_get($reg, $t->{mac});
        next if ($rec->{generation} // 0) >= $gen;
        push @late, { %$t, held => $rec->{generation} // 0, last_error => $rec->{last_error} };
    }
    return @late;
}

# The marker is made 0600 from the first moment (the umask is closed around the create, and the file is made with
# that mode); it is never opened up and narrowed after. An old marker is replaced by a new file.
sub _write_marker ($path, $gen) {
    unlink $path;
    my $old = umask(077);
    my $ok  = sysopen(my $fh, $path, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL() | Fcntl::O_NOFOLLOW(), 0600);
    umask($old);
    return unless $ok;
    print {$fh} "$gen\n";
    close $fh;
    return 1;
}

sub _default_push ($reg) {
    require HPS::Storage;
    my $root = $reg->config_base =~ s{/hps-config/?\z}{}r;
    $root = '/srv' if $root eq $reg->config_base;
    return HPS::State::push_all(registry => $reg, runner => HPS::Storage::Runner::HpsRun->new, root => $root, force => 1);
}

sub confirm (%a) {
    my $reg = $a{registry};
    my $gen = $a{generation};
    return 1 unless defined $gen;
    my @t = eval { HPS::State::targets($reg) };
    return 1 unless @t;
    _write_marker($a{marker}, $gen) if defined $a{marker};
    my $now   = $a{now}   // sub { time };
    my $sleep = $a{sleep} // sub ($s) { Time::HiRes::sleep($s) };
    my $limit = $a{timeout} // wait_seconds();
    my $in_job = exists $a{in_job} ? $a{in_job} : (defined $ENV{HPS_RUNNER_JOB} && length $ENV{HPS_RUNNER_JOB} ? 1 : 0);
    my $deadline = $now->() + $limit;
    my @late;
    # A key that is waiting is a request to copy now: a target that was backing off after a refusal is tried again.
    for my $l (unconfirmed($reg, $gen)) {
        my $rec = HPS::State::record_get($reg, $l->{mac});
        next unless defined $rec->{next_try_at};
        delete $rec->{next_try_at};
        HPS::State::record_put($reg, $l->{mac}, $rec);
    }
    if ($in_job) {
        eval { ($a{push} // sub { _default_push($reg) })->() };
        @late = unconfirmed($reg, $gen);
    }
    else {
        require HPS::Jobs;
        my $jobs = $a{jobs} // HPS::Jobs->new(registry => $reg);
        my $queue = sub {
            return if $jobs->queued('state-push') || $jobs->running('state-push');
            eval { $jobs->submit('state-push') };
            return;
        };
        # Join a job that is queued and has not been taken (it will pack after this write); else queue one.
        $jobs->queued('state-push') or eval { $jobs->submit('state-push') };
        my $next = $now->() + REQUEUE_EVERY;
        while (1) {
            @late = unconfirmed($reg, $gen);
            last unless @late;
            last if $now->() >= $deadline;
            $sleep->(1);
            if ($now->() >= $next) { $queue->(); $next = $now->() + REQUEUE_EVERY }
        }
    }
    if (@late) {
        my $l = $late[0];
        my $why = defined $l->{last_error} ? "; its last push said: $l->{last_error}" : '';
        my $when = $in_job ? 'by the push made here' : "within $limit s";
        _refuse("the key was created and is in the keysafe, but it was not confirmed on target $l->{name} $when "
            . "(it holds generation $l->{held}, generation $gen has the key)$why; it is not copied to every disk host, so it is not used");
    }
    unlink $a{marker} if defined $a{marker};
    return 1;
}

1;
