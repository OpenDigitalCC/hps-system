package HPS::Workload::Report;
# hps-workload report: everything an operator needs about a workload VM that will not
# start, on one screen, and as JSON for the browser. READ-ONLY: it writes nothing (no
# registry key, reservation, job or state file) and calls only read-only node scripts
# (vm-status, storage-zvol-list, iscsi-status, mirror-status).
#
# Sections per VM, in this order:
#   storage      per disk and leg what the IPS RECORDED (workload record
#                workload_<name> in cluster.db, definition workloads/<name>.json, the
#                host registry), complete with every node off; beside it, only when the
#                node answers, what the node says LIVE (also the guest's live state)
#   why          whether anything prevents a start now and, if a failed or refused
#                operation is on record, its verb, step, time and line verbatim; a failure
#                that has since been fixed is said to be superseded, not presented as current
#   open_issues  the unresolved HPS-ISSUE records naming the VM, its workload or mirror
#   last_errors  the newest error lines within a time window from the events view, the IPS
#                log, the failed job records, the issue trails and the compute host's syslog
#   reconstruct  the existing commands, with this VM's names, that assemble the mirror
#
# Time. The recorded facts and the node probes come first and wait for no log: the probes run
# at once, one child per node, under one deadline (probe_timeout), so an off node costs the
# deadline once, never a ping timeout per call. The log sources are read afterwards by
# HPS::Workload::LogScan: a time window (default 24 h), one pass per file.
#
# A value that is not on record is the string "not recorded"; a node that does not
# answer gives "not reachable" for every live fact; with probing off "not probed". A
# key is never left out for want of data. Nothing secret is stored in the records read
# here (HPS::Log withholds a line that looks like one), and nothing secret is printed.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use POSIX ();
use POSIX qw(strftime);
use IO::Select;
use Time::HiRes ();
use Time::Local qw(timegm);
use HPS::Issues ();
use HPS::Log ();
use HPS::Keysafe ();
use HPS::GuestHeal ();
use HPS::Workload::LogScan ();

use constant NOT_RECORDED  => 'not recorded';
use constant NOT_REACHABLE => 'not reachable';
use constant NOT_PROBED    => 'not probed';
use constant NOT_APPLIC    => 'not applicable';
use constant SCHEMA        => 2;
use constant MAX_ERRORS    => 15;
use constant MAX_LINE      => 400;      # characters of a displayed line
use constant SINCE         => 86400;    # seconds: the window of the last errors
use constant PROBE_TIMEOUT => 10;       # seconds for all the probes of one report

our @TOP_KEYS = qw(schema workload cluster generated_at state probed log_window vms notes);
our @VM_KEYS  = qw(vm compute_host recorded_state live_guest last_owner storage why_it_will_not_start open_issues last_errors reconstruct);
our @WHY_STATUS = qw(none-on-record current-failure superseded guest-running);

sub _iso ($epoch) { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $epoch) }

sub _epoch ($iso) {
    return unless defined $iso && $iso =~ /\A(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)/;
    return eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
}

sub _slurp_json ($path) {
    open(my $fh, '<:raw', $path) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return eval { JSON::PP->new->utf8->decode($t) };
}

# The registry host of a name (HOSTNAME, whole or first label): {name, mac, ip}; undef when none.
sub _find_host ($reg, $name) {
    return unless defined $name && length $name;
    for my $m (eval { $reg->host_list_all }) {
        my $hn = $reg->host_exists($m, 'HOSTNAME') ? $reg->host_get($m, 'HOSTNAME') : next;
        (my $first = $hn) =~ s/\..*//;
        next unless $hn eq $name || $first eq $name;
        return { name => $name, mac => $m, ip => ($reg->host_exists($m, 'IP') ? $reg->host_get($m, 'IP') : undef) };
    }
    return;
}

