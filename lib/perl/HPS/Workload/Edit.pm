package HPS::Workload::Edit;
# define --replace of a machine that exists (docs/WORKLOADS.md "Editing the definition of a machine that exists").
#
# The stand taken here: a machine changes over its life, and the stored definition follows it. It is the current description
# of the machine, not the record of how it was born. Nothing here assumes that an existing machine equals what create would
# make from its definition today: the image of a machine that exists is never written again by an edit.
#
# Every field that differs between the stored definition and the new one is put in exactly one class:
#   LIVE        applied now. A running guest is changed with KVM's own tools (node script vm-nic-set: virsh update-device,
#               attach-device, detach-device, domif-setlink, each with --live --config so the guest and its persistent
#               definition agree); a stopped one is defined again from the record at its next start, which this edit has
#               already rewritten (the card's MAC, the DHCP reservation, the DNS names). The record is changed in both.
#   NEXT START  stored now, applied by start, which defines a shut-off guest again (vm-define --replace, the MACs kept)
#               when what it was defined with differs from the definition. A running guest keeps its settings until then.
#   STORED      stored now, read from the definition when it is used (start order, autostart, placement, the DNS and the egress
#               declarations) or only at the next create (a seed, the access keys: they are on the disk already).
#   REFUSED     a change that destroys or risks data, or that cannot be applied to a machine that exists. The field, the reason
#               and what to do instead are named; one refused field refuses the whole edit and nothing changes.
# No step of an edit touches a disk: no zvol, export, mirror, image or wipe call.
#
# The order of an edit that changes cards: the nodes are asked (read-only: vm-status), the new bridges are ensured, the record is
# marked nets_pending, the guests are changed, then the stored definition, the DHCP reservations and DNS names, and the record
# (with the mark removed) are written. A failure leaves the mark; the same define --replace run again finishes it (a running
# guest is read as it is, so a card already moved is not moved twice), and a guest that was stopped meanwhile is applied
# directly. A card is identified by its place in nets: card i keeps its MAC whatever network it is moved to; its DHCP reservation
# stays only while the network is the same. Cards past the new length are removed (MAC, reservation and names with them); cards
# past the old length are new (a new MAC, as libvirt makes them: 52:54:00:...).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();
use HPS::NodeAnswer ();

