package HPS::Workload::Migrate;
# hps-workload migrate <name> [--to <host>] [--dry-run]: warm migration of a RUNNING workload to another compute host, with a
# pause (docs/WORKLOADS.md "Migrate a running workload"; the design is docs/WORKLOADS.md and tmp/warm-migrate/DESIGN.md).
#
# An operator's verb: a tenant has none and is shown no host. A disk is open on ONE host at every moment (never assembled or
# logged in on two); the mirror stays md on the compute host under the guest; the memory is libvirt's saved state, held on a
# scratch iSCSI volume a storage host exports to one compute host after the other; every export is handed over by admitting the
# destination's initiator and then revoking the source's (iscsi-export, then iscsi-revoke), never opened to every host.
#
# THE PAUSE (the guest is off from the start of vm-state-save to the end of vm-state-restore) holds only what needs the guest off:
# the save, the stop of the mirrors on the source (and the read-only confirmation), the assembly of the mirrors on the destination,
# the define and the restore. Everything else is outside it: BEFORE the save the scratch volumes are made and exported to BOTH
# hosts, every disk leg is also admitted to the destination (an ACL entry is permission to log in, not a login: the destination logs
# in only at its mirror-assemble, after the source's mirror-stop has logged the source out) and the destination's VXLAN link is made;
# AFTER the restore the source's initiator is revoked from every leg, the source's shut-off definition is removed and the scratch
# volumes are discarded. A volume is still never open on two hosts: nothing logs in on the destination before the source's arrays
# are stopped and confirmed absent with no session.
#
# The record is marked migrate_pending {from, to, at, by, phase, scratch, paused_at}; every other verb refuses the workload
# while it is there (status and console excepted). The phases, in order:
#   begun      the mark is written; nothing has changed on a node (but the destination's bridges)
#   prepared   one scratch zvol per VM exists on a storage host and is exported to the source's AND the destination's initiator,
#              every disk leg also admits the destination, the destination's VXLAN link is up (nothing logged in there)
#   saving     the VMs are recorded `migrating` and vm-state-save is being run (the pause begins)
#   saved      every VM is saved onto its scratch volume and is off on the source
#   stopped    every mirror is stopped on the source and CONFIRMED (read-only) absent with no session
#   handed     (no longer set: the hand-over is split into the admission before the save and the revoke after the restore; a mark
#              of that phase written by an older run is still read)
#   assembled  the mirrors are assembled on the destination and the guests defined there (with their MACs)
#   restoring  vm-state-restore is being run on the destination
#   restored   the guests run on the destination: THE POINT OF NO RETURN. Only the clean-up of the source is left
# Before `restored` the memory file is intact and the disks are untouched since the save, so the source can always restore: the
# back-out is the mirror image of the way forward (stop on the destination and confirm, assemble on the source, restore, and only
# then take the destination's admission away again: the source's was never removed). A failure before `restored` backs out by itself; if that fails too the mark
# stays and `migrate <name> --to <source>` runs it again; `migrate <name>` with a mark and no --to goes forward. A restore consumes
# the saved state (vm-state-restore removes it), and nothing offers the scratch volume to a restore after `restored`.
#
# The checks (the destination, the legs, the exports) are those of HPS::Workload::Move, whose helpers are used as they are.
# One code path serves the dry run and the run: every node call goes through _do and every storage call through _st; with
# dry => 1 they append to the plan and call nothing. The read-only questions of the preflight are asked in both.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use Scalar::Util qw(blessed);
use HPS::Keysafe ();
use HPS::NodeAnswer ();
use HPS::Allocation ();
use HPS::Capacity ();
use HPS::Placement ();
use HPS::Workload ();
use HPS::Workload::Move ();
use HPS::Workload::Tenant ();

