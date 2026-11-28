package HPS::Workload::BootServer;
# The boot server of a VM that boots from the network (VM field boot_server, docs/WORKLOADS.md
# "Guests after a host restart"): a guest that is not this IPS but serves DHCP, TFTP and HTTP
# to the nodes of a nested cluster (an inner IPS in a VM, or a container host that runs it).
# A node started before that guest's boot services answer gets one PXE pass, fails and sits in
# the firmware shell for ever (lab 2026-11-27: six nodes of cluster s1). HPS::Workload::Autostart
# and `hps-workload start` therefore wait here before they start such a VM.
#
# "Ready" means the inner boot services would answer a booting node, not only that the guest's
# qemu process runs. The signals, strongest first (the log line and the result name the one used):
#
#   node script   the guest is a registered host (a CNH: its NIC MAC is in the registry) and the
#                 node script cnh-ips-status, run through ctrl-exec, says IPS ready: the unit
#                 hps-ips is active, UDP 67 and 69 are bound on the inner address and the HTTP
#                 boot path answers there. This is what a booting node needs.
#   settle        the node cannot say (its image predates cnh-ips-status; the script is absent
#                 but ctrl-exec answers), or the guest is not a registered host at all (a plain
#                 VM running its own DHCP): the guest is running and has been for the cluster key
#                 boot_server_settle_seconds since it was started (the record's started_at). This
#                 proves the guest is up and its pairing answers, not that dnsmasq is serving.
#
# A guest the node does not report running is never ready. A guest or workload that cannot be
# found in the records is a hard failure (no waiting: the name is wrong, time will not mend it).
#
# Everything outside the process is injectable (probe, now, sleep) so the tests need no clock.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Time::Local ();
use HPS::BootReady ();
use HPS::GuestHeal ();
use HPS::Event ();
use HPS::Registry ();

use constant SCRIPT         => 'cnh-ips-status';
use constant DEFAULT_WAIT   => 600;
use constant DEFAULT_SETTLE => 90;
use constant INTERVAL       => 5;

sub _msg ($e) {
    my $m = ref $e && $e->can('message') ? $e->message : "$e";
    $m =~ s/\s+\z//;
    return $m;
}

# parse($spec): (workload, vm|undef) of "workload" or "workload/vm"; empty when it is neither.
sub parse ($spec) {
    return () unless defined $spec && $spec =~ m{\A([a-z][a-z0-9-]{0,31})(?:/([a-z][a-z0-9-]{0,31}))?\z};
    return ($1, $2);
}

sub wait_seconds ($raw) { return HPS::BootReady::int_setting($raw, DEFAULT_WAIT, 0, 3600, 'boot_server_wait_seconds') }
sub settle_seconds ($raw) { return HPS::BootReady::int_setting($raw, DEFAULT_SETTLE, 0, 600, 'boot_server_settle_seconds') }

# settings($wl): (wait, settle, \@warnings): the two cluster keys now.
sub settings ($wl) {
    my $reg = $wl->{registry};
    my $c = eval { $wl->_cluster };
    my ($rw, $rs) = map { defined $c ? eval { $reg->cluster_get($c, $_) } : undef } qw(boot_server_wait_seconds boot_server_settle_seconds);
    my ($w, $ww) = wait_seconds($rw);
    my ($s, $sw) = settle_seconds($rs);
    return ($w, $s, [ grep { defined } ($ww, $sw) ]);
}

sub _ev ($wl, $pri, $subject, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $wl->_log($l, $m) }, pri => $pri, kind => 'workload', subject => $subject, state => $state, text => $text);
    return;
}

# node_state($wl, $mac, $vm): (state, detail): the vm-status of a guest on its compute host. state is
# the word vm-status prints (running, shut off, paused, ...), 'not defined' for its exit 4, 'unknown'
# when the node did not answer or printed no VM line.
sub node_state ($wl, $mac, $vm) {
    $wl->_log('info', "call vm-status $vm on $mac");
    my $r = eval { $wl->{runner}->call(mac => $mac, script => 'vm-status', args => [$vm], input => undef) };
    return ('unknown', 'vm-status failed: ' . _msg($@)) unless $r;
    $wl->_log('info', "vm-status exit $r->{rc}");
    return ('not defined', 'vm-status exit 4') if $r->{rc} == 4;
    my $p = HPS::GuestHeal::parse_status($r->{stdout}, $vm);
    return ($p->{state}, '') if $p && $r->{rc} == 0;
    my ($last) = reverse grep { length } split /\n/, ($r->{stderr} // '');
    return ('unknown', "vm-status exit $r->{rc}" . (defined $last ? ": $last" : ''));
}

sub _epoch ($stamp) {
    return unless defined $stamp && $stamp =~ /\A(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d) UTC\z/;
    return eval { Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1) };
}

