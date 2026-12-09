package HPS::Jobs;
# The IPS privileged-action queue (ADR 0006). The web user never holds
# dispatcher or keysafe access; it submits a job - one JSON file in
# <cluster>/jobs/new/ - and the root runner (bin/hps-jobs) executes it from a
# fixed command table and writes <id>.result.json into done/ or failed/.
#
#   jobs/new/<epoch>-<pid>-<id>.json   {id, kind, args, requested_by, requested_at[, caller]}
#                                      <epoch> is nanoseconds from the real clock, so jobs
#                                      queued in one second sort in submission order (plain
#                                      seconds, from older files or an injected clock, sort
#                                      before any nanosecond stamp).
#   jobs/run/                          the jobs being executed (one per lane, lane_of)
#   jobs/{done,failed}/<id>.result.json  {id, kind, exit, stdout, stderr, finished_at, ...}
#
# This module has both sides: submit/wait/result for any caller, and the
# validation, command table, claim and finish steps the runner uses. The Bash
# helpers (lib/functions.d/jobs-functions.sh) keep the same file shapes and the
# same per-kind argument patterns.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP;
use POSIX qw(strftime);
use File::Path qw(make_path);
use Time::HiRes qw(sleep);
use Time::HiRes ();
use HPS::Registry;
use HPS::Event ();
use HPS::Freeze ();

our $OUTPUT_CAP = 64 * 1024;
my $ID_RE   = qr/^[0-9a-f]{8}\z/;
my $FILE_RE = qr/^(\d+)-(\d+)-([0-9a-f]{8})\.json\z/;
my $MAC_RE  = qr/^[0-9a-f]{12}\z/;

# kind => [ argument checker (returns an error string or undef), timeout seconds ]
my %KINDS = (
    'pairing-window-open'  => [ \&_args_seconds, 60 ],
    'pairing-window-ensure' => [ \&_args_seconds, 90 ],
    'pairing-window-close' => [ \&_args_none,    60 ],
    'pairing-list'         => [ \&_args_none,    60 ],
    'pairing-approve'      => [ \&_args_approve, 60 ],
    'storage-up'           => [ \&_args_mac,     900 ],
    'storage-down'         => [ \&_args_mac,     900 ],
    'storage-trim-check'   => [ \&_args_mac,     900 ],
    'storage-status'       => [ \&_args_mac,     900 ],
    'net-up'               => [ \&_args_mac,     600 ],
    'workload-create'      => [ \&_args_wl_create,  3600 ],
    'workload-start'       => [ \&_args_wl_vm,      1800 ],
    'workload-stop'        => [ \&_args_wl_vm,      1800 ],
    'workload-status'      => [ \&_args_wl_vm,      600 ],
    'workload-autostart'   => [ \&_args_wl_autostart, 3600 ],
    'workload-autostart-retry' => [ \&_args_wl_autostart_retry, 600 ],
    'dhcp-follow'          => [ \&_args_dhcp_follow, 60 ],
    'pins-prune'           => [ \&_args_pins_prune, 600 ],
    'state-push'           => [ \&_args_state_push, 900 ],
);

sub kinds { my @sorted = sort keys %KINDS; return @sorted }

sub _args_none (@args) { return @args ? 'takes no arguments' : undef }

# [--json] [--target NAME]...: the options hps-state push takes through the operator API (the ips-admin hps-state verb queues this job
# because a push reads every file of the state set, which the ips-admin profile may not). A target is a host name, FQDN or MAC.
sub _args_state_push (@args) {
    my @a = @args;
    my (%seen, %names);
    while (@a) {
        my $o = shift @a;
        if ($o eq '--json') { return '--json given twice' if $seen{json}++; next }
        return 'only --json and --target NAME are allowed' unless $o eq '--target';
        return '--target needs a host name or MAC' unless @a && $a[0] =~ /\A[A-Za-z0-9][A-Za-z0-9._:-]{0,62}\z/;
        my $n = shift @a;
        return "--target $n given twice" if $names{$n}++;
        return 'at most 32 targets' if keys %names > 32;
    }
    return;
}

