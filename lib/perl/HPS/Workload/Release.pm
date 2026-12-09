package HPS::Workload::Release;
# hps-workload release NAME [--dry-run] (docs/WORKLOADS.md "Releasing a workload"; docs/BOOTSTRAP.md "Moving a base host to the layer").
#
# A machine that was a workload of the base becomes a host VM of its bootstrap layer host (hps-bootstrap host-vm-add): the workload record and
# its libvirt definition on the compute host go, the machine stays. Only a workload whose every disk is a whole disk of the compute host
# (host_disk) or that has no disk is released: it has no volume, export or mirror to remove. Released:
#   - the libvirt definition of each VM on its compute host (vm-undefine; the guest must be shut off or not defined), unless the compute host
#     does not answer: the record is released all the same and the result says the definition was not removed;
#   - the workload record workload_<name>, replaced by the note workload_<name>_destroyed with released true (create removes it again).
# Not touched: any disk, the host record of the machine (the one the layer's host VM record names), its DHCP reservation, the stored definition
# workloads/<name>.json (hps-workload create brings the workload back from it).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# release($wl, $name, dry_run => 0|1): {workload, dry_run, vms => {vm => {host, action}}, steps => [text], notes => [text], registry_only}
sub release ($wl, $name, %a) {
    my $dry = $a{dry_run} ? 1 : 0;
    _fail('usage', "workload name '$name' is not a name (lower case letters, digits and -)") unless defined $name && $name =~ /\A[a-z][a-z0-9-]{0,31}\z/;
    my $lock = $dry ? undef : $wl->_workload_lock($name);
    my $rec = $wl->_need_record($name, 'release');
    my $raw = eval { $wl->show_definition($name) };
    _fail('refused', "workload '$name' has no stored definition (workloads/$name.json): release keeps it, so create can bring the workload back, and there is none to keep") unless defined $raw;
    my $def = JSON::PP->new->utf8->decode($raw);

    # the disks: host_disk or none
    my @bad;
    for my $vm (@{ $def->{vms} // [] }) {
        for my $d (@{ $vm->{disks} // [] }) {
            push @bad, "$vm->{name}/$d->{name}" unless defined $d->{host_disk};
        }
    }
    _fail('refused', "workload '$name' has disks that are not a whole disk of the host (" . join(', ', @bad) . '): release is for a machine whose every disk is a host_disk or that has none; '
        . 'a volume is removed by destroy (and the data goes with it) or moved with the other verbs, never dropped by a release')
        if @bad;
    for my $k (qw(destroy_pending move_pending migrate_pending rename_pending)) {
        _fail('refused', "workload '$name' is marked $k: finish that operation first") if $rec->{$k};
    }

    # the nodes: each guest shut off or not defined; a compute host that does not answer is registry only
    my (%vms, @steps, @notes);
    my $registry_only = 0;
    for my $vm (@{ $def->{vms} // [] }) {
        my $v = $vm->{name};
        my $host = $rec->{vms}{$v}{host} // $vm->{compute_host};
        my ($rc, $out) = (undef, '');
        my $r = eval { $wl->{runner}->call(mac => $wl->_mac($host), script => 'vm-status', args => [$v], input => undef) };
        ($rc, $out) = $r ? ($r->{rc} // 1, $r->{stdout} // '') : (undef, '');
        if (defined $rc && $rc == 0) {
            my ($st) = $out =~ /^VM \Q$v\E (.+?)\s*$/m;
            _fail('refused', "VM $v is '" . ($st // 'in an unknown state') . "' on its host $host: stop it first (hps-workload stop $name); a guest that runs is not released. Nothing was changed")
                if ($st // '') ne 'shut off';
            $vms{$v} = { host => $host, action => 'undefine' };
            push @steps, "remove the libvirt definition of $v on $host (vm-undefine)";
        }
        elsif (defined $rc && $rc == 4) {
            $vms{$v} = { host => $host, action => 'none' };
            push @steps, "$v is not defined on $host: nothing to remove there";
        }
        else {
            $vms{$v} = { host => $host, action => 'registry-only' };
            $registry_only = 1;
            push @steps, "$v: the compute host $host did not answer: the libvirt definition is NOT removed (registry only)";
        }
    }
    push @steps, "remove the workload record of '$name' and keep a note that it was released (create brings it back from the stored definition)",
        'touch no disk, no host record, no DHCP reservation';
    my $out = { workload => $name, dry_run => $dry, vms => \%vms, steps => \@steps, notes => \@notes, registry_only => $registry_only };
    return $out if $dry;

    for my $v (sort grep { $vms{$_}{action} eq 'undefine' } keys %vms) {
        my $r = eval { $wl->{runner}->call(mac => $wl->_mac($vms{$v}{host}), script => 'vm-undefine', args => [$v], input => undef) };
        my $rc = $r ? ($r->{rc} // 1) : undef;
        if (!defined $rc || ($rc != 0 && $rc != 4 && $rc != 3)) {
            $vms{$v}{action} = 'registry-only';
            $out->{registry_only} = 1;
            push @notes, "the libvirt definition of $v was not removed (vm-undefine " . (defined $rc ? "exited $rc" : 'did not answer') . "); the record is released all the same";
        }
        elsif ($rc == 3) {
            _fail('refused', "VM $v is not shut off on its host: stop it first (hps-workload stop $name). Nothing was changed except the VMs undefined before it: "
                . (join(', ', sort grep { $vms{$_}{action} eq 'undefined' } keys %vms) || 'none'));
        }
        else { $vms{$v}{action} = 'undefined' }
    }
    my $reg = $wl->{registry};
    $reg->cluster_unset($wl->_cluster, "workload_$name");
    $reg->cluster_set($wl->_cluster, "workload_${name}_destroyed",
        { at => $wl->_stamp, by => $wl->{by}, forgotten => JSON::PP::false, released => JSON::PP::true,
          ($out->{registry_only} ? (registry_only => JSON::PP::true) : ()) });
    push @notes, 'the libvirt definition was not removed on the compute host (it did not answer, or refused): remove it there with vm-undefine when it is back'
        if $out->{registry_only};
    $wl->_event('notice', $name, 'done', "release $name ok by $wl->{by}" . ($out->{registry_only} ? ' (registry only: a libvirt definition was not removed)' : ''));
    return $out;
}

sub render ($r) {
    my $t = ($r->{dry_run} ? 'Dry run: ' : '') . "release $r->{workload}\n";
    $t .= "  - $_\n" for @{ $r->{steps} };
    $t .= "  nothing is changed\n" if $r->{dry_run};
    $t .= "  note: $_\n" for @{ $r->{notes} // [] };
    return $t;
}

1;
