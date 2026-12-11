package HPS::Float::Move;
# The planned move of the floating boot server (docs/adr/0013-the-boot-server-floats.md, "The person's verbs"; docs/BOOTSTRAP.md, "The planned move"):
# `hps-bootstrap ips-float HOST --move [--apply]`, run in the container of the boot server that serves now. HOST is the warm instance that shall
# become active. A dry run prints the plan. With apply, in this order:
#   1. the refusals: HOST is a state target (HPS::State::targets), its float daemon answers, it is warm, ready, not held, hears the active instance and
#      is not already moving; the cluster key ips_active_host names another host; the state is not frozen by a person (reason other than move)
#   2. freeze the state (reason move): nothing changes during the move, and the seed on HOST carries FREEZE
#   3. push the state to HOST (HPS::State::push_all, which returns when HOST holds the generation; where this user cannot read the whole state set,
#      as ips-admin through the operator API, the state-push job of the root job runner through bin/hps-state-push-queued, as `hps-state push`
#      does there; push_route) and wait until HOST's float daemon reports that
#      generation as the replica it holds, warm and ready
#   4. a signed grant for HOST (HPS::Float::grant_make: host, from, generation, nonce under the float key), given to HOST as arguments of the layer
#      script bootstrap-ips-move --grant --apply; HOST stores <state>/float.grant, valid 120 seconds
#   5. what will happen and how to check is printed; then the last call: bootstrap-ips-move --stop-active --apply on the layer host this boot server runs
#      on. It makes the mark float.moving and has systemd stop hps-ips.service a few seconds later, which ends this very process's boot server; the call
#      is waited for a short bound only (a timeout is no failure).
# The float daemon of HOST then takes over with no takeover wait (--takeover seed), starts frozen and thaws through its container once it is up
# (the frozen reason is move and the grant names it); the old host becomes warm and its srv/ is archived by the returning-instance rule.
# A step that fails before the stop call thaws again what this call froze and leaves everything as it was (the grant, a file on HOST, runs out by itself).
# Returns { rc, stdout => '', stderr => '' } (the lines are printed as they are made, through the "out" callback).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use JSON::PP ();
use HPS::Float ();
use HPS::Freeze ();
use HPS::Generation ();
use HPS::Jobs ();
use HPS::State ();

use constant PUSH_TRIES   => 5;
use constant PUSH_PAUSE   => 3;
use constant CONFIRM_TRIES => 10;
use constant CONFIRM_PAUSE => 3;
use constant STOP_BOUND   => 15;    # seconds the last call is waited for

sub _refuse ($msg) { die { code => 3, msg => $msg } }

# sender_root(): the state root of this boot server, as bin/hps-state finds it
sub sender_root () {
    my $b = $ENV{HPS_CONFIG_BASE};
    return $b =~ s{/hps-config\z}{}r if defined $b && $b =~ m{/hps-config\z};
    return '/srv';
}

# queued_program(): bin/hps-state-push-queued of this tree (HPS_SYSTEM_BASE where set), the program the operator API runs for `hps-state push`.
sub queued_program () {
    return "$ENV{HPS_SYSTEM_BASE}/bin/hps-state-push-queued" if defined $ENV{HPS_SYSTEM_BASE} && length $ENV{HPS_SYSTEM_BASE};
    require Cwd;
    my $dir = Cwd::abs_path(__FILE__) // __FILE__;
    $dir =~ s{/lib/perl/HPS/Float/Move\.pm\z}{};
    return "$dir/bin/hps-state-push-queued";
}