sub _args_seconds (@args) {
    return unless @args;
    return 'takes at most one argument (seconds)' if @args > 1;
    return 'seconds must be 1-600' unless $args[0] =~ /^[0-9]{1,3}\z/ && $args[0] >= 1 && $args[0] <= 600;
    return;
}

sub _args_approve (@args) {
    return 'needs <reqid> [--replace]' if @args < 1 || @args > 2;
    return 'reqid must be lowercase hex (1-64 characters)' unless $args[0] =~ /^[a-f0-9]{1,64}\z/;
    return 'second argument can only be --replace' if @args == 2 && $args[1] ne '--replace';
    return;
}

sub _args_mac (@args) {
    return 'needs exactly <mac> (12 lowercase hex digits)' unless @args == 1 && $args[0] =~ $MAC_RE;
    return;
}

# [--keep-previous N] [--dry-run]
sub _args_pins_prune (@args) {
    my @a = @args;
    my %seen;
    while (@a) {
        my $o = shift @a;
        return 'only --keep-previous N and --dry-run are allowed' unless $o eq '--keep-previous' || $o eq '--dry-run';
        return "$o given twice" if $seen{$o}++;
        next if $o eq '--dry-run';
        return '--keep-previous needs a number 0-99' unless @a && $a[0] =~ /^[0-9]{1,2}\z/;
        shift @a;
    }
    return;
}

my $WL_RE = qr/^[a-z][a-z0-9-]{0,31}\z/;

# <workload> [--forget]
# <workload> [--vm <vm>]
sub _args_wl_vm (@args) {
    return 'needs <workload> [--vm <vm>]' unless @args == 1 || @args == 3;
    return 'workload must match ^[a-z][a-z0-9-]{0,31}$' unless $args[0] =~ $WL_RE;
    return if @args == 1;
    return 'the second argument can only be --vm <vm>' unless $args[1] eq '--vm';
    return 'vm must match ^[a-z][a-z0-9-]{0,31}$' unless $args[2] =~ $WL_RE;
    return;
}

# <mac> [--after-net-job <id>] [--after-job <id> [--on-storage-arrival]]: the guests recorded running
# on a host that returned after a restart; the job is queued behind the host's net-up
# (--after-net-job) and storage-up (--after-job) and names them, so it starts nothing unless each
# job exited 0 (hps-workload autostart). The parts come in this order. The autostart-retry job
# queues the other hosts' autostart with --after-job and --on-storage-arrival only.
sub _args_wl_autostart (@args) {
    my $usage = 'needs <mac> [--after-net-job <id>] [--after-job <id> [--on-storage-arrival]]';
    return $usage unless @args;
    my $mac = shift @args;
    return 'mac must be 12 lowercase hex digits' unless $mac =~ $MAC_RE;
    if (@args && $args[0] eq '--after-net-job') {
        return $usage unless @args >= 2;
        return 'the job id must be 8 lowercase hex digits' unless $args[1] =~ $ID_RE;
        splice @args, 0, 2;
    }
    return if !@args;
    return 'the argument after the mac can only be --after-net-job <id> or --after-job <id>' unless $args[0] eq '--after-job';
    return $usage unless @args >= 2;
    return 'the job id must be 8 lowercase hex digits' unless $args[1] =~ $ID_RE;
    splice @args, 0, 2;
    return if !@args;
    return 'the last argument can only be --on-storage-arrival' unless @args == 1 && $args[0] eq '--on-storage-arrival';
    return;
}

# <mac> --after-job <id>: a storage host's storage-up finished (job <id>); queue the autostart of the other
# hosts whose guests wait for a leg on it (hps-workload autostart-retry). The job id is required.
sub _args_wl_autostart_retry (@args) {
    return 'needs <mac> --after-job <id>' unless @args == 3;
    return 'mac must be 12 lowercase hex digits' unless $args[0] =~ $MAC_RE;
    return 'the second argument must be --after-job <id>' unless $args[1] eq '--after-job';
    return 'the job id must be 8 lowercase hex digits' unless $args[2] =~ $ID_RE;
    return;
}

# <host mac> <previous reserved mac>: the DHCP reservation of a host moved to the port it booted from
sub _args_dhcp_follow (@args) {
    return 'needs <host mac> <previous reserved mac> (12 lowercase hex digits each)'
        unless @args == 2 && $args[0] =~ $MAC_RE && $args[1] =~ $MAC_RE;
    return;
}

