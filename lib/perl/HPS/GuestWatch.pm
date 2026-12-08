package HPS::GuestWatch;
# A guest the workload records say is running but its compute host does not
# run: an issue (kind guest-not-running, key workload and VM), found from the
# newest `vms` sample of hps-monitor (docs/MONITORING.md): no new node call.
# Independent of the cluster key workload_autostart: with it off the state is
# still reported. The issue is the one hps-workload autostart opens when a start
# fails (HPS::Workload::Autostart), so a guest has at most one.
#
# The `vms` check lists the RUNNING guests of a host (a label <vm>_vcpus,
# <vm>_rss, ... for each) and, apart, the paused ones (<vm>_paused_<reason>=1).
# A guest recorded running and in neither is shut off or no longer defined there.
# It is judged only when
#   * the host is reachable and its newest complete run has a vms check whose
#     line is whole (not cut short by syslog) and not so full that the list
#     could be cut (HPS::Metrics MAX_GUESTS);
#   * the sample is newer than the VM's recorded start (a sample from before a
#     start says nothing of it) and not older than STALE seconds;
#   * the host does not carry the host key drain (its guests were stopped on
#     purpose, undrain owns them);
#   * it has been missing from samples GRACE seconds apart: a host that just
#     restarted has no guest running for the minutes autostart needs.
# Resolved when the guest is listed (seen running), or its record no longer says
# running (stopped on purpose, suspended, destroyed). A paused guest is left to
# the guest-paused issue.
#
# Runs in hps-issue-watch's tick, rate limited to one scan every SCAN_EVERY
# seconds. State is in memory only: a restart of the watcher starts the GRACE
# again, it never raises an issue early.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::BootWatch ();
use HPS::Event ();
use HPS::Issues ();
use HPS::Metrics ();
use HPS::Registry ();
use HPS::Workload::Autostart ();

use constant SCAN_EVERY => 60;
use constant GRACE      => 300;
use constant STALE      => 900;

sub new ($class, %o) {
    my $reg = $o{registry} // HPS::Registry->new;
    return bless {
        registry => $reg, issues => $o{issues}, metrics => $o{metrics}, workload => $o{workload},
        now => $o{now} // sub { time }, logger => $o{logger} // \&_default_logger,
        next_scan => 0, off_since => {}, said => {},
    }, $class;
}

sub _default_logger ($level, $msg) {
    print STDERR "hps-guestwatch: $msg\n";
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-guestwatch: $msg");
    };
    return;
}

