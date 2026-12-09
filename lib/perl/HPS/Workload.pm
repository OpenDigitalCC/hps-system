package HPS::Workload;
# IPS-side driver of a workload: a named set of VMs, each with disks that are
# mirrors of two legs (a local zvol and/or a remote iSCSI LUN). Every node
# action is a ctrl-exec script (node-manager/nixos-26/scripts/) called through
# scripts/hps-run.sh; this module decides which scripts run on which host, in
# which order, and records the outcome in the cluster registry key
# workload_<name>. Zvols are created and destroyed through HPS::Storage (its
# zvol-create / zvol-destroy), never by a second implementation.
#
# validate($def, layout => $layout) checks a definition and dies with
# HPS::Keysafe::Error (kind 'refused') naming the first problem.
# plan($op, $name, %a) returns the node calls; run(...) executes them.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP;
use Encode ();
use Digest::SHA ();
use MIME::Base64 ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_NOFOLLOW LOCK_EX LOCK_NB);
use POSIX qw(strftime);
use Time::HiRes ();
use HPS::Event ();
use HPS::Freeze ();
use HPS::Registry;
use HPS::Keysafe;
use HPS::NodeAnswer ();
use HPS::Vxlan ();
use HPS::Storage;
use HPS::Metrics ();
use HPS::IssueHeal ();
use HPS::Issues ();
use HPS::Workload::List ();
use HPS::Workload::Net ();
use HPS::Capacity ();
use HPS::Placement ();
use HPS::Labels ();
use HPS::Allocation ();
use HPS::Workload::Snapshot ();

my $NAME_RE  = qr/^[a-z][a-z0-9-]{0,31}\z/;
my $NAME_RE_S = '[a-z][a-z0-9-]{0,31}';    # the same, to build a longer pattern
my $NET_RE    = qr/^[a-z][a-z0-9-]{0,39}\z/;    # a network name: a vxlan segment <tenant>-<short> may have 40 characters
my $IMAGE_RE = qr/^[a-z0-9][a-z0-9._-]{0,63}\z/;
my $SIZE_RE  = qr/^[1-9][0-9]*[MGT]\z/;
my $POOL_RE  = qr/^[a-z][a-z0-9_.-]*\z/;
my $IQN_RE   = qr/^iqn\.[A-Za-z0-9._:-]+\z/;
my $ADDR_RE  = qr/^[0-9]{1,3}(?:\.[0-9]{1,3}){3}\z/;
my $HOST_RE  = qr/^[A-Za-z0-9][A-Za-z0-9_.:-]*\z/;     # MAC or registry HOSTNAME
# access.ssh_keys: OpenSSH public key lines (type, base64 blob, optional comment; no options field).
my %KEY_TYPE = map { $_ => 1 } qw(ssh-ed25519 ssh-rsa ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521
    sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com);
my $KEY_MAX  = 2048;    # bytes of one key line
my $KEYS_MAX = 32;      # keys in the list

# vm-define takes --disk 1..8 times.
my $MAX_DISKS = 8;

my %OPS = map { $_ => 1 } qw(create start stop destroy status grow-disk console suspend resume resume-paused drop-disk);
my %TOP = map { $_ => 1 } qw(name project access vms class flavour egress dns tenant apart_from needs);
# The owner label (docs/TENANTS.md): the tenant a workload belongs to, a name and
# nothing more. A workload without it belongs to no tenant.
our $TENANT_RULE = '1-32 of a-z 0-9 -, starting with a letter';
my $TENANT_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;
# The workload's class (docs/WORKLOADS.md "Classes"): what
# happens to it when its host must go down (hps-workload drain). Not the
# per-VM priority, which is the start and stop order inside one workload.
our $CLASS_DEFAULT = 3;
our $CLASS_RULE = 'a whole number 1 to 4 (1 core, 2 customer-facing, 3 ordinary, 4 batch and test; default 3)';
my %VMK = map { $_ => 1 } qw(name memory_mib vcpus memory_max_mib vcpus_max image disks nets priority compute_host boot hardware seed provides_network boot_server boot_nic
    cpu_weight cpu_max_pct mem_hard_limit_mib io_weight);
my %NICK = map { $_ => 1 } qw(net pvid tagged model);
my %HWK  = map { $_ => 1 } qw(disk_bus smbios);
my %SMK  = map { $_ => 1 } qw(vendor product serial);
my %NIC_MODELS = map { $_ => 1 } qw(virtio e1000e rtl8139);
my %DISK_BUSES = map { $_ => 1 } qw(virtio scsi sata);
my $SMBIOS_RE = qr/^[A-Za-z0-9][A-Za-z0-9 ._-]{0,62}\z/;
my %DSK = map { $_ => 1 } qw(name size legs iops_max mbps_max mbps_max_derived host_disk memory keep);
# keep: true makes the disk outlive its machine (docs/WORKLOADS.md "A disk that outlives its machine"): destroy leaves its volumes,
# exports and mirror legs where they are and create attaches them again. Only a disk HPS makes as a volume can be kept.
# memory: the size of a disk held in the memory of the compute host (docs/WORKLOADS.md "A disk held in memory"): the same
# size syntax as size, from $HPS::Capacity::MEMDISK_MIN_MIB up to $HPS::Capacity::MEMDISK_MAX_MIB.
# host_disk: a name under /dev/disk/by-id/ on the machine's compute host (docs/WORKLOADS.md "A whole disk of the host"):
# a plain token, never a path, and not a name that is only dots.
my $HOST_DISK_RE = qr/\A[A-Za-z0-9][A-Za-z0-9_.:+-]{0,127}\z/;
my $HOST_DISK_RULE = 'a name under /dev/disk/by-id/: letters, digits and _ . : + -, no /, starting with a letter or digit';
# Resource limits (docs/WORKLOADS.md "Resource limits"): field => [min, max] and
# the vm-define option; per VM, then per disk.
my @VM_LIMITS = ([ cpu_weight => 1, 10000, '--cpu-weight' ], [ cpu_max_pct => 1, 100, '--cpu-max-pct' ],
    [ mem_hard_limit_mib => 384, 1048576, '--mem-hard-limit' ], [ io_weight => 10, 1000, '--io-weight' ]);
my @DISK_LIMITS = ([ iops_max => 1, 99999999, '--disk-iops' ], [ mbps_max => 1, 999999, '--disk-mbps' ]);
my %LEG = map { $_ => 1 } qw(host pool iqn portal managed);
# A cloud-init NoCloud seed (vm-seed-write): the largest text of each field, in bytes.
our %SEED_MAX = (user_data => 64 * 1024, network_config => 16 * 1024, meta_data => 4 * 1024);

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# A definition write or removal refuses while the state is frozen (docs/STATE.md, "The freeze").
sub _frozen ($self) {
    my $base = eval { $self->{registry}->config_base } // return;
    my $line = HPS::Freeze::refusal($base);
    _fail('refused', $line) if defined $line;
    return;
}

sub ops { my @sorted = sort keys %OPS; return @sorted }

# restart_steps(force => 0|1): what a restart is, in order: the stop (with --force when asked: the stop half
# takes it, as stop does), then the start. [[verb, @flags], ...]. hps-workload restart and hps-tenant restart
# both run this list, so there is one definition of a restart.
sub restart_steps (%o) {
    return ([ 'stop', ($o{force} ? ('--force') : ()) ], [ 'start' ]);
}

# restart_run($runner, force => 0|1, before => CODE): run_steps over restart_steps.
sub restart_run ($runner, %o) { return run_steps($runner, [ restart_steps(force => $o{force}) ], before => $o{before}) }

# run_steps($runner, \@steps, before => CODE): run the steps ([verb, @flags], as restart_steps gives them) through
# $runner->($verb, @flags), which returns the exit code of that verb (undef when it could not be run).
# before => CODE->($verb) is asked before each step and a false answer stops the sequence (the tenant tool
# re-checks the owner there). Stops at the first step that does not return 0. Returns
# {rc, step, done => [verbs finished]}: rc 0 when every step ended 0 (step is then the last one); otherwise
# the exit code of the step that did not (undef when it could not be run, or when before said no) and its
# name in step.
sub run_steps ($runner, $steps, %o) {
    my @done;
    my $last;
    for my $s (@$steps) {
        my ($verb, @flags) = @$s;
        $last = $verb;
        return { rc => undef, step => $verb, done => [@done], stopped => 1 } if $o{before} && !$o{before}->($verb);
        my $rc = $runner->($verb, @flags);
        return { rc => $rc, step => $verb, done => [@done] } if !defined $rc || $rc != 0;
        push @done, $verb;
    }
    return { rc => 0, step => $last, done => [@done] };
}

#=== definition ==================================================================

sub _bad ($where, $msg) { _fail('refused', "$where: $msg") }

sub _plain ($v) { return defined $v && !ref $v }

sub _int_in ($v, $lo, $hi) { return _plain($v) && $v =~ /^[0-9]+\z/ && $v >= $lo && $v <= $hi }

sub _only ($where, $h, $allowed) {
    for my $k (sort keys %$h) { _bad($where, "unknown field '$k'") unless $allowed->{$k} }
    return;
}

sub _validate_leg ($where, $leg) {
    _bad($where, 'a leg must be an object') unless ref $leg eq 'HASH';
    _only($where, $leg, \%LEG);
    _bad($where, "host must match $HOST_RE") unless _plain($leg->{host}) && $leg->{host} =~ $HOST_RE;
    my ($has_pool, $has_iqn) = (exists $leg->{pool}, exists $leg->{iqn});
    _bad($where, 'a leg is {host,pool} (local zvol) or {host,iqn} (remote LUN), not both and not neither')
        unless $has_pool xor $has_iqn;
    if ($has_pool) {
        _bad($where, "pool must match $POOL_RE") unless _plain($leg->{pool}) && $leg->{pool} =~ $POOL_RE;
        _bad($where, 'portal is only for an iqn leg') if exists $leg->{portal};
        _bad($where, 'managed is only for an iqn leg') if exists $leg->{managed};
        return { host => "$leg->{host}", pool => "$leg->{pool}" };
    }
    _bad($where, "iqn must match $IQN_RE") unless _plain($leg->{iqn}) && $leg->{iqn} =~ $IQN_RE;
    _bad($where, 'portal must be an IPv4 address')
        if exists $leg->{portal} && !(_plain($leg->{portal}) && $leg->{portal} =~ $ADDR_RE);
    # managed: HPS made this remote leg for a tenant (HPS::Workload::Tenant::prepare writes it; a tenant cannot,
    # its definition may carry no legs): create makes the zvol and the export on the leg's host, destroy removes them.
    # A remote leg without it is the operator's own and is never made by create.
    if (exists $leg->{managed}) {
        _bad($where, 'managed must be true (or left out)')
            unless JSON::PP::is_bool($leg->{managed}) ? $leg->{managed} : _plain($leg->{managed}) && $leg->{managed} eq '1';
    }
    return { host => "$leg->{host}", iqn => "$leg->{iqn}", (exists $leg->{portal} ? (portal => "$leg->{portal}") : ()),
        (exists $leg->{managed} ? (managed => 1) : ()) };
}

# _limits($where, \%h, \@table): the limit fields of \%h that are present,
# each a whole number in its range.
sub _limits ($where, $h, $table) {
    my %out;
    for my $t (@$table) {
        my ($k, $lo, $hi) = @$t;
        next unless exists $h->{$k};
        _bad($where, "$k must be a whole number $lo-$hi") unless _int_in($h->{$k}, $lo, $hi);
        $out{$k} = $h->{$k} + 0;
    }
    return %out;
}

sub _validate_disk ($where, $disk) {
    _bad($where, 'a disk must be an object') unless ref $disk eq 'HASH';
    _only($where, $disk, \%DSK);
    _bad($where, "name must match $NAME_RE") unless _plain($disk->{name}) && $disk->{name} =~ $NAME_RE;
    $where .= " disk '$disk->{name}'";
    my $keep = 0;
    if (exists $disk->{keep}) {
        _bad($where, 'keep must be true or false') unless JSON::PP::is_bool($disk->{keep});
        $keep = $disk->{keep} ? 1 : 0;
        _bad($where, 'a disk held in memory cannot be kept (it is empty at every start and gone when the machine stops; there is no volume to keep)')
            if $keep && exists $disk->{memory};
        _bad($where, 'a whole disk of the host cannot be kept (it is the host\'s own disk: HPS never makes or removes it, so there is nothing for destroy to leave)')
            if $keep && exists $disk->{host_disk};
    }
    if (exists $disk->{memory}) {
        # A disk held in the memory of the compute host: made when the machine starts, empty at every start, gone when it
        # stops. It is no volume (no size, no legs, no image) and no disk of the host (no host_disk).
        for my $k (qw(size legs mbps_max_derived host_disk)) {
            _bad($where, "memory excludes $k (a disk held in memory is not a volume HPS makes and not a disk of the host)") if exists $disk->{$k};
        }
        _bad($where, "memory must match $SIZE_RE (like 8G)") unless _plain($disk->{memory}) && $disk->{memory} =~ $SIZE_RE;
        my $mib = HPS::Capacity::size_mib($disk->{memory});
        _bad($where, "memory must be at least $HPS::Capacity::MEMDISK_MIN_MIB MiB (64M)") if $mib < $HPS::Capacity::MEMDISK_MIN_MIB;
        _bad($where, 'memory must be at most ' . ($HPS::Capacity::MEMDISK_MAX_MIB / 1024) . 'G') if $mib > $HPS::Capacity::MEMDISK_MAX_MIB;
        my %ml = _limits($where, $disk, \@DISK_LIMITS);
        return { name => "$disk->{name}", memory => "$disk->{memory}", legs => [], %ml };
    }
    if (exists $disk->{host_disk}) {
        # A whole disk of the compute host: it has no size, no legs and nothing HPS makes. HPS hands it over as it is
        # (it never writes to it), so every key that belongs to a volume is refused.
        for my $k (qw(size legs mbps_max_derived)) {
            _bad($where, "host_disk excludes $k (a whole disk of the host is not a volume HPS makes)") if exists $disk->{$k};
        }
        _bad($where, "host_disk must be $HOST_DISK_RULE") unless _plain($disk->{host_disk}) && $disk->{host_disk} =~ $HOST_DISK_RE;
        my %hl = _limits($where, $disk, \@DISK_LIMITS);
        return { name => "$disk->{name}", host_disk => "$disk->{host_disk}", legs => [], %hl };
    }
    _bad($where, "size must match $SIZE_RE (like 20G)") unless _plain($disk->{size}) && $disk->{size} =~ $SIZE_RE;
    my $legs = $disk->{legs};
    _bad($where, 'legs must be a list of 1 or 2 legs') unless ref $legs eq 'ARRAY' && @$legs >= 1 && @$legs <= 2;
    my @l = map { _validate_leg("$where leg " . ($_ + 1), $legs->[$_]) } 0 .. $#$legs;
    my @local = grep { exists $_->{pool} } @l;
    _bad($where, 'a disk has at most one local leg (one zvol)') if @local > 1;
    _bad($where, 'a disk with one leg needs a local {host,pool} leg') if @l == 1 && !@local;
    my %lim = _limits($where, $disk, \@DISK_LIMITS);
    if (exists $disk->{mbps_max_derived}) {
        _bad($where, 'mbps_max_derived must be a string (hps-workload define writes it; leave it out)')
            unless _plain($disk->{mbps_max_derived}) && !ref $disk->{mbps_max_derived} && length $disk->{mbps_max_derived} <= 400;
        _bad($where, 'mbps_max_derived without mbps_max') unless exists $disk->{mbps_max};
    }
    return { name => "$disk->{name}", size => "$disk->{size}", legs => \@l, %lim, ($keep ? (keep => 1) : ()) };
}

# A JSON string (not a number, boolean, null, list or object).
sub _json_string ($v) {
    return 0 unless _plain($v);
    return JSON::PP->new->allow_nonref->encode($v) =~ /^"/ ? 1 : 0;
}

# The seed of a disk-boot VM: {user_data, network_config?, meta_data?}, each a
# string within %SEED_MAX, no NUL. vm-seed-write puts it on the boot disk after
# vm-image-write; cloud-init reads it on the guest's first boot.
sub _validate_seed ($where, $seed) {
    $where .= ' seed';
    _bad($where, 'must be an object {user_data, network_config, meta_data}') unless ref $seed eq 'HASH';
    _only($where, $seed, \%SEED_MAX);
    _bad($where, 'user_data is required') unless exists $seed->{user_data};
    my %out;
    for my $k (sort keys %$seed) {
        my $v = $seed->{$k};
        _bad($where, "$k must be a string") unless _json_string($v);
        my $len = length(Encode::encode('UTF-8', $v));
        _bad($where, "$k must not be empty") if $k eq 'user_data' && !$len;
        _bad($where, "$k is $len bytes; at most $SEED_MAX{$k}") if $len > $SEED_MAX{$k};
        _bad($where, "$k holds a NUL character") if index($v, "\0") >= 0;
        $out{$k} = "$v";
    }
    return \%out;
}

