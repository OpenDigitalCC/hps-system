package HPS::Workload::Snapshot;
# hps-workload snapshot, snapshots, snapshot-delete and put-back, and the same through hps-tenant (docs/WORKLOADS.md "Snapshots of a stopped
# machine's disk").
#
# A snapshot is of ONE disk of a STOPPED machine: a ZFS snapshot of the volume of each leg, on the host that holds the leg, with the same name.
# A mirrored disk is two snapshots taken as one operation. There is no guest quiesce, so a running or suspended machine is refused with that
# reason; the compute host is asked (read-only) that the guest is shut off and the disk's mirror is not assembled before anything is taken or
# rolled back.
#
# The record, registry key workloadsnap_<workload>: {workload, tenant?, snapshots => [{name, vm, disk, size_mib, taken_at, by, state =>
# complete|partial, held_mib, legs => [{host, dataset, used_bytes?, state}]}]}. The entry is written (state partial) before the first leg is
# taken and made complete after the last, so a take that dies between legs leaves a visible partial entry that snapshot-delete removes. It is
# self-contained: destroy, drop-disk and rename use it without the definition.
#
# Take, both legs as one operation: the legs are taken in order; if a later leg fails, the legs already taken are destroyed again (the
# snapshot is rolled back and nothing is left); if one of those cannot be destroyed, the snapshot is marked partial and unusable: put-back
# refuses it, snapshot-delete removes what exists of it.
#
# Put-back rolls each leg back (storage-zvol-rollback). It is refused while the machine runs, when the snapshot is partial, when the disk has
# been grown since (the roll back would shrink it), and, naming them, when later snapshots exist (on any leg, recorded or not) unless
# --destroy-later is given. The record is marked putback_pending before the first leg and the marks stops start, migrate and the other verbs
# until every leg has been rolled back (run the same put-back again); a leg that fails leaves the legs before it rolled back and says so.
#
# Space: a snapshot counts against the tenant's disk allocation as the space it holds: ZFS "used" of the snapshot on each leg, summed over the
# legs and rounded up to a whole MiB (held_mib), as last read from the nodes (take, snapshots and status read it; the record keeps it). Read by
# HPS::Capacity::definitions as snapshot_mib of the workload.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();
use HPS::Capacity ();
use HPS::Workload::Volumes ();

my $NAME_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }
sub _refuse ($msg) { _fail('refused', $msg) }
sub key ($name) { return "workloadsnap_$name" }

#--- the record -----------------------------------------------------------------------------

# record($wl, $name): the record, or undef.
sub record ($wl, $name) {
    my ($reg, $c) = ($wl->{registry}, $wl->_cluster);
    return $reg->cluster_exists($c, key($name)) ? $reg->cluster_get_json($c, key($name)) : undef;
}

