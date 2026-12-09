package HPS::Workload::Autostart;
# hps-workload autostart <host>: start the guests the workload records say are
# running on a compute host that has just returned after a restart (owner
# ruling 2026-11-27; docs/WORKLOADS.md "Guests after a host restart").
#
# A node runs from RAM: after its reboot every guest is shut off (or, for a
# nested guest, no longer defined), while the workload record still says
# `running`. This verb walks the guests recorded `running` on the host and
# starts each one whose node state is not running, through the very code path
# of `hps-workload start` (HPS::Workload run 'start': mirror assembly, the
# re-define of a guest the host no longer has, vm-start, the record). The IPS
# runs it from the job `workload-autostart <mac> --after-job <id>`, queued by the
# pairing hook behind the host's storage-up; --after-job makes it refuse unless
# that storage-up job finished with exit 0. The hook also names the host's net-up job
# (--after-net-job <id>) when it queued one: the same check, outcome net-not-up.
#
# It never starts: a guest recorded stopped, suspended or in any other state
# than running; anything on a host that carries the host key `drain` (undrain
# owns those guests; start would refuse them too); a guest the node says is
# running, or paused (the healer's resume owns that). Cluster key
# workload_autostart=off starts nothing. Order: guests that are cluster nodes or
# provide storage first, then network providers (routers), then class 1 to 4 (as undrain), inside a class by
# workload name, inside a workload in its start order; a guest whose VM names a boot_server
# (a nested cluster's node: its inner IPS is another guest) is started after every guest with no
# boot_server (grouped by boot server, a chain in dependency order, a cycle never) and only once that boot server is READY (HPS::Workload::BootServer; waited for once
# per boot server, up to cluster key boot_server_wait_seconds): when it is not, the guest is not started
# (it would only fall into the firmware shell), the event is logged and the same issue opened with the
# boot server named; the rest go on and the exit status is that of a failed guest. One guest failing does
# not stop the rest; it opens an issue (kind guest-not-running, key workload and
# VM) that resolves when the guest is started or is seen running.
#
# A base host (TYPE BASE, docs/WORKLOADS.md "The base") runs the machines of the cluster itself. Its order is the definition's order key: the
# VM's priority (a storage host, a network-boot machine with a disk, is 1 by default and a compute host 3), storage before compute at one
# priority, then workload name and start order. It has no storage role, so the pairing hook queues no storage-up for it and nothing here waits for
# a storage host: the disks of its machines are host disks or none. Each next machine is tried after the previous start returned (libvirt
# says it runs), not after its guest has booted; one that fails opens its issue and the next is tried.
#
# Nothing here calls a node itself but vm-status (read-only): the actions are
# HPS::Workload's own start. Every function takes an HPS::Workload object.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::Workload ();
use HPS::Workload::List ();
use HPS::Workload::Drain ();
use HPS::Keysafe ();
use HPS::Event ();
use HPS::Freeze ();
use HPS::Issues ();
use HPS::GuestHeal ();
use HPS::Workload::BootServer ();
use HPS::Workload::HostVm ();
use HPS::Registry ();
use HPS::Placement ();

use constant KIND => 'guest-not-running';

# Outcome => exit status of the verb: 0 nothing wrong (also: off, draining,
# nothing to do), 1 some guest could not be started or the storage is not up.
our %EXIT = (started => 0, 'nothing-to-do' => 0, off => 0, draining => 0, plan => 0,
    failed => 1, 'storage-not-up' => 1, 'net-not-up' => 1, 'not-answering' => 0, frozen => 1);

# frozen_line($wl): the freeze line when the state is frozen (docs/STATE.md, "The freeze"), else undef. A guest is
# started and then its record is written, so a frozen state starts none.
sub frozen_line ($wl) {
    my $base = eval { $wl->{registry}->config_base } // return;
    return HPS::Freeze::refusal($base);
}

sub _msg ($e) {
    my $m = ref $e && $e->can('message') ? $e->message : "$e";
    $m =~ s/\s+\z//;
    return $m;
}

# mode($raw): (on|off, warning). Unset is on; a value that is neither is on and says so.
sub mode ($raw) {
    return ('on', undef) unless defined $raw && length $raw;
    my $v = lc $raw;
    $v =~ s/\A\s+|\s+\z//g;
    return ($v, undef) if $v eq 'on' || $v eq 'off';
    return ('on', "workload_autostart='$raw' is not on or off; using on");
}

sub _setting ($wl) {
    my $reg = $wl->{registry};
    my $c = eval { $wl->_cluster };
    return defined $c ? eval { $reg->cluster_get($c, 'workload_autostart') } : undef;
}

# _ev($wl, $pri, $subject, $state, $text): one event line (kind workload).
sub _ev ($wl, $pri, $subject, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $wl->_log($l, $m) }, pri => $pri, kind => 'workload', subject => $subject, state => $state, text => $text);
    return;
}

sub _label ($wl, $mac, $host) {
    my $reg = $wl->{registry};
    return $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $host;
}