my $J = JSON::PP->new->canonical->allow_nonref;

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }
sub _j ($v) { return defined $v ? $J->encode($v) : 'null' }
sub _same ($a, $b) { return _j($a) eq _j($b) }
sub _msg ($e) { my $m = ref $e && $e->can('message') ? $e->message : "$e"; $m =~ s/\s+\z//; return $m }

my %STORED_TOP = map { $_ => 1 } qw(project class flavour egress dns apart_from needs access);
my %VM_CLASS = (priority => 'STORED', provides_network => 'STORED', boot_server => 'STORED', seed => 'STORED',
    memory_mib => 'NEXT START', vcpus => 'NEXT START', memory_max_mib => 'NEXT START', vcpus_max => 'NEXT START', cpu_weight => 'NEXT START', cpu_max_pct => 'NEXT START',
    mem_hard_limit_mib => 'NEXT START', io_weight => 'NEXT START', hardware => 'NEXT START', boot_nic => 'NEXT START');
my %VM_WHY = (
    seed => 'the seed is on the disk already; an edit is used at the next create',
    memory_max_mib => 'the maximum is written into the guest when it is defined (<memory>; the balloon works up to it); a running guest has the one it was started with, nothing is restarted for the edit',
    vcpus_max => 'the maximum is written into the guest when it is defined (<vcpu>); a running guest has the one it was started with, nothing is restarted for the edit',
    hardware => 'the hardware of a guest is defined when it starts',
    provides_network => 'read at autostart', priority => 'read at start', boot_server => 'read at autostart and start',
);
my %VM_REFUSE = (
    boot => [ 'the way a machine boots cannot change on a machine that exists', 'destroy it and create it again' ],
    image => [ 'a machine that exists is never written from an image again by an edit: its system disk is its own', 'destroy it and create it again from the new image (its kept disks stay)' ],
    compute => [ 'a machine moves to another host with the move verb, which also moves its disks\' exports', 'hps-workload move <name> --to <host>' ],
);

sub _ch ($field, $class, $was, $now, %x) { return { field => $field, class => $class, was => $was, now => $now, %x } }
sub _refuse_ch ($field, $was, $now, $why, $instead) { return _ch($field, 'REFUSED', $was, $now, why => $why, instead => $instead) }

# _running_max($rv, $memory): what the running guest was defined with as its maximum: the --memory-max (--vcpus-max) of the recorded vm-define,
# else its --memory (--vcpus), which is no headroom; undef when the record holds no vm-define.
sub _running_max ($rv, $memory) {
    return unless ref $rv eq 'HASH' && ref $rv->{define} eq 'ARRAY';
    my %a;
    for (my $i = 0; $i < @{ $rv->{define} } - 1; $i++) { $a{ $rv->{define}[$i] } = $rv->{define}[ $i + 1 ] if $rv->{define}[$i] =~ /\A--(?:memory|vcpus)(?:-max)?\z/ }
    return $memory ? ($a{'--memory-max'} // $a{'--memory'}) : ($a{'--vcpus-max'} // $a{'--vcpus'});
}

# _resource_change($p, $k, $o, $v, $rv): the change of memory_mib or vcpus of one machine (IPS-50). LIVE on a running guest when the figure is within
# the maximum the guest was defined with (CPUs: only upward; memory has the floor of 256 MiB in the definition already), applied by the node script vm-resources-set with a
# read-back; NEXT START otherwise, and the reason names the maximum.
sub _resource_change ($p, $k, $o, $v, $rv) {
    my ($was, $now) = ($o->{$k}, $v->{$k});
    my $mem = $k eq 'memory_mib';
    my $f = "$p $k";
    my $unit = $mem ? ' MiB' : ' CPUs';
    my $running = ref $rv eq 'HASH' && ($rv->{state} // '') eq 'running';
    return _ch($f, 'NEXT START', $was, $now, why => 'the machine is not running: it has the figure from its definition when it is next defined and started') unless $running;
    my $max = _running_max($rv, $mem);
    return _ch($f, 'NEXT START', $was, $now, why => 'the record holds no vm-define of this machine, so its maximum is not known: it has the figure at its next start') unless defined $max;
    my $field = $mem ? 'memory_max_mib' : 'vcpus_max';
    my $headroom = $max > ($mem ? $was : $was) ? '' : ' (it was defined with a maximum equal to its figure: no headroom)';
    return _ch($f, 'NEXT START', $was, $now, why => "above the maximum the running guest was defined with ($max$unit)$headroom: the guest has $field from its next definition, so set $field too and it has both at its next stop and start")
        if $now > $max;
    return _ch($f, 'NEXT START', $was, $now, why => 'taking CPUs away from a running guest is not done live: libvirt\'s manual says a hypervisor may refuse to disable some vCPUs and the guest has to give each one up; the guest has it at its next stop and start')
        if !$mem && $now < $was;
    return _ch($f, 'LIVE', $was, $now, res => { vm => $o->{name}, field => $k, mem => ($mem ? 1 : 0), from => $was, to => $now, max => $max }, why => $mem
        ? ($now > $was ? "applied now with virsh setmem --live (the balloon), within the maximum of $max MiB; the node reads the balloon back"
            : "applied now as a request to the guest's balloon (virsh setmem --live): the guest gives back what it can, the answer says how much, nothing is forced")
        : "applied now with virsh setvcpus --live, within the maximum of $max CPUs; the guest must bring the added CPUs online");
}

# classify($wl, $name, $old, $new, $rec): ([changes], {vm => net change}). $old and $new are checked definitions.
sub classify ($wl, $name, $old, $new, $rec) {
    my @c;
    for my $k (sort keys %STORED_TOP) {
        next if _same($old->{$k}, $new->{$k});
        push @c, _ch($k, 'STORED', $old->{$k}, $new->{$k}, why => $k eq 'access' ? 'the keys and the console flag are in the seed written at create; an edit is used at the next create' : $k eq 'class' ? 'the record follows' : $k eq 'apart_from' || $k eq 'needs' ? 'placement of this machine changes at its next move' : 'a declaration read from the definition');
    }
    push @c, _refuse_ch('tenant', $old->{tenant}, $new->{tenant}, 'the owner label of a machine that exists', "hps-workload set $name --tenant <T>") unless _same($old->{tenant}, $new->{tenant});
    my %ov = map { $_->{name} => $_ } @{ $old->{vms} };
    my %nv = map { $_->{name} => $_ } @{ $new->{vms} };
    for my $n (sort keys %ov) { push @c, _refuse_ch("vm $n", 'present', 'removed', 'a machine of the workload that exists cannot be taken out of it', 'hps-workload destroy, then define again') unless $nv{$n} }
    for my $n (sort keys %nv) { push @c, _refuse_ch("vm $n", 'absent', 'added', 'a machine added to a workload that exists is made by create, which would write its disks', 'define it as a workload of its own') unless $ov{$n} }
    my %netch;
    for my $n (sort grep { $nv{$_} } keys %ov) {
        my ($o, $v) = ($ov{$n}, $nv{$n});
        my $p = "vm $n";
        for my $k (sort keys %VM_REFUSE) {
            push @c, _refuse_ch("$p $k", $o->{$k}, $v->{$k}, @{ $VM_REFUSE{$k} }) unless _same($o->{$k}, $v->{$k});
        }
        for my $k (sort keys %VM_CLASS) {
            next if _same($o->{$k}, $v->{$k});
            if ($k eq 'memory_mib' || $k eq 'vcpus') { push @c, _resource_change($p, $k, $o, $v, $rec->{vms}{$n}); next }
            push @c, _ch("$p $k", $VM_CLASS{$k}, $o->{$k}, $v->{$k}, (defined $VM_WHY{$k} ? (why => $VM_WHY{$k}) : ()));
        }
        push @c, _disks($wl, $p, $name, $o, $v, $rec->{vms}{$n}, $rec->{disks_pending});
        unless (ref $rec->{vms}{$n} eq 'HASH') { push @c, _refuse_ch("$p nets", undef, undef, 'the record of the workload has no entry for this machine', 'hps-workload status ' . $name); next }
        my ($nc, @nr) = _nets($wl, $name, $p, $o, $v, $rec->{vms}{$n}, $new->{tenant});
        push @c, @nr;
        if ($nc) { $netch{$n} = $nc; push @c, $nc->{change} }
    }
    return (\@c, \%netch);
}

# The place of a disk in the guest decides its device and its serial (vm-define: vda, vdb ... and <vm>-d<N>); a disk added to a machine that exists is put
# after the disks it has, never between them. At most vm-define's own limit (MAX_DISKS) a guest.
my $MAX_DISKS = 8;

# _disks($wl, $p, $name, $o, $v, $rv, $pend): the changes of the disks of one VM. $rv is the VM's entry of the record, $pend the record's disks_pending mark.
# A disk the new definition has and the stored one lacks is ADDED: LIVE on a running guest (volumes made, the disk handed to the guest), NEXT START on
# a stopped one (volumes made, the guest defined again with it at its next start); one that was added by an edit that stopped part way (the mark names it,
# the stored definition has it already) is finished the same way, and one the new definition no longer has is backed out: only the volumes the
# edit made, nothing else. Any other disk change is as it was: a removal, a size reduction, legs, keep, host_disk and memory are REFUSED.
sub _disks ($wl, $p, $name, $o, $v, $rv, $pend) {
    $o = { %$o };
    my (@c, %od, %nd);
    %od = map { $_->{name} => $_ } @{ $o->{disks} };
    %nd = map { $_->{name} => $_ } @{ $v->{disks} };
    my %pend = ref $pend eq 'HASH' && ref $pend->{vms}{ $v->{name} } eq 'ARRAY' ? map { $_->{disk} => $_ } @{ $pend->{vms}{ $v->{name} } } : ();
    my $state = ref $rv eq 'HASH' ? ($rv->{state} // '') : '';
    my $live = $state eq 'running';
    my $mode = $live ? 'LIVE' : 'NEXT START';
    for my $d (sort keys %od) {
        next if $nd{$d};
        if ($pend{$d}) {
            push @c, _ch("$p disk $d", $mode, 'present', 'removed', why => 'backing out an earlier edit that stopped part way: the volumes it made are removed (a kept disk it attached is left as it was), no disk the machine had before is touched', back_out => { vm => $v->{name}, disk => $d });
            next;
        }
        push @c, _refuse_ch("$p disk $d", 'present', 'removed', 'a disk is never removed by an edit: its data would be lost', "hps-workload destroy (a kept disk stays; drop-disk removes it)");
    }
    my @new = grep { !$od{$_->{name}} || $pend{$_->{name}} } @{ $v->{disks} };
    if (@new) {
        my @pos = map { $_->{name} } @{ $v->{disks} };
        my %pos = map { $pos[$_] => $_ + 1 } 0 .. $#pos;
        my @was = map { $_->{name} } grep { !$pend{ $_->{name} } } @{ $o->{disks} };
        my $appended = !grep { ($pos[$_] // '') ne $was[$_] } 0 .. $#was;
        my %kept = map { ("$_->{vm}/$_->{disk}" => $_) } $wl->kept_disks($name);
        for my $nd (@new) {
            my $d = $nd->{name};
            my $q = "$p disk $d";
            if (defined $nd->{memory} || defined $nd->{host_disk}) {
                push @c, _refuse_ch($q, 'absent', 'added', 'a disk held in memory, or a whole disk of the host, is not added to a machine that exists: it is defined with the machine', 'destroy and create, or define the machine with it first');
                next;
            }
            if (!$appended) {
                push @c, _refuse_ch($q, 'absent', 'added', 'it would take the place of a disk the machine has: the place of a disk in the guest is its device and its serial, which an edit never changes', 'list the new disk after the disks the machine has');
                next;
            }
            if (@{ $v->{disks} } > $MAX_DISKS) {
                push @c, _refuse_ch($q, 'absent', 'added', "a guest has at most $MAX_DISKS disks", 'a disk the machine does not need is not added');
                next;
            }
            unless ($state =~ /\A(?:running|defined|stopped)\z/ || $pend{$d}) {
                push @c, _refuse_ch($q, 'absent', 'added', 'the machine is ' . (length $state ? $state : 'in no state the record knows') . ': a disk is added to a running machine or a stopped one', 'hps-workload resume, or stop it, then define --replace');
                next;
            }
            my $n = $pos{$d};
            my $att = $kept{"$v->{name}/$d"} && $nd->{keep};
            push @c, _ch($q, $mode, $pend{$d} ? 'part added' : 'absent', 'added',
                why => ($live ? 'the volumes are made on the storage hosts, then the disk is handed to the running guest' : 'the volumes are made on the storage hosts and the guest is defined again with the disk at its next start')
                    . " (disk $n of the guest, serial $v->{name}-d$n); no existing disk is touched"
                    . ($att ? '; the volumes kept for this disk are attached, nothing is made or written to them' : '')
                    . ($pend{$d} ? '; finishing an earlier edit that stopped part way' : ''),
                add_disk => { vm => $v->{name}, disk => $d, position => $n, attach => $att ? 1 : 0, mode => $live ? 'live' : 'stopped' });
        }
    }
    for my $d (sort grep { $nd{$_} } keys %od) {
        my ($a, $b) = ($od{$d}, $nd{$d});
        my $q = "$p disk $d";
        for my $k (qw(legs keep host_disk memory)) {
            push @c, _refuse_ch("$q $k", $a->{$k}, $b->{$k}, "a disk's $k cannot change on a machine that exists: it would move, drop or risk its data", 'destroy and create (a kept disk keeps its data)') unless _same($a->{$k}, $b->{$k});
        }
        unless (_same($a->{size}, $b->{size})) {
            push @c, _refuse_ch("$q size", $a->{size}, $b->{size}, 'a disk is grown with its own verb and never shrunk', "hps-workload grow-disk $name $o->{name} $d <new size>");
        }
        for my $k (qw(iops_max mbps_max)) {
            push @c, _ch("$q $k", 'NEXT START', $a->{$k}, $b->{$k}, why => 'applied when the guest is next defined from the definition (start, shut off)') unless _same($a->{$k}, $b->{$k});
        }
    }
    return @c;
}

# --- disks added to a machine that exists -----------------------------------------------------------------------------------------------------------
# The order of an edit that adds disks: the nodes are asked (read-only: vm-status, and for a running guest vm-disk-add --probe: the node has the script and
# the guest has a free slot), the networks are changed (above), then the record is marked disks_pending with the new disks (their device, mirror, legs and
# volumes) and holds their entries and the vm-define arguments with them, the stored definition is written (so the volumes are counted from the moment
# they exist), the volumes are made as create makes them (HPS::Workload::_steps_add_disk: zvol-create, export, mirror-create, or mirror-assemble for kept
# volumes that are attached), and the disk goes to the guest: a running one gets it with vm-disk-add (virsh attach-device --live --config, read back), a shut-off
# one is undefined, so that start defines it again from the record with the disk. The mark is removed with the last write of the edit.
# A failure leaves the mark. The same define --replace run again finishes it (every step is idempotent: a zvol of that size, an export that is there, a mirror
# that exists, a disk the guest lists already). define --replace with the definition WITHOUT the disk backs it out: the mirror is stopped and the volumes this
# edit made are removed (volumes it attached are left as they were); a disk that a running guest already has is not backed out.

sub _serial ($vm, $n) { my $s = "$vm-d$n"; return length $s > 20 ? substr($s, -20) : $s }

# _disk_probe($wl, $name, $vm, $mac, $label, $adds, $oldcount): the node has vm-disk-add and the running guest has a slot for each disk not in it yet.
sub _disk_probe ($wl, $name, $vm, $mac, $label, $adds, $oldcount) {
    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-disk-add', args => [ '--probe', $vm ], input => undef);
    _fail('refused', "the node $label has no node script vm-disk-add (an older node image: bring it up to date with hps-node bundle-refresh $label, then run this again; "
        . "or stop $vm, run define --replace, and start it, which needs no script); nothing was changed")
        if HPS::NodeAnswer::script_absent($r);
    _fail('failed', "vm-disk-add --probe $vm on $label exited " . ($r->{rc} // '?') . '; nothing was changed') if ($r->{rc} // 1) != 0;
    my ($free, $has, $bus) = ($r->{stdout} // '') =~ /^VM-DISK-PROBE \S+ .*? free-slots=(\d+|unknown) disks=(\d+) bus=(\S+)\s*$/m;
    _fail('failed', "vm-disk-add --probe $vm on $label gave no answer; nothing was changed") unless defined $free;
    my $have_new = $has > $oldcount ? $has - $oldcount : 0;    # a disk of an edit that stopped part way is in the guest already
    my $need = $adds - $have_new;
    _fail('refused', "VM $vm has $free free PCIe slot(s) for the $need disk(s) to add on $label; a running guest cannot take them. Stop it, define --replace, start it: "
        . 'a stopped machine is changed directly (the new disk is there at its next start); nothing was changed')
        if $bus eq 'virtio' && $free ne 'unknown' && $free < $need;
    return $has;
}

# _vm_state_check: the guest is as the record says (running, or shut off or not defined), or a refusal with nothing changed.
sub _state_check ($wl, $name, $n, $live, $st) {
    my $is = !$st ? 'absent' : $st->{state};
    _fail('refused', "VM $n is " . ($live ? "recorded running but its host says '$is'" : "recorded stopped but its host says '$is'") . '; nothing was changed. Run hps-workload status ' . $name . ' and define --replace again')
        if $live ? $is ne 'running' : !($is eq 'absent' || $is eq 'shut off');
    return;
}

# _disk_plan($wl, $name, $def, $vm, \@adds, $rec): the plan lines of the new disks of a VM (nothing is sent).
sub _disk_plan ($wl, $name, $def, $vm, $adds, $rec) {
    my @ad = sort { $a->{position} <=> $b->{position} } @$adds;
    my $mac = $wl->_mac($vm->{compute});
    my $host = _label($wl, $mac);
    my $live = $ad[0]{mode} eq 'live';
    my @p = ({ host => $host, script => 'vm-status', args => [ $vm->{name} ], what => 'asked first, read-only: the guest is as the record says' });
    push @p, { host => $host, script => 'vm-disk-add', args => [ '--probe', $vm->{name} ], what => 'read-only: the node has the script, and the guest has a free slot for each disk' } if $live;
    my $pl = $wl->plan('add-disk', $name, def => $def, vm => $vm->{name}, disks => [ map { $_->{disk} } @ad ]);
    push @p, map { +{ host => _label($wl, $_->{host}), script => $_->{script}, args => $_->{args}, what => 'the new disk: ' . ($_->{only} // 'its volume, export or mirror, made as create makes them') } } @$pl;
    my $in = $wl->_vm_info($def, $vm);
    for my $a (@ad) {
        my ($id) = grep { $_->{name} eq $a->{disk} } @{ $in->{disks} };
        if ($live) { push @p, { host => $host, script => 'vm-disk-add', args => [ $vm->{name}, $id->{device}, '--position', $a->{position} ], what => "hands the disk to the running guest as disk $a->{position} (serial " . _serial($vm->{name}, $a->{position}) . '), live and in its definition, then reads the guest back: the disk must be there' } }
    }
    push @p, { host => $host, script => 'vm-undefine', args => [ $vm->{name} ], what => 'the shut-off guest, so that start defines it again from the record, with the new disk (only if defined)' } unless $live;
    return @p;
}

# _disks_preflight($wl, $name, $def, $rec, $adds, $label_of): {vm => {st, mac, label, live, has}}: the nodes are asked, nothing is changed.
sub _disks_preflight ($wl, $name, $def, $rec, $adds, $label_of) {
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };
    my %pre;
    for my $n (sort keys %$adds) {
        my @ad = sort { $a->{position} <=> $b->{position} } @{ $adds->{$n} };
        my $mac = $wl->_mac($vmd{$n}{compute});
        my $label = $label_of->($mac);
        my $live = $ad[0]{mode} eq 'live';
        my $st = _ask_status($wl, $n, $mac, $label);
        _state_check($wl, $name, $n, $live, $st);
        my $has = $live ? _disk_probe($wl, $name, $n, $mac, $label, scalar(@ad), $ad[0]{position} - 1) : undef;
        $pre{$n} = { st => $st, mac => $mac, label => $label, live => $live, has => $has, adds => \@ad };
    }
    return \%pre;
}

# _disk_legs($vm_def, $disk_def, $info): the volumes of a new disk as the mark names them: [{host, dataset, iqn?}].
sub _disk_legs ($wl, $def, $vm, $d, $id) {
    my @l;
    for my $li (0 .. $#{ $d->{legs} }) {
        my $l = $d->{legs}[$li];
        if (exists $l->{pool}) { push @l, { host => $l->{host}, dataset => $id->{dataset} }; next }
        next unless defined $l->{iqn};
        my $ds = $l->{managed} ? $wl->_managed_dataset($def, $vm, $d, $l) : undef;
        push @l, { host => $l->{host}, iqn => $l->{iqn}, (defined $ds ? (dataset => $ds) : ()), managed => ($l->{managed} ? JSON::PP::true : JSON::PP::false) };
    }
    return \@l;
}

# _add_disks($wl, $name, $def, $text, $path, $rec, $pre): the mutation, as the comment above says. $pre is _disks_preflight's answer.
sub _add_disks ($wl, $name, $def, $text, $path, $rec, $pre) {
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };
    my $again = sub ($why) { "define --replace $name: $why. The record is marked disks_pending; run the same define --replace again to finish it, or define --replace without the disk to back it out" };
    # 1. the mark, the record's entries and the vm-define arguments with the disks
    my %entries;
    for my $n (sort keys %$pre) {
        my $vm = $vmd{$n};
        my $in = $wl->_vm_info($def, $vm);
        my %only = map { $_->{disk} => 1 } @{ $pre->{$n}{adds} };
        my $recd = $wl->_record_disks($def, $vm, $in, \%only);
        my $args = $wl->_define_args($wl->layout, $vm, $in);
        $entries{$n} = { recd => $recd, args => $args,
            mark => [ map { my $a = $_; my ($d) = grep { $_->{name} eq $a->{disk} } @{ $vm->{disks} }; my ($id) = grep { $_->{name} eq $a->{disk} } @{ $in->{disks} };
                +{ disk => $a->{disk}, position => $a->{position}, serial => _serial($n, $a->{position}), device => $id->{device}, (defined $id->{mirror} ? (mirror => $id->{mirror}) : ()),
                   attach => ($a->{attach} ? JSON::PP::true : JSON::PP::false), legs => _disk_legs($wl, $def, $vm, $d, $id) } } @{ $pre->{$n}{adds} } ],
            has => scalar(grep { $_->{name} } @{ $in->{disks} }) };
    }
    $wl->_rec_update($name, sub ($r) {
        $r->{disks_pending} //= { at => $wl->_stamp, by => $wl->{by}, vms => {} };
        for my $n (keys %entries) {
            my $e = $entries{$n};
            $r->{disks_pending}{vms}{$n} = $e->{mark};
            my $rv = $r->{vms}{$n};
            $rv->{disks}{$_} = $e->{recd}{$_} for keys %{ $e->{recd} };
            if (ref $rv->{define} eq 'ARRAY') {
                my ($have) = HPS::Workload::_disk_groups(@{ $rv->{define} });
                my ($want) = HPS::Workload::_disk_groups(@{ $e->{args} });
                $rv->{define} = HPS::Workload::_args_with_disks($rv->{define}, $e->{args}, scalar @$have) if @$have < @$want;
            }
        }
    });
    # 2. the stored definition, so that the volumes are counted from the moment they exist
    $wl->_write_definition($name, $path, $text, 1);
    # 3. the volumes, 4. the guest
    for my $n (sort keys %$pre) {
        my $p = $pre->{$n};
        my @ad = @{ $p->{adds} };
        my $res = eval { $wl->run('add-disk', $name, def => $def, vm => $n, disks => [ map { $_->{disk} } @ad ], lock => 1); 1 };
        if (!$res) {
            my $e = $@;
            die $e unless ref $e && $e->can('kind');
            _fail($e->kind, $again->("the volumes of the new disk(s) of $n: " . _msg($e)));
        }
        if ($p->{live}) {
            for my $a (@ad) {
                my ($d) = grep { $_->{name} eq $a->{disk} } @{ $vmd{$n}{disks} };
                my $device = $entries{$n}{mark}[ (grep { $ad[$_]{disk} eq $a->{disk} } 0 .. $#ad)[0] ]{device};
                my @args = ($n, $device, '--position', $a->{position}, (defined $d->{iops_max} ? ('--iops', $d->{iops_max}) : ()), (defined $d->{mbps_max} ? ('--mbps', $d->{mbps_max}) : ()));
                my $r = $wl->{runner}->call(mac => $p->{mac}, script => 'vm-disk-add', args => \@args, input => undef);
                my $rc = $r->{rc} // 1;
                my $why = HPS::NodeAnswer::reason($r->{stderr});
                if (HPS::NodeAnswer::script_absent($r)) { _fail('refused', $again->("the node $p->{label} has no node script vm-disk-add (hps-node bundle-refresh $p->{label}; or stop $n and run define --replace again)")) }
                if ($rc == 5) { _fail('refused', $again->("VM $n: the disk $a->{disk} could not be applied to the running guest on $p->{label} ($why); stop, define --replace, start: a stopped machine takes it directly")) }
                _fail($rc == 3 ? 'refused' : 'failed', $again->("vm-disk-add $n on $p->{label} exited $rc: $why")) if $rc != 0;
                my ($last) = reverse grep { length } split /\n/, ($r->{stdout} // '');
                my $serial = _serial($n, $a->{position});
                _fail('failed', $again->("vm-disk-add $n exited 0 but did not say the guest lists the disk (last line: " . ($last // 'none') . ')'))
                    unless defined $last && $last =~ /\AVM-DISK \Q$n\E \S+ (?:added|already-added) \Q$serial\E\s*\z/;
                push @{ $wl->{node_lines} }, { label => $p->{label}, line => $last };    # the node's own line is in the answer (the operator's with the host, the tenant's without)
            }
        }
        elsif ($p->{st}) {
            my $r = $wl->{runner}->call(mac => $p->{mac}, script => 'vm-undefine', args => [$n], input => undef);
            _fail('failed', $again->("vm-undefine of $n on $p->{label} exited " . ($r->{rc} // '?'))) if ($r->{rc} // 1) != 0;
        }
    }
    return;
}

# _back_out($wl, $name, $def, $text, $path, $rec, $backs, $label_of): define --replace without the disks an edit that stopped part way was adding.
sub _back_out ($wl, $name, $def, $rec, $backs, $label_of) {
    my $pend = $rec->{disks_pending};
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };
    my @todo;
    for my $n (sort keys %$backs) {
        my %want = map { $_ => 1 } @{ $backs->{$n} };
        my @m = grep { $want{ $_->{disk} } } @{ $pend->{vms}{$n} // [] };
        my $mac = $wl->_mac($vmd{$n}{compute});
        my $label = $label_of->($mac);
        my $live = ($rec->{vms}{$n}{state} // '') eq 'running';
        my $st = _ask_status($wl, $n, $mac, $label);
        _state_check($wl, $name, $n, $live, $st);
        if ($live && @m) {
            my $has = _disk_probe_has($wl, $n, $mac, $label);
            _fail('refused', "VM $n runs with the disk $m[0]{disk} already (the guest lists $has disks, it had " . ($m[0]{position} - 1) . "): it cannot be taken out of a running guest. Finish the edit instead (define --replace with the disk), or stop the machine first; nothing was changed")
                if defined $has && $has >= $m[0]{position};
        }
        push @todo, [ $n, $mac, $label, \@m ];
    }
    for my $x (@todo) {
        my ($n, $mac, $label, $m) = @$x;
        for my $e (@$m) {
            if (defined $e->{mirror}) {
                my $r = $wl->{runner}->call(mac => $mac, script => 'mirror-stop', args => [ $e->{mirror} ], input => undef);
                _fail('failed', "back out: mirror-stop $e->{mirror} on $label exited " . ($r->{rc} // '?') . ': ' . HPS::NodeAnswer::reason($r->{stderr}) . '; the record is still marked disks_pending, run define --replace again')
                    unless grep { ($r->{rc} // 1) == $_ } (0, 3, 4);
            }
            next if $e->{attach};    # volumes that were kept are attached, never removed
            for my $l (@{ $e->{legs} }) {
                my $st = eval { $wl->_st($l->{host}) } or next;
                my $ok = eval {
                    $st->run('unexport', iqn => $l->{iqn}) if defined $l->{iqn};
                    $st->run('zvol-destroy', dataset => $l->{dataset}) if defined $l->{dataset};
                    1;
                };
                unless ($ok) {
                    my $er = $@;
                    _fail('failed', "back out: the volume of $e->{disk} on $l->{host}: " . _msg($er) . '; the record is still marked disks_pending, run define --replace again');
                }
            }
            my @cur = $wl->kept_disks($name);
            my @all = grep { !($_->{vm} eq $n && $_->{disk} eq $e->{disk}) } @cur;
            my $kr = $wl->kept_record($name);
            $wl->_kept_write($name, ref $kr eq 'HASH' ? $kr->{tenant} : undef, \@all) if @all != @cur;
        }
    }
    return \@todo;
}

# _disk_probe_has: how many disks a running guest lists (the probe's answer), or undef when the node cannot say.
sub _disk_probe_has ($wl, $vm, $mac, $label) {
    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-disk-add', args => [ '--probe', $vm ], input => undef);
    return if ($r->{rc} // 1) != 0;
    my ($has) = ($r->{stdout} // '') =~ /^VM-DISK-PROBE \S+ .*? disks=(\d+)/m;
    return $has;
}

# _old_cards($wl, $oldvm, $rv): [{net, mac}] as the record has them (the bridges of the recorded vm-define, the recorded MACs).
sub _old_cards ($wl, $o, $rv) {
    my $layout = $wl->layout;
    my %net_of = map { ref $layout->{$_} eq 'HASH' && defined $layout->{$_}{bridge} ? ($layout->{$_}{bridge} => $_) : () } keys %$layout;
    my @a = ref $rv->{define} eq 'ARRAY' ? @{ $rv->{define} } : ();
    my @br = map { $a[ $_ + 1 ] } grep { $a[$_] eq '--net' } 0 .. $#a - 1;
    my @mac = ref $rv->{macs} eq 'ARRAY' ? @{ $rv->{macs} } : ();
    return [ map { +{ net => $net_of{ $br[$_] } // $br[$_], mac => $mac[$_] } } 0 .. $#br ] if @br;
    return [ map { +{ net => $o->{nets}[$_], mac => $mac[$_] } } 0 .. $#{ $o->{nets} } ];
}

sub _nic ($vm, $i) { return $vm->{nics} ? $vm->{nics}[$i] : { net => $vm->{nets}[$i] } }

# _nets($wl, $name, $p, $oldvm, $newvm, $rv, $tenant): (\%netchange | undef, @refusals). %netchange: {vm, cards => old, ops, mode, change}.
sub _nets ($wl, $name, $p, $o, $v, $rv, $tenant) {
    my @old = @{ $o->{nets} };
    my $cards = _old_cards($wl, $o, $rv);
    my @cur = map { $_->{net} } @$cards;
    @old = @cur if @cur;    # what the record has (an earlier edit that stopped part way may have written the definition already)
    my @new = @{ $v->{nets} };
    my $layout = $wl->layout;
    my (@ops, @refuse);
    for my $i (0 .. ($#old > $#new ? $#old : $#new)) {
        my ($a, $b) = ($old[$i], $new[$i]);
        if (defined $a && defined $b) {
            if ($a ne $b) { push @ops, { op => 'move', i => $i, from => $a, to => $b } }
            elsif (!_same(_nic($o, $i), _nic($v, $i))) {
                push @refuse, _refuse_ch("$p nets[$i]", _nic($o, $i), _nic($v, $i), "a card's model and VLAN port settings cannot change on a machine that exists", 'destroy and create');
            }
        }
        elsif (defined $b) { push @ops, { op => 'add', i => $i, to => $b } }
        else { push @ops, { op => 'remove', i => $i, from => $a } }
    }
    return (undef, @refuse) unless @ops;
    for my $op (@ops) {
        for my $n (grep { defined } @$op{qw(from to)}) {
            push @refuse, _refuse_ch("$p nets[$op->{i}]", $op->{from}, $op->{to}, "network '$n' is a fabric (emulated switch): its card has VLAN port settings that only a start applies", 'destroy and create')
                if ref $layout->{$n} eq 'HASH' && ($layout->{$n}{kind} // '') eq 'fabric';
        }
        if (defined $tenant && defined $op->{to}) {
            my $l = $layout->{ $op->{to} };
            push @refuse, _refuse_ch("$p nets[$op->{i}]", $op->{from}, $op->{to}, "network '$op->{to}' is a segment of another tenant", 'use one of your own networks')
                if ref $l eq 'HASH' && defined $l->{tenant} && $l->{tenant} ne $tenant;
        }
    }
    my $state = $rv->{state} // 'unknown';
    my $mode = $state eq 'running' ? 'live' : ($state eq 'stopped' || $state eq 'defined') ? 'stopped' : undef;
    push @refuse, _refuse_ch("$p nets", \@old, \@new, ($state eq 'suspended' ? "the guest is suspended and its saved state names its cards" : "the machine is $state, not running or stopped"), 'resume or stop it, or wait; then define --replace again')
        unless defined $mode;
    my $change = _ch("$p nets", defined $mode ? ($mode eq 'live' ? 'LIVE' : 'LIVE') : 'REFUSED', \@old, \@new,
        why => ($mode // '') eq 'live' ? 'the running guest is changed with KVM (link down, new bridge, link up; cards added or removed by hot-plug where the guest has a free slot)'
            : 'the machine is stopped: its record is rewritten now and its guest is defined from it at the next start');
    return ({ vm => $v->{name}, cards => $cards, ops => \@ops, mode => $mode, change => $change, old => \@old, new => \@new, rv => $rv }, @refuse);
}

# plan lines of the edit, for --dry-run and the result: [{n, host, script, args, what}].
sub _label ($wl, $mac) { my $r = $wl->{registry}; return $r->host_exists($mac, 'HOSTNAME') ? $r->host_get($mac, 'HOSTNAME') : $mac }

sub _plan ($wl, $nc, $new) {
    my @p;
    my %vm = map { $_->{name} => $_ } @{ $new->{vms} };
    for my $n (sort keys %$nc) {
        my $c = $nc->{$n};
        my $host = _label($wl, $wl->_mac($vm{$n}{compute}));
        push @p, { host => $host, script => 'vm-status', args => [$n], what => 'asked first, read-only: the state and the cards of the guest as the host has them' };
        push @p, { host => $host, script => 'net-bridge-ensure / net-vxlan-ensure', args => [], what => "the bridges for the networks " . join(', ', grep { defined } map { $_->{to} } @{ $c->{ops} }) . ' (never removes one'
            . ' another guest uses)' } if grep { defined $_->{to} } @{ $c->{ops} };
        if (($c->{mode} // '') eq 'live') {
            push @p, { host => $host, script => 'vm-nic-set', args => [ '--probe', $n ], what => 'read-only: the node has the script, and the guest has a free PCIe slot for each card to add' };
            push @p, { host => $host, script => 'vm-nic-set', args => [ $n, $_->{op}, "<mac of card $_->{i}>", ($_->{to} ? ($_->{to}) : ()) ], what => $_->{op} eq 'move' ? "card $_->{i}: $_->{from} -> $_->{to}, same MAC (link down, new bridge, link up)" : $_->{op} eq 'add' ? "card $_->{i}: new, on $_->{to}" : "card $_->{i}: removed from $_->{from}" } for @{ $c->{ops} };
        }
        else {
            push @p, { host => $host, script => 'vm-undefine', args => [$n], what => 'the shut-off guest, so that start defines it again from the record (only if defined)' };
        }
    }
    return [ map { +{ n => $_ + 1, %{ $p[$_] } } } 0 .. $#p ];
}

# (HPS::NodeAnswer::script_absent reads the dispatcher's refusal "script not permitted: not in scripts.conf", the one reading every refusal that names bundle-refresh shares) and
# (HPS::Workload::Migrate::_absent reads the dispatcher's refusal: the one place to correct once the lab shows its real wording) and
# how many PCIe root ports of the guest are free for the cards to be added. A node without the script, or with fewer free ports than cards
# to add, is a refusal with nothing changed and no mark.
sub _probe ($wl, $name, $vm, $mac, $label, $adds) {
    require HPS::Workload::Migrate;
    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-nic-set', args => [ '--probe', $vm ], input => undef);
    _fail('refused', "the node $label has no node script vm-nic-set (an older node image: bring it up to date with hps-node bundle-refresh $label, then run this again; "
        . "or stop $vm, run define --replace, and start it, which needs no script); nothing was changed")
        if HPS::Workload::Migrate::_absent($r);
    _fail('failed', "vm-nic-set --probe $vm on $label exited " . ($r->{rc} // '?') . '; nothing was changed') if ($r->{rc} // 1) != 0;
    my ($free) = ($r->{stdout} // '') =~ /^VM-NIC-PROBE \S+ .*? free-slots=(\d+|unknown)\s*$/m;
    _fail('failed', "vm-nic-set --probe $vm on $label gave no answer; nothing was changed") unless defined $free;
    # what the node found of each card (domiflist row, the bridge of its tap, how the XML read) is shown with the answer: the facts a refused move needs
    push @{ $wl->{node_lines} }, map { +{ label => $label, line => $_ } } grep { /\AVM-NIC-(?:CARD|XPATH|PROBE) / } split /\n/, ($r->{stdout} // '');
    _fail('refused', "VM $vm has $free free PCIe slot(s) for the $adds card(s) to add on $label; a running guest cannot take them. Stop it, run define --replace again, and start it: "
        . 'a stopped machine is changed directly; nothing was changed')
        if $free ne 'unknown' && $free < $adds;
    return;
}

# _res_probe($wl, $name, $vm, $mac, $label): vm-resources-set --probe, read-only: the node has the script, the guest is running, and its maximums as the node
# reports them. Dies (refused) with nothing changed when the node lacks the script or the guest is not running. Pushes the node's line.
sub _res_probe ($wl, $name, $vm, $mac, $label) {
    require HPS::Workload::Migrate;
    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-resources-set', args => [ '--probe', $vm ], input => undef);
    _fail('refused', "the node $label has no node script vm-resources-set (an older node image: bring it up to date with hps-node bundle-refresh $label, then run this again; "
        . "or stop $vm, run define --replace, and start it, which needs no script); nothing was changed")
        if HPS::Workload::Migrate::_absent($r);
    _fail('failed', "vm-resources-set --probe $vm on $label exited " . ($r->{rc} // '?') . '; nothing was changed') if ($r->{rc} // 1) != 0;
    my ($line) = reverse grep { /\AVM-RES-PROBE / } split /\n/, ($r->{stdout} // '');
    _fail('failed', "vm-resources-set --probe $vm on $label gave no answer; nothing was changed") unless defined $line;
    push @{ $wl->{node_lines} }, { label => $label, line => $line };
    my %p = $line =~ /\b([a-z-]+)=(\S+)/g;
    my ($state) = $line =~ /\AVM-RES-PROBE \S+ (.+?) memory-max=/;
    _fail('refused', "VM $vm is recorded running but its host says '" . ($state // '?') . "'; nothing was changed. Run hps-workload status $name and define --replace again")
        unless ($state // '') eq 'running';
    return { state => $state, memory_max => $p{'memory-max'}, memory_now => $p{'memory-now'},
        vcpus_max => (defined $p{'vcpus-max'} && $p{'vcpus-max'} =~ /\A\d+\z/ ? $p{'vcpus-max'} : undef), vcpus_now => $p{'vcpus-now'} };
}

# _res_preflight($wl, $name, $def, \@res, $label_of): the nodes are asked, nothing is changed: a figure above the maximum the NODE reports is refused naming it.
sub _res_preflight ($wl, $name, $def, $res, $label_of) {
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };
    my %probe;
    for my $c (@$res) {
        my $n = $c->{res}{vm};
        next if $probe{$n};
        my $mac = $wl->_mac($vmd{$n}{compute});
        $probe{$n} = _res_probe($wl, $name, $n, $mac, $label_of->($mac));
    }
    for my $c (@$res) {
        my ($x, $pr) = ($c->{res}, $probe{ $c->{res}{vm} });
        my $max = $x->{mem} ? $pr->{memory_max} : $pr->{vcpus_max};
        _fail('refused', "VM $x->{vm}: " . ($x->{mem} ? 'memory' : 'CPUs') . " $x->{to} is above the maximum its host reports for the running guest ($max); nothing was changed")
            if defined $max && $x->{to} > $max;
    }
    return \%probe;
}

# _apply_resources($wl, $name, $def, \@res, $label_of, $marked): the guests are changed one figure at a time by vm-resources-set, which reads each back.
# The record is marked resources_pending first; a failure leaves the mark and says so (the same define --replace finishes it: a figure that is at its
# value is "unchanged"); each figure that arrived is written to the record at once (the recorded vm-define, and for memory what the guest gave back).
sub _apply_resources ($wl, $name, $def, $res, $label_of, $marked) {
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };
    my %vms = map { $_->{res}{vm} => 1 } @$res;
    $wl->_rec_update($name, sub ($r) {
        $r->{resources_pending} = { vm => join(',', sort keys %vms), at => $wl->_stamp, by => $wl->{by},
            to => { map { +("$_->{res}{vm} $_->{res}{field}" => $_->{res}{to}) } @$res } };
    }) unless $marked;
    my $done = 0;
    for my $c (sort { $a->{res}{vm} cmp $b->{res}{vm} || $b->{res}{mem} <=> $a->{res}{mem} } @$res) {
        my $x = $c->{res};
        my $n = $x->{vm};
        my $mac = $wl->_mac($vmd{$n}{compute});
        my $label = $label_of->($mac);
        my $what = $x->{mem} ? 'memory' : 'vcpus';
        my $r = $wl->{runner}->call(mac => $mac, script => 'vm-resources-set', args => [ $n, $what, $x->{to} ], input => undef);
        my $rc = $r->{rc} // 1;
        my $l = HPS::NodeAnswer::reason($r->{stderr});
        for my $sl (split /\n/, ($r->{stderr} // '')) { push @{ $wl->{node_lines} }, { label => $label, line => $1 } if $sl =~ /(VM-RES-(?:NOTE|FAILED) .*)/ }
        if ($rc != 0) {
            if ($rc == 5 && !$done) {
                $wl->_rec_update($name, sub ($r2) { delete $r2->{resources_pending} }) unless $marked;
                _fail('refused', "VM $n: $what $x->{to} could not be applied to the running guest on $label ($l); nothing was changed. The guest has it at its next stop and start");
            }
            _fail($rc == 3 || $rc == 5 ? 'refused' : 'failed', "define --replace $name: $label: vm-resources-set $n $what $x->{to} exited $rc: $l. The record is marked resources_pending; "
                . 'run the same define --replace again to finish (a figure that has arrived is then "unchanged"), or put the old figure back and define --replace again');
        }
        my ($line) = reverse grep { length } split /\n/, ($r->{stdout} // '');
        my ($how, $asked, $actual);
        ($how, $asked, $actual) = ($1, $2, $3) if defined $line && $line =~ /\AVM-RES \Q$n\E \Q$what\E (raised|lowered|requested|unchanged) asked=(\d+) actual=(\d+)\s*\z/;
        _fail('failed', "define --replace $name: $label: vm-resources-set $n $what exited 0 but did not say the figure (last line: " . ($line // 'none') . '). The record is marked resources_pending; run the same define --replace again')
            unless defined $how && $asked == $x->{to};
        push @{ $wl->{node_lines} }, { label => $label, line => $line };
        my $arg = $x->{mem} ? '--memory' : '--vcpus';
        $wl->_rec_update($name, sub ($r2) {
            my $rv = $r2->{vms}{$n};
            return unless ref $rv eq 'HASH';
            if (ref $rv->{define} eq 'ARRAY') { for my $i (0 .. $#{ $rv->{define} } - 1) { $rv->{define}[ $i + 1 ] = $x->{to} if $rv->{define}[$i] eq $arg } }
            $rv->{live}{memory} = { asked => $asked + 0, actual => $actual + 0, result => $how, at => $wl->_stamp } if $x->{mem};
        });
        $done++;
    }
    return;
}

sub _all_macs ($wl) {
    my %m;
    for my $k ($wl->{registry}->cluster_list($wl->_cluster)) {
        next unless $k =~ /\Aworkload_([a-z][a-z0-9-]{0,31})\z/;
        my $r = $wl->record($1) or next;
        for my $rv (values %{ $r->{vms} // {} }) { $m{ lc $_ } = 1 for @{ $rv->{macs} // [] } }
    }
    return \%m;
}

sub _new_mac ($taken) {
    for (1 .. 1000) {
        my $m = sprintf('52:54:00:%02x:%02x:%02x', int(rand 256), int(rand 256), int(rand 256));
        return $m unless $taken->{$m}++;
    }
    _fail('failed', 'no free MAC address could be made');
}

# The recorded vm-define arguments with the --net groups replaced by those of the new definition (no --mac: start gives the recorded ones).
sub _define_with_nets ($wl, $rv, $vm) {
    my $layout = $wl->layout;
    my @new = map { $wl->_net_args($layout, $vm, $_) } 0 .. $#{ $vm->{nets} };
    my (@out, $placed);
    my @a = @{ $rv->{define} };
    for (my $i = 0; $i < @a; $i++) {
        if ($a[$i] eq '--net') {
            unless ($placed++) { push @out, @new }
            $i++;    # the bridge
            while ($i + 1 < @a && $a[ $i + 1 ] =~ /\A--(?:mac|nic-model|vlan-pvid|vlan-tagged)\z/) { $i += 2 }    # each option and its value
            next;
        }
        push @out, $a[$i];
    }
    return [ map {"$_"} @out ];
}

# The reservations of a VM after the edit: card i keeps its entry while its network is the same; a moved or removed card's is released.
sub _rekey ($entries, $old_nets, $new_nets, $macs) {
    my @keep;
    for my $e (@{ $entries // [] }) {
        my $i = $e->{nic};
        next unless defined $i && $i < @$old_nets && $i < @$new_nets && $old_nets->[$i] eq $new_nets->[$i];
        push @keep, { %$e, mac => ($macs->[$i] // $e->{mac}) };
    }
    return \@keep;
}

# _ask_status($wl, $vm, $mac): {state, cards => [{i, bridge, mac}]} or undef when the guest is not defined; dies (failed) when the host does not answer.
sub _ask_status ($wl, $vm, $mac, $label) {
    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-status', args => [$vm], input => undef);
    return if ($r->{rc} // 1) == 4;
    _fail('failed', "vm-status of $vm on $label exited " . ($r->{rc} // '?') . ": the host did not answer, so the state of the guest is not known; nothing was changed") if ($r->{rc} // 1) != 0;
    my ($state) = ($r->{stdout} // '') =~ /^VM \Q$vm\E (.+?)\s*$/m;
    _fail('failed', "vm-status of $vm on $label gave no state; nothing was changed") unless defined $state;
    my @cards;
    while (($r->{stdout} // '') =~ /^NIC \Q$vm\E ([0-9]+) \S+ (\S+) ([0-9a-f]{2}(?::[0-9a-f]{2}){5})\b/mg) { push @cards, { i => $1 + 0, bridge => $2, mac => $3 } }
    return { state => $state, cards => [ sort { $a->{i} <=> $b->{i} } @cards ] };
}

sub _ensure ($wl, $name, $new, $nc, $label_of) {
    my $reg = $wl->{registry};
    my $layout = $wl->layout;
    my (%seen, %vx);
    my %vm = map { $_->{name} => $_ } @{ $new->{vms} };
    for my $n (sort keys %$nc) {
        my $vmd = $vm{$n};
        my $mac = $wl->_mac($vmd->{compute});
        my @to = grep { defined } map { $_->{to} } @{ $nc->{$n}{ops} };
        my @missing = grep { my $x = $_; !HPS::Vxlan::is_vxlan($layout, $x) && !grep { $_ eq $x } @{ $wl->_attached($mac) } } @to;
        my %u;
        @missing = grep { !$u{$_}++ } @missing;
        if (@missing) {
            my $prev = $reg->host_exists($mac, 'nets') ? $reg->host_get_json($mac, 'nets') : undef;
            $reg->host_set($mac, 'nets', [ @{ $wl->_attached($mac) }, @missing ]);
            my $r = $wl->{runner}->call(mac => $mac, script => 'net-bridge-ensure', args => [], input => undef);
            if (($r->{rc} // 1) != 0) {
                defined $prev ? $reg->host_set($mac, 'nets', $prev) : $reg->host_unset($mac, 'nets');
                my ($l) = reverse grep { length } split /\n/, ($r->{stderr} // '');
                _fail('failed', "net-bridge-ensure on " . $label_of->($mac) . " exited " . ($r->{rc} // '?') . ': ' . ($l // 'no reason given') . '; nothing was changed');
            }
        }
        my %copy = (%$vmd, nets => [ grep { HPS::Vxlan::is_vxlan($layout, $_) } @to ]);
        for my $s ($wl->_vxlan_calls(\%copy, $mac, \%vx)) {
            my $r = $wl->{runner}->call(mac => $mac, script => $s->{script}, args => $s->{args}, input => undef);
            _fail('failed', "$s->{script} on " . $label_of->($mac) . ' exited ' . ($r->{rc} // '?') . '; nothing was changed') if ($r->{rc} // 1) != 0;
        }
    }
    return;
}

# replace($wl, $name, $def, $text, $rec, $out, dry_run => 0|1): the edit. Fills $out->{edit}; dies (refused) naming every refused field.
sub replace ($wl, $name, $def, $text, $rec, $out, %a) {
    delete $wl->{node_lines};
    my $path = $wl->definition_path($name);
    my $old = $wl->load($name);
    my @bad = ((($rec->{state} // '') eq 'creating' ? ('the create is not finished (finish it with create --resume, or destroy)') : ()),
        (ref $rec->{move_pending} eq 'HASH' ? ('a move is part done (finish it with hps-workload move)') : ()),
        (ref $rec->{migrate_pending} eq 'HASH' ? ('a migration is part done (finish it with hps-workload migrate)') : ()),
        ($rec->{destroy_pending} ? ('a destroy is part done') : ()));
    _fail('refused', "workload '$name' cannot be edited now: @bad") if @bad;
    my ($changes, $netch) = classify($wl, $name, $old, $def, $rec);
    if (ref $rec->{nets_pending} eq 'HASH') {
        # an earlier edit stopped part way: only the networks it was changing to, or the ones it came from, may be asked for
        my $m = $rec->{nets_pending};
        for my $v (grep { defined } split /,/, $m->{vm}) {
            my ($nv) = grep { $_->{name} eq $v } @{ $def->{vms} };
            my $ok = $nv && (_same($nv->{nets}, $m->{to}{$v}) || _same($nv->{nets}, $m->{from}{$v}));
            _fail('refused', "workload '$name' is part way through a change of the networks of VM $v (to " . join(',', @{ $m->{to}{$v} // [] }) . ' from ' . join(',', @{ $m->{from}{$v} // [] })
                . '): define --replace with those networks finishes it, or with the old ones puts it back') unless $ok;
        }
    }
    if (ref $rec->{nets_pending} eq 'HASH') {
        # the machines an earlier edit marked are settled again even when the definition now says what the record has (the way back)
        for my $n (grep { defined && length } split /,/, $rec->{nets_pending}{vm}) {
            next if $netch->{$n};
            my ($ov) = grep { $_->{name} eq $n } @{ $old->{vms} };
            my ($nv) = grep { $_->{name} eq $n } @{ $def->{vms} };
            my $rv = $rec->{vms}{$n};
            next unless $ov && $nv && ref $rv eq 'HASH';
            my $cards = _old_cards($wl, $ov, $rv);
            my $mode = ($rv->{state} // '') eq 'running' ? 'live' : (($rv->{state} // '') eq 'stopped' || ($rv->{state} // '') eq 'defined') ? 'stopped' : next;
            my @o = map { $_->{net} } @$cards;
            $netch->{$n} = { vm => $n, cards => $cards, ops => [], mode => $mode, old => \@o, new => [ @{ $nv->{nets} } ], rv => $rv,
                change => _ch("vm $n nets", 'LIVE', \@o, $nv->{nets}, why => 'finishing an earlier edit that stopped part way') };
            push @$changes, $netch->{$n}{change};
        }
    }
    my @ref = grep { $_->{class} eq 'REFUSED' } @$changes;
    my (%adds, %backs);
    for my $c (@$changes) {
        push @{ $adds{ $c->{add_disk}{vm} } }, $c->{add_disk} if $c->{add_disk};
        push @{ $backs{ $c->{back_out}{vm} } }, $c->{back_out}{disk} if $c->{back_out};
    }
    my $res = { changes => $changes, refused => scalar(@ref), no_disk => (%adds || %backs ? 0 : 1), new_disk => (%adds || %backs ? 1 : 0), plan => _plan($wl, $netch, $def) };
    $out->{edit} = $res;
    if (@ref) {
        my $m = "workload '$name' is not changed: " . scalar(@ref) . ' of ' . scalar(@$changes) . " change(s) cannot be applied to a machine that exists:\n" . render($res);
        $wl->_event('notice', $name, 'refused', "define --replace $name refused: " . join('; ', map { "$_->{field}: $_->{why}" } @ref)) unless $a{dry_run};
        _fail('refused', $m);
    }
    if (%adds && !%backs) {
        # the steps of the new disks as create makes them, asked of the same code (nothing is sent): a refusal here (a kept disk that does not match) is one before anything changed
        my @pl;
        for my $n (sort keys %adds) {
            my ($vmx) = grep { $_->{name} eq $n } @{ $def->{vms} };
            push @pl, _disk_plan($wl, $name, $def, $vmx, $adds{$n}, $rec);
        }
        push @{ $res->{plan} }, map { +{ n => scalar(@{ $res->{plan} }) + $_ + 1, %{ $pl[$_] } } } 0 .. $#pl;
        push @{ $out->{notes} }, @{ delete $wl->{notes} // [] };
    }
    if ($a{dry_run}) {
        # A dry run of a LIVE card edit asks the node the one read-only question the run asks first (vm-nic-set --probe: it changes nothing): that the
        # node has the script, that the guest has a slot for each card to add, and what it finds of each card (VM-NIC-CARD, VM-NIC-XPATH).
        delete $wl->{node_lines};
        for my $n (sort keys %$netch) {
            my $c = $netch->{$n};
            next unless ($c->{mode} // '') eq 'live' && @{ $c->{ops} };
            my ($vmx) = grep { $_->{name} eq $n } @{ $def->{vms} };
            my $mac = $wl->_mac($vmx->{compute});
            _probe($wl, $name, $n, $mac, _label($wl, $mac), scalar(grep { $_->{op} eq 'add' } @{ $c->{ops} }));
        }
        my @dres = grep { $_->{res} } @$changes;
        _res_preflight($wl, $name, $def, \@dres, sub ($mac) { _label($wl, $mac) }) if @dres;
        my @nl = @{ delete $wl->{node_lines} // [] };
        $out->{notes} = [ @{ $out->{notes} // [] }, map { "node $_->{label}: $_->{line}" } @nl ];
        $out->{node_lines} = [ map { $_->{line} } @nl ];    # the tenant's answer shows them without the host
        return $res;
    }
    return $res if !@$changes;
    my $reg = $wl->{registry};
    my $label_of = sub ($mac) { _label($wl, $mac) };
    my %vmd = map { $_->{name} => $_ } @{ $def->{vms} };

    #--- 1. the nodes are asked; the MACs are settled
    my $taken = _all_macs($wl);
    my (%final, %stat);
    my $mark = ref $rec->{nets_pending} eq 'HASH' ? $rec->{nets_pending} : undef;
    for my $n (sort keys %$netch) {
        my $c = $netch->{$n};
        my $mac = $wl->_mac($vmd{$n}{compute});
        my $st = _ask_status($wl, $n, $mac, $label_of->($mac));
        $stat{$n} = $st;
        my $is = !$st ? 'absent' : $st->{state};
        _fail('refused', "VM $n is " . ($c->{mode} eq 'live' ? "recorded running but its host says '$is'" : "recorded " . ($c->{rv}{state} // '?') . " but its host says '$is'")
            . '; nothing was changed. Run hps-workload status ' . $name . ' and define --replace again')
            if $c->{mode} eq 'live' ? $is ne 'running' : !($is eq 'absent' || $is eq 'shut off');
        _probe($wl, $name, $n, $mac, $label_of->($mac), scalar(grep { $_->{op} eq 'add' } @{ $c->{ops} })) if $c->{mode} eq 'live';
        my @macs = $c->{mode} eq 'live' && $st ? map { $_->{mac} } @{ $st->{cards} } : map { defined $_->{mac} ? lc $_->{mac} : () } @{ $c->{cards} };
        @macs = map { $_->{mac} } @{ $st->{cards} } if !@macs && $st;
        my @f;
        for my $i (0 .. $#{ $c->{new} }) { $f[$i] = $macs[$i] // ($mark && ref $mark->{macs}{$n} eq 'ARRAY' ? $mark->{macs}{$n}[$i] : undef) }
        # a new card past the known ones gets a MAC; when no MAC is known at all (a guest never defined, none recorded) none is made: libvirt makes them all
        if (@macs) { $f[$_] //= _new_mac($taken) for 0 .. $#{ $c->{new} } }
        $final{$n} = [ @f ];
    }

    my $dpre = %adds && !%backs ? _disks_preflight($wl, $name, $def, $rec, \%adds, $label_of) : undef;
    my $backed = %backs ? _back_out($wl, $name, $def, $rec, \%backs, $label_of) : undef;
    my @res = grep { $_->{res} } @$changes;
    my $rprobe = @res ? _res_preflight($wl, $name, $def, \@res, $label_of) : undef;

    #--- 2. the new bridges
    _ensure($wl, $name, $def, $netch, $label_of) if %$netch;

    #--- 3. the mark, 4. the guests
    if (%$netch) {
        $wl->_rec_update($name, sub ($r) {
            $r->{nets_pending} = { vm => join(',', sort keys %$netch), at => $wl->_stamp, by => $wl->{by},
                from => { map { $_ => $netch->{$_}{old} } keys %$netch }, to => { map { $_ => $netch->{$_}{new} } keys %$netch },
                macs => { map { $_ => $final{$_} } keys %$netch } };
        }) unless $mark;
        my $stage = sub ($label, $code) {
            my $ok = eval { $code->(); 1 };
            return if $ok;
            my $e = $@;
            die $e unless ref $e && $e->can('kind');
            _fail($e->kind, "define --replace $name: $label: " . _msg($e) . '. The record is marked nets_pending; run the same define --replace again to finish (a guest that was stopped meanwhile is applied directly), or put the old networks back and define --replace that');
        };
        my $done = 0;
        for my $n (sort keys %$netch) {
            my $c = $netch->{$n};
            my $mac = $wl->_mac($vmd{$n}{compute});
            my $label = $label_of->($mac);
            if ($c->{mode} eq 'live') {
                my %act = map { $_->{i} => $_ } @{ $stat{$n}{cards} };
                my $layout = $wl->layout;
                my @todo;
                for my $i (0 .. ($#{ $c->{new} } > $#{ $stat{$n}{cards} } ? $#{ $c->{new} } : $#{ $stat{$n}{cards} })) {
                    my $want = $c->{new}[$i];
                    my $have = $act{$i};
                    if ($have && defined $want) { push @todo, [ 'move', $have->{mac}, $layout->{$want}{bridge} ] if $have->{bridge} ne $layout->{$want}{bridge} }
                    elsif (defined $want) { push @todo, [ 'add', $final{$n}[$i], $layout->{$want}{bridge}, ($vmd{$n}{nics} && $vmd{$n}{nics}[$i]{model} ? $vmd{$n}{nics}[$i]{model} : ()) ] }
                    elsif ($have) { push @todo, [ 'remove', $have->{mac} ] }
                }
                # adds first (the one step that can find the guest has no slot; when the probe could not count them it fails here with nothing yet
                # changed), then the moves, the removes last
                for my $t (sort { ($a->[0] eq 'add' ? 0 : $a->[0] eq 'move' ? 1 : 2) <=> ($b->[0] eq 'add' ? 0 : $b->[0] eq 'move' ? 1 : 2) } @todo) {
                    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-nic-set', args => [ $n, @$t ], input => undef);
                    my $rc = $r->{rc} // 1;
                    my $l = HPS::NodeAnswer::reason($r->{stderr});
                    if ($rc == 5 && !$done) {
                        $wl->_rec_update($name, sub ($r2) { delete $r2->{nets_pending} }) unless $mark;
                        _fail('refused', "VM $n: $t->[0] could not be applied to the running guest on $label ($l); nothing was changed. Stop the machine and run define --replace again: a stopped machine is changed directly");
                    }
                    $stage->("$t->[0] on $label", sub { _fail($rc == 3 || $rc == 5 ? 'refused' : 'failed', "vm-nic-set $n $t->[0] exited $rc: $l") }) if $rc != 0;
                    my ($nodeline) = reverse grep { length } split /\n/, ($r->{stdout} // '');
                    # the method that ran (update-device or ip-link) is the node's line on stderr; the card line is its last line on stdout
                    push @{ $wl->{node_lines} }, map { +{ label => $label, line => $_ } } grep { /\AVM-NIC-METHOD / } split /\n/, ($r->{stderr} // '');
                    push @{ $wl->{node_lines} }, { label => $label, line => $nodeline } if defined $nodeline && $nodeline =~ /\AVM-NIC /;
                    # A move is done when the node says the card is on the bridge asked for (it reads the card back from the guest): its marked
                    # last line names the bridge. An exit 0 without that line (an older script, which answered whatever the guest did) is not done.
                    if ($t->[0] eq 'move') {
                        my ($out) = reverse grep { length } split /\n/, ($r->{stdout} // '');
                        my $bridge = $t->[2];
                        $stage->("move on $label", sub { _fail('failed', "vm-nic-set $n move exited 0 but did not say the card is on $bridge (last line: " . ($out // 'none') . ')') })
                            unless defined $out && $out =~ /\AVM-NIC \S+ \S+ (?:moved|already-on) \Q$bridge\E\s*\z/;
                    }
                    $done++;
                }
            }
            elsif ($stat{$n}) {
                $stage->("vm-undefine of $n on $label", sub {
                    my $r = $wl->{runner}->call(mac => $mac, script => 'vm-undefine', args => [$n], input => undef);
                    _fail('failed', "vm-undefine $n exited " . ($r->{rc} // '?')) if ($r->{rc} // 1) != 0;
                });
            }
        }
    }

    #--- 4a. memory and CPUs of running guests: the mark, the node script, the read-back
    _apply_resources($wl, $name, $def, \@res, $label_of, ref $rec->{resources_pending} eq 'HASH') if @res;

    #--- 4b. the new disks: the mark, the volumes, the guest
    _add_disks($wl, $name, $def, $text, $path, $rec, $dpre) if $dpre;

    #--- 5. the definition, the reservations and names, the record, the mark
    $wl->_write_definition($name, $path, $text, 1);
    my @notes;
    if (%$netch) {
        my $cur = HPS::Workload::List::reserved($wl, $name);
        my $had = 0;
        for my $n (sort keys %$netch) {
            my $c = $netch->{$n};
            my $before = scalar @{ $cur->{$n} // [] };
            my $k = _rekey($cur->{$n}, $c->{old}, $c->{new}, $final{$n});
            $had += $before - @$k;
            if (@$k) { $cur->{$n} = $k } else { delete $cur->{$n} }
        }
        if ($reg->cluster_exists($wl->_cluster, HPS::Workload::Net::reserved_key($name))) {
            if (%$cur) { $reg->cluster_set($wl->_cluster, HPS::Workload::Net::reserved_key($name), $cur) }
            else { $reg->cluster_unset($wl->_cluster, HPS::Workload::Net::reserved_key($name)) }
            push @notes, "released $had DHCP reservation(s) of cards that changed network or were removed" if $had;
        }
    }
    push @notes, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($wl) });
    $wl->_rec_update($name, sub ($r) {
        for my $n (keys %$netch) {
            my $rv = $r->{vms}{$n};
            $rv->{define} = _define_with_nets($wl, $rv, $vmd{$n}) if ref $rv->{define} eq 'ARRAY';
            $rv->{macs} = [ grep { defined } @{ $final{$n} } ] if grep { defined } @{ $final{$n} };
            delete $rv->{macs} unless grep { defined } @{ $final{$n} };
        }
        for my $n (keys %vmd) {
            next unless ref $r->{vms}{$n} eq 'HASH';
            if ($vmd{$n}{provides_network}) { $r->{vms}{$n}{provides_network} = JSON::PP::true } else { delete $r->{vms}{$n}{provides_network} }
        }
        $r->{class} = $def->{class};
        delete $r->{nets_pending};
        delete $r->{disks_pending};
        delete $r->{resources_pending};
        for my $x (@{ $backed // [] }) {
            my ($n, undef, undef, $m) = @$x;
            my $rv = $r->{vms}{$n};
            delete $rv->{disks}{ $_->{disk} } for @$m;
            if (ref $rv->{define} eq 'ARRAY') {
                my ($g) = HPS::Workload::_disk_groups(@{ $rv->{define} });
                my ($want) = HPS::Workload::_disk_groups(@{ $wl->_define_args($wl->layout, $vmd{$n}, $wl->_vm_info($def, $vmd{$n})) });
                $rv->{define} = HPS::Workload::_args_without_disks($rv->{define}, scalar @$want) if @$g > @$want;
            }
        }
    });
    $out->{written} = 1;
    my @nl = @{ delete $wl->{node_lines} // [] };
    $out->{notes} = [ @{ $out->{notes} // [] }, @notes, map { "node $_->{label}: $_->{line}" } @nl ];
    $out->{node_lines} = [ map { $_->{line} } @nl ];
    $wl->_event('notice', $name, 'done', "define --replace $name ok: " . join(', ', map { "$_->{field} ($_->{class})" } @$changes) . " by $wl->{by}");
    return $res;
}

sub _show ($v) { return defined $v ? $J->encode($v) : 'none' }

# render($edit): the classification and the plan, as text.
sub render ($e, %o) {
    my $t = '';
    for my $c (@{ $e->{changes} }) {
        $t .= sprintf("  %-10s %s: %s -> %s\n", $c->{class}, $c->{field}, _show($c->{was}), _show($c->{now}));
        $t .= "             $c->{why}\n" if defined $c->{why};
        $t .= "             instead: $c->{instead}\n" if defined $c->{instead};
    }
    $t .= "  nothing differs from the stored definition\n" unless @{ $e->{changes} };
    $t .= sprintf("  %d. on %s: %s %s  (%s)\n", $_->{n}, $_->{host}, $_->{script}, join(' ', @{ $_->{args} }), $_->{what}) for @{ $e->{plan} };
    $t .= "  registry: the stored definition, the record (the cards' MACs and recorded vm-define), the DHCP reservations and DNS names follow\n" if grep { $_->{field} =~ /nets\z/ } @{ $e->{changes} };
    $t .= "  no disk is touched: no zvol, export, mirror, image or wipe call is made\n" if $e->{no_disk};
    $t .= "  no existing disk is touched: the volumes of the new disk are made on the storage hosts as create makes them, nothing is written to a disk the machine has, and no image is written\n" if $e->{new_disk};
    return $t;
}

1;