# new(registry, runner, log (an HPS::Log), now, probe, jobs_dir, since (seconds), probe_timeout (seconds),
#     concurrent (default 1: one forked child per node))
sub new ($class, %o) {
    return bless { %o, now => $o{now} // time, probe => ($o{probe} // 1), since => $o{since} // SINCE,
        probe_timeout => $o{probe_timeout} // PROBE_TIMEOUT, concurrent => $o{concurrent} // 1, pf => {} }, $class;
}

#--- the node probes: concurrent, one deadline --------------------------------------------

# _run_calls($runner, $mac, $calls, $emit): ping, then every call, each result handed to $emit.
sub _run_calls ($runner, $mac, $calls, $emit) {
    my $reach = $runner->can('ping') ? ($runner->ping($mac) ? 1 : 0) : 1;
    $emit->({ k => 'ping', v => $reach });
    return unless $reach;
    for my $key (sort keys %$calls) {
        my ($script, @args) = @{ $calls->{$key} };
        my $r = eval { $runner->call(mac => $mac, script => $script, args => [@args]) };
        $emit->({ k => $key, v => ($r ? [ $r->{rc}, $r->{stdout} // '', $r->{stderr} // '' ] : [ undef, '', ($@ =~ s/\s+\z//r) ]) });
    }
    return;
}

# _probe_all(\%plan): plan is {mac => {calls => {key => [script, @args]}}}; fills $self->{pf}{mac} =
# {reach, res => {key => [rc, stdout, stderr]}}. A node that has not answered when the deadline
# passes has no reach (it is "not reachable"); a call not finished is missing (unknown).
sub _probe_all ($self, $plan) {
    my $runner = $self->{runner};
    return unless $self->{probe} && $runner && %$plan;
    my %pf;
    my $apply = sub ($mac, $m) {
        my $e = $pf{$mac} //= { res => {} };
        if ($m->{k} eq 'ping') { $e->{reach} = $m->{v} ? 1 : 0 } else { $e->{res}{ $m->{k} } = $m->{v} }
    };
    if (!$self->{concurrent}) {
        for my $mac (sort keys %$plan) { _run_calls($runner, $mac, $plan->{$mac}{calls}, sub { $apply->($mac, $_[0]) }) }
        $self->{pf} = \%pf;
        return;
    }
    my $deadline = Time::HiRes::time() + $self->{probe_timeout};
    my (%kid, %buf);
    my $sel = IO::Select->new;
    for my $mac (sort keys %$plan) {
        pipe(my $r, my $w) or next;
        my $pid = fork;
        if (!defined $pid) { close $r; close $w; next }
        if (!$pid) {
            close $r;
            setpgrp(0, 0);
            $w->autoflush(1);
            local $SIG{__DIE__};
            eval { _run_calls($runner, $mac, $plan->{$mac}{calls}, sub { print {$w} JSON::PP->new->canonical->encode($_[0]), "\n" }) };
            close $w;
            POSIX::_exit(0);
        }
        close $w;
        $kid{$mac} = $pid;
        $buf{$mac} = '';
        $sel->add($r);
        $self->{_fh}{$mac} = $r;
    }
    my %mac_of = map { fileno($self->{_fh}{$_}) => $_ } keys %kid;
    while ($sel->count) {
        my $left = $deadline - Time::HiRes::time();
        last if $left <= 0;
        for my $fh ($sel->can_read($left)) {
            my $mac = $mac_of{ fileno $fh };
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) { $sel->remove($fh); next }
            $buf{$mac} .= $chunk;
            while ($buf{$mac} =~ s/\A([^\n]*)\n//) {
                my $m = eval { JSON::PP->new->decode($1) };
                $apply->($mac, $m) if ref $m eq 'HASH';
            }
        }
    }
    for my $mac (keys %kid) {    # whatever is still running is stopped, with its children
        kill 'KILL', -$kid{$mac};
        kill 'KILL', $kid{$mac};
        waitpid($kid{$mac}, 0);
        close $self->{_fh}{$mac};
    }
    delete $self->{_fh};
    $self->{pf} = \%pf;
    return;
}

# _lookup($mac, $script, @args): ($state, $stdout, $rc): state 'ok', "not probed", "not reachable" or
# "unknown (...)". An answered call counts when its exit is 0, or the one the script uses to say
# "no" (mirror-status 3: not a mirror here; vm-status 4: not defined here).
sub _lookup ($self, $mac, $script, @args) {
    return (NOT_PROBED) unless $self->{probe} && $self->{runner};
    return (NOT_REACHABLE) unless defined $mac;
    my $e = $self->{pf}{$mac};
    return (NOT_REACHABLE) unless $e && $e->{reach};
    my $r = $e->{res}{ join ' ', $script, @args };
    return ("unknown ($script did not answer within $self->{probe_timeout} s)") unless $r;
    my ($rc, $out, $err) = @$r;
    return ("unknown ($script: " . ($err =~ s/\s+\z//r) . ')') unless defined $rc;
    return ('ok', $out, $rc) if $rc == 0 || ($script eq 'mirror-status' && $rc == 3) || ($script eq 'vm-status' && $rc == 4);
    my ($last) = reverse grep { length } split /\n/, $err;
    return ("unknown ($script exit $rc" . (defined $last ? ": $last" : '') . ')', '', $rc);
}

#--- the records -----------------------------------------------------------------------

sub _definition ($self, $name) {
    my $reg = $self->{registry};
    my $path = $reg->workload_dir($self->{cluster}) . "/$name.json";
    return unless -f $path;
    return _slurp_json($path);
}

sub _record ($self, $name) {
    my $reg = $self->{registry};
    return unless $reg->cluster_exists($self->{cluster}, "workload_$name");
    return eval { $reg->cluster_get_json($self->{cluster}, "workload_$name") };
}

# The legs of one disk: [{index, kind, host, address, pool, zvol, target, portal, spec, size}] from the
# record (its leg specs, in mirror order), else from the definition. Every missing value says so.
sub _legs ($self, $wl, $vmname, $dname, $rdisk, $ddisk, $rvm) {
    my $reg = $self->{registry};
    my @specs = ref $rdisk->{legs} eq 'ARRAY' ? @{ $rdisk->{legs} } : ();
    my @remote = ref $rdisk->{remote} eq 'ARRAY' ? @{ $rdisk->{remote} } : ();
    my @dlegs = ref $ddisk->{legs} eq 'ARRAY' ? @{ $ddisk->{legs} } : ();
    my $compute = $rvm->{host};
    if (!@specs) {    # no record: what the definition says (the spec portal only when it names one)
        for my $l (@dlegs) {
            if (defined $l->{pool}) { push @specs, "local:$l->{pool}/enc/vm/$wl-$vmname-$dname" }
            else { push @specs, 'iscsi:' . ($l->{portal} // '?') . ":$l->{iqn}" }
        }
    }
    my @out;
    my $i = 0;
    for my $spec (@specs) {
        my ($r, $dl);
        my %leg = (index => $i++, spec => $spec, recorded_from => (@{ $rdisk->{legs} // [] } ? 'workload record' : 'workload definition'));
        if ($spec =~ /\Alocal:(.+)\z/) {
            my $ds = $1;
            my ($dl) = grep { defined $_->{pool} } @dlegs;
            @leg{qw(kind host pool zvol target portal)} = ('local', $compute // $dl->{host} // NOT_RECORDED, (split m{/}, $ds)[0], $ds, 'not applicable (local zvol)', 'not applicable');
        }
        elsif ($spec =~ /\Aiscsi:([^:]*):(.+)\z/) {
            my ($portal, $iqn) = ($1, $2);
            ($r) = grep { ($_->{iqn} // '') eq $iqn } @remote;
            ($dl) = grep { ($_->{iqn} // '') eq $iqn } @dlegs;
            my $host = $r->{host} // $dl->{host};
            my $sh = _find_host($reg, $host);
            my $exports = $sh ? (eval { $reg->host_exists($sh->{mac}, 'storage_exports') ? $reg->host_get_json($sh->{mac}, 'storage_exports') : [] } // []) : [];
            my ($exp) = grep { ($_->{iqn} // '') eq $iqn } @$exports;
            my $zvol = $r->{dataset} // $exp->{zvol};
            my $pool = $r->{pool} // (defined $zvol ? (split m{/}, $zvol)[0] : undef);
            $leg{recorded_from} .= ($r->{dataset} ? '' : (defined $exp->{zvol} ? ' and storage_exports of the storage host' : ''));
            @leg{qw(kind host pool zvol target portal)} = ('iscsi', $host // NOT_RECORDED, $pool // NOT_RECORDED, $zvol // NOT_RECORDED, $iqn,
                ($portal ne '?' && length $portal ? $portal : ($exp->{portal} // NOT_RECORDED)));
            $leg{address} = $sh && defined $sh->{ip} ? $sh->{ip} : (($portal ne '?' && length $portal) ? "$portal (portal; host IP not recorded)" : NOT_RECORDED);
            $leg{host_known} = $sh ? JSON::PP::true : JSON::PP::false;
            $leg{_mac} = $sh ? $sh->{mac} : undef;
        }
        else {
            @leg{qw(kind host pool zvol target portal)} = ('unknown', NOT_RECORDED, NOT_RECORDED, NOT_RECORDED, NOT_RECORDED, NOT_RECORDED);
            $leg{note} = "leg spec '$spec' is not local: or iscsi:";
        }
        $leg{address} //= do { my $h = _find_host($reg, $leg{host}); $h && defined $h->{ip} ? $h->{ip} : NOT_RECORDED };
        $leg{size} = $r->{size} // $ddisk->{size} // NOT_RECORDED;
        $leg{size_note} = 'the disk size (the leg zvol has no size of its own on record)';
        push @out, \%leg;
    }
    return \@out;
}


# What the nodes say, per leg and per mirror, and the guest's live state. Needs _probe_all done.
sub _fill_live ($self, $ctx) {
    my $probe = $self->{probe} && $self->{runner};
    for my $v (@{ $ctx->{vms} }) {
        my $ch = $v->{_ch};
        # the guest
        my %g = (state => NOT_PROBED, reason => NOT_APPLIC);
        if ($probe) {
            if (!defined $ch->{mac}) { $g{state} = 'unknown (compute host not in the registry)' }
            else {
                my ($st, $out, $rc) = $self->_lookup($ch->{mac}, 'vm-status', $v->{vm});
                if ($st ne 'ok') { $g{state} = $st }
                elsif ($rc == 4) { $g{state} = 'not defined on the compute host' }
                else {
                    my $p = HPS::GuestHeal::parse_status($out, $v->{vm});
                    if ($p) { $g{state} = $p->{state}; $g{reason} = $p->{reason} if defined $p->{reason} }
                    else { $g{state} = 'unknown (vm-status printed no VM line)' }
                }
            }
        }
        $v->{live_guest} = \%g;
        for my $d (@{ $v->{storage} }) {
            my ($mst, $mout) = ($d->{mirrored} && $probe && defined $ch->{mac}) ? $self->_lookup($ch->{mac}, 'mirror-status', $d->{mirror_name})
                : !$d->{mirrored} ? (NOT_APPLIC) : !$probe ? (NOT_PROBED) : ('unknown (compute host not in the registry)');
            for my $l (@{ $d->{legs} }) {
                my %live = map { $_ => NOT_PROBED } qw(host_reachable zvol_exists target_exported session device_state array_member);
                my $mac = $l->{kind} eq 'local' ? $ch->{mac} : $l->{_mac};
                if ($probe) {
                    if (!defined $mac) { $live{$_} = 'unknown (host not in the registry)' for keys %live }
                    else {
                        $live{host_reachable} = $self->{pf}{$mac}{reach} ? 'yes' : NOT_REACHABLE;
                        if (defined $l->{pool} && $l->{pool} ne NOT_RECORDED && defined $l->{zvol} && $l->{zvol} ne NOT_RECORDED) {
                            my ($st, $out) = $self->_lookup($mac, 'storage-zvol-list', $l->{pool});
                            $live{zvol_exists} = $st ne 'ok' ? $st : $out =~ /^\Q$l->{zvol}\E\s/m ? 'yes' : 'no';
                        }
                        else { $live{zvol_exists} = 'unknown (zvol or pool not recorded)' }
                        if ($l->{kind} eq 'iscsi') {
                            my ($st, $out) = $self->_lookup($mac, 'iscsi-status');
                            $live{target_exported} = $st ne 'ok' ? $st : index($out, $l->{target}) >= 0 ? 'yes' : 'no';
                        }
                        else { $live{target_exported} = NOT_APPLIC }
                        if (!$d->{mirrored}) { @live{qw(session device_state array_member)} = (NOT_APPLIC) x 3 }
                        elsif ($mst ne 'ok') { @live{qw(session device_state array_member)} = ($mst) x 3 }
                        else {
                            my ($s, $dv, $m) = $mout =~ /^LEGSTATE \Q$l->{spec}\E session=(\S+) device=(\S+)(?: member=(\S+))?/m;
                            my $nr = 'not reported by this node image';
                            $live{session} = $l->{kind} eq 'local' ? NOT_APPLIC : ($s // $nr);
                            $live{device_state} = $l->{kind} eq 'local' ? NOT_APPLIC : ($dv // $nr);
                            $live{array_member} = $m // $nr;
                        }
                    }
                }
                $l->{live} = \%live;
            }
            my %m = (host_reachable => NOT_PROBED, mirror_state => NOT_PROBED, array_state => NOT_PROBED);
            if (!$d->{mirrored}) { %m = (host_reachable => NOT_APPLIC, mirror_state => 'not applicable (one leg, no mirror)', array_state => NOT_APPLIC) }
            elsif ($probe) {
                $m{host_reachable} = defined $ch->{mac} ? ($self->{pf}{ $ch->{mac} }{reach} ? 'yes' : NOT_REACHABLE) : 'unknown (compute host not in the registry)';
                if ($mst eq 'ok') {
                    my ($ms) = reverse $mout =~ /^MIRROR \S+ (\S+)/mg;
                    my ($as) = $mout =~ /^ARRAY \S+ array_state=(\S+)/m;
                    $m{mirror_state} = $ms // 'unknown (no MIRROR line)';
                    $m{mirror_state} = 'absent: not assembled on this node' if $m{mirror_state} eq 'absent';
                    $m{array_state} = $as // 'not reported by this node image';
                }
                else { @m{qw(mirror_state array_state)} = ($mst, $mst) }
            }
            $d->{live_mirror} = \%m;
        }
        delete $_->{_mac} for map { @{ $_->{legs} } } @{ $v->{storage} };
    }
    return;
}

# The calls every node of the report is asked, then the probes (all at once).
sub _probe_plan ($self, $ctx) {
    my %plan;
    my $add = sub ($mac, $script, @args) { $plan{$mac}{calls}{ join ' ', $script, @args } = [ $script, @args ] if defined $mac };
    for my $v (@{ $ctx->{vms} }) {
        my $ch = $v->{_ch};
        $ctx->{names}{ $ch->{mac} } = $ch->{name} if defined $ch->{mac};
        $add->($ch->{mac}, 'vm-status', $v->{vm});
        for my $d (@{ $v->{storage} }) {
            $add->($ch->{mac}, 'mirror-status', $d->{mirror_name}) if $d->{mirrored};
            for my $l (@{ $d->{legs} }) {
                my $mac = $l->{kind} eq 'local' ? $ch->{mac} : $l->{_mac};
                next unless defined $mac;
                $ctx->{names}{$mac} = $l->{host} if $l->{kind} ne 'local';
                $add->($mac, 'storage-zvol-list', $l->{pool}) if defined $l->{pool} && $l->{pool} ne NOT_RECORDED && defined $l->{zvol} && $l->{zvol} ne NOT_RECORDED;
                $add->($mac, 'iscsi-status') if $l->{kind} eq 'iscsi';
            }
        }
    }
    return \%plan;
}

#--- failures and errors ---------------------------------------------------------------

# The part of a text that says what happened: REFUSED/FAILED/DIVERGED/UNREADABLE ... to the
# end, else the text.
sub _line ($t) {
    return _tidy($1) if $t =~ /\b((?:REFUSED|FAILED|DIVERGED|UNREADABLE) .*?)(?:\)?\s*\z)/;
    return _tidy($t);
}

sub _verb_step ($t) {
    # an event of hps-workload: "<verb> <name>: step N/M <script> exited R: ..." or "<verb> <name> refused: ..."
    return ($1, "step $2 $3 exited $4") if $t =~ /\A([a-z-]+) \S+: step (\d+\/\d+) (\S+) exited (\d+)/;
    return ($1, undef) if $t =~ /\A([a-z-]+) \S+ refused/;
    my ($v, $rc) = $t =~ /\b((?:vm|mirror|storage|iscsi)-[a-z-]+) [^;]*?exit (\d+)/ ? ($1, $2) : ();
    return (defined $v ? ($v, "exit $rc") : (undef, undef));
}

# A line as shown: runs of rsyslog's control-character escapes (#010 and the like) collapsed to one mark, and
# no longer than MAX_LINE characters, with an explicit truncation mark.
sub _tidy ($t) {
    $t =~ s/(?:\s*#0[0-3][0-9]\s*){1,}/ [ctl] /g;
    $t =~ s/\s+\z//;
    return $t if length $t <= MAX_LINE;
    return substr($t, 0, MAX_LINE) . ' ...[truncated, ' . (length($t) - MAX_LINE) . ' more characters]';
}

# How specific a source is: of two entries for one line the more specific name is kept.
sub _rank ($source) {
    return $source =~ /\Aissue / ? 5 : $source =~ /\Ajobs\// ? 4 : $source eq 'events.log' ? 3 : $source =~ /\Asyslog of / ? 2 : 1;
}

# The line as one source or another may have framed it: no [tag] prefix, no event marker.
sub _normal ($line) {
    my $l = $line;
    $l =~ s/\A\s*\[[^\]]*\]\s+//;
    $l =~ s/\bHPS-(?:EVENT|ALERT) pri=\S+ kind=\S+ subject=\S+ state=\S+ //;
    $l =~ s/\s+/ /g;
    $l =~ s/\s+\z//;
    return $l;
}

# _dedupe(@entries): one entry per (time, normalised line); the more specific source wins, and of
# two of one source the one that keeps its [tag].
sub _dedupe (@e) {
    my %best;
    my @order;
    for my $e (@e) {
        my $k = "$e->{epoch}|" . _normal($e->{line});
        if (!$best{$k}) { $best{$k} = $e; push @order, $k; next }
        my $b = $best{$k};
        my ($re, $rb) = (_rank($e->{source}), _rank($b->{source}));
        $best{$k} = $e if $re > $rb || ($re == $rb && $e->{line} =~ /\A\s*\[/ && $b->{line} !~ /\A\s*\[/);
    }
    return map { $best{$_} } @order;
}

sub _jobs ($self, $name, $cut) {
    my $dir = $self->{jobs_dir} or return [];
    my @files = grep { (stat $_)[9] >= $cut } glob("$dir/failed/*.result.json");
    @files = (sort { (stat $b)[9] <=> (stat $a)[9] } @files)[ 0 .. ($#files < 199 ? $#files : 199) ];
    my @out;
    for my $f (@files) {
        my $j = _slurp_json($f) or next;
        next unless ($j->{kind} // '') =~ /\Aworkload-/;
        my $named = ref $j->{args} eq 'ARRAY' ? (($j->{args}[0] // '') eq $name) : (($j->{stderr} // '') . ($j->{stdout} // '')) =~ /(?<![A-Za-z0-9-])\Q$name\E(?![A-Za-z0-9-])/;
        push @out, $j if $named;
    }
    return \@out;
}

sub _issues ($self, $name, $vm, $mirrors, $iqns) {
    my $reg = $self->{registry};
    my $dir = $reg->issues_dir($self->{cluster});
    return [] unless -d $dir;
    $self->{_issues_all} //= [ HPS::Issues->new(registry => $reg, cluster => $self->{cluster}, dir => $dir)->all ];
    my %mir = map { $_ => 1 } @$mirrors;
    my @hit;
    for my $i (@{ $self->{_issues_all} }) {
        my $f = $i->{fields} // {};
        my $leg = $f->{leg} // '';
        my $about = (defined $f->{workload} && $f->{workload} eq $name) || (defined $f->{guest} && $f->{guest} eq $vm)
            || (defined $f->{mirror} && $mir{ $f->{mirror} }) || scalar(grep { length $_ && index($leg, $_) >= 0 } @$iqns);
        push @hit, $i if $about;
    }
    return \@hit;
}

sub _issue_view ($i) {
    my $h = $i->{heal} // {};
    return { id => $i->{id}, kind => $i->{kind}, state => $i->{state}, severity => $i->{severity} // NOT_RECORDED,
        summary => $i->{summary} // NOT_RECORDED, opened_at => $i->{opened_at} // NOT_RECORDED,
        last_seen_at => $i->{last_seen_at} // NOT_RECORDED, heal_attempts => $h->{attempts} // 0,
        heal_last_at => $h->{last_at} // NOT_RECORDED, heal_last_result => $h->{last_result} // NOT_RECORDED,
        heal_cause => $h->{cause} // NOT_RECORDED };
}

# The log sources, read once for every VM of the report: ($events, $ips, $syslog) lists of entries
# {epoch, time, source, line, ev..., level}.
sub _read_logs ($self, $ctx, $cut) {
    my $log = $self->{log} or return ([], [], {}, 'no log reader');
    my $dir = $log->log_dir;
    my $name = $ctx->{name};
    my (%w, %host_ip);
    $w{$_} = 1 for ($name, map { ($_->{vm}, @{ $_->{_mirrors} }, @{ $_->{_iqns} }) } @{ $ctx->{vms} });
    my @words = sort keys %w;
    my $dom = eval { $log->_domain };
    my @ev = grep { HPS::Log::own_host($_->{host}, $dom) }
        HPS::Workload::LogScan::scan([ HPS::Workload::LogScan::view_files($dir, 'events', $cut) ], \&HPS::Log::parse_event, [$name], $cut, 'events.log');
    my @ips;
    for my $sub ('ips/hps', 'ips') {
        my @files = HPS::Workload::LogScan::day_files("$dir/$sub", $cut);
        push @ips, grep { $_->{message} !~ /\Ahps-monitor: (?:host=|tick )/ }
            HPS::Workload::LogScan::scan(\@files, \&HPS::Log::parse_syslog, \@words, $cut, "IPS log ($sub)");
    }
    my %sys;
    for my $v (@{ $ctx->{vms} }) {
        my $ip = $v->{_ch}{ip} or next;
        next if exists $sys{$ip};
        $sys{$ip} = [ HPS::Workload::LogScan::scan([ HPS::Workload::LogScan::day_files("$dir/$ip", $cut) ], \&HPS::Log::parse_syslog,
            [ map { ($_->{vm}, @{ $_->{_mirrors} }) } grep { ($_->{_ch}{ip} // '') eq $ip } @{ $ctx->{vms} } ], $cut, 'syslog of ' . $v->{_ch}{name}) ];
    }
    return (\@ev, \@ips, \%sys, undef);
}

sub _mentions ($text, @words) {
    my @w = grep { length } @words;
    return 0 unless @w;
    my $re = HPS::Workload::LogScan::word_re(@w);
    return $text =~ $re ? 1 : 0;
}

# Per VM: ($candidates, $infos): the failures (verb, step, line, time, source, and whether and how they
# were superseded) and the other error lines.
sub _vm_failures ($self, $ctx, $v, $logs, $cut) {
    my ($name, $vn) = ($ctx->{name}, $v->{vm});
    my ($ev, $ips, $sys, $lerr) = @$logs;
    my (@fail, @info, @done);
    for my $e (@$ev) {
        next unless ($e->{kind} // '') eq 'workload' && defined $e->{subject} && ($e->{subject} eq $name || $e->{subject} eq "$name/$vn");
        my $text = $e->{text} // $e->{message};
        if (($e->{state} // '') eq 'done') { push @done, { epoch => $e->{epoch}, verb => ($text =~ /\A([a-z-]+) / ? $1 : ''), at => $e->{time} }; next }
        my $bad = ($e->{state} // '') =~ /\A(?:refused|failed)\z/;
        next unless $bad || ($e->{state} // '') eq 'unreadable' || ($e->{pri} // '') =~ /\A(?:warning|urgent)\z/;
        my ($verb, $step) = _verb_step($text);
        my $c = { epoch => $e->{epoch}, at => $e->{time}, source => 'events.log', verb => $verb // NOT_RECORDED, step => $step // NOT_RECORDED, line => _line($text) };
        push @{ $bad ? \@fail : \@info }, $c;
    }
    for my $j (@{ $self->_jobs($name, $cut) }) {
        my ($last) = reverse grep { /\S/ } split /\n/, ($j->{stderr} // '');
        push @fail, { epoch => _epoch($j->{finished_at}) // 0, at => $j->{finished_at} // NOT_RECORDED, source => "jobs/failed/$j->{id}",
            verb => ($j->{kind} // '') =~ s/\Aworkload-//r, step => NOT_RECORDED, line => $last // "exit $j->{exit}" };
    }
    for my $i (@{ $self->_issues($name, $vn, $v->{_mirrors}, $v->{_iqns}) }) {
        my @trail = @{ $i->{trail} // [] };
        for my $ti (0 .. $#trail) {
            my $t = $trail[$ti];
            my $ep = _epoch($t->{at}) // 0;
            next if $ep < $cut;
            my $d = $t->{detail} // '';
            next unless ($t->{event} // '') =~ /\A(?:heal|failed|escalated|needs-human)\z/ || $d =~ /\b(?:REFUSED|FAILED|failed)\b/;
            my ($verb, $step) = _verb_step($d);
            my $c = { epoch => $ep, at => $t->{at} // NOT_RECORDED, source => "issue $i->{id} trail ($t->{event})", verb => $verb // NOT_RECORDED,
                step => $step // NOT_RECORDED, line => _line($d), is_heal => (($t->{event} // '') eq 'heal' && $d =~ /\bexit [1-9]|REFUSED|FAILED|failed/ ? 1 : 0) };
            if ($c->{is_heal}) {
                # fixed since: the issue is resolved, or a later heal attempt of it worked
                if (($i->{state} // '') eq 'resolved') {
                    my $r = $i->{resolution} // {};
                    $c->{super} = { at => $i->{resolved_at} // NOT_RECORDED, by => "issue $i->{id} resolved" . (defined $r->{by} ? " by $r->{by}" : '') };
                }
                else {
                    for my $later (@trail[ $ti + 1 .. $#trail ]) {
                        next unless ($later->{event} // '') eq 'heal' && ($later->{detail} // '') =~ /\bexit 0\b/;
                        $c->{super} = { at => $later->{at}, by => "issue $i->{id} trail (a later heal attempt worked)" };
                        last;
                    }
                }
            }
            push @{ $c->{is_heal} ? \@fail : \@info }, $c;
        }
    }
    for my $c (@fail) {    # fixed since: a later success of the same operation
        next if $c->{super};
        my ($d) = sort { $b->{epoch} <=> $a->{epoch} } grep { $_->{epoch} > $c->{epoch} && $_->{verb} eq $c->{verb} } @done;
        $c->{super} = { at => $d->{at}, by => "events.log: $d->{verb} $name ok" } if $d;
    }
    # the IPS log and the compute host's syslog: lines that mention this VM (or only the workload)
    my @mine = ($vn, @{ $v->{_mirrors} }, @{ $v->{_iqns} });
    for my $e (@$ips, @{ $sys->{ $v->{_ch}{ip} // '' } // [] }) {
        next if ($e->{level} // 'info') eq 'info' && ($e->{pri} // '') !~ /\A(?:warning|urgent)\z/;
        my $text = $e->{text} // $e->{message};
        next unless _mentions($text, @mine) || (_mentions($text, $name) && !(grep { _mentions($text, $_->{vm}, @{ $_->{_mirrors} }) } grep { $_ != $v } @{ $ctx->{vms} }));
        push @info, { epoch => $e->{epoch}, at => $e->{time}, source => $e->{source}, verb => NOT_RECORDED, step => NOT_RECORDED, line => $text };
    }
    return (\@fail, \@info);
}

sub _why ($self, $v, $fail, $generated) {
    my ($newest) = sort { $b->{epoch} <=> $a->{epoch} } @$fail;
    my $last = $newest ? { at => $newest->{at}, source => $newest->{source}, verb => $newest->{verb}, step => $newest->{step}, line => $newest->{line} }
        : { at => NOT_RECORDED, source => NOT_RECORDED, verb => NOT_RECORDED, step => NOT_RECORDED, line => NOT_RECORDED };
    my $g = $v->{live_guest};
    my %w;
    if ($g->{state} eq 'running') {
        %w = (status => 'guest-running', at => $generated, source => "live vm-status on $v->{compute_host}{name}", verb => NOT_APPLIC, step => NOT_APPLIC,
            line => 'nothing currently prevents a start: the guest is running (live state)');
        $_->{super} //= { at => $generated, by => 'the guest is running (live vm-status)' } for @$fail;
    }
    elsif (!$newest) {
        %w = (status => 'none-on-record', at => NOT_RECORDED, source => NOT_RECORDED, verb => NOT_RECORDED, step => NOT_RECORDED,
            line => 'no failed or refused operation of this workload is on record in the events view, the failed jobs or the issue trails');
    }
    elsif ($newest->{super}) {
        %w = (status => 'superseded', at => $newest->{super}{at}, source => $newest->{super}{by}, verb => NOT_APPLIC, step => NOT_APPLIC,
            line => 'nothing currently prevents a start on record: the last failure has been fixed since');
    }
    else { %w = (status => 'current-failure', %$last) }
    $w{last_failure} = $last;
    $w{note} = $w{status} eq 'current-failure' ? NOT_APPLIC
        : $newest ? "the last failure ($newest->{verb}, $newest->{at}, $newest->{source}) is listed under LAST ERRORS as superseded" : NOT_APPLIC;
    $w{note} .= '; the live guest state could not be read: ' . $g->{state} if $g->{state} =~ /\A(?:not reachable|unknown)/ && $w{status} ne 'current-failure';
    return \%w;
}

#--- the report ------------------------------------------------------------------------

# The commands, as {where, command, comment}. where: "operator" (through the operator route) or
# "ips-shell" (a shell on the IPS: hps-run.sh answers insufficient privilege to the operator route).
sub _reconstruct ($vm, $wl) {
    my (@op, @sh);
    my $ch = $vm->{compute_host}{name};
    for my $d (@{ $vm->{storage} }) {
        if (!$d->{mirrored}) {
            my ($l) = @{ $d->{legs} };
            push @op, { where => 'operator', command => "hps-storage $ch up", comment => "disk $d->{disk} has one leg and no mirror: it is the zvol " . ($l ? $l->{zvol} : NOT_RECORDED) . " on $ch; this imports the pool and unlocks it" };
            next;
        }
        my %seen;
        for my $l (grep { $_->{kind} eq 'iscsi' } @{ $d->{legs} }) {
            next if $seen{ $l->{host} }++ || $l->{host} eq NOT_RECORDED;
            push @op, { where => 'operator', command => "hps-storage $l->{host} up", comment => "imports the pool, unlocks it and exports the targets of storage host $l->{host}" };
        }
        push @sh, { where => 'ips-shell', command => "scripts/hps-run.sh $ch mirror-status $d->{mirror}", comment => 'what the compute host says now' };
        if (grep { $_->{spec} =~ /\?/ || $_->{target} eq NOT_RECORDED } @{ $d->{legs} }) {
            push @sh, { where => 'ips-shell', command => 'none', comment => "disk $d->{disk}: a leg is not recorded; no command is printed that would guess it" };
            next;
        }
        push @sh, { where => 'ips-shell', command => "scripts/hps-run.sh $ch mirror-assemble $d->{mirror} " . join(' ', map { "--leg $_->{spec}" } @{ $d->{legs} }),
            comment => 'the reconstruction of last resort: assembles the mirror from its recorded legs, as start does' };
    }
    push @op, { where => 'operator', command => "hps-workload start $wl --vm $vm->{vm}", comment => 'assembles the mirrors the same way (from the recorded legs), then starts the guest' } if @op || @sh;
    return [ @op, @sh ];
}

sub _load ($self, $name, %o) {
    my $reg = $self->{registry};
    $self->{cluster} //= $reg->active_cluster;
    my $def = $self->_definition($name);
    my $rec = $self->_record($name);
    my @notes;
    die HPS::Keysafe::Error->new('notfound', "no workload '$name': no definition and no record") unless $def || $rec;
    push @notes, "no workload record: the workload is not created (or was destroyed); the storage shown is what its definition says" unless $rec;
    push @notes, "no readable definition workloads/$name.json: storage shown from the record alone" unless $def;
    my %dvm = map { $_->{name} => $_ } @{ $def->{vms} // [] };
    my @names = sort keys %{ { map { $_ => 1 } (keys %dvm, keys %{ $rec->{vms} // {} }) } };
    if (defined $o{vm}) {
        die HPS::Keysafe::Error->new('notfound', "workload '$name' has no VM '$o{vm}' (VMs: " . join(', ', @names) . ')') unless grep { $_ eq $o{vm} } @names;
        @names = ($o{vm});
    }
    my @vms;
    for my $vn (@names) {
        my ($rvm, $dv) = ($rec->{vms}{$vn} // {}, $dvm{$vn} // {});
        my $cname = $rvm->{host} // $dv->{compute_host} // ((grep { defined $_->{pool} } map { @{ $_->{legs} // [] } } @{ $dv->{disks} // [] })[0] // {})->{host};
        my $ch = _find_host($reg, $cname) // { name => $cname, mac => undef, ip => undef };
        my %dd = map { $_->{name} => $_ } @{ $dv->{disks} // [] };
        my @dn = sort keys %{ { map { $_ => 1 } (keys %dd, keys %{ $rvm->{disks} // {} }) } };
        my (@disks, @mirrors, @iqns);
        for my $dn (@dn) {
            my $legs = $self->_legs($name, $vn, $dn, $rvm->{disks}{$dn} // {}, $dd{$dn} // {}, { host => $cname });
            my $mirror = ($rvm->{disks}{$dn}{md} // '') =~ m{/dev/md/(.+)\z} ? $1 : "$vn-$dn";
            my $mirrored = @$legs == 2 ? 1 : 0;
            push @mirrors, $mirror if $mirrored;
            push @iqns, map { $_->{target} } grep { $_->{kind} eq 'iscsi' } @$legs;
            push @disks, { disk => $dn, mirror => ($mirrored ? $mirror : 'not applicable (one leg, no mirror)'), mirror_name => $mirror,
                size => $dd{$dn}{size} // (defined $dd{$dn}{memory} ? "held in the memory of the host: $dd{$dn}{memory}" : undef) // (defined $dd{$dn}{host_disk} ? "a whole disk of the host: $dd{$dn}{host_disk}" : @$legs ? $legs->[0]{size} : undef) // NOT_RECORDED, mirrored => $mirrored, device => $rvm->{disks}{$dn}{md} // NOT_RECORDED, legs => $legs };
        }
        push @vms, { vm => $vn, _ch => $ch, _mirrors => \@mirrors, _iqns => \@iqns,
            compute_host => { name => $cname // NOT_RECORDED, address => $ch->{ip} // NOT_RECORDED, recorded_from => defined $rvm->{host} ? 'workload record' : defined $cname ? 'workload definition' : NOT_RECORDED },
            recorded_state => $rvm->{state} // NOT_RECORDED, last_owner => $rvm->{last_owner} // NOT_RECORDED, storage => \@disks };
    }
    return { name => $name, rec => $rec, notes => \@notes, vms => \@vms, names => {} };
}

sub _head ($self, $ctx) {
    my $gen = _iso($self->{now});
    my $h = int($self->{since} / 3600 * 10 + 0.5) / 10;
    return { schema => SCHEMA, workload => $ctx->{name}, cluster => $self->{cluster}, generated_at => $gen,
        state => $ctx->{rec}{state} // NOT_RECORDED, probed => ($self->{probe} ? JSON::PP::true : JSON::PP::false),
        log_window => { since_seconds => $self->{since} + 0, hours => $h + 0, max_lines => MAX_ERRORS, text => "last errors: newest " . MAX_ERRORS . " within $h h" } };
}

# report($name, vm => $vm, on_storage => sub ($partial)): the structure. on_storage is called as soon as the
# recorded and live storage is known, before any log is read (the CLI prints it then).
sub report ($self, $name, %o) {
    my $ctx = $self->_load($name, %o);
    my $plan = $self->_probe_plan($ctx);
    $self->_probe_all($plan);
    if ($self->{probe} && $self->{runner}) {
        for my $mac (sort keys %$plan) {
            push @{ $ctx->{notes} }, "node " . ($ctx->{names}{$mac} // $mac) . ": no answer within $self->{probe_timeout} s; its live facts read not reachable"
                unless $self->{pf}{$mac} && defined $self->{pf}{$mac}{reach};
        }
    }
    $self->_fill_live($ctx);
    my $head = $self->_head($ctx);
    if ($o{on_storage}) {
        my %p = (%$head, notes => $ctx->{notes});
        $p{vms} = [ map { my $v = $_; +{ map { $_ => $v->{$_} } qw(vm compute_host recorded_state live_guest last_owner storage) } } @{ $ctx->{vms} } ];
        $o{on_storage}->(\%p);
    }
    my $cut = $self->{now} - $self->{since};
    my $logs = [ $self->_read_logs($ctx, $cut) ];
    my @vms;
    for my $v (@{ $ctx->{vms} }) {
        my ($fail, $info) = $self->_vm_failures($ctx, $v, $logs, $cut);
        my $why = $self->_why($v, $fail, $head->{generated_at});
        my @e = _dedupe(
            (map { +{ %$_, status => ($_->{super} ? 'superseded' : 'open'), sup_at => $_->{super} ? $_->{super}{at} : NOT_APPLIC, sup_by => $_->{super} ? $_->{super}{by} : NOT_APPLIC } } @$fail),
            (map { +{ %$_, status => 'info', sup_at => NOT_APPLIC, sup_by => NOT_APPLIC } } @$info));
        @e = sort { $b->{epoch} <=> $a->{epoch} } @e;
        @e = @e[ 0 .. (MAX_ERRORS - 1) ] if @e > MAX_ERRORS;
        my $oi = [ map { _issue_view($_) } grep { $_->{state} ne 'resolved' } @{ $self->_issues($ctx->{name}, $v->{vm}, $v->{_mirrors}, $v->{_iqns}) } ];
        my $out = { map { $_ => $v->{$_} } qw(vm compute_host recorded_state live_guest last_owner storage) };
        $out->{why_it_will_not_start} = $why;
        $out->{open_issues} = $oi;
        $out->{last_errors} = [ map { +{ time => $_->{at}, source => $_->{source}, line => _tidy($_->{line}), status => $_->{status},
            superseded_at => $_->{sup_at}, superseded_by => $_->{sup_by} } } @e ];
        $out->{reconstruct} = _reconstruct($out, $ctx->{name});
        push @vms, $out;
    }
    my $res = { %$head, vms => \@vms, notes => $ctx->{notes} };
    $res->{notes} = [ @{ $ctx->{notes} }, "the log sources could not be read: $logs->[3]" ] if defined $logs->[3];
    return _redact($res);
}

# Nothing that looks like a secret is shown (the log reader's own test): such a string becomes
# "[redacted]".
sub _redact ($x) {
    if (ref $x eq 'HASH')  { $x->{$_} = _redact($x->{$_}) for keys %$x; return $x }
    if (ref $x eq 'ARRAY') { $_ = _redact($_) for @$x; return $x }
    return $x if ref $x || !defined $x;
    return HPS::Log::is_secret($x) ? '[redacted]' : $x;
}

#--- text ------------------------------------------------------------------------------

sub render_head ($r) {
    my $o = "Workload $r->{workload} (cluster $r->{cluster}): $r->{state}; report at $r->{generated_at}; live facts "
        . ($r->{probed} ? 'from the nodes that answer' : 'not probed (--no-probe)') . "\n";
    $o .= "  note: $_\n" for @{ $r->{notes} };
    return $o;
}

sub render_storage ($v) {
    my $g = $v->{live_guest};
    my $o = "\n=== VM $v->{vm}: recorded $v->{recorded_state}; live " . ($g->{reason} ne NOT_APPLIC ? "$g->{state} ($g->{reason})" : $g->{state}) . ", last owner $v->{last_owner}\n";
    $o .= "STORAGE (recorded on the IPS)\n";
    $o .= "  compute host $v->{compute_host}{name} ($v->{compute_host}{address}), from the $v->{compute_host}{recorded_from}\n";
    for my $d (@{ $v->{storage} }) {
        $o .= "  disk $d->{disk}: " . ($d->{mirrored} ? "mirror $d->{mirror}" : $d->{mirror}) . ", size $d->{size}, device $d->{device}\n";
        for my $l (@{ $d->{legs} }) {
            $o .= "    leg $l->{index} ($l->{kind}): storage host $l->{host} ($l->{address}), pool $l->{pool}, zvol $l->{zvol}, target $l->{target}\n";
            $o .= "      spec $l->{spec}; portal $l->{portal}; size $l->{size}; recorded from $l->{recorded_from}\n";
            my $x = $l->{live};
            $o .= "      live: host $x->{host_reachable}; zvol exists $x->{zvol_exists}; target exported $x->{target_exported}; session $x->{session}; device $x->{device_state}; in the array: $x->{array_member}\n";
        }
        my $m = $d->{live_mirror};
        $o .= "    live mirror (on $v->{compute_host}{name}): $m->{mirror_state}; array_state $m->{array_state}\n";
    }
    return $o;
}

sub render_rest ($v, $r) {
    my $o = '';
    my $w = $v->{why_it_will_not_start};
    $o .= "WHY IT WILL NOT START\n";
    if ($w->{status} eq 'current-failure') { $o .= "  $w->{verb}, $w->{step}, at $w->{at}, from $w->{source}\n  $w->{line}\n" }
    else {
        $o .= "  $w->{line}" . ($w->{status} eq 'none-on-record' ? '' : " (at $w->{at}; $w->{source})") . "\n";
        $o .= "  last failure, superseded: $w->{last_failure}{verb}, $w->{last_failure}{step}, at $w->{last_failure}{at}, from $w->{last_failure}{source}\n    $w->{last_failure}{line}\n"
            if $w->{status} ne 'none-on-record' && $w->{last_failure}{at} ne NOT_RECORDED;
        $o .= "  note: $w->{note}\n" if $w->{note} ne NOT_APPLIC && $w->{note} =~ /live guest state/;
    }
    $o .= "  open issue $_->{id} ($_->{kind}, $_->{state}, $_->{severity}): $_->{summary}\n    healer, $_->{heal_attempts} attempt(s), last $_->{heal_last_at}: $_->{heal_last_result}" . ($_->{heal_cause} eq NOT_RECORDED ? '' : " (cause: $_->{heal_cause})") . "\n" for @{ $v->{open_issues} };
    $o .= "  no open HPS-ISSUE names this VM\n" unless @{ $v->{open_issues} };
    $o .= "LAST ERRORS ($r->{log_window}{text}; newest first)\n";
    for my $e (@{ $v->{last_errors} }) {
        $o .= "  $e->{time}  [$e->{source}]  " . ($e->{status} eq 'superseded' ? "(superseded $e->{superseded_at}: $e->{superseded_by}) " : '') . "$e->{line}\n";
    }
    $o .= "  none found in the sources read\n" unless @{ $v->{last_errors} };
    $o .= "TO RECONSTRUCT BY HAND\n";
    my @op = grep { $_->{where} eq 'operator' } @{ $v->{reconstruct} };
    my @sh = grep { $_->{where} eq 'ips-shell' } @{ $v->{reconstruct} };
    $o .= "  as an operator (through the operator route):\n" . join('', map { "    $_->{command}    # $_->{comment}\n" } @op) if @op;
    $o .= "  in a shell on the IPS, when the above does not do it (hps-run.sh is not available to the operator route):\n" . join('', map { "    $_->{command}    # $_->{comment}\n" } @sh) if @sh;
    $o .= "  nothing to reconstruct\n" unless @op || @sh;
    return $o;
}

sub render ($r) {
    my $o = render_head($r);
    $o .= render_storage($_) . render_rest($_, $r) for @{ $r->{vms} };
    return $o;
}

1;
