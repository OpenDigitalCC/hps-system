package HPS::IssueWatch;
# hps-issue-watch (docs/ISSUES.md): follows the IPS's incoming syslog files of
# every node (<log>/<sender ip>/<YYYY-MM-DD>.log, HPS::Log) from their end,
# applies the trigger rules (lib/hps-issue-rules.conf) to each new line and
# opens or resolves issues in the register (HPS::Issues).
#
# Rules file: one rule per line, "#" comments, blank lines ignored.
#   marker <kind> <severity> <key fields>
#       how an "HPS-ISSUE open|resolve kind=<kind> k=v ..." marker line of that
#       kind is keyed (fields comma-separated, e.g. host,mirror) and its default
#       severity. A marker of a kind with no marker rule is keyed by host,
#       severity warning. A marker's own severity=urgent|warning wins.
#   open <kind> <severity> <key fields> [from=ips] [each=1] [after=N/S] [urgent_after=S] <regex>
#   resolve <kind> - <key fields> [from=ips] [each=1] [settle=S] <regex>
#       a Perl regex matched against "<tag>: <message>" of a line; its named
#       captures, plus host (the line's host, short name), are the fields.
#       after=N/S: open only at the Nth match of the same key within S seconds.
#       settle=S (resolve rules): the resolve is held S seconds; an open of
#       the same key meanwhile cancels it. urgent_after=S (open rules): a new
#       issue becomes urgent when still unresolved S seconds after it opened.
#       each=1: the regex acts on every match in the line, not the first only
#       (a monitor line that names several guests): the fields captured by an
#       earlier match of the line carry on to the next one (a host named once
#       at the start of the line, a guest per match; \G continues where the last
#       match ended).
#       from=ips: a rule for the IPS's own hps lines (ips/hps/<date>.log, where
#       hps-monitor's results are filed), and only for them. Node lines go
#       through the other rules and the markers; the IPS's lines through the
#       from=ips rules only (never a marker).
#
# Only the hosts of this cluster count: an action whose host (short name) is
# neither the IPS itself nor a host of the registry sending from one of its own
# addresses is dropped (the IPS may receive another cluster's forwarded
# syslog, from that cluster's IPS); the first such line of a host is logged,
# then once an hour (known_host).
#
# Following: the newest file of each sender directory and of ips/hps, from a
# byte offset. The
# offsets are saved in a state file (<issues dir>/.watch-state.json) after each
# poll that read something. On start a state file younger than `catchup`
# seconds (default 300) is resumed, so a restart misses nothing it had not
# read; an older or missing one is ignored and every file is followed from its
# current end: lines written while the watcher was down longer than that are
# never read (no replay of old problems; the trade-off is that a problem
# reported in that gap is not caught until it is reported again). A directory
# or day file that appears after the start is read from its beginning (it is
# new). Only complete lines are read; at most max_read bytes per file per poll.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Fcntl qw(SEEK_SET);
use Sys::Hostname ();
use FindBin ();
use JSON::PP ();
use HPS::Log ();
use HPS::Freeze ();
use HPS::Issues ();
use HPS::Registry ();
use HPS::HostVmWatch ();
use HPS::RefusalWatch ();

use constant CATCHUP  => 300;
use constant MAX_READ => 4 * 1024 * 1024;

my $IP_RE  = qr/\A[0-9]{1,3}(?:\.[0-9]{1,3}){3}\z/;
my $LOCAL  = 'ips/hps';    # the IPS's own hps lines: the only local directory followed
my $AUTH   = 'ips/hps-auth-hook';    # the boot server's refused-call lines (HPS::RefusalWatch), copied there by rsyslog
my $DIR_RE = qr/\A(?:[0-9]{1,3}(?:\.[0-9]{1,3}){3}|ips\/hps|ips\/hps-auth-hook)\z/;
my $DAY_RE = qr/\A([0-9]{4})-([0-9]{2})-([0-9]{2})\.log\z/;

