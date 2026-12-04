package HPS::Workload::Move;
# hps-workload move <name> [--to <host>] [--dry-run]: take a STOPPED workload, whose disks are all on storage hosts,
# to another compute host, so that the next start runs it there (docs/WORKLOADS.md "Move a stopped workload").
#
# It is an operator's verb and it is NOT the restart of guests after a host dies (docs/FEATURES.md, "Guest restart on
# another host": planned, and needs a confirmed fence, which is not designed). It refuses unless the old compute host
# ANSWERS and itself says that the guests are shut off (or not defined) and that none of their mirrors is assembled
# and none of their legs is logged in. There is no force, no timeout that goes on and no way round that: a host that
# does not answer is the fenced case, and this verb does not handle it.
#
# The order of the work, so that a failure cannot strand a workload (each step is safe to run again):
#   1. checks, all of them before anything changes: the record (every VM stopped, none suspended), the definition
#      and the record agree on one old host, no disk has a local leg, the target (the verb's --to, or HPS::Placement
#      for a tenant's workload), and every export of its disks (each is this workload's own: never adopted);
#   2. the old host is asked (read-only: vm-status per VM, mirror-status per mirror); anything but a clear
#      answer ends the verb with nothing changed;
#   3. the new host gets what create gives a host and start does not: the bridges (net-bridge-ensure, host key nets);
#      the VXLAN links are start's own and are made at every start;
#   4. the record is marked move_pending {from, to, at, by}: from here start, stop and the other verbs refuse
#      the workload until the move is finished (status, console and destroy still work);
#   5. vm-undefine of each VM on the old host (no stale domain with the same name and MACs is left; start
#      re-defines the guest on the new host from the record and the recorded MACs);
#   6. each export: iscsi-unexport (the node script iscsi-export only adds an ACL, nothing takes one away), then
#      iscsi-export for the new compute host's initiator alone, through HPS::Storage so the storage host's
#      storage_exports carries the new initiator (storage up re-exports from it);
#   7. the stored definition (compute_host of each VM) and the record (host, the image directory of the recorded
#      vm-define arguments, moved_from and moved_at; last_owner stays as history) are rewritten and the mark removed.
# A move that stops after step 4 says which state it is in; run it again with the same --to to finish it, or with
# --to <the old host> to put it back (exports for the old host's initiator, definition and record as they were).
#
# The workload's own lock (HPS::Workload::_workload_lock) and the define lock are held from the first read to the last write.
# A caller that holds the workload's lock passes it (lock => handle) and it is not taken again (drain, which stops, moves and
# starts a workload under one hold).
#
# After a move the workload's entries are taken out of the old host's drain record (HPS::Workload::Drain::forget_workload), so
# undrain does not act on a guest that is no longer there; the mark and the other entries stay.
#
# any_host (drain's option, never the verb's default): for a workload with no tenant and no --to, the host is chosen among every
# compute host of the registry (HPS::Placement::is_compute_host: TYPE has TCH) (_place_any): usable by HPS::Placement::host_state (paired, not powered off, not draining), not the old host,
# with the networks of the workload's VMs attached (host key nets), the checks of a target (registry problems, memory room), and
# the most free memory first, then the name. Without it an operator's workload needs --to.
#
# assume_stopped (with dry_run, drain's use): a VM recorded as running counts as stopped, so that the host the workload would go
# to, or the reason it cannot be moved, can be read before anything is stopped. It changes nothing and is not for a real move.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use Scalar::Util qw(blessed);
use HPS::Keysafe ();
use HPS::Allocation ();
use HPS::Capacity ();
use HPS::Placement ();
use HPS::Workload ();
use HPS::Workload::Tenant ();

my $HOST_RE = qr/\A[A-Za-z0-9][A-Za-z0-9_.:-]*\z/;
my $FENCED = 'A host that does not answer is the fenced case (the guests of a dead host), which this verb does not handle';

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub _refuse ($msg) { _fail('refused', $msg) }

sub _msg ($e) {
    my $m = ref $e && $e->can('message') ? $e->message : "$e";
    $m =~ s/\s+\z//;
    return $m;
}

sub _label ($wl, $mac, $fallback) {
    my $reg = $wl->{registry};
    return $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $fallback;
}