# push_route(%a): how the push of the move is made by the user this process runs as. 'direct' when that user can read the whole state set
# (HPS::State::push_all in this process, as hps-state push does for root). Else 'queued': the state-push job of the root job runner, through
# bin/hps-state-push-queued, which is how `hps-state push` runs through the operator API (ips-admin/ips-admin-exec); it needs the job queue
# (new/) to be writable by this user and the program to be there. Else a refusal (exit 3): the push would send nothing.
# Returns ($route, $unreadable_path_or_undef).
sub push_route (%a) {
    my $bad = ($a{unreadable} // \&HPS::State::unreadable)->($a{root});
    return ('direct', undef) unless defined $bad;
    my $jobs = eval { HPS::Jobs->new($a{jobs_dir} ? (dir => $a{jobs_dir}) : (registry => $a{registry})) };
    _refuse("this process cannot read $bad of the state set and the job queue is not available for a queued push: " . ($@ =~ s/\s+\z//r))
        unless $jobs;
    my $new = $jobs->sub_dir('new');
    _refuse("this process cannot read $bad of the state set and cannot queue the push: the job queue $new is not writable by it")
        unless -d $new && -w $new;
    my $prog = $a{queued_program} // queued_program();
    _refuse("this process cannot read $bad of the state set and the program that queues the push is not there ($prog)") unless -x $prog;
    return ('queued', $bad);
}

# queued_push($names, %a): the push through hps-state-push-queued --json --target NAME ...; the answer is the JSON of hps-state push --json
# (or { ok => 0, results => [], text }). fatal => 1 where retrying cannot help (the job did not finish in time, a usage refusal).
sub queued_push ($names, %a) {
    require IPC::Open3;
    require Symbol;
    my $prog = $a{queued_program} // queued_program();
    my $err = Symbol::gensym();
    my ($in, $outfh);
    my $pid = eval { IPC::Open3::open3($in, $outfh, $err, $prog, '--json', map { ('--target', $_) } @$names) };
    return { ok => 0, results => [], fatal => 1, text => "the push could not be queued: " . ($@ =~ s/\s+\z//r) } unless $pid;
    close $in;
    my $o = do { local $/; scalar <$outfh> } // '';
    my $e = do { local $/; scalar <$err> } // '';
    waitpid $pid, 0;
    my $rc = $? >> 8;
    $e =~ s/\s+/ /g;
    $e =~ s/\A | \z//g;
    my $d = eval { JSON::PP->new->decode($o) };
    return { %$d, ($rc == 124 || $rc == 2 ? (fatal => 1) : ()) } if ref $d eq 'HASH';
    return { ok => 0, results => [], fatal => ($rc == 124 || $rc == 2 ? 1 : 0), text => "the queued push gave exit $rc" . (length $e ? ": $e" : '') };
}

sub _report ($dep, $name) {
    my $r = $dep->ips_float(host => $name, json => 1);
    return (undef, "the float report of $name cannot be read (exit " . ($r->{rc} // '?') . '): ' . join(' ', grep { defined && length } map { s/\s+/ /gr } $r->{stderr}, $r->{stdout}))
        if ($r->{rc} // 1) != 0;
    my $d = eval { JSON::PP->new->decode($r->{stdout} // '') };
    return (undef, "the float report of $name is not JSON") unless ref $d eq 'HASH';
    return ($d);
}

# check($a): the refusals of step 1. Returns { name, mac, active, report, generation, frozen } or dies with { code => 3, msg }.
sub check (%a) {
    my ($reg, $dep, $host) = @a{qw(registry deploy host)};
    my $cc = eval { $reg->active_cluster };
    my $active = eval { $reg->cluster_get($cc, 'ips_active_host') };
    _refuse('this boot server does not know which layer host it runs on (the cluster key ips_active_host is not set): --move is run in the container of the boot server that serves now')
        unless defined $active && length $active;
    my @t = HPS::State::targets($reg);
    my ($t) = grep { $_->{name} eq $host || $_->{mac} eq $host } @t;
    _refuse("$t->{name} is not a float instance of this cluster (the host key ips_float is not on: hps-bootstrap ips-float $t->{name} --enable --apply makes it one)")
        if $t && !grep { $_->{mac} eq $t->{mac} } HPS::State::float_instances($reg);
    _refuse("$active is the layer host this boot server runs on: --move names the warm instance that shall become active")
        if !$t && ($host eq $active);
    _refuse("$host is not a state target (a paired host of type BSL other than $active, the host this boot server runs on)") unless $t;
    my ($d, $why) = _report($dep, $t->{name});
    _refuse($why) unless $d;
    _refuse("the float daemon of $t->{name} has written no table (known: no)") unless $d->{known};
    _refuse("the table of the float daemon of $t->{name} is stale: it is not running") if $d->{stale};
    _refuse("$t->{name} is " . ($d->{role} // 'not known') . ', not warm: --move names a warm instance') unless ($d->{role} // '') eq 'warm';
    _refuse("$t->{name} is not ready (" . join('; ', map { "$_->{item}: " . ($_->{why} // 'missing') } @{ $d->{missing} // [] }) . ')') unless ($d->{ready} // 'no') eq 'yes';
    _refuse("$t->{name} is held (hps-bootstrap ips-float $t->{name} --release --apply first)") if ($d->{held} // 'no') eq 'yes';
    _refuse("$t->{name} is moving away from itself (the mark float.moving): wait until that move is done") if ($d->{moving} // 'no') eq 'yes';
    _refuse("the switch IPS_FLOAT is off on $t->{name}: its float daemon would not take over (hps-bootstrap ips-float $t->{name} --enable --apply)") unless ($d->{switch} // 'off') eq 'on';
    my $max = 3 * ($d->{interval} // 2) + 2;
    my ($peer) = grep { $_->{host} eq $active && $_->{role} eq 'active' && ($_->{age} // 9999) <= $max } @{ $d->{peers} // [] };
    _refuse("$t->{name} does not hear the active instance on $active (no authenticated active beacon in the last $max seconds)") unless $peer;
    my $root = $a{root} // sender_root();
    my $cfg = "$root/hps-config";
    my $fz = HPS::Freeze::info($cfg);
    _refuse('the state is ' . HPS::Freeze::describe($fz) . ': a freeze that is not a move is a person\'s; hps-state thaw it first, or leave the move')
        if $fz && ($fz->{reason} // '') ne 'move';
    my $gen = eval { HPS::Generation::current($cfg) };
    _refuse('the generation of this boot server cannot be read') unless defined $gen;
    _refuse('the float key of this boot server cannot be read (hps-config/float.key): it has no key to sign the grant with') unless defined HPS::Float::read_key(HPS::Float::key_path($cfg));
    # what the apply needs from the user this runs as: to write the freeze and the thaw, and to push (directly, or queued)
    _refuse("the state cannot be frozen or thawed by this process: $cfg is not writable by it") unless -w $cfg;
    my ($route, $bad) = push_route(%a, root => $root);
    return { name => $t->{name}, mac => $t->{mac}, active => $active, report => $d, generation => $gen, frozen => $fz ? 1 : 0, root => $root, cfg => $cfg,
        route => $route, unreadable => $bad };
}

sub plan_lines ($c) {
    return (
        "move: the boot server moves from $c->{active} (this one) to $c->{name}, which is warm and ready and hears $c->{active}; the state is at generation $c->{generation}",
        '  1. the state is frozen (hps-state freeze --reason move)' . ($c->{frozen} ? ' (it is already frozen for a move)' : ''),
        "  2. the state is pushed to $c->{name} and the call waits until $c->{name} reports the generation it was frozen at"
            . ($c->{route} eq 'queued' ? ' (this user cannot read all of the state set: the push is queued as the state-push job and run by the root job runner, as hps-state push is)' : ''),
        "  3. a signed grant is given to $c->{name} (bootstrap-ips-move --grant: it names $c->{name}, $c->{active} and the generation; it runs out in " . HPS::Float::GRANT_SECONDS . ' seconds)',
        "  4. the layer host $c->{active} is asked to stop hps-ips.service (bootstrap-ips-move --stop-active); this is the last call and it ends this boot server",
        "  5. the float daemon of $c->{name} sees the grant and no active beacon, takes over at once (bootstrap-ips-seed --takeover), starts the container frozen and thaws it through the container",
        "  6. $c->{active} becomes warm; its srv/ differs from the next replica only by generation and is archived (the returning-instance rule)",
    );
}

sub _thaw_if_ours ($c, $out) {
    return unless $c->{we_froze};
    my $r = eval { HPS::Freeze::thaw($c->{cfg}) };
    $out->($r ? "move: the state is thawed again ($r): nothing was moved" : "move: the state could not be thawed: " . ($@ =~ s/\s+\z//r) . ' (hps-state thaw)');
    return;
}

# run(deploy =>, registry =>, host =>, apply =>, root =>, out =>, sleep =>, push =>, stop_bound =>, interval =>)
sub run (%a) {
    my $out   = $a{out} // sub ($l) { print STDOUT "hps-bootstrap: $l\n" };
    my $sleep = $a{sleep} // sub ($s) { select(undef, undef, undef, $s) };
    my $dep   = $a{deploy};
    my $c = eval { check(%a) };
    if (!$c) {
        my $e = $@;
        die $e if ref $e eq 'HASH';
        die "the move cannot be checked: $e";
    }
    $out->($_) for plan_lines($c);
    unless ($a{apply}) {
        $out->('DRY RUN nothing was changed (--apply makes the move)');
        return { rc => 0, stdout => '', stderr => '' };
    }
    # 2. freeze
    my $cfg = $c->{cfg};
    if (!$c->{frozen}) {
        require HPS::Event;
        my @r = eval {
            # not by a user that cannot read all of it: its fingerprint counts an unreadable file as one and the job runner's count (as root) then differs
            HPS::State::count_external($c->{root}) if -d "$c->{root}/ctrl-exec" && $c->{route} ne 'queued';
            HPS::Freeze::freeze($cfg, by => HPS::Event::acting_user('unknown'), reason => 'move');
        };
        _refuse('the state cannot be frozen: ' . ($@ =~ s/\s+\z//r)) unless @r;
        $c->{we_froze} = 1;
        $out->('move: ' . HPS::Freeze::describe($r[1]));
    }
    else { $out->('move: the state is frozen for a move already') }
    my $gen = HPS::Generation::current($cfg);
    $c->{generation} = $gen;
    my $fail = sub ($msg) {
        $out->("move: $msg");
        _thaw_if_ours($c, $out);
        die { code => 1, msg => "the move was stopped before anything was stopped: $msg" };
    };
    # 3. push, and wait until the target holds the generation
    my $push = $a{push} // sub ($names) {
        return queued_push($names, %a) if $c->{route} eq 'queued';
        require HPS::Storage;
        return HPS::State::push_all(registry => $a{registry}, runner => ($a{runner} // $dep->{runner} // HPS::Storage::Runner::HpsRun->new), root => $c->{root},
            names => $names, interval => ($a{interval} // 15));
    };
    # The push itself can move the generation (the job counts what ctrl-exec wrote since the last count, HPS::State::count_external, as root), so the
    # generation to carry is the one the push delivered, read again from this boot server after the push: the target holds it, and it is the one the
    # confirm, the grant and the stop use. A generation that moved again after the read (or during the confirm) is one more round, within PUSH_TRIES.
    my $frozen_gen = $gen;
    my ($sent, $last, $tries) = (0, '', 0);
    for my $try (1 .. PUSH_TRIES) {
        $tries = $try;
        my $r = eval { $push->([ $c->{name} ]) };
        $last = $r ? join('; ', grep { length } ($r->{text} // ''), map { "$_->{name}: $_->{state}: " . ($_->{text} // '') } @{ $r->{results} // [] }) : ($@ =~ s/\s+\z//r);
        my ($res) = $r ? grep { $_->{name} eq $c->{name} } @{ $r->{results} // [] } : ();
        if ($r && $r->{ok} && $res && ($res->{state} eq 'sent' || $res->{state} eq 'held') && defined $res->{generation}) {
            my $delivered = $res->{generation};
            my $now = HPS::Generation::current($cfg);
            if ($now != $delivered) { $last = "the push delivered generation $delivered and this boot server is at $now now" }
            else {
                $gen = $delivered;
                $c->{generation} = $gen;
                $out->("move: the push delivered generation $gen, not the $frozen_gen the freeze gave (the push counted what ctrl-exec wrote)") if $gen != $frozen_gen;
                $out->("move: $c->{name} holds generation $gen (pushed)");
                my ($confirmed, $seen) = (0, '');
                for my $ctry (1 .. CONFIRM_TRIES) {
                    my ($d, $why) = _report($dep, $c->{name});
                    if ($d) {
                        $seen = "generation " . ($d->{generation} // '?') . ", role " . ($d->{role} // '?') . ", ready " . ($d->{ready} // '?');
                        if (($d->{generation} // -1) == $gen && ($d->{role} // '') eq 'warm' && ($d->{ready} // '') eq 'yes') { $confirmed = 1; last }
                    }
                    else { $seen = $why }
                    $sleep->(CONFIRM_PAUSE) if $ctry < CONFIRM_TRIES;
                }
                $fail->("the float daemon of $c->{name} does not report generation $gen as a warm, ready instance ($seen)") unless $confirmed;
                my $after = HPS::Generation::current($cfg);
                if ($after == $gen) { $sent = 1; last }
                $last = "the generation moved from $gen to $after while $c->{name} was confirming it";
            }
        }
        last if $r && $r->{fatal};
        $sleep->(PUSH_PAUSE) if $try < PUSH_TRIES;
    }
    $fail->("$c->{name} did not take the generation $gen in $tries " . ($tries == 1 ? 'try' : 'tries') . ": $last") unless $sent;
    my $now = HPS::Generation::current($cfg);
    $fail->("the generation moved from $gen to $now during the move: something wrote to the frozen state") if $now != $gen;
    $out->("move: $c->{name} confirms generation $gen, warm and ready");
    # 4. the grant
    my $key = HPS::Float::read_key(HPS::Float::key_path($cfg));
    my $g = eval { HPS::Float::grant_make($key, host => $c->{name}, from => $c->{active}, generation => $gen) };
    $fail->('the grant cannot be made: ' . ($@ =~ s/\s+\z//r)) unless $g;
    my $gr = eval { $dep->ips_move_grant(host => $c->{name}, from => $c->{active}, generation => $gen, nonce => $g->{nonce}, mac => $g->{mac}, apply => 1) };
    $fail->("the grant could not be given to $c->{name}: " . (ref $@ eq 'HASH' ? $@->{msg} : $@ =~ s/\s+\z//r))
        unless $gr;
    $fail->("the grant could not be given to $c->{name} (exit $gr->{rc}): " . join(' ', grep { defined && length } map { s/\s+/ /gr } $gr->{stderr}, $gr->{stdout}))
        if ($gr->{rc} // 1) != 0;
    # the grant names the generation the replica of HOST holds (the daemon of HOST compares them for equality); one more read, just before the last call
    my $at_stop = HPS::Generation::current($cfg);
    $fail->("the generation moved from $gen to $at_stop after the grant was given to $c->{name} (it runs out by itself): something wrote to the frozen state") if $at_stop != $gen;
    $out->("move: $c->{name} holds the grant for generation $gen (valid " . HPS::Float::GRANT_SECONDS . ' seconds)');
    # 5. the last call
    $out->("move: next, $c->{active} is asked to stop hps-ips.service. That ends this boot server and this session; the call is waited for at most "
        . ($a{stop_bound} // STOP_BOUND) . ' seconds and its answer may never come.');
    $out->("move: check with: hps-bootstrap ips-float $c->{name}  (against the new boot server, after about a minute: role active; the issue ips-moved names the move; the thaw follows by itself)");
    $out->("move: if $c->{name} is not active after 3 minutes: hps-bootstrap ips-float $c->{name} on a remaining boot server or the layer's journal (hps-ips-float) says why; hps-state thaw ends a freeze that remains");
    my ($sr, $timed_out) = (undef, 0);
    {
        my $bound = $a{stop_bound} // STOP_BOUND;
        my $ok = eval {
            local $SIG{ALRM} = sub { die "timeout\n" };
            alarm $bound;
            $sr = $dep->ips_move_stop(host => $c->{active}, apply => 1);
            alarm 0;
            1;
        };
        my $e = $@;
        alarm 0;
        $timed_out = 1 if !$ok && $e eq "timeout\n";
        if (!$ok && !$timed_out) {
            $out->('move: the stop call failed: ' . (ref $e eq 'HASH' ? $e->{msg} : $e =~ s/\s+\z//r));
            _thaw_if_ours($c, $out);
            return { rc => 1, stdout => '', stderr => '' };
        }
    }
    if ($timed_out) { $out->("move: no answer from the stop call within " . ($a{stop_bound} // STOP_BOUND) . ' seconds: the unit is going down') }
    elsif (($sr->{rc} // 1) != 0) {
        $out->("move: the stop call was refused (exit $sr->{rc}): " . join(' ', grep { defined && length } map { s/\s+/ /gr } $sr->{stderr}, $sr->{stdout}));
        _thaw_if_ours($c, $out);
        return { rc => 1, stdout => '', stderr => '' };
    }
    else { $out->('move: the stop call is accepted: hps-ips.service stops in a few seconds') }
    return { rc => 0, stdout => '', stderr => '' };
}

1;