#--- the issue -----------------------------------------------------------------------

sub issues ($wl, %a) { return $a{issues} // ($wl->{issues} //= HPS::Issues->new(registry => $wl->{registry}, logger => $wl->{logger})) }

sub issue_key ($workload, $vm) {
    return HPS::Issues::make_key(KIND, { workload => $workload, vm => $vm }, qw(workload vm));
}

# open_issue($is, $workload, $vm, $host, $summary, $detail, $by): a warning, one per
# workload and VM (a second report adds to it).
sub open_issue ($is, $workload, $vm, $host, $summary, $detail, $by) {
    my ($rec) = $is->open_issue(kind => KIND, key_fields => [qw(workload vm)], severity => 'warning',
        fields => { workload => $workload, vm => $vm, host => $host }, summary => $summary, detail => $detail, by => $by);
    return $rec;
}

# close_issue($is, $workload, $vm, $by, $action, $result): resolves the guest's open
# issue, when there is one. Returns true when it did.
sub close_issue ($is, $workload, $vm, $by, $action, $result) {
    my $key = issue_key($workload, $vm);
    return 0 unless $is->find_open($key);
    $is->resolve_key($key, $result, resolution => { by => $by, action => $action, result => $result });
    return 1;
}

#--- what runs where -----------------------------------------------------------------

# survey($wl, $mac): the guests the workload records say are on the host:
#   running  recorded running: [{workload, vm, class, node (why it is a node, or
#            undef), provides_storage, order, def_error}]
#   idle     the others, left as they are: [{workload, vm, state}]
#   problems a record that cannot be read (what runs there is not known for it)
sub survey ($wl, $mac) {
    my $reg = $wl->{registry};
    my $idx = $reg->mac_index;
    my (@running, @idle, @problems, %host_mac);
    for my $name (sort { $a cmp $b } HPS::Workload::List::names($wl)) {
        my $rec = eval { $wl->record($name) };
        my $err = $@;
        unless (ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH') {
            push @problems, "workload $name: its record (cluster key workload_$name) "
                . ($err ? 'cannot be read: ' . _msg($err) : !defined $rec ? 'is missing' : 'has no vms object');
            next;
        }
        my $class = HPS::Workload::class_of($rec);
        my ($def, %order, %dvm, $def_error);
        my $loaded = 0;
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $rv = $rec->{vms}{$vm};
            next unless ref $rv eq 'HASH' && defined $rv->{host} && !ref $rv->{host} && length $rv->{host};
            my $h = $rv->{host};
            $host_mac{$h} = eval { $wl->_mac($h) } unless exists $host_mac{$h};
            next unless defined $host_mac{$h} && $host_mac{$h} eq $mac;
            my $state = defined $rv->{state} && !ref $rv->{state} ? $rv->{state} : '(none)';
            if ($rec->{destroy_pending}) {
                push @idle, { workload => $name, vm => $vm, state => 'partly destroyed' };
                next;
            }
            if ($state ne 'running') {
                push @idle, { workload => $name, vm => $vm, state => $state };
                next;
            }
            unless ($loaded++) {
                # The definition gives the start order inside the workload and which VM
                # provides storage. Without it the guest stays in the plan; its start
                # then fails and says why.
                $def = eval { $wl->load($name) };
                $def_error = _msg($@) unless $def;
                if ($def) {
                    my $i = 0;
                    $order{ $_->{name} } = $i++ for $wl->_ordered($def);
                    $dvm{ $_->{name} } = $_ for @{ $def->{vms} };
                }
            }
            push @running, { workload => $name, vm => $vm, class => $class // 3, class_unreadable => (defined $class ? 0 : 1),
                node => scalar HPS::Workload::Drain::_node_reason($reg, $idx, $rv),
                provides_storage => ($dvm{$vm} && $dvm{$vm}{provides_storage} ? 1 : 0),
                priority => ($dvm{$vm} && defined $dvm{$vm}{priority} ? $dvm{$vm}{priority} : 3),
                provides_network => (($dvm{$vm} && $dvm{$vm}{provides_network}) || $rv->{provides_network} ? 1 : 0),
                ($dvm{$vm} && defined $dvm{$vm}{boot_server} ? (boot_server => $dvm{$vm}{boot_server}) : ()),
                order => $order{$vm} // 0, (defined $def_error ? (def_error => $def_error) : ()) };
        }
    }
    return { running => \@running, idle => \@idle, problems => \@problems };
}

# plan(\@running): the order guests are started in: cluster nodes and storage
# providers first, then network providers (routers: other guests' traffic passes through them),
# then class 1 to 4; inside a class by workload name, inside a
# workload in its start order.
sub plan ($running, %o) {
    my $tier = sub ($g) { return ($g->{node} || $g->{provides_storage}) ? 0 : $g->{provides_network} ? 1 : 2 };
    # base => 1 (the host is a base): the definition's order key first, storage before compute at one priority
    my $key = $o{base} ? sub ($x, $y) { $x->{priority} <=> $y->{priority} || $y->{provides_storage} <=> $x->{provides_storage} } : sub { 0 };
    my @sorted = sort {
        $key->($a, $b) || $tier->($a) <=> $tier->($b)
            || $a->{class} <=> $b->{class} || $a->{workload} cmp $b->{workload} || $a->{order} <=> $b->{order} || $a->{vm} cmp $b->{vm}
    } @$running;
    # Guests with no boot_server first, in the tiers above (the boot servers are among them); then the guests
    # that boot from another guest, grouped by boot server, each group after the group that holds ITS boot
    # server (a chain), the members of a group in the order above. A chain that loops back is a cycle: those
    # guests come last and are not started (_guest says why).
    my %by = map { ("$_->{workload}/$_->{vm}" => $_) } @sorted;
    my %per_wl;
    $per_wl{ $_->{workload} }++ for @sorted;
    my $key_of = sub ($g) {    # the boot server's key as the plan can tell it
        my ($w, $v) = HPS::Workload::BootServer::parse($g->{boot_server});
        return $g->{boot_server} unless defined $w;
        $v //= (grep { $_->{workload} eq $w } @sorted)[0]{vm} if ($per_wl{$w} // 0) == 1;
        return defined $v ? "$w/$v" : $g->{boot_server};
    };
    my @plain = grep { !defined $_->{boot_server} } @sorted;
    my @dep = grep { defined $_->{boot_server} } @sorted;
    my (%group, @gorder, %idx);
    my $i = 0;
    for my $g (@dep) {
        $idx{"$g->{workload}/$g->{vm}"} = $i++;
        my $k = $key_of->($g);
        $g->{boot_server_key} = $k;
        push @gorder, $k unless $group{$k}++;
    }
    my %gidx = map { $gorder[$_] => $_ } 0 .. $#gorder;
    my %depth;
    for my $g (@dep) {
        my $d = 0;
        my %seen;
        my $cur = $g;
        $seen{"$g->{workload}/$g->{vm}"} = 1;
        while (my $b = $by{ $key_of->($cur) }) {
            last unless defined $b->{boot_server};    # a plain guest ends the chain
            my $bk = "$b->{workload}/$b->{vm}";
            if ($seen{$bk}) { $d = -1; last }
            $seen{$bk} = 1;
            $d++;
            $cur = $b;
        }
        $depth{"$g->{workload}/$g->{vm}"} = $d;
    }
    my @ordered_dep = sort {
        my ($ka, $kb) = ("$a->{workload}/$a->{vm}", "$b->{workload}/$b->{vm}");
        (($depth{$ka} < 0) <=> ($depth{$kb} < 0)) || $depth{$ka} <=> $depth{$kb}
            || $gidx{ $a->{boot_server_key} } <=> $gidx{ $b->{boot_server_key} } || $idx{$ka} <=> $idx{$kb}
    } @dep;
    for my $g (@ordered_dep) { $g->{boot_cycle} = 1 if $depth{"$g->{workload}/$g->{vm}"} < 0 }
    my @ordered = (@plain, @ordered_dep);
    return [ map { +{ %$_, first => (($_->{node} || $_->{provides_storage}) ? 1 : 0), network => (!($_->{node} || $_->{provides_storage}) && $_->{provides_network} ? 1 : 0) } } @ordered ];
}

#--- one guest -----------------------------------------------------------------------

# _node_state($wl, $mac, $vm): (state, detail): the vm-status of the guest on its host.
# state is the word vm-status prints (running, shut off, paused, ...), 'not defined'
# for its exit 4, 'unknown' when the node did not answer or printed no VM line.
sub _node_state ($wl, $mac, $vm) { return HPS::Workload::BootServer::node_state($wl, $mac, $vm) }

# _guest($wl, $g, $mac, $label, %a): decide and act on one guest of the plan.
# Returns the guest's result: {result => started|skipped|failed, reason|error, node_state}.
sub _guest ($wl, $g, $mac, $label, %a) {
    my ($w, $vm) = @$g{qw(workload vm)};
    my $reg = $wl->{registry};
    my $subject = "$w/$vm";
    my $skip = sub ($why, %x) {
        _ev($wl, 'info', $subject, 'done', "autostart $label: $subject skipped: $why");
        return { result => 'skipped', reason => $why, %x };
    };
    # Re-read at the moment of the action: a drain, a stop or a start by someone else
    # since the survey is not overridden.
    return $skip->('the host carries the host key drain; undrain owns its guests') if $reg->host_exists($mac, 'drain');
    my $rec = eval { $wl->record($w) };
    my $rv = ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH' ? $rec->{vms}{$vm} : undef;
    my $now = ref $rv eq 'HASH' && defined $rv->{state} && !ref $rv->{state} ? $rv->{state} : undef;
    return $skip->('the record is gone or unreadable now') unless defined $now || ref $rv eq 'HASH';
    # A machine that has become a host VM of a bootstrap host (hps-bootstrap host-vm-add) is started by that host, whatever a workload record left behind.
    if (ref $rv eq 'HASH' && ref $rv->{macs} eq 'ARRAY') {
        my $layer = HPS::Workload::HostVm::layer_macs($reg);
        for my $raw (grep { defined && !ref } @{ $rv->{macs} }) {
            my $n = eval { HPS::Registry::normalise_mac($raw) } // next;
            my $h = $layer->{$n};
            return $skip->("its MAC $raw is the host VM $h->{name} of the bootstrap host " . ($h->{hostname} // $h->{host}) . "; that host starts it (hps-workload release $w ends the stale workload record)")
                if $h && $h->{kind} eq 'host VM';
        }
    }
    return $skip->('recorded ' . ($now // 'with no state') . ' now, not running') unless ($now // '') eq 'running';
    my ($state, $detail) = _node_state($wl, $mac, $vm);
    if ($state eq 'running') {
        eval { close_issue(issues($wl, %a), $w, $vm, 'healer', "hps-workload autostart $label", "vm-status: $vm running"); 1 }
            or $wl->_log('err', "autostart $label: cannot resolve the issue for $subject: " . _msg($@));
        return $skip->('the node says it is running', node_state => $state);
    }
    return $skip->('the node says it is paused; the healer resumes a guest paused by an I/O error (hps-workload resume-paused by hand)', node_state => $state)
        if $state eq 'paused';
    if (defined $g->{boot_server}) {
        my $b = $g->{boot_cycle}
            ? { ready => 0, hard => 1, key => $g->{boot_server_key} // $g->{boot_server}, signal => 'none', wait => 0, detail => 'the boot_server chain loops back to this guest' }
            : $a{boot_wait}->($g);
        unless ($b->{ready}) {
            my $err = "its boot server $b->{key} did not become ready within $b->{wait} s ($b->{detail}); not started: a network-boot node started now would miss its one PXE pass and stay in the firmware shell";
            $err = "its boot server $b->{key} is not ready ($b->{detail}); not started (the one wait of this run was spent on an earlier guest, it could not be started, or it cannot be found)" if $b->{again} || $b->{hard};
            _ev($wl, 'warning', $subject, 'failed', "autostart $label: $subject not started: $err");
            my $is = issues($wl, %a);
            eval {
                open_issue($is, $w, $vm, $label, "workload $w VM $vm on $label was not started after the host restart: its boot server $b->{key} did not become ready",
                    "hps-workload autostart $label: start $w --vm $vm not attempted (node state '$state'): boot server $b->{key} did not become ready"
                    . " within $b->{wait} s; last look ($b->{signal}): $b->{detail}. Start the boot server, then hps-workload start $w --vm $vm", 'hps-workload autostart');
                1;
            } or $wl->_log('err', "autostart $label: cannot open the issue for $subject: " . _msg($@));
            return { result => 'failed', error => $err, node_state => $state, boot_server => $b->{key} };
        }
    }
    _ev($wl, 'notice', $subject, 'requested', "autostart $label: $subject is recorded running but the node says '$state'"
        . (length $detail ? " ($detail)" : '') . '; starting it');
    my $ok = eval { $a{start}->($w, $vm); 1 };
    unless ($ok) {
        my $err = _msg($@);
        _ev($wl, 'warning', $subject, 'failed', "autostart $label: start of $subject failed: $err");
        my $is = issues($wl, %a);
        eval {
            open_issue($is, $w, $vm, $label, "workload $w VM $vm on $label is recorded running but could not be started after the host restart: $err",
                "hps-workload autostart $label: start $w --vm $vm failed (node state '$state'): $err", 'hps-workload autostart');
            1;
        } or $wl->_log('err', "autostart $label: cannot open the issue for $subject: " . _msg($@));
        return { result => 'failed', error => $err, node_state => $state };
    }
    _ev($wl, 'notice', $subject, 'started', "autostart $label: $subject started");
    eval {
        close_issue(issues($wl, %a), $w, $vm, 'healer', "hps-workload autostart $label: start $w --vm $vm", "started by autostart after the host restart (node said '$state')");
        1;
    } or $wl->_log('err', "autostart $label: cannot resolve the issue for $subject: " . _msg($@));
    return { result => 'started', node_state => $state };
}

# _boot_wait($wl, $g, $label, \%memo, \%results_so_far, %a): the boot server of a guest is ready, or
# not: one wait per boot server per run (the answer is kept; later dependents get it at once). A boot
# server this run already failed to start is not waited for.
sub _boot_wait ($wl, $g, $label, $memo, $by_key, %a) {
    my $spec = $g->{boot_server};
    my $info = HPS::Workload::BootServer::resolve($wl, $spec);
    my $key = $info->{key} // $spec;
    if (my $m = $memo->{$key}) { return { %$m, again => 1 } }
    my $subject = "$g->{workload}/$g->{vm}";
    if (my $r = $by_key->{$key}) {
        if ($r->{result} eq 'failed') {
            return $memo->{$key} = { ready => 0, key => $key, signal => 'none', wait => 0, waited => 0, again => 1, detail => "it could not be started in this run: $r->{error}" };
        }
    }
    my %o = (now => $a{bs_now}, sleep => $a{bs_sleep}, probe => $a{bs_probe}, wait => $a{bs_wait}, settle => $a{bs_settle}, interval => $a{bs_interval});
    delete $o{$_} for grep { !defined $o{$_} } keys %o;
    my ($wait) = HPS::Workload::BootServer::settings($wl);
    $wait = $a{bs_wait} if defined $a{bs_wait};
    _ev($wl, 'notice', $subject, 'requested', "autostart $label: waiting for the boot server $key (up to $wait s) before starting $subject and the guests that boot from it");
    my $r = HPS::Workload::BootServer::wait_ready($wl, $spec, %o);
    $wl->_log('warning', "autostart $label: $_") for @{ $r->{warnings} // [] };
    _ev($wl, ($r->{ready} ? 'notice' : 'warning'), $subject, ($r->{ready} ? 'done' : 'failed'),
        "autostart $label: boot server $key " . ($r->{ready} ? 'ready' : 'NOT ready') . " after waiting $r->{waited} s ($r->{signal} signal: $r->{detail})");
    return $memo->{$key} = { %$r, key => $key };
}

#--- the verb ------------------------------------------------------------------------

# Each named job (after_net_job: the host's net-up, after_job: its storage-up) must have finished
# with exit 0. Returns (ok, why, outcome); the net-up is checked first, as it runs first.
sub _gate ($wl, %a) {
    my $jobs;
    for my $g ([ after_net_job => 'net-up', 'net-not-up' ], [ after_job => 'storage-up', 'storage-not-up' ]) {
        my ($key, $what, $outcome) = @$g;
        next unless defined $a{$key};
        $jobs //= $a{jobs} // do { require HPS::Jobs; HPS::Jobs->new(registry => $wl->{registry}) };
        my $r = eval { $jobs->result($a{$key}) };
        return (0, "the $what job $a{$key} cannot be read: " . _msg($@), $outcome) if $@;
        return (0, "the $what job $a{$key} has no result yet", $outcome) unless $r;
        return (0, "the $what job $a{$key} failed (exit $r->{exit})", $outcome) unless ($r->{exit} // 1) == 0;
    }
    return (1, undef, undef);
}

# on_storage_arrival => 1 marks a run queued by retry(): the host is pinged once before the guests, and one
# that does not answer is skipped as a whole (outcome not-answering, exit 0, one info event, no start,
# no alert, no issue). The ordinary run has no such check.
# autostart($wl, $host, dry_run => 0|1, after_job => ID, start => sub ($workload, $vm),
#           jobs => obj with result($id), issues => HPS::Issues): returns {op, host, mac,
# dry_run, mode, outcome, exit, guests, idle, problems, warnings, reason}. outcome: started
# (every guest handled; some may have been skipped), nothing-to-do, failed (a guest could not
# be started), off, draining, storage-not-up, net-not-up (after_net_job: the host's net-up job did not
# exit 0; checked like after_job); with dry_run: plan, nothing-to-do, off, draining.
# Dies (not found) only for a host the registry does not know.
sub autostart ($wl, $host, %a) {
    my $mac = $wl->_mac($host);
    my $reg = $wl->{registry};
    my $label = _label($wl, $mac, $host);
    $a{start} //= sub ($w, $vm) { $wl->run('start', $w, vm => $vm) };
    my (%bs_memo, %by_key);
    $a{boot_wait} //= sub ($g) { return _boot_wait($wl, $g, $label, \%bs_memo, \%by_key, %a) };
    my $out = { op => 'autostart', host => $label, mac => $mac, dry_run => ($a{dry_run} ? 1 : 0), guests => [], idle => [], problems => [], warnings => [] };
    my ($mode, $warn) = mode(_setting($wl));
    $out->{mode} = $mode;
    if (defined $warn) {
        push @{ $out->{warnings} }, $warn;
        _ev($wl, 'warning', 'autostart', 'bad-setting', $warn);
    }
    my $done = sub ($outcome, $pri, $state, $text, %more) {
        _ev($wl, $pri, $label, $state, "autostart $label: $text") unless $a{dry_run};
        return { %$out, %more, outcome => $outcome, exit => $EXIT{$outcome} };
    };
    if (!$a{dry_run} && defined(my $fz = frozen_line($wl))) {
        return $done->('frozen', 'warning', 'failed', "nothing started: $fz", reason => $fz);
    }
    if ($mode eq 'off' && !$a{dry_run}) {
        return $done->('off', 'info', 'done', 'workload_autostart is off; no guest is started (a guest recorded running but found shut off is still reported as an issue)', reason => 'workload_autostart is off; no guest is started (a guest recorded running but found shut off is still reported as an issue)');
    }
    my ($gate_ok, $gate_why, $gate_outcome) = _gate($wl, %a);
    if (!$gate_ok) {
        return $done->($gate_outcome, 'warning', 'failed', "nothing started: $gate_why", reason => $gate_why) unless $a{dry_run};
        $out->{notes} = ["a real run would start nothing: $gate_why"];
    }
    if ($reg->host_exists($mac, 'drain')) {
        return $done->('draining', 'notice', 'done', 'the host carries the host key drain; nothing started (hps-workload undrain brings its guests back)',
            reason => 'the host carries the host key drain');
    }
    my $s = survey($wl, $mac);
    $out->{idle} = $s->{idle};
    $out->{problems} = $s->{problems};
    my $base = HPS::Placement::is_base_host($reg, $mac) ? 1 : 0;
    $out->{base} = 1 if $base;
    my $plan = plan($s->{running}, base => $base);
    if ($a{dry_run}) {
        push @{ $out->{notes} }, 'a base host: the machines start by priority, storage before compute, and no storage host is waited for' if $base;
        push @{ $out->{notes} }, 'workload_autostart is off: a real run starts nothing' if $mode eq 'off';
        push @{ $out->{notes} }, 'guests that boot from another guest (boot_server) come last, grouped by boot server, each group after one wait for it'
            if grep { defined $_->{boot_server} } @$plan;
        $out->{guests} = $plan;
        my $outcome = @$plan ? 'plan' : 'nothing-to-do';
        return { %$out, outcome => $outcome, exit => $EXIT{$outcome} };
    }
    if ($a{on_storage_arrival} && @$plan) {
        # Started by the retry on storage arrival: the host may still be booting or powered off. The
        # runner's own ping (the dispatcher's ping of the agent, exit 0 only when it answers; no
        # message is read) is the one check, made once; a host that does not answer is left to its
        # own pairing, which runs its autostart. A runner without ping is taken as answering.
        my $up = $wl->{runner}->can('ping') ? eval { $wl->{runner}->ping($mac) } : 1;
        return $done->('not-answering', 'info', 'done', 'not answering; not retried on storage arrival: its own pairing runs autostart',
            reason => 'the host does not answer; not retried on storage arrival: its own pairing runs autostart') unless $up;
    }
    _ev($wl, 'warning', $label, 'unreadable', "autostart $label: $_; its guests on this host are not started") for @{ $s->{problems} };
    _ev($wl, 'info', $_->{workload} . '/' . $_->{vm}, 'done', "autostart $label: $_->{workload}/$_->{vm} left as it is: recorded $_->{state}") for @{ $s->{idle} };
    _ev($wl, 'notice', $label, 'started', "autostart $label: " . scalar(@$plan) . ' guest(s) recorded running to check') if @$plan;
    my @results;
    for my $g (@$plan) {
        my $r = eval { _guest($wl, $g, $mac, $label, %a) } // do {
            my $err = _msg($@);
            _ev($wl, 'warning', "$g->{workload}/$g->{vm}", 'failed', "autostart $label: $g->{workload}/$g->{vm}: $err");
            +{ result => 'failed', error => $err };
        };
        push @results, { %$g, %$r };
        $by_key{"$g->{workload}/$g->{vm}"} = $r;
    }
    $out->{guests} = \@results;
    my @failed = grep { $_->{result} eq 'failed' } @results;
    my $outcome = @failed ? 'failed' : @results ? 'started' : 'nothing-to-do';
    my $n = grep { $_->{result} eq 'started' } @results;
    return $done->($outcome, (@failed ? 'warning' : 'notice'), (@failed ? 'failed' : 'done'),
        !@results ? 'no guest is recorded running on it; nothing to do'
        : @failed ? scalar(@failed) . ' guest(s) could not be started: ' . join(', ', map {"$_->{workload}/$_->{vm}"} @failed) . "; $n started"
        : "$n of " . scalar(@results) . ' guest(s) started, the rest were running or left as they are',
        guests => \@results);
}

#--- retry on storage arrival --------------------------------------------------------

# waiting($wl, $storage_mac): the guests recorded running on OTHER hosts whose definition has an
# iSCSI leg (an iqn leg, not a local pool leg) on the storage host $storage_mac: they were refused
# by mirror-assemble while that leg was missing. Returns {hosts => {mac => {host (label), guests
# => ['workload/vm', ...]}}, problems => [text]}. A guest recorded in any state but running, a
# workload partly destroyed, and the storage host's own guests are not in it.
sub waiting ($wl, $storage_mac) {
    my $reg = $wl->{registry};
    my (%hosts, @problems, %mac_of);
    my $mac_of = sub ($h) { return exists $mac_of{$h} ? $mac_of{$h} : ($mac_of{$h} = eval { $wl->_mac($h) }) };
    for my $name (sort { $a cmp $b } HPS::Workload::List::names($wl)) {
        my $rec = eval { $wl->record($name) };
        next unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH' && !$rec->{destroy_pending};
        my @run = grep {
            my $rv = $rec->{vms}{$_};
            ref $rv eq 'HASH' && defined $rv->{host} && !ref $rv->{host} && length $rv->{host}
                && defined $rv->{state} && !ref $rv->{state} && $rv->{state} eq 'running'
        } sort keys %{ $rec->{vms} };
        next unless @run;
        my $def = eval { $wl->load($name) };
        unless ($def) {
            push @problems, "workload $name: its definition cannot be read (" . _msg($@) . "); its guests cannot be matched to a storage host";
            next;
        }
        my %dvm = map { ($_->{name} => $_) } @{ $def->{vms} };
        for my $vm (@run) {
            my $d = $dvm{$vm} or next;
            my $on_storage = 0;
            for my $disk (@{ $d->{disks} // [] }) {
                for my $leg (@{ $disk->{legs} // [] }) {
                    next unless defined $leg->{iqn};
                    my $lm = $mac_of->($leg->{host});
                    $on_storage = 1 if defined $lm && $lm eq $storage_mac;
                }
            }
            next unless $on_storage;
            my $hm = $mac_of->($rec->{vms}{$vm}{host});
            next unless defined $hm;
            next if $hm eq $storage_mac;
            my $e = $hosts{$hm} //= { host => _label($wl, $hm, $rec->{vms}{$vm}{host}), guests => [] };
            push @{ $e->{guests} }, "$name/$vm";
        }
    }
    return { hosts => \%hosts, problems => \@problems };
}

# _booted_since_pairing($reg, $mac): true when the host's latest network boot (host key last_boot_at,
# epoch, written when it fetches its boot script) is newer than its pairing (ctrl_exec_paired_at,
# epoch): the pairing recorded is from an earlier boot, so the host is still booting and its own
# pairing runs its autostart. A host with no last_boot_at, or one that is not an epoch, keeps the
# plain rule (eligible when paired). Both keys are epochs, so the comparison is numeric.
sub _booted_since_pairing ($reg, $mac) {
    my $boot = eval { $reg->host_exists($mac, 'last_boot_at') ? $reg->host_get($mac, 'last_boot_at') : undef };
    my $pair = eval { $reg->host_get($mac, 'ctrl_exec_paired_at') };
    return 0 unless defined $boot && defined $pair && !ref $boot && !ref $pair;
    return 0 unless $boot =~ /\A[0-9]+\z/ && $pair =~ /\A[0-9]+\z/;
    return $boot > $pair ? 1 : 0;
}

# retry($wl, $storage_host, after_job => ID, jobs => obj with result($id) and submit(...), dry_run => 0|1):
# the storage host's storage-up (job ID) has finished; queue one `workload-autostart <mac> --after-job ID`
# for every other paired host that has a guest recorded running with a leg on it. Nothing is queued
# unless that storage-up exited 0. A host that is not paired, or whose latest boot is newer than its
# pairing (still booting), is skipped (its own pairing runs its autostart). Autostart itself starts only a guest recorded running that the node says is not running,
# and the mirror refusal stands: nothing here passes --peer-gone. Returns {op, host, mac, dry_run,
# outcome (queued|nothing-to-do|storage-not-up|plan), exit, queued => [{host, mac, job, guests}],
# skipped => [{host, reason}], problems, reason}.
sub retry ($wl, $storage_host, %a) {
    my $mac = $wl->_mac($storage_host);
    my $reg = $wl->{registry};
    my $label = _label($wl, $mac, $storage_host);
    my $out = { op => 'autostart-retry', host => $label, mac => $mac, dry_run => ($a{dry_run} ? 1 : 0), queued => [], skipped => [], problems => [] };
    if (!$a{dry_run} && defined(my $fz = frozen_line($wl))) {
        _ev($wl, 'warning', $label, 'failed', "autostart retry $label: nothing queued: $fz");
        return { %$out, outcome => 'frozen', exit => 1, reason => $fz };
    }
    my ($ok, $why) = _gate($wl, %a);
    unless ($ok) {
        return { %$out, outcome => 'storage-not-up', exit => 1, reason => $why } if $a{dry_run};
        _ev($wl, 'warning', $label, 'failed', "autostart retry $label: nothing queued: $why");
        return { %$out, outcome => 'storage-not-up', exit => 1, reason => $why };
    }
    my $w = waiting($wl, $mac);
    $out->{problems} = $w->{problems};
    unless ($a{dry_run}) {
        _ev($wl, 'warning', $label, 'unreadable', "autostart retry $label: $_") for @{ $w->{problems} };
    }
    my $jobs;
    for my $hm (sort keys %{ $w->{hosts} }) {
        my $e = $w->{hosts}{$hm};
        my $guests = join(', ', @{ $e->{guests} });
        unless ($reg->host_exists($hm, 'ctrl_exec_paired_at')) {
            push @{ $out->{skipped} }, { host => $e->{host}, mac => $hm, reason => 'not paired' };
            _ev($wl, 'info', $label, 'done', "autostart retry $label: $e->{host} not retried: it is not paired (its own pairing runs its autostart)") unless $a{dry_run};
            next;
        }
        if (_booted_since_pairing($reg, $hm)) {
            push @{ $out->{skipped} }, { host => $e->{host}, mac => $hm, reason => 'booting' };
            _ev($wl, 'info', $label, 'done', "autostart retry $label: $e->{host} not retried: booting: paired before its latest boot; its own pairing runs autostart") unless $a{dry_run};
            next;
        }
        if ($a{dry_run}) {
            push @{ $out->{queued} }, { host => $e->{host}, mac => $hm, guests => $e->{guests} };
            next;
        }
        $jobs //= $a{jobs} // do { require HPS::Jobs; HPS::Jobs->new(registry => $reg) };
        my $id = eval { $jobs->submit('workload-autostart', $hm, '--after-job', $a{after_job}, '--on-storage-arrival') };
        if (!defined $id) {
            my $err = _msg($@);
            push @{ $out->{skipped} }, { host => $e->{host}, mac => $hm, reason => "could not queue: $err" };
            _ev($wl, 'warning', $label, 'failed', "autostart retry $label: could not queue workload-autostart for $e->{host}: $err");
            $out->{failed} = 1;
            next;
        }
        push @{ $out->{queued} }, { host => $e->{host}, mac => $hm, job => $id, guests => $e->{guests} };
        _ev($wl, 'notice', $label, 'requested', "autostart retry $label: queued workload-autostart for $e->{host} as job $id (after storage-up job $a{after_job}): $guests recorded running with a disk leg on $label");
    }
    my $outcome = $a{dry_run} ? (@{ $out->{queued} } ? 'plan' : 'nothing-to-do') : @{ $out->{queued} } ? 'queued' : 'nothing-to-do';
    _ev($wl, 'info', $label, 'done', "autostart retry $label: no other host has a guest recorded running waiting for its legs") if $outcome eq 'nothing-to-do' && !@{ $out->{skipped} } && !$a{dry_run};
    return { %$out, outcome => $outcome, exit => ($out->{failed} ? 1 : 0) };
}

sub render_retry ($r) {
    my $out = "Autostart retry on storage arrival $r->{host}" . ($r->{dry_run} ? ' (dry run: nothing queued)' : '') . ":\n";
    return $out . "  $r->{reason}\n" if $r->{outcome} =~ /\A(?:storage-not-up|frozen)\z/;
    $out .= sprintf("  %s: %s %s\n", $_->{host}, ($r->{dry_run} ? 'would queue workload-autostart for' : "queued workload-autostart as job $_->{job} for"), join(', ', @{ $_->{guests} })) for @{ $r->{queued} };
    $out .= "  $_->{host}: not retried: $_->{reason}\n" for @{ $r->{skipped} };
    $out .= "  cannot tell: $_\n" for @{ $r->{problems} };
    $out .= "  no other host has a guest recorded running waiting for a leg on $r->{host}\n" unless @{ $r->{queued} } || @{ $r->{skipped} };
    return $out;
}

#--- text ----------------------------------------------------------------------------

sub render ($r) {
    my ($h, $o) = ($r->{host}, $r->{outcome});
    my $out = "Autostart $h" . ($r->{dry_run} ? ' (dry run: the order, nothing is sent or changed)' : '') . ":\n";
    $out .= "  note: $_\n" for @{ $r->{notes} // [] };
    $out .= "  warning: $_\n" for @{ $r->{warnings} // [] };
    return $out . "  $r->{reason}\n" if defined $r->{reason} && $o =~ /\A(?:off|draining|storage-not-up|net-not-up|not-answering|frozen)\z/;
    for my $g (@{ $r->{guests} }) {
        $out .= sprintf("  %-28s class %s  %s%s\n", "$g->{workload}/$g->{vm}", $g->{class} // '?',
            ($g->{first} ? 'node or storage provider, ' : $g->{network} ? 'network provider, ' : ''),
            (!defined $g->{result} ? 'would be checked and started if the node says it is not running'
                : $g->{result} eq 'started' ? "started (node said '$g->{node_state}')"
                : $g->{result} eq 'skipped' ? "skipped: $g->{reason}" : "FAILED: $g->{error}"));
        $out .= "    $g->{def_error}\n" if defined $g->{def_error} && !defined $g->{result};
        $out .= "    would wait for its boot server $g->{boot_server} (cluster key boot_server_wait_seconds) to be ready before starting it, if it is to be started\n"
            if defined $g->{boot_server} && !defined $g->{result};
    }
    $out .= "  (no guest is recorded running on $h)\n" unless @{ $r->{guests} };
    $out .= "  left as it is: $_->{workload}/$_->{vm} (recorded $_->{state})\n" for @{ $r->{idle} // [] };
    $out .= "  cannot tell: $_\n" for @{ $r->{problems} // [] };
    $out .= $o eq 'plan' ? "autostart would check these in this order and start those the node says are not running\n"
        : $o eq 'failed' ? "autostart INCOMPLETE: not started: " . join(', ', map {"$_->{workload}/$_->{vm}"} grep { $_->{result} eq 'failed' } @{ $r->{guests} })
            . ". Each has an open issue (kind " . KIND . "); put it right and run autostart $h again, or start it by hand\n"
        : $o eq 'started' ? "autostart ok: $h\n" : '';
    return $out;
}

1;