my @PHASES = qw(begun prepared saving saved stopped handed assembled restoring restored);
my %PH = map { $PHASES[$_] => $_ } 0 .. $#PHASES;
my $HOST_RE = qr/\A[A-Za-z0-9][A-Za-z0-9_.:-]*\z/;
my $FENCED = 'A host that does not answer is the fenced case (the guests of a dead host), which this verb does not handle';

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }
sub _refuse ($msg) { _fail('refused', $msg) }
sub _msg ($e) { my $m = ref $e && $e->can('message') ? $e->message : "$e"; $m =~ s/\s+\z//; return $m }
sub _last ($t) { return HPS::NodeAnswer::reason($t) }

sub phases { return @PHASES }

# migrate($wl, $name, to => HOST, dry_run => 0|1, any_host => 0|1, lock => HANDLE, cold => 0|1)
# => {name, from, to, back, dry_run, migrated, plan, registry, notes, pause_seconds}. Dies (refused) with the reason when it will not
# migrate; dies (failed or refused) at a step that stopped, saying in what state the workload is left.
sub migrate ($wl, $name, %a) {
    $wl->definition_path($name);    # the name check
    my ($wlock);
    my $r = eval {
        $wlock = $a{lock} // $wl->_workload_lock($name) unless $a{dry_run};
        _migrate($wl, $name, %a);
    };
    if (my $e = $@) {
        die $e unless blessed $e && $e->can('kind');
        my ($kind, $m) = ($e->kind, _msg($e));
        if ($kind ne 'usage') {
            my $word = $kind eq 'refused' ? 'refused' : 'failed';
            if ($a{dry_run}) { $wl->_log('notice', "migrate $name $word: $m") }
            else { $wl->_event($kind eq 'refused' ? 'notice' : 'warning', $name, $word, "migrate $name $word: $m (by $wl->{by})") }
        }
        die $e;
    }
    return $r;
}

sub _label ($wl, $mac, $fallback) { return HPS::Workload::Move::_label($wl, $mac, $fallback) }

#=== the context: everything checked before anything changes ===============================================

sub _context ($wl, $name, %a) {
    my $reg = $wl->{registry};
    my $rec = $wl->record($name) // _refuse("workload '$name' has not been created (it has no registry record): there is nothing to migrate");
    my $def = $wl->load($name);
    my (undef, $text) = $wl->_read_definition($name);
    my $raw = JSON::PP->new->utf8->decode($text);
    my $mark = ref $rec->{migrate_pending} eq 'HASH' ? $rec->{migrate_pending} : undef;
    _refuse("workload '$name' is partly destroyed (iSCSI legs pending); finish it with destroy") if $rec->{destroy_pending};
    _refuse("a move of workload '$name' is unfinished (move_pending); finish it with hps-workload move $name --to $rec->{move_pending}{to}") if ref $rec->{move_pending} eq 'HASH';
    _refuse("--to '$a{to}' is not a host name or MAC") if defined $a{to} && $a{to} !~ $HOST_RE;
    my $c = { wl => $wl, name => $name, rec => $rec, def => $def, raw => $raw, mark => $mark, dry => ($a{dry_run} ? 1 : 0), plan => [], steps => [], registry => [],
        notes => [], cold => ($a{cold} ? 1 : 0), no_backout => ($a{no_backout} ? 1 : 0), reg => $reg, a => \%a };
    my %rvm = ref $rec->{vms} eq 'HASH' ? %{ $rec->{vms} } : ();
    $c->{rvm} = \%rvm;
    my %known = map { $_->{name} => 1 } @{ $def->{vms} };
    for my $v (sort keys %rvm) { _refuse("the record of workload '$name' has a VM ($v) the definition does not; put the definition right first") unless $known{$v} }

    #--- the record: every VM running (with a mark: running or migrating)
    for my $vm (@{ $def->{vms} }) {
        my $rv = $rvm{ $vm->{name} };
        _refuse("VM $vm->{name} of workload '$name' has no entry in its record") unless ref $rv eq 'HASH';
        my $s = $rv->{state} // 'unknown';
        if ($mark) { _refuse("VM $vm->{name} is recorded as $s during an unfinished migration; put the record right first") unless $s eq 'running' || $s eq 'migrating' }
        else {
            _refuse("VM $vm->{name} is suspended (its memory is saved in " . ($rv->{state_file} // 'a state file on its compute host') . '); resume it first: only a running guest is migrated') if $s eq 'suspended';
            _refuse("VM $vm->{name} is recorded as $s, not running; a stopped workload is moved (hps-workload move $name), not migrated") unless $s eq 'running';
        }
    }

    #--- the hosts
    my (%rec_mac, $rec_host);
    for my $vm (@{ $def->{vms} }) {
        my $h = $rvm{ $vm->{name} }{host};
        _refuse("the record of VM $vm->{name} has no compute host") unless defined $h && !ref $h && length $h;
        my $m = eval { $wl->_mac($h) } // _refuse("the compute host '$h' of VM $vm->{name} is not a host in the registry");
        $rec_mac{$m} = 1;
        $rec_host //= $h;
    }
    _refuse("the VMs of workload '$name' are on more than one compute host; a migration takes the whole workload from one host") if keys %rec_mac > 1;
    my ($rec_mac) = keys %rec_mac;
    my ($from_name, $from_mac, $to_name, $to_mac);
    if ($mark) {
        $from_mac = eval { $wl->_mac($mark->{from}) } // _refuse("the mark of the unfinished migration names '$mark->{from}', which is not a host in the registry");
        $to_mac = eval { $wl->_mac($mark->{to}) } // _refuse("the mark of the unfinished migration names '$mark->{to}', which is not a host in the registry");
        _refuse("the record has the workload on '$rec_host', which is neither '$mark->{from}' nor '$mark->{to}' of the unfinished migration") unless $rec_mac eq $from_mac || $rec_mac eq $to_mac;
        ($from_name, $to_name) = ($mark->{from}, $mark->{to});
        if (defined $a{to}) {
            my $want = eval { $wl->_mac($a{to}) } // _refuse("--to '$a{to}' is not a host in the registry");
            _refuse("a migration to $mark->{to} is under way for workload '$name'; finish it with hps-workload migrate $name, or put it back with --to $mark->{from}")
                unless $want eq $to_mac || $want eq $from_mac;
            $c->{back} = $want eq $from_mac ? 1 : 0;
        }
        $c->{back} //= 0;
        if ($mark->{backing}) {
            _refuse("a back-out of the migration of workload '$name' to $mark->{from} was under way (the destination is already emptied): finish it with hps-workload migrate $name --to $mark->{from}") if defined $a{to} && !$c->{back};
            $c->{back} = 1;
        }
        _refuse("the guests of workload '$name' already run on $mark->{to} (phase restored, the point of no return): the way back is closed; run hps-workload migrate $name to finish cleaning up $mark->{from}")
            if $c->{back} && ($PH{ $mark->{phase} // 'begun' } // 0) >= $PH{restored};
    }
    else {
        ($from_name, $from_mac) = ($rec_host, $rec_mac);
        $c->{back} = 0;
    }
    $c->{from_mac} = $from_mac;
    $c->{from_name} = $from_name;
    for my $vm (@{ $def->{vms} }) {
        my $m = eval { $wl->_mac($vm->{compute}) } // _refuse("the definition's compute host '$vm->{compute}' of VM $vm->{name} is not a host in the registry");
        next if $m eq $from_mac || (defined $to_mac && $m eq $to_mac);
        _refuse("the record has VM $vm->{name} on '$from_name', the definition on '$vm->{compute}'; put one right first (hps-workload show-definition $name)");
    }

    #--- the disks: none local, none a whole host disk, none held in memory; the legs
    my (%legmac, @disk_hosts, %seen_host);
    for my $vm (@{ $def->{vms} }) {
        for my $d (@{ $vm->{disks} }) {
            _refuse("disk $d->{name} of VM $vm->{name} is held in the memory of its compute host: a saved state would not hold it, and it would come back empty. A workload with a memory disk is stopped and moved, not migrated")
                if defined $d->{memory};
            _refuse("disk $d->{name} of VM $vm->{name} is a whole disk of its compute host ($d->{host_disk}): it is a disk of that machine and cannot follow the guest to another host")
                if defined $d->{host_disk};
            for my $l (@{ $d->{legs} }) {
                _refuse("disk $d->{name} of VM $vm->{name} has a leg on the compute host itself (a local zvol in pool $l->{pool}): the disk cannot follow the guest to another host")
                    if exists $l->{pool};
                my $lm = eval { $wl->_mac($l->{host}) };
                $legmac{$lm} = $l->{host} if defined $lm;
                push @disk_hosts, $l->{host} unless $seen_host{ $l->{host} }++;
            }
        }
    }
    $c->{disk_hosts} = \@disk_hosts;

    #--- the target
    my $tenant = $def->{tenant};
    my $alloc = defined $tenant ? HPS::Allocation::get($reg, $wl->_cluster, $tenant) : undef;
    my @alloc_hosts = $alloc ? HPS::Allocation::hosts($alloc) : ();
    my %ctx = (def => $def, raw => $raw, legmac => \%legmac, disk_hosts => \@disk_hosts, alloc => $alloc, quiet => ($a{dry_run} ? 1 : 0));
    unless ($mark) {
        my $want = $a{to};
        if (defined $want) {
            $to_mac = eval { $wl->_mac($want) } // _refuse("--to '$want' is not a host in the registry");
            $to_name = $want;
            for my $h (@alloc_hosts) { if ((eval { $wl->_mac($h) } // '') eq $to_mac) { $to_name = $h; last } }
        }
        elsif ($alloc) { ($to_name, $to_mac) = HPS::Workload::Move::_place($wl, $name, \%ctx, $from_mac, $alloc, \@alloc_hosts) }
        elsif ($a{any_host}) { ($to_name, $to_mac) = HPS::Workload::Move::_place_any($wl, $name, \%ctx, $from_mac) }
        else { _refuse("workload '$name' is an operator's: its host is not chosen for it. Say where it goes with --to <host>") }
        _refuse("host '$to_name' is the compute host of workload '$name' already") if $to_mac eq $from_mac;
        if (defined $want) {
            my ($ok, $why) = HPS::Placement::host_state($wl, $to_name);
            _refuse("host '$to_name' cannot take a workload: it is $why") unless $ok;
            _refuse("host '$to_name' is not one of the compute hosts of the allocation of tenant $tenant (" . join(', ', @alloc_hosts) . ')')
                if $alloc && !grep { (eval { $wl->_mac($_) } // '') eq $to_mac } @alloc_hosts;
            my $why2 = HPS::Workload::Move::_registry_problem($wl, \%ctx, $name, $to_name, $to_mac);
            _refuse("host '$to_name' cannot take workload '$name': $why2") if defined $why2;
            push @{ $c->{notes} }, HPS::Workload::Move::_room_and_labels($wl, $name, \%ctx, $to_name, $to_mac);
        }
    }
    @$c{qw(to_mac to_name)} = ($to_mac, $to_name);
    $c->{from_label} = _label($wl, $from_mac, $from_name);
    $c->{to_label} = _label($wl, $to_mac, $to_name);
    $c->{ctx} = \%ctx;

    #--- the definition and record as they will be, and what start will find on the destination
    my ($def_to, $raw_to) = HPS::Workload::Move::_def_on($wl, $name, $raw, $to_name);
    my ($def_from) = HPS::Workload::Move::_def_on($wl, $name, $raw, $from_name);
    $c->{def_to} = $def_to;
    $c->{raw_to} = $raw_to;
    $c->{def_from} = $def_from;
    my %img;
    for my $vm (@{ $def_to->{vms} }) {
        my ($vf) = grep { $_->{name} eq $vm->{name} } @{ $def_from->{vms} };
        my ($inf, $int) = ($wl->_vm_info($def_from, $vf), $wl->_vm_info($def_to, $vm));
        $img{ $vm->{name} } = [ "$inf->{image_dir}/$vm->{image}.qcow2", "$int->{image_dir}/$vm->{image}.qcow2" ] if $vm->{boot} ne 'network';
        my $rv = $rvm{ $vm->{name} };
        _refuse("the record holds no MAC addresses for VM $vm->{name}: its guest would get new ones on the destination. Start it once and stop it again, then migrate it")
            unless ref $rv->{macs} eq 'ARRAY' && @{ $rv->{macs} };
    }
    $c->{img} = \%img;

    #--- the exports
    my $old_init = $reg->initiator_iqn($from_mac) // _refuse("the old compute host '$from_name' has no host name in the registry, so its iSCSI initiator name is unknown");
    my $new_init = $reg->initiator_iqn($to_mac) // _refuse("the compute host '$to_name' has no host name in the registry, so its iSCSI initiator name is unknown");
    @$c{qw(old_init new_init)} = ($old_init, $new_init);
    my $want_init = $c->{back} ? $old_init : $new_init;
    my @legs = HPS::Workload::Move::_legs($wl, $name, $def, $rec, undef, [ $old_init, ($mark ? ($new_init) : ()) ], $want_init);
    $c->{legs} = \@legs;
    unless ($mark) {
        for my $vm (@{ $def_to->{vms} }) {
            my $rv2 = HPS::Workload::Move::_rec_after($rvm{ $vm->{name} }, $to_name, $img{ $vm->{name} });
            my $in = $wl->_vm_info($def_to, $vm);
            my $why = $wl->_redefine_mismatch($rv2, $vm, $in, $wl->_define_args($wl->layout, $vm, $in));
            _refuse("start could not re-define VM $vm->{name} on '$to_name' from the record: $why. Put that right first") if defined $why;
        }
    }
    _scratch($c);
    return $c;
}

# The scratch volume of each VM: on the storage host of the workload's first leg, in its pool, named for the VM. Dies (refused)
# when the workload has no storage host and none is in the registry. With a mark the scratch is the mark's own.
sub _scratch ($c) {
    my ($wl, $def, $reg) = @$c{qw(wl def reg)};
    my %sc;
    if ($c->{mark} && ref $c->{mark}{scratch} eq 'HASH') { $c->{scratch} = $c->{mark}{scratch}; return }
    my ($host, $portal);
    if (@{ $c->{legs} }) { ($host, $portal) = @{ $c->{legs}[0] }{qw(host portal)} }
    else {
        for my $m (sort { $a cmp $b } $reg->host_list_all) {
            next unless $reg->host_exists($m, 'storage_pool') && $reg->host_exists($m, 'IP');
            ($host, $portal) = ($reg->host_exists($m, 'HOSTNAME') ? $reg->host_get($m, 'HOSTNAME') : $m, $reg->host_get($m, 'IP'));
            last;
        }
    }
    _refuse("workload '$c->{name}' has no disk on a storage host and the registry has no storage host with a pool: nowhere to hold the saved memory for the other host") unless defined $host;
    my $st = eval { $wl->_st($host) } // _refuse("the storage host '$host' is not in the registry");
    my $pool = $st->pool;
    my $cluster = lc $reg->active_cluster;
    for my $vm (@{ $def->{vms} }) {
        my $mib = int($vm->{memory_mib} * 1.1) + 512;
        $sc{ $vm->{name} } = { host => $host, portal => $portal, dataset => "$pool/enc/vm/$c->{name}-$vm->{name}-memstate", size => "${mib}M",
            iqn => "iqn.2026-11.hps.$cluster:$host:$c->{name}-$vm->{name}-memstate" };
    }
    $c->{scratch} = \%sc;
    push @{ $c->{notes} }, "the saved memory goes to a scratch volume on $host, a disk reached over iSCSI and handed to the destination like any disk (slower than NVRAM; it counts against nothing of the tenant's and is destroyed afterwards)";
    return;
}

#=== node calls and storage calls: one path for the plan and the run ======================================

sub _do ($c, $mac, $label, $script, $args, $what = undef) {
    if ($c->{dry}) {
        push @{ $c->{plan} }, { n => scalar(@{ $c->{plan} }) + 1, host => $label, script => $script, args => [@$args], (defined $what ? (what => $what) : ()), paused => ($c->{in_window} ? 1 : 0) };
        return { rc => 0, stdout => '', stderr => '', dry => 1 };
    }
    my $t0 = $c->{wl}{now}->();
    my $r = $c->{wl}{runner}->call(mac => $mac, script => $script, args => [@$args], input => undef);
    $r->{rc} //= 1;
    my $s = _took($c, $label, $script, $t0);
    $c->{wl}->_log('info', "migrate $c->{name}: $label: $script @$args: exit $r->{rc} ($s s)");
    return $r;
}

# _took($c, $label, $what, $t0): records how long a call took (whole seconds, from the verb's clock) and returns it. The steps are in
# the verb's answer and in the text of a failure, so the pause can be read step by step.
sub _took ($c, $label, $what, $t0) {
    my $s = int($c->{wl}{now}->() - $t0 + 0.5);
    push @{ $c->{steps} }, { host => $label, script => $what, seconds => $s, paused => ($c->{in_window} ? 1 : 0) };
    return $s;
}

# " Per step: ..." for the text of a failure, or nothing when no call has been made.
sub _timing ($c) {
    return '' unless @{ $c->{steps} || [] };
    return ' Per step: ' . join(', ', map { "$_->{script} on $_->{host} $_->{seconds} s" } @{ $c->{steps} }) . '.';
}

# A read-only question, asked in the plan and in the run.
sub _ask ($c, $mac, $label, $script, $args) {
    my $r = $c->{wl}{runner}->call(mac => $mac, script => $script, args => [@$args], input => undef);
    $r->{rc} //= 1;
    $c->{wl}->_log('info', "migrate $c->{name}: asked $label: $script @$args: exit $r->{rc}");
    return $r;
}

sub _st ($c, $host, $op, %a) {
    my $st = $c->{wl}->_st($host);
    if ($c->{dry}) {
        # a plan does not run the export before it, so the record still names the initiator the revoke removes: the plan is written out
        my $p = $op eq 'revoke' ? { script => 'iscsi-revoke', args => [ $a{iqn}, '--initiator', $a{initiator} ] } : $st->plan($op, %a)->[0];
        push @{ $c->{plan} }, { n => scalar(@{ $c->{plan} }) + 1, host => $host, script => $p->{script}, args => [ @{ $p->{args} } ], what => ($a{what} // "storage $op"), paused => ($c->{in_window} ? 1 : 0) };
        return;
    }
    delete $a{what};
    my $t0 = $c->{wl}{now}->();
    $st->run($op, %a);
    _took($c, $host, "storage $op", $t0);
    return;
}

# A node that does not have the script (HPS::NodeAnswer::script_absent: the one reading of the dispatcher's wording).
sub _absent ($r) { return HPS::NodeAnswer::script_absent($r) }

sub _stage ($c, $label, $state, $code) {
    my $ok = eval { $code->(); 1 };
    return if $ok;
    my $e = $@;
    die $e unless blessed $e && $e->can('kind');
    _fail($e->kind, "migrate $c->{name}: $label: " . _msg($e) . ". $state");
}

sub _mark ($c, %kv) {
    return if $c->{dry};
    my ($wl, $name) = @$c{qw(wl name)};
    $wl->_rec_update($name, sub ($r) {
        my $m = ref $r->{migrate_pending} eq 'HASH' ? $r->{migrate_pending} : ($r->{migrate_pending} = {});
        @$m{ keys %kv } = values %kv;
    });
    @{ $c->{mark} }{ keys %kv } = values %kv if $c->{mark};
    return;
}

sub _set_phase ($c, $p) {
    _mark($c, phase => $p);
    $c->{ph} = $PH{$p};
    return;
}

sub _vm_states ($c, $state) {
    return if $c->{dry};
    my ($wl, $name) = @$c{qw(wl name)};
    $wl->_rec_update($name, sub ($r) {
        for my $vm (@{ $c->{def}{vms} }) { $r->{vms}{ $vm->{name} }{state} = $state }
        $r->{state} = HPS::Workload::_state_of($r);
    });
    return;
}

#=== the preflight =============================================================================================

sub _parse_compat ($text) {
    my %o = (features => {}, machines => {});
    for my $l (split /\n/, ($text // '')) {
        if ($l =~ /^COMPAT-CPU (.*)$/) { my %k = $1 =~ /(\w+)=(\S*)/g; $o{cpu} = \%k }
        elsif ($l =~ /^COMPAT-FEATURES\s*(.*)$/) { $o{features} = { map { $_ => 1 } split ' ', $1 } }
        elsif ($l =~ /^COMPAT-QEMU (\S+)/) { $o{qemu} = $1 }
        elsif ($l =~ /^COMPAT-MACHINES\s*(.*)$/) { $o{machines} = { map { $_ => 1 } split ' ', $1 } }
        elsif ($l =~ /^COMPAT-TOOL mkfs\.ext4 (\S+)/) { $o{mkfs} = $1 }
        elsif ($l =~ /^COMPAT-VM (\S+) machine=(\S+) cpu=(\S+)/) { $o{vm}{$1} = { machine => $2, cpu => $3 } }
    }
    return \%o;
}

sub _vernum ($v) { my @p = split /\./, $v; return ($p[0] // 0) * 1_000_000 + ($p[1] // 0) * 1_000 + ($p[2] // 0) }

# Why the destination cannot take the saved state of the guest, or undef. Read from what the two nodes said.
sub _incompatible ($src, $dst, $vm) {
    return "the destination did not say what QEMU it runs" unless defined $dst->{qemu};
    return "the source did not say what QEMU it runs" unless defined $src->{qemu};
    return "its QEMU is older ($dst->{qemu}) than the source's ($src->{qemu}): a state saved by a newer QEMU is not read by an older one" if _vernum($dst->{qemu}) < _vernum($src->{qemu});
    my $g = $src->{vm}{$vm};
    return "the source did not say the machine type of $vm" unless $g;
    return "it does not know the machine type $g->{machine} the guest runs on (it knows: " . join(', ', sort keys %{ $dst->{machines} }) . ')'
        unless $dst->{machines}{ $g->{machine} };
    if ($g->{cpu} eq 'host-passthrough') {
        my ($s, $d) = ($src->{cpu} // {}, $dst->{cpu} // {});
        for my $k (qw(vendor family model)) {
            return "the guest uses the host's CPU as it is (host-passthrough) and the CPU $k differs: source " . ($s->{$k} // '?') . ", destination " . ($d->{$k} // '?')
                if ($s->{$k} // '?') ne ($d->{$k} // '?') || ($s->{$k} // 'unknown') eq 'unknown';
        }
        my @lack = grep { !$dst->{features}{$_} } sort keys %{ $src->{features} };
        return "the guest uses the host's CPU as it is (host-passthrough) and the destination lacks CPU feature" . (@lack == 1 ? '' : 's') . ' ' . join(', ', @lack) . ' that the source has' if @lack;
    }
    return "it has no mkfs.ext4 (the scratch volume of the saved memory needs a filesystem)" unless ($dst->{mkfs} // '') eq 'present';
    return;
}

# Asks, read-only, what every node the verb will call must say. Dies (refused) with the reason; changes nothing.
sub _preflight ($c, $dir) {
    my ($wl, $name, $def) = @$c{qw(wl name def)};
    my ($src_mac, $src_label, $dst_mac, $dst_label) = $dir eq 'forward' ? @$c{qw(from_mac from_label to_mac to_label)} : @$c{qw(to_mac to_label from_mac from_label)};
    my $need = sub ($mac, $label, $script, $args) {
        my $r = _ask($c, $mac, $label, $script, $args);
        _refuse("the node $label has no node script $script (an older node image: bring it up to date with hps-node bundle-refresh $label, then run this again); nothing was changed") if _absent($r);
        return $r;
    };
    my $fresh = !$c->{mark};
    # the nodes that will save and restore, and the storage hosts that revoke
    $need->($src_mac, $src_label, 'vm-state-save', ['--check']) if $dir eq 'forward';
    $need->($dst_mac, $dst_label, 'vm-state-restore', ['--check']);
    my %sh;
    for my $h ((map { $_->{host} } @{ $c->{legs} }), (map { $_->{host} } values %{ $c->{scratch} })) {
        next if $sh{$h}++;
        my $st = $wl->_st($h);
        $need->($st->mac, $h, 'iscsi-revoke', ['--check']);
    }
    return unless $dir eq 'forward';
    my $dr = $need->($dst_mac, $dst_label, 'vm-compat', []);
    _refuse("the destination $dst_label did not answer vm-compat (exit $dr->{rc}: " . _last($dr->{stderr}) . '); nothing was changed') if $dr->{rc} != 0;
    my $dst = _parse_compat($dr->{stdout});
    if ($fresh || ($PH{ $c->{mark}{phase} // 'begun' } // 0) < $PH{saved}) {
        for my $vm (@{ $def->{vms} }) {
            my $s = $need->($src_mac, $src_label, 'vm-status', [ $vm->{name} ]);
            my ($state) = ($s->{stdout} // '') =~ /^VM \Q$vm->{name}\E (.+?)\s*$/m;
            _refuse("the source $src_label did not confirm that VM $vm->{name} is running (exit $s->{rc}: " . _last($s->{stderr}) . "); nothing was changed. $FENCED.") if $s->{rc} != 0 || !defined $state;
            _refuse("the source $src_label says VM $vm->{name} is '$state', not running: only a running guest is migrated (a paused guest is resumed first); nothing was changed") unless $state eq 'running';
            my $in = $wl->_vm_info($c->{def}, $vm);
            for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
                my $m = $need->($src_mac, $src_label, 'mirror-status', [ $d->{mirror} ]);
                _refuse("the source $src_label did not answer mirror-status $d->{mirror} (exit $m->{rc}: " . _last($m->{stderr}) . "); nothing was changed. $FENCED.") if $m->{rc} != 0;
                my ($ms) = ($m->{stdout} // '') =~ /^MIRROR \Q$d->{mirror}\E (\S+)\s*$/m;
                _refuse("the mirror $d->{mirror} of $vm->{name} is " . ($ms // 'unknown') . ', not clean: a degraded or resyncing mirror is not assembled on another host; put it right first (nothing was changed)') unless ($ms // '') eq 'clean';
                _refuse("a leg of the mirror $d->{mirror} is not an active member in sync: $_; nothing was changed") for grep { !/member=in-sync\b/ } ($m->{stdout} // '') =~ /^(LEGSTATE .*)$/mg;
            }
            my $cr = $need->($src_mac, $src_label, 'vm-compat', [ $vm->{name} ]);
            _refuse("the source $src_label did not answer vm-compat for $vm->{name} (exit $cr->{rc}: " . _last($cr->{stderr}) . '); nothing was changed') if $cr->{rc} != 0;
            my $why = _incompatible(_parse_compat($cr->{stdout}), $dst, $vm->{name});
            _refuse("the destination $dst_label cannot take the saved state of VM $vm->{name}: $why; nothing was changed") if defined $why;
        }
    }
    return;
}

#=== the plan and the run ===================================================================================

sub _migrate ($wl, $name, %a) {
    my $c = _context($wl, $name, %a);
    my ($def, $mark) = @$c{qw(def mark)};
    my $back = $c->{back};
    _preflight($c, $back ? 'back' : 'forward');
    $c->{ph} = $mark ? $PH{ $mark->{phase} // 'begun' } : undef;
    my $out = { name => $name, from => $c->{from_label}, to => $c->{to_label}, back => $back, dry_run => $c->{dry}, migrated => 0, notes => $c->{notes},
        phase => ($mark ? ($mark->{phase} // 'begun') : undef), cold => $c->{cold} };
    if ($c->{dry}) { _forward_or_back($c) }
    else {
        my $started = $wl->{now}->();
        if ($back) { _back($c) }
        else { _run_forward($c) }
        $out->{pause_seconds} = $c->{pause_seconds} if defined $c->{pause_seconds};
        $out->{migrated} = $back ? 0 : 1;
        $out->{backed_out} = $c->{backed_out} if $c->{backed_out};
        $out->{steps} = $c->{steps};
        $out->{seconds} = $wl->{now}->() - $started;
        return $out;
    }
    $out->{plan} = $c->{plan};
    $out->{registry} = $c->{registry};
    return $out;
}

sub _forward_or_back ($c) {
    if ($c->{back}) { _back($c) } else { _forward($c) }
    return;
}

# The way forward; a failure before `restored` backs out by itself.
sub _run_forward ($c) {
    my $ok = eval { _forward($c); 1 };
    return if $ok;
    my $e = $@;
    die $e unless blessed $e && $e->can('kind');
    my $reached = $c->{mark} ? ($PH{ $c->{mark}{phase} // 'begun' } // 0) : -1;
    die $e if $reached >= $PH{restored} || !$c->{mark};
    my $reason = _msg($e);
    if ($c->{no_backout}) { die $e }
    $c->{wl}->_log('warning', "migrate $c->{name}: failed before the point of no return: $reason; backing out to $c->{from_label}");
    my $c2 = { %$c, back => 1, dry => 0 };
    my $ok2 = eval { _back($c2); 1 };
    if ($ok2) {
        $c->{backed_out} = 1;
        _fail($e->kind eq 'refused' ? 'refused' : 'failed', "migrate $c->{name}: $reason. The workload was put back and runs on $c->{from_label}; nothing is left to clean up." . _timing($c));
    }
    my $e2 = $@;
    _fail('failed', "migrate $c->{name}: $reason. The back-out to $c->{from_label} failed as well: " . _msg($e2) . _timing($c)
        . ". The workload is marked migrate_pending (phase $c->{mark}{phase}): hps-workload migrate $c->{name} --to $c->{from_name} tries the back-out again, hps-workload migrate $c->{name} goes forward");
}

# Before the save, with the guests still running: the scratch volumes are made and exported to the source's initiator (which writes
# the memory) and then admitted to the destination's (which logs in only at the restore, after the source's save has logged out);
# every disk leg also admits the destination's initiator (the source's stays: the target admits both for this while, and nothing is
# logged in on the destination); the destination's VXLAN link is made. None of it needs the guest off.
sub _prepare_scratch ($c) {
    for my $vm (@{ $c->{def}{vms} }) {
        my $s = $c->{scratch}{ $vm->{name} };
        _st($c, $s->{host}, 'zvol-create', dataset => $s->{dataset}, size => $s->{size}, what => "the scratch volume for the saved memory of $vm->{name}");
        _st($c, $s->{host}, 'export', dataset => $s->{dataset}, iqn => $s->{iqn}, initiator => $c->{old_init}, portal => $s->{portal},
            what => "the scratch volume is exported to the initiator of $c->{from_label} (it writes the saved memory)");
        _st($c, $s->{host}, 'export', dataset => $s->{dataset}, iqn => $s->{iqn}, initiator => $c->{new_init}, portal => $s->{portal},
            what => "the scratch volume also admits the initiator of $c->{to_label} (it logs in at the restore, after the save has logged out)");
    }
    return;
}

# The destination admitted to every disk leg and its VXLAN link made, before the save. An ACL entry is permission to log in, not a
# login: the destination logs in only in mirror-assemble, after the source's mirror-stop has logged the source out.
sub _admit_destination ($c) {
    my ($wl, $to) = @$c{qw(wl to_label)};
    for my $l (@{ $c->{legs} }) {
        _st($c, $l->{host}, 'export', dataset => $l->{dataset}, iqn => $l->{iqn}, initiator => $c->{new_init}, portal => $l->{portal},
            what => "admits the initiator of $to as well as the source's: nothing is logged in on $to until its mirror-assemble, after the source's mirror-stop");
    }
    my %vx;
    for my $vm (_vms_start($c)) {
        my ($v) = grep { $_->{name} eq $vm->{name} } @{ $c->{def_to}{vms} };
        for my $x ($wl->_vxlan_calls($v, $c->{to_mac}, \%vx)) {
            my $r = _do($c, $c->{to_mac}, $to, $x->{script}, $x->{args}, "the VXLAN link on the destination, made before the pause");
            _fail('failed', "$x->{script} exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
        }
    }
    return;
}

sub _leg ($s) { return "iscsi:$s->{portal}:$s->{iqn}" }

# vms in the order the guests stop (consumers first), and the reverse for the start.
sub _vms_stop ($c) { return reverse $c->{wl}->_ordered($c->{def}) }
sub _vms_start ($c) { return $c->{wl}->_ordered($c->{def}) }

# _handover($c, $to_init, $from_init, $to_label, scratch => 0|1): the disk legs admit $to_init alone ("export" first: it also makes the
# record name it, so the revoke is allowed). The scratch volumes only for an older run's hand-over (scratch => 1).
sub _handover ($c, $to_init, $from_init, $to_label, %o) {
    for my $l (@{ $c->{legs} }) {
        _st($c, $l->{host}, 'export', dataset => $l->{dataset}, iqn => $l->{iqn}, initiator => $to_init, portal => $l->{portal},
            what => "admits the initiator of $to_label (the target keeps the other one for this moment: nothing is logged in on either)");
        _st($c, $l->{host}, 'revoke', iqn => $l->{iqn}, initiator => $from_init, what => 'removes the other host\'s initiator: the export admits one host');
    }
    for my $vm ($o{scratch} ? @{ $c->{def}{vms} } : ()) {
        my $s = $c->{scratch}{ $vm->{name} };
        _st($c, $s->{host}, 'export', dataset => $s->{dataset}, iqn => $s->{iqn}, initiator => $to_init, portal => $s->{portal}, what => "the scratch volume of $vm->{name}: admits $to_label");
        _st($c, $s->{host}, 'revoke', iqn => $s->{iqn}, initiator => $from_init, what => "the scratch volume of $vm->{name}: removes the other host");
    }
    return;
}

sub _forward ($c) {
    my ($wl, $name, $def) = @$c{qw(wl name def)};
    my ($from, $to) = @$c{qw(from_label to_label)};
    my $at = $c->{ph} // -1;
    my ($fm, $tm) = @$c{qw(from_mac to_mac)};
    my $under = sub ($phase) { "The migration is part done (phase $phase) and the record is marked migrate_pending: every other verb refuses $name until it is finished." };
    push @{ $c->{registry} }, "mark the record of $name: migrate_pending from $from to $to" unless $c->{mark};

    #--- the destination's bridges (create gives a host what start does not), then the mark
    if ($at < $PH{begun}) {
        my @missing = HPS::Workload::Move::_missing_nets($wl, $c->{def_to}, $tm);
        if (@missing) {
            if ($c->{dry}) { _do($c, $tm, $to, 'net-bridge-ensure', [], 'the bridges for the nets ' . join(', ', @missing) . ' (host key nets is set first)') }
            else { _stage($c, "preparing $to", "Nothing else was changed.", sub { HPS::Workload::Move::_prepare_nets($wl, $name, $c->{def_to}, $tm, $to) }) }
        }
        unless ($c->{dry}) {
            $wl->_rec_update($name, sub ($r) { $r->{migrate_pending} = { from => $c->{from_name}, to => $c->{to_name}, at => $wl->_stamp, by => $wl->{by}, phase => 'begun', order => 2, scratch => $c->{scratch} } });
            $c->{mark} = $wl->record($name)->{migrate_pending};
        }
        $c->{ph} = $PH{begun};
        $at = $c->{ph};
    }
    my $stg = sub ($label, $code) { _stage($c, $label, ($c->{mark} ? $under->($c->{mark}{phase} // 'begun') . " Run hps-workload migrate $name to go on, or --to $c->{from_name} to put it back." : ''), $code) };

    #--- the scratch volumes, exported to the source
    if ($at < $PH{prepared}) {
        $stg->('the scratch volumes for the saved memory', sub { _prepare_scratch($c) });
        $stg->("admitting $to to the disks (nothing is logged in there)", sub { _admit_destination($c) });
        _set_phase($c, 'prepared');
        $at = $c->{ph} // $PH{prepared};
    }

    #--- the pause begins: every VM saved onto its scratch volume, consumers first
    if ($at < $PH{restored}) { $c->{in_window} = 1 }
    if ($at < $PH{saved}) {
        unless ($c->{dry}) {
            _set_phase($c, 'saving');
            _mark($c, paused_at => $wl->{now}->()) unless defined $c->{mark}{paused_at};
            _vm_states($c, 'migrating');
        }
        for my $vm (_vms_stop($c)) {
            my $s = $c->{scratch}{ $vm->{name} };
            my $skip = 0;
            if ($at >= $PH{saving} && !$c->{dry}) {
                my $r = _ask($c, $fm, $from, 'vm-status', [ $vm->{name} ]);
                $skip = 1 if ($r->{stdout} // '') =~ /^VM \Q$vm->{name}\E shut off\s*$/m;
            }
            next if $skip;
            $stg->("saving $vm->{name} on $from", sub {
                my $r = _do($c, $fm, $from, 'vm-state-save', [ $vm->{name}, '--leg', _leg($s) ], "the pause: $vm->{name}'s memory is saved onto the scratch volume and the guest stops");
                return if $c->{dry} || $r->{rc} == 0;
                _fail($r->{rc} == 3 ? 'refused' : 'failed', "vm-state-save $vm->{name} exited $r->{rc}: " . _last($r->{stderr}));
            });
        }
        unless ($c->{dry}) { _set_phase($c, 'saved') } else { push @{ $c->{registry} }, "the VMs are recorded migrating while the guests are off" }
        $at = $c->{ph} // $PH{saved};
    }

    #--- the mirrors stop on the source and the source is asked, read-only, to confirm that nothing is assembled or logged in
    if ($at < $PH{stopped}) {
        $stg->("stopping the mirrors on $from", sub {
            for my $vm (_vms_stop($c)) {
                my $in = $wl->_vm_info($def, $vm);
                for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
                    my $r = _do($c, $fm, $from, 'mirror-stop', [ $d->{mirror} ], "the mirror of $vm->{name}/$d->{name} is stopped on the source");
                    _fail($r->{rc} == 3 ? 'refused' : 'failed', "mirror-stop $d->{mirror} exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
                }
            }
            for my $vm (@{ $def->{vms} }) {
                my $in = $wl->_vm_info($def, $vm);
                my @q = ([ 'vm-status', [ $vm->{name} ] ], map { [ 'mirror-status', [ $_->{mirror} ] ] } grep { $_->{mirrored} } @{ $in->{disks} });
                for my $q (@q) {
                    if ($c->{dry}) { _do($c, $fm, $from, @$q, 'asked, read-only: nothing is assembled or logged in on the source before the destination logs in'); next }
                    my $r = _ask($c, $fm, $from, @$q);
                    HPS::Workload::Move::_confirm($from, @$q, $r);
                }
            }
        });
        _set_phase($c, 'stopped');
        $at = $c->{ph} // $PH{stopped};
    }

    #--- a mark of an older run (no `order`) that stopped before its hand-over: it is done now, as that run would have, so the destination is admitted
    if ($at < $PH{handed} && $c->{mark} && !$c->{mark}{order} && !$c->{dry}) {
        $stg->('the hand-over of the exports', sub { _handover($c, $c->{new_init}, $c->{old_init}, $to, scratch => 1) });
        _set_phase($c, 'handed');
        $at = $PH{handed};
    }

    #--- the destination (already admitted to every disk before the save): the mirrors assembled, the guests defined with their MACs
    if ($at < $PH{assembled}) {
        $stg->("preparing the guests on $to", sub { _assemble($c, $tm, $to, $c->{def_to}, 'the destination') });
        _set_phase($c, 'assembled');
        $at = $c->{ph} // $PH{assembled};
    }

    #--- the restore: the point of no return
    if ($at < $PH{restored}) {
        _set_phase($c, 'restoring') unless $c->{dry};
        for my $vm (_vms_start($c)) {
            my $s = $c->{scratch}{ $vm->{name} };
            my $running = 0;
            if (!$c->{dry} && $at >= $PH{restoring}) {
                my $r = _ask($c, $tm, $to, 'vm-status', [ $vm->{name} ]);
                $running = ($r->{stdout} // '') =~ /^VM \Q$vm->{name}\E running\s*$/m ? 1 : 0;
            }
            next if $running;
            $stg->("restoring $vm->{name} on $to", sub {
                my $r = _do($c, $tm, $to, 'vm-state-restore', [ $vm->{name}, '--leg', _leg($s) ], "the pause ends: $vm->{name} carries on where it was saved; the saved state is consumed");
                return if $c->{dry} || $r->{rc} == 0;
                my $q = _ask($c, $tm, $to, 'vm-status', [ $vm->{name} ]);
                return if ($q->{stdout} // '') =~ /^VM \Q$vm->{name}\E running\s*$/m;    # it runs: the script failed after the restore
                _fail($r->{rc} == 3 ? 'refused' : 'failed', "vm-state-restore $vm->{name} exited $r->{rc}: " . _last($r->{stderr}));
            });
        }
        unless ($c->{dry}) {
            my $pause = $wl->{now}->() - ($c->{mark}{paused_at} // $wl->{now}->());
            $c->{pause_seconds} = $pause;
            _mark($c, window_seconds => $pause);
            _set_phase($c, 'restored');
        }
        $c->{in_window} = 0;
        $at = $PH{restored};
    }
    $c->{in_window} = 0;
    $c->{ph} = $PH{restored};

    #--- after the point of no return: the record, the definition, the source, the scratch volumes
    my $fwd = "The guests run on $to; run hps-workload migrate $name again to finish cleaning up $from.";
    _stage($c, 'rewriting the record and the definition', $fwd, sub { _rewrite($c) }) unless $c->{dry};
    push @{ $c->{registry} }, "rewrite compute_host of " . scalar(@{ $def->{vms} }) . " VM(s) in the stored definition: $c->{to_name}",
        'rewrite the record: host, state running, the image directory of the vm-define arguments, moved_from and moved_at; last_owner is the destination',
        'remove the mark' if $c->{dry};
    _stage($c, "cleaning $from", $fwd, sub {
        # the source's initiator is revoked from every leg now that its arrays are stopped and the destination runs on them (the
        # record names the destination since it was admitted; a revoke of an initiator that is gone answers absent, so a re-run is safe)
        for my $l (@{ $c->{legs} }) {
            _st($c, $l->{host}, 'revoke', iqn => $l->{iqn}, initiator => $c->{old_init}, what => 'removes the source\'s initiator: the export admits the destination alone');
        }
        for my $vm (@{ $def->{vms} }) {
            my $r = _do($c, $fm, $from, 'vm-undefine', [ $vm->{name} ], "the shut-off definition of $vm->{name} on the source (its saved memory was on the scratch volume, not on the host)");
            _fail('failed', "vm-undefine $vm->{name} on $from exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0 || $r->{rc} == 4;
        }
        _drop_scratch($c);
    });
    return if $c->{dry};
    my $pause = $c->{pause_seconds} // $c->{mark}{window_seconds} // ($wl->{now}->() - ($c->{mark}{paused_at} // $wl->{now}->()));
    $c->{pause_seconds} = $pause;
    $wl->_rec_update($name, sub ($r) { delete $r->{migrate_pending}; $r->{migrate_pause_seconds} = $pause });
    require HPS::Workload::Drain;
    my $gone = eval { HPS::Workload::Drain::forget_workload($wl, $fm, $name) };
    push @{ $c->{notes} }, "removed $gone entr" . ($gone == 1 ? 'y' : 'ies') . " of $name from the drain record of $from (the host stays marked)" if $gone;
    push @{ $c->{notes} }, "paused $pause s (the guests were off from the start of the save to the end of the restore; the rest of the run is outside it)";
    $wl->_event('notice', $name, 'done', "migrate $name ok: migrated from $from to $to by $wl->{by}, paused $pause s");
    return;
}

# The guests defined on the destination and the mirrors assembled there. The vm-define is vm-status's answer: a guest that is
# defined already (a run that went on) is left as it is.
sub _assemble ($c, $mac, $label, $defx, $what) {
    my ($wl, $name) = @$c{qw(wl name)};
    my %vx;
    for my $vm (_vms_start($c)) {
        my ($v) = grep { $_->{name} eq $vm->{name} } @{ $defx->{vms} };
        my $in = $wl->_vm_info($defx, $v);
        # (the VXLAN link was made before the pause: _admit_destination)
        # The mirrors first: vm-define refuses a --disk whose device (/dev/md/<mirror>) is not there, and it is there once the mirror is assembled
        # (the way forward and the way back, start and resume, all assemble before they define).
        for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
            my $r = _do($c, $mac, $label, 'mirror-assemble', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ], "the mirror of $vm->{name}/$d->{name} is assembled on $what");
            _fail($r->{rc} == 3 ? 'refused' : 'failed', "mirror-assemble $d->{mirror} on $label exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
        }
        my $macs = [ @{ $c->{rvm}{ $vm->{name} }{macs} } ];
        my $missing = 1;
        unless ($c->{dry}) {
            my $q = _ask($c, $mac, $label, 'vm-status', [ $vm->{name} ]);
            $missing = $q->{rc} == 4 ? 1 : 0;
        }
        if ($missing) {
            my $args = HPS::Workload::_args_as_running($wl->_define_args($wl->layout, $v, $in, $macs), $c->{rvm}{ $vm->{name} }{define});
            my $r = _do($c, $mac, $label, 'vm-define', $args, "the guest is defined on $what with the MACs it had");
            _fail($r->{rc} == 3 ? 'refused' : 'failed', "vm-define $vm->{name} on $label exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
        }
    }
    return;
}

# The definition and the record as they are once the guests run on the destination.
sub _rewrite ($c) {
    my ($wl, $name, $def) = @$c{qw(wl name def)};
    my $lock = $wl->_define_lock;
    my $raw = $c->{raw};
    my $same = !grep { ($_->{compute_host} // '') ne $c->{to_name} } @{ $raw->{vms} };
    unless ($same) {
        my $path = $wl->definition_path($name);
        $wl->_write_definition($name, $path, JSON::PP->new->utf8->canonical->pretty->encode($c->{raw_to}), 1);
    }
    my $at = $wl->_stamp;
    $wl->_rec_update($name, sub ($r) {
        for my $vm (@{ $def->{vms} }) {
            my $rv = $r->{vms}{ $vm->{name} };
            my $i = $c->{img}{ $vm->{name} };
            $rv->{define} = [ map { defined $i && $_ eq $i->[0] ? $i->[1] : $_ } @{ $rv->{define} } ] if ref $rv->{define} eq 'ARRAY';
            $rv->{host} = $c->{to_name};
            $rv->{state} = 'running';
            @$rv{qw(last_owner started_at moved_from moved_at migrated_at)} = ($c->{to_name}, $at, $c->{from_name}, $at, $at);
        }
        $r->{state} = HPS::Workload::_state_of($r);
    });
    return;
}

# The scratch volumes are discarded: unexport, then destroy (a zvol that is exported is refused by storage).
sub _drop_scratch ($c) {
    for my $vm (@{ $c->{def}{vms} }) {
        my $s = $c->{scratch}{ $vm->{name} };
        _st($c, $s->{host}, 'unexport', iqn => $s->{iqn}, what => "the scratch volume of $vm->{name} is discarded");
        _st($c, $s->{host}, 'zvol-destroy', dataset => $s->{dataset}, what => "the scratch volume of $vm->{name} is discarded");
    }
    return;
}

#=== the way back ===========================================================================================

# Back to the source, from any phase before `restored`. The mirror image of the way forward: nothing assembles on the source before the
# destination's mirrors are stopped and confirmed and the source is admitted again and the destination revoked.
sub _back ($c) {
    my ($wl, $name, $def) = @$c{qw(wl name def)};
    my ($from, $to) = @$c{qw(from_label to_label)};
    my ($fm, $tm) = @$c{qw(from_mac to_mac)};
    my $phase = $c->{mark}{phase} // 'begun';
    my $at = $PH{$phase};
    my $old = !$c->{mark}{order} && $at >= $PH{handed};    # a run of an older order: its hand-over (source revoked, scratch moved) was done
    _mark($c, backing => 1);
    my $under = "The migration is marked migrate_pending (phase $phase): hps-workload migrate $name --to $c->{from_name} runs the back-out again (the destination is being emptied: it does not go forward).";
    my $stg = sub ($label, $code) { _stage($c, $label, $under, $code) };
    push @{ $c->{registry} }, "put the workload back: the record is running on $from again and the mark is removed" if $c->{dry};

    #--- nothing ran away from the source yet: the guests are running, only the scratch volumes are to go
    my $saved = $at >= $PH{saving};
    if ($saved && !$c->{dry}) {
        my $running = 0;
        for my $vm (@{ $def->{vms} }) {
            my $r = _ask($c, $fm, $from, 'vm-status', [ $vm->{name} ]);
            $running++ if ($r->{stdout} // '') =~ /^VM \Q$vm->{name}\E running\s*$/m;
        }
        $saved = 0 if $running == @{ $def->{vms} };
    }

    if ($at >= $PH{stopped}) {
        # the destination holds nothing: any guest it has is shut off (a running one is the point of no return), its mirrors are stopped and confirmed
        $stg->("making sure $to holds nothing", sub {
            for my $vm (@{ $def->{vms} }) {
                my $q = $c->{dry} ? { rc => 4 } : _ask($c, $tm, $to, 'vm-status', [ $vm->{name} ]);
                if ($q->{rc} == 0 && ($q->{stdout} // '') =~ /^VM \Q$vm->{name}\E running\s*$/m) {
                    _refuse("VM $vm->{name} runs on $to: the way back is closed (the point of no return was passed); hps-workload migrate $name goes forward");
                }
            }
            for my $vm (@{ $def->{vms} }) {
                my $in = $wl->_vm_info($def, $vm);
                for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
                    my $r = _do($c, $tm, $to, 'mirror-stop', [ $d->{mirror} ], "the mirror of $vm->{name}/$d->{name} is stopped on the destination first");
                    _fail($r->{rc} == 3 ? 'refused' : 'failed', "mirror-stop $d->{mirror} on $to exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
                    unless ($c->{dry}) {
                        my $m = _ask($c, $tm, $to, 'mirror-status', [ $d->{mirror} ]);
                        HPS::Workload::Move::_confirm($to, 'mirror-status', [ $d->{mirror} ], $m);
                    }
                }
                my $r = _do($c, $tm, $to, 'vm-undefine', [ $vm->{name} ], "the shut-off guest on the destination is removed");
                _fail('failed', "vm-undefine $vm->{name} on $to exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0 || $r->{rc} == 4;
            }
        });
    }
    # a hand-over of an older run (phase handed or later) took the source's admission away and moved the scratch volumes: the source is
    # admitted again (replacing the record) and the destination revoked, before the source assembles or restores. A run of this order never
    # removes the source's admission before `restored`, so for it nothing is needed here: the destination's admission goes after the restore.
    $stg->('handing the exports back', sub { _handover($c, $c->{old_init}, $c->{new_init}, $from, scratch => 1) }) if $old;

    #--- the source: mirrors, definition, restore (or a cold start)
    if ($saved) {
        $stg->("bringing the guests back on $from", sub {
            my %vx;
            for my $vm (_vms_start($c)) {
                my $in = $wl->_vm_info($def, $vm);
                for my $x ($wl->_vxlan_calls($vm, $fm, \%vx)) { _do($c, $fm, $from, $x->{script}, $x->{args}, "the VXLAN link on the source") }
                for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
                    my $r = _do($c, $fm, $from, 'mirror-assemble', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ], "the mirror of $vm->{name}/$d->{name} is assembled on the source again");
                    _fail($r->{rc} == 3 ? 'refused' : 'failed', "mirror-assemble $d->{mirror} on $from exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
                }
                my $q = $c->{dry} ? { rc => 0, stdout => '' } : _ask($c, $fm, $from, 'vm-status', [ $vm->{name} ]);
                if ($q->{rc} == 4) {
                    my $macs = [ @{ $c->{rvm}{ $vm->{name} }{macs} } ];
                    my $r = _do($c, $fm, $from, 'vm-define', HPS::Workload::_args_as_running($wl->_define_args($wl->layout, $vm, $in, $macs), $c->{rvm}{ $vm->{name} }{define}), 'the guest is defined on the source again with its MACs');
                    _fail('failed', "vm-define $vm->{name} on $from exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
                }
                next if !$c->{dry} && ($q->{stdout} // '') =~ /^VM \Q$vm->{name}\E running\s*$/m;
                if ($c->{cold}) {
                    my $r = _do($c, $fm, $from, 'vm-start', [ $vm->{name}, '--priority', $vm->{priority}, ($vm->{provides_storage} ? ('--provides-storage') : ()) ],
                        'a cold start from the disks: the saved memory is discarded (--cold)');
                    _fail('failed', "vm-start $vm->{name} on $from exited $r->{rc}: " . _last($r->{stderr})) unless $c->{dry} || $r->{rc} == 0;
                }
                else {
                    my $s = $c->{scratch}{ $vm->{name} };
                    my $r = _do($c, $fm, $from, 'vm-state-restore', [ $vm->{name}, '--leg', _leg($s) ], "the guest carries on where it was saved, on the source");
                    _fail($r->{rc} == 3 ? 'refused' : 'failed', "vm-state-restore $vm->{name} on $from exited $r->{rc}: " . _last($r->{stderr})
                        . ('. If the saved state cannot be read at all, --cold starts the guest from its disks (the memory is lost, as after a power cut)')) unless $c->{dry} || $r->{rc} == 0;
                }
            }
        });
    }
    $c->{in_window} = 0;
    # the guests run on the source again (or never left): the destination's admission to the disk legs is taken away (the source is
    # admitted again first, which makes the record name it, and the revoke is allowed); idempotent, so a re-run after a failure is safe
    $stg->("taking the admission of $to away", sub { _handover($c, $c->{old_init}, $c->{new_init}, $from) }) unless $old;
    $stg->('discarding the scratch volumes', sub { _drop_scratch($c) });
    return if $c->{dry};
    _vm_states($c, 'running');
    my $at_s = $wl->_stamp;
    $wl->_rec_update($name, sub ($r) { delete $r->{migrate_pending}; for my $vm (@{ $def->{vms} }) { $r->{vms}{ $vm->{name} }{resumed_at} = $at_s if $saved } });
    $wl->_event('notice', $name, 'done', "migrate $name ok: put back on $from after a migration to $to did not finish" . ($c->{cold} ? ' (cold start: the saved memory was discarded)' : '') . ", by $wl->{by}");
    return;
}

#=== output =====================================================================================================

sub render ($r) {
    my $o = $r->{dry_run} ? "Dry run: migrate $r->{name} from $r->{from} to $r->{to}; nothing is changed" . ($r->{back} ? ' (putting it back)' : '') . ".\n"
        : $r->{back} ? "migrate ok: workload $r->{name} put back on $r->{from}\n"
        : "migrate ok: workload $r->{name} migrated from $r->{from} to $r->{to}" . (defined $r->{pause_seconds} ? " (paused $r->{pause_seconds} s" . (defined $r->{seconds} ? ", total $r->{seconds} s" : '') . ')' : '') . "\n";
    if ($r->{dry_run}) {
        $o .= "  the nodes are asked read-only first (what they have, whether the destination can take the saved state); the verb goes on only if they answer and confirm\n";
        $o .= sprintf("  %d.%s on %s: %s %s%s\n", $_->{n}, $_->{paused} ? ' [paused]' : '', $_->{host}, $_->{script}, join(' ', @{ $_->{args} }), defined $_->{what} ? "  ($_->{what})" : '') for @{ $r->{plan} };
        $o .= "  [paused] marks the steps inside the pause (the guest is off from the start of vm-state-save to the end of vm-state-restore); every other step runs while it runs\n" if grep { $_->{paused} } @{ $r->{plan} };
        $o .= "  registry: $_\n" for @{ $r->{registry} };
    }
    $o .= "  note: $_\n" for @{ $r->{notes} };
    if (!$r->{dry_run} && @{ $r->{steps} || [] }) {
        $o .= "  steps (seconds each; [paused] marks the steps inside the pause, the run from the start of vm-state-save to the end of vm-state-restore):\n";
        $o .= sprintf("    %2d.%s %s on %s: %d s\n", $_ + 1, $r->{steps}[$_]{paused} ? ' [paused]' : '', $r->{steps}[$_]{script}, $r->{steps}[$_]{host}, $r->{steps}[$_]{seconds}) for 0 .. $#{ $r->{steps} };
    }
    return $o;
}

1;