# resolve($wl, $spec): what the records say about the boot server guest:
#   {spec, key (workload/vm), workload, vm, compute (host name), compute_mac, host_mac (the registered
#    host this guest is, or undef), host_label, started_at (epoch or undef)}
# or {spec, error} when it cannot be told.
sub resolve ($wl, $spec) {
    my ($w, $v) = parse($spec);
    return { spec => $spec, error => "'" . ($spec // '') . "' is not a workload name or workload/vm" } unless defined $w;
    my $rec = eval { $wl->record($w) };
    return { spec => $spec, error => "workload $w has no record (is it created?)" } unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
    unless (defined $v) {
        my @n = sort keys %{ $rec->{vms} };
        return { spec => $spec, error => "workload $w has " . scalar(@n) . ' VMs: name the boot server as ' . "$w/<vm>" } unless @n == 1;
        $v = $n[0];
    }
    my $rv = $rec->{vms}{$v};
    return { spec => $spec, error => "workload $w has no VM '$v'" } unless ref $rv eq 'HASH';
    my $compute = $rv->{host};
    return { spec => $spec, error => "$w/$v has no compute host in its record" } unless defined $compute && !ref $compute && length $compute;
    my $cmac = eval { $wl->_mac($compute) };
    return { spec => $spec, error => "$w/$v is on '$compute', which the registry does not know" } unless defined $cmac;
    my $reg = $wl->{registry};
    my ($hmac, $hlabel);
    my $idx = eval { $reg->mac_index } // {};
    for my $raw (@{ ref $rv->{macs} eq 'ARRAY' ? $rv->{macs} : [] }) {
        next unless defined $raw && !ref $raw;
        my $m = eval { HPS::Registry::normalise_mac($raw) } // next;
        my $h = $idx->{$m} // next;
        ($hmac, $hlabel) = ($h, $reg->host_exists($h, 'HOSTNAME') ? $reg->host_get($h, 'HOSTNAME') : $h);
        last;
    }
    return { spec => $spec, key => "$w/$v", workload => $w, vm => $v, compute => $compute, compute_mac => $cmac,
        host_mac => $hmac, host_label => $hlabel, started_at => scalar _epoch($rv->{started_at}) };
}

# _answered($r): true when the node script printed its own verdict line (IPS ready / IPS not ready).
sub _answered ($r) { return ($r->{stdout} // '') =~ /^IPS (?:not )?ready\b/m ? 1 : 0 }

sub _last ($text) { my ($l) = reverse grep { length } split /\n/, ($text // ''); return $l // '' }

# probe($wl, $info, now => sub, seen => {}, settle => S): one look. Returns
# {ready, signal, detail, hard}; signal is 'node script' or 'settle'.
sub probe ($wl, $info, %o) {
    return { ready => 0, hard => 1, signal => 'none', detail => $info->{error} } if $info->{error};
    my $now = $o{now} // $wl->{now} // sub { time };
    my $settle = $o{settle} // DEFAULT_SETTLE;
    my ($state, $why) = node_state($wl, $info->{compute_mac}, $info->{vm});
    return { ready => 0, signal => 'none', detail => "the guest is '$state' on $info->{compute}" . (length $why ? " ($why)" : '') }
        unless $state eq 'running';

    my $settled = sub ($how) {
        my $t = $now->();
        # The guest's own start time when the record has one and it is not in the future; else the first time this
        # wait saw it running (a guest the record cannot date is given the settle time from now).
        my $from = defined $info->{started_at} && $info->{started_at} <= $t ? $info->{started_at}
            : ($o{seen}{ $info->{key} } //= $t);
        my $up = $t - $from;
        return $up >= $settle
            ? { ready => 1, signal => 'settle', detail => "$how; running for $up s, settle time $settle s passed" }
            : { ready => 0, signal => 'settle', detail => "$how; running for $up s, settle time $settle s not yet passed" };
    };

    unless (defined $info->{host_mac}) {
        return $settled->("$info->{key} is not a registered host, so its boot services cannot be asked");
    }
    $wl->_log('info', "call " . SCRIPT . " on $info->{host_mac} ($info->{host_label})");
    my $r = eval { $wl->{runner}->call(mac => $info->{host_mac}, script => SCRIPT, args => [], input => undef) };
    $r = { rc => 1, stdout => '', stderr => 'call failed: ' . _msg($@) } unless $r;
    if (_answered($r)) {
        my $line = _last($r->{stdout});
        return { ready => 1, signal => 'node script', detail => "$info->{host_label}: $line" } if $r->{rc} == 0 && $line =~ /^IPS ready\b/;
        return { ready => 0, signal => 'node script', detail => "$info->{host_label}: $line" };
    }
    # The node did not run the script: it is not there (an older image: ctrl-exec refuses an unknown
    # script), or the node does not answer at all. Tell them apart by asking ctrl-exec for the node.
    my $up = $wl->{runner}->can('ping') ? eval { $wl->{runner}->ping($info->{host_mac}) } : 1;
    return { ready => 0, signal => 'none', detail => "$info->{host_label} does not answer ctrl-exec yet" . (length _last($r->{stderr}) ? ' (' . _last($r->{stderr}) . ')' : '') }
        unless $up;
    return $settled->("$info->{host_label} answers ctrl-exec but its image has no node script " . SCRIPT . ' (older image; update it for a real check)');
}

# wait_ready($wl, $spec, now => sub, sleep => sub, probe => sub ($wl,$info,%o), wait => S, settle => S,
#            interval => S): look until ready or the wait is spent (the cluster keys unless given).
# Returns {spec, key, ready, signal, detail, waited, polls, hard, warnings}.
sub wait_ready ($wl, $spec, %o) {
    my ($wait, $settle, $warn) = settings($wl);
    $wait = $o{wait} if defined $o{wait};
    $settle = $o{settle} if defined $o{settle};
    my $now = $o{now} // sub { time };
    my $sleep = $o{sleep} // sub { sleep $_[0] };
    my $probe = $o{probe} // \&probe;
    my $every = $o{interval} // INTERVAL;
    my $info = resolve($wl, $spec);
    my %seen;
    my ($slept, $polls, $r) = (0, 0);
    my $t0 = $now->();
    while (1) {
        $r = $probe->($wl, $info, now => $now, seen => \%seen, settle => $settle);
        $polls++;
        last if $r->{ready} || $r->{hard};
        my $left = $wait - ($now->() - $t0);
        $left = $wait - $slept if $left > $wait - $slept;    # a test clock that does not move still ends
        last if $left <= 0;
        my $nap = $left < $every ? $left : $every;
        $sleep->($nap);
        $slept += $nap;
    }
    # waited is the time by the clock, which includes what the looks themselves took (a node call can
    # take many seconds: lab 2026-11-27, 59 s by the clock was reported as the 15 s slept); never less
    # than the time slept, for a clock that does not move.
    my $elapsed = $now->() - $t0;
    my $waited = $elapsed > $slept ? $elapsed : $slept;
    return { %$r, spec => $spec, key => $info->{key} // $spec, label => $info->{host_label}, waited => $waited, polls => $polls, wait => $wait, warnings => $warn };
}

# gate($wl, $workload, $vm, %o): for hps-workload start: wait for the boot server of every VM that is
# to start (the one named, or all) and say ok, or refuse naming the one that did not become ready.
# A boot server that is a VM of this same workload that starts in the same run is not waited for (the
# priority order starts it first). {ok, message, waited, results}.
sub gate ($wl, $name, $only, %o) {
    my $def = eval { $wl->load($name) } // return { ok => 1, results => [], waited => 0 };
    my @vms = grep { !defined $only || $_->{name} eq $only } @{ $def->{vms} };
    my (%seen, @results);
    for my $v (@vms) {
        my $spec = $v->{boot_server};
        next unless defined $spec;
        my ($bw, $bv) = parse($spec);
        next if defined $bw && $bw eq $name && !defined $only;    # starts in this very run, before this VM
        next if $seen{$spec}++;
        my $r = wait_ready($wl, $spec, %o);
        _ev($wl, ($r->{ready} ? 'notice' : 'warning'), "$name/$v->{name}", ($r->{ready} ? 'done' : 'refused'),
            "start $name: boot server $r->{key} for $v->{name}: " . ($r->{ready} ? 'ready' : 'NOT ready') . " after $r->{waited} s ($r->{signal} signal: $r->{detail})");
        push @results, { %$r, vm => $v->{name} };
        return { ok => 0, results => \@results, waited => $r->{waited},
            message => "start $name refused: the boot server $r->{key} of VM $v->{name} is not ready after $r->{waited} s ($r->{detail}); "
                . 'a network-boot node started now would miss its one PXE pass. Fix it, wait, or skip the check with --no-boot-wait' }
            unless $r->{ready};
    }
    return { ok => 1, results => \@results, waited => 0 };
}

1;
