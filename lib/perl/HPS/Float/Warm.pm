package HPS::Float::Warm;
# The loop that keeps the warm instances ready (docs/adr/0013-the-boot-server-floats.md, piece 4): one pass of bin/hps-ips-warm, run by the active
# boot server. For each target (HPS::State::targets: a paired host of type BSL, not the host the boot server runs on) it asks the target's own
# float report (hps-bootstrap ips-float, the layer script ips-float) what it holds, and brings what it lacks or holds another version of, by the
# library functions behind the verbs of hps-bootstrap, in this order:
#   image      HPS::Bootstrap::Deploy::ips_image (apply) and ips_load: the newest archive of packages/cnh, loaded into the container store
#   code       ips_seed (code, apply): the hps-system tarball of this boot server's own tree
#   resources  ips_resources (all, apply): every set of hps-resources
# A target whose float report says held (hps-bootstrap ips-float HOST --hold) gets no code: it keeps the code it has as the way back while new code is
# activated on the pair; its image and resources are supplied as for any target. One info line per pass says so.
# A transfer is made only when the target lacks it or holds another id (the sha256 of the archive, the id of the code tarball, the sha256 of the
# manifest), one target and one transfer at a time. A failure for one target is logged and the other targets go on; a target that failed is not
# tried again before its back-off is over (the interval doubled with each failure in a row, at most BACKOFF_MAX seconds).
# The issue warm-not-ready is opened for a target that has not been ready for more than three intervals (the first pass that saw it not ready
# counts, kept in memory: a restart of the loop starts the time again) and resolved when it is ready; it follows state-lag (HPS::State::Sync).
# Nothing is done while the state is frozen (FREEZE) or this boot server is stood down (STANDDOWN) or when there is no target.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::State ();
use HPS::Freeze ();
use HPS::Issues ();

use constant KEY         => 'ips_warm_sync_seconds';
use constant DEFAULT     => 300;
use constant MIN         => 30;
use constant MAX         => 86400;
use constant BACKOFF_MAX => 3600;
use constant NOT_READY_INTERVALS => 3;
use constant ISSUE_KIND  => 'warm-not-ready';

# interval($getter): (seconds, @warnings), as HPS::State::Sync::interval: a whole number 30..86400, else 300 and a warning
sub interval ($getter) {
    my $raw = eval { $getter->(KEY) };
    return (DEFAULT) unless defined $raw && length $raw;
    my $v = $raw =~ s/\A\s+|\s+\z//gr;
    return ($v + 0) if $v =~ /\A[0-9]{1,6}\z/ && $v >= MIN && $v <= MAX;
    return (DEFAULT, KEY . "='$raw' is not a whole number of seconds from " . MIN . ' to ' . MAX . '; using ' . DEFAULT);
}

# backoff($failures, $interval): the seconds a target that failed $failures times in a row is left alone
sub backoff ($failures, $interval) {
    my $d = $interval;
    $d *= 2 for 1 .. ($failures > 20 ? 20 : $failures);
    return $d > BACKOFF_MAX ? BACKOFF_MAX : $d;
}

sub _ago ($s) { return $s < 120 ? "$s s" : $s < 7200 ? int($s / 60) . ' min' : int($s / 3600) . ' h' }