sub _now ($self) { return $self->{now}->() }
sub _reg ($self) { return $self->{registry} }
sub _issues ($self) { return $self->{issues} //= HPS::Issues->new(registry => $self->{registry}) }
sub _metrics ($self) { return $self->{metrics} //= HPS::Metrics->new(registry => $self->{registry}) }
sub _wl ($self) { return $self->{workload} //= do { require HPS::Workload; HPS::Workload->new(registry => $self->{registry}) } }
sub _msg ($e) { return ref $e && $e->can('message') ? $e->message : ($e // 'unknown error') =~ s/\s+\z//r }

sub _event ($self, $pri, $subject, $state, $text) {
    HPS::Event::log_event($self->{logger}, pri => $pri, kind => 'workload', subject => $subject, state => $state, text => $text);
    return;
}

sub _event_every ($self, $key, $every, @event) {
    my $now = $self->_now;
    return if defined $self->{said}{$key} && $now - $self->{said}{$key} < $every;
    $self->{said}{$key} = $now;
    $self->_event(@event);
    return;
}

# samples($metrics_result): {mac => {host, epoch, guests => {vm => 1}, paused => {vm => 1}}} of
# the hosts whose newest vms check can be trusted to list every running guest.
sub samples ($r) {
    my %out;
    for my $h (@{ $r->{hosts} // [] }) {
        next if $h->{unreachable} || $h->{stopped} || $h->{not_monitored} || !defined $h->{mac};
        my ($c) = grep { $_->{check} eq 'vms' } @{ $h->{checks} // [] };
        next unless $c && !$c->{truncated};
        my $g = HPS::Metrics::guest_perf($c->{perf});
        next if keys %$g >= HPS::Metrics::MAX_GUESTS;
        my %paused = map { /\A(.+)_paused_[a-z0-9]+\z/ ? ($1 => 1) : () } keys %{ $c->{perf} // {} };
        $out{ $h->{mac} } = { host => $h->{name} // $h->{host}, epoch => $c->{epoch}, guests => { map { $_ => 1 } keys %$g }, paused => \%paused };
    }
    return \%out;
}

# judge(%f): {state, why}. state: running, paused, wait (not judged), missing (off, but
# not yet for GRACE), off (raise the issue). Facts: sample (the host's, or undef), vm,
# since (epoch of the recorded start or undef), now, first_off (epoch of the first sample
# that did not list it, or undef), draining.
sub judge (%f) {
    my $s = $f{sample};
    return { state => 'wait', why => 'the host has no usable vms sample (unreachable, no vms check, cut short or too full)' } unless $s;
    return { state => 'wait', why => 'the host carries the host key drain' } if $f{draining};
    return { state => 'running', why => "listed by the vms sample of $s->{epoch}" } if $s->{guests}{ $f{vm} };
    return { state => 'wait', why => 'the sample is too old' } if $f{now} - $s->{epoch} > STALE;
    return { state => 'wait', why => 'the sample is older than the recorded start' } if defined $f{since} && $s->{epoch} < $f{since};
    return { state => 'paused', why => 'paused (the guest-paused issue owns it)' } if $s->{paused}{ $f{vm} };
    my $first = $f{first_off} // $s->{epoch};
    return { state => 'missing', why => "not in the vms sample of $s->{epoch}; first seen missing at $first, reported after " . GRACE . ' s' }
        if $s->{epoch} - $first < GRACE;
    return { state => 'off', why => "recorded running, not in the vms samples of the host since $first (newest $s->{epoch})" };
}

# tick(): one rate-limited scan. Returns the number of issues opened or resolved.
sub tick ($self) {
    my $now = $self->_now;
    return 0 if $now < $self->{next_scan};
    $self->{next_scan} = $now + SCAN_EVERY;
    my $reg = $self->_reg;
    my $c = eval { $reg->active_cluster } // return 0;
    my $m = eval { $self->_metrics->latest('all') };
    if (!$m) {
        $self->_event_every('metrics', 3600, 'warning', 'guestwatch', 'unreadable', 'cannot read the monitor results: ' . _msg($@)) if $@ && (ref $@ ? ($@->kind // '') ne 'notfound' : 1);
        return 0;
    }
    my $sample = samples($m);
    my $is = $self->_issues;
    my %open = map { $_->{key} => $_ } grep { ($_->{kind} // '') eq HPS::Workload::Autostart::KIND } eval { $is->list };
    my ($n, %seen) = (0);
    for my $key (sort eval { $reg->cluster_list($c) }) {
        my ($name) = $key =~ /\Aworkload_([a-z][a-z0-9-]{0,31})\z/ or next;
        my $rec = eval { $reg->cluster_get_json($c, $key) };
        next unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $rv = $rec->{vms}{$vm};
            next unless ref $rv eq 'HASH';
            my $ikey = HPS::Workload::Autostart::issue_key($name, $vm);
            my $running = ($rv->{state} // '') eq 'running' && !$rec->{destroy_pending};
            $seen{$ikey} = 1;
            if (!$running) {
                $n += $self->_close($open{$ikey}, $name, $vm, "the record says " . ($rec->{destroy_pending} ? 'partly destroyed' : $rv->{state} // 'nothing') . ' now, not running') if $open{$ikey};
                delete $self->{off_since}{$ikey};
                next;
            }
            my $host = $rv->{host};
            my $mac = defined $host && !ref $host ? eval { $self->_wl->_mac($host) } : undef;
            my $v = judge(sample => (defined $mac ? $sample->{$mac} : undef), vm => $vm, now => $now,
                since => scalar HPS::BootWatch::parse_stamp($rv->{started_at}), first_off => $self->{off_since}{$ikey},
                draining => (defined $mac && eval { $reg->host_exists($mac, 'drain') } ? 1 : 0));
            if ($v->{state} eq 'running') {
                delete $self->{off_since}{$ikey};
                $n += $self->_close($open{$ikey}, $name, $vm, $v->{why}) if $open{$ikey};
            }
            elsif ($v->{state} eq 'missing' || $v->{state} eq 'off') {
                $self->{off_since}{$ikey} //= $sample->{$mac}{epoch};
                if ($v->{state} eq 'off') {
                    $n += $self->_raise($open{$ikey}, $name, $vm, $sample->{$mac}{host}, $v->{why});
                }
            }
            elsif ($v->{state} eq 'paused') {
                delete $self->{off_since}{$ikey};
            }
            # wait: nothing is known now; what was known stays
        }
    }
    # An issue of a guest no record has any more: the workload was destroyed.
    for my $ikey (sort keys %open) {
        next if $seen{$ikey};
        my $f = $open{$ikey}{fields} // {};
        $n += $self->_close($open{$ikey}, $f->{workload} // '-', $f->{vm} // '-', 'the workload or the VM no longer has a record');
    }
    delete @{ $self->{off_since} }{ grep { !$seen{$_} } keys %{ $self->{off_since} } };
    return $n;
}

sub _raise ($self, $issue, $workload, $vm, $host, $why) {
    my $subject = "$workload/$vm";
    if ($issue) {
        $self->_event_every("off:$subject", HPS::Event::REMIND, 'warning', $subject, 'warning', "recorded running but its host does not run it ($host); issue $issue->{id}");
        return 0;
    }
    my $rec = eval {
        HPS::Workload::Autostart::open_issue($self->_issues, $workload, $vm, $host,
            "workload $workload VM $vm on $host is recorded running but is shut off (or not defined) there; start it with hps-workload start $workload --vm $vm",
            $why, 'hps-guestwatch');
    };
    unless ($rec) {
        $self->_event_every("err:$subject", 600, 'warning', $subject, 'failed', 'cannot open the guest-not-running issue: ' . _msg($@));
        return 0;
    }
    $self->_event('warning', $subject, 'warning', "recorded running but its host does not run it ($host); issue $rec->{id}");
    return 1;
}

sub _close ($self, $issue, $workload, $vm, $why) {
    my $ok = eval {
        $self->_issues->resolve($issue->{id}, $why, resolution => { by => 'monitor', action => 'hps-guestwatch', result => $why });
        1;
    };
    unless ($ok) {
        $self->_event_every("err:$workload/$vm", 600, 'warning', "$workload/$vm", 'failed', 'cannot resolve the guest-not-running issue: ' . _msg($@));
        return 0;
    }
    $self->_event('notice', "$workload/$vm", 'ok', "guest-not-running issue $issue->{id} resolved: $why");
    return 1;
}

1;
