package HPS::Node;
# IPS-side node power control. power_off() shuts a node down so that its data
# is safe: storage down (HPS::Storage 'down'), then the node script
# node-poweroff over ctrl-exec (systemctl poweroff; the node's own shutdown unit
# stops guests and mirrors and exports the pools), then it waits for the BMC to
# report Off (hps-bmc, IPS-08) and forces power off only after force_after
# seconds (default: 120 plus an allowance per group of machines the host runs,
# force_limit; the first log line states it), logged as a fault, and then polls the BMC for up to the cluster key
# bmc_power_settle_seconds (60) for it to read off: a BMC that accepted the
# force-off but still reads on at the limit is a fault of its own (result
# not-done, exit 8, issue power-off-not-done). With no BMC driver it waits, within the same limit, until
# the host is observably down: the parent of a host VM reports the VM shut off (result off), else the
# agent and the address both stay silent at two looks (result inferred, exit 0, said to be inferred);
# a host still up at the limit is result no-bmc, exit 7, power state not confirmed. net_up() gives a NixOS host its
# addresses on the storage and transit VLANs (net-vlan-address per network),
# then, on a transit host, builds the layout's vxlan networks
# (net-vxlan-ensure, HPS::Vxlan) and refreshes the other transit hosts' peers.
# One net-up at a time per host: net_up holds an flock on
# <jobs>/run/net-up-<mac>.lock (IPS-34 item 7: the pairing job and an operator
# net-up raced and each failed to create the other's interface).
#
# Every collaborator is injectable (storage, runner, bmc, logger, now, sleep) so
# the sequence is testable without a node, a BMC or a clock.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use POSIX qw(strftime);
use JSON::PP;
use Fcntl qw(:flock);
use File::Path qw(make_path);
use HPS::Jobs ();
use HPS::Registry;
use HPS::Storage;
use HPS::BMC ();
use HPS::Issues ();
use HPS::ClusterConfig ();
use HPS::Log ();
use HPS::Event ();
use HPS::NodeAnswer ();
use HPS::Vxlan ();
use HPS::Workload::List ();

our $DEFAULT_FORCE_AFTER = 120;

# Result codes of power_off(): the CLI's exit status.
our %CODE = (off => 0, inferred => 0, restart => 0, failed => 1, forced => 6, 'no-bmc' => 7, 'not-done' => 8);

# new(host => MAC|HOSTNAME, registry => $reg, storage => $obj (has run('down')),
#     runner => $obj (call(mac, script, args)), bmc => $obj (run($action, $host)),
#     logger => sub ($level, $msg), now => sub, sleep => sub ($s), poll => SECONDS,
#     pinger => sub ($ip) (1 answers, 0 silent, undef cannot tell; default ping -c 1),
#     workload => HPS::Workload (reads the machines running on the host; default built from the registry),
#     lock_dir => DIR (net-up locks; default the jobs run/ dir),
#     lock_wait => SECONDS (how long net_up waits for another net-up; 300))
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    my $log = $opt{logger} // \&_default_logger;
    my $self = bless {
        host     => $opt{host},
        registry => $reg,
        logger   => $log,
        now      => $opt{now} // sub { time },
        sleep    => $opt{sleep} // sub ($s) { sleep $s },
        poll     => $opt{poll} // $ENV{HPS_NODE_POLL} // 5,
        bmc      => $opt{bmc} // HPS::Node::Bmc->new,
        pinger   => $opt{pinger} // \&_icmp_ping,
        lock_dir => $opt{lock_dir},
        workload => $opt{workload},
        lock_wait => $opt{lock_wait} // $ENV{HPS_NODE_LOCK_WAIT} // 300,
    }, $class;
    $self->{storage} = $opt{storage} // HPS::Storage->new(host => $opt{host}, registry => $reg, logger => $log);
    $self->{runner}  = $opt{runner}  // HPS::Storage::Runner::HpsRun->new;
    $self->{mac}     = $self->{storage}->mac;
    return $self;
}

sub mac ($self) { return $self->{mac} }

sub _default_logger ($level, $msg) {
    print STDERR "hps-node: $msg\n";
    return if $ENV{HPS_NODE_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-node: $msg");
    };
    return;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

sub _record ($self, $result, $detail) {
    my $at = strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($self->{now}->()));
    eval { $self->{registry}->host_set($self->{mac}, 'poweroff_last', { result => $result, at => $at, detail => $detail }) };
    return;
}

# The BMC power state: 'on', 'off' or 'unknown'; undef when there is no driver
# (command missing, or exit 5 "not supported by this device").
sub _power ($self) {
    my $r = $self->{bmc}->run('status', $self->{host}, '--json');
    return if $r->{missing} || $r->{rc} == 5;
    return 'unknown' if $r->{rc} != 0;
    my $doc = eval { JSON::PP->new->decode($r->{stdout}) };
    my $p = ref $doc eq 'HASH' ? $doc->{power} : undef;
    return defined $p && $p =~ /^(?:on|off)$/ ? $p : 'unknown';
}

# Poll until the BMC says off or the deadline passes. Returns 'off', 'timeout'
# or 'no-bmc'.
sub _wait_off ($self, $force_after) {
    my $deadline = $self->{now}->() + $force_after;
    while (1) {
        my $p = $self->_power;
        return 'no-bmc' unless defined $p;
        $self->_log('info', "BMC power state: $p");
        $self->{last_state} = $p;
        return 'off' if $p eq 'off';
        return 'timeout' if $self->{now}->() >= $deadline;
        $self->{sleep}->($self->{poll});
    }
}

# One ICMP echo, the default pinger: 1 answered, 0 silent, undef when ping cannot be run.
sub _icmp_ping ($ip) {
    return unless defined $ip && $ip =~ /\A[0-9]{1,3}(?:\.[0-9]{1,3}){3}\z/;
    my $ok = open(my $h, '-|', 'ping', '-c', '1', '-W', '1', $ip);
    return unless $ok;
    1 while <$h>;
    close $h;
    return $? == 0 ? 1 : 0;
}

