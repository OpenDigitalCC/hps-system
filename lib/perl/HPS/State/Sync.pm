package HPS::State::Sync;
# The timer of the copy of the IPS state (docs/STATE.md, "The timer"): one pass of bin/hps-state-sync.
# It reads the generation counter and what each target (HPS::State::targets) last confirmed (the host key
# state_generation), queues one state-push job when a target does not hold the generation and none is
# queued or running, and keeps the issue state-lag: opened for a target that has been behind for more than
# three intervals, resolved when it holds the generation again.
#
# With no target a pass does nothing and logs nothing.
#
# "Behind for more than three intervals" counts from the later of the target's last confirmed push and the
# first pass that saw it behind (kept in the record as behind_since), not from the last confirmed push alone:
# on a quiet cluster that is hours old, and every change would otherwise be a lag at once. A target with no record at all (this boot server never
# pushed to it: the record is not part of the copy, so a new active instance has none) is not timed while the state is frozen: its count starts at
# the first pass after the thaw.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::State ();
use HPS::Generation ();
use HPS::Issues ();
use HPS::Freeze ();
use HPS::Event ();

use constant KEY            => 'ips_state_sync_seconds';
use constant DEFAULT        => 15;
use constant LAG_INTERVALS  => 3;
use constant JOB_KIND       => 'state-push';
use constant ISSUE_KIND     => 'state-lag';

# interval($getter): (seconds, @warnings). $getter->($key) gives the stored value or undef. A whole number
# 5..3600 is used; unset gives 15; anything else gives 15 and a warning.
sub interval ($getter) {
    my $raw = eval { $getter->(KEY) };
    return (DEFAULT) unless defined $raw && length $raw;
    my $v = $raw =~ s/\A\s+|\s+\z//gr;
    return ($v + 0) if $v =~ /\A[0-9]{1,4}\z/ && $v >= 5 && $v <= 3600;
    return (DEFAULT, KEY . "='$raw' is not a whole number of seconds from 5 to 3600; using " . DEFAULT);
}

sub _ago ($s) {
    return $s < 120 ? "$s s" : $s < 7200 ? int($s / 60) . ' min' : int($s / 3600) . ' h';
}

sub _issue_key ($issues, $name) {
    return HPS::Issues::make_key(ISSUE_KIND, HPS::Issues::check_fields({ host => $name }), 'host');
}