sub _validate_vm ($where, $vm, $layout_given, $layout) {
    _bad($where, 'a VM must be an object') unless ref $vm eq 'HASH';
    _only($where, $vm, \%VMK);
    _bad($where, "name must match $NAME_RE") unless _plain($vm->{name}) && $vm->{name} =~ $NAME_RE;
    $where = "vm '$vm->{name}'";
    _bad($where, 'memory_mib must be 256-262144') unless _int_in($vm->{memory_mib}, 256, 262144);
    _bad($where, 'vcpus must be 1-64') unless _int_in($vm->{vcpus}, 1, 64);
    # The maximums (IPS-50): what a running machine can be given by a balloon and by adding CPUs. Absent means the figure it starts with.
    # a maximum BELOW the figure in the same definition: both figures named and which to raise (a lower figure fits under the maximum, a higher maximum fits the figure)
    _bad($where, "memory_mib ($vm->{memory_mib}) is above memory_max_mib ($vm->{memory_max_mib}): raise memory_max_mib to at least $vm->{memory_mib}, or lower memory_mib to at most $vm->{memory_max_mib}")
        if exists $vm->{memory_max_mib} && _plain($vm->{memory_max_mib}) && $vm->{memory_max_mib} =~ /^[0-9]+\z/ && $vm->{memory_max_mib} < $vm->{memory_mib};
    _bad($where, "vcpus ($vm->{vcpus}) is above vcpus_max ($vm->{vcpus_max}): raise vcpus_max to at least $vm->{vcpus}, or lower vcpus to at most $vm->{vcpus_max}")
        if exists $vm->{vcpus_max} && _plain($vm->{vcpus_max}) && $vm->{vcpus_max} =~ /^[0-9]+\z/ && $vm->{vcpus_max} < $vm->{vcpus};
    _bad($where, 'memory_max_mib must be a whole number from memory_mib (' . $vm->{memory_mib} . ') to 262144')
        if exists $vm->{memory_max_mib} && !_int_in($vm->{memory_max_mib}, $vm->{memory_mib}, 262144);
    _bad($where, 'vcpus_max must be a whole number from vcpus (' . $vm->{vcpus} . ') to 64')
        if exists $vm->{vcpus_max} && !_int_in($vm->{vcpus_max}, $vm->{vcpus}, 64);
    my $boot = exists $vm->{boot} ? $vm->{boot} : 'disk';
    _bad($where, 'boot must be "disk" or "network"') unless _plain($boot) && ($boot eq 'disk' || $boot eq 'network');
    my $net_boot = $boot eq 'network';
    if ($net_boot) {
        _bad($where, 'a network-boot VM has no image (it boots from the network)') if exists $vm->{image};
        _bad($where, 'a network-boot VM has no seed (the seed goes on the image vm-image-write writes)') if exists $vm->{seed};
    }
    else {
        _bad($where, "image must match $IMAGE_RE") unless _plain($vm->{image}) && $vm->{image} =~ $IMAGE_RE;
    }
    # A network provider (a router, a firewall: other guests' traffic passes through it): declared, never
    # inferred. Only autostart reads it, to start it before the ordinary guests.
    _bad($where, 'provides_network must be true or false') if exists $vm->{provides_network} && !JSON::PP::is_bool($vm->{provides_network});
    # The guest that serves this VM's network boot (a nested cluster's IPS): a workload name, or
    # workload/vm when that workload has several VMs. Only autostart and start read it, to wait for
    # that guest's boot services before this one starts.
    my $bsrv;
    if (exists $vm->{boot_server}) {
        my $b = $vm->{boot_server};
        _bad($where, 'boot_server must be a workload name, or workload/vm') unless _plain($b) && $b =~ m{\A(?:$NAME_RE_S)(?:/(?:$NAME_RE_S))?\z};
        _bad($where, 'boot_server is only for a VM with "boot": "network"') unless $net_boot;
        $bsrv = "$b";
    }
    my $prio = exists $vm->{priority} ? $vm->{priority} : undef;
    _bad($where, 'priority must be 1-5') if defined $prio && !_int_in($prio, 1, 5);
    my $disks = $net_boot ? ($vm->{disks} // []) : $vm->{disks};
    _bad($where, $net_boot ? 'disks must be a list' : 'disks must be a non-empty list (only a VM with "boot": "network" may have no disk)')
        unless ref $disks eq 'ARRAY' && ($net_boot || @$disks);
    _bad($where, "at most $MAX_DISKS disks per VM") if @$disks > $MAX_DISKS;
    my (%seen, @d);
    for my $d (@$disks) {
        my $nd = _validate_disk($where, $d);
        _bad($where, "disk name '$nd->{name}' is used twice") if $seen{ $nd->{name} }++;
        push @d, $nd;
    }
    # The first disk of a disk-boot VM is the one vm-image-write fills: HPS never writes to a whole disk of the host.
    _bad($where, 'the first disk of a VM that boots from its disk gets the image, so it cannot be a host_disk (HPS never writes to one)')
        if !$net_boot && @d && defined $d[0]{host_disk};
    # The same for a disk held in memory: the image would go into memory and be lost at the first stop.
    _bad($where, 'the first disk of a VM that boots from its disk gets the image, so it cannot be a disk held in memory (the image would be lost at the first stop); only a VM with "boot": "network" may have memory disks only')
        if !$net_boot && @d && defined $d[0]{memory};
    # The same disk is the one the image goes on: destroy would leave an old image there for create to attach, and the image is the
    # part of the machine that a new create replaces.
    _bad($where, "the first disk of a VM that boots from its disk gets the image, so it cannot be kept (a machine is made again from a new image: keep a later disk)")
        if !$net_boot && @d && $d[0]{keep};
    my $nets = $vm->{nets};
    _bad($where, 'nets must be a non-empty list of network names') unless ref $nets eq 'ARRAY' && @$nets;
    # A net may be listed more than once: one NIC per entry, so a VM can have
    # two ports on one network like a machine cabled twice (IPS-15 test, lab
    # 2026-11-11).
    # An entry is a name, or an object {net, pvid?, tagged?, model?}: the
    # port's VLANs on a fabric (emulated switch) net and its NIC model.
    my (@names, @nics, $has_obj);
    for my $e (@$nets) {
        my ($n, %nic);
        if (ref $e eq 'HASH') {
            $has_obj = 1;
            _only($where, $e, \%NICK);
            $n = $e->{net};
            if (exists $e->{pvid}) {
                _bad($where, 'pvid must be 1-4094') unless _int_in($e->{pvid}, 1, 4094);
                $nic{pvid} = $e->{pvid} + 0;
            }
            if (exists $e->{tagged}) {
                _bad($where, 'tagged must be a list of VLAN ids 1-4094') unless ref $e->{tagged} eq 'ARRAY';
                my %tseen;
                for my $t (@{ $e->{tagged} }) {
                    _bad($where, 'tagged must be a list of VLAN ids 1-4094') unless _int_in($t, 1, 4094);
                    _bad($where, "tagged VLAN $t is listed twice or is also the pvid")
                        if $tseen{ $t + 0 }++ || (exists $nic{pvid} && $nic{pvid} == $t);
                }
                $nic{tagged} = [ map { $_ + 0 } @{ $e->{tagged} } ];
            }
            if (exists $e->{model}) {
                _bad($where, 'model must be virtio, e1000e or rtl8139') unless _plain($e->{model}) && $NIC_MODELS{ $e->{model} };
                $nic{model} = "$e->{model}";
            }
        }
        else { $n = $e }
        _bad($where, "net names must match $NET_RE") unless _plain($n) && $n =~ $NET_RE;
        if ($layout_given) {
            _bad($where, "net '$n' is not in the cluster's network_layout")
                unless ref $layout eq 'HASH' && ref $layout->{$n} eq 'HASH' && _plain($layout->{$n}{bridge});
            my $fabric = defined $layout->{$n}{kind} && $layout->{$n}{kind} eq 'fabric';
            _bad($where, "net '$n' is a fabric (emulated switch): its NIC needs a pvid") if $fabric && !exists $nic{pvid};
            _bad($where, "net '$n' is not a fabric: pvid and tagged apply only to a fabric port")
                if !$fabric && (exists $nic{pvid} || exists $nic{tagged});
        }
        push @names, "$n";
        push @nics, { net => "$n", %nic };
    }
    # The NIC that boots first (vm-define --boot-nic): an index into nets, 0 for the first entry (the
    # index of <hps:nic index=> and of the NIC numbers hps-workload reserve prints).
    my $bnic;
    if (exists $vm->{boot_nic}) {
        _bad($where, 'boot_nic is only for a VM with "boot": "network"') unless $net_boot;
        _bad($where, 'boot_nic must be the index of one of its nets: 0 for the first entry, ' . $#names . ' for the last')
            unless _int_in($vm->{boot_nic}, 0, $#names);
        $bnic = $vm->{boot_nic} + 0;
    }
    my %hw;
    if (exists $vm->{hardware}) {
        my $h = $vm->{hardware};
        _bad($where, 'hardware must be an object') unless ref $h eq 'HASH';
        _only("$where hardware", $h, \%HWK);
        if (exists $h->{disk_bus}) {
            _bad($where, 'hardware disk_bus must be virtio, scsi or sata') unless _plain($h->{disk_bus}) && $DISK_BUSES{ $h->{disk_bus} };
            _bad($where, 'hardware disk_bus scsi/sata needs a disk') if $h->{disk_bus} ne 'virtio' && !@d;
            $hw{disk_bus} = "$h->{disk_bus}";
        }
        if (exists $h->{smbios}) {
            my $sm = $h->{smbios};
            _bad($where, 'hardware smbios must be an object') unless ref $sm eq 'HASH';
            _only("$where hardware smbios", $sm, \%SMK);
            for my $k (qw(vendor product)) {
                _bad($where, "hardware smbios $k is required") unless exists $sm->{$k};
            }
            for my $k (sort keys %$sm) {
                _bad($where, "hardware smbios $k must match $SMBIOS_RE (letters, digits, space, . _ -)")
                    unless _plain($sm->{$k}) && $sm->{$k} =~ $SMBIOS_RE;
            }
            $hw{smbios} = { map { $_ => "$sm->{$_}" } keys %$sm };
        }
    }
    # The compute host: the host of the local legs, else compute_host.
    my %local_hosts = map { $_->{host} => 1 } grep { exists $_->{pool} } map { @{ $_->{legs} } } @d;
    my @lh = sort keys %local_hosts;
    _bad($where, "local legs are on more than one host (@lh); a VM's zvols are all on its compute host") if @lh > 1;
    my $compute;
    if (exists $vm->{compute_host}) {
        _bad($where, "compute_host must match $HOST_RE") unless _plain($vm->{compute_host}) && $vm->{compute_host} =~ $HOST_RE;
        _bad($where, "compute_host '$vm->{compute_host}' differs from the host of its local legs ($lh[0])")
            if @lh && $lh[0] ne $vm->{compute_host};
        $compute = "$vm->{compute_host}";
    }
    elsif (@lh) { $compute = $lh[0] }
    else { _bad($where, 'no local {host,pool} leg and no compute_host: the compute host is unknown') }
    # A storage provider: a network-boot VM with disks of its own (a nested
    # node that builds its pool on them: a nested SCH, or a nested IPS). It
    # starts first and stops last by default (priority 1, else 3), and at one
    # priority it starts before and stops after the consumers (_ordered;
    # vm-start --provides-storage for the node's shutdown order).
    my $provides = ($net_boot && @d) ? 1 : 0;
    $prio //= $provides ? 1 : 3;
    my $seed = exists $vm->{seed} ? _validate_seed($where, $vm->{seed}) : undef;
    my %lim = _limits($where, $vm, \@VM_LIMITS);
    # A maximum above the figure the machine starts with is a balloon and CPU hot-add: refused for a storage host, whose pool cache takes what it
    # is given, and for a machine with a disk held in memory, whose pages a balloon does not give back.
    for my $mk (grep { exists $vm->{$_} && $vm->{$_} != $vm->{ $_ eq 'memory_max_mib' ? 'memory_mib' : 'vcpus' } } qw(memory_max_mib vcpus_max)) {
        _bad($where, "$mk is refused for a storage host (a VM with disks of its own that netboots): its pool cache takes what it is given") if $provides;
        _bad($where, "$mk is refused for a machine with a disk held in memory: its pages are charged to the machine and a balloon does not give them back") if grep { defined $_->{memory} } @d;
    }
    # The pages of a disk held in memory are charged to the machine's own cgroup, so the hard limit counts them too.
    my $memdisks = 0;
    $memdisks += HPS::Capacity::size_mib($_->{memory}) for grep { defined $_->{memory} } @d;
    _bad($where, $memdisks ? "mem_hard_limit_mib must be at least memory_mib + the memory disks ($memdisks MiB) + 128 (QEMU needs room of its own)"
        : 'mem_hard_limit_mib must be at least memory_mib + 128 (QEMU needs room of its own)')
        if exists $lim{mem_hard_limit_mib} && $lim{mem_hard_limit_mib} < ($vm->{memory_max_mib} // $vm->{memory_mib}) + $memdisks + 128;
    return { name => "$vm->{name}", memory_mib => $vm->{memory_mib} + 0, vcpus => $vm->{vcpus} + 0,
        (exists $vm->{memory_max_mib} ? (memory_max_mib => $vm->{memory_max_mib} + 0) : ()), (exists $vm->{vcpus_max} ? (vcpus_max => $vm->{vcpus_max} + 0) : ()),
        boot => $boot, (defined $vm->{image} ? (image => "$vm->{image}") : ()), disks => \@d, nets => \@names,
        ($has_obj ? (nics => \@nics) : ()), (%hw ? (hardware => \%hw) : ()), ($seed ? (seed => $seed) : ()),
        (defined $bsrv ? (boot_server => $bsrv) : ()), (defined $bnic ? (boot_nic => $bnic) : ()),
        priority => $prio + 0, provides_storage => $provides, provides_network => ($vm->{provides_network} ? 1 : 0), compute => $compute, %lim };
}

# One OpenSSH public key line of a known type: "<type> <base64> [comment]", on
# one line, at most $KEY_MAX bytes, the blob's own type string agreeing with
# the type. A private key, an options field or a multi-line value never match.
sub _key_ok ($k) {
    return 0 unless _plain($k) && length($k) <= $KEY_MAX;
    return 0 unless $k =~ /\A(\S+) ([A-Za-z0-9+\/]+={0,2})(?: ([\x20-\x7e]+))?\z/;
    my ($type, $blob) = ($1, $2);
    return 0 unless $KEY_TYPE{$type};
    my $raw = MIME::Base64::decode_base64($blob);
    return 0 unless length($raw) >= 4 + length($type);
    return unpack('N', $raw) == length($type) && substr($raw, 4, length $type) eq $type ? 1 : 0;
}

# "<type> <blob>": what makes two key lines the same key (the comment is not part of it).
sub _key_id ($k) { my @f = split ' ', $k; return join ' ', map { $_ // '' } @f[0, 1] }

sub _yaml_unquote ($v) {
    return $1 if $v =~ /\A"(.*)"\z/ || $v =~ /\A'(.*)'\z/;
    return $v;
}

# Put the access keys into the top-level ssh_authorized_keys list of a
# #cloud-config user_data (the default user's keys), after the keys it already
# lists and without repeating one. Text edit only: what the document says stays
# byte for byte. Returns the new text, or (undef, why) for a document it cannot
# edit with certainty (not #cloud-config, a users: list, a list that is not a
# block of plain lines).
sub _merge_keys ($ud, $keys) {
    return (undef, 'user_data does not start with #cloud-config') unless $ud =~ /\A#cloud-config[ \t\r]*(?:\n|\z)/;
    return (undef, 'user_data has carriage returns') if $ud =~ /\r/;
    return (undef, 'user_data has a users: list, so there is no one default user to give the keys to')
        if $ud =~ /^users[ \t]*:/m;
    my @l  = split /\n/, $ud, -1;
    my @at = grep { $l[$_] =~ /^ssh_authorized_keys[ \t]*:/ } 0 .. $#l;
    return (undef, 'user_data has ssh_authorized_keys more than once') if @at > 1;
    my (%have, $last, $ind);
    if (@at) {
        my $i = $at[0];
        (my $rest = $l[$i]) =~ s/^ssh_authorized_keys[ \t]*:[ \t]*//;
        $rest =~ s/(?:^|[ \t]+)#.*\z//;
        $rest =~ s/[ \t]+\z//;
        if ($rest eq '[]') { $l[$i] = 'ssh_authorized_keys:' }
        elsif (length $rest) { return (undef, 'its ssh_authorized_keys is not a block list') }
        $last = $i;
        for my $j ($i + 1 .. $#l) {
            my $x = $l[$j];
            next if $x =~ /^[ \t]*(?:#.*)?\z/;
            last if $x =~ /^\S/ && $x !~ /^-[ \t]/;
            return (undef, 'its ssh_authorized_keys holds more than plain key lines') unless $x =~ /^([ \t]*)-[ \t]+(\S.*?)[ \t]*\z/;
            my ($sp, $v) = ($1, _yaml_unquote($2));
            return (undef, 'its ssh_authorized_keys holds more than plain key lines') if $v =~ /^[\[\{|>&*!]/;
            $ind //= $sp;
            return (undef, 'its ssh_authorized_keys list is indented unevenly') if $sp ne $ind;
            $have{ _key_id($v) } = 1;
            $last = $j;
        }
    }
    my %seen;
    my @new = grep { !$have{ _key_id($_) } && !$seen{ _key_id($_) }++ } @$keys;
    my @add = map { ($ind // '  ') . '- ' . JSON::PP->new->allow_nonref->encode($_) } @new;
    if (!@at) {
        my $t = $ud;
        $t .= "\n" unless $t =~ /\n\z/;
        return $t . join('', map {"$_\n"} 'ssh_authorized_keys:', @add);
    }
    splice @l, $last + 1, 0, @add;
    return join "\n", @l;
}

# The seed of a VM as it goes to the guest: the definition's seed with the
# workload's access.ssh_keys merged into its user_data. No keys, or no seed:
# the seed as the definition has it (the same bytes as before the field was read).
# Never dies: a definition stored before the keys were read (loaded leniently)
# may carry keys or a seed the merge cannot take; its seed is then returned as
# stored, with the reason as the second value. Only keys that pass _key_ok are merged.
sub _vm_seed ($def, $vm) {
    my $seed = $vm->{seed};
    my @keys = grep { _key_ok($_) } @{ $def->{access}{ssh_keys} // [] };
    return $seed unless $seed && @keys;
    my ($ud, $why) = _merge_keys($seed->{user_data}, \@keys);
    return ($seed, $why) unless defined $ud;
    return { %$seed, user_data => $ud };
}

# The seed `create` composes for a disk-boot VM that has none of its own, from the
# workload's access.ssh_keys alone: a #cloud-config with only the ssh_authorized_keys
# list (the image's default user) and a meta-data of the instance-id and the
# local-hostname (the VM's name, as vm-seed-write writes for a seed with no meta_data); the
# network is left as the image has it. $named false (a record whose seed was written
# before the hostname was set, seed_named unset) gives the instance-id only, which is what
# was written then. undef for a VM with a seed (its own seed takes the keys, _vm_seed), a
# network-boot VM, or no usable key. Only keys that pass _key_ok are used.
sub _keys_seed ($def, $vm, $named = 1, $ntp = undef) {
    return if $vm->{seed} || $vm->{boot} eq 'network';
    my @keys = grep { _key_ok($_) } @{ $def->{access}{ssh_keys} // [] };
    return unless @keys;
    my ($ud) = _merge_keys("#cloud-config\n", \@keys);
    return unless defined $ud;
    # The time service: cloud-init's ntp: module names the boot server of the guest's network as
    # the only server and no pool. $ntp: the server addresses (_ntp_servers), or none for a guest
    # whose network has no boot server address, or a record that did not write them.
    if (ref $ntp eq 'ARRAY' && @$ntp) {
        $ud .= "ntp:\n  pools: []\n  servers: [" . join(', ', map { JSON::PP->new->allow_nonref->encode($_) } @$ntp) . "]\n";
    }
    return { user_data => $ud, meta_data => "instance-id: $vm->{name}\n" . ($named ? "local-hostname: $vm->{name}\n" : '') };
}

# _ntp_servers($vm): the addresses the seed's time service names for a VM: the boot server (the IPS,
# cluster key network_dhcp_ip) of each network of the VM that it serves, i.e. whose layout cidr holds
# that address. A VM on no such network (a workload network the IPS has no address on, a vxlan
# network, no layout) gets none, and so no ntp: block. Never dies.
sub _ntp_servers ($self, $vm) {
    my $reg = $self->{registry};
    my $ips = eval { $reg->cluster_exists($self->_cluster, 'network_dhcp_ip') ? $reg->cluster_get($self->_cluster, 'network_dhcp_ip') : undef };
    return () unless defined $ips && !ref $ips && $ips =~ /\A(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\z/;
    my $layout = eval { $self->layout };
    return () unless ref $layout eq 'HASH';
    my (@out, %seen);
    for my $net (@{ $vm->{nets} // [] }) {
        my $n = $layout->{$net};
        next unless ref $n eq 'HASH' && defined $n->{cidr} && !ref $n->{cidr} && $n->{cidr} =~ m{\A(\d+\.\d+\.\d+\.\d+)/(\d{1,2})\z};
        my ($base, $len) = ($1, $2);
        next if $len > 32 || $base !~ /\A(?:\d{1,3}\.){3}\d{1,3}\z/;
        my $mask = $len ? (0xFFFFFFFF << (32 - $len)) & 0xFFFFFFFF : 0;
        next unless (unpack('N', pack('C4', split /\./, $ips)) & $mask) == (unpack('N', pack('C4', split /\./, $base)) & $mask);
        push @out, $ips unless $seen{$ips}++;
    }
    return @out;
}

# What define says about a VM the keys reach in a way its definition does not show,
# or do not reach.
sub _key_notes ($def) {
    my $keys = $def->{access}{ssh_keys};
    return () unless $keys && @$keys;
    return map { $_->{boot} eq 'network'
        ? "access.ssh_keys has no effect on VM $_->{name}: it boots from the network and has no seed"
        : "access.ssh_keys reaches VM $_->{name} through a seed that create composes for it: only the keys, for the image's default user" }
        grep { !$_->{seed} } @{ $def->{vms} };
}

# The check access.ssh_keys had before it was read by anything: a loose public key line.
my $OLD_KEY_RE = qr/^ssh-[a-z0-9-]+ [A-Za-z0-9+\/=]+(?: \S.*)?\z|^(?:ecdsa-sha2-\S+|sk-\S+) [A-Za-z0-9+\/=]+(?: \S.*)?\z/;

# $lenient: a definition that is already stored (load) keeps the check it passed
# before: the stricter checks of the keys run at define and at the create of a
# workload that does not exist yet.
sub _validate_access ($access, $wname = '?', $lenient = 0) {
    return {} unless defined $access;
    _bad('access', 'must be an object') unless ref $access eq 'HASH';
    _only('access', $access, { ssh_keys => 1, console => 1 });
    if (exists $access->{ssh_keys} && $lenient) {
        _bad('access', 'ssh_keys must be a list of public keys') unless ref $access->{ssh_keys} eq 'ARRAY';
        for my $k (@{ $access->{ssh_keys} }) {
            _bad('access', 'ssh_keys holds a value that is not a public key line') unless _plain($k) && $k =~ $OLD_KEY_RE;
        }
    }
    elsif (exists $access->{ssh_keys}) {
        my $w = "workload '$wname' access";
        _bad($w, 'ssh_keys must be a list of public keys') unless ref $access->{ssh_keys} eq 'ARRAY';
        _bad($w, "ssh_keys has " . scalar(@{ $access->{ssh_keys} }) . " keys; at most $KEYS_MAX") if @{ $access->{ssh_keys} } > $KEYS_MAX;
        my $n = 0;
        for my $k (@{ $access->{ssh_keys} }) {
            _bad($w, "ssh_keys[$n] is not a public key line of a known OpenSSH type (one line: <type> <base64> [comment], at most $KEY_MAX bytes)")
                unless _key_ok($k);
            $n++;
        }
    }
    if (exists $access->{console}) {
        _bad('access', 'console must be true or false') unless JSON::PP::is_bool($access->{console});
    }
    return $access;
}

# validate(\%def, layout => \%network_layout): the checked definition. The
# nets are compared with the layout only when a layout option is passed (even
# undef: then every net is refused as missing).
sub validate ($def, %o) {
    _bad('workload', 'the definition must be a JSON object') unless ref $def eq 'HASH';
    _only('workload', $def, \%TOP);
    _bad('workload', "name must match $NAME_RE") unless _plain($def->{name}) && $def->{name} =~ $NAME_RE;
    _bad('workload', 'project must be a non-empty string') unless _plain($def->{project}) && length $def->{project};
    my $access = _validate_access($def->{access}, $def->{name}, $o{lenient_keys});
    my $class = $CLASS_DEFAULT;
    if (exists $def->{class}) {
        my $p = $def->{class};
        _bad('workload', "class must be $CLASS_RULE, as a JSON number") unless _int_in($p, 1, 4) && !_json_string($p);
        $class = $p + 0;
    }
    my $tenant;
    if (exists $def->{tenant}) {
        _bad('workload', "tenant must be a JSON string of $TENANT_RULE (to have none, leave the key out)")
            unless _json_string($def->{tenant}) && valid_tenant($def->{tenant});
        $tenant = "$def->{tenant}";
    }
    my $apart;
    if (exists $def->{apart_from}) {
        # The workloads this one is kept off the hosts of (HPS::Placement): workload names, each once, none its own.
        my $l = $def->{apart_from};
        _bad('workload', 'apart_from must be a non-empty list of workload names') unless ref $l eq 'ARRAY' && @$l;
        my %dup;
        for my $n (@$l) {
            _bad('workload', "apart_from holds a value that is not a workload name (1-32 of a-z 0-9 -, starting with a letter)") unless _json_string($n) && $n =~ $NAME_RE;
            _bad('workload', "apart_from names '$n' twice") if $dup{$n}++;
            _bad('workload', 'apart_from must not name the workload itself') if $n eq $def->{name};
        }
        $apart = [ map {"$_"} @$l ];
    }
    my $needs;
    if (exists $def->{needs}) {
        # The labels a host must carry for any VM of this workload (HPS::Labels, HPS::Placement): each once.
        my $l = $def->{needs};
        _bad('workload', 'needs must be a non-empty list of labels') unless ref $l eq 'ARRAY' && @$l;
        my %dup;
        for my $n (@$l) {
            _bad('workload', "needs holds a value that is not a label ($HPS::Labels::RULE)") unless _json_string($n) && HPS::Labels::valid($n);
            _bad('workload', "needs names '$n' twice") if $dup{$n}++;
        }
        $needs = [ map {"$_"} @$l ];
    }
    _bad('workload', 'vms must be a non-empty list') unless ref $def->{vms} eq 'ARRAY' && @{ $def->{vms} };
    my (%seen, @vms);
    for my $v (@{ $def->{vms} }) {
        my $nv = _validate_vm('vm', $v, exists $o{layout}, $o{layout});
        _bad('workload', "vm name '$nv->{name}' is used twice") if $seen{ $nv->{name} }++;
        push @vms, $nv;
    }
    for my $v (@vms) {
        next unless defined $v->{boot_server};
        my ($bw, $bv) = split m{/}, $v->{boot_server}, 2;
        next unless $bw eq $def->{name};
        # Another VM of this same workload may serve it; this VM, or a bare own workload name, may not.
        _bad("vm '$v->{name}'", 'boot_server must not name the VM itself')
            if !defined $bv ? @vms == 1 : $bv eq $v->{name};
        _bad("vm '$v->{name}'", "boot_server names the VM '$bv', which this workload does not have")
            if defined $bv && !$seen{$bv};
        _bad("vm '$v->{name}'", 'boot_server names this workload without a VM; say workload/vm') unless defined $bv;
    }
    # The keys go into each seed: refuse a seed they cannot be merged into, and one they would make too big.
    for my $v (grep { $_->{seed} } @vms) {
        next if $o{lenient_keys} || !@{ $access->{ssh_keys} // [] };
        my ($ud, $why) = _merge_keys($v->{seed}{user_data}, $access->{ssh_keys});
        _bad("workload '$def->{name}' vm '$v->{name}'", "access.ssh_keys cannot be added to the seed: $why") unless defined $ud;
        my $len = length(Encode::encode('UTF-8', $ud));
        _bad("workload '$def->{name}' vm '$v->{name}'", "user_data with access.ssh_keys is $len bytes; at most $SEED_MAX{user_data}")
            if $len > $SEED_MAX{user_data};
    }
    my %net = HPS::Workload::Net::validate_fields($def);
    return { name => "$def->{name}", project => "$def->{project}", access => $access, class => $class, vms => \@vms, %net,
        (defined $tenant ? (tenant => $tenant) : ()), ($apart ? (apart_from => $apart) : ()), ($needs ? (needs => $needs) : ()) };
}

# valid_tenant($t): true for a tenant name (a plain string of $TENANT_RULE).
sub valid_tenant ($t) { return _plain($t) && $t =~ $TENANT_RE ? 1 : 0 }

# tenant_of(\%record): the tenant a workload record carries, or undef: no
# tenant, or a value that is not a tenant name (a record is never trusted to be
# well formed; an unreadable label gives no tenant, so no tenant matches it).
sub tenant_of ($rec) {
    return unless ref $rec eq 'HASH' && valid_tenant($rec->{tenant});
    return "$rec->{tenant}";
}

# class_of(\%record): the class a workload record carries. A record
# without the key (created before the key existed) reads as the default and is
# not rewritten; a value that is not 1 to 4 gives undef (the caller says so).
sub class_of ($rec) {
    return $CLASS_DEFAULT unless ref $rec eq 'HASH' && exists $rec->{class};
    return _int_in($rec->{class}, 1, 4) ? $rec->{class} + 0 : undef;
}

#=== construction ====================================================================

# new(registry, keysafe, storage => sub ($host) -> HPS::Storage-like,
#     limits_probe => sub ($mac) -> ({mem_mib, cpus}, undef) | (undef, why)   (default: host-resources on the node),
#     pool_probe => sub ($mac, $pool) -> (MiB, undef) | (undef, why)   (default: storage-pool-inspect on the node),
#     runner => obj with call(mac, script, args, input), logger => sub ($level, $msg),
#     now => sub, images_dir => DIR, ips_url => URL, allow_any_pool_name => 0|1, by => NAME)
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    my $ks  = $opt{keysafe}  // HPS::Keysafe->new(registry => $reg);
    my $runner = $opt{runner} // HPS::Storage::Runner::HpsRun->new;
    my $logger = $opt{logger} // \&_default_logger;
    my $now    = $opt{now} // sub { time };
    my $any    = $opt{allow_any_pool_name} ? 1 : 0;
    my $storage = $opt{storage} // sub ($host) {
        return HPS::Storage->new(host => $host, registry => $reg, keysafe => $ks,
            runner => $runner, logger => sub ($l, $m) { $logger->($l, "storage: $m") }, now => $now,
            allow_any_pool_name => $any);
    };
    _fail('usage', 'storage must be a code ref returning a storage object for a host') unless ref $storage eq 'CODE';
    my $res = $ENV{HPS_RESOURCES} // (($ENV{HPS_BASE} // '/srv') . '/hps-resources');
    return bless {
        registry => $reg, keysafe => $ks, storage => $storage, runner => $runner,
        logger => $logger, now => $now, any => $any, st_cache => {}, metrics => $opt{metrics}, util_cache => {},
        images_dir => $opt{images_dir} // "$res/images", ips_url => $opt{ips_url},
        limits_probe => $opt{limits_probe}, pool_probe => $opt{pool_probe}, forget_host => $opt{forget_host}, lock_wait => $opt{lock_wait},
        by => $opt{by} // HPS::Event::acting_user('operator'),
    }, $class;
}

sub _default_logger ($level, $msg) {
    print STDERR 'hps-workload: ' . ($msg =~ s/\AHPS-(?:EVENT|ALERT) pri=\S+ kind=\S+ subject=\S+ state=\S+ //r) . "\n";    # the marker is for syslog
    return if $ENV{HPS_WORKLOAD_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-workload: $msg");
    };
    return;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

# _event($pri, $name, $state, $text): a result of an operation as an event line
# (HPS::Event, docs/LOGGING.md): kind workload, the workload's name as subject.
sub _event ($self, $pri, $name, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => $pri, kind => 'workload', subject => $name, state => $state, text => $text);
    return;
}

sub _stamp ($self) { return strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($self->{now}->())) }

sub _cluster ($self) { return $self->{cluster} //= $self->{registry}->active_cluster }

# The storage object of a host (MAC or HOSTNAME), one per host string.
sub _st ($self, $host) { return $self->{st_cache}{$host} //= $self->{storage}->($host) }

sub _mac ($self, $host) { return $self->_st($host)->mac }

#=== I/O budget =======================================================================
# The write caps are fractions of what the storage hosts measured (hps-storage
# create and measure: host key storage_pool_write_mbps), never numbers of their
# own (docs/CLUSTER-CONFIG.md "I/O budget").

my $FRACTION_RE = qr/^0\.[0-9]{0,2}[1-9]0{0,2}\z/;
our %FRACTION_DEFAULT = (image_write_fraction => '0.5', tenant_write_fraction => '0.25');

# The cluster key's fraction, else its default: ($fraction, 'cluster key'|'default').
sub _fraction ($self, $key) {
    my $reg = $self->{registry};
    my $v = $reg->cluster_exists($self->_cluster, $key) ? $reg->cluster_get($self->_cluster, $key) : undef;
    return ($FRACTION_DEFAULT{$key}, 'default') unless defined $v && !ref $v && length $v;
    _fail('refused', "cluster key $key is '$v'; it must be a fraction above 0 and below 1, like 0.5 (hps-cluster-config set $key 0.5)")
        unless $v =~ $FRACTION_RE;
    return ($v, 'cluster key');
}

# The lowest measured pool write speed across the hosts of \@legs:
# {mbps, host, measured_at, legs, measured}; undef when no leg host has a figure.
sub _leg_budget ($self, $legs) {
    my $reg = $self->{registry};
    my ($best, $measured, %seen);
    my @hosts = grep { !$seen{$_}++ } map { $_->{host} } @$legs;
    for my $host (@hosts) {
        my $mac = eval { $self->_mac($host) } // next;
        next unless $reg->host_exists($mac, 'storage_pool_write_mbps');
        my $m = $reg->host_get($mac, 'storage_pool_write_mbps');
        next unless defined $m && !ref $m && $m =~ /^[0-9]+\z/ && $m > 0;
        $measured++;
        $best = { mbps => $m + 0, host => $host,
            measured_at => ($reg->host_exists($mac, 'storage_measured_at') ? $reg->host_get($mac, 'storage_measured_at') : '?') }
            if !$best || $m < $best->{mbps};
    }
    return unless $best;
    return { %$best, legs => scalar(@hosts), measured => $measured };
}

# derive($key, \@legs): (MiB/s, text saying where it comes from), or
# (undef, why not). The figure is the fraction of the lowest budget, whole MiB/s,
# at least 1.
sub _derive ($self, $key, $legs) {
    my ($f, $fsrc) = $self->_fraction($key);
    my $b = $self->_leg_budget($legs);
    return (undef, 'no storage host of the disk has a measured storage_pool_write_mbps (hps-storage <host> measure)') unless $b;
    my $n = int($b->{mbps} * $f);
    $n = 1 if $n < 1;
    return ($n, "$key $f ($fsrc) x storage_pool_write_mbps $b->{mbps} of $b->{host}"
        . ($b->{legs} > 1 ? " (lowest of $b->{measured} measured of $b->{legs} hosts)" : '') . ", measured $b->{measured_at}");
}

# fill_limits(\%raw_definition): for each disk without mbps_max, derive it from
# tenant_write_fraction and the leg hosts' budget; a disk with an
# mbps_max_derived marker (a figure define filled earlier) is derived again; an
# explicit mbps_max always wins. Returns [{vm, disk, mbps_max, source, derived}]
# and changes \%raw in place.
sub _fill_limits ($self, $raw) {
    my @out;
    for my $vm (@{ $raw->{vms} // [] }) {
        for my $d (@{ $vm->{disks} // [] }) {
            next unless ref $d eq 'HASH';
            next if exists $d->{host_disk};    # not a tenant's disk: no throughput limit is derived for it
            next if exists $d->{memory};       # a disk held in memory has no storage host: nothing to derive from
            my $row = { vm => $vm->{name}, disk => $d->{name} };
            if (exists $d->{mbps_max} && !exists $d->{mbps_max_derived}) {
                push @out, { %$row, mbps_max => $d->{mbps_max} + 0, derived => 0, source => 'set in the definition' };
                next;
            }
            my $had = exists $d->{mbps_max_derived};
            my ($n, $src) = $self->_derive('tenant_write_fraction', $d->{legs} // []);
            if (defined $n) {
                @$d{qw(mbps_max mbps_max_derived)} = ($n, $src);
                push @out, { %$row, mbps_max => $n, derived => 1, source => $src };
            }
            elsif ($had) {    # keep the earlier figure rather than drop a cap
                push @out, { %$row, mbps_max => $d->{mbps_max} + 0, derived => 0, source => "kept (not re-derived: $src): $d->{mbps_max_derived}" };
            }
            else {
                push @out, { %$row, mbps_max => undef, derived => 0, source => "none: $src" };
            }
        }
    }
    return \@out;
}

#=== definitions on disk and records =================================================

sub definition_path ($self, $name) {
    _fail('usage', "workload name must match $NAME_RE") unless defined $name && $name =~ $NAME_RE;
    return $self->{registry}->workload_dir($self->_cluster) . "/$name.json";
}

sub layout ($self) {
    my $reg = $self->{registry};
    return $reg->cluster_exists($self->_cluster, 'network_layout') ? $reg->cluster_get_json($self->_cluster, 'network_layout') : undef;
}

# _checked($name, $text, $what): the checked definition of workload <name> from
# its JSON text. The one check of a definition: load() (create and every other
# operation) and define() both use it.
# strict => 1 (define, and the create of a workload that does not exist yet) adds
# the checks of access.ssh_keys; every other caller loads a stored definition
# with the check it always had (lenient_keys).
sub _checked ($self, $name, $text, $what, %o) {
    my $def = eval { JSON::PP->new->utf8->decode($text) };
    _fail('refused', "$what is not valid JSON") unless defined $def;
    my $ok = validate($def, layout => $self->layout, lenient_keys => !$o{strict});
    _fail('refused', "workload: name '$ok->{name}' differs from the file name '$name'") unless $ok->{name} eq $name;
    return $ok;
}

sub _read_definition ($self, $name) {
    my $path = $self->definition_path($name);
    _fail('notfound', "no workload definition: $path") unless -f $path;
    open(my $fh, '<:raw', $path) or _fail('failed', "cannot read $path: $!");
    my $text = do { local $/; <$fh> };
    close $fh;
    return ($path, $text // '');
}

# load($name): the checked definition from workloads/<name>.json.
sub load ($self, $name, %o) {
    my ($path, $text) = $self->_read_definition($name);
    return $self->_checked($name, $text, $path, %o);
}

# show_definition($name): the stored JSON text of workloads/<name>.json, as it is.
sub show_definition ($self, $name) {
    my (undef, $text) = $self->_read_definition($name);
    return $text;
}

# The largest definition define() takes, in bytes.
our $MAX_DEFINITION_BYTES = 1024 * 1024;

# define($name, $text, replace => 0|1, dry_run => 0|1): check the JSON text as
# create checks a definition (_checked), then write it to workloads/<name>.json
# through a temporary file and a rename. An existing definition is replaced
# only with replace, and never while the workload exists (a registry record:
# created, creating or partial; destroy removes it). A new file is mode 0664
# with the directory's group (the shared hps group, HPS::Registry::mkdir_p); a
# replaced file keeps its own mode, owner and group. dry_run checks everything
# and writes nothing. Returns {name, path, replaced, written, dry_run, vms}.
sub define ($self, $name, $text, %a) {
    my $path = $self->definition_path($name);
    # The define lock is held from the first check to the write, for every define that writes (operator and
    # tenant): HPS::Segment->remove checks under it that no stored definition names a segment, so a define
    # that was checked against the layout cannot be stored after the segment is gone. A caller that holds
    # the lock passes it (lock => handle: hps-tenant define, from the choice of host) and it is not taken again.
    # A dry run writes nothing and takes none.
    # An edit of a machine that exists (--replace, a record) holds the workload's lock first (lock order: that one, then this).
    my $wlock = $a{replace} && !$a{dry_run} && !$a{lock} && $self->record($name) ? $self->_workload_lock($name) : undef;
    my $lock = $a{lock} // ($a{dry_run} ? undef : $self->_define_lock);
    _fail('refused', 'no definition: the JSON definition is the input (on stdin of hps-workload define; through the operator API the tool is hps-workload-define, whose input it is)') unless defined $text && length $text;
    _fail('refused', "the definition is larger than $MAX_DEFINITION_BYTES bytes") if length $text > $MAX_DEFINITION_BYTES;
    my $def = $self->_checked($name, $text, 'the definition', strict => 1);
    my $exists_rec = $a{replace} ? $self->record($name) : undef;
    # A machine that exists keeps its image (an edit never re-images it): the catalogue is not asked.
    HPS::Workload::List::check_images($self, $def) unless $exists_rec;
    my $derived = [];
    {
        my $raw = JSON::PP->new->utf8->decode($text);
        $derived = $self->_fill_limits($raw);
        if (grep { $_->{derived} } @$derived) {
            $text = JSON::PP->new->utf8->canonical->pretty->encode($raw);
            $def = $self->_checked($name, $text, 'the definition with its derived limits', strict => 1);
        }
    }
    my $exists = -e $path || -l $path;
    _fail('refused', "workload '$name' is already defined ($path); give --replace to overwrite it")
        if $exists && !$a{replace};

    _fail('refused', "$path is not a regular file") if $exists && (-l $path || !-f $path);
    # A disk that is kept (volumes on the storage hosts that no machine holds, or holds now) keeps its name, its keep flag and at least its size.
    $self->_check_kept_define($name, $def);
    $self->_check_storage_names($name, $def) unless $a{replace} && $self->record($name);
    # What the cluster and the tenant's allocation allow (docs/TENANTS.md), under the define lock taken above,
    # so two defines cannot both fit the last of an allocation.
    my @held = $self->_held_at_define($name, $def, $text, %a);
    my $out = { name => $name, path => $path, replaced => $exists ? 1 : 0, dry_run => $a{dry_run} ? 1 : 0,
        written => 0, vms => [ map { $_->{name} } @{ $def->{vms} } ], derived => $derived };
    my @notes = (_key_notes($def), @held);
    $out->{notes} = \@notes if @notes;
    # A machine that exists: the edit (docs/WORKLOADS.md "Editing the definition of a machine that exists"): every changed field is
    # classified, a refused one stops it all, the rest is applied; the file is written by it, after the guest and the record.
    if ($exists_rec) {
        require HPS::Workload::Edit;
        HPS::Workload::Edit::replace($self, $name, $def, $text, $exists_rec, $out, dry_run => $a{dry_run});
        return $out;
    }
    return $out if $a{dry_run};

    $self->_write_definition($name, $path, $text, $exists);
    $out->{written} = 1;
    $self->_log('info', ($exists ? 'replaced' : 'defined') . " workload $name: $path");
    return $out;
}

# _check_kept_define($name, $def): a definition that replaces a stored one keeps every disk that has kept volumes: the VM and the disk by
# name, keep true, and a size that is not smaller than the volume was made (grow-disk is how a kept volume gets bigger). Dies (refused)
# naming the disk and the reason; any other change goes through.
sub _check_kept_define ($self, $name, $def) {
    for my $e ($self->kept_disks($name)) {
        my ($vm) = grep { $_->{name} eq $e->{vm} } @{ $def->{vms} };
        my ($d) = $vm ? grep { $_->{name} eq $e->{disk} } @{ $vm->{disks} } : ();
        my $what = "disk '$e->{disk}' of VM '$e->{vm}'";
        my $tail = "; the kept volumes are removed by hps-workload drop-disk $name $e->{vm} $e->{disk}";
        _fail('refused', "workload '$name' keeps $what, and the new definition has no such disk: a kept disk's name (and its VM's) cannot change while its volumes are kept$tail")
            unless $d;
        _fail('refused', "workload '$name' keeps $what, and the new definition does not say \"keep\": true for it: the flag cannot be taken off while its volumes are kept$tail")
            unless $d->{keep};
        for my $l (grep { exists $_->{pool} } @{ $e->{legs} // [] }) {
            next if grep { exists $_->{pool} && $_->{host} eq $l->{host} && $_->{pool} eq $l->{pool} } @{ $d->{legs} };
            _fail('refused', "workload '$name' keeps $what on a local volume (pool $l->{pool} of $l->{host}), and the new definition puts the disk elsewhere: a local volume is tied to the host that holds it and cannot follow the machine to another compute host; keep the machine on $l->{host}$tail");
        }
        my ($have, $want) = (HPS::Capacity::size_mib($e->{size}), HPS::Capacity::size_mib($d->{size}));
        _fail('refused', "workload '$name' keeps $what at $e->{size}, and the new definition says $d->{size}, which is smaller: a kept volume is never shrunk$tail")
            if defined $have && defined $want && $want < $have;
    }
    return;
}

# _held_at_define($name, $def, $text, %a): the allocation of the definition's tenant and the
# memory room of its compute hosts (HPS::Capacity). Returns notes; dies (refused) when the
# definition does not fit. as_tenant => T: the call is the tenant's own (hps-tenant define): an
# allocation is required, and a room that cannot be read refuses. An operator's define is held
# by an allocation the tenant has, never by the lack of one.
sub _held_at_define ($self, $name, $def, $text, %a) {
    my $strict = defined $a{as_tenant} ? 1 : 0;
    my $new = eval { HPS::Capacity::summarise($name, JSON::PP->new->utf8->decode($text), HPS::Capacity::grown_overlay($self, $name)) };
    unless ($new) {
        my $e = $@;
        die $e if defined $def->{tenant} || $strict;
        return ();
    }
    my @notes = eval {
        (HPS::Capacity::guard_define($self, $name, $new, as_tenant => $a{as_tenant}),
         HPS::Capacity::check_room($self, $name, $new, strict => $strict),
         HPS::Placement::check_base($self, $name, $new),
         HPS::Capacity::check_host_disks($self, $name, $new),
         ($def->{apart_from} ? HPS::Placement::check_apart($self, $name, $new, $def->{apart_from}, strict => $strict) : ()),
         ($def->{needs} ? HPS::Placement::check_needs($self, $name, $new, $def->{needs}, strict => $strict) : ()));
    };
    if (my $e = $@) {
        my $why = ref $e ? $e->message : $e =~ s/\s+\z//r;
        $self->_event('notice', $name, 'refused', "define $name refused: $why");
        die $e;
    }
    return @notes;
}

# The per-workload lock (<definitions dir>/.<name>.run.lock): every verb that changes a workload's running state or its
# node-side objects (run, but for status and console, and move) holds it for its whole run, so two of them never overlap:
# a start that passed its checks cannot run on while a move changes the exports under it. One holder: a caller that
# runs several verbs in a row (restart) takes it once and passes it down (run(..., lock => handle)). A verb that finds
# it held waits up to lock_wait seconds (new(lock_wait =>), else HPS_WORKLOAD_LOCK_WAIT, else $LOCK_WAIT, polled four
# times a second) and then refuses, saying another operation on the workload is running; it never goes on without it.
# Lock order: this lock first, the define lock after it; nothing takes them the other way round.
our $LOCK_WAIT = 120;
sub _workload_lock ($self, $name) {
    my $dir = $self->{registry}->workload_dir($self->_cluster);
    HPS::Registry::mkdir_p($dir);
    my $file = "$dir/.$name.run.lock";
    sysopen(my $fh, $file, O_WRONLY | O_CREAT | O_NOFOLLOW, 0660) or _fail('failed', "cannot take the lock of workload '$name': $!");
    my $wait = $self->{lock_wait} // $ENV{HPS_WORKLOAD_LOCK_WAIT} // $LOCK_WAIT;
    $wait = $LOCK_WAIT unless $wait =~ /\A[0-9]+\z/;
    my $deadline = time + $wait;
    my $said;
    until (flock($fh, LOCK_EX | LOCK_NB)) {
        _fail('refused', "another operation on workload '$name' is running (waited ${wait}s); run this again when it has finished")
            if time >= $deadline;
        $self->_log('info', "waiting for another operation on workload $name to finish") unless $said++;
        Time::HiRes::sleep(0.25);
    }
    return $fh;
}

# An exclusive lock on the definitions directory, held while the returned handle lives.
sub _define_lock ($self) {
    my $dir = $self->{registry}->workload_dir($self->_cluster);
    HPS::Registry::mkdir_p($dir);
    sysopen(my $fh, "$dir/.define.lock", O_WRONLY | O_CREAT | O_NOFOLLOW, 0660) or _fail('failed', "cannot take the define lock: $!");
    flock($fh, LOCK_EX) or _fail('failed', "cannot take the define lock: $!");
    return $fh;
}

# forget_definition($name): remove the stored definition of a workload that was never created
# (or was destroyed without --forget), with its address reservations. A workload that has a
# record is destroyed first (destroy --forget). What a definition alone holds, and so what goes: the file
# and the DHCP reservations of its NICs (and with them the DNS names published from them). The workload_<name>_destroyed
# audit key is the history of an earlier destroy, not a hold, and stays. dry_run => 1 checks and changes nothing.
# Returns {name, notes, dry_run}.
sub forget_definition ($self, $name, %a) {
    my $path = $self->definition_path($name);
    my $rec = $self->record($name);
    _fail('refused', "workload '$name' exists (state $rec->{state}); destroy it first") if defined $rec;
    my @kept = $self->kept_disks($name);
    _fail('refused', "workload '$name' keeps " . (@kept == 1 ? 'a disk' : 'disks') . ' (' . join(', ', map { "$_->{vm}/$_->{disk}" } @kept)
        . '): the definition is what counts them against the allocation and the pools, so it stays until each is removed with '
        . "hps-workload drop-disk $name <vm> <disk>") if @kept;
    my @sn = HPS::Workload::Snapshot::entries($self, $name);
    _fail('refused', "workload '$name' has snapshots (" . join(', ', map { "$_->{vm}/$_->{disk}\@$_->{name}" } @sn) . '): forget would leave them with nothing that names them. Delete each with hps-workload snapshot-delete '
        . "$name <vm> <disk> <snapshot>, then forget it") if @sn;
    _fail('notfound', "no workload definition: $path") unless -e $path || -l $path;
    if ($a{dry_run}) {
        my @n = ("would remove $path");
        push @n, "would release the DHCP reservations of $name" if $self->{registry}->cluster_exists($self->_cluster, HPS::Workload::Net::reserved_key($name));
        return { name => $name, notes => \@n, dry_run => 1 };
    }
    $self->_frozen;
    unlink($path) or _fail('failed', "cannot remove $path: $!");
    $self->_count_generation;
    my @notes = HPS::Workload::Net::note_for(sub { HPS::Workload::Net::release($self, $name) });
    $self->_event('notice', $name, 'done', "forget $name ok: definition removed by $self->{by}");
    return { name => $name, notes => \@notes };
}

# Write the definition text to $path through a temporary file and a rename
# (define, set_class). $exists: the file is there and keeps its mode, owner
# and group; a new file is 0664 with the directory's group.
sub _write_definition ($self, $name, $path, $text, $exists) {
    $self->_frozen;
    $text .= "\n" unless $text =~ /\n\z/;
    my $dir = $self->{registry}->workload_dir($self->_cluster);
    HPS::Registry::mkdir_p($dir);
    my @old = $exists ? stat $path : ();
    my $tmp = "$dir/.$name.json.$$.tmp";
    my $ok = eval {
        sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or die "cannot create $tmp: $!\n";
        binmode $fh;
        print {$fh} $text or die "cannot write $tmp: $!\n";
        close $fh or die "cannot close $tmp: $!\n";
        if (@old) {
            chown($old[4], $old[5], $tmp) if $> == 0;
            chmod($old[2] & 07777, $tmp) or die "cannot chmod $tmp: $!\n";
        }
        else {
            my $gid = (stat $dir)[5];
            chown(-1, $gid, $tmp);    # best effort: a member of the group, or root
            chmod(0664, $tmp) or die "cannot chmod $tmp: $!\n";
        }
        rename($tmp, $path) or die "cannot rename $tmp to $path: $!\n";
        1;
    };
    my $err = $@;
    if (!$ok) {
        unlink $tmp;
        $err =~ s/\s+\z//;
        _fail('failed', $err);
    }
    $self->_count_generation;
    return;
}

# A definition write or removal that has succeeded moves the generation counter (docs/STATE.md).
sub _count_generation ($self) {
    my $reg = $self->{registry};
    $reg->generation_bump if $reg->can('generation_bump');
    return;
}

# set_class($name, $class, dry_run => 0|1): change the class of a
# workload after it was defined or created: the stored definition (so a later
# create keeps it) and the registry record (what list, status and drain read).
# Either may be absent, not both. Nothing on a node changes. Returns {name,
# class, was, definition, record, dry_run}; logged as one event.
sub set_class ($self, $name, $class, %a) {
    my $path = $self->definition_path($name);
    _fail('usage', "class must be $CLASS_RULE") unless defined $class && !ref $class && $class =~ /^[1-4]\z/;
    # The define lock, as define() holds it: from the read to the write, so a writer of a stored definition cannot interleave
    # with another or with HPS::Segment->remove. A caller that holds it passes it (lock => handle); a dry run writes nothing and takes none.
    my $lock = $a{lock} // ($a{dry_run} ? undef : $self->_define_lock);
    my $rec = $self->record($name);
    my $has_def = -f $path ? 1 : 0;
    _fail('notfound', "no workload '$name': no definition ($path) and no registry record") unless $rec || $has_def;
    my ($text, $def_was);
    if ($has_def) {
        my (undef, $old) = $self->_read_definition($name);
        my $raw = eval { JSON::PP->new->utf8->decode($old) };
        _fail('refused', "$path is not a JSON object; put the definition right first (hps-workload define $name --replace)") unless ref $raw eq 'HASH';
        $def_was = exists $raw->{class} && !ref $raw->{class} ? $raw->{class} : undef;
        $raw->{class} = $class + 0;
        $text = JSON::PP->new->utf8->canonical->pretty->encode($raw);
        $self->_checked($name, $text, "$path with class $class");
    }
    my $was = $rec ? class_of($rec) : (defined $def_was ? $def_was : $CLASS_DEFAULT);
    my $out = { name => $name, class => $class + 0, was => $was, definition => $has_def, record => ($rec ? 1 : 0), dry_run => ($a{dry_run} ? 1 : 0) };
    return $out if $a{dry_run};
    $self->_write_definition($name, $path, $text, 1) if $has_def && !(defined $def_was && $def_was eq $class);
    $self->_rec_update($name, sub ($r) { $r->{class} = $class + 0 }) if $rec;
    $self->_event('notice', $name, 'done', "set-class $name: class " . ($was // 'unreadable') . " -> $class by $self->{by} ("
        . ($has_def ? 'definition' : 'no definition') . ', ' . ($rec ? 'record' : 'not created') . ')');
    return $out;
}

# set_tenant($name, $tenant|undef, dry_run => 0|1): change the owner label of a
# workload after it was defined or created: the stored definition (so a later
# create keeps it) and the registry record (what list, status and hps-tenant
# read). undef removes it. Either may be absent, not both. Nothing on a node
# changes. Returns {name, tenant, was, definition, record, dry_run}; logged as
# one event. An operator act: no tenant credential reaches it.
sub set_tenant ($self, $name, $tenant, %a) {
    my $path = $self->definition_path($name);
    _fail('usage', "tenant must be $TENANT_RULE (or empty, to remove it)")
        if defined $tenant && !valid_tenant($tenant);
    # The define lock, as define() holds it: from the read to the write, so a writer of a stored definition cannot interleave
    # with another or with HPS::Segment->remove. A caller that holds it passes it (lock => handle); a dry run writes nothing and takes none.
    my $lock = $a{lock} // ($a{dry_run} ? undef : $self->_define_lock);
    my $rec = $self->record($name);
    my $has_def = -f $path ? 1 : 0;
    _fail('notfound', "no workload '$name': no definition ($path) and no registry record") unless $rec || $has_def;
    my ($text, $def_was);
    if ($has_def) {
        my (undef, $old) = $self->_read_definition($name);
        my $raw = eval { JSON::PP->new->utf8->decode($old) };
        _fail('refused', "$path is not a JSON object; put the definition right first (hps-workload define $name --replace)") unless ref $raw eq 'HASH';
        $def_was = _json_string($raw->{tenant}) ? $raw->{tenant} : undef;
        if (defined $tenant) { $raw->{tenant} = $tenant } else { delete $raw->{tenant} }
        $text = JSON::PP->new->utf8->canonical->pretty->encode($raw);
        $self->_checked($name, $text, "$path with tenant " . ($tenant // 'none'));
    }
    my $was = $rec ? tenant_of($rec) : $def_was;
    if (my $kr = $self->kept_record($name)) {
        my $kt = ref $kr eq 'HASH' ? $kr->{tenant} : undef;
        _fail('refused', "workload '$name' keeps disks made for " . (defined $kt ? "tenant $kt" : 'no tenant') . ': the owner label cannot change while they are kept '
            . "(a create would refuse them); remove them with hps-workload drop-disk $name <vm> <disk> first")
            if ($kt // '') ne ($tenant // '') && $self->kept_disks($name);
    }
    # A tenant that has an allocation takes a workload in only if it fits (HPS::Capacity).
    my @held = defined $tenant ? HPS::Capacity::guard_move($self, $name, $tenant) : ();
    my $out = { name => $name, tenant => $tenant, was => $was, definition => $has_def, record => ($rec ? 1 : 0), dry_run => ($a{dry_run} ? 1 : 0) };
    $out->{notes} = \@held if @held;
    return $out if $a{dry_run};
    $self->_write_definition($name, $path, $text, 1) if $has_def;
    $self->_rec_update($name, sub ($r) { if (defined $tenant) { $r->{tenant} = $tenant } else { delete $r->{tenant} } }) if $rec;
    $self->_event('notice', $name, 'done', "set-tenant $name: tenant " . ($was // 'none') . ' -> ' . ($tenant // 'none') . " by $self->{by} ("
        . ($has_def ? 'definition' : 'no definition') . ', ' . ($rec ? 'record' : 'not created') . ')');
    return $out;
}

# Nothing is placed, started or resumed on a host that is being drained
# (HPS::Workload::Drain: host key drain). undrain's own start and resume pass
# undrain => 1.
sub _refuse_draining ($self, $op, $host, %a) {
    return if $a{undrain};
    my $mac = $self->_mac($host);
    return unless $self->{registry}->host_exists($mac, 'drain');
    _fail('refused', "$op: compute host $host is draining (host key drain): nothing is placed, started or resumed on it. "
        . "Run hps-workload undrain $host when its maintenance is over");
}

sub _rec_key ($name) { return "workload_$name" }

# The audit record a destroy leaves (when, by whom); the next create removes it.
sub _destroyed_key ($name) { return "workload_${name}_destroyed" }

sub destroyed_record ($self, $name) {
    my $reg = $self->{registry};
    return $reg->cluster_exists($self->_cluster, _destroyed_key($name)) ? $reg->cluster_get_json($self->_cluster, _destroyed_key($name)) : undef;
}

sub record ($self, $name) {
    my $reg = $self->{registry};
    return $reg->cluster_exists($self->_cluster, _rec_key($name)) ? $reg->cluster_get_json($self->_cluster, _rec_key($name)) : undef;
}

sub _rec_set ($self, $name, $rec) { $self->{registry}->cluster_set($self->_cluster, _rec_key($name), $rec); return }

sub _rec_update ($self, $name, $cb) {
    my $rec = $self->record($name) // return;
    $cb->($rec);
    $self->_rec_set($name, $rec);
    return;
}

#=== disks that outlive their machine ==================================================
# docs/WORKLOADS.md "A disk that outlives its machine". The cluster key workloadkept_<name> holds what is on the storage hosts for
# each kept disk: {workload, tenant?, disks => [{vm, disk, size, grown_to?, mirror?, dataset?, device, legs, kept_at, by}]}, a leg
# being {host, pool, dataset} (a local zvol) or {host, iqn, dataset, portal, managed?}. It is written when create has made the
# disk's volumes (and by destroy for a machine made before the record), stays through destroy and is removed only by drop-disk.
# Its prefix is not workload_: the scanners of the workload records never see it.

sub _kept_key ($name) { return "workloadkept_$name" }

# kept_record($name): the record, or undef when nothing is kept for the workload.
sub kept_record ($self, $name) {
    my $reg = $self->{registry};
    return $reg->cluster_exists($self->_cluster, _kept_key($name)) ? $reg->cluster_get_json($self->_cluster, _kept_key($name)) : undef;
}

# kept_disks($name): the retained disks of the workload, by VM then disk: [{vm, disk, size, ...}].
sub kept_disks ($self, $name) {
    my $r = $self->kept_record($name);
    return () unless ref $r eq 'HASH' && ref $r->{disks} eq 'ARRAY';
    my @out = sort { $a->{vm} cmp $b->{vm} || $a->{disk} cmp $b->{disk} } grep { ref $_ eq 'HASH' && defined $_->{vm} && defined $_->{disk} } @{ $r->{disks} };
    return @out;
}

sub _kept_write ($self, $name, $tenant, $disks) {
    my $reg = $self->{registry};
    if (!@$disks) { $reg->cluster_unset($self->_cluster, _kept_key($name)); return }
    $reg->cluster_set($self->_cluster, _kept_key($name),
        { workload => $name, (defined $tenant ? (tenant => $tenant) : ()), disks => [ sort { $a->{vm} cmp $b->{vm} || $a->{disk} cmp $b->{disk} } @$disks ] });
    return;
}

# _kept_put($name, $tenant, \%entry): the entry of that VM and disk added, or replaced.
sub _kept_put ($self, $name, $tenant, $entry) {
    my @keep = grep { !($_->{vm} eq $entry->{vm} && $_->{disk} eq $entry->{disk}) } $self->kept_disks($name);
    $self->_kept_write($name, $tenant, [ @keep, $entry ]);
    return;
}

# _kept_update($name, $vm, $disk, $cb): $cb->(\%entry) on the entry, when there is one.
sub _kept_update ($self, $name, $vm, $disk, $cb) {
    my $r = $self->kept_record($name) // return;
    my @all = $self->kept_disks($name);
    my ($e) = grep { $_->{vm} eq $vm && $_->{disk} eq $disk } @all or return;
    $cb->($e);
    $self->_kept_write($name, $r->{tenant}, \@all);
    return;
}

sub _leg_text ($l) { return exists $l->{pool} ? "$l->{host} pool $l->{pool}" : "$l->{host} iqn $l->{iqn}" }

# A leg's identity for the comparison of what is kept with what the definition says: its host (the MAC when the registry knows it, so a name
# and a MAC are one host) and its pool or iqn.
sub _leg_id ($self, $l) {
    my $h = eval { $self->_mac($l->{host}) } // $l->{host};
    return exists $l->{pool} ? "$h pool $l->{pool}" : "$h iqn $l->{iqn}" . ($l->{managed} ? ' managed' : '');
}

# _kept_entry($def, $vm, $d, $id): what is kept for the definition's disk $d ($id: the disk of _vm_info), as it is now.
sub _kept_entry ($self, $def, $vm, $d, $id) {
    my @legs;
    for my $li (0 .. $#{ $d->{legs} }) {
        my $l = $d->{legs}[$li];
        if (exists $l->{pool}) { push @legs, { host => $l->{host}, pool => $l->{pool}, dataset => $id->{dataset} }; next }
        my $ds = $l->{managed} ? $self->_managed_dataset($def, $vm, $d, $l) : $self->_export_zvol($l->{host}, $l->{iqn});
        my ($portal) = $id->{specs}[$li] =~ /\Aiscsi:([^:]+):/;
        push @legs, { host => $l->{host}, iqn => $l->{iqn}, dataset => $ds, portal => $portal, ($l->{managed} ? (managed => JSON::PP::true) : ()) };
    }
    return { vm => $vm->{name}, disk => $d->{name}, size => $d->{size}, ($id->{mirrored} ? (mirror => $id->{mirror}) : ()),
        dataset => $id->{dataset}, device => $id->{device}, legs => \@legs, kept_at => $self->_stamp, by => $self->{by} };
}

# _kept_diffs($def, $d, \%entry): what differs between what is kept and the definition's disk $d: a list of texts, empty when they agree.
# The size of the volume is the recorded one, or the one a grow-disk made it (grown_to); a definition may say either.
sub _kept_diffs ($self, $def, $d, $e) {
    my @why;
    my $kr = $self->kept_record($def->{name});
    $kr = {} unless ref $kr eq 'HASH';
    push @why, "the volumes were kept for workload '$kr->{workload}', not '$def->{name}'" if defined $kr->{workload} && $kr->{workload} ne $def->{name};
    my ($et, $dt) = ($kr->{tenant} // '', $def->{tenant} // '');
    push @why, 'the volumes were kept for ' . (length $et ? "tenant $et" : 'no tenant') . ', the definition says ' . (length $dt ? "tenant $dt" : 'no tenant')
        if $et ne $dt;
    my $want = HPS::Capacity::size_mib($d->{size});
    my @have = grep { defined } map { HPS::Capacity::size_mib($_) } grep { defined } @$e{qw(size grown_to)};
    unless (grep { $_ == $want } @have) {
        my $now = defined $e->{grown_to} ? $e->{grown_to} : $e->{size};
        my $rel = !@have ? 'unreadable' : $want < $have[-1] ? 'smaller' : 'larger';
        push @why, "the kept volume is $now" . (defined $e->{grown_to} ? " (made $e->{size}, grown by grow-disk)" : '') . ", the definition says $d->{size}, which is $rel: "
            . 'a kept volume is never shrunk or grown by create (grow-disk grows it while the machine exists)';
    }
    my %have = map { $self->_leg_id($_) => 1 } @{ $e->{legs} // [] };
    my %wantl = map { $self->_leg_id($_) => 1 } @{ $d->{legs} };
    if (join("\n", sort keys %have) ne join("\n", sort keys %wantl)) {
        push @why, 'the legs differ: kept on ' . join(' and ', map { _leg_text($_) } @{ $e->{legs} // [] })
            . ', the definition says ' . join(' and ', map { _leg_text($_) } @{ $d->{legs} })
            . (grep({ exists $_->{pool} } @{ $e->{legs} // [] }) ? ': a local volume is tied to the storage pool of the host that holds it and cannot follow the machine to another compute host (put the machine back on that host, or remove the kept volumes)' : '');
    }
    return @why;
}

# A volume size as `zfs list` prints it (20G, 512M, 1.50T) in MiB with the half unit of its last printed digit, or undef.
sub _zfs_size ($s) {
    return unless defined $s && $s =~ /\A([0-9]+)(?:\.([0-9]+))?([KMGTP])\z/;
    my ($int, $frac, $u) = ($1, $2, $3);
    my %mib = (K => 1 / 1024, M => 1, G => 1024, T => 1024 ** 2, P => 1024 ** 3);
    my $v = $int + (defined $frac ? "0.$frac" : 0);
    my $tol = 0.5 * (defined $frac ? 10 ** -length($frac) : 1) * $mib{$u};
    return ($v * $mib{$u}, $tol);
}

# The read-only step that checks what a create is about to attach: the zvols of the pool (storage-zvol-list) must list each dataset at
# its size. It runs before the create's record is made, so a refusal changes nothing (run: preflight).
sub _kept_probe_step ($self, $mac, $pool, $expect) {
    return _step($mac, 'storage-zvol-list', [$pool], preflight => 1, check => sub ($r) {
        _fail('refused', "storage-zvol-list $pool exited $r->{rc}: the kept volumes cannot be checked now; nothing was changed") if $r->{rc} != 0;
        my %seen;
        for my $line (split /\n/, $r->{stdout} // '') {
            my ($n, $sz) = split ' ', $line;
            $seen{$n} = $sz if defined $sz;
        }
        for my $x (@$expect) {
            _fail('refused', "kept disk '$x->{disk}' of VM '$x->{vm}': its volume $x->{dataset} is not in pool $pool any more (a leg is missing); nothing was changed")
                unless exists $seen{ $x->{dataset} };
            my ($mib, $tol) = _zfs_size($seen{ $x->{dataset} });
            # a grow-disk that stopped between its legs leaves one volume at the size it was growing to (growing_to): that is the record too
            my @sizes = grep { defined } map { HPS::Capacity::size_mib($_) } grep { defined } ($x->{size}, $x->{also});
            _fail('refused', "kept disk '$x->{disk}' of VM '$x->{vm}': the volume $x->{dataset} is $seen{ $x->{dataset} } on the node, the record says $x->{size}" . (defined $x->{also} ? " (or $x->{also}, the size a grow-disk was growing it to)" : '') . "; nothing was changed")
                unless defined $mib && grep { abs($mib - $_) <= $tol + 1e-9 } @sizes;
        }
        return;
    });
}

# _mirrors_assembled($name, $vm, $in, $op): a start or resume of the VM worked, so
# its mirrors are assembled: the healer's away issues for them are retried and its
# open ones made due (HPS::IssueHeal::assembled). The VM is up either way: a
# failure here is a log line, never the verb's.
sub _mirrors_assembled ($self, $name, $vm, $in, $op) {
    my @m = map { $_->{mirror} } grep { $_->{mirrored} } @{ $in->{disks} };
    return unless @m;
    eval {
        my $is = $self->{issues} //= HPS::Issues->new(registry => $self->{registry}, logger => $self->{logger});
        HPS::IssueHeal::assembled($is, $vm->{compute}, \@m, $vm->{name}, "mirror " . join(', ', @m) . " assembled by $op of $name");
        1;
    } or $self->_log('warning', "$op $name: the healer was not told the mirrors are assembled: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r));
    return;
}

# The workload's state from its VMs: one shared state, else 'partial'.
sub _state_of ($rec) {
    my %s = map { $_->{state} => 1 } values %{ $rec->{vms} };
    my @s = sort keys %s;
    return 'partial' unless @s == 1;
    return $s[0] eq 'defined' ? 'created' : $s[0];
}

#=== per-VM facts ======================================================================

sub _dataset ($wl, $vm, $disk, $pool) { return "$pool/enc/vm/$wl-$vm-$disk" }

# The prefix a machine's volumes are named by: <workload>-<machine>, as create names them, unless the workload was renamed: the volumes keep the names they were
# made with and the registry key workloadstorage_<workload> ({vms: {<machine>: <prefix>}}) says which (HPS::Workload::Rename). Every volume of the machine, a
# disk added later too, is named by that prefix.
sub _storage_prefix ($self, $wl, $vm) {
    my $reg = $self->{registry};
    my $k = "workloadstorage_$wl";
    if ($reg->cluster_exists($self->_cluster, $k)) {
        my $m = $reg->cluster_get_json($self->_cluster, $k);
        return $m->{vms}{$vm} if ref $m eq 'HASH' && ref $m->{vms} eq 'HASH' && defined $m->{vms}{$vm};
    }
    return "$wl-$vm";
}

sub _dataset_for ($self, $wl, $vm, $disk, $pool) { return "$pool/enc/vm/" . $self->_storage_prefix($wl, $vm) . "-$disk" }

# _check_storage_names($name, $def): the volume names a new workload would make are not those another workload keeps its volumes under after a rename (two workloads
# would hold one volume). Dies (refused).
sub _check_storage_names ($self, $name, $def) {
    my $reg = $self->{registry};
    my $c = $self->_cluster;
    my %held;
    for my $k (grep { /\Aworkloadstorage_([a-z][a-z0-9-]{0,31})\z/ } $reg->cluster_list($c)) {
        (my $w = $k) =~ s/\Aworkloadstorage_//;
        next if $w eq $name;
        my $m = eval { $reg->cluster_get_json($c, $k) } or next;
        $held{$_} = $w for grep { defined } values %{ $m->{vms} // {} };
    }
    return unless %held;
    for my $vm (@{ $def->{vms} }) {
        my $p = $self->_storage_prefix($name, $vm->{name});
        _fail('refused', "workload '$name': the volume names of machine '$vm->{name}' ($p-<disk>) are in use by the renamed workload '$held{$p}', which keeps its volumes under them; use another workload or machine name")
            if exists $held{$p};
    }
    return;
}

# The claim of a renamed workload's volumes lasts as long as the volumes: the machine's record, or kept disks. destroy and drop-disk end it with the last of them.
sub _storage_gc ($self, $name) {
    my $reg = $self->{registry};
    my $k = "workloadstorage_$name";
    return unless $reg->cluster_exists($self->_cluster, $k);
    return if $self->record($name) || $self->kept_disks($name);
    $reg->cluster_unset($self->_cluster, $k);
    return;
}

# The portal of a remote leg: the leg's own, else the one the leg host exports
# that iqn on, else the leg host's registry IP.
sub _portal ($self, $leg) {
    return $leg->{portal} if defined $leg->{portal};
    my $st = eval { $self->_st($leg->{host}) }
        or _fail('refused', "leg host '$leg->{host}' is not in the registry and the leg has no portal");
    if ($st->can('exports')) {
        for my $e ($st->exports) { return $e->{portal} if $e->{iqn} eq $leg->{iqn} }
    }
    my $reg = $self->{registry};
    return $reg->host_get($st->mac, 'IP') if $reg->host_exists($st->mac, 'IP');
    _fail('refused', "no portal for iqn $leg->{iqn}: the leg has none and host '$leg->{host}' has no export or IP in the registry");
}

# The zvol HPS makes for a managed remote leg on the leg's host: named as a local leg's is, in the pool the
# host's storage role uses (host key storage_pool, else the cluster name).
sub _managed_dataset ($self, $def, $vm, $d, $leg) {
    my $pool = $self->_st($leg->{host})->pool;
    return $self->_dataset_for($def->{name}, $vm->{name}, $d->{name}, $pool);
}

# The steps making the managed remote legs of a VM: per leg, on the leg's host, storage-zvol-create at the disk's
# size and iscsi-export of it under the leg's iqn to the compute host's initiator only, through HPS::Storage (the
# code behind hps-storage zvol-create and export). Both are idempotent on the node (a zvol of the same size and an
# export that is there change nothing); one that is there and differs is refused, never adopted: a zvol of
# another size (storage-zvol-create exits 3), an iqn exported to another initiator or for another zvol (here).
sub _managed_leg_steps ($self, $def, $vm, $in, $skip = {}) {
    my $reg = $self->{registry};
    my @s;
    for my $d (@{ $vm->{disks} }) {
        next if $skip->{ $d->{name} };    # a kept disk that is attached again: its zvols and exports are there (create checks them)
        for my $leg (grep { $_->{managed} } @{ $d->{legs} }) {
            my $st = $self->_st($leg->{host});
            my $mac = $st->mac;
            my $ds = $self->_managed_dataset($def, $vm, $d, $leg);
            my $init = $reg->initiator_iqn($in->{mac})
                // _fail('refused', "the compute host of $vm->{name} has no host name in the registry, so its iSCSI initiator name is unknown");
            my $portal = $self->_portal($leg);
            for my $e (grep { $_->{iqn} eq $leg->{iqn} } $st->exports) {
                _fail('refused', "iqn $leg->{iqn} is exported already, for another disk, to another initiator or on another address; it is not adopted")
                    if $e->{zvol} ne $ds || $e->{initiator} ne $init || $e->{portal} ne $portal;
            }
            my $z = $st->plan('zvol-create', dataset => $ds, size => $d->{size})->[0];
            push @s, _step($mac, $z->{script}, $z->{args}, key => "rzvol:$leg->{host}:$ds",
                storage => [ 'zvol-create', dataset => $ds, size => $d->{size} ]);
            my $x = $st->plan('export', dataset => $ds, iqn => $leg->{iqn}, initiator => $init, portal => $portal)->[0];
            push @s, _step($mac, $x->{script}, $x->{args}, key => "rexport:$leg->{iqn}",
                storage => [ 'export', dataset => $ds, iqn => $leg->{iqn}, initiator => $init, portal => $portal ]);
        }
    }
    return @s;
}

# The facts a VM's steps need: compute host, pool, and per disk the mirror
# name, the dataset of the local leg, the leg specs and the device.
sub _vm_info ($self, $def, $vm) {
    my $mac = $self->_mac($vm->{compute});
    my ($first_local) = grep { exists $_->{pool} } map { @{ $_->{legs} } } @{ $vm->{disks} };
    my $reg = $self->{registry};
    my $has_pool = $first_local || $reg->host_exists($mac, 'storage_pool');
    my $pool = $first_local ? $first_local->{pool}
        : $reg->host_exists($mac, 'storage_pool') ? $reg->host_get($mac, 'storage_pool') : $self->_cluster;
    my @disks;
    for my $d (@{ $vm->{disks} }) {
        if (defined $d->{memory}) {
            # A disk held in the memory of the compute host: vm-start makes its store, vm-stop removes it. No mirror, no zvol,
            # no legs. Its device is only a label for the record ("memory:8G"): the guest's disk exists while the machine runs.
            push @disks, { name => $d->{name}, size => undef, mirror => undef, dataset => undef, specs => [], mirrored => 0,
                memory => $d->{memory}, memory_mib => HPS::Capacity::size_mib($d->{memory}), device => "memory:$d->{memory}",
                (map { exists $d->{$_} ? ($_ => $d->{$_}) : () } qw(iops_max mbps_max)) };
            next;
        }
        if (defined $d->{host_disk}) {
            # A whole disk of the compute host: the node script hands it over as it is. No mirror, no zvol, no legs.
            push @disks, { name => $d->{name}, size => undef, mirror => undef, dataset => undef, specs => [], mirrored => 0,
                host_disk => $d->{host_disk}, device => "/dev/disk/by-id/$d->{host_disk}",
                (map { exists $d->{$_} ? ($_ => $d->{$_}) : () } qw(iops_max mbps_max)) };
            next;
        }
        my $mirror = "$vm->{name}-$d->{name}";
        my ($local) = grep { exists $_->{pool} } @{ $d->{legs} };
        my $ds = $local ? $self->_dataset_for($def->{name}, $vm->{name}, $d->{name}, $local->{pool}) : undef;
        my @specs = map { exists $_->{pool} ? "local:$ds" : 'iscsi:' . $self->_portal($_) . ":$_->{iqn}" } @{ $d->{legs} };
        push @disks, { name => $d->{name}, size => $d->{size}, mirror => $mirror, dataset => $ds,
            specs => \@specs, mirrored => (@specs == 2 ? 1 : 0), (map { exists $d->{$_} ? ($_ => $d->{$_}) : () } qw(iops_max mbps_max)),
            ($d->{keep} ? (keep => 1) : ()),
            device => (@specs == 2 ? "/dev/md/$mirror" : "/dev/zvol/$ds") };
    }
    return { vm => $vm, name => $vm->{name}, host => $vm->{compute}, mac => $mac, pool => $pool, has_pool => ($has_pool ? 1 : 0), disks => \@disks,
        # A thin compute host (every leg remote, no pool of its own) caches the
        # base image in RAM: it is read once, by vm-image-write (scale test
        # probes, 2026-11-12: "cannot create 's1/enc/images': no such pool").
        image_dir => ($has_pool ? "/$pool/enc/images" : '/run/hps/images') };
}

# VMs in start order (priority 1 first; at one priority the storage providers
# first; then definition order); the selected --vm only, else all. Stop is the
# reverse.
sub _ordered ($self, $def, %a) {
    my $i = 0;
    my @vms = map { $_->[1] } sort { $a->[0] <=> $b->[0] || $a->[3] <=> $b->[3] || $a->[2] <=> $b->[2] }
        map { [ $_->{priority}, $_, $i++, ($_->{provides_storage} ? 0 : 1) ] } @{ $def->{vms} };
    if (defined $a{vm}) {
        @vms = grep { $_->{name} eq $a{vm} } @vms;
        _fail('notfound', "workload '$def->{name}' has no VM '$a{vm}'") unless @vms;
    }
    return @vms;
}

#=== steps ============================================================================

# A step: {host (MAC), script, args, key, ok_rc, before, after, undo (on failure),
# storage => [op, %args] (run through HPS::Storage), show => {script,args,input}}.
sub _step ($mac, $script, $args, %x) { return { host => $mac, script => $script, args => $args, %x } }

sub _image_files ($self, $image) {
    my $dir = $self->{images_dir};
    my ($img, $sum) = ("$dir/$image.qcow2", "$dir/$image.sha256");
    _fail('refused', "image '$image' is not on the IPS: $img is missing") unless -f $img;
    _fail('refused', "image '$image' has no checksum file on the IPS: $sum is missing") unless -f $sum;
    open(my $fh, '<', $sum) or _fail('failed', "cannot read $sum: $!");
    my $line = <$fh> // '';
    close $fh;
    my ($hex) = $line =~ /^([0-9a-fA-F]{64})(?:\s|\z)/;
    _fail('refused', "$sum does not start with a 64-hex sha256") unless defined $hex;
    return lc $hex;
}

sub _ips_url ($self) {
    return $self->{ips_url} if defined $self->{ips_url};
    my $reg = $self->{registry};
    _fail('refused', 'the cluster has no network_dhcp_ip: the IPS address for image-fetch is unknown')
        unless $reg->cluster_exists($self->_cluster, 'network_dhcp_ip');
    return 'http://' . $reg->cluster_get($self->_cluster, 'network_dhcp_ip');
}

sub _attached ($self, $mac) {
    my $reg = $self->{registry};
    my $n = $reg->host_exists($mac, 'nets') ? $reg->host_get_json($mac, 'nets') : [];
    return ref $n eq 'ARRAY' ? [@$n] : [];
}

# The vm-define arguments of NIC $i: --net <bridge>, its --mac when given (a
# re-define keeps the recorded MAC), then its per-NIC options.
sub _net_args ($self, $layout, $vm, $i, $mac = undef) {
    my $nic = $vm->{nics} ? $vm->{nics}[$i] : {};
    return ('--net', $layout->{ $vm->{nets}[$i] }{bridge}, (defined $mac ? ('--mac', $mac) : ()),
        (defined $nic->{model} ? ('--nic-model', $nic->{model}) : ()),
        (defined $nic->{pvid} ? ('--vlan-pvid', $nic->{pvid}) : ()),
        ($nic->{tagged} && @{ $nic->{tagged} } ? ('--vlan-tagged', join(',', @{ $nic->{tagged} })) : ()));
}

# The vm-define options of the limits \%h has (none: vm-define's defaults), so a
# definition without limits keeps the argument list its create recorded.
sub _limit_args ($h, $table) {
    return map { exists $h->{ $_->[0] } ? ($_->[3], $h->{ $_->[0] }) : () } @$table;
}

# The VM-level hardware options of vm-define.
sub _hardware_args ($vm) {
    my $hw = $vm->{hardware} or return ();
    my $sm = $hw->{smbios};
    return ((defined $hw->{disk_bus} ? ('--disk-bus', $hw->{disk_bus}) : ()),
        ($sm ? ('--smbios', join(',', map { "$_=$sm->{$_}" } grep { defined $sm->{$_} } qw(vendor product serial))) : ()));
}

# The vm-define arguments of a VM: create's, and a re-define's (start after the
# compute host lost its libvirt definitions), from the one builder. $macs: the
# recorded MAC per NIC, in nets order (a re-define), else none (libvirt makes them).
sub _define_args ($self, $layout, $vm, $in, $macs = undef) {
    my $net_boot = $vm->{boot} eq 'network';
    return [ $vm->{name}, '--memory', $vm->{memory_mib}, '--vcpus', $vm->{vcpus},
        (defined $vm->{memory_max_mib} && $vm->{memory_max_mib} != $vm->{memory_mib} ? ('--memory-max', $vm->{memory_max_mib}) : ()),
        (defined $vm->{vcpus_max} && $vm->{vcpus_max} != $vm->{vcpus} ? ('--vcpus-max', $vm->{vcpus_max}) : ()),
        ($net_boot ? ('--boot', 'network') : ()), (defined $vm->{boot_nic} ? ('--boot-nic', $vm->{boot_nic}) : ()),
        (map { ((defined $_->{memory} ? ('--mem-disk', $_->{memory_mib}) : defined $_->{host_disk} ? ('--host-disk', $_->{host_disk}) : ('--disk', $_->{device})), _limit_args($_, \@DISK_LIMITS)) } @{ $in->{disks} }),
        (map { $self->_net_args($layout, $vm, $_, $macs ? $macs->[$_] : undef) } 0 .. $#{ $vm->{nets} }),
        ($net_boot ? () : ('--image', "$in->{image_dir}/$vm->{image}.qcow2")), _hardware_args($vm),
        _limit_args($vm, \@VM_LIMITS), $self->_error_policy_args ];
}

# --disk-error-policy report when the cluster key vm_disk_error_policy says so;
# the default (stop, also an unset key) passes nothing: vm-define's own default
# stands and a recorded create keeps its argument list (docs/STORAGE-FAULTS.md).
sub _error_policy_args ($self) {
    my $reg = $self->{registry};
    my $v = $reg->cluster_exists($self->_cluster, 'vm_disk_error_policy') ? $reg->cluster_get($self->_cluster, 'vm_disk_error_policy') : undef;
    return () unless defined $v && !ref $v && length $v && $v ne 'stop';
    _fail('refused', "cluster key vm_disk_error_policy is '$v'; it must be stop or report (hps-cluster-config set vm_disk_error_policy stop)")
        unless $v eq 'report';
    return ('--disk-error-policy', 'report');
}

# The net-vxlan-ensure calls for the vxlan nets of a VM on its compute host
# (HPS::Vxlan::host_plan: local and peers from the transit addresses), once per
# host and net (%$seen). A compute host that cannot carry one refuses the plan.
sub _vxlan_calls ($self, $vm, $mac, $seen) {
    my $layout = $self->layout;
    my @want = grep { HPS::Vxlan::is_vxlan($layout, $_) && !$seen->{"$mac $_"}++ } @{ $vm->{nets} };
    return () unless @want;
    my %u;
    @want = grep { !$u{$_}++ } @want;
    my @plan = HPS::Vxlan::host_plan($self->{registry}, $mac, layout => $layout, only => \@want, cluster => $self->_cluster);
    for my $x (grep { $_->{refused} } @plan) {
        _fail('refused', "vm '$vm->{name}': net '$x->{name}' (vxlan $x->{vni}) cannot be built on compute host '$vm->{compute}': $x->{refused}");
    }
    return @plan;
}

# The seed of a VM as the vm-seed-write input document (canonical JSON, UTF-8),
# and its sha256 (recorded at create; status compares the definition's).
sub _seed_doc ($seed) { return JSON::PP->new->utf8->canonical->encode($seed) }

sub _seed_sha ($seed) { return Digest::SHA::sha256_hex(_seed_doc($seed)) }

# vm-seed-write <vm> --disk <boot disk>, the seed on stdin (input=raw), right
# after vm-image-write (key seed:<vm>: a resumed create runs it when it is not
# done; a second run writes the same files). --dry-run shows the sizes only.
sub _seed_step ($self, $def, $vm, $in, $own = undef, $ntp = undef) {
    my $wl = $def->{name};
    # $own: the seed composed from the keys alone for a VM whose definition has none.
    my ($seed, $why) = $own ? ($own) : _vm_seed($def, $vm);
    push @{ $self->{notes} }, "access.ssh_keys not applied to VM $vm->{name}: $why (its seed is written as stored)" if defined $why;
    my $args = [ $vm->{name}, '--disk', $in->{disks}[0]{device} ];
    my $desc = join(', ', map { my $k = $_; exists $seed->{$k} ? "$k " . length(Encode::encode('UTF-8', $seed->{$k})) . ' bytes'
        : $k eq 'meta_data' ? 'meta_data default (instance-id and local-hostname ' . $vm->{name} . ')' : "no $k" }
        qw(user_data network_config meta_data));
    my $sha = _seed_sha($seed);
    my $vname = $vm->{name};
    return _step($in->{mac}, 'vm-seed-write', $args, key => "seed:$vname", input => _seed_doc($seed),
        show => { script => 'vm-seed-write', args => $args, input => "<seed: $desc; sha256 $sha>" },
        after => sub ($r) { $self->_rec_update($wl, sub ($rec) { $rec->{vms}{$vname}{seed_sha256} = $sha; $rec->{vms}{$vname}{seed_keys} = 1; $rec->{vms}{$vname}{seed_named} = 1 if $own;
            # the time servers the composed seed named: status compares with these, not with today's cluster
            $rec->{vms}{$vname}{seed_ntp} = [ @$ntp ] if $own && ref $ntp eq 'ARRAY' && @$ntp }) });
}

# _kept_attach_plan($def, $vm, $in, \%kept, \%rdone, $op, \%only): the kept disks of $vm ($only: those it names, else all) that have volumes
# already are attached, not made: it is checked against what was kept (and, when the node is asked, against the zvols the nodes list); a kept
# disk this very create made (a --resume) is made as the steps say, its done steps skipped. Returns (\%attach by disk name => the kept
# entry, \%reex by disk name => the exports to point at this compute host, \@probes the read-only looks). Dies (refused) when what is kept
# does not match the definition. A kept disk with no volumes is noted: it is made kept.
sub _kept_attach_plan ($self, $def, $vm, $in, $kept, $rdone, $op, $only = undef) {
    my $name = $def->{name};
    my %kept = %$kept;
    my %rdone = %{ $rdone // {} };
    my (%attach, %reex, @probes);
    for my $d (grep { $_->{keep} && (!$only || $only->{ $_->{name} }) } @{ $in->{disks} }) {
        my $e = $kept{"$vm->{name}/$d->{name}"};
        my $dname = "$vm->{name}/$d->{name}";
        if (!$e) {
            push @{ $self->{notes} }, "disk $dname: create (kept: its volumes stay when the machine is destroyed)";
            next;
        }
        next if $rdone{ $d->{mirrored} ? "mirror:$d->{mirror}" : "zvol:$d->{dataset}" };
        my (@probe, @reex);
        eval { my ($p, $r) = $self->_kept_attach_check($def, $vm, $in, $d, $e, \%rdone); @probe = @$p; @reex = @$r; 1 } or do {
            my $err = $@;
            _fail('refused', "workload '$name': $op refused: kept disk '$d->{name}' of VM '$vm->{name}' does not match the definition: "
                . (ref $err ? $err->message : $err =~ s/\s+\z//r) . ". Nothing was changed. Put the definition back as it was, or remove the kept volumes with hps-workload drop-disk $name $vm->{name} $d->{name}");
        };
        $attach{ $d->{name} } = $e;
        $reex{ $d->{name} } = \@reex if @reex;
        push @{ $self->{notes} }, "disk $dname: attach retained (" . ($d->{mirrored} ? "mirror $d->{mirror}, " : '')
            . "$e->{size}" . (defined $e->{grown_to} ? ", grown to $e->{grown_to}" : '') . ", kept $e->{kept_at}): no zvol-create, no image, no wipe, nothing is written to it";
        my %by;
        push @{ $by{"$_->{mac} $_->{pool}"} }, $_ for @probe;
        push @probes, map { my ($m, $p) = split ' ', $_; $self->_kept_probe_step($m, $p, $by{$_}) } sort keys %by;
    }
    return (\%attach, \%reex, \@probes);
}

# _volume_steps($def, $vm, $in, \%attach, \%reex, \%only): the steps that make the volumes of the VM's disks ($only: those it names, else all):
# the local zvol of each (a kept one records itself when it is made), the managed remote legs (zvol and export), and the exports of a kept
# disk's managed legs that go to another compute host's initiator. A disk in %attach is not made.
sub _volume_steps ($self, $def, $vm, $in, $attach, $reex, $only = undef) {
    my ($name, $mac) = ($def->{name}, $in->{mac});
    my @s;
    my $want = sub ($n) { !$only || $only->{$n} };
    for my $d (grep { defined $_->{dataset} && !$attach->{ $_->{name} } && $want->($_->{name}) } @{ $in->{disks} }) {
        my $stor = $self->_st($vm->{compute});
        my $shown = $stor->plan('zvol-create', dataset => $d->{dataset}, size => $d->{size})->[0];
        my $vd = (grep { $_->{name} eq $d->{name} } @{ $vm->{disks} })[0];
        push @s, _step($mac, $shown->{script}, $shown->{args}, key => "zvol:$d->{dataset}",
            storage => [ 'zvol-create', dataset => $d->{dataset}, size => $d->{size} ],
            # a kept disk of one copy: its record is made when its volume is (a mirrored one: at its mirror-create, below)
            ($d->{keep} && !$d->{mirrored} ? (after => sub ($r) { $self->_kept_put($name, $def->{tenant}, $self->_kept_entry($def, $vm, $vd, $d)) }) : ()));
    }
    my %skip = (%$attach, ($only ? (map { $_->{name} => 1 } grep { !$only->{ $_->{name} } } @{ $vm->{disks} }) : ()));
    push @s, $self->_managed_leg_steps($def, $vm, $in, \%skip);
    # The exports of a kept disk's managed legs that go to another compute host's initiator (the machine is made again on another host): the
    # target is removed and exported again for the new initiator, by the node calls move uses; the zvol is never touched.
    for my $dn (sort grep { $want->($_) } keys %$reex) {
        for my $r (@{ $reex->{$dn} }) {
            my $st = $self->_st($r->{host});
            my $u = $st->plan('unexport', iqn => $r->{iqn})->[0];
            push @s, _step($st->mac, $u->{script}, $u->{args}, key => "reunexport:$r->{iqn}", storage => [ 'unexport', iqn => $r->{iqn} ]);
            my $x = $st->plan('export', dataset => $r->{dataset}, iqn => $r->{iqn}, initiator => $r->{to}, portal => $r->{portal})->[0];
            push @s, _step($st->mac, $x->{script}, $x->{args}, key => "reexport:$r->{iqn}",
                storage => [ 'export', dataset => $r->{dataset}, iqn => $r->{iqn}, initiator => $r->{to}, portal => $r->{portal} ]);
            push @{ $self->{notes} }, "disk $vm->{name}/$dn: export of $r->{iqn} on $r->{host} moved from the initiator $r->{from} to $r->{to} (the initiator of $vm->{compute}); the zvol is not touched";
        }
    }
    return @s;
}

# _mirror_steps($def, $vm, $in, \%attach, \%only): the mirror of each two-leg disk ($only: those it names, else all): made, with a kept disk's
# record written when it is; assembled from its legs, never made, when the disk is attached.
sub _mirror_steps ($self, $def, $vm, $in, $attach, $only = undef) {
    my ($name, $mac) = ($def->{name}, $in->{mac});
    my @s;
    for my $d (grep { $_->{mirrored} && (!$only || $only->{ $_->{name} }) } @{ $in->{disks} }) {
        if ($attach->{ $d->{name} }) {
            # the mirror of a kept disk is assembled from its legs, never made: mirror-assemble writes nothing to them
            push @s, _step($mac, 'mirror-assemble', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ], key => "attach:$d->{mirror}");
            next;
        }
        my $vd = (grep { $_->{name} eq $d->{name} } @{ $vm->{disks} })[0];
        push @s, _step($mac, 'mirror-create', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ],
            key => "mirror:$d->{mirror}",
            ($d->{keep} ? (after => sub ($r) { $self->_kept_put($name, $def->{tenant}, $self->_kept_entry($def, $vm, $vd, $d)) }) : ()));
    }
    return @s;
}

# _disk_groups(@args): the disk groups of a vm-define argument list, each [<--disk|--mem-disk|--host-disk>, <value>, <its --disk-iops/--disk-mbps pairs>],
# with the index of the first argument after the last one: (\@groups, $end). $end is where a disk added later is put.
sub _disk_groups (@args) {
    my (@g, $end);
    for (my $i = 0; $i < @args; $i++) {
        next unless $args[$i] =~ /\A--(?:disk|mem-disk|host-disk)\z/ && $i < $#args;
        my @grp = ($args[$i], $args[ $i + 1 ]);
        $i++;
        while ($i + 2 <= $#args && $args[ $i + 1 ] =~ /\A--disk-(?:iops|mbps)\z/) { push @grp, $args[ $i + 1 ], $args[ $i + 2 ]; $i += 2 }
        push @g, \@grp;
        $end = $i + 1;
    }
    return (\@g, $end);
}

# _args_with_disks(\@recorded, \@now, $have): the recorded vm-define arguments with the disk groups of @now past the first $have appended after the
# last disk group: an edit that adds disks changes nothing else the record holds (the machine settings stay as the guest was defined).
sub _args_with_disks ($recorded, $now, $have) {
    my ($rg, $end) = _disk_groups(@$recorded);
    my ($ng) = _disk_groups(@$now);
    my @add = map { @$_ } @{$ng}[ $have .. $#$ng ];
    my @o = @$recorded;
    splice @o, (defined $end ? $end : scalar @o), 0, @add;
    return [ map {"$_"} @o ];
}

# _args_without_disks(\@recorded, $keep): the arguments without the disk groups past the first $keep (an edit backed out).
sub _args_without_disks ($recorded, $keep) {
    my @o = @$recorded;
    my ($g) = _disk_groups(@o);
    for my $grp (reverse @{$g}[ $keep .. $#$g ]) {
        for my $i (reverse 0 .. $#o - $#$grp) {
            next unless join("\0", @o[ $i .. $i + $#$grp ]) eq join("\0", @$grp);
            splice @o, $i, scalar @$grp;
            last;
        }
    }
    return [ map {"$_"} @o ];
}

# _steps_add_disk($def, vm => $vm, disks => [names]): the steps that make the volumes of disks added to a machine that exists (docs/WORKLOADS.md
# "Editing the definition of a machine that exists"): what create makes for those disks and nothing for the others, the read-only looks at the
# kept volumes the edit attaches first. Nothing here touches the guest, the image or a disk the machine has; the node script that hands the disk
# to the guest is called by HPS::Workload::Edit, which also writes the record.
sub _steps_add_disk ($self, $def, %a) {
    my $name = $def->{name};
    my ($vm) = grep { $_->{name} eq $a{vm} } @{ $def->{vms} };
    _fail('notfound', "workload '$name' has no VM '$a{vm}'") unless $vm;
    my %only = map { $_ => 1 } @{ $a{disks} };
    $self->{notes} = [];
    $self->_refuse_draining('define --replace', $vm->{compute}, %a);
    my $in = $self->_vm_info($def, $vm);
    my %kept = map { ("$_->{vm}/$_->{disk}" => $_) } $self->kept_disks($name);
    my ($attach, $reex, $probes) = $self->_kept_attach_plan($def, $vm, $in, \%kept, {}, 'define --replace', \%only);
    my @s = ($self->_volume_steps($def, $vm, $in, $attach, $reex, \%only), $self->_mirror_steps($def, $vm, $in, $attach, \%only));
    $self->{added_disks} = { attach => $attach };
    return (@$probes, @s);
}

sub _steps_create ($self, $def, %a) {
    my $name = $def->{name};
    my $rec = $self->record($name);
    # A create that stopped part way (state creating) is simply continued by create: a plain retry and
    # --resume are the same; steps already done are skipped (the record's done list).
    _fail('refused', "workload '$name' already exists (state $rec->{state})")
        if $rec && $rec->{state} ne 'creating' && !$a{resume};
    _fail('refused', "workload '$name' is already created (state $rec->{state}); nothing to resume")
        if $rec && $rec->{state} ne 'creating';
    my $layout = $self->layout;
    # The definition may be older than the host's role: a base host takes only nodes and infrastructure (HPS::Placement::check_base).
    HPS::Placement::check_base($self, $name, { vms => [ map { +{ name => $_->{name}, host => $_->{compute}, boot => $_->{boot} } } @{ $def->{vms} } ] });
    $self->{notes} = [];
    $self->_check_storage_names($name, $def) unless $rec;
    my $first = !$rec;    # before $rec->{done} below autovivifies it
    my %rdone = map { $_ => 1 } @{ $rec->{done} // [] };
    my $asserted = 0;
    my (@s, %fetched, %attached, %vx, %ensured, @probes);
    # Kept disks (docs/WORKLOADS.md "A disk that outlives its machine"): what is kept for this workload, by VM/disk.
    my %kept = map { ("$_->{vm}/$_->{disk}" => $_) } $self->kept_disks($name);
    {
        my %keeps = map { my $v = $_; map { ("$v->{name}/$_->{name}" => 1) } grep { $_->{keep} } @{ $v->{disks} } } @{ $def->{vms} };
        for my $k (sort keys %kept) {
            next if $keeps{$k};
            my ($v, $dk) = split m{/}, $k, 2;
            _fail('refused', "workload '$name': disk '$dk' of VM '$v' has volumes kept from an earlier machine, and the definition no longer says keep for it "
                . "(or no longer has the disk); put it back, or remove the volumes with hps-workload drop-disk $name $v $dk. Nothing was changed");
        }
    }
    for my $vm (@{ $def->{vms} }) {
        $self->_refuse_draining('create', $vm->{compute}, %a);
        my $in = $self->_vm_info($def, $vm);
        my $mac = $in->{mac};
        my ($attach, $reex, $kp) = $self->_kept_attach_plan($def, $vm, $in, \%kept, \%rdone, 'create');
        push @probes, @$kp;
        push @s, $self->_volume_steps($def, $vm, $in, $attach, $reex);
        my $net_boot = $vm->{boot} eq 'network';
        my $image = $vm->{image};
        my $path = $net_boot ? undef : "$in->{image_dir}/$image.qcow2";
        unless ($net_boot || $fetched{"$mac $image"}++) {
            my $sum = $self->_image_files($image);
            push @s, _step($mac, 'image-fetch', [ $image, '--from', $self->_ips_url . "/images/$image.qcow2",
                '--sha256', $sum, '--dest', $in->{image_dir} ], key => "image:$mac:$image");
        }
        push @s, $self->_mirror_steps($def, $vm, $in, $attach);
        unless ($net_boot) {
            my ($mbps, $why) = $self->_derive('image_write_fraction', $vm->{disks}[0]{legs});
            my $vmn = $vm->{name};
            my @wargs = ($vm->{name}, '--disk', $in->{disks}[0]{device}, '--image', $path, (defined $mbps ? ('--mbps-max', $mbps) : ()));
            my %assume;
            # A create cut during the image write (or between its end and its record): the key is the one the record says was being attempted.
            # What is on the disk is then this create's own and nothing else's when the volume was made by this very create (its step is in
            # the record's done list, under the name the definition gives it: a kept disk that was attached, a host disk and a disk another
            # create made are not), so the write is made again over it with --resume-own (the node script checks its own marker as well): a machine that never started holds nothing of the
            # tenant's. Anything else keeps vm-image-write's own refusal of a disk with data.
            my $d_first = $in->{disks}[0];
            my $made = $d_first->{mirrored} ? "mirror:$d_first->{mirror}" : defined $d_first->{dataset} ? "zvol:$d_first->{dataset}" : undef;
            if (!$a{image_written} && !$rdone{"write:$vmn"} && ($rec->{attempting} // '') eq "write:$vmn"
                && defined $made && $rdone{$made}) {
                push @wargs, '--resume-own';
                push @{ $self->{notes} }, "vm-image-write of $vmn is made again over $d_first->{device}: the create was cut during it, and the disk is this create's own (its volume was made by this create); the image on it is written whole";
            }
            if ($a{image_written} && !$rdone{"write:$vmn"}) {
                # An operator assertion (create --resume --image-written): the image on the root
                # disk is complete, so vm-image-write (which refuses a disk with data) is skipped.
                my $d0 = $in->{disks}[0];
                my $prior = $d0->{mirrored} ? "mirror:$d0->{mirror}" : defined $d0->{dataset} ? "zvol:$d0->{dataset}" : undef;
                _fail('refused', "--image-written: the root disk of $vmn was never created by this create, so no image can be on it")
                    if defined $prior && !$rdone{$prior} && ($rec->{attempting} // '') ne $prior;
                $asserted++;
                %assume = (assume => 1, show => { script => 'vm-image-write', args => \@wargs,
                    input => '<skipped: --image-written asserts the image on the root disk is complete>' });
                push @{ $self->{notes} }, "vm-image-write of $vmn skipped: --image-written asserts the image on "
                    . "$d0->{device} is complete; recorded as done (image_written_by: operator)";
            }
            # early_done: recorded the moment the node call returns, before any later step.
            push @s, _step($mac, 'vm-image-write', \@wargs, key => "write:$vmn", early_done => 1, %assume,
                (grep { $_ eq '--resume-own' } @wargs) ? (fallback_args => [ grep { $_ ne '--resume-own' } @wargs ]) : (),
                before => sub { $self->_log('info', defined $mbps ? "image write of $vmn paced to $mbps MiB/s: $why" : "image write of $vmn is not paced: $why") });
        }
        # A VM with no seed of its own gets one carrying the keys, at the first create of the
        # workload (no record) and at a --resume of a create that planned it (the record's
        # seed_planned mark); a record from before has no mark, so its resume plans what it did.
        my @ntp = $self->_ntp_servers($vm);
        my $own = !$vm->{seed} && ($first || ($rec->{vms}{ $vm->{name} } // {})->{seed_planned}) ? _keys_seed($def, $vm, 1, \@ntp) : undef;
        push @s, $self->_seed_step($def, $vm, $in, $own, \@ntp) if $vm->{seed} || $own;
        my $have = $attached{$mac} //= $self->_attached($mac);
        # vxlan nets are not host nets: net-vxlan-ensure builds them (below).
        my @missing = grep { my $n = $_; !HPS::Vxlan::is_vxlan($layout, $n) && !grep { $_ eq $n } @$have } @{ $vm->{nets} };
        # A fabric network (emulated switch) listed in the host key nets is not yet a bridge on the host:
        # `hps-onboard nets --attach` only writes the key. The node script that builds it is the one
        # `hps-node net-apply` runs (net-bridge-ensure, idempotent), so it runs here as well for every
        # fabric net of the VM, attached already or not.
        my %fseen;
        my @fabric = grep { ref $layout->{$_} eq 'HASH' && ($layout->{$_}{kind} // '') eq 'fabric' && !$fseen{$_}++ } @{ $vm->{nets} };
        if (@missing) {
            push @$have, @missing;
            my @new = @$have;
            my $prev;    # the node reads host key nets: set it for the call, put it back if the call fails
            my $reg = $self->{registry};
            push @s, _step($mac, 'net-bridge-ensure', [], key => "nets:$mac:" . join(',', @missing),
                before => sub {
                    $prev = $reg->host_exists($mac, 'nets') ? $reg->host_get_json($mac, 'nets') : undef;
                    $reg->host_set($mac, 'nets', [@new]);
                },
                undo => sub { defined $prev ? $reg->host_set($mac, 'nets', $prev) : $reg->host_unset($mac, 'nets') });
            $ensured{$mac} = 1;
        }
        elsif (@fabric && !$ensured{$mac}++) {
            push @s, _step($mac, 'net-bridge-ensure', [], key => "nets:$mac:fabric:" . join(',', @fabric));
        }
        push @s, map { _step($mac, $_->{script}, $_->{args}, key => "vxlan:$mac:$_->{name}") } $self->_vxlan_calls($vm, $mac, \%vx);
        my ($wl, $vmname) = ($name, $vm->{name});
        my $args = $self->_define_args($layout, $vm, $in);
        push @s, $self->_boot_nic_probe($mac, $vm->{name}, $vm->{boot_nic}) if defined $vm->{boot_nic};
        push @s, _step($mac, 'vm-define', $args, key => "define:$vm->{name}",
            after => sub ($r) {
                # Kept: a re-define (start) checks the definition against them.
                $self->_rec_update($wl, sub ($rec) { $rec->{vms}{$vmname}{define} = [ map {"$_"} @$args ] });
                $self->_record_macs($wl, $vmname, $r) if $net_boot;
            });
    }
    _fail('refused', '--image-written: no image write is pending (every image write is recorded as done, or no VM boots from a disk image)')
        if $a{image_written} && !$asserted;
    return (@probes, @s);    # the read-only looks at the kept volumes come first: run does them before it records anything
}

# _kept_attach_check($def, $vm, $in, $d, $e): dies (refused, the reasons joined) when what is kept for the disk $d ($in's disk, $e the kept
# entry) does not match the definition: the workload, the tenant, the size, the legs, an export that is gone, taken by another zvol or
# given to another compute host. Returns the zvols the nodes are asked about: [{mac, pool, vm, disk, dataset, size}].
sub _kept_attach_check ($self, $def, $vm, $in, $d, $e, $rdone = {}) {
    my $reg = $self->{registry};
    my $vd = (grep { $_->{name} eq $d->{name} } @{ $vm->{disks} })[0];
    my @why = $self->_kept_diffs($def, $vd, $e);
    my $size = defined $e->{grown_to} ? $e->{grown_to} : $e->{size};
    my (@probe, @reex);
    unless (@why) {
        for my $l (@{ $e->{legs} // [] }) {
            if (defined $l->{pool}) {
                push @probe, { mac => $in->{mac}, pool => $l->{pool}, vm => $vm->{name}, disk => $d->{name}, dataset => $l->{dataset}, size => $size };
                next;
            }
            next unless defined $l->{dataset};    # an operator's own remote leg that HPS did not make: its target is not ours to look at
            my $st = eval { $self->_st($l->{host}) } or next;
            my @ex = eval { $st->exports };
            if ($@) { push @why, "the exports of $l->{host} cannot be read"; next }
            my ($x) = grep { $_->{iqn} eq $l->{iqn} } @ex;
            if (!$x) {
                # A create that removed the export for the new initiator (reunexport done) and stopped before making it (reexport not done) is
                # continued: the export is planned again from what was kept, to the new initiator. Any other missing export is a leg that is gone.
                my $init0 = $reg->initiator_iqn($in->{mac});
                if ($l->{managed} && defined $init0 && $rdone->{"reunexport:$l->{iqn}"} && !$rdone->{"reexport:$l->{iqn}"}) {
                    push @reex, { host => $l->{host}, iqn => $l->{iqn}, dataset => $l->{dataset}, portal => $l->{portal}, from => '(removed by the create that stopped)', to => $init0 };
                    push @probe, { mac => $st->mac, pool => (split m{/}, $l->{dataset})[0], vm => $vm->{name}, disk => $d->{name}, dataset => $l->{dataset}, size => $size };
                }
                else { push @why, "the export of $l->{iqn} on $l->{host} is gone (a leg is missing)" }
                next;
            }
            push @why, "$l->{iqn} on $l->{host} exports $x->{zvol} now, not $l->{dataset} (a leg is missing)" if $x->{zvol} ne $l->{dataset};
            my $init = $reg->initiator_iqn($in->{mac});
            if (defined $init && $x->{initiator} ne $init) {
                # The machine does not exist, so the export is not in use by it: a managed leg's export that is otherwise as it was is pointed at the
                # new compute host's initiator by create. What the registry cannot say is whether the old host still holds a session.
                if ($l->{managed}) { push @reex, { host => $l->{host}, iqn => $l->{iqn}, dataset => $l->{dataset}, portal => $x->{portal}, from => $x->{initiator}, to => $init } }
                else { push @why, "$l->{iqn} on $l->{host} is exported to $x->{initiator}, not to the initiator of the compute host $vm->{compute} ($init), and it is not an export HPS made for this disk, so it is not ours to change" }
            }
            # the portal the legs of the mirror log in to is the one recorded when the disk was kept
            push @why, "$l->{iqn} on $l->{host} is exported on $x->{portal}, the legs of the mirror log in to $l->{portal}" if defined $l->{portal} && $x->{portal} ne $l->{portal};
            push @probe, { mac => $st->mac, pool => (split m{/}, $l->{dataset})[0], vm => $vm->{name}, disk => $d->{name}, dataset => $l->{dataset}, size => $size };
        }
    }
    $_->{also} = $e->{growing_to} for grep { defined $e->{growing_to} } @probe;    # a grow-disk that stopped between its legs: either size is the volume's
    _fail('refused', join('; ', @why)) if @why;
    return (\@probe, \@reex);
}

# --boot-nic <n> in a vm-define argument list: its value, else undef.
sub _boot_nic_of (@args) {
    for my $i (0 .. $#args - 1) { return $args[ $i + 1 ] + 0 if $args[$i] eq '--boot-nic' }
    return;
}

# The argument list without its --boot-nic <n> pair.
sub _without_boot_nic (@args) {
    my @o;
    for (my $i = 0; $i < @args; $i++) {
        if ($args[$i] eq '--boot-nic') { $i++; next }
        push @o, $args[$i];
    }
    return @o;
}

# The argument list with --boot-nic <n> (after --boot network), or without it when $n is undef.
sub _with_boot_nic ($n, @args) {
    my @o = _without_boot_nic(@args);
    return @o unless defined $n;
    for my $i (0 .. $#o - 1) {
        if ($o[$i] eq '--boot' && $o[ $i + 1 ] eq 'network') { splice @o, $i + 2, 0, '--boot-nic', $n; return @o }
    }
    return @o;
}

# The per-disk limits of a vm-define argument list, as text: "<device> iops=<n>,mbps=<n>" per
# --disk, "none" for a disk with neither, joined by "; ". The text compares two lists.
sub _disk_limits_of (@args) {
    my (%l, @order, $dev);
    for (my $i = 0; $i < @args; $i++) {
        if ($args[$i] eq '--disk' && $i < $#args) { $dev = $args[ ++$i ]; push @order, $dev; $l{$dev} = {} }
        elsif (defined $dev && $args[$i] =~ /\A--disk-(iops|mbps)\z/ && $i < $#args) { $l{$dev}{$1} = $args[ ++$i ] }
    }
    return join('; ', map { my $d = $_; "$d " . (join(',', map {"$_=$l{$d}{$_}"} grep { exists $l{$d}{$_} } qw(iops mbps)) || 'none') } @order);
}

# The machine settings of a vm-define argument list that an edit of the definition may change on a machine that exists
# (memory, vcpus, the VM's limits, the hardware): as text, so two lists compare. They are applied at the next start of a shut-off
# guest (_define_if_missing), never refused as a difference from what create used.
my %CORE_ARG = map { $_ => 1 } qw(--memory --vcpus --memory-max --vcpus-max --cpu-weight --cpu-max-pct --mem-hard-limit --io-weight --disk-bus --smbios);
sub _core_of (@args) {
    my @o;
    for (my $i = 0; $i < @args - 1; $i++) { push @o, "$args[$i]=$args[ $i + 1 ]" if $CORE_ARG{ $args[$i] } }
    return join(',', sort @o);
}

# The argument list without the pairs _core_of reads.
sub _without_core (@args) {
    my @o;
    for (my $i = 0; $i < @args; $i++) {
        if ($CORE_ARG{ $args[$i] } && $i < $#args) { $i++; next }
        push @o, $args[$i];
    }
    return @o;
}

# _args_as_running(\@args, $recorded): the vm-define arguments of the definition with the machine settings (the CORE_ARG pairs) the
# guest was last defined with, which the record holds (define). A running guest has those: an edit of the definition (HPS::Workload::Edit,
# NEXT START fields) is applied at its next stop and start, on whichever host, so a migration restores the guest AS IT RUNS. The
# networks are not among them: an edit applied those live and the record follows. A record without the argument list gives the list as it is.
sub _args_as_running ($args, $recorded) {
    return $args unless ref $recorded eq 'ARRAY' && @$recorded;
    my %rec;
    for (my $i = 0; $i < @$recorded - 1; $i++) { $rec{ $recorded->[$i] } = $recorded->[ $i + 1 ] if $CORE_ARG{ $recorded->[$i] } }
    my (@o, %seen);
    for (my $i = 0; $i < @$args; $i++) {
        if ($CORE_ARG{ $args->[$i] } && $i < $#$args) {
            my $k = $args->[$i];
            $i++;
            next unless exists $rec{$k};    # the running guest has none of this setting
            push @o, $k, $rec{$k};
            $seen{$k} = 1;
            next;
        }
        push @o, $args->[$i];
    }
    push @o, map { ($_, $rec{$_}) } grep { !$seen{$_} } sort keys %rec;
    return \@o;
}

# The argument list without its --disk-iops <n> and --disk-mbps <n> pairs.
sub _without_disk_limits (@args) {
    my @o;
    for (my $i = 0; $i < @args; $i++) {
        if ($args[$i] =~ /\A--disk-(?:iops|mbps)\z/ && $i < $#args) { $i++; next }
        push @o, $args[$i];
    }
    return @o;
}

# Why the recorded VM cannot be re-defined from this definition (the definition
# was edited since create, or the record lacks the VM), else undef. Compared:
# compute host, disk names, devices and leg specs, the MAC count, and, for
# records whose create stored them, the whole vm-define argument list.
sub _redefine_mismatch ($self, $rv, $vm, $in, $args) {
    return 'the workload record has no entry for it' unless ref $rv eq 'HASH';
    return "the record has compute host '" . ($rv->{host} // '') . "', the definition '$vm->{compute}'"
        if ($rv->{host} // '') ne $vm->{compute};
    my %rd = %{ $rv->{disks} // {} };
    my $have = join(',', sort keys %rd);
    my $want = join(',', sort map { $_->{name} } @{ $in->{disks} });
    return "the record has disks [$have], the definition [$want]" if $have ne $want;
    for my $d (@{ $in->{disks} }) {
        my $r = $rd{ $d->{name} };
        return "disk '$d->{name}': the record has device " . ($r->{md} // '-') . ", the definition $d->{device}"
            if ($r->{md} // '') ne $d->{device};
        my ($rl, $dl) = (join(' ', @{ $r->{legs} // [] }), join(' ', @{ $d->{specs} }));
        return "disk '$d->{name}': the record has legs $rl, the definition $dl" if $rl ne $dl;
    }
    my $macs = $rv->{macs};
    return 'the record has ' . scalar(@$macs) . ' MAC(s), the definition ' . scalar(@{ $vm->{nets} }) . ' NIC(s)'
        if ref $macs eq 'ARRAY' && @$macs && @$macs != @{ $vm->{nets} };
    if (ref $rv->{define} eq 'ARRAY') {
        # --boot-nic and the per-disk limits are fields set after create (hps-workload set --boot-nic, --disk-mbps,
        # --disk-iops), not edits of the definition: left out of the comparison.
        my ($was, $now) = (join(' ', _without_core(_without_disk_limits(_without_boot_nic(@{ $rv->{define} })))), join(' ', _without_core(_without_disk_limits(_without_boot_nic(@$args)))));
        return "its vm-define arguments differ from the ones create used (create: $was; now: $now)" if $was ne $now;
    }
    return;
}

# The MACs of a VM from vm-status's NIC lines (NIC <vm> <index> <tap> <bridge> <mac> ...), in index order.
sub _status_macs ($stdout, $vm) {
    my %m = ($stdout // '') =~ /^NIC \Q$vm\E ([0-9]+) \S+ \S+ ([0-9a-f]{2}(?::[0-9a-f]{2}){5})\b/mg;
    return map { $m{$_} } sort { $a <=> $b } keys %m;
}

# A node script that predates vm-define --boot-nic exits 2 "unknown argument" for it, and the define
# that follows would fail the same way, with a usage text. This step asks first, changing nothing (a
# vm-define with no memory, vcpus or NIC defines nothing: a new script exits 2 with its usage, an old
# one exits 2 naming the argument) and refuses with the cause.
sub _boot_nic_probe ($self, $mac, $vname, $nic, %x) {
    return _step($mac, 'vm-define', [ $vname, '--boot-nic', $nic ], ok_rc => [2], %x,
        only => 'asks the node script whether it knows --boot-nic (defines nothing)',
        seen => sub ($r) {
            _fail('refused', "VM $vname has boot_nic $nic, but the vm-define on its compute host does not know --boot-nic (an older node image: "
                . 'a pinned node needs a new image pin, a starter gets the script with the bundle); nothing was changed. '
                . 'hps-workload set <name> --vm <vm> --boot-nic none puts it back')
                if ($r->{stderr} // '') =~ /unknown argument: --boot-nic/;
        });
}

# vm-status, then vm-define when the compute host does not have the VM (see start).
sub _define_if_missing ($self, $rec, $def, $vm, $in, $op = 'start') {
    my $layout = $self->layout;
    my @s;
    my ($n, $host) = ($def->{name}, $vm->{compute});
    my $vname = $vm->{name};
    my $rv = $rec->{vms}{$vname};
    my $macs = ref $rv eq 'HASH' && ref $rv->{macs} eq 'ARRAY' && @{ $rv->{macs} } ? [ @{ $rv->{macs} } ] : undef;
    my $why = $self->_redefine_mismatch($rv, $vm, $in, $self->_define_args($layout, $vm, $in));
    # boot_nic: the NIC that boots first. A guest is re-defined in place (vm-define --replace, shut off) when the
    # definition's boot_nic differs from the one it was defined with (the record's define arguments), so
    # hps-workload set --boot-nic takes effect at the next start. Plan time: nothing is added for a guest that
    # neither has the field nor was defined with it.
    my $want_nic = $vm->{boot_nic};
    my $was_nic = ref $rv eq 'HASH' && ref $rv->{define} eq 'ARRAY' ? _boot_nic_of(@{ $rv->{define} }) : undef;
    # The per-disk limits (iops_max, mbps_max: hps-workload set --disk-mbps, --disk-iops) are tracked the same way,
    # against the limits in the record's define arguments.
    my $want_lim = _disk_limits_of(@{ $self->_define_args($layout, $vm, $in) }) . ' | ' . _core_of(@{ $self->_define_args($layout, $vm, $in) });
    my $was_lim = ref $rv eq 'HASH' && ref $rv->{define} eq 'ARRAY' ? _disk_limits_of(@{ $rv->{define} }) . ' | ' . _core_of(@{ $rv->{define} }) : undef;
    my $lim_differs = defined $was_lim && $was_lim ne $want_lim ? 1 : 0;
    my $nic_differs = (defined $want_nic || defined $was_nic) && (defined $want_nic ? $want_nic : -1) != (defined $was_nic ? $was_nic : -1) ? 1 : 0;
    my $track = defined $want_nic || defined $was_nic || $lim_differs;
    my $differs = $nic_differs || $lim_differs;
    my $replace = 0;
    my $record_nic = sub ($r = undef) {
        $self->_rec_update($n, sub ($x) {
            my $rvx = $x->{vms}{$vname} //= {};
            $rvx->{define} = [ map {"$_"} @{ $self->_define_args($layout, $vm, $in) } ];
        });
    };
    my $missing = 0;
    my $keep_macs = sub ($r) {
        my @m = _status_macs($r->{stdout}, $vname);
        $self->_rec_update($n, sub ($x) { $x->{vms}{$vname}{macs} = [@m] }) if @m && $r->{rc} == 0;
    };
    push @s, _step($in->{mac}, 'vm-status', [$vname], ok_rc => [4], seen => sub ($r) {
        $missing = $r->{rc} == 4 ? 1 : 0;
        if ($differs && !$missing) {
            my ($state) = ($r->{stdout} // '') =~ /^VM \Q$vname\E (.+?)\s*$/m;
            if (($state // '') eq 'shut off') { $replace = 1 }
            else {
                my $what = $nic_differs && $lim_differs ? 'boot_nic and disk limits are' : $lim_differs ? 'disk limits are' : 'boot_nic is';
                $self->_log('notice', "$op $n: VM $vname is '" . ($state // 'in an unknown state') . "', so its $what not applied now; " . ($lim_differs && !$nic_differs ? 'they are' : 'it is') . " applied at the next start after it is shut off");
            }
        }
        $keep_macs->($r) unless $missing || $macs;
    });
    my $only = "only if vm-status reports $vname not defined (its compute host rebooted)";
    push @s, _step($in->{mac}, 'vm-define', $self->_define_args($layout, $vm, $in, $macs),
        when => sub { $missing },
        only => $only . ($macs ? '; with the recorded MACs' : '; no MACs recorded: libvirt makes new ones')
            . (defined $why ? "; refused then: $why" : ''),
        (defined $why ? (refuse => "$op: VM $vname is not defined on its compute host and cannot be re-defined: $why. "
            . 'Put back the definition it was created with, or destroy and create the workload') : ()),
        ($track ? (after => sub ($r) { $record_nic->() }) : ()),
        before => sub { $self->_log('notice', "$op $n: VM $vname is not defined on $host; re-defining it from the definition and the record") });
    my $ntxt = 'its boot_nic (' . (defined $want_nic ? $want_nic : 'none') . ') differs from the one it was defined with (' . (defined $was_nic ? $was_nic : 'none') . ')';
    my $ltxt = "its disk limits and machine settings ($want_lim) differ from the ones it was defined with (" . (defined $was_lim ? $was_lim : 'unknown') . ')';
    my $dtxt = join(' and ', ($nic_differs || !$lim_differs ? ($ntxt) : ()), ($lim_differs ? ($ltxt) : ()));
    if ($track) {
        # The probe goes before the define steps, so an older node script is found before anything changes.
        splice @s, -1, 0, $self->_boot_nic_probe($in->{mac}, $vname, $want_nic, when => sub { $missing || $replace }) if defined $want_nic;
        push @s, _step($in->{mac}, 'vm-define', [ @{ $self->_define_args($layout, $vm, $in, $macs) }, '--replace' ],
            when => sub { $replace },
            only => "only if $vname is defined and shut off and $dtxt; with the recorded MACs"
                . (defined $why ? "; refused then: $why" : (!$macs ? '; refused then: no MACs are recorded for it, a re-define would give it new ones' : '')),
            ((defined $why || !$macs) ? (refuse => "$op: VM $vname is defined with "
                . join(' and ', ($nic_differs || !$lim_differs ? ('boot_nic ' . (defined $was_nic ? $was_nic : 'none')) : ()), ($lim_differs ? ("disk limits $was_lim") : ()))
                . ', the definition says '
                . join(' and ', ($nic_differs || !$lim_differs ? (defined $want_nic ? $want_nic : 'none') : ()), ($lim_differs ? ($want_lim) : ()))
                . ', and it cannot be re-defined: '
                . (defined $why ? $why : 'no MACs are recorded for it, so a re-define would give it new ones (start it once as it is, then set boot_nic again)')) : ()),
            after => sub ($r) { $record_nic->() },
            before => sub { $self->_log('notice', "$op $n: VM $vname is defined with "
                . join(' and ', ($nic_differs || !$lim_differs ? ('boot_nic ' . (defined $was_nic ? $was_nic : 'none')) : ()), ($lim_differs ? ("disk limits $was_lim") : ()))
                . ', the definition says '
                . join(' and ', ($nic_differs || !$lim_differs ? (defined $want_nic ? $want_nic : 'none') : ()), ($lim_differs ? ($want_lim) : ()))
                . '; re-defining it in place (same MACs)') });
    }
    push @s, _step($in->{mac}, 'vm-status', [$vname], when => sub { $missing }, seen => $keep_macs,
        only => "$only, and no MACs were recorded: records the new ones") unless $macs;
    return @s;
}

# start: per VM, mirror-assemble (mirrored disks only), then vm-status
# (read-only). A VM its compute host does not have defined (vm-status exit 4:
# the node runs from RAM and lost libvirt's definitions in a reboot; the zvols
# and legs are still there) is re-defined with vm-define from the definition
# and the record: create's arguments (_define_args), the recorded MACs (--mac
# per NIC), no zvol create and no image write. Then vm-start. A definition that
# no longer matches the record refuses the re-define, and only then. A defined
# VM is started as before; when the record has no MACs for it (a disk-boot VM),
# vm-status's are recorded so a later re-define keeps them.
sub _steps_start ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'start');
    my $layout = $self->layout;
    my (@s, %vx);
    for my $vm ($self->_ordered($def, %a)) {
        _refuse_suspended($rec, $vm->{name}, 'start');
        $self->_refuse_draining('start', $vm->{compute}, %a);
        my $in = $self->_vm_info($def, $vm);
        # The compute host runs from RAM: a reboot lost its VXLAN links, and the
        # peers may have changed. Idempotent, so every start runs it.
        push @s, map { _step($in->{mac}, $_->{script}, $_->{args}) } $self->_vxlan_calls($vm, $in->{mac}, \%vx);
        for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
            push @s, _step($in->{mac}, 'mirror-assemble', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ]);
        }
        my ($n, $host) = ($def->{name}, $vm->{compute});
        push @s, $self->_define_if_missing($rec, $def, $vm, $in);
        # The priority and role go to the node: hps-shutdown-storage stops its
        # guests in that order (docs/WORKLOADS.md "Stop order on a node").
        push @s, _step($in->{mac}, 'vm-start', [ $vm->{name}, '--priority', $vm->{priority},
            ($vm->{provides_storage} ? ('--provides-storage') : ()) ],
            fallback_args => [ $vm->{name} ], after => sub {
            $self->_rec_update($n, sub ($r) {
                @{ $r->{vms}{ $vm->{name} } }{qw(state last_owner started_at)} = ('running', $host, $self->_stamp);
                $r->{state} = _state_of($r);
            });
            $self->_mirrors_assembled($n, $vm, $in, 'start');
        });
    }
    return @s;
}

sub _steps_stop ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'stop');
    my @s;
    for my $vm (reverse $self->_ordered($def, %a)) {
        _refuse_suspended($rec, $vm->{name}, 'stop');
        my $in = $self->_vm_info($def, $vm);
        # --force: a guest that cannot shut down (a root filesystem gone
        # read-only after a storage stall, 2026-11-13) is forced off after the
        # graceful wait; without it stop never forces.
        my @group = (_step($in->{mac}, 'vm-stop', [ $vm->{name}, ($a{force} ? ('--force') : ()) ]),
            map { _step($in->{mac}, 'mirror-stop', [ $_->{mirror} ]) } grep { $_->{mirrored} } @{ $in->{disks} });
        my $n = $def->{name};
        $group[-1]{after} = sub {
            $self->_rec_update($n, sub ($r) {
                @{ $r->{vms}{ $vm->{name} } }{qw(state stopped_at)} = ('stopped', $self->_stamp);
                $r->{state} = _state_of($r);
            });
        };
        push @s, @group;
    }
    return @s;
}

# A suspended VM is not running: start and stop would act on a guest that is
# only a file; the way back is resume.
sub _refuse_suspended ($rec, $vname, $op) {
    my $rv = $rec->{vms}{$vname};
    return unless ref $rv eq 'HASH' && ($rv->{state} // '') eq 'suspended';
    _fail('refused', "$op: VM $vname is suspended (its memory is saved in " . ($rv->{state_file} // 'a state file')
        . "); run resume to carry on where it left off, or destroy the workload to throw the saved state away");
}

# The guest-memory state file of a VM: /<pool>/enc/state/<vm>.save on the
# compute host's pool (vm-save creates the dataset <pool>/enc/state on first use,
# with its mountpoint set: a pool is made with mountpoint=none).
sub _state_file ($self, $in, $op) {
    _fail('refused', "$op: the compute host $in->{host} of VM $in->{name} has no storage pool of its own, so there is nowhere to keep the "
        . 'saved memory. Give the host a pool (hps-storage <host> create <pool> --disk <by-id>) or put a local disk leg of the VM on it, then run it again')
        unless $in->{has_pool};
    return "/$in->{pool}/enc/state/$in->{name}.save";
}

# suspend: per VM (consumers first, like stop), vm-save writes the guest's RAM
# to <state file> and the VM leaves libvirt (the definition stays). Nothing else
# stops: a mirror stays assembled while the host is up. The record becomes
# suspended with state_file, saved_at and size_bytes (vm-save's last line).
sub _steps_suspend ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'suspend');
    my @s;
    for my $vm (reverse $self->_ordered($def, %a)) {
        _refuse_suspended($rec, $vm->{name}, 'suspend');
        my @mem = grep { defined $_->{memory} } @{ $vm->{disks} };
        _fail('refused', "suspend: VM $vm->{name} has " . (@mem == 1 ? 'a disk' : 'disks') . ' held in memory (' . join(', ', map {"$_->{name} $_->{memory}"} @mem)
            . '): the saved state would not hold ' . (@mem == 1 ? 'it' : 'them') . ', so it would come back with ' . (@mem == 1 ? 'an empty disk' : 'empty disks')
            . ' under a machine that thinks the data is there. Stop it instead (what is on a memory disk is lost at the stop)') if @mem;
        my $in = $self->_vm_info($def, $vm);
        my $file = $self->_state_file($in, 'suspend');
        my $n = $def->{name};
        push @s, _step($in->{mac}, 'vm-save', [ $vm->{name}, '--state', $file ], after => sub ($r) {
            my ($bytes) = ($r->{stdout} // '') =~ /^VM-SAVE \S+ \S+ ([0-9]+)\s*$/m;
            $self->_rec_update($n, sub ($x) {
                my $v = $x->{vms}{ $vm->{name} };
                @$v{qw(state state_file saved_at)} = ('suspended', $file, $self->_stamp);
                $v->{size_bytes} = defined $bytes ? $bytes + 0 : undef;
                $x->{state} = _state_of($x);
            });
        });
    }
    return @s;
}

# resume: per VM (start order), what start does before vm-start (VXLAN links,
# mirror-assemble, define when the host lost the definition), then vm-restore,
# which removes the state file. A host that rebooted lost its md devices and
# libvirt definitions; the state file is on its pool and survives.
sub _steps_resume ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'resume');
    my (@s, %vx);
    for my $vm ($self->_ordered($def, %a)) {
        my $rv = $rec->{vms}{ $vm->{name} };
        _fail('refused', "resume: VM $vm->{name} is not suspended (state " . ($rv->{state} // 'unknown') . ')')
            unless ref $rv eq 'HASH' && ($rv->{state} // '') eq 'suspended';
        $self->_refuse_draining('resume', $vm->{compute}, %a);
        my $in = $self->_vm_info($def, $vm);
        my $file = $rv->{state_file} // $self->_state_file($in, 'resume');
        push @s, map { _step($in->{mac}, $_->{script}, $_->{args}) } $self->_vxlan_calls($vm, $in->{mac}, \%vx);
        for my $d (grep { $_->{mirrored} } @{ $in->{disks} }) {
            push @s, _step($in->{mac}, 'mirror-assemble', [ $d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} } ]);
        }
        push @s, $self->_define_if_missing($rec, $def, $vm, $in, 'resume');
        my ($n, $host) = ($def->{name}, $vm->{compute});
        push @s, _step($in->{mac}, 'vm-restore', [ $vm->{name}, '--state', $file ], after => sub {
            $self->_rec_update($n, sub ($x) {
                my $v = $x->{vms}{ $vm->{name} };
                @$v{qw(state last_owner resumed_at)} = ('running', $host, $self->_stamp);
                delete @$v{qw(state_file saved_at size_bytes)};
                $x->{state} = _state_of($x);
            });
            $self->_mirrors_assembled($n, $vm, $in, 'resume');
        });
    }
    return @s;
}

# resume-paused: a guest the hypervisor paused on a disk I/O error (vm_disk_error_policy
# stop), resumed once its disks can be read again. NOT resume, which restores a
# suspended guest from its state file (vm-restore). Per VM (start order) vm-resume on
# its compute host; the node script refuses (3) a guest that is not paused, one paused
# by an operator (unless --any-reason), and one whose disks are not healthy, naming why.
# With no --vm the VMs of the workload are looked at first (vm-status) and only the
# paused ones get vm-resume, so the others of a multi-VM workload do not stop the
# verb; with --vm the call is made as asked, and its refusal is the answer. A
# suspended VM and a draining host are refused as for start and resume. The
# healer does the same by itself for a guest-paused issue (HPS::GuestHeal).
sub _steps_resume_paused ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'resume-paused');
    my @s;
    $self->{notes} = [];
    my %paused;
    for my $vm ($self->_ordered($def, %a)) {
        my $vname = $vm->{name};
        _refuse_suspended($rec, $vname, 'resume-paused');
        $self->_refuse_draining('resume-paused', $vm->{compute}, %a);
        my $in = $self->_vm_info($def, $vm);
        my @args = ($vname, ($a{any_reason} ? ('--any-reason') : ()));
        if (defined $a{vm}) {
            push @s, _step($in->{mac}, 'vm-resume', \@args);
            next;
        }
        push @s, _step($in->{mac}, 'vm-status', [$vname], ok_rc => [4], seen => sub ($r) {
            my $st = ($r->{stdout} // '') =~ /^VM \Q$vname\E (.+?)\s*$/m ? $1 : '';
            $paused{$vname} = $r->{rc} == 0 && $st eq 'paused' ? 1 : 0;
            push @{ $self->{notes} }, "VM $vname is " . ($r->{rc} == 0 ? $st : 'not defined') . ", not paused: not resumed"
                unless $paused{$vname};
        });
        push @s, _step($in->{mac}, 'vm-resume', \@args, when => sub { $paused{$vname} },
            only => "only if vm-status reports $vname paused");
    }
    return @s;
}

sub _steps_status ($self, $def, %a) {
    $self->_need_record($def->{name}, 'status');
    my @s;
    for my $vm ($self->_ordered($def, %a)) {
        my $in = $self->_vm_info($def, $vm);
        push @s, _step($in->{mac}, 'vm-status', [ $vm->{name} ], soft => 1, vm => $vm->{name}),
            map { _step($in->{mac}, 'mirror-status', [ $_->{mirror} ], soft => 1, vm => $vm->{name}, mirror => $_->{mirror}) }
            grep { $_->{mirrored} } @{ $in->{disks} };
    }
    return @s;
}

# console: vm-console-log <vm> [--lines N] on each VM's compute host (read-only;
# the guest's serial console log, where a probe prints its line). A VM whose
# host has no log for it (exit 4) does not stop the others.
sub _steps_console ($self, $def, %a) {
    $self->_need_record($def->{name}, 'console');
    if (defined $a{lines}) {
        _fail('usage', '--lines must be 1-10000') unless $a{lines} =~ /^[0-9]+\z/ && $a{lines} >= 1 && $a{lines} <= 10000;
    }
    return map {
        my $in = $self->_vm_info($def, $_);
        _step($in->{mac}, 'vm-console-log', [ $_->{name}, (defined $a{lines} ? ('--lines', $a{lines} + 0) : ()) ],
            soft => 1, vm => $_->{name})
    } $self->_ordered($def, %a);
}

# The MACs vm-define reports ("VM <vm> defined mac=<mac>", one line per NIC),
# kept in the workload record so the operator can find the node.
sub _record_macs ($self, $name, $vm, $r) {
    my @macs = ($r->{stdout} // '') =~ /^VM \S+ defined mac=([0-9a-f]{2}(?::[0-9a-f]{2}){5})\s*$/mg;
    $self->_rec_update($name, sub ($rec) { $rec->{vms}{$vm}{macs} = [@macs] });
    return;
}

sub _need_record ($self, $name, $op) {
    my $rec = $self->record($name) // do {
        # destroy of a name that has a stored definition and no machine (after drop-disk, say): the definition is what remains, and
        # forget removes it
        my $p = eval { $self->definition_path($name) };
        my $hint = $op eq 'destroy' && defined $p && (-e $p || -l $p) ? "; its stored definition remains: remove it with hps-workload forget $name" : '';
        _fail('notfound', "workload '$name' has not been created (no registry record)$hint");
    };
    _fail('refused', "workload '$name' is not fully created (state $rec->{state}); finish it with create --resume, or remove it with destroy" . _create_failed_text($rec))
        if $rec->{state} eq 'creating' && $op ne 'status' && $op ne 'destroy' && $op ne 'console';
    _fail('refused', "workload '$name' is partly destroyed (iSCSI legs pending: "
        . join(', ', map {"$_->{iqn} on $_->{host}"} @{ $rec->{destroy_pending} }) . '); finish it with destroy')
        if $rec->{destroy_pending} && $op ne 'status' && $op ne 'destroy' && $op ne 'console';
    # A move (HPS::Workload::Move) that stopped part way left its mark: the guest is not startable on either host until
    # move is run again (to the same host, or back to the one it came from). status, console and destroy still work.
    if (ref $rec->{move_pending} eq 'HASH' && $op ne 'status' && $op ne 'destroy' && $op ne 'console') {
        my $m = $rec->{move_pending};
        _fail('refused', "workload '$name' is part way through a move from $m->{from} to $m->{to}; finish it with hps-workload move $name --to $m->{to}, "
            . "or put it back with hps-workload move $name --to $m->{from}");
    }
    # A migration (HPS::Workload::Migrate) that stopped part way: the guests are saved on a scratch volume, or stopped on one host and
    # not yet on the other. Nothing may start, stop or destroy them meanwhile (a destroy would leave the scratch volume and its exports).
    # A rename (HPS::Workload::Rename) that stopped part way: the old record is the workload (marked rename_pending) and the new one, marked renamed_from.pending,
    # waits. Nothing but status and console runs on either until the rename is finished (run again) or put back (the names the other way round).
    if (ref $rec->{rename_pending} eq 'HASH' && $op ne 'status' && $op ne 'console') {
        my $m = $rec->{rename_pending};
        _fail('refused', "workload '$name' is part way through being renamed to '$m->{to}'; finish it with hps-workload rename $name $m->{to}, or put it back with hps-workload rename $m->{to} $name");
    }
    if (ref $rec->{renamed_from} eq 'HASH' && $rec->{renamed_from}{pending} && $op ne 'status' && $op ne 'console') {
        _fail('refused', "workload '$name' is the new name of '$rec->{renamed_from}{workload}', whose rename did not finish; finish it with hps-workload rename $rec->{renamed_from}{workload} $name, or put it back with hps-workload rename $name $rec->{renamed_from}{workload}");
    }
    # A put-back (HPS::Workload::Snapshot) that stopped part way: some legs of the disk are rolled back and some are not. Nothing but status, console
    # and destroy runs until the same put-back is run again.
    if (ref $rec->{putback_pending} eq 'HASH' && $op !~ /\A(?:status|destroy|console)\z/) {
        my $m = $rec->{putback_pending};
        _fail('refused', "workload '$name' is part way through a put-back of $m->{vm}/$m->{disk} to snapshot '$m->{snapshot}'; finish it with hps-workload put-back $name $m->{vm} $m->{disk} $m->{snapshot}"
            . ($m->{destroy_later} ? ' --destroy-later' : ''));
    }
    if (ref $rec->{migrate_pending} eq 'HASH' && $op ne 'status' && $op ne 'console') {
        my $m = $rec->{migrate_pending};
        _fail('refused', "workload '$name' is part way through a migration from $m->{from} to $m->{to} (phase $m->{phase}); finish it with hps-workload migrate $name, "
            . "or put it back with hps-workload migrate $name --to $m->{from}");
    }
    # An edit of the networks (HPS::Workload::Edit) that stopped part way marked the record: the guest is not described by the record
    # until define --replace is run again with the same definition (or the one it had).
    if (ref $rec->{nets_pending} eq 'HASH' && $op !~ /\A(?:status|destroy|console|stop)\z/) {
        _fail('refused', "workload '$name' is part way through a change of networks (VM $rec->{nets_pending}{vm}); finish it by running the same hps-workload define --replace again, "
            . 'or put the old networks back in the definition and define --replace that');
    }
    # An edit that adds disks (HPS::Workload::Edit) that stopped part way marked the record: the volumes of the new disks may be part made and the guest
    # does not have them. Started as it is, the guest would run without them, so nothing starts, moves or migrates meanwhile.
    if (ref $rec->{disks_pending} eq 'HASH' && $op !~ /\A(?:status|destroy|console|stop)\z/) {
        _fail('refused', "workload '$name' is part way through adding disks (" . join(', ', map { my $v = $_; map { "$v/$_->{disk}" } @{ $rec->{disks_pending}{vms}{$v} } } sort keys %{ $rec->{disks_pending}{vms} })
            . '); finish it by running the same hps-workload define --replace again, or back it out with a define --replace without those disks');
    }
    return $rec;
}

# The iSCSI legs of a VM's disks that destroy removes: the recorded ones (create wrote
# host, iqn and the leg's zvol into the record), else those of the definition, the zvol
# then taken from the storage host's export list. [{vm, disk, host, iqn, dataset}]
sub _remote_legs ($self, $rec, $vm, $def, $skip = {}) {
    my $rv = $rec->{vms}{ $vm->{name} };
    my @out;
    for my $d (@{ $vm->{disks} }) {
        next if $skip->{ $d->{name} };    # a kept disk: its legs stay
        my $recd = ref $rv eq 'HASH' && ref $rv->{disks} eq 'HASH' ? $rv->{disks}{ $d->{name} } : undef;
        my @legs = ref $recd eq 'HASH' && ref $recd->{remote} eq 'ARRAY' ? @{ $recd->{remote} }
            : map { +{ host => $_->{host}, iqn => $_->{iqn}, dataset => ($_->{managed} ? $self->_managed_dataset($def, $vm, $d, $_) : undef),
                ($_->{managed} ? (managed => 1) : ()) } } grep { defined $_->{iqn} } @{ $d->{legs} };
        for my $l (@legs) {
            my $ds = $l->{dataset};
            if (!defined $ds) {
                my $st = eval { $self->_st($l->{host}) };
                ($ds) = map { $_->{zvol} } grep { $_->{iqn} eq $l->{iqn} } (eval { $st->exports }) if $st;
            }
            push @out, { vm => $vm->{name}, disk => $d->{name}, host => $l->{host}, iqn => $l->{iqn}, dataset => $ds,
                ($l->{managed} ? (managed => 1) : ()) };
        }
    }
    return @out;
}

# The steps removing one iSCSI leg on its storage host: iscsi-unexport of the iqn, then
# storage-zvol-destroy of the leg's zvol (both through HPS::Storage). A host that is not
# in the registry is not ours (an external NAS): its export and zvol are left alone, with
# a note. Each step carries `leg` (an id) so run() can record a failure as pending.
sub _leg_steps ($self, $l, $notes, %only) {
    my $st = eval { $self->_st($l->{host}) };
    unless ($st) {
        push @$notes, "iSCSI leg $l->{iqn}: host '$l->{host}' is not in the registry; its export and zvol are left alone";
        return;
    }
    my $mac = $st->mac;
    my $id = "$l->{iqn} on $l->{host}";
    # only: a managed leg of a create that stopped part way; export => 0 or zvol => 0 leaves that step out, as it was never made.
    my @s;
    @s = (_step($mac, 'iscsi-unexport', [ $l->{iqn} ], leg => $id, leg_info => $l,
        storage => [ 'unexport', iqn => $l->{iqn} ])) if $only{export} // 1;
    if (defined $l->{dataset} && ($only{zvol} // 1)) {
        push @s, _step($mac, 'storage-zvol-destroy', [ $l->{dataset} ], leg => $id, leg_info => $l,
            storage => [ 'zvol-destroy', dataset => $l->{dataset} ]);
    }
    elsif (!defined $l->{dataset}) {
        push @$notes, "iSCSI leg $l->{iqn} on $l->{host}: no zvol is recorded or exported for it; only the export is removed";
    }
    return @s;
}

# The zvols of the local legs go through HPS::Storage (its zvol-destroy refusals hold).
# The iSCSI legs (each on its storage host: iscsi-unexport, then storage-zvol-destroy)
# follow; a leg that cannot be removed (its host down) is recorded as pending.
# _snapshot_steps_destroy($name, \@entries, \@notes, $verb, $with): the snapshots a verb that removes disks would destroy (HPS::Workload::Snapshot). Without
# $with the verb is refused, naming each one; with it, a storage-zvol-snapshot destroy per leg comes first (a zvol with snapshots cannot be destroyed, and
# a remote leg is unexported before its zvol), and the records go once the last is destroyed.
sub _snapshot_steps_destroy ($self, $name, $entries, $notes, $verb, $with) {
    return unless @$entries;
    my $list = join(', ', map { "$_->{vm}/$_->{disk}\@$_->{name}" } @$entries);
    _fail('refused', "$verb of '$name' would destroy " . (@$entries == 1 ? 'a snapshot' : 'snapshots') . " ($list): a snapshot goes with its disk and cannot be got back. "
        . "Delete them first (snapshot-delete $name <vm> <disk> <snapshot>), or say so: $verb $name " . ($verb eq 'drop-disk' ? '<vm> <disk> ' : '') . '--with-snapshots. Nothing was changed')
        unless $with;
    my @s;
    for my $e (@$entries) {
        for my $l (@{ $e->{legs} }) {
            my $mac = eval { $self->_mac($l->{host}) };
            unless (defined $mac) { push @$notes, "snapshot $e->{name} of $e->{vm}/$e->{disk}: host '$l->{host}' is not in the registry; its snapshot is left where it is"; next }
            push @s, _step($mac, 'storage-zvol-snapshot', [ 'destroy', $l->{dataset}, $e->{name} ]);
        }
    }
    my @gone = map { [ $_->{vm}, $_->{disk}, $_->{name} ] } @$entries;
    if (@s) { $s[-1]{after} = sub ($r = undef) { HPS::Workload::Snapshot::_drop($self, $name, @$_) for @gone } }
    else { HPS::Workload::Snapshot::_drop($self, $name, @$_) for @gone }
    push @$notes, "the " . (@$entries == 1 ? 'snapshot' : 'snapshots') . " $list " . (@$entries == 1 ? 'is' : 'are') . ' destroyed with the disk (--with-snapshots)';
    return @s;
}

sub _steps_destroy ($self, $def, %a) {
    # IPS-63 G3: --forget of a workload with no machine and a kept disk is refused as every other forget path is, naming the disks and drop-disk.
    if ($a{forget} && !$self->record($def->{name}) && (my @kd = $self->kept_disks($def->{name}))) {
        _fail('refused', "workload '$def->{name}' has no machine, but keeps " . (@kd == 1 ? 'a disk' : 'disks') . ' (' . join(', ', map { "$_->{vm}/$_->{disk}" } @kd)
            . '): --forget would remove the definition and leave volumes nothing names. Remove each kept disk with hps-workload drop-disk '
            . "$def->{name} <vm> <disk>, then forget it");
    }
    $self->_need_record($def->{name}, 'destroy');
    my $rec = $self->record($def->{name});
    my $wname = $def->{name};
    @$self{qw(kept_out kept_new)} = ([], []);
    my %kept = map { ("$_->{vm}/$_->{disk}" => $_) } $self->kept_disks($wname);
    if ($a{forget}) {
        my @k = sort keys %kept;
        if (!@k && $rec->{state} ne 'creating') {    # a machine made before the record: destroy would keep these, so the refusal stands for them too
            @k = map { my $v = $_; map { "$v->{name}/$_->{name}" } grep { $_->{keep} } @{ $v->{disks} } } @{ $def->{vms} };
        }
        _fail('refused', "workload '$wname' keeps " . (@k == 1 ? 'a disk' : 'disks') . ' (' . join(', ', @k) . '): destroy --forget would remove the definition '
            . 'and leave volumes nothing names. Destroy the workload without --forget, then remove each kept disk with hps-workload drop-disk '
            . "$wname <vm> <disk>, then forget it") if @k;
    }
    if ($rec->{destroy_pending}) {
        # A later destroy of a partly destroyed workload: only the pending legs.
        my @n = ('only the iSCSI legs still pending from the earlier destroy are removed');
        my @p = map { $self->_leg_steps($_, \@n) } @{ $rec->{destroy_pending} };
        $self->{notes} = \@n;
        return @p;
    }
    # An unfinished create: only what it attempted exists (finished steps plus the
    # one that was running when it stopped); the rest is skipped with a note.
    my $partial = $rec->{state} eq 'creating';
    my %tried = map { $_ => 1 } @{ $rec->{done} // [] }, (defined $rec->{attempting} ? $rec->{attempting} : ());
    my @notes;
    my $want = sub ($key, $what) {
        return 1 if !$partial || $tried{$key};
        push @notes, "skipped $what: never created (the create stopped before it)";
        return 0;
    };
    my (@s, @zvols, @legs, @snap_go);
    $self->{snap_kept} = [];
    for my $vm (reverse $self->_ordered($def)) {
        my $in = $self->_vm_info($def, $vm);
        # The kept disks of the machine (docs/WORKLOADS.md "A disk that outlives its machine"): a disk with volumes on record stays whole; a
        # kept disk without a record is kept too when the machine was complete (the record is made from the definition), and removed like any
        # disk when its create never finished it.
        my %keepd;
        for my $d (grep { $_->{keep} } @{ $in->{disks} }) {
            my $key = "$vm->{name}/$d->{name}";
            my $e = $kept{$key};
            unless ($e) {
                next if $partial;
                my $vd = (grep { $_->{name} eq $d->{name} } @{ $vm->{disks} })[0];
                $e = $self->_kept_entry($def, $vm, $vd, $d);
                push @{ $self->{kept_new} }, $e;
            }
            $keepd{ $d->{name} } = $e;
            push @{ $self->{kept_out} }, { vm => $vm->{name}, disk => $d->{name}, size => (defined $e->{grown_to} ? $e->{grown_to} : $e->{size}),
                legs => [ map { _leg_text($_) } @{ $e->{legs} } ] };
            push @notes, "kept disk $key: " . (defined $e->{grown_to} ? $e->{grown_to} : $e->{size}) . ' on ' . join(' and ', map { _leg_text($_) } @{ $e->{legs} })
                . ' stays, its volumes, exports and mirror legs untouched (counted against the allocation and the pools as before); '
                . "it is removed by hps-workload drop-disk $wname $vm->{name} $d->{name}";
        }
        push @legs, $self->_remote_legs($rec, $vm, $def, \%keepd);
        # Snapshots (HPS::Workload::Snapshot): those of a kept disk stay with it; those of a disk that goes are destroyed only when told to.
        for my $e (HPS::Workload::Snapshot::entries($self, $wname, vm => $vm->{name})) {
            if ($keepd{ $e->{disk} }) { push @{ $self->{snap_kept} }, $e; next }
            push @snap_go, $e unless $partial;
        }
        if ($want->("define:$vm->{name}", "vm-stop and vm-undefine of $vm->{name}")) {
            # destroy throws the guest away: after vm-stop's graceful wait it is
            # forced off (a guest that ignores ACPI blocked destroy for good).
            push @s, _step($in->{mac}, 'vm-stop', [ $vm->{name}, '--force' ], ok_rc => [4]),
                _step($in->{mac}, 'vm-undefine', [ $vm->{name} ]);
        }
        my $rv = $rec->{vms}{ $vm->{name} };
        push @s, _step($in->{mac}, 'vm-save', [ $vm->{name}, '--state', $rv->{state_file}, '--discard' ])
            if ref $rv eq 'HASH' && ($rv->{state} // '') eq 'suspended' && defined $rv->{state_file};
        push @s, map { _step($in->{mac}, 'mirror-stop', [ $_->{mirror} ]) }
            grep { $_->{mirrored} && $want->("mirror:$_->{mirror}", "mirror-stop of $_->{mirror}") } @{ $in->{disks} };
        push @zvols, map { [ $in->{mac}, $_->{dataset} ] }
            grep { defined $_->{dataset} && !$keepd{ $_->{name} } && $want->("zvol:$_->{dataset}", "zvol destroy of $_->{dataset}") } @{ $in->{disks} };
    }
    push @notes, map { "snapshot $_->{vm}/$_->{disk}\@$_->{name} stays with the kept disk (counted against the allocation as before); it is destroyed with the disk by drop-disk --with-snapshots, or by snapshot-delete" } @{ $self->{snap_kept} };
    push @s, $self->_snapshot_steps_destroy($wname, \@snap_go, \@notes, 'destroy', $a{with_snapshots});
    for my $z (@zvols) {
        my ($mac, $ds) = @$z;
        push @s, _step($mac, 'storage-zvol-destroy', [$ds], key => "zvol:$ds",
            storage => [ 'zvol-destroy', dataset => $ds ]);
    }
    push @s, map {
        my $l = $_;
        $self->_leg_steps($l, \@notes, $l->{managed} && $partial
            ? (export => ($tried{"rexport:$l->{iqn}"} ? 1 : 0), zvol => ($tried{"rzvol:$l->{host}:" . ($l->{dataset} // '')} ? 1 : 0)) : ())
    } @legs;
    $self->{notes} = \@notes;
    return @s;
}

# grow-disk <name> <vm> <disk> <size>: one disk of one VM to a new size, never smaller (docs/WORKLOADS.md "grow-disk").
#
# A disk of one local volume: storage-zvol-grow on the compute host, then vm-disk-resize.
# A mirrored disk, machine running: each leg's volume grows on its own host (the local one on the compute host, a remote one on its
# storage host), each remote LUN is checked to present the new size (iscsi-lun-size) and rescanned by the initiator (leg-rescan), md is
# grown once BOTH legs are bigger (mirror-grow), then the guest's disk is resized (vm-disk-resize). Machine stopped: the same, with
# mirror-assemble before and mirror-stop after, so the array is grown here and now and nothing is left for a later assemble to do
# (mirror-assemble refuses a diverged mirror and never forces, and mirror-grow refuses a mirror that is not whole, so the offline path
# is as safe as a start; it needs the compute host, which a stopped machine still has).
#
# Before anything changes, read-only looks (preflight steps, run does them first and refuses on the first that finds a reason): the VM is
# in the state the record says; the node scripts the grow needs are on the hosts (a node on an older image is named, with how to refresh
# it); each leg's volume is exported and not already bigger than the size asked (never a shrink); the mirror is whole and not resyncing;
# the tenant's allocation and every pool the legs sit on hold the growth (every leg counted).
#
# Order and what is recorded when: the volumes grow first (one leg grown and the other not is a legal resting state: md keeps the smaller
# size), then the initiator, then md. The record of the machine (disks.<disk>.grown_to, which capacity counts) and the record of what
# is kept (grown_to) are written only after mirror-grow said the array has the size, never before; a kept disk carries growing_to from
# before the first volume grows until then, so create can attach the volumes of a grow that stopped between its legs.
sub _steps_grow_disk ($self, $def, %a) {
    my $rec = $self->_need_record($def->{name}, 'grow-disk');
    _fail('usage', 'grow-disk needs a VM, a disk and a new size') unless defined $a{vm} && defined $a{disk} && defined $a{size};
    _fail('usage', "size '$a{size}' is not like 64G (M, G or T)") unless $a{size} =~ $SIZE_RE;
    my ($vm) = $self->_ordered($def, vm => $a{vm});
    my $in = $self->_vm_info($def, $vm);
    my ($d) = grep { $_->{name} eq $a{disk} } @{ $in->{disks} };
    _fail('notfound', "VM '$vm->{name}' of workload '$def->{name}' has no disk '$a{disk}'") unless $d;
    _fail('refused', "disk '$d->{name}' is a whole disk of the host ($d->{host_disk}): it has no size HPS can change, so grow-disk does not apply")
        if defined $d->{host_disk};
    _fail('refused', "disk '$d->{name}' is held in memory ($d->{memory}): its size is the memory it takes from the host and is set in the definition, so grow-disk does not apply; "
        . 'it is empty at every start, so change memory in the definition (destroy and define again) to give the machine a bigger one')
        if defined $d->{memory};
    my $vd = (grep { $_->{name} eq $d->{name} } @{ $vm->{disks} })[0];
    my ($wl, $vmn, $dn, $to) = ($def->{name}, $vm->{name}, $d->{name}, $a{size});
    my $mirrored = $d->{mirrored} ? 1 : 0;

    # the size it has now (the definition's, or the one an earlier grow-disk made it) and never a shrink
    my $over = HPS::Capacity::grown_overlay($self, $wl);
    my ($now_mib, $now_text) = (HPS::Capacity::size_mib($vd->{size}), $vd->{size});
    my $gm = $over->{"$vmn/$dn"};
    ($now_mib, $now_text) = ($gm, _mib_text($gm)) if defined $gm && $gm > $now_mib;
    my $want_mib = HPS::Capacity::size_mib($to);
    _fail('refused', "disk '$dn' of VM '$vmn' is $now_text: grow-disk never shrinks a disk, and $to is smaller (the same size is accepted, it finishes a grow that stopped)")
        if $want_mib < $now_mib;
    my $delta = $want_mib > $now_mib ? $want_mib - $now_mib : 0;

    # the legs: where each volume is and who grows it
    my @leg;
    if ($mirrored) {
        for my $li (0 .. $#{ $vd->{legs} }) {
            my $l = $vd->{legs}[$li];
            if (exists $l->{pool}) {
                push @leg, { local => 1, mac => $in->{mac}, ds => $d->{dataset}, st => $self->_st($vm->{compute}), spec => $d->{specs}[$li], pool => $l->{pool} };
                next;
            }
            my $ds = $l->{managed} ? $self->_managed_dataset($def, $vm, $vd, $l) : $self->_export_zvol($l->{host}, $l->{iqn});
            _fail('refused', "leg $l->{iqn} of disk '$dn' is not a volume HPS made or can find ($l->{host} exports no zvol for it): grow-disk grows the volumes HPS made, "
                . 'so grow that LUN where it is and the mirror with it by hand (mirror-grow on the compute host); nothing was changed')
                unless defined $ds;
            my $st = eval { $self->_st($l->{host}) }
                or _fail('refused', "leg host '$l->{host}' of disk '$dn' is not in the registry: grow-disk cannot grow its volume; nothing was changed");
            push @leg, { local => 0, mac => $st->mac, ds => $ds, st => $st, spec => $d->{specs}[$li], iqn => $l->{iqn}, host => $l->{host}, pool => (split m{/}, $ds)[0] };
        }
    }
    else {
        push @leg, { local => 1, mac => $in->{mac}, ds => $d->{dataset}, st => $self->_st($vm->{compute}), pool => (split m{/}, $d->{dataset})[0] };
    }

    # the capacity: the tenant's allocation and the pools, every leg counted, before anything changes
    my @notes = HPS::Capacity::guard_grow($self, $wl, $def->{tenant}, $delta * @leg);
    my @pre;
    my $committed = $delta ? HPS::Capacity::pool_committed($self, HPS::Capacity::definitions($self)) : {};
    my %pool_delta;
    $pool_delta{"$_->{mac}/$_->{pool}"} += $delta for @leg;

    # the state the machine is in (the record says; the node confirms before anything changes)
    my $state = $rec->{vms}{$vmn}{state} // '';
    my $online = $state eq 'running' ? 1 : 0;
    if ($mirrored) {
        _fail('refused', "VM '$vmn' is $state: grow-disk grows a mirrored disk of a machine that is running or stopped" . ($state eq 'suspended'
            ? ' (resume it first: its saved memory expects the disk it had)' : ''))
            unless $online || $state eq 'stopped' || $state eq 'defined';
        push @pre, $self->_grow_look($in->{mac}, 'vm-status', [$vmn], pass => [4], ok => sub ($r, $host) {
            my ($s) = ($r->{stdout} // '') =~ /^VM \Q$vmn\E (.+?)\s*$/m;
            if ($online) {
                _fail('refused', "VM '$vmn' is " . ($r->{rc} == 4 ? 'not defined' : defined $s ? $s : 'in no state the node reports') . " on $host, but the record says it runs: "
                    . 'grow-disk grows a running machine\'s mirror online; start it (or correct the record) and run it again; nothing was changed') unless ($s // '') eq 'running';
            }
            else {
                _fail('refused', "VM '$vmn' is $s on $host, but the record says it is stopped: stop it first (a mirror is grown assembled by one user); nothing was changed")
                    if $r->{rc} != 4 && defined $s && $s ne 'shut off';
            }
        });
    }

    # the node scripts the grow needs are there (and new enough), and the legs are as they should be
    my $cstop = sub { eval { $self->{runner}->call(mac => $in->{mac}, script => 'mirror-stop', args => [ $d->{mirror} ], input => undef) }; return };
    my @cargs = $mirrored ? ($d->{mirror}, map { ('--leg', $_) } @{ $d->{specs} }) : ();
    my $bytes = $want_mib * 1048576;
    if ($mirrored) {
        push @pre, $online
            ? $self->_grow_look($in->{mac}, 'mirror-grow', [ @cargs, '--size', $to, '--check' ])
            : $self->_grow_look($in->{mac}, 'mirror-grow', ['--probe']);
        push @pre, $self->_grow_look($in->{mac}, 'leg-rescan', ['--probe']) if grep { !$_->{local} } @leg;
        push @pre, $self->_grow_look($in->{mac}, 'vm-disk-resize', ['--probe'], old_rc => 2) if $online;
    }
    for my $l (@leg) {
        if ($l->{local}) {
            next unless $mirrored;    # one volume: the node's storage-zvol-grow refuses a shrink before it changes anything
            push @pre, $self->_grow_look($l->{mac}, 'storage-zvol-list', [ $l->{pool} ], ok => sub ($r, $host) {
                my ($sz) = ($r->{stdout} // '') =~ /^\Q$l->{ds}\E (\S+)\s*$/m;
                _fail('refused', "volume $l->{ds} is not listed by $host: the disk has no volume there; nothing was changed") unless defined $sz;
                my ($mib, $tol) = _zfs_size($sz);
                _fail('refused', "volume $l->{ds} on $host is $sz, bigger than $to: grow-disk never shrinks (nothing was changed)") if defined $mib && $mib > $want_mib + $tol;
            });
            next;
        }
        push @pre, $self->_grow_look($l->{mac}, 'iscsi-lun-size', [ $l->{ds}, '--iqn', $l->{iqn} ], ok => sub ($r, $host) {
            my ($vol) = ($r->{stdout} // '') =~ /\bvolsize=(\d+)\b/;
            _fail('refused', "iscsi-lun-size on $host did not say the size of $l->{ds}; nothing was changed") unless defined $vol;
            _fail('refused', "volume $l->{ds} on $host is $vol bytes, bigger than $to: grow-disk never shrinks (nothing was changed)") if $vol > $bytes;
        });
    }
    if ($delta) {
        for my $k (sort keys %pool_delta) {
            my ($mac, $pool) = split m{/}, $k, 2;
            my $c = $committed->{$k} // 0;
            push @pre, $self->_grow_look($mac, 'storage-pool-inspect', [ $pool, '--already-imported' ], ok => sub ($r, $host) {
                my ($v) = ($r->{stdout} // '') =~ /^\Q$pool\E\tsize\t(\S+)\t/m;
                my $size = HPS::Capacity::pool_mib($v);
                _fail('refused', "the size of pool $pool on $host could not be read, so what the grow needs cannot be checked; nothing was changed") unless defined $size;
                _fail('refused', "pool $pool on $host: the stored definitions commit $c MiB of its $size MiB, and the grow needs $pool_delta{$k} MiB more; nothing was changed")
                    if $c + $pool_delta{$k} > $size;
            });
        }
    }

    # the steps
    require HPS::Workload::Snapshot;
    my @snaps = HPS::Workload::Snapshot::entries($self, $wl, vm => $vmn, disk => $dn);
    push @notes, "the " . (@snaps == 1 ? 'snapshot' : 'snapshots') . ' of this disk (' . join(', ', map { $_->{name} } @snaps) . ') stay; they were taken at the smaller size, so a put-back to '
        . (@snaps == 1 ? 'it is' : 'them is') . ' refused once the disk is bigger' if @snaps;
    $self->{notes} = [ @notes, $d->{keep}
        ? "the definition still says $d->{size} for $vmn/$dn; the record of the kept disk now says $to once the grow is done, which create accepts as well as $d->{size} when the disk is attached again"
        : "the definition still says $d->{size} for $vmn/$dn; a later create (after destroy) makes it at that size" ];
    my $done = sub ($r = undef) {
        $self->_rec_update($wl, sub ($x) { $x->{vms}{$vmn}{disks}{$dn}{grown_to} = $to });
        $self->_kept_update($wl, $vmn, $dn, sub ($e) { $e->{grown_to} = $to; delete $e->{growing_to} }) if $d->{keep};
        return;
    };
    # What a node reports is what is recorded: a size is written only when the node says the array (or the guest's disk) is AT it. The
    # array is at the size when its used size is within md's own metadata and bitmap (SLACK_KIB, as mirror-grow counts it) of the size asked.
    my $slack_kib = 131072;
    my $array_at = sub ($r) {
        my ($used) = ($r->{stdout} // '') =~ /^MIRROR-GROW \S+ used_kib=(\d+)\b/m;
        return if defined $used && $used + $slack_kib >= $want_mib * 1024;
        $cstop->() unless $online;
        my ($grown) = ($r->{stdout} // '') =~ /\bgrown=(\w+)/;
        _fail('failed', "mirror-grow $d->{mirror}: " . (defined $used
            ? "the array uses $used KiB, not the $to asked (grown=" . ($grown // '?') . ')'
            : 'the node did not report the size of the array (a node on an older bundle: hps-node bundle-refresh)')
            . "; the size is not recorded (" . ($d->{keep} ? 'the kept disk stays at growing_to ' . $to . ', ' : '') . "the record of $vmn/$dn is unchanged): run grow-disk $wl $vmn $dn $to again to finish it");
    };
    my $guest_at = sub ($r) {
        my ($got) = ($r->{stdout} // '') =~ /^VM-DISK \S+ \S+ source=\S+ bytes=(\d+)\b/m;
        return if defined $got && $got + $slack_kib * 1024 >= $bytes;
        _fail('failed', "vm-disk-resize $vmn: " . (defined $got ? "the guest's disk is $got bytes, not the $to asked" : 'the node did not report the size of the guest\'s disk')
            . "; the size is not recorded: run grow-disk $wl $vmn $dn $to again to finish it");
    };
    unless ($mirrored) {
        my $shown = $leg[0]{st}->plan('zvol-grow', dataset => $d->{dataset}, size => $to)->[0];
        return (@pre,
            _step($in->{mac}, $shown->{script}, $shown->{args}, storage => [ 'zvol-grow', dataset => $d->{dataset}, size => $to ],
                # the record of the machine and, for a kept disk, of what is kept follow the volume, so a later create attaches it at the size it has
                after => $done),
            _step($in->{mac}, 'vm-disk-resize', [ $vmn, $d->{device} ]));    # no array here: as before (the mirrored path reads the guest back)
    }
    push @{ $self->{notes} }, "the new region of $d->{mirror} is resynced by md in the background (mirror-status says resyncing while it runs): both legs stay in the array and no issue is opened for it";
    my @s;
    my %undo = $online ? () : (undo => $cstop);
    unless ($online) {
        push @s, _step($in->{mac}, 'mirror-assemble', [@cargs]);
        push @s, _step($in->{mac}, 'mirror-grow', [ @cargs, '--size', $to, '--check' ], %undo);
    }
    my $first = 1;
    for my $l (@leg) {
        my $z = $l->{st}->plan('zvol-grow', dataset => $l->{ds}, size => $to)->[0];
        push @s, _step($l->{mac}, $z->{script}, $z->{args}, storage => [ 'zvol-grow', dataset => $l->{ds}, size => $to ], %undo,
            ($first && $d->{keep} ? (before => sub { $self->_kept_update($wl, $vmn, $dn, sub ($e) { $e->{growing_to} = $to }) }) : ()));
        $first = 0;
    }
    for my $l (grep { !$_->{local} } @leg) {
        push @s, _step($l->{mac}, 'iscsi-lun-size', [ $l->{ds}, '--iqn', $l->{iqn}, '--size', $to ], %undo);
    }
    for my $l (grep { !$_->{local} } @leg) {
        push @s, _step($in->{mac}, 'leg-rescan', [ $l->{spec}, '--size', $to ], %undo);
    }
    # Stopped: the array at the size is the record (the guest sees it at its next start). Running: the record follows the guest's disk, read
    # back from vm-disk-resize, so a run that stops after md grew is finished by the next one.
    push @s, _step($in->{mac}, 'mirror-grow', [ @cargs, '--size', $to ], %undo, after => sub ($r) { $array_at->($r); $done->($r) unless $online });
    push @s, $online ? _step($in->{mac}, 'vm-disk-resize', [ $vmn, $d->{device} ], after => sub ($r) { $guest_at->($r); $done->($r) }) : _step($in->{mac}, 'mirror-stop', [ $d->{mirror} ]);
    return (@pre, @s);
}

# _grow_look($mac, $script, \@args, %o): a read-only step of grow-disk that run does before anything changes (preflight). A node that does
# not have the script (or, old_rc, answers a script it has in an older form with that exit) is named with how to refresh it; exit 3 is the
# script's own refusal, its reason shown; pass => [rc...] are exits the check below reads; ok => CODE->($r, $host) judges the answer.
sub _grow_look ($self, $mac, $script, $args, %o) {
    my $host = $self->_host_name($mac);
    return _step($mac, $script, $args, preflight => 1, check => sub ($r) {
        if (_script_absent($r) || (defined $o{old_rc} && $r->{rc} == $o{old_rc})) {
            _fail('refused', "host $host does not have the node script $script in the form this release needs (its image is older): refresh its bundle first "
                . "(hps-node bundle-refresh $host, or hps-run $host bundle-refresh as root on the IPS), then run grow-disk again; nothing was changed");
        }
        unless (grep { $r->{rc} == $_ } 0, @{ $o{pass} // [] }) {
            my $last = _last_line($r->{stderr});
            _fail($r->{rc} == 3 ? 'refused' : 'failed', "$script on $host" . ($r->{rc} == 3 ? '' : " exited $r->{rc}") . ": $last; nothing was changed");
        }
        $o{ok}->($r, $host) if $o{ok};
        return;
    });
}

# A node's answer for a script it does not have (the ctrl-exec reply for an action its allowlist does not list; as HPS::Node reads it).
sub _script_absent ($r) { return HPS::NodeAnswer::script_absent($r) }

# The last line of a node script's stderr, without its "[script] refused: " lead.
sub _last_line ($text) {
    my ($l) = reverse grep { length } split /\n/, ($text // '');
    return '(no reason given)' unless defined $l;
    $l =~ s/^\[[^\]]+\]\s*(?:refused:\s*)?//;
    return $l;
}

sub _host_name ($self, $mac) {
    my $reg = $self->{registry};
    return $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $mac;
}

# _mib_text($mib): 3072 as 3G (the largest unit that is whole).
sub _mib_text ($mib) {
    return $mib % 1048576 == 0 ? ($mib / 1048576) . 'T' : $mib % 1024 == 0 ? ($mib / 1024) . 'G' : "${mib}M";
}

# drop-disk <name> <vm> <disk>: remove a kept disk that has no machine: its volumes, exports and legs, by the node calls destroy uses for any
# disk (iscsi-unexport and storage-zvol-destroy through HPS::Storage, so its refusals hold). Refused while the workload has a record (the
# machine exists: destroy it first). Each leg is dropped from the record of what is kept once its own calls have worked, so a run that
# stopped at a storage host that was down is finished by running it again; the last leg takes the record with it. The definition is not
# read: the record of what is kept says what there is.
sub _steps_drop_disk ($self, $name, %a) {
    _fail('usage', 'drop-disk needs a VM and a disk') unless defined $a{vm} && defined $a{disk};
    my $rec = $self->record($name);
    _fail('refused', "workload '$name' exists (state $rec->{state}): drop-disk removes a kept disk only when the machine does not exist; "
        . "destroy $name first (a plain destroy leaves the kept disk), then drop-disk")
        if $rec;
    my @all = $self->kept_disks($name);
    my ($e) = grep { $_->{vm} eq $a{vm} && $_->{disk} eq $a{disk} } @all;
    _fail('notfound', "workload '$name' has no kept disk '$a{disk}' of VM '$a{vm}'" . (@all ? ' (kept: ' . join(', ', map { "$_->{vm}/$_->{disk}" } @all) . ')' : ' (it keeps none)'))
        unless $e;
    my (@s, @notes);
    $self->{drop_unknown} = [];
    push @s, $self->_snapshot_steps_destroy($name, [ HPS::Workload::Snapshot::entries($self, $name, vm => $a{vm}, disk => $a{disk}) ], \@notes, 'drop-disk', $a{with_snapshots});
    for my $l (@{ $e->{legs} // [] }) {
        my $text = _leg_text($l);
        my $gone = sub ($r = undef) { $self->_kept_leg_gone($name, $e->{vm}, $e->{disk}, $text) };
        my $st = eval { $self->_st($l->{host}) };
        unless ($st) {
            push @notes, "leg $text: host '$l->{host}' is not in the registry; its export and zvol are left alone, and the leg is dropped from the record of what is kept"
                . ' (remove them where they are)';
            push @{ $self->{drop_unknown} }, [ $name, $e->{vm}, $e->{disk}, $text ];    # dropped from the record by _post, once the rest has worked
            next;
        }
        my $mac = $st->mac;
        my @leg;
        push @leg, _step($mac, 'iscsi-unexport', [ $l->{iqn} ], storage => [ 'unexport', iqn => $l->{iqn} ]) if defined $l->{iqn};
        if (defined $l->{dataset}) {
            push @leg, _step($mac, 'storage-zvol-destroy', [ $l->{dataset} ], storage => [ 'zvol-destroy', dataset => $l->{dataset} ]);
        }
        else { push @notes, "leg $text: no zvol is recorded for it; only its export is removed" }
        next unless @leg;
        $leg[-1]{after} = $gone;
        push @s, @leg;
    }
    push @notes, "kept disk $a{vm}/$a{disk} of $name (" . (defined $e->{grown_to} ? $e->{grown_to} : $e->{size}) . '): its volumes and exports are removed; this cannot be undone';
    $self->{notes} = \@notes;
    return @s;
}

# _kept_leg_gone($name, $vm, $disk, $leg_text): the leg is removed from the record of what is kept; the last leg takes the disk's entry.
sub _kept_leg_gone ($self, $name, $vm, $disk, $text) {
    my $r = $self->kept_record($name) // return;
    my @all = $self->kept_disks($name);
    for my $e (grep { $_->{vm} eq $vm && $_->{disk} eq $disk } @all) {
        $e->{legs} = [ grep { _leg_text($_) ne $text } @{ $e->{legs} // [] } ];
    }
    @all = grep { !($_->{vm} eq $vm && $_->{disk} eq $disk && !@{ $_->{legs} }) } @all;
    $self->_kept_write($name, $r->{tenant}, \@all);
    return;
}

my %STEPS = (create => '_steps_create', start => '_steps_start', stop => '_steps_stop',
    destroy => '_steps_destroy', status => '_steps_status', 'grow-disk' => '_steps_grow_disk',
    console => '_steps_console', suspend => '_steps_suspend', resume => '_steps_resume',
    'resume-paused' => '_steps_resume_paused', 'drop-disk' => '_steps_drop_disk', 'add-disk' => '_steps_add_disk');

sub _prepare ($self, $op, $name, %a) {
    my $m = $STEPS{ $op // '' } // _fail('usage', 'unknown operation; one of: ' . join(', ', ops()));
    _fail('usage', '--vm is not for ' . $op) if defined $a{vm} && ($op eq 'create' || $op eq 'destroy');
    _fail('usage', '--resume is only for create') if $a{resume} && $op ne 'create';
    _fail('usage', '--forget is only for destroy') if $a{forget} && $op ne 'destroy';
    _fail('usage', '--with-snapshots is only for destroy and drop-disk') if $a{with_snapshots} && $op ne 'destroy' && $op ne 'drop-disk';
    _fail('usage', '--image-written is only for create --resume') if $a{image_written} && !($op eq 'create' && $a{resume});
    _fail('usage', '--disk and --size are only for grow-disk') if (defined $a{disk} || defined $a{size}) && $op ne 'grow-disk' && $op ne 'drop-disk';
    _fail('usage', '--size is only for grow-disk') if defined $a{size} && $op ne 'grow-disk';
    _fail('usage', '--lines is only for console') if defined $a{lines} && $op ne 'console';
    _fail('usage', '--any-reason is only for resume-paused') if $a{any_reason} && $op ne 'resume-paused';
    # drop-disk needs no definition: it removes what is kept, by the record of it (the definition may even be gone or wrong by then).
    return ({ name => $name }, $self->_steps_drop_disk($name, %a)) if $op eq 'drop-disk';
    # add-disk is the edit's own (HPS::Workload::Edit, define --replace adding a disk): the new definition is passed, the stored one is not yet changed.
    return ($a{def}, $self->_steps_add_disk($a{def}, %a)) if $op eq 'add-disk';
    my $def = $self->load($name, strict => ($op eq 'create' && !$self->record($name)));
    return ($def, $self->$m($def, %a));
}

# plan($op, $name, %a): the node calls, [{n, host, script, args, input}].
# Nothing is sent or changed.
sub plan ($self, $op, $name, %a) {
    my ($def, @steps) = $self->_prepare($op, $name, %a);
    my $n = 0;
    return [ map {
        $n++;
        my $s = $_->{show} // $_;
        { n => $n, host => $_->{host}, script => $s->{script}, args => [ @{ $s->{args} } ], input => $s->{input},
          (defined $_->{only} ? (only => $_->{only}) : ()) }
    } @steps ];
}

#=== run ==================================================================================

sub _run_step ($self, $st, $n, $total, $op) {
    $st->{before}->() if $st->{before};
    my $r;
    if ($st->{storage}) {
        my ($sop, %sa) = @{ $st->{storage} };
        my $res = eval { $self->_st($st->{host})->run($sop, %sa) };
        my $e = $@;
        if ($e) {
            my ($kind, $msg) = ref $e && $e->isa('HPS::Keysafe::Error') ? ($e->kind, $e->message) : ('failed', "$e");
            # A refusal (kind refused: the request does not fit what is there) is not a fault of the platform: notice.
            $self->_log($kind eq 'refused' ? 'notice' : 'err', "$op: step $n/$total $st->{script} failed: $msg");
            $st->{undo}->() if $st->{undo};
            _fail($kind, "$op: step $n/$total $st->{script}: $msg");
        }
        $r = { rc => 0, stdout => join('', map { $_->{stdout} // '' } @{ $res->{steps} }), stderr => '' };
        $self->_log('info', "$st->{script} ok (via storage $sop)");
    }
    else {
        $self->_log('info', "call $st->{script} " . join(' ', @{ $st->{args} }) . " on $st->{host}");
        $r = $self->{runner}->call(mac => $st->{host}, script => $st->{script}, args => [ @{ $st->{args} } ], input => $st->{input});
        $self->_log('info', "$st->{script} exit $r->{rc}");
    }
    return $r;
}

# run($op, $name, %a): executes the plan; dies with HPS::Keysafe::Error at the
# first failing call. Returns {op, name, ok, steps => [{n, host, script, args,
# rc, stdout, stderr, skipped}], ...}. With dry_run => 1 only {dry_run, plan}.
sub run ($self, $op, $name, %a) {
    # Every verb that changes anything holds the workload's lock for its whole run (_workload_lock); a dry run, status
    # and console read only and take none; a caller that holds it passes lock => handle.
    my $lock = $a{lock};
    if (!$lock && !$a{dry_run} && defined $op && $STEPS{$op} && $op ne 'status' && $op ne 'console') {
        $self->definition_path($name);    # the name check
        $lock = $self->_workload_lock($name);
    }
    if ($a{dry_run}) {
        my $plan = eval { $self->plan($op, $name, %a) };
        if (my $e = $@) { $self->_log('warning', "$op $name refused: " . (ref $e ? $e->message : $e)); die $e }
        return { dry_run => 1, op => $op, name => $name, plan => $plan, ($op eq 'destroy' || $op eq 'grow-disk' || $op eq 'create' || $op eq 'drop-disk' ? (notes => $self->{notes} // []) : ()),
            ($op eq 'destroy' && @{ $self->{kept_out} // [] } ? (kept => $self->{kept_out}) : ()) };
    }
    my ($def, @steps) = eval { $self->_prepare($op, $name, %a) };
    if (my $e = $@) {
        $self->_event('notice', $name, 'refused', "$op $name refused: " . (ref $e ? $e->message : $e));
        die $e;
    }
    $self->_log('info', "$op $name: " . scalar(@steps) . ' step(s)');
    # The read-only looks a create takes at the kept volumes it will attach (preflight steps) come before anything is recorded or made:
    # one that finds the volumes not as they were kept refuses, and nothing has changed.
    my (@results, $n);
    $n = 0;
    if (my @pre = grep { $_->{preflight} } @steps) {
        @steps = grep { !$_->{preflight} } @steps;
        my $total = @pre + @steps;
        my $ok = eval {
            for my $st (@pre) {
                $n++;
                my $r = $self->_run_step($st, $n, $total, $op);
                push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => $r->{rc},
                    stdout => $r->{stdout} // '', stderr => $r->{stderr} // '' };
                $st->{check}->($r);
            }
            1;
        };
        if (!$ok) {
            my $e = $@;
            $self->_event('notice', $name, 'refused', "$op $name refused: " . (ref $e ? $e->message : $e =~ s/\s+\z//r));
            die $e;
        }
    }
    my %done;
    if ($op eq 'create') {
        my $rec = $self->record($name);
        if ($rec) {
            %done = map { $_ => 1 } @{ $rec->{done} // [] };
            $self->_rec_update($name, sub ($r) { delete $r->{create_failed} }) if $rec->{create_failed};
        }
        else { $self->_rec_set($name, $self->_new_record($def)) }
        $self->{registry}->cluster_unset($self->_cluster, _destroyed_key($name));
    }
    my (@pending, %legfail);
    # A create that dies on a step leaves its record saying which one (create_failed), then dies as before.
    my $cur;
    my $looped = eval {
    for my $st (@steps) {
        $n++;
        $cur = $st;
        if ($st->{leg}) {
            # An iSCSI leg of destroy: a failure (its storage host down) is recorded as pending,
            # not fatal; the zvol step of a leg whose export step failed is not tried.
            my $l = $st->{leg_info};
            my $why = $legfail{ $st->{leg} };
            if (!defined $why) {
                my $r = eval { $self->_run_step($st, $n, scalar(@steps), $op) };
                my $e = $@;
                if ($e) { $why = ref $e ? $e->message : "$e" }
                elsif ($r->{rc} != 0) {
                    my ($last) = reverse grep { length } split /\n/, ($r->{stderr} // '');
                    $why = "$st->{script} exited $r->{rc}" . (defined $last ? ": $last" : '');
                }
                else {
                    push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 0,
                        stdout => $r->{stdout} // '', stderr => $r->{stderr} // '' };
                    next;
                }
                $legfail{ $st->{leg} } = $why;
                push @pending, { vm => $l->{vm}, disk => $l->{disk}, host => $l->{host}, iqn => $l->{iqn}, dataset => $l->{dataset}, error => $why };
                $self->_log('err', "$op $name: iSCSI leg $st->{leg} pending: $why");
                push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 1,
                    stdout => '', stderr => "$why\n", pending => 1 };
            }
            else {
                push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 0,
                    stdout => '', stderr => '', skipped => 1, pending => 1 };
            }
            next;
        }
        if ($st->{assume} && $op eq 'create' && !$done{ $st->{key} }) {
            $self->_log('info', "step $n skipped (--image-written): $st->{key}");
            $done{ $st->{key} } = 1;
            $self->_rec_update($name, sub ($rec) {
                push @{ $rec->{done} }, $st->{key};
                delete $rec->{attempting};
                (my $vmn = $st->{key}) =~ s/^write://;
                $rec->{vms}{$vmn}{image_written_by} = 'operator';
            });
            push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 0,
                stdout => '', stderr => '', skipped => 1, assumed => 1 };
            next;
        }
        if ($st->{key} && $op eq 'create' && $done{ $st->{key} }) {
            $self->_log('info', "step $n skipped (already done): $st->{key}");
            push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 0,
                stdout => '', stderr => '', skipped => 1 };
            next;
        }
        # A conditional step (when): skipped when not needed; refused when needed
        # but impossible (refuse).
        if ($st->{when} && !$st->{when}->()) {
            push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => 0,
                stdout => '', stderr => '', skipped => 1, not_needed => 1 };
            next;
        }
        if (defined $st->{refuse}) {
            $self->_log('notice', $st->{refuse});
            _fail('refused', $st->{refuse});
        }
        $self->_rec_update($name, sub ($rec) { $rec->{attempting} = $st->{key} }) if $op eq 'create' && $st->{key};
        my $r = $self->_run_step($st, $n, scalar(@steps), $op);
        # A node on an older image may not know a newer option (exit 2, usage):
        # retry once with the plain form the step carries (2026-11-12: sch-001's
        # vm-start predated --priority and every start on it failed).
        if ($r->{rc} == 2 && $st->{fallback_args}) {
            $self->_log('notice', "$op $name: $st->{script} on $st->{host} does not take the newer options; "
                . 'running it in its older form (update the node\'s image for the full behaviour)');
            push @{ $self->{notes} }, "$st->{script} on $st->{host}: older node image, started without its newer options";
            $st = { %$st, args => $st->{fallback_args} };
            $r = $self->_run_step($st, $n, scalar(@steps), $op);
        }
        push @results, { n => $n, host => $st->{host}, script => $st->{script}, args => $st->{args}, rc => $r->{rc},
            stdout => $r->{stdout} // '', stderr => $r->{stderr} // '',
            (defined $st->{vm} ? (vm => $st->{vm}) : ()), (defined $st->{mirror} ? (mirror => $st->{mirror}) : ()) };
        if ($r->{rc} != 0 && !$st->{soft} && !grep { $_ == $r->{rc} } @{ $st->{ok_rc} // [] }) {
            my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
            my $kind = $r->{rc} == 3 ? 'refused' : $r->{rc} == 4 ? 'notfound' : 'failed';
            $st->{undo}->() if $st->{undo};
            $self->_event($kind eq 'refused' ? 'notice' : 'warning', $name, $kind eq 'refused' ? 'refused' : 'failed',
                "$op $name: step $n/" . scalar(@steps) . " $st->{script} exited $r->{rc}"
                . (length $last ? ': ' . substr($last =~ s/[\r\n\t]+/ /gr, 0, 300) : ''));    # the line that says why, for hps-workload report
            _fail($kind, "$op: step $n/" . scalar(@steps) . " $st->{script} exited $r->{rc}" . (length $last ? ": $last" : ''));
        }
        if ($op eq 'create' && $st->{key} && $st->{early_done}) {
            # The image write: on record before anything else can fail.
            $done{ $st->{key} } = 1;
            $self->_rec_update($name, sub ($rec) { push @{ $rec->{done} }, $st->{key}; delete $rec->{attempting} });
        }
        $st->{seen}->($r) if $st->{seen};    # every accepted exit (ok_rc included)
        $st->{after}->($r) if $st->{after} && $r->{rc} == 0;
        if ($op eq 'create' && $st->{key} && !$st->{early_done}) {
            $done{ $st->{key} } = 1;
            $self->_rec_update($name, sub ($rec) { push @{ $rec->{done} }, $st->{key}; delete $rec->{attempting} });
        }
    }
    1;
    };
    if (!$looped) {
        my $e = $@;
        $self->_note_create_failure($name, $n, scalar(@steps), $cur, $e) if $op eq 'create' && $cur;
        die $e;
    }
    my $out = { op => $op, name => $name, ok => (@pending ? 0 : 1), steps => \@results,
        ($op eq 'destroy' || $op eq 'grow-disk' || $op eq 'create' || $op eq 'resume-paused' || $op eq 'drop-disk' ? (notes => $self->{notes} // []) : ()),
        ($op eq 'destroy' && @{ $self->{kept_out} // [] } ? (kept => $self->{kept_out}) : ()) };
    $out->{pending} = \@pending if @pending;
    $self->_post($op, $def, $out, %a);
    if ($op eq 'status' || $op eq 'console') { $self->_log('info', "$op $name ok") }
    else { $self->_event('notice', $name, 'done', "$op $name ok") }
    return $out;
}

# The zvol a storage host exports as an iqn (its storage_exports), else undef.
sub _export_zvol ($self, $host, $iqn) {
    my $st = eval { $self->_st($host) } or return;
    my ($z) = map { $_->{zvol} } grep { $_->{iqn} eq $iqn } (eval { $st->exports });
    return $z;
}

# _note_create_failure($name, $n, $total, $step, $err): the record of a create that stopped says where
# (create_failed: step n of total, the node script, the step's key, the error line, the time). State stays
# creating (what start refuses and create continues); a retry of create, or --resume, clears it at its start.
sub _note_create_failure ($self, $name, $n, $total, $st, $err) {
    my $msg = ref $err && eval { $err->can('message') } ? $err->message : "$err";
    $msg =~ s/\s+\z//;
    $msg = substr($msg =~ s/[\r\n\t]+/ /gr, 0, 400);
    eval {
        $self->_rec_update($name, sub ($rec) {
            $rec->{create_failed} = { step => $n + 0, of => $total + 0, script => $st->{script}, (defined $st->{key} ? (key => $st->{key}) : ()),
                error => $msg, at => $self->_stamp };
        });
        1;
    } or $self->_log('warning', "create $name: could not record the failed step: $@");
    return;
}

# The text that says where an unfinished create stopped, or '' (for refusals and status).
sub _create_failed_text ($rec) {
    my $f = $rec->{create_failed};
    return '' unless ref $f eq 'HASH';
    return "; the create stopped at step $f->{step}/$f->{of} ($f->{script}) at " . ($f->{at} // '?') . ": " . ($f->{error} // '');
}

# _record_disks($def, $vm, $in, \%only): the record's entry of each disk of the VM ($only: the disks it names, else all): the device, the legs,
# the iSCSI legs HPS made or knows (remote: host, iqn, the zvol the storage host exports for the iqn, the leg's pool, portal, the mirror
# name and the disk size, so that hps-workload report prints them from the record alone and destroy removes what is recorded).
sub _record_disks ($self, $def, $vm, $in, $only = undef) {
    my %remote;
    for my $di (0 .. $#{ $vm->{disks} }) {
        my ($d, $id) = ($vm->{disks}[$di], $in->{disks}[$di]);
        next if $only && !$only->{ $d->{name} };
        my @r;
        if (defined $d->{host_disk} || defined $d->{memory}) { $remote{ $d->{name} } = []; next }
        for my $li (0 .. $#{ $d->{legs} }) {
            my $l = $d->{legs}[$li];
            next unless defined $l->{iqn};
            my $ds = $l->{managed} ? $self->_managed_dataset($def, $vm, $d, $l) : $self->_export_zvol($l->{host}, $l->{iqn});
            my ($portal) = $id->{specs}[$li] =~ /\Aiscsi:([^:]+):/;
            push @r, { host => $l->{host}, iqn => $l->{iqn}, dataset => $ds, portal => $portal,
                pool => (defined $ds ? (split m{/}, $ds)[0] : undef), mirror => $id->{mirror}, size => $d->{size},
                ($l->{managed} ? (managed => JSON::PP::true) : ()) };
        }
        $remote{ $d->{name} } = \@r;
    }
    return { map { $_->{name} => { md => $_->{device}, legs => $_->{specs}, (defined $_->{host_disk} ? (host_disk => $_->{host_disk}) : ()),
        (defined $_->{memory} ? (memory => $_->{memory}) : ()),
        (@{ $remote{ $_->{name} } } ? (remote => $remote{ $_->{name} }) : ()) } } grep { !$only || $only->{ $_->{name} } } @{ $in->{disks} } };
}

sub _new_record ($self, $def) {
    my %vms;
    for my $vm (@{ $def->{vms} }) {
        my $in = $self->_vm_info($def, $vm);
        $vms{ $vm->{name} } = { host => $vm->{compute}, state => 'creating', ($vm->{provides_network} ? (provides_network => JSON::PP::true) : ()),
            (_keys_seed($def, $vm) ? (seed_planned => JSON::PP::true) : ()),
            disks => $self->_record_disks($def, $vm, $in) };
    }
    return { state => 'creating', class => $def->{class}, (defined $def->{tenant} ? (tenant => $def->{tenant}) : ()),
        vms => \%vms, created_at => $self->_stamp, by => $self->{by}, done => [] };
}

sub _post ($self, $op, $def, $out, %a) {
    my $name = $def->{name};
    if ($op eq 'create') {
        $self->_rec_update($name, sub ($r) {
            $_->{state} = 'defined' for values %{ $r->{vms} };
            $r->{state} = 'created';
            delete $r->{done};
            delete $r->{attempting};
            delete $r->{create_failed};
        });
        # A re-created VM has new MACs: a reservation made for the workload earlier
        # (IPS-42 row 5) moves to them, so the address stays. A problem is a note.
        push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::reserve($self, $name) });
        push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($self) });
    }
    elsif ($op eq 'destroy') {
        my $old = $self->record($name) // {};
        my $forget = $a{forget} || $old->{destroy_forget};
        # A kept disk of a machine made before the record existed gets its record now, whether or not the destroy is complete: what is
        # kept must be on record before the machine's own record goes.
        $self->_kept_put($name, $def->{tenant}, $_) for @{ delete $self->{kept_new} // [] };
        if ($out->{pending}) {
            # Not finished: the record stays, with what is left, until a later destroy completes it.
            my @p = @{ $out->{pending} };
            $self->_rec_update($name, sub ($r) {
                $r->{destroy_pending} = [@p];
                $r->{destroy_forget} = JSON::PP::true if $forget;
            });
            push @{ $out->{notes} }, 'destroy is INCOMPLETE: ' . scalar(@p) . ' iSCSI leg(s) could not be removed ('
                . join('; ', map { "$_->{iqn} on $_->{host}" . (defined $_->{dataset} ? " (zvol $_->{dataset})" : '') . ": $_->{error}" } @p)
                . "); the workload record is kept as 'partly destroyed' - run destroy $name again when the host is back";
            return;
        }
        $self->{registry}->cluster_unset($self->_cluster, _rec_key($name));
        $self->{registry}->cluster_set($self->_cluster, _destroyed_key($name),
            { at => $self->_stamp, by => $self->{by}, forgotten => $forget ? JSON::PP::true : JSON::PP::false });
        # The definition is the operator's intent: it stays unless --forget.
        if ($forget) {
            unlink $self->definition_path($name);
            $out->{forgotten} = 1;
            # The reservations of its NICs go with it (IPS-42 row 5); without --forget
            # they stay, so a create from the same definition keeps the address.
            push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::release($self, $name) });
            push @{ $out->{notes} }, $self->_forget_vm_hosts($old, $out);
        }
        else {
            push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::refresh($self) });
        }
        push @{ $out->{notes} }, $self->_resolve_guest_issues($name, $old);
        $self->_storage_gc($name);    # a renamed workload's claim on its volume names ends with its last volumes
    }
    elsif ($op eq 'drop-disk') {
        $self->_kept_leg_gone(@$_) for @{ delete $self->{drop_unknown} // [] };
        $self->_storage_gc($name);
    }
    elsif ($op eq 'status') {
        $self->_post_status($def, $out);
    }
    elsif ($op eq 'start' || $op eq 'stop' || $op eq 'resume' || $op eq 'suspend' || $op eq 'resume-paused') {
        # A state-changing verb records the reservation of a NIC that now holds a
        # lease and has none (IPS-42 row 5); one with no lease yet is left for the
        # next such verb or `hps-workload reserve`.
        push @{ $out->{notes} }, HPS::Workload::Net::note_for(sub { HPS::Workload::Net::reserve($self, $name) });
    }
    elsif ($op eq 'console') {
        $self->_post_console($def, $out);
    }
    return;
}

# The kinds of issue that name one guest of a host (fields host and guest): with the guest destroyed, nothing can
# put them right and nothing will resolve them (no label or state is read for a guest that is gone).
my @GUEST_ISSUE_KINDS = qw(guest-nic-off-bridge guest-paused);

# _resolve_guest_issues($name, $old_record): a completed destroy (with or without --forget) resolves the unresolved issues
# of its guests: guest-nic-off-bridge and guest-paused by host and guest (the host compared as the healer compares it,
# through the registry, else by short name), guest-not-running by workload and VM. The resolve text says the guest was
# destroyed. A problem is a note, never a failure of the destroy (which is done). Returns the notes.
sub _resolve_guest_issues ($self, $name, $old) {
    my @notes;
    my $r = eval {
        my $is = $self->{issues} //= HPS::Issues->new(registry => $self->{registry}, logger => $self->{logger});
        my $lg;
        my $mac_of = sub ($h) { return unless defined $h && length $h; $lg //= do { require HPS::Log; HPS::Log->new(registry => $self->{registry}) }; return eval { $lg->find_host($h) } };
        my @open = $is->list;
        for my $vm (sort keys %{ $old->{vms} // {} }) {
            my $v = $old->{vms}{$vm};
            next unless ref $v eq 'HASH';
            my $vhost = $v->{host} // '';
            my $vmac = $mac_of->($vhost);
            for my $rec (@open) {
                next if $rec->{state} eq 'resolved';
                my $f = $rec->{fields} // {};
                my $hit = 0;
                if (grep { $_ eq $rec->{kind} } @GUEST_ISSUE_KINDS) {
                    next unless ($f->{guest} // '') eq $vm;
                    my $imac = $mac_of->($f->{host});
                    $hit = defined $vmac && defined $imac ? $vmac eq $imac : HPS::Registry::short_name($f->{host}) eq HPS::Registry::short_name($vhost);
                }
                elsif ($rec->{kind} eq 'guest-not-running') {
                    $hit = ($f->{workload} // '') eq $name && ($f->{vm} // '') eq $vm;
                }
                next unless $hit;
                my $why = "guest $vm of workload $name was destroyed";
                $is->resolve($rec->{id}, $why, resolution => { by => 'operator', action => "hps-workload destroy $name", result => $why });
                push @notes, "issue $rec->{id} ($rec->{kind}) resolved: $why";
            }
        }
        1;
    };
    push @notes, 'the open issues of the destroyed guests were not checked: ' . (ref $@ && $@->can('message') ? $@->message : $@ =~ s/\s+\z//r) unless $r;
    return @notes;
}

# _forget_vm_hosts($record, $out): destroy --forget. A VM that booted from the network onboarded itself as a
# registry host keyed by its MAC. Forget the host records whose key is one of the destroyed VMs' own MACs
# (record vms.<vm>.macs), by the code path hps-onboard forget uses (HPS::Onboard->forget, or the forget_host
# code ref given to new). A MAC with no host record is skipped silently; a host whose key is not one of those
# MACs is never touched (a MAC another host holds as an alias does not count). A host that cannot be forgotten
# is a note, never a failure of the destroy (which is done). Returns one line per host: the notes; the macs are
# also put in $out->{forgotten_hosts}.
sub _forget_vm_hosts ($self, $rec, $out) {
    my $reg = $self->{registry};
    my @lines;
    my %seen;
    for my $vm (sort keys %{ $rec->{vms} // {} }) {
        for my $raw (@{ $rec->{vms}{$vm}{macs} // [] }) {
            my $mac = eval { HPS::Registry::normalise_mac($raw) } // next;
            next if $seen{$mac}++;
            next unless $reg->host_exists($mac);
            my $r = eval {
                $self->{forget_host} ? $self->{forget_host}->($mac)
                    : do { require HPS::Onboard; HPS::Onboard->new(registry => $reg)->forget($mac) };
            };
            if ($r) {
                push @{ $out->{forgotten_hosts} }, $mac;
                my $h = defined $r->{hostname} && length $r->{hostname} ? " ($r->{hostname})" : '';
                push @lines, "forgot registry host $mac$h, the host record of VM $vm";
                $self->_log('info', "destroy: forgot registry host $mac of VM $vm");
            }
            else {
                my $e = $@;
                $e = $e->message if ref $e && $e->can('message');
                $e =~ s/\s+\z//;
                push @lines, "registry host $mac of VM $vm was not forgotten: $e; hps-onboard forget $mac does it once that is cleared";
            }
        }
    }
    return @lines;
}

# Console: per VM its host, the node's exit (4: no log) and the log text with
# carriage returns and other control characters (escape sequences of a
# serial console) removed; tab and newline stay. rc: 0 all read, 4 when a
# single VM was asked for and has no log, else 1 when any VM failed.
sub _post_console ($self, $def, $out) {
    my $rec = $self->record($def->{name});
    my @vms;
    for my $r (@{ $out->{steps} }) {
        my $log = $r->{stdout} // '';
        $log =~ s/\e\[[0-9;?]*[A-Za-z]//g;
        $log =~ tr/\x00-\x08\x0b-\x1f\x7f//d;
        push @vms, { vm => $r->{vm}, host => $rec->{vms}{ $r->{vm} }{host}, rc => $r->{rc}, log => $log,
            ($r->{rc} != 0 ? (error => (grep { length } split /\n/, $r->{stderr} // '')[-1] // "vm-console-log exited $r->{rc}") : ()) };
    }
    $out->{vms} = \@vms;
    my @bad = grep { $_->{rc} != 0 } @vms;
    $out->{ok} = @bad ? 0 : 1;
    $out->{rc} = !@bad ? 0 : (@vms == 1 && $bad[0]{rc} == 4) ? 4 : 1;
    delete $out->{steps};
    return;
}

# A VM's utilisation from its compute host's newest `vms` perfdata
# (hps-metrics last): {cpu_pct, rss_mib, mem_mib, vcpus, rd_bps, wr_bps,
# rx_bps, tx_bps, sampled_at} or undef, with the reason. Read-only; one read
# per compute host.
sub _utilisation ($self, $host, $vm) {
    return (undef, 'no compute host recorded') unless defined $host && length $host;
    my $h = $self->{util_cache}{$host} //= do {
        my $m = $self->{metrics} //= HPS::Metrics->new;
        my $r = eval { $m->latest($host) };
        my $err = $@;
        if ($r) {
            my ($hh) = @{ $r->{hosts} };
            my ($c) = $hh ? grep { $_->{check} eq 'vms' } @{ $hh->{checks} } : ();
            $c ? { guests => HPS::Metrics::guest_perf($c->{perf}), epoch => $c->{epoch} } : { reason => "host $host has no vms check in its newest monitor run" };
        }
        else {
            $err = $err->message if ref $err && $err->can('message');
            $err =~ s/\s+\z//;
            { reason => "no monitor sample for host $host: $err" };
        }
    };
    return (undef, $h->{reason}) if $h->{reason};
    my $g = $h->{guests}{$vm} or return (undef, "the newest vms sample of host ${host} does not list $vm");
    my $mib = sub ($b) { defined $b ? 0 + sprintf('%.1f', $b / 1048576) : undef };
    return ({
        cpu_pct => $g->{cpu_pct}, rss_mib => $mib->($g->{rss}), mem_mib => $mib->($g->{mem}), vcpus => $g->{vcpus},
        rd_bps => $g->{rd_Bps}, wr_bps => $g->{wr_Bps}, rx_bps => $g->{rx_Bps}, tx_bps => $g->{tx_Bps},
        sampled_at => POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $h->{epoch}),
    }, undef);
}

# resources_line($x): the line `status` prints for a machine's resources (the operator's and the tenant's alike): the figure now and the maximum, what
# the balloon gives the guest, and the CPUs. A balloon above the figure is said as what it is: settling since the start (the guest's balloon driver
# loads with its kernel) or the part of a lower the guest has not given back. How many CPUs the guest has online is the guest's own: not known to HPS.
sub resources_line ($x) {
    my $s = "memory $x->{memory_mib} MiB of $x->{memory_max_mib} MiB";
    if (defined $x->{balloon_mib}) {
        $s .= ", balloon at $x->{balloon_mib} MiB";
        if ($x->{balloon_mib} != $x->{memory_mib}) {
            my $st = $x->{balloon_state} // '';
            $s .= $st eq 'settling' ? " (settling to $x->{memory_mib} MiB since start)" : " (the figure asked is $x->{memory_mib}: the guest has not given it all back)";
        }
    }
    return "$s, vcpus $x->{vcpus} of $x->{vcpus_max} (of which the guest has online: not known to HPS)";
}


# Status: the recorded and the node-reported state per VM and mirror.
sub _post_status ($self, $def, $out) {
    my $rec = $self->record($def->{name});
    my %vms;
    for my $r (@{ $out->{steps} }) {
        my $v = $vms{ $r->{vm} } //= { vm => $r->{vm}, host => $rec->{vms}{ $r->{vm} }{host},
            recorded_state => $rec->{vms}{ $r->{vm} }{state}, state => 'unknown', mirrors => [], ok => 1 };
        my @lines = grep { length } map { s/\s+\z//r } split /\n/, $r->{stdout};
        if ($r->{script} eq 'vm-status') {
            my ($l) = reverse grep { /^VM \S+ / } @lines;
            $v->{state} = $l =~ s/^VM \S+ //r if defined $l;
            # what the node says the machine has (virsh dominfo, and one NIC line per card): the figures `waits for next start` shows as running
            my ($mk) = map { /^Max memory:\s+(\d+)\s+KiB/ ? $1 : () } @lines;
            $v->{node_memory_max_mib} = int($mk / 1024) if defined $mk;
            my ($uk) = map { /^Used memory:\s+(\d+)\s+KiB/ ? $1 : () } @lines;    # the current allocation (<currentMemory>), what a balloon changes
            $v->{node_memory_mib} = int($uk / 1024) if defined $uk;
            my ($cp) = map { /^CPU\(s\):\s+(\d+)\s*$/ ? $1 : () } @lines;
            $v->{node_vcpus} = $cp if defined $cp;
            # the RES line (IPS-50) says it all at once and is read in preference to the dominfo lines above
            my ($rl) = reverse grep { /^RES \S+ / } @lines;
            if (defined $rl) {
                my %p = $rl =~ /\b([a-z-]+)=(\S+)/g;
                my $n = sub ($k) { return defined $p{$k} && $p{$k} =~ /\A\d+\z/ ? $p{$k} + 0 : undef };
                my %g = (node_memory_max_mib => $n->('memory-max'), node_memory_mib => $n->('memory-now'), node_balloon_mib => $n->('balloon'),
                    node_vcpus_max => $n->('vcpus-max'), node_vcpus => $n->('vcpus-now'));
                $v->{$_} = $g{$_} for grep { defined $g{$_} } keys %g;
            }
            my @nic = map { /^NIC \S+ (\d+) \S+ (\S+) \S+ vlans=/ ? [ $1, $2 ] : () } @lines;
            $v->{node_cards} = [ map { $_->[1] } sort { $a->[0] <=> $b->[0] } @nic ] if @nic;
            # a paused guest: why (an older node image prints no PAUSED line)
            my ($pl) = reverse grep { /^PAUSED \S+ reason=[a-z0-9]+$/ } @lines;
            $v->{pause_reason} = $pl =~ s/^.*reason=//r if defined $pl && ($v->{state} // '') eq 'paused';
            # a whole disk of the host: the node says whether the host still has it (HOSTDISK <vm> <target> <id> present|missing)
            $v->{host_disk_seen} = { map { /^HOSTDISK \S+ \S+ (\S+) (present|missing)$/ ? ($1 => ($2 eq 'present' ? 1 : 0)) : () } @lines };
            # a disk held in memory: whether its store exists on the host now (MEMDISK <vm> <target> <MiB> present|absent)
            $v->{memdisk_seen} = { map { /^MEMDISK \S+ (\S+) [0-9]+ (present|absent)$/ ? ($1 => ($2 eq 'present' ? 1 : 0)) : () } @lines };
        }
        else {
            my ($l) = reverse grep { /^MIRROR \S+ / } @lines;
            # A stopped machine's mirrors are stopped on its host (vm-stop, then mirror-stop, which removes the mirror's record there), so
            # mirror-status of one answers exit 3 "<mirror> is not a mirror on this node": that is the normal state, said as such and not a
            # failed call. The same answer for a machine recorded running (or paused, migrating) stays a failure.
            if ($r->{rc} == 3 && !defined $l && ($r->{stderr} // '') =~ /is not a mirror on this node/ && ($rec->{vms}{ $r->{vm} }{state} // '') =~ /\A(?:stopped|defined)\z/) {
                push @{ $v->{mirrors} }, { name => $r->{mirror}, state => 'not assembled (the machine is stopped)', rc => 0 };
                next;
            }
            push @{ $v->{mirrors} }, { name => $r->{mirror}, state => (defined $l ? $l =~ s/^MIRROR \S+ //r : 'unknown'), rc => $r->{rc} };
        }
        if ($r->{rc} != 0) { $v->{ok} = 0; $out->{ok} = 0 }
    }
    for my $v (values %vms) {
        my $rv = $rec->{vms}{ $v->{vm} };
        next unless ($rv->{state} // '') eq 'suspended';
        @$v{qw(state_file saved_at size_bytes)} = @$rv{qw(state_file saved_at size_bytes)};
    }
    # The seed reaches the guest once, at create: a definition whose seed
    # differs from the one written needs destroy and create to take effect.
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my $was = $rec->{vms}{ $vm->{name} }{seed_sha256};
        # A record made before the keys were read has no seed_keys mark: its seed was written as stored,
        # and status compares the stored seed, as it always did.
        my ($merged) = _vm_seed($def, $vm);
        my $mark = $rec->{vms}{ $vm->{name} }{seed_keys};
        # A VM whose definition has no seed was given one of the keys alone at create only when its record
        # carries the mark; a record without it (the workload was created before) has none to compare.
        # A seed written before the hostname was set carries no seed_named mark: it has the instance-id only.
        # The time servers it named are those the record holds (seed_ntp), not today's: none for a record that has none.
        my $own = !$vm->{seed} && $mark ? _keys_seed($def, $vm, $rec->{vms}{ $vm->{name} }{seed_named} ? 1 : 0, $rec->{vms}{ $vm->{name} }{seed_ntp}) : undef;
        my $now = $vm->{seed} ? _seed_sha($mark ? $merged : $vm->{seed}) : $own ? _seed_sha($own) : undef;
        next if !defined $was && !defined $now;
        $vms{ $vm->{name} }{seed} = !defined $was ? 'none written (the seed was added after create; destroy and create to apply it)'
            : !defined $now ? 'written at create; the definition has none now'
            : $was eq $now ? 'as written' : 'changed since create (destroy and create to apply it)';
    }
    # Machine settings an edit of the definition changed (define --replace, NEXT START fields) that the guest has not taken yet: the
    # record holds the vm-define arguments the guest was last defined with. One line from the record, no node is asked.
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my $rv = $rec->{vms}{ $vm->{name} };
        next unless ref $rv eq 'HASH' && ref $rv->{define} eq 'ARRAY';
        my $want = eval { $self->_define_args($self->layout, $vm, $self->_vm_info($def, $vm)) } or next;
        my (%a, %b);
        for (my $i = 0; $i < @$want - 1; $i++) { $a{ $want->[$i] } = $want->[ $i + 1 ] if $CORE_ARG{ $want->[$i] } }
        for (my $i = 0; $i < @{ $rv->{define} } - 1; $i++) { $b{ $rv->{define}[$i] } = $rv->{define}[ $i + 1 ] if $CORE_ARG{ $rv->{define}[$i] } }
        my $v = $vms{ $vm->{name} };
        my $live = ($v->{state} // '') =~ /\A(?:running|paused)\z/ ? 1 : 0;    # what the node says is the machine's own only while it runs
        my @drift;
        # The node's memory figure (virsh dominfo "Used memory") follows the balloon, so a guest whose balloon driver has not loaded yet (after a start) or
        # that has not given back all of a lower reports MORE than the figure the machine was defined or last changed to. That is the balloon settling, not a
        # difference of the definition: the figure the machine has is the recorded one and nothing waits for a next start. A node figure BELOW the record is
        # still read as the node's (a change made outside HPS, or a raise on its way).
        my $rec_mem = $b{'--memory'};
        my $settle = $live && defined $v->{node_memory_mib} && defined $rec_mem && $rec_mem =~ /\A\d+\z/ && $v->{node_memory_mib} > $rec_mem ? 1 : 0;
        $v->{memory_figure_mib} = $rec_mem + 0 if $settle;
        $v->{balloon_settling} = 1 if $settle;
        for my $k (sort keys %{ { %a, %b } }) {
            my ($run, $want_v, $src) = ($b{$k}, $a{$k}, 'record');
            # a maximum that is absent is the figure the guest starts with: compared as that, so a definition that says it equal to the figure is no drift
            if ($k eq '--memory-max' || $k eq '--vcpus-max') { my $base = $k eq '--memory-max' ? '--memory' : '--vcpus'; ($run, $want_v) = ($run // $b{$base}, $want_v // $a{$base}) }
            if ($live && $k eq '--memory' && defined $v->{node_memory_mib} && !$settle) { ($run, $src) = ($v->{node_memory_mib}, 'node') }
            if ($live && $k eq '--vcpus' && defined $v->{node_vcpus}) { ($run, $src) = ($v->{node_vcpus}, 'node') }
            if ($live && $k eq '--memory-max' && defined $v->{node_memory_max_mib}) { ($run, $src) = ($v->{node_memory_max_mib}, 'node') }
            next if ($want_v // "\0none") eq ($run // "\0none");
            push @drift, { field => $k =~ s/\A--//r, running => $run // 'default', defined => $want_v // 'default', source => $src };
        }
        # cards and their segments: what the node lists, card by card, against the networks of the definition (names, not bridges, as a tenant knows them)
        my %net_of = map { ref $self->layout->{$_} eq 'HASH' && defined $self->layout->{$_}{bridge} ? ($self->layout->{$_}{bridge} => $_) : () } keys %{ $self->layout };
        my @want_net = map { ref $_ eq 'HASH' ? $_->{net} : $_ } @{ $vm->{nets} };
        if ($live && ref $v->{node_cards} eq 'ARRAY') {
            for my $i (0 .. ($#{ $v->{node_cards} } > $#want_net ? $#{ $v->{node_cards} } : $#want_net)) {
                my ($rn, $dn) = ($v->{node_cards}[$i], $want_net[$i]);
                $rn = $net_of{$rn} // $rn if defined $rn;
                next if defined $rn && defined $dn && $rn eq $dn;
                push @drift, { field => "card $i segment", running => $rn // 'none', defined => $dn // 'none', source => 'node' };
            }
        }
        elsif ($live && @want_net) { push @{ $v->{drift_unreported} }, 'cards and their segments (the node listed no card)' }
        # disks and their sizes: the node reports a guest's devices, not the size of a volume, so these are the record's (what create and grow-disk made)
        for my $d (@{ $vm->{disks} }) {
            my $rd = ref $rv->{disks} eq 'HASH' ? $rv->{disks}{ $d->{name} } : undef;
            unless ($rd) { push @drift, { field => "disk $d->{name}", running => 'none', defined => ($d->{size} // 'present'), source => 'record' }; next }
            next unless defined $d->{size} && ref $rd->{remote} eq 'ARRAY' && @{ $rd->{remote} };
            my $had = $rv->{disks}{ $d->{name} }{grown_to} // $rd->{remote}[0]{size};
            my $norm = sub { my $s = uc(shift // ''); $s =~ s/IB?\z//; $s =~ s/B\z//; $s };
            # the definition may say the size the volume was made at or the one a grow-disk made it: only a third size is a difference
            my %ok = map { $norm->($_) => 1 } grep { defined } ($had, $rd->{remote}[0]{size});
            push @drift, { field => "disk $d->{name} size", running => $had, defined => $d->{size}, source => 'record' } if defined $had && !$ok{ $norm->($d->{size}) };
        }
        if (ref $rv->{disks} eq 'HASH') {
            my %defd = map { $_->{name} => 1 } @{ $vm->{disks} };
            push @drift, { field => "disk $_", running => 'present', defined => 'none', source => 'record' } for sort grep { !$defd{$_} } keys %{ $rv->{disks} };
        }
        next unless @drift;
        $v->{drift} = \@drift;
        $v->{waits_for_next_start} = [ map { $_->{field} } @drift ];
    }
    # What each machine has and can have (IPS-50): the figures now and the maximums and the balloon's own figure. Shown when the machine has headroom (a maximum above its figure) or the balloon is not at the figure (a lower the guest answered in part: the figure asked is memory_mib, the balloon what it gave back). A machine that is not running
    # has the definition's figures (the node reports no balloon); a node that does not report them leaves them out.
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my $v = $vms{ $vm->{name} };
        my $live = ($v->{state} // '') =~ /\A(?:running|paused)\z/ ? 1 : 0;
        my ($mem_now, $mem_max) = $live && defined $v->{node_memory_mib} ? ($v->{memory_figure_mib} // $v->{node_memory_mib}, $v->{node_memory_max_mib}) : ($vm->{memory_mib}, $vm->{memory_max_mib} // $vm->{memory_mib});
        my ($cpu_now, $cpu_max) = $live && defined $v->{node_vcpus} ? ($v->{node_vcpus}, $v->{node_vcpus_max}) : ($vm->{vcpus}, $vm->{vcpus_max} // $vm->{vcpus});
        $mem_max //= $mem_now;
        $cpu_max //= $cpu_now;
        my $balloon = $live ? $v->{node_balloon_mib} : undef;
        if ($mem_max > $mem_now || $cpu_max > $cpu_now || (defined $balloon && $balloon != $mem_now)) {
            $v->{resources} = { memory_mib => $mem_now + 0, memory_max_mib => $mem_max + 0, (defined $balloon ? (balloon_mib => $balloon + 0) : ()),
                vcpus => $cpu_now + 0, vcpus_max => $cpu_max + 0 };
            # a balloon above the figure: said as what it is. A lower the guest answered in part is the one the record says was asked (live.memory
            # result "requested"); otherwise the balloon is settling to the figure since the start (the guest's balloon driver loads with its kernel)
            if ($v->{balloon_settling} && defined $balloon && $balloon > $mem_now) {
                my $rv = ref $rec->{vms} eq 'HASH' ? $rec->{vms}{ $vm->{name} } : undef;
                my $part = ref $rv eq 'HASH' && ref $rv->{live} eq 'HASH' && ref $rv->{live}{memory} eq 'HASH' && ($rv->{live}{memory}{result} // '') eq 'requested' ? 1 : 0;
                $v->{resources}{balloon_state} = $part ? 'partial' : 'settling';
            }
            # always a value: settled (the balloon is at the figure, or the node reports none), settling (above it since the start), partial (a
            # balloon that is not at the figure and is not settling since the start: the guest has not given back all that was asked)
            $v->{resources}{balloon_state} //= defined $balloon && $balloon != $mem_now ? 'partial' : 'settled';
        }
        delete @$v{qw(balloon_settling memory_figure_mib)};
        $v->{resources_pending} = JSON::PP::true if ref $rec->{resources_pending} eq 'HASH' && grep { $_ eq $vm->{name} } split /,/, ($rec->{resources_pending}{vm} // '');
    }
    # The whole disks of the host a VM is defined with: its id, and whether the compute host still has it (undef: the node did
    # not say, as when the VM is not defined there).
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my $v = $vms{ $vm->{name} };
        my $seen = delete $v->{host_disk_seen} // {};
        my @hd = map { +{ disk => $_->{name}, id => $_->{host_disk}, present => $seen->{ $_->{host_disk} } } } grep { defined $_->{host_disk} } @{ $vm->{disks} };
        $v->{host_disks} = \@hd if @hd;
    }
    # The disks a VM holds in memory: its size, and whether the host has the store now (undef: the node did not say). The node
    # names a disk by its target in the guest (vda, vdb, ... or sda, ...), which is its position in the definition.
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my $v = $vms{ $vm->{name} };
        my $seen = delete $v->{memdisk_seen} // {};
        my $prefix = (($vm->{hardware} // {})->{disk_bus} // 'virtio') eq 'virtio' ? 'vd' : 'sd';
        my @md;
        for my $i (0 .. $#{ $vm->{disks} }) {
            my $d = $vm->{disks}[$i];
            next unless defined $d->{memory};
            push @md, { disk => $d->{name}, memory => $d->{memory}, present => $seen->{ $prefix . substr('abcdefgh', $i, 1) } };
        }
        $v->{memory_disks} = \@md if @md;
    }
    # The disks a VM keeps when it is destroyed (docs/WORKLOADS.md "A disk that outlives its machine"): marked kept, with the size the volume has.
    my %kept = map { ("$_->{vm}/$_->{disk}" => $_) } $self->kept_disks($def->{name});
    for my $vm (grep { $vms{ $_->{name} } } @{ $def->{vms} }) {
        my @kd = map { my $e = $kept{"$vm->{name}/$_->{name}"}; +{ disk => $_->{name}, size => (defined $e && defined $e->{grown_to} ? $e->{grown_to} : $_->{size}),
            kept => JSON::PP::true, volumes => ($e ? JSON::PP::true : JSON::PP::false) } } grep { $_->{keep} } @{ $vm->{disks} };
        $vms{ $vm->{name} }{kept_disks} = \@kd if @kd;
    }
    # The snapshots of a VM's disks (HPS::Workload::Snapshot): from the record, no node is asked. A put-back that is part way is named.
    require HPS::Workload::Snapshot;
    for my $e (HPS::Workload::Snapshot::entries($self, $def->{name})) {
        push @{ $vms{ $e->{vm} }{snapshots} }, { disk => $e->{disk}, name => $e->{name}, state => $e->{state}, taken_at => $e->{taken_at}, held_mib => $e->{held_mib} // 0 } if $vms{ $e->{vm} };
    }
    if (ref $rec->{putback_pending} eq 'HASH' && $vms{ $rec->{putback_pending}{vm} }) {
        my $m = $rec->{putback_pending};
        $vms{ $m->{vm} }{putback_pending} = { disk => $m->{disk}, snapshot => $m->{snapshot} };
    }
    for my $v (values %vms) {
        delete $v->{host_disk_seen};
        delete $v->{memdisk_seen};
        my ($u, $why) = $self->_utilisation($v->{host}, $v->{vm});
        $v->{utilisation} = $u;
        $v->{utilisation_reason} = $why if defined $why;
    }
    $out->{state} = $rec->{state};
    $out->{create_failed} = $rec->{create_failed} if ref $rec->{create_failed} eq 'HASH';
    $out->{class} = class_of($rec);
    $out->{tenant} = tenant_of($rec);
    $out->{vms} =[ map { $vms{ $_->{name} } }
 grep { $vms{ $_->{name} } } @{ $def->{vms} } ];
    # status only reads: it shows a reservation that exists (HPS::Workload::Net::reserve
    # makes them, from the state-changing verbs and `reserve`; IPS-33).
    HPS::Workload::List::annotate_status($self, $rec, $out->{vms}, $def->{name});
    return;
}

1;

__END__

=head1 NAME

HPS::Workload - drive a workload (VMs on mirrored disks) over ctrl-exec

=head1 OPERATIONS

See F<docs/WORKLOADS.md>.

=cut
