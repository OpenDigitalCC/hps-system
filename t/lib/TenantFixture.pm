package TenantFixture;
# Shared setup for the allocation, capacity and tenant-define tests: DrainFixture's
# workload fixture (host sch-001, a recording runner), a second host sch-002, a shim
# hps-run for the command line tools, and small tenant definitions.
use strict;
use warnings;
use JSON::PP;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use DrainFixture;
use HPS::Allocation;

our $MAC2 = $StorageFixture::MAC2;
our $MAC3 = '525400000003';    # tch-001: a thin compute host, no pool

# RESERVE as host-resources prints it: 80 GiB host, 65536 MiB for guests, CPUs 1-7 for guests.
our $RESERVE = "RESERVE roles=none roles_from=none cpus=8 host_cpus=0 guest_cpus=1-7 mem_total_mib=16384 host_mem_mib=2048 arc_max_mib=- guest_mem_max_mib=65536 min_free_mib=-\n";
our $POOL = "lab\tsize\t100G\t-\nlab\tallocated\t10G\t-\n";

# setup(): ($f, $wl, $tmp, \%env). The registry has sch-001 and sch-002 (both pool lab) and tch-001 (thin: no pool).
sub setup {
    my ($f, $wl) = DrainFixture::setup();
    $f->{reg}->host_set($MAC2, 'STATE', 'NETWORK_BOOT');
    $f->{reg}->host_set($MAC2, 'TYPE', 'SCH');
    $f->{reg}->host_set($MAC2, 'HOSTNAME', 'sch-002');
    $f->{reg}->host_set($MAC2, 'storage_pool', 'lab');
    $f->{reg}->host_set($StorageFixture::MAC, 'storage_pool', 'lab');
    $f->{reg}->host_set($MAC3, 'STATE', 'NETWORK_BOOT');
    $f->{reg}->host_set($MAC3, 'TYPE', 'TCH');
    $f->{reg}->host_set($MAC3, 'HOSTNAME', 'tch-001');
    my $tmp = tempdir(CLEANUP => 1);
    StorageFixture::write_hps_run_shim("$tmp/hps-run");
    my %env = (HPS_CONFIG_BASE => $f->{base}, HPS_SYSTEM_REGISTRY => "$f->{base}/system.db", HPS_RESOURCES => $f->{base},
        HPS_RUN_CMD => "$tmp/hps-run", SHIM_DIR => $tmp, HPS_WORKLOAD_NO_SYSLOG => 1, SUDO_USER => 'tester',
        FAKE_HOST_RESOURCES => $RESERVE, FAKE_POOL_INSPECT => $POOL);
    return ($f, $wl, $tmp, \%env);
}

# alloc($f, $tenant, %o): store an allocation (defaults: 4096 MiB, 4 vcpus, 100 GiB, 5 workloads, net mgmt, host sch-001, single copy).
# hosts => [..] names several compute hosts instead of the default host.
sub alloc {
    my ($f, $tenant, %o) = @_;
    # The placement choice is the operator's: single copy unless disk_hosts are given, or unchosen => 1 (an older stored allocation).
    my $unchosen = delete $o{unchosen};
    $o{single_copy} = 1 unless $unchosen || defined $o{disk_hosts} || exists $o{single_copy};
    my %base = (mem_mib => 4096, vcpus => 4, disk_gib => 100, workloads => 5, nets => ['mgmt']);
    $base{host} = 'sch-001' unless exists $o{hosts};
    my $a = HPS::Allocation::normalise({ %base, %o });
    return HPS::Allocation::set($f->{reg}, 'lab', $tenant, $a, at => 'then', by => 'tester');
}

# tdef($name, %o): a definition as a tenant sends it.
sub tdef {
    my ($name, %o) = @_;
    return { name => $name, vms => [ { name => "$name-vm", memory_mib => $o{mem} // 1024, vcpus => $o{vcpus} // 1,
        image => 'debian-13-generic-amd64', nets => $o{nets} // ['mgmt'], disks => [ { name => 'root', size => $o{disk} // '10G' } ] } ] };
}

# odef($name, $tenant, %o): a definition an operator writes (disks placed by hand), with a tenant label.
sub odef {
    my ($name, $tenant, %o) = @_;
    my $d = DrainFixture::wdef($name, undef, mem => $o{mem} // 1024);
    $d->{tenant} = $tenant if defined $tenant;
    $d->{vms}[0]{vcpus} = $o{vcpus} if defined $o{vcpus};
    $d->{vms}[0]{nets} = $o{nets} if defined $o{nets};
    $d->{vms}[0]{disks}[0]{size} = $o{disk} if defined $o{disk};
    $d->{vms}[0]{disks}[0]{legs} = $o{legs} if defined $o{legs};
    return $d;
}

# add_compute($f, @names): more compute hosts (SCH, pool lab), numbered from MAC 525400000010, each registered and paired.
# pair($f, @names) marks existing hosts paired, which a host must be to be chosen by HPS::Placement.
our $NEXT = 0x10;
sub add_compute {
    my ($f, @names) = @_;
    for my $n (@names) {
        my $mac = sprintf('5254000000%02x', $NEXT++);
        $f->{reg}->host_set($mac, 'STATE', 'NETWORK_BOOT');
        $f->{reg}->host_set($mac, 'TYPE', 'SCH');
        $f->{reg}->host_set($mac, 'HOSTNAME', $n);
        $f->{reg}->host_set($mac, 'storage_pool', 'lab');
        $f->{reg}->host_set($mac, 'ctrl_exec_paired_at', 1000);
        $f->{macs}{$n} = $mac;
    }
    return;
}
sub mac_of { my ($f, $n) = @_; return $f->{macs}{$n} // { 'sch-001' => $StorageFixture::MAC, 'sch-002' => $MAC2, 'tch-001' => $MAC3 }->{$n} }
sub pair { my ($f, @names) = @_; $f->{reg}->host_set(mac_of($f, $_), 'ctrl_exec_paired_at', 1000) for @names; return }

sub js { return JSON::PP->new->canonical->pretty->encode($_[0]) }

# run_cli($tmp, $bin, \@args, stdin => TEXT): ($exit, $stdout, $stderr).
sub run_cli {
    my ($tmp, $bin, $args, %o) = @_;
    my $in = '/dev/null';
    if (defined $o{stdin}) {
        $in = "$tmp/stdin.in";
        open(my $h, '>', $in) or die "$in: $!";
        binmode $h;
        print {$h} $o{stdin};
        close $h;
    }
    my @cmd = map { "'$_'" } ($^X, "-I$Bin/../lib/perl", "$Bin/../bin/$bin", @$args);
    my $out = qx(@cmd < '$in' 2>'$tmp/stderr');
    my $rc = $? >> 8;
    open(my $e, '<', "$tmp/stderr") or die;
    local $/;
    my $err = <$e>;
    close $e;
    return ($rc, $out, $err);
}

sub slurp { my ($p) = @_; open(my $h, '<', $p) or die "$p: $!"; local $/; return scalar <$h> }

# calls($tmp): the node calls the shim saw, one line each.
sub calls { my ($tmp) = @_; return -e "$tmp/args" ? split(/\n/, slurp("$tmp/args")) : () }

1;