# entries($wl, $name, vm => , disk => ): the recorded snapshots of the workload, by VM, disk and time taken.
sub entries ($wl, $name, %a) {
    my $r = record($wl, $name);
    return () unless ref $r eq 'HASH' && ref $r->{snapshots} eq 'ARRAY';
    my @e = grep { ref $_ eq 'HASH' && (!defined $a{vm} || $_->{vm} eq $a{vm}) && (!defined $a{disk} || $_->{disk} eq $a{disk}) } @{ $r->{snapshots} };
    my @sorted = sort { $a->{vm} cmp $b->{vm} || $a->{disk} cmp $b->{disk} || ($a->{taken_seq} // 0) <=> ($b->{taken_seq} // 0) } @e;
    return @sorted;
}

sub _write ($wl, $name, $tenant, $list) {
    my ($reg, $c) = ($wl->{registry}, $wl->_cluster);
    if (!@$list) { $reg->cluster_unset($c, key($name)) if $reg->cluster_exists($c, key($name)); return }
    $reg->cluster_set($c, key($name), { workload => $name, (defined $tenant ? (tenant => $tenant) : ()), snapshots => [@$list] });
    return;
}

sub _tenant ($wl, $name) {
    my @src = ($wl->record($name), $wl->kept_record($name), record($wl, $name));
    for my $r (@src) { my $t = HPS::Workload::tenant_of($r); return $t if defined $t }
    return;
}

# _save($wl, $name, $entry): the entry added or replaced (the same VM, disk and name).
sub _save ($wl, $name, $entry) {
    my @all = entries($wl, $name);
    my $seq = (sort { $b <=> $a } map { $_->{taken_seq} // 0 } @all, $entry)[0];
    $entry->{taken_seq} //= $seq + 1;
    @all = grep { !($_->{vm} eq $entry->{vm} && $_->{disk} eq $entry->{disk} && $_->{name} eq $entry->{name}) } @all;
    _write($wl, $name, _tenant($wl, $name), [ @all, $entry ]);
    return;
}

sub _drop ($wl, $name, $vm, $disk, $snap) {
    _write($wl, $name, _tenant($wl, $name), [ grep { !($_->{vm} eq $vm && $_->{disk} eq $disk && $_->{name} eq $snap) } entries($wl, $name) ]);
    return;
}

# held_mib($wl, $name): what the workload's snapshots hold, in MiB (the figure the allocation counts).
sub held_mib ($wl, $name) {
    my $n = 0;
    $n += $_->{held_mib} // 0 for entries($wl, $name);
    return $n;
}

# disk_entries($wl, $name, $vm, $disk): the names of the snapshots recorded for a disk, taken order.
sub names_of ($wl, $name, $vm, $disk) { return map { $_->{name} } entries($wl, $name, vm => $vm, disk => $disk) }

#--- the disks -------------------------------------------------------------------------------

sub _size_mib ($wl, $name, $vm, $d_text, $disk) {
    my $mib = HPS::Capacity::size_mib($d_text);
    my $g = HPS::Capacity::grown_overlay($wl, $name)->{"$vm/$disk"};
    return defined $g && $g > ($mib // 0) ? $g : $mib;
}

# _disks($wl, $name): every volume-backed disk of the workload: [{vm, disk, legs => [{host, mac, dataset}], size_mib, mirror, mirrored, machine, keep, mac (the compute host)}].
sub _disks ($wl, $name) {
    my @out;
    my $rec = $wl->record($name);
    if ($rec) {
        my $def = $wl->load($name);
        for my $vm (@{ $def->{vms} }) {
            my $in = $wl->_vm_info($def, $vm);
            for my $d (@{ $vm->{disks} }) {
                next if defined $d->{memory} || defined $d->{host_disk};
                my ($id) = grep { $_->{name} eq $d->{name} } @{ $in->{disks} };
                push @out, { vm => $vm->{name}, disk => $d->{name}, machine => 1, keep => ($d->{keep} ? 1 : 0), mirror => $id->{mirror}, mirrored => $id->{mirrored},
                    mac => $in->{mac}, compute => $vm->{compute}, size_mib => _size_mib($wl, $name, $vm->{name}, $d->{size}, $d->{name}),
                    legs => [ map { +{ host => $_->{host}, mac => $_->{mac}, dataset => $_->{dataset} } } HPS::Workload::Volumes::disk_legs($wl, $def, $vm, $in, $rec, $d) ] };
            }
        }
        return @out;
    }
    for my $e ($wl->kept_disks($name)) {
        push @out, { vm => $e->{vm}, disk => $e->{disk}, machine => 0, keep => 1, mirror => $e->{mirror}, mirrored => ($e->{mirror} ? 1 : 0),
            size_mib => HPS::Capacity::size_mib(defined $e->{grown_to} ? $e->{grown_to} : $e->{size}),
            legs => [ map { +{ host => $_->{host}, mac => eval { $wl->_mac($_->{host}) }, dataset => $_->{dataset} } } @{ $e->{legs} // [] } ] };
    }
    return @out;
}

sub _disk ($wl, $name, $vm, $disk) {
    my @d = _disks($wl, $name);
    my ($d) = grep { $_->{vm} eq $vm && $_->{disk} eq $disk } @d;
    _fail('notfound', "workload '$name' has no disk '$disk' of machine '$vm' with a volume to snapshot"
        . (@d ? ' (it has: ' . join(', ', map { "$_->{vm}/$_->{disk}" } @d) . ')' : '')) unless $d;
    return $d;
}

sub _call ($wl, $mac, $script, $args) {
    return { rc => 1, stdout => '', stderr => "the host is not in the registry\n" } unless defined $mac;
    my $r = eval { $wl->{runner}->call(mac => $mac, script => $script, args => $args, input => undef) };
    return ref $r eq 'HASH' ? $r : { rc => 1, stdout => '', stderr => "no answer from the host\n" };
}

sub _last ($t) { my ($l) = reverse grep { length } split /\n/, ($t // ''); return $l // '' }

# _ask_compute($wl, $d, $name): the compute host says the guest is shut off (or not defined) and the disk's mirror is not assembled, with no session.
sub _ask_compute ($wl, $d, $name) {
    my ($mac, $host) = ($d->{mac}, $d->{compute} // 'the compute host');
    my $r = _call($wl, $mac, 'vm-status', [ $d->{vm} ]);
    my ($rc, $out, $err) = ($r->{rc} // 1, $r->{stdout} // '', $r->{stderr} // '');
    if ($rc == 0) {
        my ($st) = $out =~ /^VM \Q$d->{vm}\E (.+?)\s*$/m;
        _refuse("$host did not say what state VM $d->{vm} is in; nothing was changed") unless defined $st;
        _refuse("$host says VM $d->{vm} is '$st', not shut off: a disk is snapshotted and rolled back only while its machine is stopped (no guest quiesce exists); nothing was changed") unless $st eq 'shut off';
    }
    elsif (!($rc == 4 && $err =~ /\Q$d->{vm}\E is not defined/)) {
        _refuse("$host did not answer vm-status $d->{vm} usably (exit $rc: " . _last($err) . "), so it is not known that the guest is shut off; nothing was changed");
    }
    return unless $d->{mirrored};
    $r = _call($wl, $mac, 'mirror-status', [ $d->{mirror} ]);
    ($rc, $out, $err) = ($r->{rc} // 1, $r->{stdout} // '', $r->{stderr} // '');
    if ($rc == 0) {
        my ($st) = $out =~ /^MIRROR \Q$d->{mirror}\E (\S+)\s*$/m;
        _refuse("$host says mirror $d->{mirror} is " . ($st // 'in an unknown state') . ', not absent: it still holds the disk; nothing was changed') unless defined $st && $st eq 'absent';
        _refuse("$host still has an iSCSI session for a leg of mirror $d->{mirror}; nothing was changed") if $out =~ /^LEGSTATE \S+ session=logged-in\b/m;
    }
    elsif (!($rc == 3 && $err =~ /is not a mirror on this node/)) {
        _refuse("$host did not answer mirror-status $d->{mirror} usably (exit $rc: " . _last($err) . "); nothing was changed");
    }
    return;
}

# _legs_list($wl, $leg): ({name => {used, creation}}, [names in order], undef, volsize) of one leg, or (undef, undef, why).
sub _leg_list ($wl, $leg) {
    my $r = _call($wl, $leg->{mac}, 'storage-zvol-snapshot', [ 'list', $leg->{dataset} ]);
    return (undef, undef, "storage-zvol-snapshot list exited " . ($r->{rc} // '?') . ': ' . _last($r->{stderr})) if ($r->{rc} // 1) != 0;
    my (%s, @order);
    for my $l (split /\n/, $r->{stdout} // '') {
        next unless $l =~ /^SNAP (\S+) used=([0-9]+) referenced=[0-9]+ creation=([0-9]+)\s*$/;
        $s{$1} = { used => $2 + 0, creation => $3 + 0 };
        push @order, $1;
    }
    return (\%s, \@order, undef);
}

sub _mib_up ($bytes) { return int(($bytes + 1048575) / 1048576) }

sub _refresh_held ($wl, $name, $e, $per_leg) {
    my $sum = 0;
    for my $l (@{ $e->{legs} }) { my $u = $per_leg->{"$l->{host} $l->{dataset}"}; $l->{used_bytes} = $u if defined $u; $sum += $l->{used_bytes} // 0 }
    $e->{held_mib} = _mib_up($sum);
    return;
}

sub _check_tenant ($wl, $name, %a) {
    return unless defined $a{as_tenant};
    my $t = _tenant($wl, $name);
    _fail('notfound', "no workload '$name'") unless defined $t && $t eq $a{as_tenant};
    return;
}

# _known($wl, $name): not found unless the workload has a definition, a kept disk or a snapshot record.
sub _known ($wl, $name) {
    return if eval { $wl->load($name); 1 } || $wl->kept_record($name) || record($wl, $name);
    _fail('notfound', "no workload '$name'");
}

sub _checked_names ($wl, $name, $vm, $disk, $snap) {
    $wl->definition_path($name);    # the name check
    for my $n (grep { defined } $vm, $disk, $snap) { _fail('usage', "'$n' is not a name (lower case letters, digits and hyphens, a letter first, at most 32)") unless $n =~ $NAME_RE }
    return;
}

#--- take ------------------------------------------------------------------------------------

# take($wl, $name, $vm, $disk, $snap, dry_run => 0|1, as_tenant => T): {workload, vm, disk, snapshot, legs, plan => [text], notes, dry_run, state}.
sub take ($wl, $name, $vm, $disk, $snap, %a) {
    _checked_names($wl, $name, $vm, $disk, $snap);
    _check_tenant($wl, $name, %a);
    my @locks = $a{dry_run} ? () : ($wl->_workload_lock($name));
    my $rec = $wl->record($name);
    _known($wl, $name) unless $rec;
    _refuse("workload '$name' has no machine: a snapshot is taken of a stopped machine's disk, and a kept disk with no machine is not attached to one (create the workload, stop it, then snapshot)")
        unless $rec;
    $wl->_need_record($name, 'snapshot');
    my $rv = $rec->{vms}{$vm};
    _fail('notfound', "workload '$name' has no machine '$vm'") unless ref $rv eq 'HASH';
    my $state = $rv->{state} // '?';
    _refuse("machine $vm is $state: a disk is snapshotted only while its machine is stopped, because no guest quiesce exists and a snapshot of a disk the guest is writing is not a consistent copy. Stop it, snapshot it, start it")
        unless $state eq 'stopped';
    my $d = _disk($wl, $name, $vm, $disk);
    _refuse("snapshot '$snap' of $vm/$disk exists already") if grep { $_ eq $snap } names_of($wl, $name, $vm, $disk);
    my $tenant = _tenant($wl, $name);
    my @notes = HPS::Capacity::guard_snapshot($wl, $name, $tenant);
    _ask_compute($wl, $d, $name);
    my @plan = map { "[$_->{host}] storage-zvol-snapshot take $_->{dataset} $snap" } @{ $d->{legs} };
    push @plan, 'if a later leg fails, the legs already taken are destroyed again (storage-zvol-snapshot destroy); if one of those fails the snapshot is marked partial and unusable';
    my $out = { workload => $name, vm => $vm, disk => $disk, snapshot => $snap, dry_run => $a{dry_run} ? 1 : 0, plan => \@plan, notes => \@notes,
        legs => [ map { +{ host => $_->{host}, dataset => $_->{dataset} } } @{ $d->{legs} } ], state => 'planned' };
    return $out if $a{dry_run};
    my $entry = { name => $snap, vm => $vm, disk => $disk, size_mib => $d->{size_mib}, taken_at => $wl->_stamp, by => $wl->{by}, state => 'partial', held_mib => 0,
        note => 'being taken', legs => [ map { +{ host => $_->{host}, dataset => $_->{dataset}, state => 'planned' } } @{ $d->{legs} } ] };
    _save($wl, $name, $entry);
    my @done;
    for my $i (0 .. $#{ $d->{legs} }) {
        my $l = $d->{legs}[$i];
        my $r = _call($wl, $l->{mac}, 'storage-zvol-snapshot', [ 'take', $l->{dataset}, $snap ]);
        if (($r->{rc} // 1) == 0) { push @done, $i; $entry->{legs}[$i]{state} = 'taken'; next }
        my $why = "storage-zvol-snapshot take on $l->{host} exited " . ($r->{rc} // '?') . ': ' . _last($r->{stderr});
        my @stuck;
        for my $j (reverse @done) {
            my $u = _call($wl, $d->{legs}[$j]{mac}, 'storage-zvol-snapshot', [ 'destroy', $d->{legs}[$j]{dataset}, $snap ]);
            if (($u->{rc} // 1) == 0) { $entry->{legs}[$j]{state} = 'rolled-back' } else { push @stuck, $j }
        }
        if (!@stuck) {
            _drop($wl, $name, $vm, $disk, $snap);
            $wl->_event('warning', $name, 'failed', "snapshot $snap of $vm/$disk failed: $why; rolled back");
            _fail(($r->{rc} // 1) == 3 ? 'refused' : 'failed', "snapshot $snap of $vm/$disk: $why. The leg(s) already taken (" . (join(', ', map { $d->{legs}[$_]{host} } @done) || 'none')
                . ') were destroyed again: the snapshot is rolled back and nothing is left of it');
        }
        $entry->{state} = 'partial';
        $entry->{note} = "leg $l->{host} failed ($why); " . join(', ', map { $d->{legs}[$_]{host} } @stuck) . ' could not be rolled back';
        _save($wl, $name, $entry);
        $wl->_event('warning', $name, 'failed', "snapshot $snap of $vm/$disk: $entry->{note}");
        _fail('failed', "snapshot $snap of $vm/$disk: $why, and the snapshot already taken on " . join(', ', map { $d->{legs}[$_]{host} } @stuck)
            . ' could not be destroyed again. The snapshot is marked partial and is unusable (put-back refuses it); snapshot-delete ' . "$name $vm $disk $snap removes what exists of it");
    }
    $entry->{state} = 'complete';
    delete $entry->{note};
    # what the legs hold now (nothing yet: a snapshot of an unchanged volume), read once; a failed read keeps zero
    my %used;
    for my $l (@{ $d->{legs} }) { my ($s) = _leg_list($wl, $l); $used{"$l->{host} $l->{dataset}"} = $s->{$snap}{used} if $s && $s->{$snap} }
    _refresh_held($wl, $name, $entry, \%used);
    _save($wl, $name, $entry);
    $wl->_event('notice', $name, 'done', "snapshot $snap of $vm/$disk ok by $wl->{by}");
    $out->{state} = 'complete';
    return $out;
}

#--- list ------------------------------------------------------------------------------------

# list($wl, $name, vm =>, disk =>, probe => 1|0, as_tenant => T): {workload, snapshots => [{vm, disk, name, state, taken_at, by, held_mib, legs => [{host, used_bytes, present}]}], unrecorded => [{vm, disk, name, host}], held_mib, notes}
# Reads the nodes (read-only) and records what each snapshot holds; --no-probe reads only the record.
sub list ($wl, $name, %a) {
    $wl->definition_path($name);
    _check_tenant($wl, $name, %a);
    my $probe = exists $a{probe} ? $a{probe} : 1;
    my (@rows, @unrec, @notes);
    my @disks = grep { (!defined $a{vm} || $_->{vm} eq $a{vm}) && (!defined $a{disk} || $_->{disk} eq $a{disk}) } eval { _disks($wl, $name) };
    my %seen_disk = map { ("$_->{vm}/$_->{disk}" => 1) } @disks;
    for my $e (grep { !$seen_disk{"$_->{vm}/$_->{disk}"} } entries($wl, $name, vm => $a{vm}, disk => $a{disk})) {
        push @notes, "snapshot $e->{name} of $e->{vm}/$e->{disk} is recorded but the disk is not known to the workload any more";
    }
    for my $d (@disks) {
        my @e = entries($wl, $name, vm => $d->{vm}, disk => $d->{disk});
        my (%per_leg, %node);
        if ($probe) {
            for my $l (@{ $d->{legs} }) {
                my ($s, undef, $why) = _leg_list($wl, $l);
                if ($s) { $node{"$l->{host} $l->{dataset}"} = $s; $per_leg{"$l->{host} $l->{dataset}"} = 1 }
                else { $node{"$l->{host} $l->{dataset}"} = undef; push @notes, "leg $l->{host} of $d->{vm}/$d->{disk}: $why" }
            }
        }
        my %rec = map { ($_->{name} => 1) } @e;
        for my $e (@e) {
            my %used;
            my @legs;
            for my $l (@{ $e->{legs} }) {
                my $k = "$l->{host} $l->{dataset}";
                my $s = $node{$k};
                my $present = !$probe ? undef : !defined $s ? undef : $s->{ $e->{name} } ? 1 : 0;
                $used{$k} = $s->{ $e->{name} }{used} if $present;
                push @legs, { host => $l->{host}, used_bytes => (defined $used{$k} ? $used{$k} : $l->{used_bytes}), present => $present };
            }
            if ($probe && %used && !$a{no_record}) { _refresh_held($wl, $name, $e, \%used); _save($wl, $name, $e) }
            push @rows, { vm => $e->{vm}, disk => $e->{disk}, name => $e->{name}, state => $e->{state}, taken_at => $e->{taken_at}, by => $e->{by},
                size_mib => $e->{size_mib}, held_mib => $e->{held_mib} // 0, legs => \@legs, (defined $e->{note} ? (note => $e->{note}) : ()) };
        }
        if ($probe) {
            for my $l (@{ $d->{legs} }) {
                my $s = $node{"$l->{host} $l->{dataset}"} or next;
                push @unrec, { vm => $d->{vm}, disk => $d->{disk}, name => $_, host => $l->{host}, used_bytes => $s->{$_}{used} } for grep { !$rec{$_} } sort keys %$s;
            }
        }
    }
    return { workload => $name, snapshots => \@rows, unrecorded => \@unrec, held_mib => held_mib($wl, $name), probed => $probe ? 1 : 0, notes => \@notes };
}

#--- delete ----------------------------------------------------------------------------------

# delete($wl, $name, $vm, $disk, $snap, dry_run =>, as_tenant =>): every leg's snapshot destroyed (a leg that has none is a no-op), then the record entry.
sub delete_snapshot ($wl, $name, $vm, $disk, $snap, %a) {
    _checked_names($wl, $name, $vm, $disk, $snap);
    _check_tenant($wl, $name, %a);
    my @locks = $a{dry_run} ? () : ($wl->_workload_lock($name));
    my ($e) = grep { $_->{name} eq $snap } entries($wl, $name, vm => $vm, disk => $disk);
    _fail('notfound', "workload '$name' has no recorded snapshot '$snap' of $vm/$disk" . (names_of($wl, $name, $vm, $disk) ? ' (it has: ' . join(', ', names_of($wl, $name, $vm, $disk)) . ')' : ' (it has none)')) unless $e;
    my $rec = $wl->record($name);
    my $mark = ref $rec eq 'HASH' ? $rec->{putback_pending} : undef;
    _refuse("a put-back to snapshot '$snap' of $vm/$disk is part way: finish it (run put-back again) before deleting that snapshot") if ref $mark eq 'HASH' && $mark->{vm} eq $vm && $mark->{disk} eq $disk && $mark->{snapshot} eq $snap;
    my @plan = map { "[$_->{host}] storage-zvol-snapshot destroy $_->{dataset} $snap" } @{ $e->{legs} };
    my $out = { workload => $name, vm => $vm, disk => $disk, snapshot => $snap, dry_run => $a{dry_run} ? 1 : 0, plan => \@plan, notes => [ "deleting a snapshot cannot be undone; the disk itself and its other snapshots are not touched" ] };
    return $out if $a{dry_run};
    my @bad;
    for my $l (@{ $e->{legs} }) {
        my $mac = eval { $wl->_mac($l->{host}) };
        my $r = _call($wl, $mac, 'storage-zvol-snapshot', [ 'destroy', $l->{dataset}, $snap ]);
        push @bad, "$l->{host}: " . _last($r->{stderr}) if ($r->{rc} // 1) != 0;
    }
    _fail('failed', "snapshot-delete $snap of $vm/$disk: " . join('; ', @bad) . '. The record keeps the snapshot (marked partial); run the same command again when the host answers') if @bad && do { $e->{state} = 'partial'; $e->{note} = 'a delete was part way'; _save($wl, $name, $e); 1 };
    _drop($wl, $name, $vm, $disk, $snap);
    $wl->_event('notice', $name, 'done', "snapshot-delete $snap of $vm/$disk ok by $wl->{by}");
    return $out;
}

#--- put back --------------------------------------------------------------------------------

# putback($wl, $name, $vm, $disk, $snap, destroy_later =>, dry_run =>, as_tenant =>): the disk rolled back to the snapshot.
sub putback ($wl, $name, $vm, $disk, $snap, %a) {
    _checked_names($wl, $name, $vm, $disk, $snap);
    _check_tenant($wl, $name, %a);
    my @locks = $a{dry_run} ? () : ($wl->_workload_lock($name));
    my $rec = $wl->record($name);
    _known($wl, $name) unless $rec;
    _refuse("workload '$name' has no machine: a disk is put back while its machine is stopped (create the workload, stop it, then put back)") unless $rec;
    my $mark = $rec->{putback_pending};
    if (ref $mark eq 'HASH') {
        _refuse("a put-back of $mark->{vm}/$mark->{disk} to '$mark->{snapshot}' is part way; finish it first: put-back $name $mark->{vm} $mark->{disk} $mark->{snapshot}")
            unless $mark->{vm} eq $vm && $mark->{disk} eq $disk && $mark->{snapshot} eq $snap;
    }
    else { $wl->_need_record($name, 'put-back') }
    my $rv = $rec->{vms}{$vm};
    _fail('notfound', "workload '$name' has no machine '$vm'") unless ref $rv eq 'HASH';
    _refuse("machine $vm is " . ($rv->{state} // '?') . ': a disk is put back only while its machine is stopped; stop it first (the guest holds the disk and its cache, and a rolled-back disk under a running guest is corrupt). Nothing was changed')
        unless ($rv->{state} // '') eq 'stopped';
    my $d = _disk($wl, $name, $vm, $disk);
    my ($e) = grep { $_->{name} eq $snap } entries($wl, $name, vm => $vm, disk => $disk);
    _fail('notfound', "workload '$name' has no recorded snapshot '$snap' of $vm/$disk" . (names_of($wl, $name, $vm, $disk) ? ' (it has: ' . join(', ', names_of($wl, $name, $vm, $disk)) . ')' : ' (it has none)')) unless $e;
    _refuse("snapshot '$snap' of $vm/$disk is partial" . (defined $e->{note} ? " ($e->{note})" : '') . ' and unusable: it was not taken on every leg. Delete it with snapshot-delete and take it again')
        unless ($e->{state} // '') eq 'complete';
    _refuse("disk $vm/$disk is " . _txt($d->{size_mib}) . " now and was " . _txt($e->{size_mib}) . " when '$snap' was taken: a roll back would shrink it (a zvol is never shrunk by HPS). Delete the snapshot, or keep the disk as it is")
        if defined $e->{size_mib} && $d->{size_mib} != $e->{size_mib};
    _ask_compute($wl, $d, $name);
    # read-only: every leg has the snapshot, and which snapshots are later than it (recorded or not)
    my (@lists, @later);
    for my $l (@{ $d->{legs} }) {
        my ($s, $order, $why) = _leg_list($wl, $l);
        _refuse("cannot read the snapshots of leg $l->{host}: $why; a put-back needs every leg to answer. Nothing was changed") unless $s;
        _refuse("leg $l->{host} has no snapshot '$snap' of $vm/$disk (it was destroyed on the host); put-back cannot restore the disk from the other leg alone. Nothing was changed") unless $s->{$snap};
        my $seen = 0;
        for my $n (@$order) { if ($seen) { push @later, $n unless grep { $_ eq $n } @later } $seen = 1 if $n eq $snap }
        push @lists, $s;
    }
    my %recorded = map { ($_ => 1) } names_of($wl, $name, $vm, $disk);
    if (@later && !$a{destroy_later}) {
        _refuse("a put-back to '$snap' would destroy the later snapshot(s) " . join(', ', map { $recorded{$_} ? $_ : "$_ (not in the record)" } @later)
            . " of $vm/$disk (ZFS destroys them when it rolls back past them). Delete them yourself, or say so: put-back $name $vm $disk $snap --destroy-later. Nothing was changed");
    }
    my @plan = map { "[$_->{host}] storage-zvol-rollback $_->{dataset} $snap" . (@later ? ' --destroy-later' : '') } @{ $d->{legs} };
    push @plan, "destroys the later snapshot(s): " . join(', ', @later) if @later;
    push @plan, "mark the record putback_pending until every leg is rolled back; the machine does not start meanwhile";
    my @notes = ("everything written to $vm/$disk since '$snap' is lost; this cannot be undone");
    my $out = { workload => $name, vm => $vm, disk => $disk, snapshot => $snap, dry_run => $a{dry_run} ? 1 : 0, plan => \@plan, notes => \@notes, destroyed_later => [@later] };
    return $out if $a{dry_run};
    $wl->_rec_update($name, sub ($r) { $r->{putback_pending} = { vm => $vm, disk => $disk, snapshot => $snap, at => $wl->_stamp, by => $wl->{by}, (@later ? (destroy_later => JSON::PP::true) : ()) } });
    my @rolled;
    for my $l (@{ $d->{legs} }) {
        my $r = _call($wl, $l->{mac}, 'storage-zvol-rollback', [ $l->{dataset}, $snap, (@later ? ('--destroy-later') : ()) ]);
        if (($r->{rc} // 1) != 0) {
            my $why = _last($r->{stderr});
            $wl->_event('warning', $name, 'failed', "put-back $snap of $vm/$disk: leg $l->{host} failed: $why");
            _fail('failed', "put-back $snap of $vm/$disk: leg $l->{host} failed ($why). " . (@rolled ? 'Rolled back already: ' . join(', ', @rolled) . '. ' : 'No leg was rolled back. ')
                . "The record is marked putback_pending and the machine does not start until it is finished: run put-back $name $vm $disk $snap" . (@later ? ' --destroy-later' : '') . ' again');
        }
        push @rolled, $l->{host};
    }
    $wl->_rec_update($name, sub ($r) { delete $r->{putback_pending} });
    for my $n (@later) { _drop($wl, $name, $vm, $disk, $n) if $recorded{$n} }
    $wl->_event('notice', $name, 'done', "put-back $snap of $vm/$disk ok by $wl->{by}");
    return $out;
}

#--- text ------------------------------------------------------------------------------------

sub _txt ($mib) { return !defined $mib ? '?' : $mib >= 1024 && $mib % 1024 == 0 ? ($mib / 1024) . 'G' : "${mib}M" }

sub _bytes ($b) { return !defined $b ? '?' : $b >= 1073741824 ? sprintf('%.1fG', $b / 1073741824) : $b >= 1048576 ? sprintf('%.1fM', $b / 1048576) : $b >= 1024 ? sprintf('%.1fK', $b / 1024) : "${b}B" }

sub render_change ($r, $verb) {
    my $t = ($r->{dry_run} ? 'Dry run: ' : '') . "$verb $r->{workload} $r->{vm} $r->{disk} $r->{snapshot}\n";
    $t .= "  - $_\n" for @{ $r->{plan} };
    $t .= "  note: $_\n" for @{ $r->{notes} // [] };
    $t .= "  nothing is changed\n" if $r->{dry_run};
    return $t;
}

sub render_list ($r, %a) {
    my @h =(qw(MACHINE DISK SNAPSHOT STATE TAKEN HOLDS), ($a{tenant} ? () : 'LEGS'));
    my @rows = map { my $s = $_; [ $s->{vm}, $s->{disk}, $s->{name}, $s->{state}, $s->{taken_at} // '-', _txt($s->{held_mib}),
        ($a{tenant} ? () : join('; ', map { $_->{host} . ': ' . _bytes($_->{used_bytes}) . (defined $_->{present} && !$_->{present} ? ' (gone from the host)' : '') } @{ $s->{legs} })) ] } @{ $r->{snapshots} };
    my $t = '';
    if (@rows) {
        my @w = map { my $c = $_; (sort { $b <=> $a } map { length $_->[$c] } \@h, @rows)[0] } 0 .. $#h;
        my $line = sub ($x) { return join('  ', map { sprintf('%-*s', $w[$_], $x->[$_]) } 0 .. $#h) =~ s/\s+\z//r . "\n" };
        $t .= $line->(\@h) . join('', map { $line->($_) } @rows);
    }
    else { $t .= "no snapshots\n" }
    $t .= "  not in the record (taken by hand on a host): $_->{vm}/$_->{disk} \@$_->{name}" . ($a{tenant} ? '' : " on $_->{host}") . "\n" for @{ $r->{unrecorded} };
    $t .= "  counted against the allocation: " . _txt($r->{held_mib}) . " (the space the snapshots hold, every copy; read from the nodes " . ($r->{probed} ? 'now' : 'at the last read') . ")\n" if @rows;
    $t .= "  note: $_\n" for @{ $r->{notes} // [] };
    return $t;
}

# scrub($wl, $name, $text): the text of a refusal with what a tenant is not told taken out: the names of the hosts the workload's disks sit on or run
# on, the node's own words after "exit N:", and the names of volumes.
sub scrub ($wl, $name, $text) {
    my %h;
    for my $d (eval { _disks($wl, $name) }) {
        $h{$_} = 1 for grep { defined } $d->{compute}, map { $_->{host} } @{ $d->{legs} };
    }
    $text =~ s{\(exit \d+: [^)]*\)}{(the host did not answer usably)}g;
    $text =~ s{\S*/enc/vm/\S+}{a volume}g;
    $text =~ s{\b\Q$_\E\b}{a host}g for sort { length $b <=> length $a } keys %h;
    return $text;
}

# for_tenant(\%list): no host names.
sub for_tenant ($r) {
    return { %$r, snapshots => [ map { my %s = %$_; delete $s{note}; +{ %s, legs => [ map { +{ present => $_->{present} } } @{ $_->{legs} } ] } } @{ $r->{snapshots} } ],
        unrecorded => [ map { +{ vm => $_->{vm}, disk => $_->{disk}, name => $_->{name} } } @{ $r->{unrecorded} } ], notes => [] };
}

1;
