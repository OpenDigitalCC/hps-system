package HPS::IssueHeal;
# The self-healing of mirror-leg and zfs-vdev issues (docs/ISSUES.md), run by
# hps-issue-watch after every poll (tick). For each open or healing issue of
# those kinds whose time has come, through the runner (scripts/hps-run.sh, as
# HPS::Workload).
#
# mirror-leg:
#   1. mirror-status <mirror> on the issue's host (every non-clean mirror of
#      that host when the issue names no mirror, as the kernel fallback rule):
#        clean     -> resolved "by mirror-status clean"
#        resyncing -> healing; checked again in CHECK_DELAY
#        absent    -> not assembled (the VM is stopped): a failed attempt
#        exit 3    -> the host does not know the mirror: needs-human
#   2. degraded: the workload record (cluster key workload_<name>) whose VM on
#      that host has the disk /dev/md/<mirror> gives the leg specs; the legs to
#      bring back are those mirror-status does not show as active members (the
#      one the marker named, leg=<iqn>@<portal>, when it is one of them); none
#      is a failed attempt (an active member is never "rejoined");
#      mirror-rejoin <mirror> --leg <spec> for each:
#        all exit 0      -> healing (resync from the bitmap); checked in CHECK_DELAY
#        a DIVERGED line -> needs-human, severity urgent, no more attempts
#                           (exit 3 with "DIVERGED ...": a human decision)
#        otherwise       -> a failed attempt (another exit 3 refusal, such as
#                           UNREADABLE while the leg's target is down, is retried)
#
# zfs-vdev (a pool disk the kernel reported I/O errors on; fields host, pool,
# vdev): storage-vdev-online <pool> <vdev> on the host. Its last lines are
# "POOL <pool> <health>" and "VDEV <pool> <vdev> <state> resilver=<yes|no>":
#        exit 0, ONLINE, resilver=no  -> resolved "by zpool status ..."; and when
#                                        the POOL line says ONLINE and no other
#                                        zfs-vdev issue of that host and pool is
#                                        unresolved, the zfs-pool issue of that
#                                        host and pool is resolved too
#        exit 0, ONLINE, resilver=yes -> healing; checked in CHECK_DELAY
#        exit 3 "not present"         -> the disk is still away: a failed attempt
#        any other exit 3             -> needs-human (no such vdev or pool, a
#                                        state online does not apply to)
#        otherwise                    -> a failed attempt
# zfs-pool issues are not healed themselves (see above, and the monitor's OK).
#
# guest-paused (a guest the hypervisor paused on a disk I/O error; fields host,
# guest, reason, and workload once known): HPS::GuestHeal. vm-status on the host
# says whether the guest is still paused and why; a guest paused for an I/O error
# is resumed with vm-resume (which checks every disk of the guest itself) once the
# host's mirror-leg and storage-path issues have had their turn (up to
# HPS::GuestHeal::WAIT_CAP seconds); a guest paused by an operator, of a workload
# recorded stopped or suspended, or on a host with the key drain is never resumed;
# state that cannot be read is reported (event state unreadable), never acted on.
#        running / shut off / not defined -> resolved (resumed, or stopped)
#        vm-resume exit 0                 -> healing; checked again in CHECK_DELAY;
#                                            paused again by then is a failed attempt
#        wait (draining, other issues)    -> nothing tried, nothing counted, looked at
#                                            again in HPS::GuestHeal::WAIT_DELAY
#        refusal for the disks, node down -> a failed attempt (backoff); after
#                                            HPS::GuestHeal::MAX_TRIES the issue needs a
#                                            human, with the last refusal in its trail
#        operator pause, recorded stopped -> needs-human at once
#
# A failed attempt waits by the backoff (DELAYS, then the cap); at the cap the
# issue is escalated to urgent once. The first attempt is FIRST_DELAY after the
# healer first sees the issue. Every attempt and check is in the trail with the
# node's result line. Issues that are resolved or need a human are never touched.
#
# om3-hb (IPS-34 item 16): resolved by state. om3 prints "end a send error
# period" only while its daemon runs; a daemon restarted in between never does,
# and the issue would stay open (and turn urgent) while the peer beats. So each
# open om3-hb issue, once OM3_QUIET seconds passed since it was last reported,
# is checked every OM3_CHECK seconds (the watcher's tick): the node script
# osvc-status runs on the issue's host (the reader of hps-monitor's osvc_hb
# check and of `hps-osvc status`), and when the peer named in the key is not in
# its stale list the issue resolves "by osvc_hb: peer <peer> beating". A peer
# still stale, or a daemon not answering, leaves it open (a check in the trail).
# The log's end line still resolves it as before.
#
# Storage back (IPS-34): when a portal's storage returns - a storage-path issue
# that names it resolves (resolved(), from hps-issue-watch) or a storage host's
# storage-up finishes (storage_back(), from hps-storage up with the host's
# export portals) - every open or healing mirror-leg issue with a leg on that
# portal is due at once (heal.next_at = now; attempts unchanged), with a trail
# entry "retry storage <portal> back". The rejoin then waits for the healer's
# next tick, not for the rest of a backoff step of up to 15 minutes.
#
# Away, then back (escalated for unreachability): an issue that went to
# needs-human because the heal was impossible while a host was away (the node
# answered but had lost its mirror with its restart: mirror-status exit 3; a
# paused guest whose every failed try was the node not answering) records
# heal.cause = away and the host's ctrl_exec_paired_at at that time. Any other
# escalation records heal.cause = refusal (DIVERGED, no workload record, a pause
# an operator made, a refusal for the disks): a person judges those and nothing
# here retries them. An away issue gets its attempts again (as hps-issues retry:
# attempts 0, open, due now; trail "retry" with the cause) once per return event:
# the storage-up of a host holding one of its legs (retry_portal), or the issue's
# own host pairing again (its ctrl_exec_paired_at differs from the one recorded;
# checked every tick). If the fresh attempts escalate again the issue stays until
# the next return event or a manual retry. A third return event is the IPS
# assembling the mirror: a successful hps-workload start or resume of a VM
# (assembled(), called from HPS::Workload) retries the away issues that name
# one of its mirrors (mirror-leg) or the guest (guest-paused), and makes the open
# or healing mirror-leg issues of those mirrors due at once.
#
# A mirror the node does not know (mirror-status exit 3) for a VM the workload
# records as not running (stopped, suspended, defined, creating) is not a fault:
# nothing to heal until the guest is started. The outcome is idle: no attempt
# counted, no escalation, the issue looked at again every DELAYS[-1] seconds, and
# due at once when a start assembles the mirror. Only a VM recorded running (or
# with no state recorded), whose node answers without its mirror, is escalated
# (cause away).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::GuestHeal ();
use HPS::Issues ();
use HPS::Log ();
use HPS::Registry ();
use Time::Local ();

