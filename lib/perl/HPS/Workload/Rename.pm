package HPS::Workload::Rename;
# hps-workload rename <old> <new> and hps-tenant <tenant> rename <old> <new> (docs/WORKLOADS.md "Renaming a workload").
#
# A machine that is stopped is given another name and keeps its data. Nothing is moved, copied or renamed on a storage host or a compute host: the volumes
# (the zvols, their exports, the md mirrors' legs) keep the names they were made with, and the registry says so (workloadstorage_<new>: the prefix each of the
# renamed workload's machines has its volumes under). What follows the name is registry: the stored definition, the record, the record of what is kept, the
# DHCP reservations and DNS names, and the shut-off libvirt domains (undefined, so that start defines them again from the record under the new name, the MACs kept).
#
# The order, every step idempotent: the nodes are asked (vm-status: each guest shut off or not defined); the prefix is claimed (workloadstorage_<new>);
# the record is marked rename_pending {to, at, by} (the old record is the workload while it is there); the new record (marked renamed_from), the new kept
# record, the new reservations and the new definition are written; the old domains are undefined; the old record is removed (the commit: the new record is the
# workload from here); the old kept record, reservations, mapping and definition are removed; the mark is cleared and the DNS names are published again.
# rename <old> <new> run again finishes it. rename <new> <old> (the names the other way round) backs it out while the old record is still there.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();
use HPS::Capacity ();
use HPS::Workload::Net ();
use HPS::Workload::List ();

my $NAME_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;
my $J = JSON::PP->new->canonical->pretty;

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }
sub _key ($k, $n) { return "${k}_$n" }

sub _get ($wl, $key) {
    my $reg = $wl->{registry};
    my $c = $wl->_cluster;
    return $reg->cluster_exists($c, $key) ? $reg->cluster_get_json($c, $key) : undef;
}
sub _has ($wl, $key) { return $wl->{registry}->cluster_exists($wl->_cluster, $key) ? 1 : 0 }
sub _put ($wl, $key, $v) { $wl->{registry}->cluster_set($wl->_cluster, $key, $v); return }
sub _del ($wl, $key) { $wl->{registry}->cluster_unset($wl->_cluster, $key) if _has($wl, $key); return }

# The name a VM has after the rename: the old workload name replaced by the new at its start (a VM named like the workload, or <workload>-<rest>); a VM
# that does not carry the workload's name keeps its own, but only in a workload of one machine (several machines must all carry it).
sub _vm_map ($old, $new, $vms) {
    my (%m, @nofollow);
    for my $v (@$vms) {
        if ($v eq $old) { $m{$v} = $new }
        elsif ($v =~ /\A\Q$old\E-(.+)\z/s) { $m{$v} = "$new-$1" }
        else { push @nofollow, $v; $m{$v} = $v }
    }
    _fail('refused', "workload '$old' has several machines and " . join(', ', map {"'$_'"} @nofollow) . ' does not carry the workload name: the machines of a workload that is renamed '
        . 'are named after it (the workload name, or the name and a hyphen first), so none of them is guessed. Nothing was changed')
        if @nofollow && @$vms > 1;
    return \%m;
}

sub _sub_md ($s, $o, $n) { return defined $s && $s =~ s{\A/dev/md/\Q$o\E-}{/dev/md/$n-} ? $s : $s }
sub _sub_mirror ($s, $o, $n) { return defined $s && $s =~ s{\A\Q$o\E-}{$n-} ? $s : $s }

