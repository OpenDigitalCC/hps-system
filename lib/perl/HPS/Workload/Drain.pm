package HPS::Workload::Drain;
# hps-workload drain <host> and undrain <host>: empty a compute host before a
# planned reboot and bring its guests back afterwards (plans/upgradability.md,
# items U1 and U2; docs/WORKLOADS.md "Drain and undrain").
#
# drain marks the host not placeable (host key `drain`; HPS::Workload create,
# start and resume refuse a host that carries it), then handles each guest the
# workload records say is running there, lowest class first:
#   class 4            stop (clean, never forced)
#   class 3            suspend
#   class 1 and 2      suspend for now; live migration is not built
# A guest of class 1 to 3 whose compute host has no storage pool cannot be suspended (suspend saves the guest's memory
# to the host's pool). Its workload is stopped cleanly (never forced), moved to another host (HPS::Workload::Move, which
# chooses the host by HPS::Placement: the tenant's allocation, needs, apart_from, never a draining host) and started
# there: action `move`. The workload is the unit, all its VMs on the host go together, under its run lock. What cannot be
# moved is left as it is (running when it was never stopped, stopped when the stop completed and the move failed).
# A guest that is itself a cluster node or infrastructure (one of its MACs is a
# registered host, or it boots from the network) is never suspended: drain
# refuses while one runs on the host, or with include_nodes stops them cleanly
# after every other guest.
#
# The host key `drain` is both the mark and the record of what drain did:
#   {state, started_at, finished_at, by, guests: [{workload, vm, class, action,
#    node, seq, result, at, error, moved_to}]}
# action: stop, suspend or move (moved_to names the host the workload went to).
# result: attempting (written before the node call), done, left (the action
# failed; the guest is where it was: running, or stopped when the error says
# so), moved-stopped (a move that succeeded, the start on the new host failed;
# moved_to names it). undrain reverses the `done` entries only
# (resume what was suspended, start what was stopped; nodes first, then class 1
# to 4), drops each entry it reversed and removes the key when none is left, so
# a guest that was stopped or suspended before the drain is left as it was and
# a partly failed undrain can be run again. A `move` entry is not reversed: the
# workload stays on the host it was moved to, undrain drops the entry and says
# where it runs. An entry whose workload is no longer on the host (an operator
# moved it with hps-workload move, which also takes its entries out of the
# record) is nothing to do, and undrain says where the workload is.
#
# Every function takes an HPS::Workload object ($wl) for its registry, clock,
# logger and node calls. Nothing here calls a node itself: the guest actions
# are HPS::Workload's own stop, suspend, start and resume.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use HPS::Registry;
use HPS::Keysafe;
use HPS::Workload::List ();
use HPS::Workload::Move ();
use HPS::Workload::Migrate ();
use HPS::Capacity ();
use HPS::Event ();

# Outcome => exit status of the verb. 3 is the tool's "refused"; 5 is drain's
# own: guests are left (drain: still running, the host is not ready for reboot;
# undrain: not brought back). Nothing to do is 0: the host is marked and ready.
our %EXIT = (drained => 0, 'guests-left' => 5, 'nothing-to-do' => 0, refused => 3,
    undrained => 0, 'not-drained' => 0, incomplete => 5, plan => 0);

my %ACTION  = (4 => 'stop', 3 => 'suspend', 2 => 'suspend', 1 => 'suspend');
my %REVERSE = (stop => 'start', suspend => 'resume');
my %TARGET  = (stop => 'stopped', suspend => 'suspended');
my %MOVED   = (move => 1, migrate => 1);    # the actions after which the workload runs (or sits stopped) on another host
my %KNOWN   = map { $_ => 1 } qw(creating defined running stopped suspended);

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub _msg ($e) {
    my $m = ref $e && $e->can('message') ? $e->message : "$e";
    $m =~ s/\s+\z//;
    return $m;
}

# The host's display name: its registry HOSTNAME, else what the caller typed.
sub _label ($wl, $mac, $host) {
    my $reg = $wl->{registry};
    return $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $host;
}

# record($wl, $mac): the host's drain record, undef when the host is not marked.
# A key that is there and cannot be read is refused: it is never "not drained".
sub record ($wl, $mac) {
    my $reg = $wl->{registry};
    return unless $reg->host_exists($mac, 'drain');
    my $d = eval { $reg->host_get_json($mac, 'drain') };
    _fail('refused', "host key drain of $mac cannot be read as a drain record (an object with a guests list); "
        . 'look at it with hps-registry and put it right, or remove it, before drain or undrain')
        unless ref $d eq 'HASH' && ref $d->{guests} eq 'ARRAY' && !grep { ref $_ ne 'HASH' } @{ $d->{guests} };
    return $d;
}

# Why a recorded VM counts as a node or infrastructure, else undef.
sub _node_reason ($reg, $idx, $rv) {
    for my $raw (@{ ref $rv->{macs} eq 'ARRAY' ? $rv->{macs} : [] }) {
        next unless defined $raw && !ref $raw;
        my $m = eval { HPS::Registry::normalise_mac($raw) } // next;
        my $h = $idx->{$m} // next;
        return 'registered host ' . ($reg->host_exists($h, 'HOSTNAME') ? $reg->host_get($h, 'HOSTNAME') : $h);
    }
    my @d = ref $rv->{define} eq 'ARRAY' ? @{ $rv->{define} } : ();
    for my $i (0 .. $#d - 1) {
        return 'network-boot VM (a node or infrastructure)' if $d[$i] eq '--boot' && $d[ $i + 1 ] eq 'network';
    }
    return;
}

# The memory of a recorded VM in MiB: the --memory of its recorded vm-define
# arguments, else the definition's, else undef.
sub _memory ($rv, $dvm) {
    my @d = ref $rv->{define} eq 'ARRAY' ? @{ $rv->{define} } : ();
    for my $i (0 .. $#d - 1) {
        return $d[ $i + 1 ] + 0 if $d[$i] eq '--memory' && $d[ $i + 1 ] =~ /^[0-9]+\z/;
    }
    return $dvm ? $dvm->{memory_mib} : undef;
}