use constant FIRST_DELAY => 30;
use constant CHECK_DELAY => 30;
use constant OM3_QUIET  => 30;    # seconds since the last report before the first state check
use constant OM3_CHECK  => 60;    # seconds between state checks of one om3-hb issue
our @DELAYS = (60, 120, 300, 900);    # after failed attempt 1, 2, 3, 4 and later

# new(issues => HPS::Issues, runner => obj with call(mac, script, args), now => sub)
sub new ($class, %o) {
    my $issues = $o{issues} // HPS::Issues->new;
    my $runner = $o{runner};
    if (!$runner) {
        require HPS::Storage;
        $runner = HPS::Storage::Runner::HpsRun->new;
    }
    return bless { issues => $issues, runner => $runner, now => $o{now} // sub { time },
        kinds => { 'mirror-leg' => 1, 'zfs-vdev' => 1, 'guest-paused' => 1 }, om3_next => {} }, $class;
}

sub _now ($self) { return $self->{now}->() }
sub _reg ($self) { return $self->{issues}->registry }

# backoff($attempts): seconds to wait after that many failed attempts.
sub backoff ($n) { return $DELAYS[ $n < 1 ? 0 : $n > @DELAYS ? $#DELAYS : $n - 1 ] }

# tick(): one pass over the due issues. Returns the number handled.
sub tick ($self) {
    my $n = 0;
    my $issues = $self->{issues};
    $n += $self->hosts_back;
    for my $rec ($issues->list) {
        if ($rec->{kind} eq 'om3-hb' && $rec->{state} ne 'resolved') {
            $n += $self->om3_check($rec);
            next;
        }
        next unless $self->{kinds}{ $rec->{kind} } && ($rec->{state} eq 'open' || $rec->{state} eq 'healing');
        my $h = $rec->{heal};
        if (ref $h ne 'HASH' || !defined $h->{next_at}) {
            $issues->update($rec->{id}, sub ($r) {
                $r->{heal} = { attempts => ($h->{attempts} // 0), next_at => $self->_now + FIRST_DELAY } if ref $h ne 'HASH' || !defined $h->{next_at};
            });
            next;
        }
        next if $h->{next_at} > $self->_now;
        $self->heal($rec);
        $n++;
    }
    # the standing lines of the paused guests, and the clearing ones
    $n += eval { HPS::GuestHeal::events($self) } // 0;
    return $n;
}

# _epoch($iso): epoch of an ISO UTC time (YYYY-MM-DDTHH:MM:SSZ), 0 when unreadable.
sub _epoch ($iso) {
    my @p = ($iso // '') =~ /\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z\z/ or return 0;
    return eval { Time::Local::timegm($p[5], $p[4], $p[3], $p[2], $p[1] - 1, $p[0]) } // 0;
}

# osvc_peer_state($stdout, $peer): 'beating', 'stale' or 'unknown' from the
# summary line of osvc-status:
#   OSVC <node> peers=<n> beating=<n> stale=<comma list or -> frozen=<yes|no>
# beating: the peer is not in the stale list and at least one peer beats.
sub osvc_peer_state ($stdout, $peer) {
    my ($line) = grep { /\AOSVC \S+ peers=[0-9]+ / } reverse split /\n/, $stdout // '';
    return ('unknown', '') unless defined $line;
    my ($beating) = $line =~ /\bbeating=([0-9]+)/;
    my ($stale)   = $line =~ /\bstale=(\S+)/;
    return ('unknown', $line) unless defined $beating && defined $stale;
    my %stale = map { HPS::Registry::short_name($_) => 1 } grep { $_ ne '-' } split /,/, $stale;
    return ('stale', $line) if $stale{ HPS::Registry::short_name($peer) };
    return ($beating > 0 ? 'beating' : 'unknown', $line);
}

# om3_check($rec): the state check of one open om3-hb issue when it is due.
# Returns 1 when osvc-status was run.
sub om3_check ($self, $rec) {
    my $now = $self->_now;
    my $id  = $rec->{id};
    my $quiet = _epoch($rec->{last_seen_at}) + OM3_QUIET;
    my $due = $self->{om3_next}{$id} // $quiet;
    $due = $quiet if $quiet > $due;
    return 0 if $due > $now;
    $self->{om3_next}{$id} = $now + OM3_CHECK;
    my $f = $rec->{fields} // {};
    my ($host, $peer) = ($f->{host} // '', $f->{peer} // '');
    my $mac = $self->find_host($host);
    return 0 unless defined $mac && length $peer;
    my $issues = $self->{issues};
    my $r = $self->_call($mac, 'osvc-status');
    my ($state, $line) = $r->{rc} == 1 ? ('unknown', '') : osvc_peer_state($r->{stdout}, $peer);
    if ($state eq 'beating') {
        delete $self->{om3_next}{$id};
        $issues->resolve($id, "osvc_hb: peer $peer beating",
            resolution => { by => 'healer', action => "osvc_hb check: osvc-status on $host",
                result => "osvc_hb: peer $peer beating ($line)" });
        return 1;
    }
    my $why = $state eq 'stale' ? "peer $peer stale ($line)"
        : "osvc-status exit $r->{rc}: " . (length $line ? $line : result_line($r) || 'no summary line');
    $issues->update($id, sub ($x) {
        return if $x->{state} eq 'resolved';
        $issues->trail($x, 'check', "osvc_hb: $why");
    });
    return 1;
}

# resolved($rec): an issue was resolved; a storage-path issue whose fields name
# a portal (<ip>:<port>) makes the mirror-leg issues on that portal due now.
# Returns the ids made due.
sub resolved ($self, $rec) {
    return () unless ref $rec eq 'HASH' && ($rec->{kind} // '') eq 'storage-path';
    my $portal = ($rec->{fields} // {})->{portal};
    return () unless defined $portal && length $portal;
    return $self->retry_portal($portal);
}

# storage_back(@portals): a storage host is up again (its storage-up finished):
# retry_portal for each of its export portals. Returns the ids made due.
sub storage_back ($self, @portals) {
    my %seen;
    return map { $self->retry_portal($_) } grep { defined && length && !$seen{ _portal_ip($_) }++ } @portals;
}

# _portal_ip($portal): the address of <ip> or <ip>:<port>.
sub _portal_ip ($portal) { return $portal =~ s/:[0-9]+\z//r }

# leg_on_portal($rec, $ip): true when the mirror-leg issue has a leg on $ip: the
# marker's leg=<iqn>@<ip>:<port>, or a leg spec iscsi:<ip>[:<port>]:<iqn> of the
# workload disk /dev/md/<mirror> on its host.
sub leg_on_portal ($self, $rec, $ip) {
    my $f = $rec->{fields} // {};
    return 1 if defined $f->{leg} && $f->{leg} =~ /\@\Q$ip\E(?::[0-9]+)?\z/;
    return 0 unless defined $f->{mirror};
    my $mac = $self->find_host($f->{host} // '') // return 0;
    my $wd = $self->workload_disk($mac, $f->{mirror}) or return 0;
    return (grep { /\Aiscsi:\Q$ip\E:/ } @{ $wd->{specs} }) ? 1 : 0;
}

# retry_portal($portal): every open or healing mirror-leg issue with a leg on the
# portal is due now; trail "retry storage <portal> back". An issue already due
# is left as it is. A needs-human one whose cause is away (see the head of this
# file) is retried once (auto_retry); one escalated for a refusal is left. Returns
# the ids made due.
sub retry_portal ($self, $portal) {
    my $ip = _portal_ip($portal);
    my $issues = $self->{issues};
    my @ids;
    for my $rec ($issues->list) {
        next unless $rec->{kind} eq 'mirror-leg' && ($rec->{state} eq 'open' || $rec->{state} eq 'healing' || is_away($rec));
        next unless $self->leg_on_portal($rec, $ip);
        my $now = $self->_now;
        my $done;
        $issues->update($rec->{id}, sub ($r) {
            if (is_away($r)) {
                $done = auto_retry($issues, $r, $now, "storage $ip back (escalated while it was away)");
                return;
            }
            return unless $r->{state} eq 'open' || $r->{state} eq 'healing';
            my $h = $r->{heal} //= { attempts => 0 };
            return if defined $h->{next_at} && $h->{next_at} <= $now;
            $h->{next_at} = $now;
            $issues->trail($r, 'retry', "storage $ip back");
            $done = 1;
        });
        next unless $done;
        push @ids, $rec->{id};
        $issues->_log('info', "hps-issue: retry $rec->{id} $rec->{key}: storage $ip back, healing now");
    }
    return @ids;
}

# is_away($rec): true for a needs-human issue escalated only because the heal was
# impossible while a host was away (heal.cause eq 'away'). Every other escalation,
# and one made before the cause was recorded, is a decision for a person.
sub is_away ($rec) {
    return ($rec->{state} // '') eq 'needs-human' && ref $rec->{heal} eq 'HASH' && ($rec->{heal}{cause} // '') eq 'away' ? 1 : 0;
}

# unreachable($r): true when a runner result says the node did not answer (the
# dispatcher's own words, or the runner itself failing) as against a script that
# ran and refused or failed.
sub unreachable ($r) {
    return 0 unless ($r->{rc} // 0) == 1;
    return ($r->{stderr} // '') =~ /\bis unreachable\b|did not respond|no route to host|\brunner: |cannot run / ? 1 : 0;
}

# auto_retry($issues, $rec, $now, $why): in an update callback, an away issue back
# to open with fresh attempts, due now, as hps-issues retry does; the trail names
# the automatic retry and its cause. Returns 1.
sub auto_retry ($issues, $r, $now, $why) {
    $issues->trail($r, 'retry', "automatic retry: $why");
    $issues->set_state($r, 'open', 'back to open for an automatic retry');
    $r->{heal} = { attempts => 0, next_at => $now };
    return 1;
}

# paired_at($host): the host's ctrl_exec_paired_at ('' when it is not paired or
# the registry cannot say).
sub paired_at ($self, $host) {
    my $mac = $self->find_host($host) // return '';
    return eval { $self->_reg->host_get($mac, 'ctrl_exec_paired_at') } // '';
}

# hosts_back(): every away issue whose own host paired again since the escalation
# is retried once. Returns the number retried.
sub hosts_back ($self) {
    my $issues = $self->{issues};
    my $n = 0;
    for my $rec ($issues->list) {
        next unless is_away($rec);
        my $host = ($rec->{fields} // {})->{host} // '';
        my $now = $self->paired_at($host);
        next unless length $now && $now ne ($rec->{heal}{away_pair} // '');
        my $done;
        $issues->update($rec->{id}, sub ($r) {
            return unless is_away($r);
            $done = auto_retry($issues, $r, $self->_now, "host $host paired again (escalated while it was away)");
        });
        next unless $done;
        $n++;
        $issues->_log('info', "hps-issue: retry $rec->{id} $rec->{key}: host $host paired again, healing now");
    }
    return $n;
}

# assembled($issues, $host, \@mirrors, $guest, $why): the IPS assembled the
# mirrors of a guest on $host (a successful start or resume of the VM). Away
# mirror-leg issues of those mirrors (or naming no mirror) and away guest-paused
# issues of the guest get auto_retry with the trail "automatic retry: $why"; open
# or healing mirror-leg issues of those mirrors are made due now. A refusal, and
# an escalation made before the cause was recorded, is left. Returns the ids.
sub assembled ($issues, $host, $mirrors, $guest, $why) {
    my %m = map { $_ => 1 } @$mirrors;
    my $short = HPS::Registry::short_name($host);
    my $now = $issues->now;
    my @ids;
    for my $rec ($issues->list) {
        my $f = $rec->{fields} // {};
        next unless HPS::Registry::short_name($f->{host} // '') eq $short;
        my $mine = $rec->{kind} eq 'mirror-leg' ? (!defined $f->{mirror} || $m{ $f->{mirror} })
                 : $rec->{kind} eq 'guest-paused' ? (($f->{guest} // '') eq $guest)
                 : 0;
        next unless $mine;
        my $done;
        $issues->update($rec->{id}, sub ($r) {
            if (is_away($r)) { $done = auto_retry($issues, $r, $now, "$why (escalated while it was away)"); return }
            return unless $r->{kind} eq 'mirror-leg' && ($r->{state} eq 'open' || $r->{state} eq 'healing');
            my $h = $r->{heal} //= { attempts => 0 };
            return if defined $h->{next_at} && $h->{next_at} <= $now;
            $h->{next_at} = $now;
            $issues->trail($r, 'retry', $why);
            $done = 1;
        });
        next unless $done;
        push @ids, $rec->{id};
        $issues->_log('info', "hps-issue: retry $rec->{id} $rec->{key}: $why, healing now");
    }
    return @ids;
}

# _call($mac, $script, @args): {rc, stdout, stderr}; a runner that dies is rc 1.
sub _call ($self, $mac, $script, @args) {
    my $r = eval { $self->{runner}->call(mac => $mac, script => $script, args => [@args]) };
    return { rc => 1, stdout => '', stderr => 'runner: ' . ($@ =~ s/\s+\z//r) } unless ref $r eq 'HASH';
    return $r;
}

# result_line($r): the line that says what the node did: a DIVERGED or MIRROR
# line, else the last line of stderr, else of stdout.
sub result_line ($r) {
    my @out = grep { /\S/ } split /\n/, $r->{stdout} // '';
    my ($d) = grep { /\A(?:DIVERGED|MIRROR) / } reverse @out;
    return $d if defined $d;
    my @err = grep { /\S/ && !/\A\+ / } split /\n/, $r->{stderr} // '';
    return $err[-1] // $out[-1] // '';
}

# find_host($name): the host key of a MAC or host name, undef when unknown.
sub find_host ($self, $name) {
    return eval { HPS::Log->new(registry => $self->_reg)->find_host($name) };
}

# workload_disk($mac, $mirror): {workload, vm, specs} of the VM on host $mac with
# the disk /dev/md/$mirror, from the workload records; undef when none.
sub workload_disk ($self, $mac, $mirror) {
    my $reg = $self->_reg;
    my $c = eval { $reg->active_cluster } // return undef;
    for my $key ($reg->cluster_list($c)) {
        my ($wl) = $key =~ /\Aworkload_(.+)\z/ or next;
        next if $wl =~ /_destroyed\z/;
        my $rec = eval { $reg->cluster_get_json($c, $key) };
        next unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $v = $rec->{vms}{$vm};
            next unless ref $v eq 'HASH' && ref $v->{disks} eq 'HASH';
            my $vmac = $self->find_host($v->{host} // '');
            next unless defined $vmac && $vmac eq $mac;
            for my $d (sort keys %{ $v->{disks} }) {
                my $disk = $v->{disks}{$d};
                next unless ref $disk eq 'HASH' && ($disk->{md} // '') eq "/dev/md/$mirror";
                return { workload => $wl, vm => $vm, vm_state => ($v->{state} // ''), specs => [ @{ $disk->{legs} // [] } ] };
            }
        }
    }
    return undef;
}

# missing_legs(\@specs, $status_stdout, $hint): the specs to rejoin: the legs
# mirror-status does not show as active members (no device recorded, or its
# device on no mdadm line except a faulty or removed one). Of those, the one the
# marker named ($hint, <iqn>@<portal>) when it is among them. An active member
# is never returned: rejoining it is a no-op that leaves the mirror degraded.
sub missing_legs ($specs, $stdout, $hint = undef) {
    my %dev;
    my @other;
    for my $l (split /\n/, $stdout // '') {
        if ($l =~ /\ALEG (\S+) .*\bdev=(\S*)/) { $dev{$1} = $2 }
        else { push @other, $l }
    }
    my @miss = grep {
        my $d = $dev{$_} // '';
        !length($d) || !grep { index($_, $d) >= 0 && !/faulty|removed/i } @other;
    } @$specs;
    if (defined $hint && $hint =~ /\A(.+)@(.+)\z/) {
        my ($iqn, $portal) = ($1, $2);
        (my $ip = $portal) =~ s/:3260\z//;    # the marker writes <ip>:3260, a spec may hold the bare ip
        my @m = grep { $_ eq "iscsi:$portal:$iqn" || $_ eq "iscsi:$ip:$iqn" } @miss;
        @m = grep { /:\Q$iqn\E\z/ } @miss unless @m;
        return @m if @m;
    }
    return @miss;
}

# _mirror($mac, $host, $mirror, $hint): {outcome => clean|healing|failed|human, detail, attempted}
sub _mirror ($self, $mac, $host, $mirror, $hint) {
    my $st = $self->_call($mac, 'mirror-status', $mirror);
    my $line = result_line($st);
    # exit 3: neither the sidecar nor the array is on the node, which is what a restart leaves (nodes run from RAM).
    # A VM the workload records as not running has nothing to heal yet: idle. Otherwise away.
    if ($st->{rc} == 3) {
        my $wd = $self->workload_disk($mac, $mirror);
        return { outcome => 'idle', detail => "mirror-status: $mirror is not on $host and workload $wd->{workload} records VM $wd->{vm} $wd->{vm_state}: not started, nothing to heal until it is (a start retries this)" }
            if $wd && $wd->{vm_state} =~ /\A(?:stopped|suspended|defined|creating)\z/;
    }
    return { outcome => 'human', away => 1, detail => "mirror-status: $mirror is not a mirror on $host ($line)" } if $st->{rc} == 3;
    return { outcome => 'failed', detail => "mirror-status $mirror exit $st->{rc}: $line" } if $st->{rc} != 0;
    my ($state) = ($st->{stdout} // '') =~ /^MIRROR \Q$mirror\E (\S+)\s*$/m;
    $state //= 'unknown';
    return { outcome => 'clean', detail => "mirror-status clean ($mirror)", by => 'mirror-status clean' } if $state eq 'clean';
    return { outcome => 'healing', detail => "mirror-status: $mirror resyncing" } if $state eq 'resyncing';
    return { outcome => 'failed', detail => "mirror-status: $mirror absent (not assembled on $host)" } if $state eq 'absent';
    my $wd = $self->workload_disk($mac, $mirror)
        or return { outcome => 'human', detail => "no workload record has a VM on $host with the mirror $mirror: nothing to rejoin from" };
    return { outcome => 'human', detail => "workload $wd->{workload} VM $wd->{vm}: no leg specs for $mirror" } unless @{ $wd->{specs} };
    my @legs = missing_legs($wd->{specs}, $st->{stdout}, $hint);
    return { outcome => 'failed', detail => "$state; every leg of $mirror is an active member: nothing to rejoin (checked again later)" }
        unless @legs;
    my (@d, %o, @done);
    for my $spec (@legs) {
        my $r = $self->_call($mac, 'mirror-rejoin', $mirror, '--leg', $spec);
        my $l = result_line($r);
        push @d, "mirror-rejoin $mirror --leg $spec exit $r->{rc}" . (length $l ? ": $l" : '');
        push @done, "mirror-rejoin $mirror --leg $spec (re-add from bitmap)" if $r->{rc} == 0;
        # Only DIVERGED is a human decision; every other refusal (UNREADABLE
        # while the leg's target is down, ...) is retried by the backoff.
        $o{ $r->{rc} == 0 ? 'ok' : ($r->{rc} == 3 && $l =~ /\ADIVERGED /) ? 'human' : 'failed' }++;
    }
    my $outcome = $o{human} ? 'human' : $o{failed} ? 'failed' : 'healing';
    return { outcome => $outcome, detail => "$state; " . join('; ', @d), attempted => 1,
        (@done ? (action => join('; ', @done)) : ()) };
}

# attempt($rec): the outcome {outcome, detail, attempted, by} of one heal.
sub attempt ($self, $rec) {
    return HPS::GuestHeal::attempt($self, $rec) if $rec->{kind} eq 'guest-paused';
    my $f = $rec->{fields} // {};
    my $host = $f->{host} // '';
    my $mac = $self->find_host($host);
    return { outcome => 'human', detail => "host '$host' is not in the registry" } unless defined $mac;
    return $self->_vdev($mac, $host, $f) if $rec->{kind} eq 'zfs-vdev';
    return $self->_mirrors($mac, $host, $f);
}

# _vdev($mac, $host, \%fields): one storage-vdev-online of the issue's vdev.
sub _vdev ($self, $mac, $host, $f) {
    my ($pool, $vdev) = ($f->{pool}, $f->{vdev});
    return { outcome => 'human', detail => 'the issue names no pool and vdev' } unless defined $pool && defined $vdev;
    my $r = $self->_call($mac, 'storage-vdev-online', $pool, $vdev);
    my $out = $r->{stdout} // '';
    my ($vstate, $resilver) = $out =~ /^VDEV \S+ \S+ (\S+) resilver=(yes|no)\s*$/m;
    my ($health) = $out =~ /^POOL \S+ (\S+)\s*$/m;
    my $did = ($r->{stderr} // '') =~ /^\+ zpool online /m ? 1 : 0;
    my $line = result_line($r);
    my $d = "storage-vdev-online $pool $vdev exit $r->{rc}" . (defined $vstate ? ": $vdev $vstate resilver=$resilver" : length $line ? ": $line" : '');
    if ($r->{rc} == 3) {
        return { outcome => 'failed', detail => "$d (not present: the disk is still away)", attempted => 1 }
            if ($r->{stderr} // '') =~ /\bnot present: /;
        return { outcome => 'human', detail => "$d; " . $line, attempted => 1 };
    }
    return { outcome => 'failed', detail => $d, attempted => 1 } if $r->{rc} != 0 || !defined $vstate || $vstate ne 'ONLINE';
    my @act = $did ? (action => "zpool online $pool $vdev; zpool clear") : ();
    return { outcome => 'healing', detail => "$d (resilvering)", attempted => $did, @act } if $resilver eq 'yes';
    return { outcome => 'clean', detail => $d, attempted => $did, pool_health => $health // 'unknown',
        by => "zpool status: $vdev ONLINE, no resilver", result => "$vdev ONLINE, no resilver running", @act };
}

# _mirrors($mac, $host, \%fields): the combined outcome over the issue's mirror(s).
sub _mirrors ($self, $mac, $host, $f) {
    my @mirrors;
    if (defined $f->{mirror}) {
        @mirrors = ($f->{mirror});
    } else {
        my $st = $self->_call($mac, 'mirror-status');
        return { outcome => 'failed', detail => "mirror-status exit $st->{rc}: " . result_line($st) } if $st->{rc} != 0;
        my %s = ($st->{stdout} // '') =~ /^MIRROR (\S+) (\S+)\s*$/mg;
        # absent: not assembled (a stopped VM), nothing of a running array to heal
        @mirrors = sort grep { $s{$_} ne 'clean' && $s{$_} ne 'absent' } keys %s;
        return { outcome => 'clean', detail => "mirror-status clean (every mirror on $host)", by => 'mirror-status clean' } unless @mirrors;
    }
    my @r = map { $self->_mirror($mac, $host, $_, $f->{leg}) } @mirrors;
    my %o = map { $_->{outcome} => 1 } @r;
    my $outcome = $o{human} ? 'human' : $o{failed} ? 'failed' : $o{healing} ? 'healing' : $o{idle} ? 'idle' : 'clean';
    my @act = grep { defined } map { $_->{action} } @r;
    return { outcome => $outcome, detail => join(' | ', map { $_->{detail} } @r),
        away => ($outcome eq 'human' && !grep({ $_->{outcome} eq 'human' && !$_->{away} } @r)) ? 1 : 0,
        attempted => (grep { $_->{attempted} } @r) ? 1 : 0, by => 'mirror-status clean',
        (@act ? (action => join('; ', @act)) : ()) };
}

# heal($rec): one attempt or check, its result in the trail.
sub heal ($self, $rec) {
    my $res = $self->attempt($rec);
    my $issues = $self->{issues};
    my ($resolved, $healed_before);
    $issues->update($rec->{id}, sub ($r) {
        return unless $r->{state} eq 'open' || $r->{state} eq 'healing';    # changed meanwhile
        my $h = $r->{heal} //= { attempts => 0 };
        my $now = $self->_now;
        $h->{last_at} = HPS::Issues::iso($now);
        $h->{last_result} = HPS::Issues::clean_text("$res->{outcome}: $res->{detail}");
        my $o = $res->{outcome};
        # the last action that worked, named by the resolution even when the
        # resolve comes later (a mirror-status check, a marker, the monitor)
        $h->{last_action} = HPS::Issues::clean_text($res->{action})
            if defined $res->{action} && ($o eq 'healing' || $o eq 'clean');
        # guest-paused: what the attempt learned (the workload, the reason) and
        # what it wants remembered (resumed: vm-resume ran, so a pause now is a failure)
        if (ref $res->{set_fields} eq 'HASH') {
            my $f = $r->{fields} //= {};
            for my $k (sort keys %{ $res->{set_fields} }) {
                my $v = $res->{set_fields}{$k};
                $f->{$k} = HPS::Issues::clean_text($v) if defined $v && length $v;
            }
        }
        if (ref $res->{mark} eq 'HASH') {
            for my $k (sort keys %{ $res->{mark} }) {
                if (defined $res->{mark}{$k}) { $h->{$k} = $res->{mark}{$k} } else { delete $h->{$k} }
            }
        }
        $healed_before = 1 if $r->{state} eq 'healing';
        if ($res->{attempted} || $o eq 'failed') {
            $h->{attempts}++;
            $issues->trail($r, 'heal', "attempt $h->{attempts}: $res->{detail}");
        } else {
            $issues->trail($r, 'check', $res->{detail});
        }
        if ($o eq 'clean') {
            $resolved = 1;
            delete $h->{next_at};
        } elsif ($o eq 'healing') {
            $issues->set_state($r, 'healing', $r->{kind} eq 'guest-paused' ? 'resumed; checking that it stays up' : 'resync running');
            $h->{next_at} = $now + CHECK_DELAY;
        } elsif ($o eq 'idle') {
            # nothing to heal while the guest is not started: no try spent, a slow look, a start makes it due
            $h->{next_at} = $now + $DELAYS[-1];
        } elsif ($o eq 'wait' || $o eq 'unreadable') {
            # nothing was tried and no try is spent: looked at again later (the issue stays as it is)
            $h->{next_at} = $now + HPS::GuestHeal::WAIT_DELAY;
        } elsif ($o eq 'human') {
            $issues->set_state($r, 'needs-human', $res->{detail});
            $self->_cause($r, $h, $res->{away} ? 'away' : 'refusal');
            if ($r->{severity} ne 'urgent') {
                $r->{severity} = 'urgent';
                $issues->trail($r, 'escalated', 'needs a human');
            }
            delete $h->{next_at};
        } else {
            $issues->set_state($r, 'open', 'back to open: not healed');
            $h->{refused}++ unless $res->{away};    # a failed try that was not the node being away
            my $wait = backoff($h->{attempts});
            $h->{next_at} = $now + $wait;
            if ($r->{kind} eq 'guest-paused' && $h->{attempts} >= HPS::GuestHeal::MAX_TRIES) {
                # bounded: the guest stays paused, so a person has to decide (the trail holds every refusal)
                $issues->set_state($r, 'needs-human', "gave up after $h->{attempts} attempts; the last: $res->{detail}");
                $r->{severity} = 'urgent';
                $self->_cause($r, $h, $h->{refused} ? 'refusal' : 'away');
                $issues->trail($r, 'escalated', "$h->{attempts} attempts to resume did not work");
                delete $h->{next_at};
            }
            elsif ($wait == $DELAYS[-1] && $r->{severity} ne 'urgent') {
                $r->{severity} = 'urgent';
                $issues->trail($r, 'escalated', "still not healed after $h->{attempts} attempts; retrying every ${wait}s");
            }
        }
    });
    if ($resolved) {
        my $result = $res->{result} // $res->{by} // 'healed';
        $result = "$rec->{fields}{vdev} ONLINE, resilver finished" if $rec->{kind} eq 'zfs-vdev' && $healed_before;
        $issues->resolve($rec->{id}, $res->{by} // 'heal',
            resolution => { by => 'healer', action => $res->{action}, result => $result });
        $self->_pool_resolved($rec, $res) if $rec->{kind} eq 'zfs-vdev';
    }
    my $after = $issues->get($rec->{id});
    HPS::GuestHeal::unreadable_event($self, $after, $res->{detail}) if $rec->{kind} eq 'guest-paused' && $res->{outcome} eq 'unreadable';
    unless ($res->{outcome} eq 'healing' && !$res->{attempted}) {
        my $text = "hps-issue: heal $rec->{id} $res->{outcome}: " . HPS::Issues::clean_text($res->{detail});
        if ($after->{state} eq 'needs-human') { $issues->event(pri => 'urgent', subject => $rec->{key}, state => 'needs-human', text => $text) }
        else                                  { $issues->_log('info', $text) }
    }
    return $res;
}

# _cause($rec, $heal, $cause): what the escalation to needs-human was for (away or
# refusal), and the host's pairing time to compare a return with.
sub _cause ($self, $r, $h, $cause) {
    $h->{cause} = $cause;
    $h->{away_pair} = $self->paired_at(($r->{fields} // {})->{host} // '') if $cause eq 'away';
    delete $h->{away_pair} if $cause ne 'away';
    return;
}

# _pool_resolved($rec, $res): after a zfs-vdev issue resolved, the zfs-pool issue
# of its host and pool resolves too when the pool is ONLINE and no other zfs-vdev
# issue of that host and pool is unresolved.
sub _pool_resolved ($self, $rec, $res) {
    my $f = $rec->{fields};
    return unless ($res->{pool_health} // '') eq 'ONLINE';
    my $issues = $self->{issues};
    my $pool = $issues->find_open(join ':', 'zfs-pool', $f->{host}, $f->{pool}) or return;
    return if grep { $_->{kind} eq 'zfs-vdev' && ($_->{fields}{host} // '') eq $f->{host}
        && ($_->{fields}{pool} // '') eq $f->{pool} } $issues->list;
    my $vr = $issues->get($rec->{id})->{resolution} // {};
    $issues->resolve($pool->{id}, "zpool status: pool $f->{pool} ONLINE (issue $rec->{id} healed)",
        resolution => { by => 'healer', action => (($vr->{action} // '-') eq '-' ? undef : $vr->{action}),
            result => "pool $f->{pool} ONLINE (zfs-vdev $rec->{id} healed)" });
    return;
}

1;
