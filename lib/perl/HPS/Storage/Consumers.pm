package HPS::Storage::Consumers;
# The running consumers of a storage host: the guests that run now on a compute host and have a
# disk with an iSCSI leg on that storage host. `hps-storage <host> down` asks this before it
# unexports anything (docs/QUICKREF.md, hps-storage).
#
# Candidates come from the workload records in the cluster registry (the VM's compute host, its
# recorded state, the legs of each disk with their storage host and IQN), the same records
# HPS::IssueHeal::workload_disk reads. Only a VM that is not recorded stopped, suspended, defined
# or creating, and has a leg on this host, is asked. The live state comes from its compute host:
# vm-status (HPS::GuestHeal::parse_status) says whether it runs, mirror-status says which legs of
# each mirror are in sync (the LEGSTATE lines `hps-workload report` reads; on a node image
# without them HPS::IssueHeal::missing_legs).
#
# check() returns {consumers => [...], degraded => [lines], refusals => [lines]}. A disk that
# would lose its last in-sync leg, and every read that failed, is a refusal line: what cannot be
# read is not safe.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use POSIX ();
use HPS::Registry ();
use HPS::GuestHeal ();
use HPS::IssueHeal ();
use HPS::Log ();

# recorded states of a VM that is not running on its compute host
my %NOT_RUNNING = map { $_ => 1 } qw(stopped suspended defined creating);