# What the parent says about this host when it is a host VM of a layer host: the libvirt state word
# of the VM (shut_off, running, ...) from the parent's host-vm-status, or undef when the host record
# has no bootstrap_host, the parent has no host VM with this MAC, or the parent cannot be asked.
sub _parent_vm_state ($self) {
    my ($reg, $mac) = @$self{qw(registry mac)};
    my $p = eval { $reg->host_get($mac, 'bootstrap_host') };
    return unless defined $p && length $p;
    my $list = eval { $reg->host_exists($p, 'host_vms') ? $reg->host_get_json($p, 'host_vms') : undef };
    return unless ref $list eq 'ARRAY';
    my ($rec) = grep { ref $_ eq 'HASH' && ($_->{registry_mac} // '') eq $mac && defined $_->{name} } @$list;
    return unless $rec;
    my $r = eval { $self->{runner}->call(mac => $p, script => 'host-vm-status', args => [], input => undef) };
    return unless $r && $r->{rc} == 0;
    my $name = $rec->{name};
    return ($r->{stdout} // '') =~ /^HOST-VM name=\Q$name\E\s.*\bvm=(\S+)/m ? $1 : undef;
}

# With no BMC: poll until the host is observably down or the limit passes. Returns 'parent' (the parent
# reports the VM shut off), 'inferred' (no parent answer to go by; the agent and the address were both
# silent at two looks in a row) or 'timeout'. Nothing is forced. A parent that answers decides alone: a
# VM it reports running is waited for, whatever the ping says. A look that cannot tell (no address
# on the record, no ping command, a runner that cannot ping) never counts as silence.
sub _wait_down ($self, $limit) {
    my $deadline = $self->{now}->() + $limit;
    my $silent = 0;
    while (1) {
        my $vm = $self->_parent_vm_state;
        if (defined $vm) {
            $self->_log('info', "the parent reports the VM $vm");
            return 'parent' if $vm eq 'shut_off';
            $silent = 0;
        } else {
            my $agent = $self->{runner}->can('ping') ? ($self->{runner}->ping($self->{mac}) ? 1 : 0) : undef;
            my $ip    = eval { $self->{registry}->host_get($self->{mac}, 'IP') };
            my $net   = defined $ip && length $ip ? $self->{pinger}->($ip) : undef;
            if (defined $agent && defined $net && !$agent && !$net) {
                $self->_log('info', "the agent and the address $ip do not answer");
                return 'inferred' if ++$silent >= 2;
            } else {
                $silent = 0;
            }
        }
        return 'timeout' if $self->{now}->() >= $deadline;
        $self->{sleep}->($self->{poll});
    }
}

# The settle limit after an accepted force-off: the argument, else the cluster
# key bmc_power_settle_seconds (default 60).
sub _settle_seconds ($self, $given) {
    return $given if defined $given;
    my ($v, $warn) = HPS::BMC::settle_seconds(registry => $self->{registry});
    $self->_log('warning', $warn) if $warn;
    return $v;
}

# The BMC accepted a force-off but the host is still on at the settle limit: the
# cluster must say so. One issue per host (kind power-off-not-done), urgent.
sub _open_not_done_issue ($self, $summary, $detail) {
    my $short = HPS::Registry::short_name($self->{registry}->host_exists($self->{mac}, 'HOSTNAME')
        ? $self->{registry}->host_get($self->{mac}, 'HOSTNAME') : $self->{mac});
    eval {
        HPS::Issues->new(registry => $self->{registry}, now => $self->{now}, logger => sub ($l, $m) { $self->_log($l, $m) })
            ->open_issue(kind => 'power-off-not-done', fields => { host => $short }, key_fields => ['host'],
                severity => 'urgent', by => 'hps-node', summary => $summary, detail => $detail);
        1;
    } or $self->_log('warning', "power-off $self->{host}: the power-off-not-done issue was not opened: " . (ref $@ && $@->can('message') ? $@->message : $@ =~ s/\s+\z//r));
    return;
}

# A cluster integer key, or its default with a warning in the log.
sub _int_key ($self, $key, $default, $min, $max) {
    my $reg = $self->{registry};
    my $cl  = eval { $reg->active_cluster };
    my $raw = defined $cl ? eval { $reg->cluster_get($cl, $key) } : undef;
    require HPS::BootReady;
    my ($v, $warn) = HPS::BootReady::int_setting($raw, $default, $min, $max, $key);
    $self->_log('warning', $warn) if $warn;
    return $v;
}

# The machines running on the host as the workload records say (HPS::Workload::Autostart::survey,
# the list the autostart uses; the node is not asked): [{priority, provides_storage}, ...], or
# (undef, why) when the records cannot be read.
sub _running_machines ($self) {
    require HPS::Workload;
    require HPS::Workload::Autostart;
    my $s = eval {
        my $wl = $self->{workload} // HPS::Workload->new(registry => $self->{registry}, now => $self->{now}, logger => sub { });
        HPS::Workload::Autostart::survey($wl, $self->{mac});
    };
    return (undef, ($@ ? (ref $@ && $@->can('message') ? $@->message : "$@") =~ s/\s+\z//r : 'unreadable')) unless $s;
    return (undef, $s->{problems}[0]) if @{ $s->{problems} };
    return $s->{running};
}

# force_limit(): the seconds power_off waits for the host to read off before it forces the power off,
# and why. The node stops the machines of one group (the same priority and storage role) at the same
# time and the groups one after the other (node-manager/nixos-26/boot/hps-shutdown-storage.sh), each
# group within power_off_guest_stop_seconds: limit = power_off_wait_seconds (120) + groups *
# power_off_guest_stop_seconds (120), at most power_off_wait_max_seconds (1800). A host with no machine
# keeps power_off_wait_seconds. When the records cannot be read the limit is the maximum: waiting too
# long costs nothing once the host is off, forcing too soon loses data.
sub force_limit ($self) {
    my $base = $self->_int_key('power_off_wait_seconds', $DEFAULT_FORCE_AFTER, 0, 1800);
    my $per  = $self->_int_key('power_off_guest_stop_seconds', 120, 1, 1800);
    my $max  = $self->_int_key('power_off_wait_max_seconds', 1800, 60, 7200);
    my ($run, $why) = $self->_running_machines;
    return ($max, "the machines on the host cannot be read ($why), so the longest wait") unless $run;
    my %group = map { ("$_->{priority}/" . ($_->{provides_storage} ? 1 : 0) => 1) } @$run;
    my $n = @$run;
    my $g = keys %group;
    return ($base, 'no machines running on the host') unless $n;
    my $total = $base + $g * $per;
    my $note = sprintf('%d machine%s in %d stop group%s', $n, $n == 1 ? '' : 's', $g, $g == 1 ? '' : 's');
    return ($max, "$note; capped at power_off_wait_max_seconds") if $total > $max;
    return ($total, $note);
}

sub _force_off ($self) {
    my $r = $self->{bmc}->run('force-off', $self->{host});
    return 0 if $r->{missing};
    $self->_log('error', "hps-bmc force-off exited $r->{rc}") if $r->{rc} != 0;
    return $r->{rc} == 0;
}

# _pool_evidence(): why the host is taken to hold a pool, or undef when it holds none. `storage down` only
# unexports the host's iSCSI targets and then records storage_state=down (HPS::Storage::_steps_down); it needs a
# pool name (the recorded one, else the active cluster) and, on a host that never had a pool, would record a
# pool state that does not exist. A base host that only carries machines' disks has none of these keys.
sub _pool_evidence ($self) {
    my ($reg, $mac) = @$self{qw(registry mac)};
    my $get = sub { my $v = eval { $reg->host_get($mac, $_[0]) }; return defined $v ? $v : '' };
    return 'storage_pool is recorded' if length $get->('storage_pool');
    return 'storage_exports is recorded' if eval { $reg->host_exists($mac, 'storage_exports') };
    return 'storage_state is up' if $get->('storage_state') eq 'up';
    return;
}

# power_off(force_after => SECONDS, restart => 1): returns {result => off|forced|no-bmc|failed|restart,
# message}. 'failed' means the node was not (confirmed) powered off by a clean
# path and was not forced: the message says which step.
#
# restart => 1 is the same orderly shutdown (storage down, node-poweroff --restart: the node ends in
# systemctl reboot, queued a few seconds ahead so the answer gets back first), but the host is NOT
# marked powered off (it is coming back; powered_off_at would hide it from placement and the monitor,
# and a host from its own disk does not clear it for 300 s) and nothing waits for it to go down: the BMC
# is not read and never forced, and the call returns at once with result 'restart' (exit 0), so a boot
# server that runs on the host itself gets its answer out before it stops. No key is recorded except
# poweroff_last (result restart). force_after is accepted and unused.
sub power_off ($self, %a) {
    my $host = $self->{host};
    return $self->_restart(%a) if $a{restart};
    my ($force_after, $why) = defined $a{force_after} ? ($a{force_after}, 'given with --force-after') : $self->force_limit;
    $self->_log('info', "power-off $host: waits up to $force_after s before forcing: $why");
    my $pool_why = $self->_pool_evidence;
    my $ok = 1;
    if (defined $pool_why) {
        $self->_log('info', "power-off $host: storage down ($pool_why)");
        $ok = eval { $self->{storage}->run('down'); 1 };
    } else {
        $self->_log('info', "power-off $host: no storage pool recorded and none imported (no storage_pool, storage_exports or storage_state up on the host record): storage down skipped");
    }
    unless ($ok) {
        my $e = $@;
        my $m = ref $e && $e->can('message') ? $e->message : $e;
        $m =~ s/\s+\z//;
        # a refusal of storage down (running guests would lose their last leg) stops here with the verb's own words and its exit code (3)
        my $refused = ref $e && $e->can('kind') && $e->kind eq 'refused' ? 1 : 0;
        $self->_log('error', "power-off $host: storage down " . ($refused ? 'refused' : 'failed') . ": $m; the node is not powered off");
        $self->_record('failed', "storage down: $m");
        return { result => 'failed', message => $m, code => 3 } if $refused && $m =~ /\Adown refused for /;
        return { result => 'failed', message => "storage down failed: $m" };
    }
    # Off on purpose: the flag goes in before the node is told, so the monitor does not see a
    # node that stopped answering as unreachable. It is removed again when the power-off fails;
    # the node's next network boot or pairing removes it too.
    my $flagged = eval { $self->{registry}->host_set($self->{mac}, 'powered_off_at', $self->{now}->()); 1 };
    $self->_log('warning', "power-off $host: cannot record powered_off_at; the monitor may report the node unreachable") unless $flagged;
    $self->_log('info', "power-off $host: node-poweroff");
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'node-poweroff', args => [], input => undef);
    if ($r->{rc} != 0) {
        eval { $self->{registry}->host_unset($self->{mac}, 'powered_off_at') } if $flagged;
        my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
        $self->_log('error', "power-off $host: node-poweroff exited $r->{rc}" . (length $last ? ": $last" : ''));
        $self->_record('failed', "node-poweroff exit $r->{rc}");
        return { result => 'failed', message => "node-poweroff exited $r->{rc}" };
    }
    my $w = $self->_wait_off($force_after);
    if ($w eq 'no-bmc') {
        $self->_log('info', "power-off $host: no BMC driver; waiting up to $force_after s for the host to be observably down (its parent's VM state, else its agent and address)");
        my $d = $self->_wait_down($force_after);
        if ($d eq 'parent') {
            $self->_log('info', "power-off $host: the parent reports the VM shut off");
            $self->_record('off', 'the parent reports the VM shut off');
            return { result => 'off', message => 'node is off (its parent reports the VM shut off)' };
        }
        if ($d eq 'inferred') {
            $self->_log('warning', "power-off $host: the agent and the address no longer answer; no BMC, so off is inferred, not confirmed");
            $self->_record('inferred', 'agent and address silent at two looks; no BMC');
            return { result => 'inferred', message => 'node no longer answers; no BMC, so off is inferred, not confirmed' };
        }
        $self->_log('warning', "power-off $host: no BMC driver; poweroff was requested, still not observed down after $force_after s, power state not confirmed");
        $self->_record('no-bmc', "poweroff requested; no BMC driver; not observed down after $force_after s");
        return { result => 'no-bmc', message => "poweroff requested on the node; no BMC driver, and the host was not observed down within $force_after s, so power state is not confirmed" };
    }
    if ($w eq 'off') {
        $self->_log('info', "power-off $host: BMC reports off");
        $self->_record('off', 'clean');
        return { result => 'off', message => 'node is off (clean shutdown)' };
    }
    $self->_log('error', "FAULT power-off $host: not off after $force_after s; forcing power off through the BMC");
    unless ($self->_force_off) {
        eval { $self->{registry}->host_unset($self->{mac}, 'powered_off_at') } if $flagged;
        $self->_record('failed', "not off after $force_after s; force-off failed");
        return { result => 'failed', message => "not off after $force_after s and the BMC force-off failed" };
    }
    # The BMC takes seconds to carry out a forced power-off it accepted (iLO 4, lab
    # 2026-12-02: read once at once, it still said on): poll for the settle limit.
    my $settle = $self->_settle_seconds($a{settle});
    my $t0 = $self->{now}->();
    $self->{last_state} = 'unknown';
    my $s = $self->_wait_off($settle);
    my $took = $self->{now}->() - $t0;
    if ($s eq 'off') {
        $self->_log('error', "FAULT power-off $host: forced; BMC reads off after $took s");
        $self->_record('forced', "not off after $force_after s; BMC force-off sent; BMC reads off after $took s");
        return { result => 'forced', message => "not off after $force_after s: forced off through the BMC, BMC reads off after $took s (fault)" };
    }
    my $state = $s eq 'no-bmc' ? 'unknown' : $self->{last_state};
    if ($state eq 'unknown') {
        # The force-off was accepted but the BMC could not be read afterwards: the
        # state is not confirmed either way, so this is not claimed as "not done".
        $self->_log('error', "FAULT power-off $host: forced; the BMC power state could not be read for $settle s after the force-off");
        $self->_record('forced', "not off after $force_after s; BMC force-off sent; power state unreadable afterwards");
        return { result => 'forced', message => "not off after $force_after s: forced off through the BMC, but its power state could not be read afterwards (not confirmed) (fault)" };
    }
    eval { $self->{registry}->host_unset($self->{mac}, 'powered_off_at') } if $flagged;
    $self->_log('error', "FAULT power-off $host: the BMC accepted the force-off but did not carry it out: it still reads $state after $settle s");
    $self->_record('not-done', "not off after $force_after s; BMC force-off accepted; BMC still reads $state after $settle s");
    $self->_open_not_done_issue("$host: the BMC accepted a force-off but the host still reads $state after $settle s",
        "hps-node power-off: not off after $force_after s, force-off accepted, BMC reads $state after $settle s; the host may still be running");
    return { result => 'not-done', message => "not off after $force_after s: the BMC accepted the force-off but did not carry it out, it still reads $state after $settle s (fault)" };
}

# _restart(): the restart form of power_off; see there.
sub _restart ($self, %a) {
    my $host = $self->{host};
    $self->_log('info', "restart $host: storage down, then node-poweroff --restart (no powered_off_at mark; the BMC is not waited on)");
    my $pool_why = $self->_pool_evidence;
    my $ok = 1;
    if (defined $pool_why) {
        $self->_log('info', "restart $host: storage down ($pool_why)");
        $ok = eval { $self->{storage}->run('down'); 1 };
    } else {
        $self->_log('info', "restart $host: no storage pool recorded and none imported (no storage_pool, storage_exports or storage_state up on the host record): storage down skipped");
    }
    unless ($ok) {
        my $e = $@;
        my $m = ref $e && $e->can('message') ? $e->message : $e;
        $m =~ s/\s+\z//;
        my $refused = ref $e && $e->can('kind') && $e->kind eq 'refused' ? 1 : 0;
        $self->_log('error', "restart $host: storage down " . ($refused ? 'refused' : 'failed') . ": $m; the node is not restarted");
        $self->_record('failed', "storage down: $m");
        return { result => 'failed', message => $m, code => 3 } if $refused && $m =~ /\Adown refused for /;
        return { result => 'failed', message => "storage down failed: $m" };
    }
    $self->_log('info', "restart $host: node-poweroff --restart");
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'node-poweroff', args => ['--restart'], input => undef);
    if ($r->{rc} != 0) {
        my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
        $self->_log('error', "restart $host: node-poweroff --restart exited $r->{rc}" . (length $last ? ": $last" : ''));
        $self->_record('failed', "node-poweroff --restart exit $r->{rc}");
        return { result => 'failed', message => "node-poweroff exited $r->{rc}" };
    }
    $self->_log('info', "restart $host: restart queued on the node; it stops its machines and storage, then reboots from its disk");
    $self->_record('restart', 'restart queued on the node');
    return { result => 'restart', message => 'restart queued on the node: it shuts down in order and starts again from its disk (not waited for; not marked powered off)' };
}

#=== net-up: host addresses on the storage and transit VLANs ====================

our $TRANSIT_MTU = $HPS::ClusterConfig::TRANSIT_MTU;    # the transit VLAN is jumbo (plans/networking.md)

sub _cluster_val ($self, $c, $key) {
    my $reg = $self->{registry};
    return $reg->cluster_exists($c, $key) ? $reg->cluster_get($c, $key) : undef;
}

sub _host_val ($self, $key) {
    my $reg = $self->{registry};
    return $reg->host_exists($self->{mac}, $key) ? $reg->host_get($self->{mac}, $key) : undef;
}

# net_plan(): the networks this host gets an address on, from the registry and
# the address rule (HPS::ClusterConfig::vlan_host_address). Storage networks
# (each network_storage_vlan<N>_subnet) for TYPE SCH or TCH; layout networks of
# purpose transit for TYPE TCH. Returns {mac, ip, prefix, link => {ifname,
# driver, speed} (the boot NIC as audited, or undef), networks => [{name,
# vlan, subnet, address, prefix, mtu, script, args} or {name, ..., refused =>
# reason}]}. Dies (HPS::Keysafe::Error refused) when the host as a whole cannot
# take part: not a NixOS host, or no provisioning address.
# Every storage and transit network is refused when the boot NIC's audited link
# speed is below the cluster key network_min_link_mbps (default 1000; 0 turns
# the check off; an unknown speed is allowed): IPS-34 item 12, s3's tch-004
# (rtl8139, 100 Mb/s) saturated during a mirror resync and dropped its iSCSI
# leg. The refusal names the NIC, its speed and the key.
# On a TCH, after the transit networks, one entry per vxlan layout network
# (kind vxlan, vni, bridge, over, local, peers, script net-vxlan-ensure, args;
# HPS::Vxlan::host_plan), and `refresh`: the same call for every other transit
# host with an address on the transit network ({mac, host, name, vni, script,
# args} or {..., refused}), so their peer lists include this host. A host that
# joins or leaves is seen by every other on its next pairing.
sub net_plan ($self) {
    my $reg  = $self->{registry};
    my $host = $self->{host};
    my $c    = $reg->active_cluster;
    my $os   = $self->_host_val('os_id') // '';
    my (undef, $os_name) = split /:/, $os;
    _net_fail('refused', "$host: os_id '$os' is not a NixOS system; net-up drives NixOS nodes only")
        unless defined $os_name && $os_name eq 'nixos';
    my %type = map { $_ => 1 } split /,/, ($self->_host_val('TYPE') // '');
    my $ip = $self->_host_val('IP');
    _net_fail('refused', "$host: no provisioning address (host key IP)") unless defined $ip && length $ip;
    my $prefix = HPS::ClusterConfig::prefix_of_netmask($self->_host_val('NETMASK'));
    if (!defined $prefix) {
        my $cidr = $self->_cluster_val($c, 'network_cidr') // '';
        ($prefix) = $cidr =~ m{/([0-9]{1,2})\z};
    }
    _net_fail('refused', "$host: no provisioning prefix (host key NETMASK or cluster key network_cidr)") unless defined $prefix;
    my @nets;
    my %vlans;
    if ($type{SCH} || $type{TCH}) {
        my $mtu = $self->_cluster_val($c, 'network_storage_mtu') // 1500;
        my @vl  = sort { $a <=> $b } map { /^network_storage_vlan([0-9]+)_subnet\z/ ? $1 : () } $reg->cluster_list($c);
        for my $v (@vl) {
            push @nets, { name => "storage-vlan$v", purpose => 'storage', vlan => $v, mtu => $mtu,
                subnet  => $self->_cluster_val($c, "network_storage_vlan${v}_subnet"),
                gateway => $self->_cluster_val($c, "network_storage_vlan${v}_gateway") };
        }
    }
    if ($type{TCH}) {
        my $layout = $reg->cluster_exists($c, 'network_layout') ? eval { $reg->cluster_get_json($c, 'network_layout') } : undef;
        $layout = {} unless ref $layout eq 'HASH';
        for my $name (sort keys %$layout) {
            my $n = $layout->{$name};
            next unless ref $n eq 'HASH' && ($n->{purpose} // '') eq 'transit';
            push @nets, { name => $name, purpose => 'transit', vlan => $n->{vlan}, mtu => HPS::ClusterConfig::transit_mtu($n), subnet => $n->{cidr} };
        }
    }
    my $link = $self->_boot_link;
    my $slow = $self->_slow_link($c, $link);
    for my $n (grep { !$_->{kind} } @nets) {
        if ($slow) { $n->{refused} = $slow; next }
        my $v = $n->{vlan};
        if (!defined $v || ref $v || $v !~ /^[1-9][0-9]{0,3}\z/ || $v > 4094) {
            $n->{refused} = 'no VLAN (1-4094): an untagged network needs a NIC of its own';
            next;
        }
        if ($vlans{$v}) {
            $n->{refused} = "VLAN $v is also network $vlans{$v}";
            next;
        }
        $vlans{$v} = $n->{name};
        my ($addr, $why) = HPS::ClusterConfig::vlan_host_address($ip, $prefix, $n->{subnet}, gateway => $n->{gateway});
        if (!defined $addr) { $n->{refused} = $why; next }
        my ($tp) = $n->{subnet} =~ m{/([0-9]+)\z};
        $n->{address} = $addr;
        $n->{prefix}  = $tp + 0;
        $n->{script}  = 'net-vlan-address';
        $n->{args}    = [ 'boot', "$v", "$addr/$tp", '--mtu', "$n->{mtu}" ];
    }
    my @refresh;
    if ($type{TCH}) {
        my %transit = map { $_->{name} => $_ } grep { ($_->{purpose} // '') eq 'transit' } @nets;
        for my $x (HPS::Vxlan::host_plan($reg, $self->{mac}, cluster => $c)) {
            my $t = $transit{ $x->{over} // '' };
            $x->{kind} = 'vxlan';
            $x->{refused} //= "its transit network '$x->{over}' is refused: $t->{refused}" if $t && $t->{refused};
            push @nets, $x;
        }
        my %others;
        for my $x (grep { ($_->{kind} // '') eq 'vxlan' && !$_->{refused} } @nets) {
            for my $h (HPS::Vxlan::transit_hosts($reg, $c, $self->_layout_entry($c, $x->{over}))) {
                $others{ $h->{mac} } //= $h if $h->{mac} ne $self->{mac} && defined $h->{address};
            }
        }
        for my $m (sort keys %others) {
            for my $x (HPS::Vxlan::host_plan($reg, $m, cluster => $c)) {
                push @refresh, { %$x, mac => $m, host => $others{$m}{name} };
            }
        }
    }
    return { mac => $self->{mac}, ip => $ip, prefix => $prefix + 0, link => $link, networks => \@nets, refresh => \@refresh };
}

# _boot_link(): the boot NIC's audit entry {ifname, driver, speed} from the
# host key `macs` (the NIC of boot_mac_last, else of the host key), or undef
# when the audit has no such entry. speed is Mb/s as the audit read it, or
# undef when the audit could not read it (a virtio NIC, a link that was down).
sub _boot_link ($self) {
    my $reg  = $self->{registry};
    my $boot = eval { HPS::Registry::normalise_mac($self->_host_val('boot_mac_last') // $self->{mac}) } // $self->{mac};
    my $macs = $reg->host_exists($self->{mac}, 'macs') ? eval { $reg->host_get_json($self->{mac}, 'macs') } : undef;
    return unless ref $macs eq 'ARRAY';
    for my $e (@$macs) {
        next unless ref $e eq 'HASH';
        my $m = eval { HPS::Registry::normalise_mac($e->{mac}) };
        next unless defined $m && $m eq $boot;
        my $speed = $e->{speed};
        $speed = undef unless defined $speed && !ref $speed && $speed =~ /^[0-9]+\z/ && $speed > 0;
        return { ifname => $e->{ifname} // '?', driver => $e->{driver} // 'unknown driver', speed => $speed };
    }
    return;
}

# _slow_link($cluster, $link): the refusal reason when the boot NIC's audited
# speed is below network_min_link_mbps, else undef.
sub _slow_link ($self, $c, $link) {
    return unless $link && defined $link->{speed};
    my $min = $self->_cluster_val($c, 'network_min_link_mbps');
    $min = 1000 unless defined $min && $min =~ /^[0-9]+\z/;
    return if $min == 0 || $link->{speed} >= $min;
    return "the boot NIC $link->{ifname} ($link->{driver}) is $link->{speed} Mb/s, below the cluster's network_min_link_mbps $min"
        . " (hps-cluster-config set network_min_link_mbps $link->{speed} allows it)";
}

sub _layout_entry ($self, $c, $name) {
    my $reg = $self->{registry};
    my $layout = $reg->cluster_exists($c, 'network_layout') ? eval { $reg->cluster_get_json($c, 'network_layout') } : undef;
    return ref $layout eq 'HASH' ? $layout->{ $name // '' } : undef;
}

sub _net_fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# net_up(dry_run => 0|1, wait => SECONDS): apply net_plan() through the runner,
# one node call per network (net-vlan-address, then net-vxlan-ensure for the
# vxlan networks). With wait, the node's agent is pinged first (bounded by
# wait), as after pairing. Returns the plan with result (ok | refused | failed)
# and per network rc/stderr; result is the worst of the networks (failed over
# refused over ok). A refused network is not called, nor a vxlan network whose
# transit network's call failed. Then the refresh calls on the other transit
# hosts: their outcome is logged and kept per entry (rc, summary, error) and
# never changes the result, because a host that is down gets its peers when it
# next pairs.
# Locks (_net_lock): this host's for its own calls, then each refreshed host's
# for its refresh call, one at a time, so two net-ups never wait on each other
# in a cycle. A net-up that cannot get this host's lock within lock_wait fails
# (kind 'failed'); a refresh that cannot get its host's lock is skipped with a
# warning.
sub net_up ($self, %a) {
    my $plan = $self->net_plan;
    my $host = $self->{host};
    $plan->{dry_run} = 1 if $a{dry_run};
    my @nets = @{ $plan->{networks} };
    my $result = 'ok';
    for my $n (grep { $_->{refused} } @nets) {
        $self->_log('warning', "net-up $host: $n->{name} refused: $n->{refused}");
        $result = 'refused';
    }
    if ($a{dry_run} || !grep { !$_->{refused} } @nets) {
        $plan->{result} = $result;
        return $plan;
    }
    my $lock = $self->_net_lock($self->{mac})
        // _net_fail('failed', "$host: another net-up for this host is still running after $self->{lock_wait}s");
    $self->_await_agent($a{wait} // 0);
    my %by = map { $_->{name} => $_ } @nets;
    for my $n (grep { !$_->{refused} } @nets) {
        if (($n->{kind} // '') eq 'vxlan') {
            my $t = $by{ $n->{over} };
            if ($t && defined $t->{rc} && $t->{rc} != 0) {
                $n->{error} = "not called: its transit network '$n->{over}' failed";
                $self->_log('error', "net-up $host: $n->{name}: $n->{error}");
                next;
            }
        }
        my $r = $self->_net_call($self->{mac}, "net-up $host: $n->{name}", $n);
        next if $r->{rc} == 0;
        $result = $r->{rc} == 3 && $result ne 'failed' ? 'refused' : 'failed';
    }
    close $lock;
    for my $x (@{ $plan->{refresh} }) {
        my $what = "net-up $host: refresh $x->{host} $x->{name}";
        if ($x->{refused}) {
            $self->_log('warning', "$what refused: $x->{refused}");
            next;
        }
        my $peer = $self->_net_lock($x->{mac});
        unless ($peer) {
            $x->{error} = "not called: another net-up for $x->{host} is still running after $self->{lock_wait}s";
            $self->_log('warning', "$what: $x->{error}");
            next;
        }
        $self->_net_call($x->{mac}, $what, $x, 'warning');
        close $peer;
    }
    $plan->{result} = $result;
    return $plan;
}

# _net_lock($mac): an exclusive flock on <lock_dir>/net-up-<mac>.lock, waited for
# up to lock_wait seconds (polled each second); the handle (close it, or let it
# go out of scope, to release), or undef when the wait ran out. A lock file
# that cannot be opened is an error: net-up does not run unlocked.
sub _net_lock ($self, $mac) {
    my $dir = $self->{lock_dir} //= HPS::Jobs->new(registry => $self->{registry})->sub_dir('run');
    make_path($dir) unless -d $dir;
    my $file = "$dir/net-up-$mac.lock";
    my $old = umask 002;
    my $ok = open(my $fh, '>>', $file);
    umask $old;
    _net_fail('failed', "cannot open the net-up lock $file: $!") unless $ok;
    my $deadline = $self->{now}->() + $self->{lock_wait};
    my $said;
    until (flock($fh, LOCK_EX | LOCK_NB)) {
        return if $self->{now}->() >= $deadline;
        $self->_log('info', "net-up: waiting for another net-up on $mac to finish") unless $said++;
        $self->{sleep}->(1);
    }
    return $fh;
}

# _net_call($mac, $what, \%entry, $level): one node call, rc/summary/error kept
# in the entry, logged (a failure at $level, default error).
sub _net_call ($self, $mac, $what, $n, $level = 'error') {
    $self->_log('info', "$what: $n->{script} " . join(' ', @{ $n->{args} }));
    my $r = $self->{runner}->call(mac => $mac, script => $n->{script}, args => [ @{ $n->{args} } ], input => undef);
    $n->{rc} = $r->{rc};
    my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
    my $sum  = (grep { length } split /\n/, ($r->{stdout} // ''))[-1] // '';
    if ($r->{rc} == 0) {
        $n->{summary} = $sum;
        $self->_log('info', "$what: $sum");
        return $r;
    }
    $n->{error} = $last;
    $self->_log($level, "$what: $n->{script} exited $r->{rc}" . (length $last ? ": $last" : ''));
    return $r;
}

# net_status(): the node's read-only net-status (bridges, VLAN sub-interfaces,
# their members and addresses) through the runner. Returns {rc, stdout, stderr}.
sub net_status ($self) {
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'net-status', args => [], input => undef);
    return { rc => $r->{rc}, stdout => $r->{stdout} // '', stderr => $r->{stderr} // '' };
}

# capture(interface => NAME, seconds => N, filter => dhcp|all): a bounded, read-only summary of the
# frames on one bridge, bridge port or VLAN interface of the host, from the node's net-capture script
# through the runner (tcpdump -e -nn: the link-level headers, at most 200 lines, then a CAPTURE count
# line). Nothing is written. The arguments are checked here as the node script checks them
# (node-manager/nixos-26/scripts/net-capture): an interface name of 1 to 15 characters from letters,
# digits . _ - starting with a letter or digit, 1 to 120 seconds, the filter dhcp (the default) or
# all; the node script itself refuses an interface that is not a bridge, a bridge port or a VLAN
# interface (exit 3). A line that may carry a secret is shown as "[redacted]" by the rule hps-log
# uses, applied on the IPS. Returns {rc, stdout, stderr, absent, redacted, interface, seconds, filter}.
sub capture ($self, %a) {
    my ($ifc, $secs, $what) = ($a{interface}, $a{seconds}, $a{filter} // 'dhcp');
    die HPS::Keysafe::Error->new('usage', 'capture needs an interface name')
        unless defined $ifc && $ifc =~ /\A[A-Za-z0-9][A-Za-z0-9._-]{0,14}\z/;
    die HPS::Keysafe::Error->new('usage', 'capture seconds must be 1 to 120')
        unless defined $secs && $secs =~ /\A[0-9]{1,3}\z/ && $secs >= 1 && $secs <= 120;
    die HPS::Keysafe::Error->new('usage', 'capture filter must be dhcp or all') unless $what =~ /\A(?:dhcp|all)\z/;
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'net-capture', args => [ $ifc, $secs + 0, $what ], input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $absent = ($r->{rc} && !length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found)/i) ? 1 : 0;
    my $hidden = 0;
    $out = _redact_lines($out, \$hidden);
    $err = _redact_lines($err, \$hidden);
    return { rc => $r->{rc}, stdout => $out, stderr => $err, absent => $absent, redacted => $hidden,
             interface => $ifc, seconds => $secs + 0, filter => $what };
}

# parse_confinement($stdout): what the node script vm-confinement-report printed (docs/CONFINEMENT.md
# "Verify on the node"), as { guests => [...], no_guest => 0|1, last => the CONFINEMENT line }, or undef
# when the output is not that report (no CONFINEMENT last line). Per running guest (the names on the
# "CHECK3 <vm>: label=..." lines) the evidence the script gives: the AppArmor label of its QEMU process
# split into profile and mode ("libvirt-<uuid> (enforce)"), the libvirt security model of dominfo, the
# QEMU user, Seccomp, CapEff, NoNewPrivs and pid. A guest is confined only when its label is a profile
# with mode enforce. "unconfined" is not confined. Anything else (no process found for a guest virsh
# lists, an unreadable or odd label, a complain mode) is state "unknown" and counts as NOT confined:
# an unreadable report is never read as confined.
sub parse_confinement ($out) {
    return unless defined $out && $out =~ /^CONFINEMENT model=\S+ qemu_user=\S+ seccomp=\S+ apparmor_kernel=\S+ label=\S+\s*$/m;
    my (%g, @order, $none);
    my $slot = sub ($n) { push @order, $n unless $g{$n}; return $g{$n} //= { name => $n } };
    for my $line (split /\n/, $out) {
        if ($line =~ /^CHECK3: no guest running\s*$/) { $none = 1; next }
        if ($line =~ /^CHECK1 dominfo ([a-z0-9][a-z0-9-]*): Security model:\s*(\S+)/i) { $slot->($1)->{model} = $2; next }
        if ($line =~ /^CHECK1 dominfo ([a-z0-9][a-z0-9-]*): (.*)$/) { $slot->($1)->{model} //= 'unknown'; next }
        if ($line =~ /^CHECK2 ([a-z0-9][a-z0-9-]*): pid=(\d+) user=(\S+) CapEff=(\S+) CapPrm=(\S+) NoNewPrivs=(\S*) Seccomp=(\S*)/) {
            @{ $slot->($1) }{qw(pid user cap_eff no_new_privs seccomp)} = ($2 + 0, $3, $4, $6, $7);
            next;
        }
        if ($line =~ /^CHECK2 ([a-z0-9][a-z0-9-]*): no guest running/) { $slot->($1)->{no_process} = 1; next }
        if ($line =~ /^CHECK3 ([a-z0-9][a-z0-9-]*): label=(.*?)\s*$/) { $slot->($1)->{label} = $2; next }
    }
    my @guests;
    for my $n (@order) {
        my $x = $g{$n};
        next unless exists $x->{label} || $x->{no_process};
        my $label = $x->{label};
        my ($profile, $mode, $state);
        if (!defined $label || $x->{no_process}) { $state = 'unknown'; $profile = ''; $mode = '' }
        elsif ($label eq 'unconfined' || $label =~ /\Aunconfined\b/) { $state = 'unconfined'; $profile = 'unconfined'; $mode = '' }
        elsif ($label =~ /\A(\S+) \((enforce)\)\z/) { $state = 'confined'; ($profile, $mode) = ($1, $2) }
        elsif ($label =~ /\A(\S+) \(([a-z-]+)\)\z/) { $state = 'unknown'; ($profile, $mode) = ($1, $2) }
        else { $state = 'unknown'; $profile = ''; $mode = '' }
        push @guests, {
            name => $n, state => $state, confined => $state eq 'confined' ? JSON::PP::true : JSON::PP::false,
            profile => $profile, mode => $mode, label => $label // '', model => $x->{model} // 'unknown',
            user => $x->{user} // '', seccomp => $x->{seccomp} // '', cap_eff => $x->{cap_eff} // '',
            no_new_privs => $x->{no_new_privs} // '', pid => $x->{pid} // 0,
        };
    }
    my ($last) = $out =~ /^(CONFINEMENT .*?)\s*$/m;
    return { guests => \@guests, no_guest => (!@guests ? 1 : 0), last => $last };
}

# confinement(): the host's whole confinement report from the read-only node script
# vm-confinement-report (every running guest), through the runner, parsed. Nothing is written.
# Returns { rc, stdout, stderr, absent, report } where report is parse_confinement's result (undef when
# the node failed or printed something else).
sub confinement ($self) {
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'vm-confinement-report', args => [], input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $absent = ($r->{rc} && !length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i) ? 1 : 0;
    my $rep = $r->{rc} ? undef : parse_confinement($out);
    return { rc => $r->{rc}, stdout => $out, stderr => $err, absent => $absent, report => $rep };
}

# journal(unit => NAME, lines => N): the newest lines of one unit's journal of this boot, from the
# node's read-only node-journal script through the runner. Nothing is written (no registry key, no
# *_last record). The unit is checked here as the node script checks it, so a name the node would
# refuse, or could read as an option, is never sent: 1-64 characters of [A-Za-z0-9@:_.-], not
# starting with "-" (the node script takes a leading "-" as an option). The node script has no unit
# allowlist (any unit of the host's journal); it adds ".service" to a bare name itself. --lines is the
# node script's own bound, 1 to 500 (JOURNAL_MAX_LINES); without it the node's default (200) applies.
# Returns {rc, stdout, stderr, unit, absent, redacted}; absent is true when the host's image has no
# node-journal; redacted counts the lines shown as "[redacted]" (stdout and stderr).
use constant JOURNAL_MAX_LINES => 500;
sub journal ($self, %a) {
    my $unit = $a{unit};
    die HPS::Keysafe::Error->new('usage', 'journal needs a unit name') unless defined $unit && length $unit;
    die HPS::Keysafe::Error->new('usage', "unit '$unit' is longer than 64 characters") if length $unit > 64;
    die HPS::Keysafe::Error->new('usage', "unit '$unit' must not start with '-'") if $unit =~ /\A-/;
    die HPS::Keysafe::Error->new('usage', "unit '$unit' has a character outside letters, digits and \@ : _ . -")
        unless $unit =~ /\A[A-Za-z0-9\@:_.-]+\z/;
    my @args = ($unit);
    if (defined $a{lines}) {
        die HPS::Keysafe::Error->new('usage', '--lines must be 1 to ' . JOURNAL_MAX_LINES)
            unless $a{lines} =~ /\A[0-9]{1,3}\z/ && $a{lines} >= 1 && $a{lines} <= JOURNAL_MAX_LINES;
        push @args, '--lines', $a{lines} + 0;
    }
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'node-journal', args => \@args, input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $absent = ($r->{rc} && !length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i) ? 1 : 0;
    # The rule of the journal reader (HPS::Log::is_secret_line, docs/LOGGING.md "Redaction"), here on the
    # IPS, so it holds whatever image runs node-journal: a line that may carry a secret is printed as
    # "[redacted]". The absent test above reads the unredacted stderr; nothing returned is unredacted.
    my $hidden = 0;
    $out = _redact_lines($out, \$hidden);
    $err = _redact_lines($err, \$hidden);
    return { rc => $r->{rc}, stdout => $out, stderr => $err, unit => $unit, absent => $absent, redacted => $hidden };
}

# bundle_refresh(wait => SECONDS): the node's bundle-refresh action (no arguments; it runs the node's
# own bootstrap with "refresh" and relays its output and exit status, docs/BUNDLE.md "The refresh and the
# upgrade") through the runner, with the agent pinged first when wait is given, as net_up does. Any host
# type that runs the agent with that action takes it (the node script is the same on every type), so
# nothing is restricted by TYPE. The runner bounds the call itself (the dispatcher's run limit,
# CE_RUN_TIMEOUT, 900 s; the operator API call takes its own --timeout). Writes no registry key. One
# event line records the act and the acting user (HPS::Event::acting_user): state done on success, failed
# otherwise, with the exit status only, never the node's text. Output and stderr pass the rule hps-log
# uses (_redact_lines). Returns {rc, stdout, stderr, absent, redacted, by, reason}; reason is empty on
# success, else the last stderr line (redacted) or what happened.
use constant REFRESH_VERIFY_MAX   => 90;    # seconds in all that the follow-up read of the bundle id may take
use constant REFRESH_VERIFY_PAUSE => 5;     # the pause before each read

sub bundle_refresh ($self, %a) {
    my $host = $self->{host};
    my $by   = HPS::Event::acting_user('operator');
    $self->_await_agent($a{wait} // 0);
    # the id of the bundle the node runs now, when its action knows the word status (an older one answers usage: unknown)
    my $before = $self->_node_bundle_id;
    my $r   = $self->{runner}->call(mac => $self->{mac}, script => 'bundle-refresh', args => [], input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $rc  = $r->{rc} // 1;
    # The refresh restarts the node's agent and executor when its allowlist or their unit changed, and that cuts this very call
    # ("executor closed before responding") although the refresh went on. That close, and only that, is read as the hand-off: the
    # node's bundle id is read again, with a pause, for at most REFRESH_VERIFY_MAX seconds, and the refresh is done when the node
    # runs another bundle than before (or, when it told none before, when its action answers status at all: only a refreshed
    # bundle knows the word). A call that failed another way is a failure.
    my ($cut, $after, $verified) = (0, undef, 0);
    if ($rc && join("\n", $out, $err) =~ /closed before responding/i && join("\n", $out, $err) !~ /script not permitted|not in scripts\.conf/i) {
        $cut = 1;
        my $deadline = $self->{now}->() + REFRESH_VERIFY_MAX;
        my $tries = 0;
        while ($tries++ < REFRESH_VERIFY_MAX / REFRESH_VERIFY_PAUSE) {
            $self->{sleep}->(REFRESH_VERIFY_PAUSE);
            $after = $self->_node_bundle_id;
            if (defined $after && (!defined $before || $after ne $before)) { $verified = 1; last }
            last if $self->{now}->() >= $deadline;
        }
        if ($verified) { ($rc, $err) = (0, '') }
    }
    # The reply for an action the node's allowlist or scripts.conf does not list (as HPS::CarryIn::_absent reads it).
    my $absent = ($rc && (join("\n", $out, $err) =~ /script not permitted|not in scripts\.conf/i
        || (!length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i))) ? 1 : 0;
    my $hidden = 0;
    $out = _redact_lines($out, \$hidden);
    $err = _redact_lines($err, \$hidden);
    my $reason = '';
    if ($absent) { $reason = 'the node bundle has no bundle-refresh action' }
    elsif ($rc) {
        # the script's own marked line (HPS-INIT-FAILED packages <reason>) when it has one, else the last line
        my $last = length $err ? HPS::NodeAnswer::reason($err) : undef;
        $reason = defined $last ? "the node call exited $rc: $last" : "the node call exited $rc";
        $reason .= '; the node did not report another bundle id within ' . REFRESH_VERIFY_MAX . 's (it runs ' . (defined $after ? $after : (defined $before ? $before : 'an id it did not tell')) . ')' if $cut;
    }
    my $s = HPS::Event::subject_token($host);
    my $summary = $rc ? undef : scalar _refresh_summary($out, $err);
    # The node's own lines of a refresh stay in its journal (hps-node journal) and in the answer; this event line, which hps-log shows
    # for the host, carries the counts (never the names, which the answer has).
    if ($rc) { HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => 'warning', kind => 'node', subject => $s, state => 'failed',
        text => "bundle-refresh by $by exit $rc" . ($absent ? ' (no such action)' : '')) }
    else { HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => 'notice', kind => 'node', subject => $s, state => 'done',
        text => "bundle-refresh requested by $by" . ($summary ? ": kept $summary->{kept}, installed $summary->{installed}" : '') . ($verified ? ": the call was cut by the node's agent restart, the node runs bundle $after" : '')) }
    return { rc => $rc, stdout => $out, stderr => $err, absent => $absent, redacted => $hidden, by => $by, reason => $reason,
        summary => $summary, cut => $cut, verified => $verified, bundle_id => $after // $before, bundle_id_before => $before };
}

# _node_bundle_id(): the id of the bundle the node runs, from its action bundle-refresh with the word status (BUNDLE id=<hex>), or undef when
# the call fails or the node's action does not know the word (an older bundle answers usage).
sub _node_bundle_id ($self) {
    my $q = eval { $self->{runner}->call(mac => $self->{mac}, script => 'bundle-refresh', args => ['status'], input => undef) };
    return undef unless $q && !$q->{rc};
    return ($q->{stdout} // '') =~ /^BUNDLE id=([0-9a-f]{8,64})\s*$/m ? $1 : undef;
}

# agent_restart(wait => SECONDS, within => SECONDS): restart the host's ctrl-exec agent after a package refresh brought a new
# version. The node script agent-restart answers first with the agent that runs now (its main pid and version) and the version
# installed, and restarts the agent a few seconds later (the agent cannot restart itself while it serves this call). The call
# then waits, up to within seconds (default 120, 5 to 900), for the agent to answer as another process (a new main pid) and
# reads its version with the node script's status word. Writes no registry key. One event line records the act. Returns
# {rc, ok, old, installed, new, pid_old, pid_new, stdout, stderr, absent, reason, by}: old and new are versions ("unknown" when
# the node cannot tell); ok is true only when the agent answered from a new process.
sub agent_restart ($self, %a) {
    my $host = $self->{host};
    my $by   = HPS::Event::acting_user('operator');
    my $within = $a{within} // 120;
    $self->_await_agent($a{wait} // 0);
    my $r   = $self->{runner}->call(mac => $self->{mac}, script => 'agent-restart', args => [], input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $rc  = $r->{rc} // 1;
    my $absent = ($rc && (join("\n", $out, $err) =~ /script not permitted|not in scripts\.conf/i
        || (!length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i))) ? 1 : 0;
    my %res = (rc => $rc, ok => 0, old => 'unknown', installed => 'unknown', new => 'unknown', pid_old => 'none', pid_new => 'none',
        absent => $absent, by => $by, reason => '');
    my $hidden = 0;
    $res{stdout} = _redact_lines($out, \$hidden);
    $res{stderr} = _redact_lines($err, \$hidden);
    my $s = HPS::Event::subject_token($host);
    my $fail = sub ($why) {
        $res{reason} = $why;
        $res{rc} ||= 1;
        HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => 'warning', kind => 'node', subject => $s, state => 'failed',
            text => "agent-restart by $by: $why");
        return \%res;
    };
    return $fail->('the node bundle has no agent-restart action') if $absent;
    return $fail->("the node call exited $rc" . (do { my $l = length $err ? HPS::NodeAnswer::reason($err) : undef; defined $l ? ": $l" : '' })) if $rc;
    my ($pid, $run, $inst) = _agent_line($out);
    return $fail->('the node did not say what its agent runs') unless defined $pid;
    @res{qw(pid_old old installed)} = ($pid, $run, $inst);
    my $deadline = $self->{now}->() + $within;
    while (1) {
        $self->{sleep}->(3);
        my $q = $self->{runner}->call(mac => $self->{mac}, script => 'agent-restart', args => ['status'], input => undef);
        if (!$q->{rc}) {
            my ($p2, $r2, $i2) = _agent_line($q->{stdout} // '');
            if (defined $p2 && $p2 ne 'none' && $p2 ne $pid) {
                @res{qw(pid_new new installed)} = ($p2, $r2, $i2);
                $res{ok} = 1;
                last;
            }
        }
        return $fail->("the agent did not answer from a new process within ${within}s (it was pid $pid, version $run)") if $self->{now}->() >= $deadline;
    }
    HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => 'notice', kind => 'node', subject => $s, state => 'done',
        text => "agent-restart requested by $by: $res{old} to $res{new}");
    return \%res;
}

# _agent_line($stdout): (pid, running, installed) from the node script's AGENT line, or () when it has none.
sub _agent_line ($out) {
    return unless defined $out && $out =~ /^AGENT pid=(none|[1-9][0-9]*) running=(unknown|[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}) installed=(unknown|[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5})\s*$/m;
    return ($1, $2, $3);
}

# _refresh_summary($stdout, $stderr): the package summary the node's init prints at the end of a refresh, from the two marked lines
# `HPS-INIT-SUMMARY kept=<n> installed=<n>` and `HPS-INIT-PACKAGES kept=<a,b> installed=<c,d>` (read from the already redacted text, so
# a line that was withheld is simply absent). Returns {kept, installed, kept_names => [], installed_names => []} or undef when the node
# printed no summary (an older bundle, a refresh with no package step).
sub _refresh_summary ($out, $err) {
    my $text = join "\n", grep { defined } $out, $err;
    my ($k, $i) = $text =~ /^HPS-INIT-SUMMARY kept=([0-9]+) installed=([0-9]+)\s*$/m ? ($1, $2) : ();
    return unless defined $k;
    my ($kn, $in) = $text =~ /^HPS-INIT-PACKAGES kept=(\S*) installed=(\S*)\s*$/m ? ($1, $2) : ('', '');
    my $names = sub ($s) { [ grep { /\A[A-Za-z0-9._+-]+\z/ } split /,/, $s ] };
    return { kept => $k + 0, installed => $i + 0, kept_names => $names->($kn), installed_names => $names->($in) };
}

#=== net-apply: the layout on a running host ============================================

# net_apply(dry_run => 0|1, wait => SECONDS): the node script net-bridge-ensure (no arguments: the node reads its
# own host key nets and the cluster's network_layout from this IPS) run on a host that is up, so a change of the
# layout (a VLAN given to the provisioning network, a network attached) takes effect with no reboot. Before the
# call the IPS looks at what the host's nets key lists: a name the layout does not hold is refused here and
# nothing is called (the node would refuse it as well). The call goes through the runner, which reads the
# script's own exit status from the run's result (the dispatcher's client exits 1 for every failure, so its own
# status says nothing): 0 done, 5 the untagged drop of the provisioning port was held back (everything else was
# applied; docs/OPERATOR.md "Changing a host's switch port from access to trunk"), 3 a network was refused,
# anything else failed. The same per-host lock as net-up is held for the call, so the two never build the
# same bridge together. With wait the agent is pinged first, as net-up does.
# Returns {host, mac, result (done|held|refused|failed|dry-run), rc, call, networks => [{name, bridge, vlan, cidr,
# purpose, uplink, untagged, refused, line}], other => [node lines that name no listed network], lines, stderr,
# absent, by}. Dies (kind failed) when another net-up or net-apply of the host holds the lock.
sub net_apply ($self, %a) {
    my ($host, $reg) = ($self->{host}, $self->{registry});
    my $c = $reg->active_cluster;
    my $names = $reg->host_exists($self->{mac}, 'nets') ? eval { $reg->host_get_json($self->{mac}, 'nets') } : [];
    $names = [] unless ref $names eq 'ARRAY';
    my $layout = $reg->cluster_exists($c, 'network_layout') ? eval { $reg->cluster_get_json($c, 'network_layout') } : undef;
    $layout = {} unless ref $layout eq 'HASH';
    my @nets;
    for my $name (@$names) {
        my $l = $layout->{$name};
        if (ref $l ne 'HASH') {
            push @nets, { name => "$name", refused => "network '$name' is not in the cluster's network_layout" };
            next;
        }
        push @nets, { name => "$name", map { defined $l->{$_} && !ref $l->{$_} ? ($_ => $l->{$_}) : () } qw(bridge vlan cidr purpose uplink untagged kind) };
    }
    my $by = HPS::Event::acting_user('operator') // 'operator';
    my $res = { host => $host, mac => $self->{mac}, call => { script => 'net-bridge-ensure', args => [] }, networks => \@nets,
        rc => undef, lines => [], other => [], stderr => '', absent => 0, by => $by };
    if (grep { $_->{refused} } @nets) {
        $res->{result} = 'refused';
        $self->_log('warning', "net-apply $host: " . join('; ', map { $_->{refused} } grep { $_->{refused} } @nets));
        return $res;
    }
    if ($a{dry_run}) {
        $res->{result} = 'dry-run';
        $res->{dry_run} = 1;
        return $res;
    }
    my $lock = $self->_net_lock($self->{mac})
        // _net_fail('failed', "$host: another net-up or net-apply for this host is still running after $self->{lock_wait}s");
    $self->_await_agent($a{wait} // 0);
    $self->_log('info', "net-apply $host: net-bridge-ensure");
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'net-bridge-ensure', args => [], input => undef);
    close $lock;
    my ($out, $err, $rc) = ($r->{stdout} // '', $r->{stderr} // '', defined $r->{rc} ? $r->{rc} : 1);
    my $hidden = 0;
    $out = _redact_lines($out, \$hidden);
    $err = _redact_lines($err, \$hidden);
    $res->{rc} = $rc + 0;
    $res->{absent} = ($rc && (join("\n", $out, $err) =~ /script not permitted|not in scripts\.conf/i
        || (!length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found)/i))) ? 1 : 0;
    $res->{result} = $rc == 0 ? 'done' : $rc == 5 ? 'held' : $rc == 3 ? 'refused' : 'failed';
    $res->{stderr} = $err;
    my @lines = grep { length } split /\n/, $out;
    $res->{lines} = [@lines];
    my %by = map { $_->{name} => $_ } @nets;
    for my $l (@lines) {
        if ($l =~ /\Anetwork ([a-z][a-z0-9-]*): (.*)\z/s && $by{$1}) { $by{$1}{line} = defined $by{$1}{line} ? "$by{$1}{line}; $2" : $2 }
        else { push @{ $res->{other} }, $l }
    }
    my $s = HPS::Event::subject_token($host);
    my $why = $res->{absent} ? ' (no such action)' : '';
    HPS::Event::log_event(sub ($lv, $m) { $self->_log($lv, $m) },
        pri => ($rc == 0 ? 'notice' : 'warning'), kind => 'node', subject => $s,
        state => ($rc == 0 ? 'done' : $rc == 5 ? 'held' : $rc == 3 ? 'refused' : 'failed'),
        text => "net-apply by $by " . ($rc == 0 ? 'done' : "exit $rc$why"));
    return $res;
}

#=== net-replug: running guests back on their bridge ====================================

# net_replug(dry_run => 0|1, wait => SECONDS): the node script net-guest-replug (no arguments) run on a host
# that is up. When a bridge is taken down and made again (the boot bridge, when NetworkManager fails its
# activation) every guest tap falls off it; the script puts each tap of a running guest back on the bridge
# its NIC names and restores the NIC's VLAN port settings (docs/OPERATOR.md "A guest cut off from its
# bridge"). The same per-host lock as net-up and net-apply is held for the call. The script's own exit status
# is read from the run's result: 0 nothing failed, 1 a NIC failed (or the node answered nothing).
# dry_run calls nothing (the node's own --check is not used: hps-issues shows the same state).
# Returns {host, mac, result (done|failed|dry-run), rc, call, nics => [{guest, tap, bridge, state, why}], summary =>
# {host, checked, replugged, failed} (undef when the node printed no NET-REPLUG line), lines, stderr, absent, by}.
sub net_replug ($self, %a) {
    my $host = $self->{host};
    my $by = HPS::Event::acting_user('operator') // 'operator';
    my $res = { host => $host, mac => $self->{mac}, call => { script => 'net-guest-replug', args => [] }, nics => [],
        summary => undef, rc => undef, lines => [], stderr => '', absent => 0, by => $by };
    if ($a{dry_run}) {
        $res->{result} = 'dry-run';
        $res->{dry_run} = 1;
        return $res;
    }
    my $lock = $self->_net_lock($self->{mac})
        // _net_fail('failed', "$host: another net-up, net-apply or net-replug for this host is still running after $self->{lock_wait}s");
    $self->_await_agent($a{wait} // 0);
    $self->_log('info', "net-replug $host: net-guest-replug");
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'net-guest-replug', args => [], input => undef);
    close $lock;
    my ($out, $err, $rc) = ($r->{stdout} // '', $r->{stderr} // '', defined $r->{rc} ? $r->{rc} : 1);
    my $hidden = 0;
    $out = _redact_lines($out, \$hidden);
    $err = _redact_lines($err, \$hidden);
    $res->{rc} = $rc + 0;
    $res->{absent} = ($rc && (join("\n", $out, $err) =~ /script not permitted|not in scripts\.conf/i
        || (!length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found)/i))) ? 1 : 0;
    $res->{result} = $rc == 0 ? 'done' : 'failed';
    $res->{stderr} = $err;
    my @lines = grep { length } split /\n/, $out;
    $res->{lines} = [@lines];
    for my $l (@lines) {
        if ($l =~ /\ANIC (\S+) (\S+) (\S+) (ok|replugged|failed)(?: (.*))?\z/s) {
            push @{ $res->{nics} }, { guest => $1, tap => $2, bridge => $3, state => $4, why => $5 // '' };
        }
        elsif ($l =~ /\ANET-REPLUG (\S+) checked=(\d+) replugged=(\d+) failed=(\d+)\z/) {
            $res->{summary} = { host => $1, checked => $2 + 0, replugged => $3 + 0, failed => $4 + 0 };
        }
    }
    # a clean exit with no summary line is not a clean answer
    if ($rc == 0 && !$res->{summary}) { $res->{result} = 'failed'; $res->{rc} = 1 }
    my $s = HPS::Event::subject_token($host);
    my $n = $res->{summary} ? $res->{summary}{replugged} : 0;
    HPS::Event::log_event(sub ($lv, $m) { $self->_log($lv, $m) },
        pri => ($res->{result} eq 'done' ? ($n ? 'warning' : 'notice') : 'warning'), kind => 'node', subject => $s,
        state => $res->{result},
        text => "net-replug by $by " . ($res->{result} eq 'done' ? "done, $n replugged" : "exit $rc" . ($res->{absent} ? ' (no such action)' : '')));
    return $res;
}

# _redact_lines($text, \$count): $text with each line HPS::Log::is_secret_line flags replaced by
# "[redacted]" (its newline kept); $count grows by the lines replaced.
sub _redact_lines ($text, $count) {
    return $text unless defined $text && length $text;
    my @out;
    for my $l (split /^/, $text) {
        my ($body, $nl) = $l =~ /\A(.*?)(\n?)\z/s;
        if (HPS::Log::is_secret_line($body)) { $$count++; push @out, "[redacted]$nl" }
        else { push @out, $l }
    }
    return join '', @out;
}

# resources(): the node's read-only host-resources (the host reserve and what
# the guests hold: machine.slice, ZFS ARC, memory) through the runner. Returns
# {rc, stdout, stderr}.
sub resources ($self) {
    my $r = $self->{runner}->call(mac => $self->{mac}, script => 'host-resources', args => [], input => undef);
    my $out = _nl($r->{stdout});
    my $c = eval { HPS::Workload::List::committed($self->{registry}, $self->{registry}->active_cluster, $self->{mac}) };
    $out .= HPS::Workload::List::committed_line($c, $out) if $c;
    return { rc => $r->{rc}, stdout => $out . $self->iobudget_line, stderr => $r->{stderr} // '' };
}

# disks(): the node's read-only node-disks (the disk facts of the host now: by-id names, size, model, serial, rotational, partition
# table, signatures, and what mounts, arrays, imported pools and machines use each disk) through the runner. The stored audit is not
# read or changed. Returns {rc, doc, text, stderr, absent, redacted}; doc is the node's document (undef when it gave none), text the
# rendering of HPS::NodeDisks with a line that may carry a secret shown as [redacted] (the rule of _redact_lines).
sub disks ($self) {
    require HPS::NodeDisks;
    my $r   = $self->{runner}->call(mac => $self->{mac}, script => 'node-disks', args => [], input => undef);
    my $err = $r->{stderr} // '';
    my $out = $r->{stdout} // '';
    my $absent = ($r->{rc} && !length $out && $err =~ /(not allowed|not allowlisted|unknown script|no such script|script .*not found|not found)/i) ? 1 : 0;
    my $doc = length $out ? eval { JSON::PP::decode_json($out) } : undef;
    my $hidden = 0;
    my $text = ref $doc eq 'HASH' ? _redact_lines(HPS::NodeDisks::render($doc), \$hidden) : '';
    $err = _redact_lines($err, \$hidden);
    my $rc = $r->{rc};
    $rc = 1 if !$rc && ref $doc ne 'HASH';
    return { rc => $rc, doc => (ref $doc eq 'HASH' ? $doc : undef), text => $text, stderr => $err, absent => $absent, redacted => $hidden };
}

# The host's I/O budget from its registry keys, one line (the figures
# hps-storage create and measure recorded; docs/REGISTRY-KEYS.md):
#   IOBUDGET read_mibs=N write_mibs=N pool_write_mibs=N fsync_ms=X fsync_max_ms=X measured_at=ISO
# A figure never measured is "-"; a host with none: "IOBUDGET not measured".
sub _nl ($t) {
    $t //= '';
    return $t eq '' || $t =~ /\n\z/ ? $t : "$t\n";
}

sub iobudget_line ($self) {
    my $b = HPS::Storage->io_budget($self->{registry}, $self->{mac});
    return "IOBUDGET not measured (hps-storage <host> measure)\n" unless %$b;
    my $v = sub { defined $b->{ $_[0] } ? $b->{ $_[0] } : '-' };
    return 'IOBUDGET read_mibs=' . $v->('storage_read_mbps') . ' write_mibs=' . $v->('storage_write_mbps')
        . ' pool_write_mibs=' . $v->('storage_pool_write_mbps') . ' fsync_ms=' . $v->('storage_fsync_ms')
        . ' fsync_max_ms=' . $v->('storage_fsync_max_ms') . ' measured_at=' . $v->('storage_measured_at') . "\n";
}

# Ping the agent until it answers or wait seconds pass (calls go ahead anyway).
sub _await_agent ($self, $wait) {
    return 1 unless $wait > 0 && $self->{runner}->can('ping');
    my $deadline = $self->{now}->() + $wait;
    while (1) {
        return 1 if $self->{runner}->ping($self->{mac});
        last if $self->{now}->() >= $deadline;
        $self->{sleep}->(2);
    }
    $self->_log('info', "agent of $self->{mac} did not answer a ping within ${wait}s; calling anyway");
    return 0;
}

#=== the BMC command ===========================================================

package HPS::Node::Bmc;
# Runs `hps-bmc <action> <host> [args]`; the command is HPS_BMC_CMD or hps-bmc
# on PATH. run() returns {rc, stdout, stderr, missing}; missing is true when the
# command cannot be executed at all (no BMC driver installed).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use FindBin ();
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);

# Default: the hps-bmc beside the running tool (bin/), then hps-bmc on PATH.
# The IPS keeps its tools in /srv/hps-system/bin, which is not on PATH (lab
# 2026-11-11: hps-node reported "no BMC driver" while hps-bmc drove the iLO).
sub new ($class, %opt) {
    my $beside = "$FindBin::RealBin/hps-bmc";
    my $cmd    = $opt{cmd} // $ENV{HPS_BMC_CMD} // (-x $beside ? $beside : 'hps-bmc');
    return bless { cmd => $cmd }, $class;
}

sub run ($self, $action, $host, @extra) {
    my ($in, $out);
    my $err = gensym;
    my $pid = eval { open3($in, $out, $err, $self->{cmd}, $action, $host, @extra) };
    return { rc => 127, stdout => '', stderr => "cannot run $self->{cmd}\n", missing => 1 } unless $pid;
    close $in;
    my %buf = (out => '', err => '');
    my $sel = IO::Select->new($out, $err);
    while ($sel->count) {
        for my $fh ($sel->can_read) {
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) { $sel->remove($fh); next }
            $buf{ $fh == $out ? 'out' : 'err' } .= $chunk;
        }
    }
    waitpid($pid, 0);
    my $rc = $? == -1 ? 1 : ($? & 127) ? 128 + ($? & 127) : $? >> 8;
    return { rc => $rc, stdout => $buf{out}, stderr => $buf{err}, missing => $rc == 127 ? 1 : 0 };
}

1;

__END__

=head1 NAME

HPS::Node - IPS-side node power control (power-off) and host VLAN addresses (net-up)

=head1 SEQUENCE

C<power_off> with C<restart =E<gt> 1> is the same orderly shutdown through C<node-poweroff --restart> (a reboot, not a poweroff), without the C<powered_off_at> mark, without waiting for the host to go down and without ever forcing it; it returns result C<restart>, exit 0.

C<power_off>: C<HPS::Storage> C<down> (a failure stops here; the node is left
alone; a refusal for running consumers returns the verb's message with code 3); ctrl-exec script C<node-poweroff>; then poll C<hps-bmc status HOST
--json> every C<HPS_NODE_POLL> (5) seconds until it reports C<off>. After
C<force_after> seconds (default: C<power_off_wait_seconds> (120) plus
C<power_off_guest_stop_seconds> (120) for each group of machines running on the
host, at most C<power_off_wait_max_seconds> (1800); see C<force_limit>, and the
first log line states the limit and why) C<hps-bmc force-off HOST> is sent and
logged as a fault; the BMC is then polled for up to C<bmc_power_settle_seconds>
(default 60) and the true final state is reported: forced, with the seconds the
BMC took to read off (exit 6), or C<not-done> when it still reads on (exit 8,
and an urgent issue C<power-off-not-done> for the host). A missing command or exit 5 from C<hps-bmc> is the no-BMC
path: stop after the node script and report; the CLI exits 7 for it (0 is only a
confirmed off, 6 forced, 1 failed).

The node's own C<hps-shutdown-storage.service> stops guests and mirrors and
exports the pools on every poweroff, so the pools are exported whether or not
the IPS asked.

C<net_up>: C<net_plan> lists the storage networks (C<network_storage_vlanN_subnet>;
TYPE SCH or TCH) and the layout networks of purpose transit (TYPE TCH) with
the host's address on each (C<HPS::ClusterConfig::vlan_host_address>), then
one C<net-vlan-address boot VLAN ADDR/PREFIX --mtu MTU> call per network.
On a TCH, then one C<net-vxlan-ensure> call per layout network of kind vxlan
(C<HPS::Vxlan>), and the same call on every other transit host to refresh its
peers (failures there are logged and do not change the result).
NixOS hosts only. Nothing is recorded: the addresses follow from C<IP>.
A boot NIC audited below the cluster key C<network_min_link_mbps> (default
1000 Mb/s; 0 disables; an unknown speed passes) refuses every storage and
transit network with the NIC, its speed and the key named.

=head1 REGISTRY KEYS (per host)

C<poweroff_last> (C<{result,at,detail}>; result off, inferred, forced, no-bmc, failed, not-done).

=cut