# <workload> [--resume]
sub _args_wl_create (@args) {
    return 'needs <workload> [--resume]' unless @args == 1 || @args == 2;
    return 'workload must match ^[a-z][a-z0-9-]{0,31}$' unless $args[0] =~ $WL_RE;
    return 'the second argument can only be --resume' if @args == 2 && $args[1] ne '--resume';
    return;
}

# validate($kind, @args): undef when allowed, else the reason.
sub validate ($kind, @args) {
    return 'no kind' unless defined $kind && length $kind;
    my $k = $KINDS{$kind} or return "unknown kind '$kind'";
    for my $a (@args) { return 'arguments must be plain strings' if !defined $a || ref $a }
    my $why = $k->[0]->(@args);
    return defined $why ? "$kind: $why" : undef;
}

sub timeout_for ($kind) { return $KINDS{$kind} ? $KINDS{$kind}[1] : 60 }

# lane_of($kind): the runner lane a kind runs in. 'pairing' (pairing-* and dhcp-*) runs
# beside 'work' (everything else), one job at a time in each lane, so a node's
# pairing approval never waits behind a storage-up, net-up or workload job
# (incident 2026-11-12: sch-001's storage-up held the approval of five nodes).
# An unknown or unreadable kind is 'work' (the runner refuses it there at once).
sub lane_of ($kind) {
    return (defined $kind && $kind =~ /\A(?:pairing|dhcp)-/ && $KINDS{$kind}) ? 'pairing' : 'work';
}

sub lanes { return qw(pairing work) }