# new(registry =>, runner => (call(mac, script, args), optionally ping(mac)), mac => THIS HOST,
#     exports => [{iqn, ...}], label => NAME)
sub new ($class, %o) {
    my $self = bless { %o, reach => {}, hostmac => {} }, $class;
    $self->{log} = HPS::Log->new(registry => $o{registry});
    my $h = eval { $o{registry}->host_get($o{mac}, 'HOSTNAME') };
    $self->{short} = defined $h && length $h ? HPS::Registry::short_name($h) : '';
    $self->{iqn} = { map { $_->{iqn} => 1 } @{ $o{exports} // [] } };
    $self->{label} //= length $self->{short} ? $self->{short} : $o{mac};
    return $self;
}

sub _find ($self, $name) {
    return unless defined $name && !ref $name && length $name;
    return exists $self->{hostmac}{$name} ? $self->{hostmac}{$name} : ($self->{hostmac}{$name} = eval { $self->{log}->find_host($name) });
}

# a leg record that is on this host: by its IQN among the host's exports, or its host by MAC or name
sub _is_here ($self, $leg) {
    return 1 if defined $leg->{iqn} && !ref $leg->{iqn} && $self->{iqn}{ $leg->{iqn} };
    my $ref = $leg->{host};
    return 0 unless defined $ref && !ref $ref && length $ref;
    my $m = eval { HPS::Registry::normalise_mac($ref) };
    return 1 if defined $m && $m eq $self->{mac};
    return length $self->{short} && HPS::Registry::short_name($ref) eq $self->{short} ? 1 : 0;
}

sub _call ($self, $mac, $script, @args) {
    my $r = eval { $self->{runner}->call(mac => $mac, script => $script, args => [@args]) };
    return { rc => 1, stdout => '', stderr => 'runner: ' . ($@ =~ s/\s+\z//r) } unless ref $r eq 'HASH';
    return $r;
}

sub _reaches ($self, $mac) {
    return $self->{reach}{$mac} //= $self->{runner}->can('ping') ? ($self->{runner}->ping($mac) ? 1 : 0) : 1;
}

# candidates(): the VMs recorded as running, or in a state that may run, with a leg here; and the
# lines for records that cannot be read
sub candidates ($self) {
    my $reg = $self->{registry};
    my $c = eval { $reg->active_cluster };
    return ([], []) unless defined $c;
    my (@cand, @bad);
    for my $key (sort $reg->cluster_list($c)) {
        my ($wl) = $key =~ /\Aworkload_(.+)\z/ or next;
        next if $wl =~ /_destroyed\z/;
        my $rec = eval { $reg->cluster_get_json($c, $key) };
        unless (ref $rec eq 'HASH') {
            push @bad, "workload $wl: its record cannot be read, so its guests are unknown";
            next;
        }
        next unless ref $rec->{vms} eq 'HASH';
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $v = $rec->{vms}{$vm};
            next unless ref $v eq 'HASH' && ref $v->{disks} eq 'HASH';
            next if $NOT_RUNNING{ $v->{state} // '' };
            my @disks;
            for my $d (sort keys %{ $v->{disks} }) {
                my $disk = $v->{disks}{$d};
                next unless ref $disk eq 'HASH' && ref $disk->{remote} eq 'ARRAY';
                my @remote = grep { ref $_ eq 'HASH' } @{ $disk->{remote} };
                next unless grep { $self->_is_here($_) } @remote;
                push @disks, { name => $d, disk => $disk, remote => \@remote };
            }
            push @cand, { workload => $wl, vm => $vm, compute => $v->{host}, disks => \@disks } if @disks;
        }
    }
    return (\@cand, \@bad);
}

# running($cand): (1|0, $refusal_line): does the guest run on its compute host now?
sub running ($self, $cand, $mac) {
    my ($vm, $host) = @$cand{qw(vm compute)};
    my $r = $self->_call($mac, 'vm-status', $vm);
    return (0) if $r->{rc} == 4;    # not defined there
    return (undef, "$vm on $host: vm-status exited $r->{rc} ("
        . (HPS::IssueHeal::result_line($r) || 'no output') . '); the state of the guest is unknown') if $r->{rc} != 0;
    my $p = HPS::GuestHeal::parse_status($r->{stdout}, $vm);
    return (undef, "$vm on $host: vm-status printed no VM line; the state of the guest is unknown") unless $p;
    return ($p->{state} eq 'shut off' ? 0 : 1);
}

# in_sync($specs, $stdout): {spec => 1} of the legs that are active members in sync
sub in_sync ($specs, $stdout) {
    my %ok;
    my %miss = map { $_ => 1 } HPS::IssueHeal::missing_legs($specs, $stdout);
    my ($state) = reverse(($stdout // '') =~ /^MIRROR \S+ (\S+)\s*$/mg);
    for my $s (@$specs) {
        if (($stdout // '') =~ /^LEGSTATE \Q$s\E session=\S+ device=\S+ member=(\S+)/m) { $ok{$s} = 1 if $1 eq 'in-sync' }
        else { $ok{$s} = 1 if !$miss{$s} && ($state // '') eq 'clean' }
    }
    return \%ok;
}

# why the storage host of a leg cannot be counted on, or undef when it can
sub _host_why ($self, $ref) {
    my $mac = $self->_find($ref);
    return "its storage host $ref is not in the registry" unless defined $mac;
    my $st = eval { $self->{registry}->host_get($mac, 'storage_state') };
    return "its storage host $ref is down" if defined $st && $st eq 'down';
    return "its storage host $ref does not answer" unless $self->_reaches($mac);
    return;
}

sub check ($self) {
    my (@consumers, @degraded, @refusals, @notes);
    my ($cand, $bad) = $self->candidates;
    push @refusals, @$bad;
    for my $cd (@$cand) {
        my ($vm, $host) = @$cd{qw(vm compute)};
        my $mac = $self->_find($host);
        unless (defined $mac) {
            push @refusals, "$vm on " . ($host // '?') . ": its compute host is not in the registry; the state of the guest is unknown";
            next;
        }
        unless ($self->_reaches($mac)) {
            my $off = $self->_powered_off($mac);
            if (defined $off) {
                push @notes, "$vm on $host: not asked, $host was powered off at $off";
                next;
            }
            push @refusals, "$vm on $host: its compute host does not answer; the state of the guest is unknown";
            next;
        }
        my ($up, $why) = $self->running($cd, $mac);
        if (!defined $up) { push @refusals, $why; next }
        next unless $up;
        for my $dk (@{ $cd->{disks} }) {
            my ($d, $disk, $remote) = @$dk{qw(name disk remote)};
            push @consumers, { guest => $vm, workload => $cd->{workload}, compute => $host, disk => $d };
            my @specs = ref $disk->{legs} eq 'ARRAY' ? @{ $disk->{legs} } : ();
            my @here = grep { $self->_is_here($_) } @$remote;
            my %here_iqn = map { $_->{iqn} => 1 } grep { defined $_->{iqn} } @here;
            unless (@specs) {
                push @refusals, "$vm on $host: disk $d has no leg list in its record; its other legs are unknown";
                next;
            }
            my @other = grep { my $s = $_; !grep { $s =~ /:\Q$_\E\z/ } keys %here_iqn } @specs;
            unless (@other) {
                push @refusals, "$vm on $host: disk $d has its one leg on $self->{label}; taking $self->{label} down removes its last leg";
                next;
            }
            my $mirror = $here[0]{mirror};
            unless (defined $mirror && length $mirror) {
                push @refusals, "$vm on $host: disk $d records no mirror name; its other legs are unknown";
                next;
            }
            my $m = $self->_call($mac, 'mirror-status', $mirror);
            if ($m->{rc} != 0) {
                push @refusals, "$vm on $host: mirror-status $mirror exited $m->{rc} ("
                    . (HPS::IssueHeal::result_line($m) || 'no output') . "); the state of disk $d is unknown";
                next;
            }
            my $ok = in_sync(\@specs, $m->{stdout});
            my (@good, @why);
            for my $s (@other) {
                my ($r) = grep { defined $_->{iqn} && $s =~ /:\Q$_->{iqn}\E\z/ } @$remote;
                my $where = $r ? $r->{host} : ($s =~ /\Aiscsi:/ ? undef : $host);
                my $name = defined $where ? $where : 'a host that is not recorded';
                if (!$ok->{$s}) { push @why, "the leg on $name is not in sync"; next }
                if (!defined $where) { push @why, 'the storage host of a leg is not recorded'; next }
                my $hw = $r ? $self->_host_why($where) : undef;
                if (defined $hw) { push @why, $hw; next }
                push @good, $name;
            }
            if (@good) {
                push @degraded, "$vm on $host: $d runs on its leg on $good[0] until $self->{label} is back";
            }
            else {
                push @refusals, "$vm on $host: disk $d would lose its last in-sync leg: " . join('; ', @why);
            }
        }
    }
    return { consumers => \@consumers, degraded => \@degraded, refusals => \@refusals, notes => \@notes };
}

# The time (UTC text) a compute host was powered off cleanly by hps-node power-off, or undef. Used only for a host that
# does not answer: powered_off_at is set by HPS::Node::power_off and removed at the next network boot and at pairing
# (ipxe-menu-functions.sh, ctrl-exec-functions.sh), and poweroff_last says the power-off ended down (off, inferred, forced).
sub _powered_off ($self, $mac) {
    my $reg = $self->{registry};
    my $at = eval { $reg->host_exists($mac, 'powered_off_at') ? $reg->host_get($mac, 'powered_off_at') : undef };
    return unless defined $at && length $at;
    my $last = eval { $reg->host_exists($mac, 'poweroff_last') ? $reg->host_get_json($mac, 'poweroff_last') : undef };
    return unless ref $last eq 'HASH' && defined $last->{result} && $last->{result} =~ /\A(?:off|inferred|forced)\z/;
    return $at =~ /\A\d{9,11}\z/ ? POSIX::strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($at)) : $at;
}

1;