# _xform_record($rec, \%vm, $new): the record of the workload under its new name: the machines' entries, the md devices, the mirrors of the iSCSI legs and
# the recorded vm-define arguments carry the new machine names; the leg specs and datasets (the volumes) are as they were.
sub _xform_record ($rec, $vm, $from, $at, $by) {
    my $r = JSON::PP->new->canonical->decode(JSON::PP->new->canonical->encode($rec));
    my %v;
    for my $o (keys %{ $r->{vms} // {} }) {
        my $n = $vm->{$o} // $o;
        my $e = $r->{vms}{$o};
        if (ref $e->{disks} eq 'HASH') {
            for my $d (values %{ $e->{disks} }) {
                $d->{md} = _sub_md($d->{md}, $o, $n) if defined $d->{md};
                $_->{mirror} = _sub_mirror($_->{mirror}, $o, $n) for grep { ref $_ eq 'HASH' } @{ $d->{remote} // [] };
            }
        }
        if (ref $e->{define} eq 'ARRAY') {
            $e->{define} = [ map { my $a = "$_"; $a eq $o ? $n : _sub_md($a, $o, $n) } @{ $e->{define} } ];
        }
        $v{$n} = $e;
    }
    $r->{vms} = \%v;
    $r->{renamed_from} = { workload => $from, at => $at, by => $by, pending => JSON::PP::true };
    return $r;
}

sub _xform_kept ($kept, $vm, $new) {
    my $k = JSON::PP->new->canonical->decode(JSON::PP->new->canonical->encode($kept));
    $k->{workload} = $new;
    for my $e (@{ $k->{disks} // [] }) {
        my $o = $e->{vm};
        my $n = $vm->{$o} // $o;
        $e->{vm} = $n;
        $e->{mirror} = _sub_mirror($e->{mirror}, $o, $n) if defined $e->{mirror};
        $e->{device} = _sub_md($e->{device}, $o, $n) if defined $e->{device};
    }
    return $k;
}

# the snapshots (HPS::Workload::Snapshot) follow the workload and the machines' names; the datasets they name keep theirs (workloadstorage_<new> claims the prefix)
sub _xform_snap ($snap, $vm, $new) {
    my $k = JSON::PP->new->canonical->decode(JSON::PP->new->canonical->encode($snap));
    $k->{workload} = $new;
    $_->{vm} = $vm->{ $_->{vm} } // $_->{vm} for @{ $k->{snapshots} // [] };
    return $k;
}

sub _xform_resv ($resv, $vm) { return { map { ($vm->{$_} // $_) => $resv->{$_} } keys %$resv } }

# _plan($wl, $old, $new): where a rename of these two names stands. The arguments are the names of the workload and of the name it is to have;
# 'back-out' is the call with them the other way round (the first argument is the half-made new record, the second the workload that is marked).
sub _plan ($wl, $old, $new) {
    my ($rec, $nrec) = ($wl->record($old), $wl->record($new));
    my $pending = sub ($r, $from) { ref $r eq 'HASH' && ref $r->{renamed_from} eq 'HASH' && $r->{renamed_from}{pending} && $r->{renamed_from}{workload} eq $from };
    return { phase => 'after-commit', rec => $nrec } if !$rec && $pending->($nrec, $old);
    return { phase => 'back-out', mark => $nrec->{rename_pending} } if $pending->($rec, $new) && ref $nrec eq 'HASH' && ref $nrec->{rename_pending} eq 'HASH';
    return { phase => 'begin', rec => $rec, mark => (ref $rec eq 'HASH' ? $rec->{rename_pending} : undef) };
}

# rename($wl, $old, $new, dry_run => 0|1, as_tenant => T): {from, to, vms => {old => new}, steps => [text], dry_run, phase}. Dies (refused) with nothing changed.
sub rename ($wl, $old, $new, %a) {
    for my $n ($old, $new) { _fail('usage', "'$n' is not a workload name (lower case letters, digits and hyphens, a letter first, at most 32)") unless defined $n && $n =~ $NAME_RE }
    _fail('usage', 'rename needs two different names') if $old eq $new;
    $wl->definition_path($_) for ($old, $new);    # the name checks
    my $dry = $a{dry_run} ? 1 : 0;
    # both names are locked, in name order: another verb on either waits
    my @locks = $dry ? () : map { $wl->_workload_lock($_) } sort ($old, $new);
    my $reg = $wl->{registry};
    my $plan = _plan($wl, $old, $new);
    my $phase = $plan->{phase};
    my $at = $wl->_stamp;
    my $out = { from => $old, to => $new, dry_run => $dry, phase => $phase, steps => [] };
    my $push = sub ($t) { push @{ $out->{steps} }, $t };

    if ($phase eq 'back-out') {
        _fail('refused', "rename: '$old' is the half-made new name of workload '$new'; rename it back only while '$new' is marked rename_pending") unless ref $plan->{mark} eq 'HASH' && $plan->{mark}{to} eq $old;
        $push->("remove the half-made records of '$old' (record, record of what is kept, reservations, definition, volume prefix) and clear the mark of '$new'");
        $push->("nothing on any node is changed: the shut-off guests of '$new' that were undefined are defined again from the record at their next start");
        $out->{vms} = {};
        return $out if $dry;
        # the volume prefix of the new name is removed only when the old name did not have it too (it is the new name's own)
        _del($wl, _key('workload', $old));
        _del($wl, _key('workloadkept', $old));
        _del($wl, _key('workloadsnap', $old));
        _del($wl, _key('workloadnet', $old));
        _del($wl, _key('workloadstorage', $old));
        unlink $wl->definition_path($old) if -f $wl->definition_path($old);
        $wl->_rec_update($new, sub ($r) { delete $r->{rename_pending} });
        push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($wl) });
        $wl->_event('notice', $new, 'done', "rename $old back to $new: backed out by $wl->{by}");
        return $out;
    }

    my ($orec, $oldef_text, $olddef);
    if ($phase eq 'after-commit') {
        $orec = undef;
    }
    else {
        $orec = $plan->{rec} or _fail('notfound', "workload '$old' has no machine: rename is for a machine that has been created (a definition with no machine is changed with define --replace)");
        if (ref $plan->{mark} eq 'HASH' && $plan->{mark}{to} ne $new) {
            _fail('refused', "workload '$old' is part way through being renamed to '$plan->{mark}{to}': run rename $old $plan->{mark}{to} to finish it, or rename $plan->{mark}{to} $old to put it back");
        }
    }

    # the commit has happened: what is left is the removal of the old keys and the clearing of the mark
    if ($phase eq 'after-commit') {
        $push->("remove what is left of '$old': the record of what is kept, the reservations, the volume prefix claim, the definition");
        return $out if $dry;
        _finish($wl, $old, $new);
        $out->{vms} = {};
        push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($wl) });
        $wl->_event('notice', $new, 'done', "rename $old to $new finished by $wl->{by}");
        return $out;
    }

    # --- the checks: refusals with nothing changed
    $wl->_need_record($old, 'rename') unless ref $plan->{mark} eq 'HASH';
    my @bad = grep { ($_->{state} // '') !~ /\A(?:stopped|defined)\z/ } values %{ $orec->{vms} // {} };
    _fail('refused', "workload '$old' is not stopped: a workload is renamed while every machine of it is stopped (or created and never started): its libvirt domain, its md array name and the "
        . 'names its DHCP reservation and DNS names carry are those of the machine, and a guest that runs holds them. Stop it, rename it, start it') if @bad;
    _fail('refused', "workload '$old' is part way through a create or a destroy") if ($orec->{state} // '') eq 'creating' || $orec->{destroy_pending};
    if (!ref $plan->{mark}) {
        my $c = $wl->_cluster;
        my @taken = (
            (_has($wl, _key('workload', $new)) ? 'a workload record' : ()),
            (-e $wl->definition_path($new) || -l $wl->definition_path($new) ? 'a stored definition' : ()),
            (_has($wl, _key('workloadkept', $new)) ? 'kept disks' : ()),
            (_has($wl, _key('workloadsnap', $new)) ? 'snapshots' : ()),
            (_has($wl, _key('workloadnet', $new)) ? 'DHCP reservations' : ()),
            (_has($wl, _key('workloadstorage', $new)) ? 'volumes under a renamed workload\'s names' : ()));
        _fail('refused', $a{as_tenant} ? "the name '$new' is not available" : "the name '$new' is not available: it has " . join(' and ', @taken) . '. Nothing was changed') if @taken;
    }
    my $olddef_raw = eval { $wl->show_definition($old) };
    _fail('refused', "workload '$old' has no stored definition to rename (it is read from workloads/$old.json)") unless defined $olddef_raw;
    my $def = JSON::PP->new->utf8->decode($olddef_raw);
    _fail('refused', "workload '$old' is not of tenant $a{as_tenant}") if defined $a{as_tenant} && (HPS::Workload::tenant_of($def) // '') ne $a{as_tenant};
    my @vmnames = map { $_->{name} } @{ $def->{vms} };
    my $map = _vm_map($old, $new, \@vmnames);
    $out->{vms} = $map;
    # the machine names are cluster-wide: the new ones may not be another workload's or a registered host's
    require HPS::Workload::Tenant;
    # (a rename that stopped part way has passed this: its half-made definition holds the names already)
    eval { ref $plan->{mark} or HPS::Workload::Tenant::names_free($wl, $old, [ map { $map->{$_} ne $_ ? $map->{$_} : () } @vmnames ]); 1 } or do {
        my $e = $@;
        _fail('refused', 'a machine name the rename would give is not available: ' . (ref $e ? $e->message : $e) . ' Nothing was changed');
    };
    # another workload names this one in apart_from: it would name nothing
    for my $other (grep { $_ ne $old } HPS::Capacity::names($wl)) {
        my $raw = eval { HPS::Capacity::_read_json($wl, $other) } or next;
        next unless ref $raw eq 'HASH';
        _fail('refused', "another workload names '$old' in apart_from: rename it only when nothing does (define --replace that workload without it first). Nothing was changed")
            if ref $raw->{apart_from} eq 'ARRAY' && grep { $_ eq $old } @{ $raw->{apart_from} };
        _fail('refused', "another workload takes its boot from '$old' (boot_server): rename it only when nothing does (define --replace that workload first). Nothing was changed")
            if grep { ref $_ eq 'HASH' && defined $_->{boot_server} && !ref $_->{boot_server} && (split m{/}, $_->{boot_server})[0] eq $old } @{ $raw->{vms} // [] };
    }
    my $newdef = JSON::PP->new->canonical->decode(JSON::PP->new->canonical->encode($def));
    $newdef->{name} = $new;
    for my $v (@{ $newdef->{vms} }) {
        $v->{name} = $map->{ $v->{name} };
        if (defined $v->{boot_server} && !ref $v->{boot_server}) {    # a boot server that is a machine of this workload
            my ($w, $m) = split m{/}, $v->{boot_server}, 2;
            $v->{boot_server} = defined $m ? "$new/" . ($map->{$m} // $m) : $new if $w eq $old;
        }
    }
    my $text = $J->encode($newdef);
    $wl->_checked($new, $text, 'the renamed definition', strict => 1);
    # the nodes: each guest shut off, or not defined there
    my %vmdef = map { $_->{name} => $_ } @{ $def->{vms} };
    my %dom;
    for my $v (@vmnames) {
        my $mac = $wl->_mac($orec->{vms}{$v}{host} // $vmdef{$v}{compute_host});
        my $r = $wl->{runner}->call(mac => $mac, script => 'vm-status', args => [$v], input => undef);
        my $rc = $r->{rc} // 1;
        _fail('failed', "vm-status of $v exited $rc: the host did not answer, so the state of the guest is not known; nothing was changed") if $rc != 0 && $rc != 4;
        my ($st) = ($r->{stdout} // '') =~ /^VM \Q$v\E (.+?)\s*$/m;
        _fail('refused', "VM $v is '" . ($st // 'in an unknown state') . "' on its host: a workload is renamed while its guests are shut off. Nothing was changed") if $rc == 0 && ($st // '') ne 'shut off';
        $dom{$v} = { mac => $mac, defined => $rc == 0 ? 1 : 0 };
    }

    # --- the volume prefixes: what each machine's volumes are named by, before and after
    my %prefix;
    for my $v (@vmnames) {
        my $p = $wl->_storage_prefix($old, $v);
        $prefix{ $map->{$v} } = $p unless $p eq "$new-$map->{$v}";
    }
    my @steps = (
        (%prefix ? ('claim the volume names: ' . join(', ', map { "$_ keeps its volumes under $prefix{$_}-<disk>" } sort keys %prefix)) : 'the volumes are named as the new name would name them: no claim is needed'),
        "mark the record of '$old' rename_pending",
        "write the record, the record of what is kept, the reservations and the definition under '$new'",
        (grep { $dom{$_}{defined} } @vmnames) ? ('undefine the shut-off guests ' . join(', ', grep { $dom{$_}{defined} } @vmnames) . ', so that start defines them again from the record under their new names, the MACs kept') : (),
        "remove the record of '$old' (the commit), then its record of what is kept, reservations, claim and definition",
        'publish the DHCP reservations and DNS names again');
    $push->($_) for @steps;
    $push->("the volumes, exports and mirrors on the storage hosts and the compute hosts are not touched");
    return $out if $dry;

    # --- the work: the mark first; every step is repeatable
    if (%prefix) { _put($wl, _key('workloadstorage', $new), { workload => $new, from => $old, at => $at, by => $wl->{by}, vms => \%prefix }) }
    $wl->_rec_update($old, sub ($r) { $r->{rename_pending} = { to => $new, at => $at, by => $wl->{by} } }) unless ref $plan->{mark};
    my $nrec = _xform_record(do { my $c = $wl->record($old); delete $c->{rename_pending}; $c }, $map, $old, $at, $wl->{by});
    $wl->_rec_set($new, $nrec);
    my $kept = _get($wl, _key('workloadkept', $old));
    _put($wl, _key('workloadkept', $new), _xform_kept($kept, $map, $new)) if ref $kept eq 'HASH';
    my $snap = _get($wl, _key('workloadsnap', $old));
    _put($wl, _key('workloadsnap', $new), _xform_snap($snap, $map, $new)) if ref $snap eq 'HASH';
    my $resv = _get($wl, _key('workloadnet', $old));
    _put($wl, _key('workloadnet', $new), _xform_resv($resv, $map)) if ref $resv eq 'HASH';
    my $path = $wl->definition_path($new);
    $wl->_write_definition($new, $path, $text, 0);
    for my $v (grep { $dom{$_}{defined} } @vmnames) {
        my $r = $wl->{runner}->call(mac => $dom{$v}{mac}, script => 'vm-undefine', args => [$v], input => undef);
        _fail('failed', "rename $old: vm-undefine of $v exited " . ($r->{rc} // '?') . ". The record of '$old' is marked rename_pending; run rename $old $new again to finish it, or rename $new $old to put it back")
            if ($r->{rc} // 1) != 0 && ($r->{rc} // 1) != 4;
    }
    _del($wl, _key('workload', $old));    # the commit: the new record is the workload
    _finish($wl, $old, $new);
    push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($wl) });
    $wl->_event('notice', $new, 'done', "rename $old to $new ok by $wl->{by}");
    return $out;
}

# _finish($wl, $old, $new): what the commit leaves: the old records, the old definition, the mark of the new record.
sub _finish ($wl, $old, $new) {
    _del($wl, _key('workloadkept', $old));
    _del($wl, _key('workloadsnap', $old));
    _del($wl, _key('workloadnet', $old));
    _del($wl, _key('workloadstorage', $old));
    my $p = $wl->definition_path($old);
    unlink $p if -f $p && !-l $p;
    $wl->_rec_update($new, sub ($r) { delete $r->{renamed_from}{pending} if ref $r->{renamed_from} eq 'HASH' });
    return;
}

sub render ($r) {
    my $t = ($r->{dry_run} ? 'Dry run: ' : '') . "rename $r->{from} to $r->{to}" . ($r->{phase} && $r->{phase} ne 'begin' ? " ($r->{phase})" : '') . "\n";
    for my $o (sort keys %{ $r->{vms} // {} }) { $t .= "  machine $o -> $r->{vms}{$o}\n" if $r->{vms}{$o} ne $o }
    $t .= "  - $_\n" for @{ $r->{steps} };
    $t .= '  nothing is changed' . "\n" if $r->{dry_run};
    $t .= "  note: $_\n" for @{ $r->{notes} // [] };
    return $t;
}

1;