# move($wl, $name, to => HOST, dry_run => 0|1): {name, from, to, back, dry_run, moved, plan, registry, notes}.
# Dies (refused) with the reason when it will not move the workload; dies (failed or refused) at a step that
# stopped part way, saying in what state the workload is left. One event on the result.
sub move ($wl, $name, %a) {
    $wl->definition_path($name);    # the name check
    # The workload's lock for the whole move (no start, stop or destroy of it can overlap), then the define lock.
    my ($wlock, $lock);
    my $r = eval {
        unless ($a{dry_run}) { $wlock = $a{lock} // $wl->_workload_lock($name); $lock = $wl->_define_lock }
        _move($wl, $name, %a);
    };
    if (my $e = $@) {
        die $e unless blessed $e && $e->can('kind');
        my ($kind, $m) = ($e->kind, _msg($e));
        if ($kind ne 'usage') {
            my $word = $kind eq 'refused' ? 'refused' : 'failed';
            if ($a{dry_run}) { $wl->_log('notice', "move $name $word: $m") }
            else { $wl->_event($kind eq 'refused' ? 'notice' : 'warning', $name, $word, "move $name $word: $m (by $wl->{by})") }
        }
        die $e;
    }
    return $r;
}

# The definition's JSON as a hash, with every VM's compute_host set to $host, checked as any stored definition is.
sub _def_on ($wl, $name, $raw, $host) {
    my $copy = JSON::PP->new->utf8->decode(JSON::PP->new->utf8->canonical->encode($raw));
    $_->{compute_host} = $host for @{ $copy->{vms} };
    my $text = JSON::PP->new->utf8->canonical->pretty->encode($copy);
    return ($wl->_checked($name, $text, "the definition of $name on $host"), $copy);
}

sub _move ($wl, $name, %a) {
    my $reg = $wl->{registry};
    my $rec = $wl->record($name) // _refuse("workload '$name' has not been created (it has no registry record): there is nothing to move");
    my $def = $wl->load($name);
    my (undef, $text) = $wl->_read_definition($name);
    my $raw = JSON::PP->new->utf8->decode($text);
    my $mark = ref $rec->{move_pending} eq 'HASH' ? $rec->{move_pending} : undef;
    _refuse("workload '$name' is partly destroyed (iSCSI legs pending); finish it with destroy") if $rec->{destroy_pending};
    _refuse("--to '$a{to}' is not a host name or MAC") if defined $a{to} && $a{to} !~ $HOST_RE;

    #--- the record: every VM stopped
    my %rvm = ref $rec->{vms} eq 'HASH' ? %{ $rec->{vms} } : ();
    my %known = map { $_->{name} => 1 } @{ $def->{vms} };
    for my $v (sort keys %rvm) { _refuse("the record of workload '$name' has a VM ($v) the definition does not; put the definition right first") unless $known{$v} }
    for my $vm (@{ $def->{vms} }) {
        my $rv = $rvm{ $vm->{name} };
        _refuse("VM $vm->{name} of workload '$name' has no entry in its record") unless ref $rv eq 'HASH';
        my $s = $rv->{state} // 'unknown';
        $s = 'stopped' if $a{assume_stopped} && $a{dry_run} && $s eq 'running';
        _refuse("VM $vm->{name} is suspended (its memory is saved in " . ($rv->{state_file} // 'a state file on its compute host')
            . '); resume it and stop it, or destroy the workload: a move needs every VM stopped') if $s eq 'suspended';
        _refuse("VM $vm->{name} is recorded as $s, not stopped; stop it first (hps-workload stop $name)") unless $s eq 'stopped';
    }

    #--- the old host: the record's, and the definition agrees
    my (%from_mac, $from_name);
    for my $vm (@{ $def->{vms} }) {
        my $h = $rvm{ $vm->{name} }{host};
        _refuse("the record of VM $vm->{name} has no compute host") unless defined $h && !ref $h && length $h;
        my $m = eval { $wl->_mac($h) } // _refuse("the compute host '$h' of VM $vm->{name} is not a host in the registry");
        $from_mac{$m} = 1;
        $from_name //= $h;
    }
    _refuse("the VMs of workload '$name' are on more than one compute host; a move takes the whole workload from one host") if keys %from_mac > 1;
    my ($from_mac) = keys %from_mac;
    my $mark_to_mac;
    if ($mark) {
        my $fm = eval { $wl->_mac($mark->{from}) };
        _refuse("the mark of the unfinished move names '$mark->{from}' as the old host, which is not the record's host") unless defined $fm && $fm eq $from_mac;
        $mark_to_mac = eval { $wl->_mac($mark->{to}) } // _refuse("the mark of the unfinished move names '$mark->{to}', which is not a host in the registry");
    }
    for my $vm (@{ $def->{vms} }) {
        my $m = eval { $wl->_mac($vm->{compute}) } // _refuse("the definition's compute host '$vm->{compute}' of VM $vm->{name} is not a host in the registry");
        next if $m eq $from_mac || (defined $mark_to_mac && $m eq $mark_to_mac);
        _refuse("the record has VM $vm->{name} on '$from_name', the definition on '$vm->{compute}'; put one right first (hps-workload show-definition $name)");
    }

    #--- the disks: none local; the legs
    my (%legmac, @disk_hosts, %seen_host);
    for my $vm (@{ $def->{vms} }) {
        for my $d (@{ $vm->{disks} }) {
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

    #--- the target
    my $tenant = $def->{tenant};
    my $alloc = defined $tenant ? HPS::Allocation::get($reg, $wl->_cluster, $tenant) : undef;
    my @alloc_hosts = $alloc ? HPS::Allocation::hosts($alloc) : ();
    my %ctx = (def => $def, raw => $raw, legmac => \%legmac, disk_hosts => \@disk_hosts, alloc => $alloc, quiet => ($a{dry_run} ? 1 : 0));
    my ($to_name, $to_mac, $placed);
    my $notes = [];
    my $want = $a{to};
    if (defined $want) {
        $to_mac = eval { $wl->_mac($want) } // _refuse("--to '$want' is not a host in the registry");
        _refuse("a move to $mark->{to} is under way for workload '$name'; finish it with --to $mark->{to}, or put it back with --to $mark->{from}")
            if $mark && $to_mac ne $mark_to_mac && $to_mac ne $from_mac;
        $to_name = $want;
        for my $h (@alloc_hosts) { if ((eval { $wl->_mac($h) } // '') eq $to_mac) { $to_name = $h; last } }
    }
    elsif ($mark) { ($to_name, $to_mac) = ($mark->{to}, $mark_to_mac) }
    elsif ($alloc) {
        ($to_name, $to_mac) = _place($wl, $name, \%ctx, $from_mac, $alloc, \@alloc_hosts);
        $placed = 1;
    }
    elsif ($a{any_host}) {
        ($to_name, $to_mac) = _place_any($wl, $name, \%ctx, $from_mac);
        $placed = 1;
    }
    else { _refuse("workload '$name' is an operator's: its host is not chosen for it. Say where it goes with --to <host>") }
    my $back = $to_mac eq $from_mac ? 1 : 0;
    _refuse("host '$to_name' is the compute host of workload '$name' already") if $back && !$mark;
    my $from_label = _label($wl, $from_mac, $from_name);
    my $to_label = _label($wl, $to_mac, $to_name);
    unless ($placed) {
        my ($ok, $why) = HPS::Placement::host_state($wl, $to_name);
        _refuse("host '$to_name' cannot take a workload: it is $why") unless $ok;
        if ($alloc) {
            _refuse("host '$to_name' is not one of the compute hosts of the allocation of tenant $tenant (" . join(', ', @alloc_hosts) . ')')
                unless grep { (eval { $wl->_mac($_) } // '') eq $to_mac } @alloc_hosts;
        }
        my $why2 = _registry_problem($wl, \%ctx, $name, $to_name, $to_mac);
        _refuse("host '$to_name' cannot take workload '$name': $why2") if defined $why2;
        push @$notes, _room_and_labels($wl, $name, \%ctx, $to_name, $to_mac);
    }

    #--- the definition and the record as they will be, and what start will find
    my ($def_from) = _def_on($wl, $name, $raw, $from_name);
    my ($def_to, $raw_to) = _def_on($wl, $name, $raw, $to_name);
    my %img;    # VM => [old image path, new image path] (a disk-boot VM only)
    for my $vm (@{ $def_to->{vms} }) {
        my ($vf) = grep { $_->{name} eq $vm->{name} } @{ $def_from->{vms} };
        my ($inf, $int) = ($wl->_vm_info($def_from, $vf), $wl->_vm_info($def_to, $vm));
        $img{ $vm->{name} } = [ "$inf->{image_dir}/$vm->{image}.qcow2", "$int->{image_dir}/$vm->{image}.qcow2" ] if $vm->{boot} ne 'network';
        my $rv = $rvm{ $vm->{name} };
        _refuse("the record holds no MAC addresses for VM $vm->{name}: removing its guest from the old host would lose them. "
            . 'Start it once and stop it again, then move it') unless ref $rv->{macs} eq 'ARRAY' && @{ $rv->{macs} };
    }

    #--- the exports
    my $old_init = $reg->initiator_iqn($from_mac) // _refuse("the old compute host '$from_name' has no host name in the registry, so its iSCSI initiator name is unknown");
    my $new_init = $reg->initiator_iqn($to_mac) // _refuse("the compute host '$to_name' has no host name in the registry, so its iSCSI initiator name is unknown");
    my $want_init = $back ? $old_init : $new_init;
    # With a mark the exports may allow the old host, the host of the mark or the target (a move that stopped part way).
    my @allowed = ($old_init, ($mark ? (grep { defined } $new_init, $reg->initiator_iqn($mark_to_mac)) : ()));
    my @legs = _legs($wl, $name, $def, $rec, $mark, \@allowed, $want_init);
    # Where every leg has its export, start's re-define on the new host is tried now, on a copy of the record.
    unless (grep { $_->{action} eq 'export' } @legs) {
        for my $vm (@{ $def_to->{vms} }) {
            my $rv2 = _rec_after($rvm{ $vm->{name} }, $to_name, $img{ $vm->{name} });
            my $in = $wl->_vm_info($def_to, $vm);
            my $why = $wl->_redefine_mismatch($rv2, $vm, $in, $wl->_define_args($wl->layout, $vm, $in));
            _refuse("start could not re-define VM $vm->{name} on '$to_name' from the record: $why. Put that right first") if defined $why;
        }
    }

    #--- the plan
    my $out = { name => $name, from => $from_label, to => $to_label, back => $back, dry_run => $a{dry_run} ? 1 : 0, moved => 0, notes => $notes,
        initiator => $want_init };
    my (@plan, @registry);
    my $add = sub ($host, $script, $args, $what) { push @plan, { host => $host, script => $script, args => [@$args], what => $what } };
    my @asks;
    for my $vm (@{ $def->{vms} }) {
        push @asks, [ 'vm-status', [ $vm->{name} ] ];
        my $in = $wl->_vm_info($def, $vm);
        push @asks, [ 'mirror-status', [ $_->{mirror} ] ] for grep { $_->{mirrored} } @{ $in->{disks} };
    }
    $add->($from_label, @$_[ 0, 1 ], 'asked first, read-only: the move goes on only if the old host answers and confirms') for @asks;
    my @missing = _missing_nets($wl, $def_to, $to_mac);
    $add->($to_label, 'net-bridge-ensure', [], "the bridges for the nets " . join(', ', @missing) . ' (host key nets is set first)') if @missing;
    push @registry, "mark the record of $name: move_pending from $from_label to $to_label" unless $mark;
    unless ($back) {
        $add->($from_label, 'vm-undefine', [ $_->{name} ], 'the shut-off guest, so no stale domain with its name and MACs is left') for @{ $def->{vms} };
    }
    for my $l (@legs) {
        next if $l->{action} eq 'none';
        my $st = $wl->_st($l->{host});
        if ($l->{action} eq 'swap') {
            my $u = $st->plan('unexport', iqn => $l->{iqn})->[0];
            $add->($l->{host}, $u->{script}, $u->{args}, 'iscsi-export only adds an ACL, so the target is removed first (the guest is stopped)');
        }
        my $x = $st->plan('export', dataset => $l->{dataset}, iqn => $l->{iqn}, initiator => $want_init, portal => $l->{portal})->[0];
        $add->($l->{host}, $x->{script}, $x->{args}, "the export allows the initiator of $to_label alone; storage_exports of $l->{host} is updated");
    }
    push @registry, "rewrite compute_host of " . scalar(@{ $def->{vms} }) . " VM(s) in the stored definition: $to_name",
        "rewrite the record: host, the image directory of the vm-define arguments" . ($back ? '' : ', moved_from and moved_at') . '; last_owner stays',
        'remove the mark';
    $out->{plan} = [ map { { n => $_ + 1, %{ $plan[$_] } } } 0 .. $#plan ];
    $out->{registry} = \@registry;
    return $out if $a{dry_run};

    #--- 2. the old host is asked
    for my $q (@asks) {
        my ($script, $args) = @$q;
        my $r = $wl->{runner}->call(mac => $from_mac, script => $script, args => [@$args], input => undef);
        $wl->_log('info', "move $name: asked $from_label: $script @$args: exit " . ($r->{rc} // '?'));
        _confirm($from_label, $script, $args, $r);
    }
    $wl->_log('info', "move $name: $from_label confirmed: the guests are shut off or not defined and no mirror of theirs is assembled");

    #--- 3. the new host's bridges
    my $stage = sub ($label, $state, $code) {
        my $ok = eval { $code->(); 1 };
        return if $ok;
        my $e = $@;
        die $e unless blessed $e && $e->can('kind');
        _fail($e->kind, "move $name: $label: " . _msg($e) . ". $state");
    };
    my $quiet = "The old host is untouched and $name is startable on $from_label; run the move again to finish it.";
    $stage->("preparing $to_label", $quiet, sub { _prepare_nets($wl, $name, $def_to, $to_mac, $to_label) }) if @missing;

    #--- 4. the mark; the state is looked at once more
    $stage->('marking the record', $quiet, sub {
        my $now = $wl->record($name) // _refuse('the record disappeared');
        for my $vm (@{ $def->{vms} }) {
            my $rv = $now->{vms}{ $vm->{name} };
            _refuse("VM $vm->{name} is now recorded as " . ($rv->{state} // 'unknown') . ', not stopped; it was started while the move was prepared')
                unless ref $rv eq 'HASH' && ($rv->{state} // '') eq 'stopped' && ($rv->{host} // '') eq ($rvm{ $vm->{name} }{host} // '');
        }
        return if ref $now->{move_pending} eq 'HASH';
        $wl->_rec_update($name, sub ($r) { $r->{move_pending} = { from => $from_name, to => $to_name, at => $wl->_stamp, by => $wl->{by} } });
    });
    my $under = "The move is part done and the record is marked move_pending: start and the other verbs refuse $name until it is finished. "
        . "Run hps-workload move $name --to $to_name to finish it, or --to $from_name to put it back.";

    #--- 5. the guests leave the old host
    unless ($back) {
        for my $vm (@{ $def->{vms} }) {
            $stage->("vm-undefine of $vm->{name} on $from_label", $under, sub {
                my $r = $wl->{runner}->call(mac => $from_mac, script => 'vm-undefine', args => [ $vm->{name} ], input => undef);
                $wl->_log('info', "move $name: vm-undefine $vm->{name} on $from_label: exit $r->{rc}");
                _fail($r->{rc} == 3 ? 'refused' : 'failed', "vm-undefine $vm->{name} exited $r->{rc}: " . _last($r->{stderr})) if $r->{rc} != 0;
            });
        }
    }

    #--- 6. the exports
    for my $l (grep { $_->{action} ne 'none' } @legs) {
        $stage->("the export of $l->{iqn} on $l->{host}", $under, sub {
            my $st = $wl->_st($l->{host});
            $st->run('unexport', iqn => $l->{iqn}) if $l->{action} eq 'swap';
            $st->run('export', dataset => $l->{dataset}, iqn => $l->{iqn}, initiator => $want_init, portal => $l->{portal});
            $wl->_log('info', "move $name: $l->{iqn} on $l->{host} now allows $want_init alone");
        });
    }

    #--- 7. the definition, the record, the mark
    $stage->('rewriting the definition and the record', $under, sub {
        for my $vm (@{ $def_to->{vms} }) {
            my $rv2 = _rec_after($rvm{ $vm->{name} }, $to_name, $img{ $vm->{name} });
            my $in = $wl->_vm_info($def_to, $vm);
            my $why = $wl->_redefine_mismatch($rv2, $vm, $in, $wl->_define_args($wl->layout, $vm, $in));
            _refuse("start could not re-define VM $vm->{name} on '$to_name' from the record: $why") if defined $why;
        }
        my $same = !grep { ($_->{compute_host} // '') ne $to_name } @{ $raw->{vms} };
        unless ($same) {
            my $path = $wl->definition_path($name);
            $wl->_write_definition($name, $path, JSON::PP->new->utf8->canonical->pretty->encode($raw_to), 1);
        }
        my $at = $wl->_stamp;
        $wl->_rec_update($name, sub ($r) {
            for my $vm (@{ $def->{vms} }) {
                my $rv = $r->{vms}{ $vm->{name} };
                my $i = $img{ $vm->{name} };
                $rv->{define} = [ map { defined $i && $_ eq $i->[0] ? $i->[1] : $_ } @{ $rv->{define} } ] if ref $rv->{define} eq 'ARRAY';
                $rv->{host} = $to_name;
                @$rv{qw(moved_from moved_at)} = ($from_name, $at) unless $back;
            }
            delete $r->{move_pending};
        });
    });
    $out->{moved} = 1;
    unless ($back) {
        # Loaded here and not at the top: Drain uses this module, and two modules that load each other
        # at compile time redefine every sub of the one that was started first.
        require HPS::Workload::Drain;
        my $gone = eval { HPS::Workload::Drain::forget_workload($wl, $from_mac, $name) };
        if ($@) { $wl->_log('warning', "move $name: the drain record of $from_label could not be updated: " . _msg($@)) }
        elsif ($gone) {
            push @{ $out->{notes} }, "removed $gone entr" . ($gone == 1 ? 'y' : 'ies') . " of $name from the drain record of $from_label (the host stays marked)";
            $wl->_log('info', "move $name: removed $gone entr" . ($gone == 1 ? 'y' : 'ies') . " of the workload from the drain record of $from_label");
        }
    }
    push @{ $out->{notes} }, "start it with: hps-workload start $name (it re-defines the guest on $to_label, with its recorded MACs)";
    $wl->_event('notice', $name, 'done', $back
        ? "move $name ok: put back on $to_label after a move to another host did not finish, by $wl->{by}"
        : "move $name ok: moved from $from_label to $to_label by $wl->{by}");
    return $out;
}

sub _last ($text) {
    my ($l) = reverse grep { length } split /\n/, ($text // '');
    return defined $l ? $l : 'no reason given';
}

# The record of a VM as it will be after the move: host and the recorded vm-define arguments with the new image path.
sub _rec_after ($rv, $to_name, $img) {
    my %c = %$rv;
    $c{host} = $to_name;
    $c{define} = [ map { defined $img && $_ eq $img->[0] ? $img->[1] : $_ } @{ $c{define} } ] if ref $c{define} eq 'ARRAY';
    return \%c;
}

# Why a host cannot carry the workload that the registry can tell (read-only): undef when it can.
sub _registry_problem ($wl, $ctx, $name, $host, $mac) {
    return "it holds a leg of the workload's disks ($ctx->{legmac}{$mac}); a guest there would have a disk on its own host"
        if exists $ctx->{legmac}{$mac};
    my ($p, $why) = HPS::Workload::Tenant::storage_portals($wl, { host => $host, disk_hosts => $ctx->{disk_hosts} });
    return "it has no address on the storage networks the legs need: $why" unless $p;
    my ($def2) = eval { _def_on($wl, $name, $ctx->{raw}, $host) };
    return "the definition does not hold on it: " . _msg($@) unless $def2;
    for my $vm (@{ $def2->{vms} }) {
        eval { $wl->_vxlan_calls($vm, $mac, {}); 1 } or return _msg($@);
    }
    return;
}

# The memory room (the rule of HPS::Capacity::check_room: the node's guest memory limit minus what the other stored
# definitions commit there, a limit that cannot be read is no room), apart_from and needs of the stored definition.
# Dies (refused); returns notes.
sub _room_and_labels ($wl, $name, $ctx, $host, $mac) {
    my $def = $ctx->{def};
    my ($def2, $raw2) = _def_on($wl, $name, $ctx->{raw}, $host);
    my $new = HPS::Capacity::summarise($name, HPS::Capacity::as_running($wl, $name, $raw2));    # the destination must hold what the machine has now
    my ($lim, $why) = HPS::Capacity::host_limits($wl, $mac);
    _refuse("host '$host': the memory it gives guests cannot be read ($why), so there is no way to say it has room") unless $lim && defined $lim->{mem_mib};
    my $have = 0;
    for my $d (@{ HPS::Capacity::definitions($wl) }) {
        next if $d->{name} eq $name;
        for my $vm (@{ $d->{vms} }) { $have += $vm->{mem_mib} if (eval { $wl->_mac($vm->{host}) } // '') eq $mac }
    }
    _refuse("host '$host' has no room: memory $have MiB committed and $new->{mem_mib} MiB requested exceed the $lim->{mem_mib} MiB it gives guests")
        if $have + $new->{mem_mib} > $lim->{mem_mib};
    my $have_max = 0;
    for my $d (@{ HPS::Capacity::definitions($wl) }) {
        next if $d->{name} eq $name;
        for my $vm (@{ $d->{vms} }) { $have_max += $vm->{mem_max_mib} // $vm->{mem_mib} if (eval { $wl->_mac($vm->{host}) } // '') eq $mac }
    }
    my $new_max = 0;
    $new_max += $_->{mem_max_mib} // $_->{mem_mib} for @{ $new->{vms} };
    my $over = HPS::Capacity::max_refusal($wl, $host, $lim->{mem_mib}, $have_max, $new_max);
    _refuse("host '$host' has no room: " . ($over =~ s/\Acompute host \S+: //r)) if defined $over;
    my @notes;
    push @notes, HPS::Placement::check_apart($wl, $name, $new, $def->{apart_from}) if $def->{apart_from};
    HPS::Placement::check_needs($wl, $name, $new, $def->{needs}) if $def->{needs};
    return @notes;
}

# A tenant's workload with no --to: HPS::Placement among the allocation's hosts, the current one left out.
sub _place ($wl, $name, $ctx, $from_mac, $alloc, $hosts) {
    my (@cand, @detail);
    for my $h (@$hosts) {
        my $m = eval { $wl->_mac($h) };
        if (!defined $m) { push @detail, "$h: not a host in the registry"; next }
        if ($m eq $from_mac) { push @detail, "$h: the workload is on it"; next }
        my $why = _registry_problem($wl, $ctx, $name, $h, $m);
        if (defined $why) { push @detail, "$h: $why"; next }
        push @cand, $h;
    }
    _refuse("no other host of the allocation can take workload '$name': " . (@detail ? join('; ', @detail) : 'the allocation names no other compute host')
        . '. Say where it goes with --to <host> when the host is not one of the allocation')
        unless @cand;
    my $mem = 0;
    my $now_vms = HPS::Capacity::as_running($wl, $name, $ctx->{def})->{vms};    # what the machine has now, not a NEXT START figure
    $mem += HPS::Capacity::vm_memory_mib($_) for @$now_vms;    # the memory of a machine counts its memory disks
    my $mem_max = 0;
    $mem_max += HPS::Capacity::vm_memory_max_mib($_) for @$now_vms;
    my $def = $ctx->{def};
    my $chosen = HPS::Placement::assign($wl, tenant => $def->{tenant}, name => $name, hosts => \@cand, vms => [ { name => $name, mem_mib => $mem, mem_max_mib => $mem_max } ],
        apart_from => $def->{apart_from}, needs => $def->{needs}, verb => 'move', operator => 1, quiet => $ctx->{quiet});
    my $h = $chosen->{$name};
    return ($h, $wl->_mac($h));
}

# A workload with no tenant, for drain only (any_host): every host of the registry is looked at, one that is not a compute host (TYPE without TCH), the old one and every draining,
# unpaired or powered-off host left out, and so is one without the networks the VMs name attached, with a registry problem or
# without memory room. Of the rest the one with the most memory left (limit less what the stored definitions commit), then the name.
# Dies (refused) naming each host's reason when none can take it.
sub _place_any ($wl, $name, $ctx, $from_mac) {
    my $reg = $wl->{registry};
    my (@ok, @detail);
    my %u;
    my $layout = $wl->layout;
    my @nets = grep { !HPS::Vxlan::is_vxlan($layout, $_) } grep { !$u{$_}++ } map { @{ $_->{nets} } } @{ $ctx->{def}{vms} };
    for my $m (sort $reg->host_list_all) {
        my $h = $reg->host_exists($m, 'HOSTNAME') ? $reg->host_get($m, 'HOSTNAME') : $m;
        if ($m eq $from_mac) { push @detail, "$h: the workload is on it"; next }
        if (!HPS::Placement::is_compute_host($reg, $m)) { push @detail, "$h: is not a compute host"; next }
        my ($ok, $why) = HPS::Placement::host_state($wl, $m);
        if (!$ok) { push @detail, "$h: $why"; next }
        my %have = map { $_ => 1 } @{ $wl->_attached($m) };
        my @lack = grep { !$have{$_} } @nets;
        if (@lack) { push @detail, "$h: it does not have the network" . (@lack == 1 ? ' ' : 's ') . join(', ', @lack) . ' attached (host key nets)'; next }
        my $prob = _registry_problem($wl, $ctx, $name, $h, $m);
        if (defined $prob) { push @detail, "$h: $prob"; next }
        my $room = eval { _room_and_labels($wl, $name, $ctx, $h, $m); 1 };
        if (!$room) {
            my $e = _msg($@);
            $e =~ s/\Ahost '\Q$h\E'\s*//;
            push @detail, "$h: $e";
            next;
        }
        my ($lim) = HPS::Capacity::host_limits($wl, $m);
        my $committed = 0;
        for my $d (@{ HPS::Capacity::definitions($wl) }) {
            next if $d->{name} eq $name;
            for my $vm (@{ $d->{vms} }) { $committed += $vm->{mem_mib} if (eval { $wl->_mac($vm->{host}) } // '') eq $m }
        }
        push @ok, { name => $h, mac => $m, left => $lim->{mem_mib} - $committed };
    }
    _refuse("no host of the cluster can take workload '$name': " . join('; ', @detail)) unless @ok;
    my ($best) = sort { $b->{left} <=> $a->{left} || $a->{name} cmp $b->{name} } @ok;
    $wl->_event('notice', $name, 'done', "move $name: chose $best->{name} among the hosts of the cluster ($best->{left} MiB of guest memory left) (by $wl->{by})") unless $ctx->{quiet};
    return ($best->{name}, $best->{mac});
}

# The legs of the workload and what each export needs: [{vm, disk, host, iqn, dataset, portal, managed, action}], action
# none (it allows the wanted initiator alone), swap (unexport, then export) or export (nothing is exported now: a move that
# stopped between the two). Dies (refused) for an export that is not recorded as this workload's: it is never adopted.
sub _legs ($wl, $name, $def, $rec, $mark, $allowed, $want_init) {
    my @out;
    for my $vm (@{ $def->{vms} }) {
        my $rv = $rec->{vms}{ $vm->{name} };
        for my $d (@{ $vm->{disks} }) {
            my $recd = ref $rv->{disks} eq 'HASH' ? $rv->{disks}{ $d->{name} } : undef;
            my @remote = ref $recd eq 'HASH' && ref $recd->{remote} eq 'ARRAY' ? @{ $recd->{remote} } : ();
            my @specs = ref $recd eq 'HASH' && ref $recd->{legs} eq 'ARRAY' ? @{ $recd->{legs} } : ();
            for my $li (0 .. $#{ $d->{legs} }) {
                my $l = $d->{legs}[$li];
                my ($r) = grep { ($_->{iqn} // '') eq $l->{iqn} } @remote;
                my $where = "disk $d->{name} of VM $vm->{name}, iqn $l->{iqn}";
                my $dataset = $r ? $r->{dataset} : ($l->{managed} ? $wl->_managed_dataset($def, $vm, $d, $l) : undef);
                my ($portal) = defined $specs[$li] && $specs[$li] =~ /\Aiscsi:([^:]+):/ ? ($1) : ();
                $portal //= $r->{portal} // $l->{portal};
                my $st = eval { $wl->_st($l->{host}) }
                    or _refuse("$where: the storage host '$l->{host}' is not in the registry, so its export cannot be changed from here and the disk cannot follow the guest");
                my @ex = eval { $st->exports };
                _refuse("$where: the exports of '$l->{host}' cannot be read: " . _msg($@)) if $@;
                _refuse("$where: no zvol is recorded for it, so the export cannot be shown to be this workload's (it is not adopted)") unless defined $dataset;
                _refuse("$where: the zvol $dataset is exported as another iqn on '$l->{host}'; it is not adopted") if grep { $_->{zvol} eq $dataset && $_->{iqn} ne $l->{iqn} } @ex;
                my ($e) = grep { $_->{iqn} eq $l->{iqn} } @ex;
                my $action;
                if (!$e) {
                    _refuse("$where: '$l->{host}' has no export of it recorded in storage_exports; a target that is not recorded as this workload's is not adopted") unless $mark;
                    $action = 'export';
                }
                else {
                    _refuse("$where: the export on '$l->{host}' is for the zvol $e->{zvol}, not $dataset; it is not adopted") if $e->{zvol} ne $dataset;
                    my %ok = map { $_ => 1 } @$allowed;
                    _refuse("$where: the export on '$l->{host}' allows $e->{initiator}, which is not the old compute host's initiator: it is not recorded as this workload's and is not adopted")
                        unless $ok{ $e->{initiator} };
                    $portal = $e->{portal};
                    $action = $e->{initiator} eq $want_init ? 'none' : 'swap';
                }
                _refuse("$where: no portal is recorded for it") unless defined $portal;
                push @out, { vm => $vm->{name}, disk => $d->{name}, host => $l->{host}, iqn => $l->{iqn}, dataset => $dataset, portal => $portal,
                    managed => ($l->{managed} ? 1 : 0), action => $action };
            }
        }
    }
    return @out;
}

# The nets of the workload's VMs the host has no bridge for yet (create's own test; a vxlan net is start's).
sub _missing_nets ($wl, $def, $mac) {
    my $layout = $wl->layout;
    my @have = @{ $wl->_attached($mac) };
    my (@m, %u);
    for my $vm (@{ $def->{vms} }) {
        for my $n (@{ $vm->{nets} }) {
            next if HPS::Vxlan::is_vxlan($layout, $n) || (grep { $_ eq $n } @have) || $u{$n}++;
            push @m, $n;
        }
    }
    return @m;
}

# net-bridge-ensure on the new host as create makes it: the host key nets is set for the call and put back if the call fails.
sub _prepare_nets ($wl, $name, $def, $mac, $label) {
    my @missing = _missing_nets($wl, $def, $mac);
    return unless @missing;
    my $reg = $wl->{registry};
    my $prev = $reg->host_exists($mac, 'nets') ? $reg->host_get_json($mac, 'nets') : undef;
    $reg->host_set($mac, 'nets', [ @{ $wl->_attached($mac) }, @missing ]);
    my $r = $wl->{runner}->call(mac => $mac, script => 'net-bridge-ensure', args => [], input => undef);
    $wl->_log('info', "move $name: net-bridge-ensure on $label: exit $r->{rc}");
    return if $r->{rc} == 0;
    defined $prev ? $reg->host_set($mac, 'nets', $prev) : $reg->host_unset($mac, 'nets');
    _fail('failed', "net-bridge-ensure exited $r->{rc}: " . _last($r->{stderr}));
}

# What the old host said, against what a move needs it to say. Anything but a plain answer is a refusal; a host that did
# not answer says so in the words of the fenced case.
sub _confirm ($host, $script, $args, $r) {
    my $what = "$script @$args on $host";
    my $rc = $r->{rc} // 1;
    my ($out, $err) = ($r->{stdout} // '', $r->{stderr} // '');
    if ($script eq 'vm-status') {
        my $vm = $args->[0];
        if ($rc == 0) {
            my ($state) = $out =~ /^VM \Q$vm\E (.+?)\s*$/m;
            _refuse("the old compute host $host did not confirm: its answer to $what has no state line for $vm") unless defined $state;
            _refuse("the old compute host $host says VM $vm is '$state', not shut off; nothing was changed") unless $state eq 'shut off';
            return;
        }
        return if $rc == 4 && $err =~ /\Q$vm\E is not defined/;
    }
    else {
        my $m = $args->[0];
        if ($rc == 0) {
            my ($state) = $out =~ /^MIRROR \Q$m\E (\S+)\s*$/m;
            _refuse("the old compute host $host did not confirm: its answer to $what has no MIRROR line") unless defined $state;
            _refuse("the old compute host $host says mirror $m is $state, not absent: it still holds the disk; nothing was changed") unless $state eq 'absent';
            my ($arr) = $out =~ /^ARRAY \Q$m\E array_state=(\S+)\s*$/m;
            _refuse("the old compute host $host says the array of mirror $m is $arr, not absent: it still holds the disk; nothing was changed") if defined $arr && $arr ne 'absent';
            _refuse("the old compute host $host still has an iSCSI session for a leg of mirror $m; nothing was changed") if $out =~ /^LEGSTATE \S+ session=logged-in\b/m;
            return;
        }
        return if $rc == 3 && $err =~ /is not a mirror on this node/;
    }
    _refuse("the old compute host $host did not answer $what usably (exit $rc: " . _last($err) . "); nothing was changed. $FENCED.");
}

#=== output ======================================================================================

sub render ($r) {
    my $o = $r->{dry_run} ? "Dry run: move $r->{name} from $r->{from} to $r->{to}; nothing is changed.\n"
        : $r->{back} ? "move ok: workload $r->{name} put back on $r->{to}\n"
        : "move ok: workload $r->{name} moved from $r->{from} to $r->{to}\n";
    if ($r->{dry_run}) {
        $o .= "  the old host is asked first; the move goes on only if it answers and confirms (a host that does not answer is the fenced case, which this verb does not handle)\n";
        $o .= sprintf("  %d. on %s: %s %s%s\n", $_->{n}, $_->{host}, $_->{script}, join(' ', @{ $_->{args} }), defined $_->{what} ? "  ($_->{what})" : '') for @{ $r->{plan} };
        $o .= "  registry: $_\n" for @{ $r->{registry} };
    }
    $o .= "  note: $_\n" for @{ $r->{notes} };
    return $o;
}

1;