#=== rules =====================================================================

# parse_rules($text, $where): {marker => {kind => {severity, key_fields}}, rules => [...]};
# dies (HPS::Issues::Error usage) naming the line of the first bad rule.
sub parse_rules ($text, $where = 'rules') {
    my (%marker, @rules);
    my $n = 0;
    for my $line (split /\n/, $text // '') {
        $n++;
        next if $line =~ /\A\s*(?:#|\z)/;
        my $bad = sub ($msg) { HPS::Issues::_fail(usage => "$where line $n: $msg") };
        $line =~ s/\A\s+|\s+\z//g;
        my ($action, $kind, $sev, $keys, $rest) = split /\s+/, $line, 5;
        $bad->('a rule is: <marker|open|resolve> <kind> <severity|-> <key fields> [regex]')
            unless defined $keys && $action =~ /\A(?:marker|open|resolve)\z/;
        eval { HPS::Issues::check_kind($kind); 1 } or $bad->("kind '$kind' must be lower-case a-z 0-9 -");
        my @kf = split /,/, $keys;
        $bad->("key fields '$keys' must be comma-separated lower-case names")
            if !@kf || grep { !/\A[a-z][a-z0-9_]{0,31}\z/ } @kf;
        if ($action eq 'resolve') {
            $bad->('a resolve rule has severity -') unless $sev eq '-';
        } else {
            $bad->("severity '$sev' must be urgent or warning") unless $sev =~ /\A(?:urgent|warning)\z/;
        }
        if ($action eq 'marker') {
            $bad->('a marker rule takes no regex') if defined $rest && length $rest;
            $marker{$kind} = { severity => $sev, key_fields => \@kf };
            next;
        }
        my ($an, $as, $from, $settle, $urgent, $each);
        while (defined $rest && $rest =~ s/\A(after|from|settle|urgent_after|each)=(\S+)\s+//) {
            my ($opt, $v) = ($1, $2);
            if ($opt eq 'each') {
                $bad->("each=$v: the only value is each=1") unless $v eq '1';
                $each = 1;
                next;
            }
            if ($opt eq 'from') {
                $bad->("from=$v: the only source is from=ips") unless $v eq 'ips';
                $from = $v;
                next;
            }
            if ($opt eq 'settle' || $opt eq 'urgent_after') {
                $bad->("$opt=S needs S >= 1 seconds") unless $v =~ /\A[0-9]+\z/ && $v >= 1;
                $bad->('settle= is for resolve rules') if $opt eq 'settle' && $action ne 'resolve';
                $bad->('urgent_after= is for open rules') if $opt eq 'urgent_after' && $action ne 'open';
                if ($opt eq 'settle') { $settle = $v + 0 } else { $urgent = $v + 0 }
                next;
            }
            $bad->('after=N/S needs N >= 1 and S >= 1') unless $v =~ /\A([0-9]+)\/([0-9]+)\z/ && $1 >= 1 && $2 >= 1;
            ($an, $as) = ($1 + 0, $2 + 0);
            $bad->('after= is for open rules') unless $action eq 'open';
        }
        $bad->('the rule has no regex') unless defined $rest && length $rest;
        my $re = eval { qr/$rest/ };
        $bad->("the regex does not compile: " . ($@ =~ s/ at \S+ line \d+.*//sr)) unless $re;
        push @rules, { action => $action, kind => $kind, severity => ($sev eq '-' ? undef : $sev),
            key_fields => \@kf, re => $re, after_n => $an, after_s => $as, from => $from,
            settle => $settle, urgent_after => $urgent, each => $each, n => $n };
    }
    return { marker => \%marker, rules => \@rules };
}

sub load_rules ($path) {
    open(my $fh, '<', $path) or HPS::Issues::_fail(failed => "cannot read the rules $path: $!");
    my $text = do { local $/; <$fh> };
    close $fh;
    return parse_rules($text, $path);
}

sub default_rules_path () {
    return $ENV{HPS_ISSUE_RULES} if defined $ENV{HPS_ISSUE_RULES} && length $ENV{HPS_ISSUE_RULES};
    my $base = $ENV{HPS_SYSTEM_BASE} // "$FindBin::RealBin/..";
    return "$base/lib/hps-issue-rules.conf";
}

# marker_keys($rules, $kind): (severity, key fields) for a marker of that kind.
sub marker_keys ($rules, $kind) {
    my $m = $rules->{marker}{$kind};
    return $m ? ($m->{severity}, @{ $m->{key_fields} }) : ('warning', 'host');
}

# match($rules, $rec): the actions a parsed line asks for, each
# {action, kind, severity, key_fields, fields} or {action => 'bad', reason}.
# $rec is HPS::Log::parse_syslog's {host, tag, message}; $local: the line is the
# IPS's own (ips/hps): only the from=ips rules, no marker.
sub match ($rules, $rec, $local = 0) {
    my $host = HPS::Registry::short_name($rec->{host} // '');
    my $msg  = $rec->{message} // '';
    my @out;
    if (!$local && $msg =~ /\bHPS-ISSUE (open|resolve)(?: (.*))?\z/) {
        my ($action, $rest) = ($1, $2 // '');
        my %f;
        for my $tok (split /\s+/, $rest) {
            next unless length $tok;
            my ($k, $v) = $tok =~ /\A([a-z][a-z0-9_]{0,31})=(.+)\z/
                or return { action => 'bad', reason => "marker token '$tok' is not k=v" };
            $f{$k} = $v;
        }
        my $kind = delete $f{kind};
        return { action => 'bad', reason => 'marker has no kind=' } unless defined $kind;
        my $own = delete $f{severity};
        my ($sev, @kf) = marker_keys($rules, $kind);
        $sev = $own if defined $own && $own =~ /\A(?:urgent|warning)\z/;
        $f{host} //= $host;
        push @out, { action => $action, kind => $kind, severity => $sev, key_fields => \@kf, fields => \%f };
    }
    my $text = length($rec->{tag} // '') ? "$rec->{tag}: $msg" : $msg;
    for my $r (@{ $rules->{rules} }) {
        next if ($r->{from} ? 1 : 0) != ($local ? 1 : 0);
        if ($r->{each}) {
            my %carry;
            while ($text =~ /$r->{re}/g) {
                %carry = (%carry, %+);
                my %f = %carry;
                $f{host} //= $host;
                push @out, { action => $r->{action}, kind => $r->{kind}, severity => $r->{severity},
                    key_fields => $r->{key_fields}, fields => \%f, rule => $r };
            }
            next;
        }
        next unless $text =~ $r->{re};
        my %f = %+;
        $f{host} //= $host;
        push @out, { action => $r->{action}, kind => $r->{kind}, severity => $r->{severity},
            key_fields => $r->{key_fields}, fields => \%f, rule => $r };
    }
    return @out;
}

#=== the watcher ==================================================================

# new(issues => HPS::Issues, rules => parsed, log_dir, state_file, now => sub,
#     logger => sub ($level, $msg), catchup, max_read,
#     on_resolve => sub ($record): called after a rule or marker resolved an
#     issue (hps-issue-watch: HPS::IssueHeal::resolved, IPS-34))
sub new ($class, %o) {
    my $issues = $o{issues} // HPS::Issues->new;
    return bless {
        issues     => $issues,
        rules      => $o{rules} // load_rules(default_rules_path()),
        log_dir    => $o{log_dir} // $ENV{HPS_LOG} // '/srv/hps-log',
        state_file => $o{state_file},
        now        => $o{now} // sub { time },
        logger     => $o{logger} // sub ($l, $m) { $issues->_log($l, $m) },
        catchup    => $o{catchup} // CATCHUP,
        on_resolve => $o{on_resolve},
        max_read   => $o{max_read} // MAX_READ,
        refusals   => HPS::RefusalWatch->new(emit => sub ($l, $m) { $o{logger} ? $o{logger}->($l, $m) : $issues->_log($l, $m) }),
        pos        => {},      # ip => {file, offset}
        counts     => {},      # after=N/S: "<rule n>|<key>" => [epochs]
        hosts      => {},      # "<short name>|<from>" => {ok, at, said}: is it a host of this cluster
        pending    => {},      # settle=S: key => {due, detail}: resolves held back
        next_urgent => 0,      # when the urgent_at of the issues is looked at next
        ips_names  => $o{ips_names} // [ 'ips', HPS::Registry::short_name(Sys::Hostname::hostname()) ],
        started    => 0,
    }, $class;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

sub state_file ($self) { return $self->{state_file} //= $self->{issues}->dir . '/.watch-state.json' }

sub _dirs ($self) {
    opendir(my $dh, $self->{log_dir}) or return ();
    my @d = sort grep { $_ =~ $IP_RE && -d "$self->{log_dir}/$_" } readdir $dh;
    closedir $dh;
    push @d, grep { -d "$self->{log_dir}/$_" } $LOCAL, $AUTH;
    return @d;
}

# _days($ip): the day files of a sender, oldest first.
sub _days ($self, $ip) {
    my $dir = "$self->{log_dir}/$ip";
    opendir(my $dh, $dir) or return ();
    my @f = sort grep { $_ =~ $DAY_RE && -f "$dir/$_" } readdir $dh;
    closedir $dh;
    return @f;
}

# start(): resume from a fresh state file, else from the end of every file.
sub start ($self) {
    my $st;
    if (open(my $fh, '<', $self->state_file)) {
        local $/;
        $st = eval { JSON::PP::decode_json(<$fh>) };
        close $fh;
    }
    my $now = $self->{now}->();
    my $fresh = ref $st eq 'HASH' && ($st->{saved_at} // 0) >= $now - $self->{catchup} && ref $st->{files} eq 'HASH';
    my %pos;
    if ($fresh) {
        for my $ip (keys %{ $st->{files} }) {
            my $p = $st->{files}{$ip};
            next unless $ip =~ $DIR_RE && ref $p eq 'HASH' && defined $p->{file} && $p->{file} =~ $DAY_RE
                && defined $p->{offset} && $p->{offset} =~ /\A[0-9]+\z/;
            $pos{$ip} = { file => $p->{file}, offset => $p->{offset} + 0 };
        }
    }
    for my $ip ($self->_dirs) {
        next if $pos{$ip};
        my @days = $self->_days($ip) or next;
        $pos{$ip} = { file => $days[-1], offset => -s "$self->{log_dir}/$ip/$days[-1]" // 0 };
    }
    $self->{pos} = \%pos;
    $self->{started} = 1;
    $self->_log('info', $fresh
        ? sprintf('hps-issue: watch started, resuming %d file(s) from the state of %ds ago', scalar keys %pos, $now - $st->{saved_at})
        : sprintf('hps-issue: watch started at the end of %d file(s)%s', scalar keys %pos,
            ref $st eq 'HASH' ? ' (the saved state is older than ' . $self->{catchup} . 's: lines in between are not read)' : ''));
    $self->save;
    return;
}

sub save ($self) {
    my $f = $self->state_file;
    my $dir = $f =~ s{/[^/]+\z}{}r;
    HPS::Registry::mkdir_p($dir) unless -d $dir;
    my $tmp = "$f.$$.tmp";
    open(my $fh, '>', $tmp) or do { $self->_log('err', "hps-issue: cannot write $tmp: $!"); return };
    print {$fh} JSON::PP->new->canonical->encode({ saved_at => $self->{now}->(), files => $self->{pos} });
    close $fh;
    rename($tmp, $f) or unlink $tmp;
    return;
}

# _read_new($ip, $file, $offset): (new offset, lines) of the complete lines after $offset.
sub _read_new ($self, $ip, $file, $offset) {
    my $path = "$self->{log_dir}/$ip/$file";
    my $size = -s $path // 0;
    $offset = 0 if $offset > $size;    # truncated or replaced
    return ($offset) if $offset == $size;
    open(my $fh, '<:raw', $path) or return ($offset);
    seek($fh, $offset, SEEK_SET) or return ($offset);
    my $want = $size - $offset;
    $want = $self->{max_read} if $want > $self->{max_read};
    my $got = read($fh, my $buf, $want) // 0;
    close $fh;
    my $end = rindex($buf, "\n");
    return ($offset) if $end < 0;
    my @lines = split /\n/, substr($buf, 0, $end);
    return ($offset + $end + 1, @lines);
}

# poll(): reads what is new in every sender's files and acts on it. Returns the
# number of lines read.
sub poll ($self) {
    $self->start unless $self->{started};
    my $lines = 0;
    for my $ip ($self->_dirs) {
        my @days = $self->_days($ip) or next;
        my $p = $self->{pos}{$ip} //= { file => $days[-1], offset => 0 };    # new sender: its newest file, whole
        my @todo = grep { $_ ge $p->{file} } @days;
        @todo = ($days[-1]) unless @todo;
        for my $i (0 .. $#todo) {
            my $file = $todo[$i];
            my $off = $file eq $p->{file} ? $p->{offset} : 0;
            my ($new, @l) = $self->_read_new($ip, $file, $off);
            my ($y, $m) = $file =~ $DAY_RE;
            for my $l (@l) { $ip eq $AUTH ? $self->refusal($l, $y, $m) : $self->line($l, $y, $m, $ip eq $LOCAL) }
            $lines += @l;
            $p->{file} = $file;
            $p->{offset} = $new;
            last if $new < (-s "$self->{log_dir}/$ip/$file" // 0);    # more next poll: keep order
        }
    }
    $self->save if $lines;
    $self->settle;
    $self->escalate;
    return $lines;
}

# line($text, $year, $month, $local): one syslog line through the rules ($local:
# a line of the IPS's own ips/hps file).
sub line ($self, $text, $y = undef, $m = undef, $local = 0) {
    my @t = gmtime $self->{now}->();
    my $rec = HPS::Log::parse_syslog($text, $y // $t[5] + 1900, $m // $t[4] + 1) or return;
    for my $a (match($self->{rules}, $rec, $local)) {
        my $ok = eval { $self->_act($a, $rec); 1 };
        $self->_log('warning', 'hps-issue: ignored a line from ' . ($rec->{host} // '?') . ': '
            . ($ok ? $a->{reason} : ref $@ ? $@->message : $@ =~ s/\s+\z//r)) if !$ok || $a->{action} eq 'bad';
    }
    return;
}

# refusal($text, $year, $month): one line of ips/hps-auth-hook: a DENY line counts
# toward the repeated-refusal alert (HPS::RefusalWatch), at the line's own time.
sub refusal ($self, $text, $y = undef, $m = undef) {
    my @t = gmtime $self->{now}->();
    my $rec = HPS::Log::parse_syslog($text, $y // $t[5] + 1900, $m // $t[4] + 1) or return;
    return unless ($rec->{tag} // '') =~ /\Ahps-auth-hook\b/;
    eval { $self->{refusals}->feed($rec->{message}, $rec->{epoch}); 1 }
        or $self->_log('warning', 'hps-issue: refusal line ignored: ' . ($@ =~ s/\s+/ /gr));
    return;
}

sub _act ($self, $a, $rec) {
    return if $a->{action} eq 'bad';
    my $issues = $self->{issues};
    my $fields = HPS::Issues::check_fields($a->{fields});
    return unless $self->known_host($fields->{host}, $rec->{from});
    my $key = HPS::Issues::make_key($a->{kind}, $fields, @{ $a->{key_fields} });
    my $detail = 'log ' . ($rec->{host} // '?') . ' ' . ($rec->{tag} // '') . ': ' . ($rec->{message} // '');
    if ($a->{action} eq 'resolve') {
        # the resolving line is the evidence; the action is the healer's, if any
        my $res = { by => ($a->{rule} && $a->{rule}{from} ? 'monitor' : 'log'),
            result => (length($rec->{tag} // '') ? "$rec->{tag}: " : '') . ($rec->{message} // '') };
        if (my $s = $a->{rule} && $a->{rule}{settle}) {
            # held back: an open of the same key within S seconds cancels it
            $self->{pending}{$key} = { due => $self->{now}->() + $s, detail => $detail, resolution => $res } if $issues->find_open($key);
            return;
        }
        $self->_resolved(scalar $issues->resolve_key($key, $detail, resolution => $res));
        return;
    }
    delete $self->{pending}{$key};
    # A host VM of a layer host is not a workload guest: host-vm-paused (HPS::HostVmWatch) is its only issue.
    return if $a->{kind} eq 'guest-paused'
        && HPS::HostVmWatch::is_host_vm($issues->registry, $fields->{host}, $fields->{guest});
    if (my $r = $a->{rule}) {
        if ($r->{after_n} && $r->{after_n} > 1) {
            my $now = $self->{now}->();
            my $c = $self->{counts}{"$r->{n}|$key"} //= [];
            push @$c, $now;
            @$c = grep { $_ > $now - $r->{after_s} } @$c;
            return if @$c < $r->{after_n} && !$issues->find_open($key);
        }
    }
    my $summary = join ' ', $a->{kind}, map { "$_=$fields->{$_}" } sort keys %$fields;
    $issues->open_issue(kind => $a->{kind}, fields => $fields, key_fields => $a->{key_fields},
        severity => $a->{severity}, summary => $summary, detail => $detail,
        urgent_after => $a->{rule} && $a->{rule}{urgent_after});
    return;
}

# _resolved($rec): on_resolve for a record a resolve returned (undef: none was open).
# Its failure is logged; the resolve stands.
sub _resolved ($self, $rec) {
    return unless $rec && $self->{on_resolve};
    eval { $self->{on_resolve}->($rec); 1 }
        or $self->_log('err', "hps-issue: after resolving $rec->{id}: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r));
    return;
}

# settle(): the held-back resolves (settle=S) whose time has come.
sub settle ($self) {
    my $now = $self->{now}->();
    for my $key (sort keys %{ $self->{pending} }) {
        my $p = $self->{pending}{$key};
        next if $p->{due} > $now;
        delete $self->{pending}{$key};
        eval { $self->_resolved(scalar $self->{issues}->resolve_key($key, $p->{detail}, resolution => $p->{resolution})); 1 }
            or $self->_log('err', "hps-issue: resolve of $key failed: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r));
    }
    return;
}

# escalate(): every 30 s, an unresolved warning issue past its urgent_at
# (urgent_after=S of the rule that opened it) becomes urgent, once.
sub escalate ($self) {
    my $now = $self->{now}->();
    return if $now < $self->{next_urgent};
    $self->{next_urgent} = $now + 30;
    my $issues = $self->{issues};
    for my $r ($issues->list) {
        next unless defined $r->{urgent_at} && $r->{urgent_at} <= $now && $r->{severity} ne 'urgent';
        $issues->update($r->{id}, sub ($rec) {
            return if $rec->{state} eq 'resolved' || $rec->{severity} eq 'urgent';
            $rec->{severity} = 'urgent';
            $issues->trail($rec, 'escalated', 'still unresolved at its urgent_after deadline');
        });
        $issues->event(pri => 'urgent', subject => $r->{key}, state => 'escalated', text => "hps-issue: escalated $r->{id} $r->{key}: still unresolved, now urgent");
    }
    return;
}

# known_host($short, $from): true when the line is of this cluster: $short is
# the IPS itself, or a host of the registry that sends from $from (the line's
# source address: one of the host's addresses, HPS::Log host_addresses, as
# hps-log reads it). A line of the IPS's own file (from 127.0.0.1) needs only
# the host. Another cluster's syslog forwarded to this IPS comes from that
# cluster's IPS: its host names may even be names of this cluster, its source
# address is not theirs. Remembered for 60 s; refused hosts are logged once an
# hour.
sub known_host ($self, $host, $from = undef) {
    return 0 unless defined $host && length $host;
    $from //= '';
    my $now = $self->{now}->();
    my $ck = "$host|$from";
    my $c = $self->{hosts}{$ck};
    if (!$c || $c->{at} <= $now - 60) {
        my $ok = 0;
        if (grep { $_ eq $host } @{ $self->{ips_names} }) {
            $ok = 1;
        } else {
            my $log = HPS::Log->new(registry => $self->{issues}->registry);
            my $mac = eval { $log->find_host($host) };
            $ok = 1 if defined $mac && ($from =~ /\A127\./ || grep { $_ eq $from } $log->host_addresses($mac));
        }
        $c = $self->{hosts}{$ck} = { ok => $ok, at => $now, said => $c ? $c->{said} : undef };
    }
    if (!$c->{ok} && (!defined $c->{said} || $c->{said} <= $now - 3600)) {
        $c->{said} = $now;
        $self->_log('notice', "hps-issue: ignoring lines of host $host from $from: not a host of this cluster at that address (forwarded syslog?)");
    }
    return $c->{ok};
}

# loop(%o): poll every `interval` seconds until stop; $o{tick} is called after
# each poll (the healer), $o{max_polls} ends it (tests).
# frozen_line(): the freeze line when the state of this watcher's issue register is frozen, else undef.
sub frozen_line ($self) {
    my $reg = $self->{issues}->registry;
    my $base = eval { $reg->config_base } // return;
    return HPS::Freeze::refusal($base);
}

sub loop ($self, %o) {
    my $stop = 0;
    local $SIG{TERM} = sub { $stop = 1 };
    local $SIG{INT}  = sub { $stop = 1 };
    my $interval = $o{interval} // 2;
    my $n = 0;
    $self->start;
    my $said = 0;
    while (!$stop) {
        # A frozen state (docs/STATE.md, "The freeze") is not written: no issue is opened or changed, no heal is
        # attempted, and the log is not read, so the lines wait where they are and are read after the thaw.
        my $frozen = $self->frozen_line;
        if (defined $frozen) {
            $self->_log('info', "hps-issue: paused: $frozen") unless $said++;
            my $until = time + $interval;
            while (!$stop && time < $until) { sleep 1 }
            next;
        }
        $said = 0;
        eval { $self->poll; 1 } or $self->_log('err', 'hps-issue: poll failed: ' . (ref $@ ? $@->message : $@ =~ s/\s+/ /gr));
        eval { $self->{issues}->remind($self->{remind} //= {}); 1 } or $self->_log('err', 'hps-issue: reminder failed: ' . (ref $@ ? $@->message : $@ =~ s/\s+/ /gr));
        if ($o{tick}) {
            eval { $o{tick}->(); 1 } or $self->_log('err', 'hps-issue: heal failed: ' . (ref $@ ? $@->message : $@ =~ s/\s+/ /gr));
        }
        last if defined $o{max_polls} && ++$n >= $o{max_polls};
        my $end = time + $interval;
        while (!$stop && time < $end) { sleep 1 }
    }
    $self->_log('info', 'hps-issue: watch stopped');
    return 0;
}

1;