# command($kind, \@args, %env): the argv for the kind (never a shell string).
# env: dispatcher (CLI name/path), storage (hps-storage path), workload (hps-workload path),
# pins (hps-pins path), node (hps-node path), dhcp (hps-dhcp-follow path), state (hps-state path), hook (hps-forget-hook.sh path:
# pairing-window-ensure runs its pair-window verb as full root, for the caller that cannot read the dispatcher key).
sub command ($kind, $args, %env) {
    my $ced = $env{dispatcher} // 'ctrl-exec-dispatcher';
    my @a   = @$args;
    return ($ced, 'pairing-mode', 'start', '--timeout', ($a[0] // 300)) if $kind eq 'pairing-window-open';
    return ($env{hook} // 'hps-forget-hook.sh', 'pair-window', ($a[0] // 300)) if $kind eq 'pairing-window-ensure';
    return ($ced, 'pairing-mode', 'stop')                              if $kind eq 'pairing-window-close';
    return ($ced, 'list-requests')                                     if $kind eq 'pairing-list';
    return ($ced, 'approve', @a)                                       if $kind eq 'pairing-approve';
    return ($env{pins} // 'hps-pins', 'prune', @a) if $kind eq 'pins-prune';
    return ($env{node} // 'hps-node', 'net-up', $a[0], '--wait', 120) if $kind eq 'net-up';
    return ($env{state} // 'hps-state', 'push', @a)                  if $kind eq 'state-push';
    my $st = $env{storage} // 'hps-storage';
    return ($st, $a[0], 'up', '--wait', 120)                           if $kind eq 'storage-up';
    return ($st, $a[0], 'down')                                        if $kind eq 'storage-down';
    return ($st, $a[0], 'trim-check')                                  if $kind eq 'storage-trim-check';
    return ($st, $a[0], 'status')                                      if $kind eq 'storage-status';
    return ($env{workload} // 'hps-workload', 'autostart', @a) if $kind eq 'workload-autostart';
    return ($env{workload} // 'hps-workload', 'autostart-retry', @a) if $kind eq 'workload-autostart-retry';
    return ($env{dhcp} // 'hps-dhcp-follow', @a) if $kind eq 'dhcp-follow';
    if ($kind =~ /^workload-(create|start|stop|status)\z/) {
        my $wl = $env{workload} // 'hps-workload';
        return ($wl, $1, @a, ($1 eq 'status' ? ('--json') : ()));
    }
    die "no command for kind '$kind'\n";
}

sub _now_iso ($t = time) { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($t)) }

# new(dir => JOBS_DIR | registry => $reg | registry_opts => {...}, now => sub)
sub new ($class, %opt) {
    my $dir = $opt{dir} // $ENV{HPS_JOBS_DIR};
    unless (defined $dir && length $dir) {
        my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
        $dir = $reg->cluster_dir($reg->active_cluster) . '/jobs';
    }
    return bless { dir => $dir, hires => !defined $opt{now}, now =>$opt{now} // sub { time }, cap => $opt{cap} // $OUTPUT_CAP,
        config_base => $opt{config_base} // $ENV{HPS_CONFIG_BASE} // '/srv/hps-config' }, $class;
}

# The kinds that run while the state is frozen (docs/STATE.md, "The freeze"): the push of the state, which is
# how the replica reaches the frozen generation, the reads, and the close of the pairing window. Every other
# kind changes the cluster (a node, a pool, a guest, a pairing, the pins) and is refused: at submit, and
# again when the runner takes a job that was queued before the freeze.
my %FROZEN_OK = map { $_ => 1 } qw(state-push storage-status workload-status pairing-list pairing-window-close);

# frozen_refusal($kind): the one line that refuses the kind while the state is frozen, else undef.
sub frozen_refusal ($self, $kind) {
    return if defined $kind && $FROZEN_OK{$kind};
    my $line = HPS::Freeze::refusal($self->{config_base});
    return unless defined $line;
    return $line;
}

sub dir ($self) { return $self->{dir} }
sub sub_dir ($self, $name) { return "$self->{dir}/$name" }

# ensure_dirs: new/ run/ done/ failed/, setgid, group-writable, group hps when
# we can chgrp (the same ownership rule as lib/hps-state.sh).
sub ensure_dirs ($self) {
    my $gid = (getgrnam('hps'))[2];
    make_path($self->{dir}) unless -d $self->{dir};
    for my $d ($self->{dir}, map { $self->sub_dir($_) } qw(new run done failed)) {
        unless (-d $d) {
            mkdir $d or die "Cannot create $d: $!\n" unless -d $d;
        }
        chmod 02775, $d;
        chown -1, $gid, $d if defined $gid && $> == 0;
    }
    return 1;
}

# _stamp: the epoch part of a job file name. With the real clock it is nanoseconds
# (read to the microsecond, and never repeated or turned back within this process);
# with an injected clock it is that clock's seconds, as before.
my $LAST_STAMP = 0;
sub _stamp ($self, $now) {
    return $now unless $self->{hires};
    my ($s, $us) = Time::HiRes::gettimeofday();
    my $n = ($s * 1_000_000 + $us) * 1000;
    $n = $LAST_STAMP + 1 if $n <= $LAST_STAMP;
    return $LAST_STAMP = $n;
}

sub _new_id () { return sprintf('%08x', int(rand(0xFFFFFFFF))) }

sub _write_atomic ($path, $text) {
    my ($d, $f) = $path =~ m{^(.*)/([^/]+)$};
    my $tmp = "$d/.tmp-$f.$$";
    open(my $fh, '>:raw', $tmp) or die "Cannot write $tmp: $!\n";
    print {$fh} $text;
    close($fh) or die "Cannot write $tmp: $!\n";
    chmod 0664, $tmp;
    rename $tmp, $path or die "Cannot rename $tmp: $!\n";
    return 1;
}

sub _slurp ($file) {
    open(my $fh, '<:raw', $file) or return;
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# submit($kind, @args): validate, write the job file, return the id.
sub submit ($self, $kind, @args) {
    umask 002;
    my $why = validate($kind, @args);
    die "$why\n" if defined $why;
    my $frozen = $self->frozen_refusal($kind);
    die "$kind: $frozen\n" if defined $frozen;
    my $new = $self->sub_dir('new');
    -d $new or die "Job queue not available: $new\n";
    my $id   = _new_id();
    my $now  = $self->{now}->();
    my $prog = $0;
    $prog =~ s{.*/}{};
    my $job = {
        id => $id, kind => $kind, args => [@args],
        requested_by => "$>/$prog", requested_at => _now_iso($now),
    };
    # Who asked, when ctrl-exec 0.14.9 named the caller (a record, never authorisation).
    my $caller = HPS::Event::caller_name();
    $job->{caller} = $caller if defined $caller;
    _write_atomic(sprintf('%s/%d-%d-%s.json', $new, $self->_stamp($now), $$, $id), JSON::PP->new->canonical->encode($job) . "\n");
    return $id;
}

# result($id): the result hash, or undef while the job has not finished.
sub result ($self, $id) {
    die "Invalid job id\n" unless defined $id && $id =~ $ID_RE;
    for my $d (qw(done failed)) {
        my $f = $self->sub_dir($d) . "/$id.result.json";
        next unless -f $f;
        my $text = _slurp($f);
        next unless defined $text;
        my $r = eval { decode_json($text) } or next;
        return $r;
    }
    return;
}

# wait($id, $timeout): the result hash, or undef on timeout.
sub wait ($self, $id, $timeout = 30) {
    my $end = time + $timeout;
    while (1) {
        my $r = $self->result($id);
        return $r if $r;
        last if time >= $end;
        sleep 0.2;
    }
    return;
}

#--- runner side --------------------------------------------------------------

# pending: the file names in new/ that look like jobs, oldest first (epoch in
# the name, then the file's own modification time, then the name).
sub pending ($self) {
    my $new = $self->sub_dir('new');
    opendir(my $dh, $new) or return;
    my @f = grep { $_ =~ $FILE_RE && -f "$new/$_" && !-l "$new/$_" } readdir $dh;
    closedir $dh;
    my %key = map { my ($epoch) = $_ =~ $FILE_RE; ($_ => [ $epoch, (Time::HiRes::stat("$new/$_"))[9] // 0 ]) } @f;
    my @sorted = sort { $key{$a}[0] <=> $key{$b}[0] || $key{$a}[1] <=> $key{$b}[1] || $a cmp $b } @f;
    return @sorted;
}

# peek_kind($name): the kind named in new/<name>, read without claiming it;
# undef when the file is gone or is not a JSON object with a kind.
sub peek_kind ($self, $name) {
    my $text = _slurp($self->sub_dir('new') . "/$name");
    return unless defined $text;
    my $job = eval { decode_json($text) };
    return (ref $job eq 'HASH' && defined $job->{kind} && !ref $job->{kind}) ? $job->{kind} : undef;
}

# waiting_for($name): the id of the job that the queued job new/<name> follows
# (workload-autostart <mac> [--after-net-job <id>] [--after-job <id>]) while that job is still in
# new/ or run/ (the net-up first, then the storage-up, when both are named); undef for every
# other job and once they are done. Two jobs queued within one
# clock tick of the file system have no certain order by name or time; this one is
# held back by the runner until the storage-up it names has run.
sub waiting_for ($self, $name) {
    my $text = _slurp($self->sub_dir('new') . "/$name");
    my $job = defined $text ? eval { decode_json($text) } : undef;
    return unless ref $job eq 'HASH' && ($job->{kind} // '') =~ /\Aworkload-autostart(?:-retry)?\z/ && ref $job->{args} eq 'ARRAY';
    my @a = @{ $job->{args} };
    shift @a;
    my @ids;    # --after-net-job first, then --after-job: the order the two jobs run in
    for my $flag ('--after-net-job', '--after-job') {
        for my $i (0 .. $#a - 1) {
            push @ids, $a[ $i + 1 ] if $a[$i] eq $flag && $a[ $i + 1 ] =~ $ID_RE;
        }
    }
    return unless @ids;
    my @live = ($self->pending, $self->stale_run);
    for my $id (@ids) {
        return $id if grep { $_ =~ /-\Q$id\E\.json\z/ } @live;
    }
    return;
}

# claim($name): move new/<name> to run/ and parse it. Returns
# ($job, $problem): $job a hash with id/kind/args when well-formed; $problem
# the reason when not (id then still comes from the file name).
sub claim ($self, $name) {
    my ($epoch, $pid, $fid) = $name =~ $FILE_RE or return (undef, 'bad file name');
    my $from = $self->sub_dir('new') . "/$name";
    my $to   = $self->sub_dir('run') . "/$name";
    rename $from, $to or return (undef, "cannot claim $name: $!");
    my $text = _slurp($to);
    my $job  = defined $text ? eval { decode_json($text) } : undef;
    my $bad;
    if (ref $job ne 'HASH') { $bad = 'job file is not a JSON object' }
    elsif (!defined $job->{id} || $job->{id} ne $fid) { $bad = 'job id does not match the file name' }
    elsif (ref($job->{args} // []) ne 'ARRAY') { $bad = 'args is not a list' }
    else {
        $job->{args} //= [];
        $bad = validate($job->{kind}, @{ $job->{args} });
    }
    return ({ id => $fid, kind => (ref $job eq 'HASH' ? $job->{kind} : undef), file => $name }, $bad) if defined $bad;
    $job->{file} = $name;
    return ($job, undef);
}

sub _cap ($self, $text) {
    $text = '' unless defined $text;
    return ($text, JSON::PP::false) if length($text) <= $self->{cap};
    return (substr($text, 0, $self->{cap}), JSON::PP::true);
}

# finish($job, %r): write the result (exit, stdout, stderr, started, ...) to
# done/ (exit 0) or failed/, then remove the job file from run/.
sub finish ($self, $job, %r) {
    umask 002;
    # A pairing window that is already open is the outcome asked for: the audit
    # boot opened it and the node rebooted into its role before it closed
    # (IPS-14). The dispatcher dies with "already running"; its exit code is
    # whatever errno held (25 in the lab, 2026-11-11), so the text decides.
    my $already;
    if (($job->{kind} // '') eq 'pairing-window-open' && $r{exit} != 0
        && ($r{stderr} // '') =~ /Pairing mode is already running/) {
        $r{exit}  = 0;
        $already = 1;
    }
    my ($out, $otr) = $self->_cap($r{stdout});
    my ($err, $etr) = $self->_cap($r{stderr});
    my $now = $self->{now}->();
    my $res = {
        id => $job->{id}, kind => $job->{kind}, exit => $r{exit} + 0,
        stdout => $out, stderr => $err, finished_at => _now_iso($now),
    };
    # The arguments (for a workload job, which workload): without them a failed result cannot
    # be matched to what it was about once run/ is emptied (hps-workload report reads them).
    $res->{args} = [ @{ $job->{args} } ] if ref $job->{args} eq 'ARRAY';
    $res->{stdout_truncated} = JSON::PP::true if $otr;
    $res->{stderr_truncated} = JSON::PP::true if $etr;
    $res->{duration} = $r{duration} + 0 if defined $r{duration};
    $res->{already_open} = JSON::PP::true if $already;
    my $dest = $r{exit} == 0 ? 'done' : 'failed';
    _write_atomic($self->sub_dir($dest) . "/$job->{id}.result.json", JSON::PP->new->canonical->encode($res) . "\n");
    unlink $self->sub_dir('run') . "/$job->{file}" if defined $job->{file};
    return $dest;
}

# queued($kind): the file names in new/ of the jobs of that kind, oldest first (the runner has not taken them).
sub queued ($self, $kind) {
    my @q = grep { ($self->peek_kind($_) // '') eq $kind } $self->pending;
    return @q;
}

# running($kind): the file names in run/ of the jobs of that kind (the runner has taken them and has not finished).
sub running ($self, $kind) {
    my @r;
    for my $name ($self->stale_run) {
        my $text = _slurp($self->sub_dir('run') . "/$name");
        my $job = defined $text ? eval { decode_json($text) } : undef;
        push @r, $name if ref $job eq 'HASH' && ($job->{kind} // '') eq $kind;
    }
    return @r;
}

# stale_run: the run/ entries left by a runner that died mid-job.
sub stale_run ($self) {
    my $run = $self->sub_dir('run');
    opendir(my $dh, $run) or return;
    my @f = sort grep { $_ =~ $FILE_RE } readdir $dh;
    closedir $dh;
    return @f;
}

# prune($days): drop results older than $days from done/ and failed/.
sub prune ($self, $days = 7) {
    my $n = 0;
    for my $d (qw(done failed)) {
        my $dir = $self->sub_dir($d);
        opendir(my $dh, $dir) or next;
        for my $f (grep { /\.result\.json\z/ } readdir $dh) {
            my $age = (time - (stat "$dir/$f")[9]) / 86400;
            $n += unlink "$dir/$f" if $age > $days;
        }
        closedir $dh;
    }
    return $n;
}

1;