# The memory disks of a recorded VM in MiB: the --mem-disk of its recorded vm-define arguments, else the definition's.
sub _memdisk_mib ($rv, $dvm) {
    if (ref $rv->{define} eq 'ARRAY') {
        my @d = @{ $rv->{define} };
        my $sum = 0;
        for my $i (0 .. $#d - 1) { $sum += $d[ $i + 1 ] if $d[$i] eq '--mem-disk' && $d[ $i + 1 ] =~ /^[0-9]+\z/ }
        return $sum;
    }
    return $dvm ? (eval { HPS::Capacity::memdisk_total($dvm) } // 0) : 0;
}

# Whether a guest can keep saved memory on its compute host: the host has a storage pool (host key storage_pool) or the
# VM has a local disk leg (the rule of HPS::Workload::_vm_info).
sub _has_pool ($reg, $mac, $dvm) {
    return 1 if grep { exists $_->{pool} } map { @{ $_->{legs} } } @{ $dvm->{disks} // [] };
    return $reg->host_exists($mac, 'storage_pool') ? 1 : 0;
}

# survey($wl, $mac): what the workload records say about the host:
#   running  the guests recorded as running on it: [{workload, vm, class,
#            memory_mib, node, order, def_error}]
#   idle     the guests on it that are not running (left as they are)
#   problems why the answer cannot be trusted: a record that cannot be read, a
#            VM with no host or an unknown state, a running VM on a host the
#            registry does not know, a class that is not 1 to 4. With any
#            problem drain refuses: an unreadable record is never "nothing
#            running".
sub survey ($wl, $mac) {
    my $reg = $wl->{registry};
    my $idx = $reg->mac_index;
    my (@running, @idle, @problems, %host_mac);
    for my $name (sort(HPS::Workload::List::names($wl))) {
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
            unless (ref $rv eq 'HASH' && defined $rv->{host} && !ref $rv->{host} && length $rv->{host}) {
                push @problems, "workload $name VM $vm: its record names no compute host";
                next;
            }
            my $state = defined $rv->{state} && !ref $rv->{state} ? $rv->{state} : undef;
            my $h = $rv->{host};
            $host_mac{$h} = eval { $wl->_mac($h) } unless exists $host_mac{$h};
            if (!defined $host_mac{$h}) {
                push @problems, "workload $name VM $vm: recorded as running on '$h', which is not a host of the registry"
                    if defined $state && $state eq 'running' && !$rec->{destroy_pending};
                next;
            }
            next unless $host_mac{$h} eq $mac;
            if ($rec->{destroy_pending}) {
                push @idle, { workload => $name, vm => $vm, state => 'partly destroyed' };
                next;
            }
            unless (defined $state && $KNOWN{$state}) {
                push @problems, "workload $name VM $vm: its recorded state " . (defined $state ? "'$state'" : '(none)') . ' is not one drain knows';
                next;
            }
            if ($state ne 'running') {
                push @idle, { workload => $name, vm => $vm, state => $state };
                next;
            }
            unless (defined $class) {
                push @problems, "workload $name: its recorded class is not 1 to 4 (hps-workload set-class $name <1-4>)";
                next;
            }
            unless ($loaded++) {
                # The definition gives the stop order inside the workload. Without
                # it the guest stays in the plan; its action then fails and says why.
                $def = eval { $wl->load($name) };
                $def_error = _msg($@) unless $def;
                if ($def) {
                    my $i = 0;
                    $order{ $_->{name} } = $i++ for reverse $wl->_ordered($def);
                    $dvm{ $_->{name} } = $_ for @{ $def->{vms} };
                }
            }
            push @running, { workload => $name, vm => $vm, class => $class, memory_mib => _memory($rv, $dvm{$vm}), memdisk_mib => _memdisk_mib($rv, $dvm{$vm}),
                node => scalar _node_reason($reg, $idx, $rv), order => $order{$vm} // 0,
                no_pool => ($dvm{$vm} && !_has_pool($reg, $mac, $dvm{$vm}) ? 1 : 0),
                (defined $def_error ? (def_error => $def_error) : ()) };
        }
    }
    return { running => \@running, idle => \@idle, problems => \@problems };
}

# plan(\@running): the guests in the order drain handles them, each with its
# action: ordinary guests class 4 first, then the nodes (stopped, last). Inside
# a class by workload name, inside a workload in its stop order.
sub plan ($running, %o) {
    # A workload whose guests cannot be suspended because their host has no pool is moved as a whole. A workload with a
    # node or infrastructure guest is not: those keep the rule above (the others suspend, and say why they cannot).
    my %nodewl = map { $_->{workload} => 1 } grep { $_->{node} } @$running;
    # A guest with a disk held in memory is never suspended (the saved state would not hold the disk): it goes the way of a
    # guest of a host with no pool.
    my %move = map { $_->{workload} => 1 } grep { !$_->{node} && $_->{class} <= 3 && ($_->{no_pool} || $_->{memdisk_mib}) && !$nodewl{ $_->{workload} } } @$running;
    my @sorted = sort {
        ($a->{node} ? 1 : 0) <=> ($b->{node} ? 1 : 0) || $b->{class} <=> $a->{class}
            || $a->{workload} cmp $b->{workload} || $a->{order} <=> $b->{order} || $a->{vm} cmp $b->{vm}
    } @$running;
    my @out;
    for my $g (@sorted) {
        # What drain does unless it is asked to migrate (--migrate), and when no host can take a migration. --no-migrate is accepted and is the same.
        my $today = $g->{node} ? 'stop' : $move{ $g->{workload} } ? 'move' : $g->{memdisk_mib} ? 'stop' : $ACTION{ $g->{class} };
        my $migrate = !$g->{node} && $g->{class} <= 3 && !$g->{memdisk_mib} && !$nodewl{ $g->{workload} } && $o{migrate} && !$o{no_migrate} ? 1 : 0;    # a disk held in memory is never saved: it is stopped and moved
        my $action = $migrate ? 'migrate' : $today;
        my $tnote = $g->{node} ? "$g->{node}: never suspended; stopped cleanly after the other guests"
            : $action eq 'move' ? ($g->{memdisk_mib} && !$g->{no_pool}
                ? "class $g->{class}: it has a disk held in memory, which a suspend would not save, so it is never suspended; the workload is stopped cleanly, moved to another host and started there"
                : "class $g->{class}: its host has no storage pool to save memory to, so it cannot be suspended; the workload is stopped cleanly, moved to another host and started there")
            : $g->{memdisk_mib} && $action eq 'stop' && !$g->{node} ? "class $g->{class}: it has a disk held in memory, which a suspend would not save, so it is never suspended; stopped cleanly"
            : undef;
        my $note = $migrate ? "class $g->{class}: migrated to another host with a pause (hps-workload migrate); when no host can take it, " . ({ move => 'stopped, moved and started on another host', suspend => 'suspended', stop => 'stopped' }->{$today}) . ' as before' : $tnote;
        # What the stop costs: the contents of a disk held in memory are gone when the machine stops, and it starts empty.
        $note = (defined $note ? "$note. " : '') . "its memory disks ($g->{memdisk_mib} MiB) are lost: nothing on them is saved, and they are empty when the machine starts again"
            if $g->{memdisk_mib} && !$migrate;
        # vm-save needs free space of the guest's memory; the file is about that size.
        my $bytes = $today eq 'suspend' && $action ne 'migrate' && defined $g->{memory_mib} ? $g->{memory_mib} * 1048576 : undef;
        push @out, { workload => $g->{workload}, vm => $g->{vm}, class => $g->{class}, action => $action, ($action ne $today ? (fallback => $today) : ()),
            node => ($g->{node} ? 1 : 0), (defined $g->{node} ? (node_reason => $g->{node}) : ()),
            memory_mib => $g->{memory_mib}, ($g->{memdisk_mib} ? (memdisk_mib => $g->{memdisk_mib}) : ()), state_file_bytes_estimate => $bytes,
            (defined $note ? (note => $note) : ()), ($action ne $today ? (today_note => $tnote) : ()), (defined $g->{def_error} ? (def_error => $g->{def_error}) : ()) };
    }
    return \@out;
}

# _fallback($row, $reason): a row planned as migrate is handled as drain did before migrate existed; the note says it was not migrated and why.
sub _fallback ($x, $reason) {
    $x->{action} = $x->{fallback};
    $x->{note} = "class $x->{class}: not migrated: $reason. " . ($x->{today_note} // ucfirst({ move => 'stopped, moved to another host and started there', suspend => 'suspended', stop => 'stopped cleanly' }->{ $x->{action} }) . ' as before');
    $x->{note} .= ". its memory disks ($x->{memdisk_mib} MiB) are lost: nothing on them is saved, and they are empty when the machine starts again" if $x->{memdisk_mib} && $x->{action} ne 'suspend' && $x->{note} !~ /memory disks/;
    delete $x->{today_note};
    $x->{state_file_bytes_estimate} = $x->{memory_mib} * 1048576 if $x->{action} eq 'suspend' && defined $x->{memory_mib};
    return;
}

sub _entry ($rec, $g) {
    my ($e) = grep { $_->{workload} eq $g->{workload} && $_->{vm} eq $g->{vm} } @{ $rec->{guests} };
    return $e;
}

sub _vm_state ($wl, $workload, $vm) {
    my $wrec = $wl->record($workload);
    return (0, undef, undef) unless ref $wrec eq 'HASH';
    my $rv = ref $wrec->{vms} eq 'HASH' ? $wrec->{vms}{$vm} : undef;
    my $ok = ref $rv eq 'HASH';
    return (1, ($ok && defined $rv->{state} && !ref $rv->{state} ? $rv->{state} : undef), ($ok && defined $rv->{host} && !ref $rv->{host} ? $rv->{host} : undef));
}

# forget_workload($wl, $mac, $workload): take the entries of a workload out of the host's drain record, leaving the mark and
# the other entries (hps-workload move calls it for the host it moved the workload from, so undrain does not act on a guest
# that is no longer there). Returns the number of entries removed; 0 when the host is not marked. Dies (refused) when the
# record cannot be read.
sub forget_workload ($wl, $mac, $workload) {
    my $rec = record($wl, $mac) or return 0;
    my $before = @{ $rec->{guests} };
    $rec->{guests} = [ grep { ($_->{workload} // '') ne $workload } @{ $rec->{guests} } ];
    my $gone = $before - @{ $rec->{guests} };
    $wl->{registry}->host_set($mac, 'drain', $rec) if $gone;
    return $gone;
}

# An entry still `attempting` belongs to a drain that died between its node
# call and its record. The workload record settles it: in the state the action
# leads to, drain did it (done); else it did not happen and the entry goes.
sub _settle ($wl, $rec) {
    my @keep;
    for my $e (@{ $rec->{guests} }) {
        if (($e->{result} // '') eq 'attempting') {
            my (undef, $state) = eval { _vm_state($wl, $e->{workload}, $e->{vm}) };
            next unless defined $state && $state eq ($TARGET{ $e->{action} // '' } // '');
            $e->{result} = 'done';
        }
        push @keep, $e;
    }
    $rec->{guests} = \@keep;
    return;
}

# _ev($wl, $kind, $pri, $subject, $state, $text): one event line (HPS::Event,
# docs/LOGGING.md) through the workload driver's logger. A drain or undrain of a
# host is kind node, subject the host; what happens to one guest is kind
# workload, subject the workload. The terminal text is the text alone.
sub _ev ($wl, $kind, $pri, $subject, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $wl->_log($l, $m) }, pri => $pri, kind => $kind, subject => $subject, state => $state, text => $text);
    return;
}

sub _refused ($wl, $out, $why, %more) {
    _ev($wl, 'node', 'notice', $out->{host}, 'refused', "$out->{op} $out->{host} refused: $why");
    return { %$out, outcome => 'refused', exit => $EXIT{refused}, reason => $why, %more };
}

# drain($wl, $host, dry_run => 0|1, include_nodes => 0|1): returns {op, host,
# mac, key, outcome, exit, ready_for_reboot, guests, still_running, idle} and
# for a refusal {outcome => 'refused', reason, problems|nodes}. Dies (not found)
# only for a host the registry does not know. outcome: drained, guests-left,
# nothing-to-do, refused; with dry_run: plan, nothing-to-do, refused.
sub drain ($wl, $host, %a) {
    my $mac = $wl->_mac($host);
    my $reg = $wl->{registry};
    my $label = _label($wl, $mac, $host);
    my $out = { op => 'drain', host => $label, mac => $mac, key => 'drain', dry_run => ($a{dry_run} ? 1 : 0) };
    my $rec = eval { record($wl, $mac) };
    return _refused($wl, $out, _msg($@)) if $@;
    my $s = survey($wl, $mac);
    return _refused($wl, $out, "the workload records do not say for certain what runs on $label, so nothing is changed: "
        . join('; ', @{ $s->{problems} }), problems => $s->{problems}) if @{ $s->{problems} };
    my $plan = plan($s->{running}, migrate => $a{migrate}, no_migrate => $a{no_migrate});
    my @nodes = grep { $_->{node} } @$plan;
    if (@nodes && !$a{include_nodes}) {
        return _refused($wl, $out, scalar(@nodes) . " guest(s) running on $label are cluster nodes or infrastructure: "
            . join(', ', map {"$_->{workload}/$_->{vm} ($_->{node_reason})"} @nodes)
            . '. A node VM is never suspended. Stop them yourself first, or give --include-nodes to have drain stop them cleanly after the other guests. Nothing is changed',
            nodes => [ map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, reason => $_->{node_reason} } } @nodes ]);
    }
    $out->{idle} = $s->{idle};
    $out->{already_marked} = $rec ? 1 : 0;
    if ($a{dry_run}) {
        # What can be known without changing anything: where each workload to move would go, or why it cannot.
        my %pre;
        for my $g (grep { $_->{action} eq 'migrate' } @$plan) {
            my $pre = $pre{"migrate $g->{workload}"} //= do {
                my $r = eval { HPS::Workload::Migrate::migrate($wl, $g->{workload}, dry_run => 1, any_host => 1) };
                $r ? { move_to => $r->{to} } : { migrate_error => _msg($@) };
            };
            if (defined $pre->{migrate_error}) { _fallback($g, $pre->{migrate_error}); $g->{migrate_error} = $pre->{migrate_error} }
            else { @$g{ keys %$pre } = values %$pre }
        }
        for my $g (grep { $_->{action} eq 'move' } @$plan) {
            my $pre = $pre{ $g->{workload} } //= do {
                my $r = eval { HPS::Workload::Move::move($wl, $g->{workload}, dry_run => 1, assume_stopped => 1, any_host => 1) };
                $r ? { move_to => $r->{to} } : { move_error => _msg($@) };
            };
            @$g{ keys %$pre } = values %$pre;
        }
        my $outcome = @$plan ? 'plan' : 'nothing-to-do';
        return { %$out, outcome => $outcome, exit => $EXIT{$outcome}, guests => $plan, still_running => [],
            ready_for_reboot => (@$plan ? 0 : 1) };
    }

    $rec //= { started_at => $wl->_stamp, by => $wl->{by}, guests => [] };
    _settle($wl, $rec);
    # A guest an earlier drain left running is in this plan again if it still
    # runs; if it does not, someone else stopped it and it is not drain's to undo.
    $rec->{guests} = [ grep { ($_->{result} // '') ne 'left' } @{ $rec->{guests} } ];
    $rec->{state} = 'draining';
    delete $rec->{finished_at};
    $reg->host_set($mac, 'drain', $rec);
    _ev($wl, 'node', 'notice', $label, 'started', "drain $label: host marked not placeable (host key drain) by $wl->{by}; " . scalar(@$plan) . ' guest(s) to handle');
    my $seq = 0;
    for my $e (@{ $rec->{guests} }) { $seq = $e->{seq} if ($e->{seq} // 0) > $seq }
    my @results;
    my (%moved_wl, %decided);
    for my $g (@$plan) {
        if ($g->{action} eq 'migrate') {
            my $d = $decided{ $g->{workload} } //= _drain_migrate($wl, $mac, $label, $rec, [ grep { $_->{action} eq 'migrate' && $_->{workload} eq $g->{workload} } @$plan ], \$seq);
            if ($d->{results}) { push @results, @{ $d->{results} } unless $d->{pushed}++; next }
            # no host can take a migration, or it is not allowed here: what drain did before migrate existed
            _fallback($_, $d->{fallback}) for grep { $_->{action} eq 'migrate' && $_->{workload} eq $g->{workload} } @$plan;
        }
        if ($g->{action} eq 'move') {
            next if $moved_wl{ $g->{workload} }++;
            _ev($wl, 'workload', 'notice', $g->{workload}, 'requested', "drain $label: $g->{note}") if defined $g->{note};
            push @results, _drain_move($wl, $mac, $label, $rec, [ grep { $_->{action} eq 'move' && $_->{workload} eq $g->{workload} } @$plan ], \$seq);
            next;
        }
        my $what = "$g->{action} of $g->{workload}/$g->{vm} (class $g->{class})";
        _ev($wl, 'workload', 'notice', $g->{workload}, 'requested', "drain $label: $g->{note}") if defined $g->{note};
        my $e = _entry($rec, $g);
        if (!$e) {
            $e = { workload => $g->{workload}, vm => $g->{vm} };
            push @{ $rec->{guests} }, $e;
        }
        delete $e->{error};
        @$e{qw(class action node seq result at)} = ($g->{class}, $g->{action}, $g->{node}, ++$seq, 'attempting', $wl->_stamp);
        $reg->host_set($mac, 'drain', $rec);
        my $ok = eval { $wl->run($g->{action}, $g->{workload}, vm => $g->{vm}); 1 };
        my $err = $ok ? undef : _msg($@);
        if ($ok) {
            $e->{result} = 'done';
            _ev($wl, 'workload', 'info', $g->{workload}, 'done', "drain $label: $what ok");
        }
        else {
            @$e{qw(result error)} = ('left', $err);
            _ev($wl, 'workload', 'warning', $g->{workload}, 'failed', "drain $label: $what failed; the guest is left running: $err");
        }
        $e->{at} = $wl->_stamp;
        $reg->host_set($mac, 'drain', $rec);
        push @results, { %$g, result => $e->{result}, (defined $err ? (error => $err, running => 1) : ()) };
    }
    my @left_all = grep { $_->{result} eq 'left' } @results;
    my @left = grep { $_->{running} // 1 } @left_all;               # a guest still running on the draining host
    my @stopped = grep { !($_->{running} // 1) } @left_all;         # stopped on it, not moved
    my @mstop = grep { $_->{result} eq 'moved-stopped' } @results;
    $rec->{state} = (@left_all || @mstop) ? 'guests-left' : 'drained';
    $rec->{finished_at} = $wl->_stamp;
    $reg->host_set($mac, 'drain', $rec);
    my $outcome = !@$plan ? 'nothing-to-do' : (@left_all || @mstop) ? 'guests-left' : 'drained';
    my @parts = (
        (@left ? 'NOT ready for reboot, ' . scalar(@left) . ' guest(s) still running: ' . join(', ', map {"$_->{workload}/$_->{vm}"} @left) : ()),
        (@stopped ? scalar(@stopped) . " guest(s) stopped on $label, not moved: " . join(', ', map {"$_->{workload}/$_->{vm}"} @stopped) : ()),
        (@mstop ? scalar(@mstop) . ' guest(s) moved but not started: ' . join(', ', map {"$_->{workload}/$_->{vm} (moved to $_->{moved_to}, not started)"} @mstop) : ()),
    );
    _ev($wl, 'node', ((@left_all || @mstop) ? 'warning' : 'notice'), $label, ((@left_all || @mstop) ? 'failed' : 'done'), "drain $label: " . (
        !@$plan ? 'nothing to do, no guest is running on it; ready for reboot'
        : (@left_all || @mstop) ? join('; ', @parts)
        : scalar(@results) . ' guest(s) handled; ready for reboot'));
    return { %$out, outcome => $outcome, exit => $EXIT{$outcome}, guests => \@results,
        still_running => [ map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, error => $_->{error} } } @left ],
        not_moved => [ map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, error => $_->{error} } } @stopped ],
        not_started => [ map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, moved_to => $_->{moved_to}, error => $_->{error} } } @mstop ],
        ready_for_reboot => (@left ? 0 : 1) };
}

# Whether a VM of the workload is still recorded running on the host (unknown counts as running: it is not claimed stopped).
sub _running_here ($wl, $mac, $name) {
    my $rec = eval { $wl->record($name) };
    return 1 unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
    for my $rv (values %{ $rec->{vms} }) {
        next unless ref $rv eq 'HASH' && defined $rv->{host} && !ref $rv->{host};
        return 1 if (eval { $wl->_mac($rv->{host}) } // '') eq $mac && ($rv->{state} // '') eq 'running';
    }
    return 0;
}

# _drain_move($wl, $mac, $label, $rec, \@guests, \$seq): one workload that drain moves (all its guests on the host). Under the
# workload's run lock, held once for the whole of it and passed down (stop, move and start take it from here and never wait on
# it): the move is checked first without changing anything (a workload that cannot be moved is never stopped), then stopped
# cleanly (never forced), moved (HPS::Workload::Move chooses the host) and started on the new host. Writes each guest's entry
# in the record and returns the result of each guest: result done, left or moved-stopped, with error and moved_to.
sub _drain_move ($wl, $mac, $label, $rec, $grp, $seq) {
    my $reg = $wl->{registry};
    my $name = $grp->[0]{workload};
    my $what = "move of $name (class $grp->[0]{class})";
    my @e;
    for my $g (@$grp) {
        my $e = _entry($rec, $g);
        if (!$e) {
            $e = { workload => $g->{workload}, vm => $g->{vm} };
            push @{ $rec->{guests} }, $e;
        }
        delete @$e{qw(error moved_to)};
        @$e{qw(class action node seq result at)} = ($g->{class}, 'move', 0, ++$$seq, 'attempting', $wl->_stamp);
        push @e, $e;
    }
    $reg->host_set($mac, 'drain', $rec);
    my $finish = sub ($result, $error, $to = undef) {
        for my $e (@e) {
            $e->{result} = $result;
            $e->{at} = $wl->_stamp;
            if (defined $error) { $e->{error} = $error } else { delete $e->{error} }
            if (defined $to) { $e->{moved_to} = $to } else { delete $e->{moved_to} }
        }
        $reg->host_set($mac, 'drain', $rec);
        if ($result eq 'done') { _ev($wl, 'workload', 'info', $name, 'done', "drain $label: $what ok: stopped, moved to $to and started there") }
        elsif ($result eq 'moved-stopped') { _ev($wl, 'workload', 'warning', $name, 'failed', "drain $label: $what: $error") }
        elsif (!_running_here($wl, $mac, $name)) { _ev($wl, 'workload', 'warning', $name, 'failed', "drain $label: $what failed: $error; it is stopped on $label, not moved") }
        else { _ev($wl, 'workload', 'warning', $name, 'failed', "drain $label: $what failed: $error") }
        my $run = $result eq 'left' ? _running_here($wl, $mac, $name) : 0;
        return map { +{ %$_, result => $result, (defined $error ? (error => $error) : ()), (defined $to ? (moved_to => $to) : ()), ($result eq 'left' ? (running => $run) : ()) } } @$grp;
    };
    my $lock = eval { $wl->_workload_lock($name) };
    return $finish->('left', 'not moved and not stopped, the guest still runs: ' . _msg($@)) unless $lock;
    my $pre = eval { HPS::Workload::Move::move($wl, $name, dry_run => 1, assume_stopped => 1, any_host => 1) };
    return $finish->('left', 'not moved and not stopped, the guest still runs: ' . _msg($@)) unless $pre;
    _ev($wl, 'workload', 'info', $name, 'requested', "drain $label: $what: stopping it cleanly, then moving it to $pre->{to}");
    return $finish->('left', 'the clean stop did not complete, so the workload was not moved; it is left as it is (hps-workload status ' . "$name): " . _msg($@))
        unless eval { $wl->run('stop', $name, lock => $lock); 1 };
    my $mv = eval { HPS::Workload::Move::move($wl, $name, lock => $lock, any_host => 1) };
    return $finish->('left', "stopped cleanly, but the move failed; the workload is left stopped on $label (or as the message says): " . _msg($@)) unless $mv;
    my $to = $mv->{to};
    return $finish->('moved-stopped', "moved to $to, but the start on $to failed (it is stopped there; hps-workload start $name): " . _msg($@), $to)
        unless eval { $wl->run('start', $name, lock => $lock); 1 };
    return $finish->('done', undef, $to);
}

# _drain_migrate($wl, $mac, $label, $rec, \@guests, \$seq): one workload that drain migrates (all its guests on the host). Under the
# workload's run lock the migration is checked first without changing anything (HPS::Workload::Migrate, dry run, the host chosen as
# drain chooses for a move). When it cannot be done (no host with room, a disk on the host, a node that lacks the new scripts, a CPU
# that cannot take the saved state, ...) {fallback => reason} is returned, nothing is written and nothing is changed: the caller
# handles the workload as drain did before migrate existed. Else it is migrated, and the result of each guest is returned as
# {results => [...]}: done (moved_to the host it runs on), or left (the migration failed; it backed out by itself and the guest
# runs on the draining host, or the error says in what state it is left). A migration that failed after the guests run on the
# new host (the clean-up of the old host did not finish) is done, with the error as a note: hps-workload migrate <name> finishes it.
sub _drain_migrate ($wl, $mac, $label, $rec, $grp, $seq) {
    my $reg = $wl->{registry};
    my $name = $grp->[0]{workload};
    my $what = "migration of $name (class $grp->[0]{class})";
    my $lock = eval { $wl->_workload_lock($name) };
    return { fallback => 'the workload is locked by another operation: ' . _msg($@) } unless $lock;
    my $pre = eval { HPS::Workload::Migrate::migrate($wl, $name, dry_run => 1, any_host => 1) };
    return { fallback => _msg($@) } unless $pre;
    my @e;
    for my $g (@$grp) {
        my $e = _entry($rec, $g);
        if (!$e) {
            $e = { workload => $g->{workload}, vm => $g->{vm} };
            push @{ $rec->{guests} }, $e;
        }
        delete @$e{qw(error moved_to)};
        @$e{qw(class action node seq result at)} = ($g->{class}, 'migrate', 0, ++$$seq, 'attempting', $wl->_stamp);
        push @e, $e;
    }
    $reg->host_set($mac, 'drain', $rec);
    my $finish = sub ($result, $error, $to = undef, $note = undef) {
        for my $e (@e) {
            $e->{result} = $result;
            $e->{at} = $wl->_stamp;
            if (defined $error) { $e->{error} = $error } else { delete $e->{error} }
            if (defined $to) { $e->{moved_to} = $to } else { delete $e->{moved_to} }
        }
        $reg->host_set($mac, 'drain', $rec);
        if ($result eq 'done') { _ev($wl, 'workload', 'info', $name, 'done', "drain $label: $what ok: migrated to $to" . (defined $note ? " ($note)" : '')) }
        else { _ev($wl, 'workload', 'warning', $name, 'failed', "drain $label: $what failed: $error") }
        my $run = $result eq 'left' ? _running_here($wl, $mac, $name) : 0;
        return { results => [ map { +{ %$_, action => 'migrate', result => $result, (defined $error ? (error => $error) : ()), (defined $to ? (moved_to => $to) : ()),
            (defined $note ? (note => $note) : ()), ($result eq 'left' ? (running => $run) : ()) } } @$grp ] };
    };
    _ev($wl, 'workload', 'info', $name, 'requested', "drain $label: $what: migrating it to $pre->{to}");
    my $r = eval { HPS::Workload::Migrate::migrate($wl, $name, lock => $lock, any_host => 1) };
    return $finish->('done', undef, $r->{to}, (defined $r->{pause_seconds} ? "paused $r->{pause_seconds} s" : undef)) if $r;
    my $err = _msg($@);
    # Past the point of no return the guests run on the new host: the migration is done and its clean-up is not.
    my $m = eval { $wl->record($name) };
    if (ref $m eq 'HASH' && ref $m->{migrate_pending} eq 'HASH' && ($m->{migrate_pending}{phase} // '') eq 'restored') {
        return $finish->('done', undef, $m->{migrate_pending}{to}, "the clean-up of $label did not finish: $err");
    }
    return $finish->('left', "the migration failed; " . (ref $m eq 'HASH' && ref $m->{migrate_pending} eq 'HASH' ? 'the workload is marked migrate_pending (hps-workload migrate ' . $name . ' goes on, --to the old host puts it back): ' : 'the workload runs where it ran: ') . $err);
}

# undrain($wl, $host, dry_run => 0|1): reverse what drain did and clear the
# mark. Returns {op, host, mac, key, outcome, exit, guests, failed}. outcome:
# undrained, not-drained (exit 0, nothing changed), incomplete (the record
# keeps the guests that could not be brought back; run it again), refused;
# with dry_run: plan, not-drained.
sub undrain ($wl, $host, %a) {
    my $mac = $wl->_mac($host);
    my $reg = $wl->{registry};
    my $label = _label($wl, $mac, $host);
    my $out = { op => 'undrain', host => $label, mac => $mac, key => 'drain', dry_run => ($a{dry_run} ? 1 : 0) };
    my $rec = eval { record($wl, $mac) };
    return _refused($wl, $out, _msg($@)) if $@;
    unless ($rec) {
        _ev($wl, 'node', 'info', $label, 'done', "undrain $label: the host is not drained (no host key drain); nothing to do") unless $a{dry_run};
        return { %$out, outcome => 'not-drained', exit => $EXIT{'not-drained'}, guests => [], failed => [] };
    }
    _settle($wl, $rec);
    # Nodes first (drain stopped them last), then class 1 to 4; inside a
    # workload the reverse of the order drain took them in.
    my @todo = sort {
        ($b->{node} ? 1 : 0) <=> ($a->{node} ? 1 : 0) || ($a->{class} // 9) <=> ($b->{class} // 9)
            || $a->{workload} cmp $b->{workload} || ($b->{seq} // 0) <=> ($a->{seq} // 0)
    } grep { my $r = $_->{result} // ''; my $a = $_->{action} // ''; ($r eq 'done' && ($REVERSE{$a} || $MOVED{$a})) || $r eq 'moved-stopped' } @{ $rec->{guests} };
    my @rows = map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, node => ($_->{node} ? 1 : 0),
        was => $_->{action}, action => ($REVERSE{ $_->{action} } // 'none'), (defined $_->{moved_to} ? (moved_to => $_->{moved_to}) : ()) } } @todo;
    if ($a{dry_run}) {
        return { %$out, outcome => 'plan', exit => $EXIT{plan}, guests => \@rows, failed => [] };
    }
    _ev($wl, 'node', 'notice', $label, 'started', "undrain $label: by $wl->{by}; " . scalar(@todo) . ' guest(s) to bring back');
    my (@failed, @results);
    for my $i (0 .. $#todo) {
        my ($e, $row) = ($todo[$i], $rows[$i]);
        my $what = "$row->{action} of $e->{workload}/$e->{vm} (class " . ($e->{class} // '?') . ')';
        my ($exists, $state, $where) = eval { _vm_state($wl, $e->{workload}, $e->{vm}) };
        my $err = $@ ? 'its workload record cannot be read: ' . _msg($@) : undef;
        if (!defined $err && !$exists) {
            _ev($wl, 'workload', 'notice', $e->{workload}, 'done', "undrain $label: $what skipped: the workload no longer exists");
            push @results, { %$row, result => 'skipped', note => 'the workload no longer exists' };
            next;
        }
        if (!defined $err && $MOVED{ $e->{action} // '' }) {
            # Drain moved it: it stays where it went. Dropped from the record, counted as done.
            my $at = $where // $e->{moved_to} // 'another host';
            my $note = $e->{result} eq 'moved-stopped' ? "drain moved it to $at but it was not started there; it is stopped on $at (hps-workload start $e->{workload}); not brought back"
                : "drain moved the workload to $at, where it now runs; it is not brought back";
            _ev($wl, 'workload', 'notice', $e->{workload}, 'done', "undrain $label: $what: $note");
            push @results, { %$row, result => ($e->{result} eq 'moved-stopped' ? 'skipped' : 'done'), note => $note, moved_to => $at };
            next;
        }
        if (!defined $err && defined $where && (eval { $wl->_mac($where) } // '') ne $mac) {
            my $note = "the workload is no longer on $label; it now runs on $where, nothing to do here";
            _ev($wl, 'workload', 'notice', $e->{workload}, 'done', "undrain $label: $what skipped: $note");
            push @results, { %$row, result => 'skipped', note => $note };
            next;
        }
        if (!defined $err && ($state // '') ne $TARGET{ $e->{action} }) {
            my $now = $state // 'unknown';
            _ev($wl, 'workload', 'notice', $e->{workload}, 'done', "undrain $label: $what skipped: the guest is now $now, not $TARGET{ $e->{action} } as drain left it");
            push @results, { %$row, result => 'skipped', note => "now $now, not $TARGET{ $e->{action} } as drain left it; left as it is" };
            next;
        }
        if (!defined $err) {
            eval { $wl->run($row->{action}, $e->{workload}, vm => $e->{vm}, undrain => 1); 1 } or $err = _msg($@);
        }
        if (defined $err) {
            $e->{undo_error} = $err;
            $e->{at} = $wl->_stamp;
            push @failed, $e;
            _ev($wl, 'workload', 'warning', $e->{workload}, 'failed', "undrain $label: $what failed; kept in the drain record: $err");
            push @results, { %$row, result => 'failed', error => $err };
            next;
        }
        _ev($wl, 'workload', 'info', $e->{workload}, 'done', "undrain $label: $what ok");
        push @results, { %$row, result => 'done' };
    }
    if (@failed) {
        $rec->{guests} = \@failed;
        $rec->{state} = 'undrain-incomplete';
        $rec->{finished_at} = $wl->_stamp;
        $reg->host_set($mac, 'drain', $rec);
        _ev($wl, 'node', 'warning', $label, 'failed', "undrain $label: incomplete, " . scalar(@failed) . ' guest(s) not brought back: '
            . join(', ', map {"$_->{workload}/$_->{vm}"} @failed) . '; the host stays marked (host key drain), run undrain again');
        return { %$out, outcome => 'incomplete', exit => $EXIT{incomplete}, guests => \@results,
            failed => [ map { +{ workload => $_->{workload}, vm => $_->{vm}, class => $_->{class}, error => $_->{undo_error} } } @failed ] };
    }
    $reg->host_unset($mac, 'drain');
    _ev($wl, 'node', 'notice', $label, 'done', "undrain $label: mark cleared (host key drain removed); the host is placeable again");
    return { %$out, outcome => 'undrained', exit => $EXIT{undrained}, guests => \@results, failed => [] };
}

#--- text --------------------------------------------------------------------------

sub _mib ($bytes) { return defined $bytes ? int($bytes / 1048576) . ' MiB' : '-' }

sub _guest_line ($g) {
    my $out = sprintf("  %-28s class %s  %-8s memory %-10s state file %s%s\n", "$g->{workload}/$g->{vm}", $g->{class} // '?',
        $g->{action}, (defined $g->{memory_mib} ? "$g->{memory_mib} MiB" : '-'),
        (defined $g->{state_file_bytes_estimate} ? 'about ' . _mib($g->{state_file_bytes_estimate}) : '-'),
        (defined $g->{result} ? ($g->{result} eq 'done' ? ($MOVED{ $g->{action} } ? "  ok, " . ($g->{action} eq 'migrate' ? 'migrated' : 'moved') . " to $g->{moved_to}" : '  ok')
            : $g->{result} eq 'moved-stopped' ? "  moved to $g->{moved_to}, NOT started" : $MOVED{ $g->{action} } ? (($g->{running} // 1) ? '  FAILED, not moved' : '  FAILED, stopped, not moved') : '  FAILED, left running') : ''));
    $out .= "    $g->{note}\n" if defined $g->{note};
    my $verb = $g->{action} eq 'migrate' ? 'migrated' : 'moved';
    $out .= "    would " . ($g->{action} eq 'migrate' ? 'migrate' : 'go') . " to $g->{move_to}\n" if defined $g->{move_to} && !defined $g->{result};
    $out .= "    cannot be $verb now: $g->{move_error}" . ($g->{action} eq 'migrate' && defined $g->{fallback} ? "; it would then be handled as before: $g->{fallback}" : '') . "\n" if defined $g->{move_error} && !defined $g->{result};
    $out .= "    the definition cannot be loaded, so the action will fail: $g->{def_error}\n" if defined $g->{def_error} && !defined $g->{result};
    $out .= "    $g->{error}\n" if defined $g->{error};
    return $out;
}

# render($r): the text form of a drain or undrain result.
sub render ($r) {
    my ($h, $o) = ($r->{host}, $r->{outcome});
    return '' if $o eq 'refused';    # the caller prints the reason on stderr
    my $out = '';
    if ($r->{op} eq 'drain') {
        $out .= "Drain $h" . ($r->{dry_run} ? ' (dry run: the plan, nothing is sent or changed)' : '') . ":\n";
        $out .= _guest_line($_) for @{ $r->{guests} };
        $out .= "  (no guest is running on $h)\n" unless @{ $r->{guests} };
        $out .= "  left as it is: $_->{workload}/$_->{vm} ($_->{state})\n" for @{ $r->{idle} // [] };
        if ($r->{dry_run}) {
            $out .= $o eq 'plan' ? "drain would mark $h not placeable (host key drain) and handle " . scalar(@{ $r->{guests} }) . " guest(s) in this order\n"
                : "nothing to do: drain would only mark $h not placeable (host key drain)\n";
        }
        elsif ($o eq 'drained') {
            $out .= "drain ok: $h is drained and ready for reboot; it is marked not placeable (host key drain) until hps-workload undrain $h\n";
        }
        elsif ($o eq 'nothing-to-do') {
            $out .= "drain: nothing to do, no guest is running on $h; it is marked not placeable (host key drain) and ready for reboot; hps-workload undrain $h clears the mark\n";
        }
        else {
            $out .= "drain INCOMPLETE: " . (@{ $r->{still_running} } ? "$h is NOT ready for reboot; still running: "
                    . join(', ', map {"$_->{workload}/$_->{vm}"} @{ $r->{still_running} }) . '. ' : '')
                . (@{ $r->{not_moved} // [] } ? "stopped on $h, not moved: " . join(', ', map {"$_->{workload}/$_->{vm}"} @{ $r->{not_moved} }) . '. ' : '')
                . (@{ $r->{not_started} // [] } ? 'moved but not started: ' . join(', ', map {"$_->{workload}/$_->{vm} (moved to $_->{moved_to}, not started)"} @{ $r->{not_started} }) . '. ' : '')
                . "Put right what stopped them and run drain $h again, or undrain $h to bring back what was handled\n";
        }
        return $out;
    }
    return "undrain: $h is not drained (no host key drain); nothing to do\n" if $o eq 'not-drained';
    $out .= "Undrain $h" . ($r->{dry_run} ? ' (dry run: the plan, nothing is sent or changed)' : '') . ":\n";
    for my $g (@{ $r->{guests} }) {
        $out .= sprintf("  %-28s class %s  %-8s%s\n", "$g->{workload}/$g->{vm}", $g->{class} // '?', $g->{action} eq 'none' ? 'stays' : $g->{action},
            (!defined $g->{result} ? " (drain did: $g->{was}" . (defined $g->{moved_to} ? " to $g->{moved_to}, where it stays" : '') . ')'
                : $g->{result} eq 'done' ? '  ok' : $g->{result} eq 'skipped' ? '  skipped' : '  FAILED'));
        $out .= "    $g->{note}\n" if defined $g->{note};
        $out .= "    $g->{error}\n" if defined $g->{error};
    }
    $out .= "  (drain handled no guest)\n" unless @{ $r->{guests} };
    $out .= $o eq 'plan' ? "undrain would bring these back in this order and clear the mark (host key drain)\n"
        : $o eq 'undrained' ? "undrain ok: $h is placeable again (host key drain removed)\n"
        : "undrain INCOMPLETE: not brought back: " . join(', ', map {"$_->{workload}/$_->{vm}"} @{ $r->{failed} })
            . ". $h stays marked (host key drain) with these in its record; put them right and run undrain $h again\n";
    return $out;
}

1;
