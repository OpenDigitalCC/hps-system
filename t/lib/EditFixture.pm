package EditFixture;
# MoveFixture's cluster and simulated node runner, with guests that have cards: vm-define records the --net bridges and --mac
# options, vm-status prints one NIC line per card, vm-nic-set moves, adds and removes cards the way the node script does, and
# net-bridge-ensure succeeds. The layout also has lan2, prov, and the segments acme-lan (the tenant's own) and other-lan (another tenant's).
use strict;
use warnings;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;

package EditSim {
    our @ISA = ('MoveSim');
    sub call {
        my ($s, %c) = @_;
        my ($mac, $script, @a) = ($c{mac}, $c{script}, @{ $c{args} });
        my $ok = sub { return { rc => 0, stdout => $_[0] // "ok $script\n", stderr => '' } };
        if ($script =~ /\A(?:vm-define|vm-status|vm-nic-set|vm-disk-add|vm-resources-set|vm-undefine|net-bridge-ensure|vm-start|vm-stop)\z/) {
            push @{ $s->{calls} }, {%c};
            $s->{hook}->($s, %c) if $s->{hook};
            if (!($script eq 'vm-nic-set' && ($a[0] // '') eq '--probe') && defined(my $rc = delete $s->{once}{"$mac $script"})) { return { rc => $rc, stdout => '', stderr => "boom from $script\n" } }
            my $key = $a[0] ? "$mac $a[0]" : '';
            if ($script eq 'net-bridge-ensure') { return $ok->() }
            if ($script eq 'vm-define') {
                my @cards;
                for (my $i = 1; $i < @a; $i++) {
                    if ($a[$i] eq '--net') { push @cards, { bridge => $a[ ++$i ], mac => sprintf('52:54:00:aa:%02x:%02x', scalar(keys %{ $s->{domain} }) + 1, scalar @cards) } }
                    elsif ($a[$i] eq '--mac') { $cards[-1]{mac} = $a[ ++$i ] }
                }
                $s->{domain}{$key} = 'shut off';
                my %arg = map { $a[$_] => $a[ $_ + 1 ] } grep { $a[$_] =~ /\A--(?:memory|vcpus)(?:-max)?\z/ } 1 .. $#a - 1;
                # what virsh dominfo says of the domain: the maximum, the figure it has now (the balloon), the CPUs
                $s->{info}{$key} = { mem => $arg{'--memory'}, mem_max => $arg{'--memory-max'} // $arg{'--memory'}, vcpus => $arg{'--vcpus'}, vcpus_max => $arg{'--vcpus-max'} // $arg{'--vcpus'} };
                $s->{cards}{$key} = \@cards;
                $s->{disks}{$key} = [ map { $a[ $_ + 1 ] } grep { $a[$_] eq '--disk' } 0 .. $#a - 1 ];
                return $ok->("VM $a[0] defined\n");
            }
            if ($script eq 'vm-undefine') { delete $s->{domain}{$key}; delete $s->{cards}{$key}; return $ok->() }
            if ($script eq 'vm-start') { $s->{domain}{$key} = 'running'; return $ok->() }
            if ($script eq 'vm-stop') { $s->{domain}{$key} = 'shut off' if exists $s->{domain}{$key}; return $ok->() }
            if ($script eq 'vm-status') {
                my $st = $s->{domain}{$key};
                return { rc => 4, stdout => '', stderr => "[vm-status] $a[0] is not defined\n" } unless defined $st;
                my $i = 0;
                my $inf = $s->{info}{$key};
                my $res = defined $inf && defined $inf->{mem} && $st eq 'running' ? "RES $a[0] memory-max=$inf->{mem_max} memory-now=$inf->{mem} balloon=" . ($inf->{balloon} // $inf->{mem}) . " vcpus-max=$inf->{vcpus_max} vcpus-now=$inf->{vcpus}\n" : '';
                return $ok->((defined $inf && defined $inf->{mem} ? 'Max memory:     ' . ($inf->{mem_max} * 1024) . ' KiB' . "\nUsed memory:    " . ($inf->{mem} * 1024) . " KiB\nCPU(s):         $inf->{vcpus}\n" : '') . $res . (join '', map { "NIC $a[0] " . $i++ . " - $_->{bridge} $_->{mac} vlans=- mtu=1500\n" } @{ $s->{cards}{$key} }) . "VM $a[0] $st\n");
            }
            if ($script eq 'vm-resources-set') {
                return { rc => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" } if $s->{no_res_script};
                my $probe = $a[0] eq '--probe';
                my ($vm, $what, $val) = $probe ? ($a[1]) : @a;
                $key = "$mac $vm";
                my ($st, $inf) = ($s->{domain}{$key}, $s->{info}{$key});
                return { rc => 4, stdout => '', stderr => "not defined\n" } unless defined $st;
                return $ok->("VM-RES-PROBE $vm $st memory-max=$inf->{mem_max} memory-now=$inf->{mem} vcpus-max=$inf->{vcpus_max} vcpus-now=$inf->{vcpus} floor=256\n") if $probe;
                return { rc => 3, stdout => '', stderr => "refused: $vm is $st\n" } unless $st eq 'running';
                if ($what eq 'memory') {
                    return { rc => 3, stdout => '', stderr => "refused: $val MiB is above the maximum the guest was defined with ($inf->{mem_max} MiB)\n" } if $val > $inf->{mem_max};
                    return { rc => 1, stdout => '', stderr => "VM-RES-FAILED $vm memory the balloon is at $inf->{mem} MiB after 20 s, asked $val MiB\n" } if $s->{res_stuck} && $val > $inf->{mem};
                    my ($was, $how) = ($inf->{mem}, $val == $inf->{mem} ? 'unchanged' : $val > $inf->{mem} ? 'raised' : 'lowered');
                    if ($val < $inf->{mem} && defined $s->{res_gives_back}) { $inf->{balloon} = $s->{res_gives_back}; $inf->{mem} = $val; $how = 'requested' }
                    else { $inf->{mem} = $val; delete $inf->{balloon} }
                    $s->{res_calls}++;
                    return { rc => 0, stdout => "VM-RES $vm memory $how asked=$val actual=" . ($inf->{balloon} // $inf->{mem}) . "\n", stderr => '' };
                }
                return { rc => 3, stdout => '', stderr => "refused: $val CPUs is above the maximum the guest was defined with ($inf->{vcpus_max})\n" } if $val > $inf->{vcpus_max};
                return { rc => 3, stdout => '', stderr => "refused: taking CPUs away from a running guest is not done live\n" } if $val < $inf->{vcpus};
                return { rc => 1, stdout => '', stderr => "VM-RES-FAILED $vm vcpus the hypervisor reports $inf->{vcpus} CPUs after 10 s, asked $val\n" } if $s->{res_cpu_stuck};
                my $how = $val == $inf->{vcpus} ? 'unchanged' : 'raised';
                $inf->{vcpus} = $val;
                return { rc => 0, stdout => "VM-RES $vm vcpus $how asked=$val actual=$val\n", stderr => "[vm-resources-set] VM-RES-NOTE $vm vcpus the hypervisor has $val CPUs; the guest must bring the added ones online (/sys/devices/system/cpu/cpuN/online)\n" };
            }
            if ($script eq 'vm-disk-add' && $s->{no_disk_script}) {

                return { rc => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" };
            }
            if ($script eq 'vm-disk-add' && $a[0] eq '--probe') {
                my $k = "$mac $a[1]";
                return { rc => 4, stdout => '', stderr => "not defined\n" } unless defined $s->{domain}{$k};
                return $ok->("VM-DISK-PROBE $a[1] $s->{domain}{$k} free-slots=" . ($s->{disk_slots} // 'unknown') . ' disks=' . scalar(@{ $s->{disks}{$k} // [] }) . " bus=virtio\n");
            }
            if ($script eq 'vm-disk-add') {
                my ($vm, $dev, undef, $pos) = @a;
                $key = "$mac $vm";
                return { rc => 4, stdout => '', stderr => "not defined\n" } unless defined $s->{domain}{$key};
                return { rc => 5, stdout => '', stderr => "not applied, nothing changed: no free PCIe slot\n" } if $s->{no_disk_slot} && $s->{domain}{$key} eq 'running';
                return { rc => 1, stdout => '', stderr => "VM-DISK-FAILED $vm vdb the guest lists no disk with the serial $vm-d$pos\n" } if $s->{disk_stuck};
                return $ok->("ok vm-disk-add\n") if $s->{disk_silent};
                push @{ $s->{disks}{$key} }, $dev unless grep { $_ eq $dev } @{ $s->{disks}{$key} // [] };
                return $ok->("VM-DISK $vm vdb added $vm-d$pos\n");
            }
            if ($script eq 'vm-nic-set' && $s->{no_nic_script}) {
                return { rc => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" };
            }
            if ($script eq 'vm-nic-set' && $a[0] eq '--probe') {
                my $k = "$mac $a[1]";
                return { rc => 4, stdout => '', stderr => "not defined\n" } unless defined $s->{domain}{$k};
                my $o = join '', map { "VM-NIC-CARD $a[1] $_->{mac} domiflist=tap$_->{mac} master=$_->{bridge} xml-bridge=$_->{bridge}\nVM-NIC-XPATH $a[1] $_->{mac} 1 line(s), quotes double\n" } @{ $s->{cards}{$k} // [] };
                return $ok->($o . "VM-NIC-PROBE $a[1] $s->{domain}{$k} free-slots=" . ($s->{free_slots} // 'unknown') . "\n");
            }
            if ($script eq 'vm-nic-set') {
                my ($vm, $op, $m, $br) = @a;
                $key = "$mac $vm";
                return { rc => 4, stdout => '', stderr => "not defined\n" } unless defined $s->{domain}{$key};
                my $cards = $s->{cards}{$key};
                if ($op eq 'add') {
                    return { rc => 5, stdout => '', stderr => "no free PCIe slot\n" } if $s->{no_slot};
                    push @$cards, { bridge => $br, mac => $m };
                }
                elsif ($op eq 'move') {
                    my ($c) = grep { $_->{mac} eq $m } @$cards; return { rc => 3, stdout => '', stderr => "no such card\n" } unless $c;
                    # the lab (3 December 2026): update-device answered and the guest's card stayed; the node script now reads the card back
                    if ($s->{move_stuck}) {
                        return { rc => 1, stdout => '', stderr => "VM-NIC-FAILED $vm $m the card is on $c->{bridge}, not $br\n" } unless $s->{move_old_script};
                        return $ok->("VM-NIC $vm $m moved $br\n") if $s->{move_old_script} eq 'lies';
                        return $ok->('');
                    }
                    $c->{bridge} = $br;
                    return { rc => 0, stdout => "VM-NIC $vm $m moved $br\n", stderr => "VM-NIC-METHOD $vm $m ip-link\n" };
                }
                elsif ($op eq 'remove') { @$cards = grep { $_->{mac} ne $m } @$cards; return $ok->("VM-NIC $vm $m removed\n") }
                return $ok->("VM-NIC $vm $m " . ($op eq 'add' ? "added $br" : $op) . "\n");
            }
        }
        return MoveSim::call($s, %c);
    }
}

# setup(%o): ($f, $wl, $sim): MoveFixture::setup with the layout, the allocation of acme to mgmt, db and acme-lan (and lan2, other-lan when asked), and the sim.
sub setup {
    my %o = @_;
    my ($f, $wl, $sim) = MoveFixture::setup();
    bless $sim, 'EditSim';
    $f->{reg}->cluster_set('lab', 'network_layout', {
        mgmt => { cidr => '192.0.2.0/24', vlan => undef, bridge => 'br-mgmt', purpose => 'workload' },
        db => { cidr => '198.51.100.0/24', vlan => 41, bridge => 'br-db', purpose => 'workload' },
        lan2 => { cidr => '203.0.113.0/24', vlan => 42, bridge => 'br-lan2', purpose => 'workload' },
        prov => { cidr => '10.100.1.0/24', vlan => undef, bridge => 'br-prov', purpose => 'provisioning' },
        'acme-lan' => { bridge => 'br-acme', purpose => 'workload', segment => JSON::PP::true, tenant => 'acme' },
        'other-lan' => { bridge => 'br-other', purpose => 'workload', segment => JSON::PP::true, tenant => 'other' },
    });
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ],
        mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20, nets => $o{nets} // [ 'mgmt', 'db', 'acme-lan', 'other-lan' ]);
    return ($f, $wl, $sim);
}

# running($wl, $name, %o): defined (the tenant's way), created and started: its record holds its MACs.
sub running {
    my ($wl, $name, %o) = @_;
    my $d = MoveFixture::tdefine($wl, $name, %o);
    $wl->run('create', $name);
    $wl->run('start', $name);
    return $d;
}

# edit($wl, $name, \&mutate, %a): define --replace with the stored definition changed by mutate($raw); the result, or dies.
sub edit {
    my ($wl, $name, $mut, %a) = @_;
    my $raw = MoveFixture::def_of($wl, $name);
    $mut->($raw);
    return $wl->define($name, JSON::PP->new->canonical->pretty->encode($raw), replace => 1, %a);
}

# state($f, $wl, $name): what a refused edit must not change
sub state {
    my ($f, $wl, $name) = @_;
    return JSON::PP->new->canonical->encode({ def => MoveFixture::def_of($wl, $name), rec => MoveFixture::rec_of($f, $name),
        x1 => MoveFixture::exports_of($f, 'sch-001'), x2 => MoveFixture::exports_of($f, 'sch-002'),
        resv => $f->{reg}->cluster_exists('lab', "workloadnet_$name") ? $f->{reg}->cluster_get_json('lab', "workloadnet_$name") : undef });
}

1;