sub _err ($e) {
    return ref $e eq 'HASH' ? ($e->{msg} // 'failed') : ($e =~ s/\s+\z//r);
}

# report($deploy, $name): the target's float report: { role, ready, missing => [items], why => {item => text}, has => {code, image, resources} }
sub report ($deploy, $name) {
    my $r = $deploy->ips_float(host => $name, json => 1);
    die "the float report of $name cannot be read (exit " . ($r->{rc} // '?') . '): ' . join(' ', grep { defined && length } map { s/\s+/ /gr } $r->{stderr}, $r->{stdout}) . "\n" if ($r->{rc} // 1) != 0;
    my $d = eval { JSON::PP->new->decode($r->{stdout} // '') };
    die "the float report of $name is not JSON\n" unless ref $d eq 'HASH';
    die "the float daemon of $name has written no table (known: no)\n" unless $d->{known} && !$d->{stale};
    return {
        role => $d->{role} // 'not known', ready => ($d->{ready} // 'no') eq 'yes' ? 1 : 0,
        missing => [ map { $_->{item} } @{ $d->{missing} // [] } ], why => { map { ($_->{item} => $_->{why}) } @{ $d->{missing} // [] } },
        has => $d->{has} // {},
        held => ($d->{held} // 'no') eq 'yes' ? 1 : 0,
    };
}

sub _step ($what, $r) {
    return if ref $r eq 'HASH' && ($r->{rc} // 0) == 0;
    my $out = join(' ', grep { defined && length } map { s/\s+/ /gr } map { $r->{$_} } qw(stderr stdout));
    # at most 300 characters: the first 150 (a tool's cause is at the top) and the last 145 (its closing lines), cut with " ... " between
    $out = substr($out, 0, 150) . ' ... ' . substr($out, -145) if length $out > 300;
    die "$what failed (exit " . ($r->{rc} // '?') . ")" . (length $out ? ": $out" : '') . "\n";
}

# bring($deploy, $name, $rep, $want, $log): the transfers this target needs, one after the other. A step that fails does not stop the next
# supply (image, code and resources do not depend on one another: each is a file the target keeps); the failures are collected and the call dies
# with all of them at the end, so the target is retried after its back-off. Returns the list of what was done. $want: sub ($what) giving the id
# the boot server holds (image, code, resources), memoised by the caller.
sub bring ($deploy, $name, $rep, $want, $log) {
    my (@done, @errs);
    my $try = sub ($what, $code) {
        if (eval { $code->(); 1 }) { push @done, $what } else { push @errs, _err($@) }
    };
    my $has = $rep->{has};
    my %lack = map { ($_ => 1) } @{ $rep->{missing} };
    my $img = $want->('image');
    if (defined $img && (!defined $has->{image} || $has->{image} ne $img)) {
        $log->("$name: the image of the boot server is not on the target: sending it");
        $try->('image', sub {
            _step('ips-image', $deploy->ips_image(host => $name, apply => 1));
            _step('loading the image', $deploy->ips_load(host => $name, apply => 1));
        });
    }
    elsif ($lack{image}) {
        $log->("$name: the image is named in bootstrap.conf and not in the container store: loading it");
        $try->('image', sub { _step('loading the image', $deploy->ips_load(host => $name, apply => 1)) });
    }
    my $code = $want->('code');
    if ($rep->{held}) {
        # a held target keeps the code it has: the way back while new code is activated on the pair (docs/BOOTSTRAP.md, "New code on a floating pair")
        $log->("$name is held: its code is left as it is");
    }
    elsif (defined $code && (!defined $has->{code} || $has->{code} ne $code || $lack{code})) {
        $log->("$name: the code of the target is " . ($has->{code} // 'not there') . ", this boot server's is $code: sending it");
        $try->('code', sub { _step('the code seed', $deploy->ips_seed(host => $name, code => 1, apply => 1)) });
    }
    my $res = $want->('resources');
    if (defined $res && (!defined $has->{resources} || $has->{resources} ne $res || $lack{resources})) {
        $log->("$name: the resources of the target are " . (defined $has->{resources} ? 'not those of this boot server' : 'not complete') . ': sending what differs');
        $try->('resources', sub { _step('ips-resources', $deploy->ips_resources(host => $name, all => 1, apply => 1)) });
    }
    die join('; ', @errs) . "\n" if @errs;
    return @done;
}

# once(registry =>, deploy =>, issues =>, interval =>, mem => {}, now => sub, logger => sub ($level, $line))
# Returns { action, targets => [names], done => { name => [what] }, failed => { name => error }, opened => [], resolved => [] }.
# action: none (no target), frozen, stood-down, passed.
sub once (%a) {
    my ($reg, $deploy, $issues) = @a{qw(registry deploy issues)};
    my $now      = ($a{now} // sub { time })->();
    my $interval = $a{interval} // DEFAULT;
    my $mem      = $a{mem} // {};
    my $lg       = $a{logger} // sub { };
    my %r = (targets => [], done => {}, failed => {}, opened => [], resolved => []);
    my @t = HPS::State::float_instances($reg);    # only the targets that are float instances (ips_float on); the state push has them all
    return { %r, action => 'none' } unless @t;
    $r{targets} = [ map { $_->{name} } @t ];
    my $base = $reg->config_base;
    if (my $fz = HPS::Freeze::info($base)) { return { %r, action => 'frozen', note => HPS::Freeze::describe($fz) } }
    return { %r, action => 'stood-down' } if -e "$base/STANDDOWN";
    my %ids;
    my $want = sub ($what) {
        return $ids{$what} if exists $ids{$what};
        my $v;
        if ($what eq 'image') { my ($p) = $deploy->archives; $v = $p ? $p->[2] : undef }
        elsif ($what eq 'code') { my $c = $deploy->code_tarball(publish => 0); $v = $c->{id} }
        else { $v = $deploy->resources_id }
        return $ids{$what} = $v;
    };
    for my $t (@t) {
        my ($mac, $name) = @{$t}{qw(mac name)};
        my $m = $mem->{$mac} //= { failures => 0 };
        my $log = sub ($line) { $lg->('info', "hps-ips-warm: $line") };
        my $skip = defined $m->{next_try} && $m->{next_try} > $now;
        if (!$skip) {
            my $ok = eval {
                my $rep = report($deploy, $name);
                $m->{ready} = $rep->{ready};
                $m->{missing} = [ map { "$_: " . ($rep->{why}{$_} // 'missing') } @{ $rep->{missing} } ];
                if ($rep->{role} eq 'active') { $log->("$name is active: left alone"); return 1 }
                my @done = bring($deploy, $name, $rep, $want, $log);
                $r{done}{$name} = \@done if @done;
                1;
            };
            if ($ok) { $m->{failures} = 0; delete $m->{next_try}; delete $m->{last_error} }
            else {
                my $e = _err($@);
                $m->{failures}++;
                $m->{next_try} = $now + backoff($m->{failures}, $interval);
                $m->{last_error} = $e;
                $r{failed}{$name} = $e;
                $lg->('warning', "hps-ips-warm: $name: $e (failure $m->{failures}; not tried again for " . backoff($m->{failures}, $interval) . ' s)');
            }
        }
        # the issue: not ready for more than three intervals
        my $key = HPS::Issues::make_key(ISSUE_KIND, HPS::Issues::check_fields({ host => $name }), 'host');
        if (defined $m->{ready} && $m->{ready}) {
            delete $m->{not_ready_since};
            if ($issues->find_open($key)) {
                $issues->resolve_key($key, 'hps-ips-warm', resolution => { by => 'monitor', action => 'the warm instance was brought up to date', result => "$name is ready" });
                push @{ $r{resolved} }, $name;
            }
            next;
        }
        $m->{not_ready_since} //= $now;
        my $age = $now - $m->{not_ready_since};
        if ($age > NOT_READY_INTERVALS * $interval && !$issues->find_open($key)) {
            my $what = @{ $m->{missing} // [] } ? join('; ', @{ $m->{missing} }) : 'its float report cannot be read';
            my $why = defined $m->{last_error} ? "; the last pass failed: $m->{last_error}" : '';
            $issues->open_issue(kind => ISSUE_KIND, fields => { host => $name, age => $age }, key_fields => ['host'], severity => 'warning', by => 'hps-ips-warm',
                summary => "$name is not ready to take over the boot server",
                detail => "the warm instance has not been ready for " . _ago($age) . ", more than " . NOT_READY_INTERVALS . " intervals of $interval s. Missing: $what$why");
            push @{ $r{opened} }, $name;
        }
    }
    return { %r, action => 'passed' };
}

1;