# once(registry => $reg, jobs => $jobs, issues => $issues, interval => S, now => sub, logger => sub ($level, $line))
# Returns {action, generation, behind => [names], job => id, opened => [names], resolved => [names]};
# action is none (no target), in-step (every target holds the generation), backing-off (every target that is
# behind is waiting out the back-off after refusals), job-active (a state-push job is queued or running) or
# queued (this pass queued one). While the state is frozen the pass opens and resolves no issue (the first pass
# after the thaw does); errors holds the lines of issue calls that died, which do not stop the pass.
sub once (%a) {
    my ($reg, $jobs, $issues) = @a{qw(registry jobs issues)};
    my $now      = ($a{now} // sub { time })->();
    my $interval = $a{interval} // DEFAULT;
    my $log      = $a{logger} // sub { };
    my @t = HPS::State::targets($reg);
    # A host that stopped being a target (its host key ips_state_target is off) gets no copy: the state-lag issue opened for it while it was
    # one is resolved here (not while the state is frozen, which refuses every write of an issue).
    my @off_resolved;
    if (!HPS::Freeze::info($reg->config_base)) {
        for my $h (HPS::State::off_hosts($reg)) {
            my $key = _issue_key($issues, $h->{name});
            my $done = 0;
            eval {
                return unless $issues->find_open($key);
                $issues->resolve_key($key, 'hps-state-sync', resolution => { by => 'monitor', action => 'the host is not a state target',
                    result => 'the host key ips_state_target is off' });
                $done = 1;
            };
            push @off_resolved, $h->{name} if $done;
        }
    }
    return { action => 'none', behind => [], opened => [], resolved => [@off_resolved] } unless @t;
    # ctrl-exec writes its own files; this moves the counter for them (HPS::State::count_external).
    HPS::State::count_external($a{root}) if defined $a{root};
    my $gen = HPS::Generation::current($reg->config_base);
    my (@behind, @opened, @resolved, @due, @errors);
    # A frozen state refuses every write of an issue: the pass leaves issues alone (the first pass after the thaw
    # recomputes them) and does the rest, the queueing of the push included.
    my $frozen = HPS::Freeze::info($reg->config_base) ? 1 : 0;
    # An issue call that dies for another reason is reported and does not stop the pass.
    my $try = sub ($what, $code) {
        return 1 if eval { $code->(); 1 };
        my $e = $@;
        $e =~ s/\s+\z//;
        push @errors, "$what: $e";
        HPS::Event::log_event($log, pri => 'warning', kind => 'issue', subject => ISSUE_KIND, state => 'failed',
            text => "hps-state-sync: $what: $e");
        return 0;
    };
    for my $t (@t) {
        my $rec  = HPS::State::record_get($reg, $t->{mac});
        my $held = $rec->{generation} // 0;
        my $key  = _issue_key($issues, $t->{name});
        if ($held >= $gen) {
            if (!$frozen) {
                my $done = 0;
                $try->("cannot resolve $key", sub {
                    return unless $issues->find_open($key);
                    $issues->resolve_key($key, 'hps-state-sync', resolution => { by => 'monitor', action => 'the state was copied to the target',
                        result => "the target holds generation $held" });
                    $done = 1;
                });
                push @resolved, $t->{name} if $done;
            }
            next;
        }
        push @behind, $t->{name};
        push @due, $t->{name} unless defined $rec->{next_try_at} && $rec->{next_try_at} > $now;    # not backing off
        # A target this boot server has never pushed to and never tried (no confirmation and no failure in its record: the record is not part of the
        # copy, so a new active instance after a takeover or a move starts with none) is not late yet while the state is frozen: its lag is counted
        # from the first pass after the thaw, not from the frozen start, in which the first push is made.
        next if $frozen && !defined $rec->{confirmed_at} && !defined $rec->{failed_at};
        if (!defined $rec->{behind_since} || (defined $rec->{confirmed_at} && $rec->{behind_since} < $rec->{confirmed_at})) {
            $rec->{behind_since} = $now;
            HPS::State::record_put($reg, $t->{mac}, $rec);
        }
        my $since = $rec->{behind_since};
        $since = $rec->{confirmed_at} if defined $rec->{confirmed_at} && $rec->{confirmed_at} > $since;
        my $age = $now - $since;
        if (!$frozen && $age > LAG_INTERVALS * $interval) {
            my $done = 0;
            $try->("cannot open $key", sub {
                return if $issues->find_open($key);
                my $why = defined $rec->{last_error} ? "; its last push failed: $rec->{last_error}" : '';
                $issues->open_issue(kind => ISSUE_KIND, fields => { host => $t->{name}, held => $held, current => $gen, age => $age },
                    key_fields => ['host'], severity => 'warning', by => 'hps-state-sync',
                    summary => "$t->{name} holds generation $held of the IPS state, the boot server is at $gen",
                    detail => "the target has been behind for " . _ago($age) . ", more than " . LAG_INTERVALS . " intervals of $interval s$why");
                $done = 1;
            });
            push @opened, $t->{name} if $done;
        }
    }
    my %r = (generation => $gen, behind => \@behind, opened => \@opened, resolved => [ @off_resolved, @resolved ], errors => \@errors);
    return { %r, action => 'in-step' } unless @behind;
    # Every target that is behind has refused and is waiting out its back-off (HPS::State::_failed): a job would
    # only skip them. The pass that finds one due queues it.
    return { %r, action => 'backing-off' } unless @due;
    if ($jobs->queued(JOB_KIND) || $jobs->running(JOB_KIND)) {
        return { %r, action => 'job-active' };
    }
    my $id = $jobs->submit(JOB_KIND);
    HPS::Event::log_event($log, pri => 'info', kind => 'job', subject => JOB_KIND, state => 'requested',
        text => 'hps-state-sync: ' . join(', ', @behind) . " not at generation $gen; queued job $id");
    return { %r, action => 'queued', job => $id };
}

1;
