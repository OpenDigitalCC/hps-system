package HPS::Workload::HostVm;
# Where a workload's machine and a host VM of a bootstrap host meet (docs/BOOTSTRAP.md, "Moving a base host to the layer").
#
# A machine of the base is a workload (hps-workload) while the base boots the starter, and a host VM of its layer host
# (hps-bootstrap host-vm-add) once the base has been deployed as a bootstrap layer host. The two records name the same MAC. Pure
# registry reads, no node is called:
#   layer_macs($reg)          the MACs the bootstrap hosts run machines under (host VMs, and a cluster VM): {mac12 => {...}}
#   workloads_with_mac($reg, $mac12, $cluster)  the workloads whose record still names a NIC with that MAC
# hps-bootstrap host-vm-add refuses a MAC a workload record still names; autostart skips a guest whose MAC is a host VM.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use HPS::Registry ();

# layer_macs($reg): {mac12 => {kind => 'host VM'|'cluster VM', name, host (the registry MAC of the bootstrap host), hostname}} for the
# registry MAC and the NIC MAC of every host VM and cluster VM recorded on any host.
sub layer_macs ($reg) {
    my %out;
    for my $h ($reg->host_list_all) {
        my $hostname = $reg->host_exists($h, 'HOSTNAME') ? $reg->host_get($h, 'HOSTNAME') : undef;
        $hostname =~ s/\s+\z// if defined $hostname;
        if ($reg->host_exists($h, 'host_vms')) {
            my $v = eval { $reg->host_get_json($h, 'host_vms') };
            for my $r (ref $v eq 'ARRAY' ? @$v : ()) {
                next unless ref $r eq 'HASH';
                for my $k (qw(registry_mac nic_mac)) {
                    my $m = eval { HPS::Registry::normalise_mac($r->{$k}) } // next;
                    $out{$m} //= { kind => 'host VM', name => $r->{name}, host => $h, hostname => $hostname };
                }
            }
        }
        if ($reg->host_exists($h, 'cluster_vm')) {
            my $r = eval { $reg->host_get_json($h, 'cluster_vm') };
            if (ref $r eq 'HASH') {
                for my $k (qw(registry_mac nic_mac)) {
                    my $m = eval { HPS::Registry::normalise_mac($r->{$k}) } // next;
                    $out{$m} //= { kind => 'cluster VM', name => 'cluster-vm', host => $h, hostname => $hostname };
                }
            }
        }
    }
    return \%out;
}

# workloads_with_mac($reg, $mac12): [{workload, vm}] for each workload record (not the stored note of a destroyed one) that holds the MAC
# as a NIC of one of its VMs: the macs vm-define reported at create, or a --mac in the recorded vm-define arguments.
sub workloads_with_mac ($reg, $mac) {
    my @found;
    my $cluster = eval { $reg->active_cluster } // return @found;
    for my $key (sort grep { /\Aworkload_[a-z][a-z0-9-]*\z/ && !/_destroyed\z/ } $reg->cluster_list($cluster)) {
        my $rec = eval { $reg->cluster_get_json($cluster, $key) };
        next unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
        (my $name = $key) =~ s/\Aworkload_//;
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $v = $rec->{vms}{$vm};
            next unless ref $v eq 'HASH';
            my @macs = (ref $v->{macs} eq 'ARRAY' ? @{ $v->{macs} } : ());
            if (ref $v->{define} eq 'ARRAY') {
                my @d = @{ $v->{define} };
                push @macs, map { $d[$_ + 1] } grep { defined $d[$_] && !ref $d[$_] && $d[$_] eq '--mac' } 0 .. $#d - 1;
            }
            my $hit = grep { my $n = eval { HPS::Registry::normalise_mac($_) }; defined $n && $n eq $mac } grep { defined && !ref } @macs;
            push @found, { workload => $name, vm => $vm } if $hit;
        }
    }
    return @found;
}

1;
