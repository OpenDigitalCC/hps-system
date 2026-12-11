package HPS::CarryIn;
# The code-only carry-in (hps-node carry-in <cnh>): take the current hps-system tree of this IPS
# into the inner boot server that runs on a container host (CNH) of the same cluster, restart that
# inner boot server on the new code and say what was checked (docs/CONTAINER-HOST.md "Carrying new
# code to an inner boot server"). Steps, in this order, each one logged:
#
#   1 host      the host is in the registry and its TYPE names CNH
#   2 ping      the CNH's agent answers (paired, up)
#   3 show      node script cnh-ips-show: the recorded run arguments, the tree on the disk
#               (a CNH image without it is carried on: run arguments must then be given)
#   4 publish   HPS::CnhPublish->publish_code_only: the tarball and a manifest that lists it and, unless
#               ctrl_exec is off, the ctrl-exec tarball this IPS serves (the inner boot server upgrades
#               itself to it at the restart: _ce_tarball_upgrade at bring-up)
#   5 bootstrap node script cnh-ips-bootstrap <this IPS's base url> <manifest sha256>
#   6 restart   cnh-ips-restart (the recorded arguments), or cnh-ips-run with the arguments given
#               (a CNH with no record; that run records them), unless restart is off
#   7 answer    node script cnh-ips-status until the inner boot server answers, bounded by wait
#   8 ctrl-exec node script cnh-ips-show again, after the answer: the dispatcher version the running
#               container reports (only when ctrl-exec was carried and the CNH was restarted)
#
# What each result line proves, and no more:
#   bootstrap   BOOTSTRAP ... : every file of the manifest verified by sha256 and the tree unpacked
#               on the CNH's disk. Not that the running container uses it.
#   restart     IPS restarted ... tree=<sha256>: the NEW container, asked through podman exec, holds
#               the same tarball hash as the manifest's tarball. That is "the running container
#               uses these files". With cnh-ips-run (no record yet) the container's tree is not
#               asked: tree=unchecked.
#   answer      IPS ready: unit active, DHCP and TFTP bound, the HTTP boot path answers.
#   ctrl-exec   after=<X.Y.Z>: the running container's `ctrl-exec-dispatcher --version`, asked after the
#               restart and the answer, validated as X.Y.Z. "upgraded=yes" only when the version asked
#               before the restart was a different, older one. A CNH whose cnh-ips-show predates the
#               question gives ctrl_exec=unchecked; a reply that is not X.Y.Z gives unreadable: nothing
#               is claimed then, and no text of the reply is passed on.
#
# Result: run() returns {rc, lines}: lines for stdout, the last one the CARRY-IN line. rc 0 ok,
# 1 failed, 2 usage, 3 refused, 4 not found. A refusal changed nothing on the CNH unless its step
# says so (a refusal after the fetch leaves the new files on the disk and the old container running).
#
# Every collaborator is injectable (registry, runner, publisher, logger, now, sleep) so the order of
# the steps is testable without a node.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use File::Temp ();
use HPS::Registry ();
use HPS::NodeAnswer ();
use HPS::Event ();
use HPS::CnhPublish ();
use HPS::Storage ();
use Scalar::Util ();

our $DEFAULT_WAIT = 300;    # seconds to wait for the inner boot server to answer after the restart
our $MAX_WAIT     = 1800;
our $STEP         = 5;      # seconds between two asks

sub new ($class, %opt) {
    my $self = bless {
        host      => $opt{host},
        registry  => $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} }),
        runner    => $opt{runner} // HPS::Storage::Runner::HpsRun->new,
        publisher => $opt{publisher},
        logger    => $opt{logger} // \&_default_logger,
        now       => $opt{now} // sub { time },
        sleep     => $opt{sleep} // sub ($s) { sleep $s },
        wait      => $opt{wait} // $DEFAULT_WAIT,
        step      => $opt{step} // $STEP,
        by        => $opt{by} // HPS::Event::acting_user('operator'),
    }, $class;
    return $self;
}

sub _default_logger ($level, $msg) {
    print STDERR "hps-node: $msg\n";
    return if $ENV{HPS_NODE_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-node: $msg");
    };
    return;
}

# A run of 64 hex digits makes hps-log withhold the whole line (HPS::Log::is_secret: it could be a
# raw key), so the logs carry the first 16 digits of a sha256; the CARRY-IN result lines carry all 64.
sub _short ($text) { $text =~ s/([0-9a-f]{16})[0-9a-f]{48,}/$1/g; return $text }

sub _log ($self, $level, $msg) { $self->{logger}->($level, _short($msg)); return }

sub _ev ($self, $pri, $state, $text) {
    HPS::Event::log_event(sub ($l, $m) { $self->{logger}->($l, $m) },
        pri => $pri, kind => 'node', subject => $self->{label} // $self->{host} // '-', state => $state, text => _short($text));
    return;
}

# Result of one step: dies with this, run() turns it into the CARRY-IN line.
package HPS::CarryIn::Stop {
    sub new ($c, $rc, $step, $msg) { return bless { rc => $rc, step => $step, msg => $msg }, $c }
}

sub _stop ($rc, $step, $msg) { die HPS::CarryIn::Stop->new($rc, $step, $msg) }

sub _last ($text) { my ($l) = reverse grep { length } split /\n/, ($text // ''); return $l // '' }

sub _absent ($r) { return HPS::NodeAnswer::script_absent($r) }

# The rules cnh-ips-run applies to its arguments (node-manager/nixos-26/scripts/cnh-ips-run).
sub _valid_image ($v) { return defined $v && $v =~ m{\A[a-z0-9][a-z0-9._/:@-]{0,254}\z} && $v !~ /\.\./ }
sub _valid_iface ($v) { return defined $v && $v =~ /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}\z/ }
sub _valid_cidr ($v) {
    return 0 unless defined $v && $v =~ m{\A([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})\z};
    return 0 if grep { $_ > 255 } ($1, $2, $3, $4);
    return $5 >= 1 && $5 <= 32 ? 1 : 0;
}

sub _resolve ($self) {
    my ($reg, $host) = ($self->{registry}, $self->{host});
    _stop(2, 'host', 'a host (MAC or HOSTNAME) is required') unless defined $host && length $host;
    my $mac = eval { $reg->resolve_mac($host) };
    if (defined $mac) {
        _stop(4, 'host', "No such host: $host") unless $reg->host_exists($mac);
        return $mac;
    }
    for my $m ($reg->host_list_all) {
        my $name = $reg->host_exists($m, 'HOSTNAME') ? $reg->host_get($m, 'HOSTNAME') : undef;
        next unless defined $name;
        (my $first = $name) =~ s/\..*//;
        return $m if $name eq $host || $first eq $host;
    }
    _stop(4, 'host', "No host in the registry matches: $host");
}

sub _call ($self, $mac, $script, @args) {
    $self->_log('info', "carry-in $self->{label}: call $script" . (@args ? ' ' . join(' ', @args) : ''));
    my $r = $self->{runner}->call(mac => $mac, script => $script, args => [@args], input => undef);
    $r->{stdout} //= '';
    $r->{stderr} //= '';
    return $r;
}

# parse_show($stdout): {run, image, iface, address, tree, applied[, ctrl_exec]} of the IPS-STATE line, or undef.
# ctrl_exec is absent from a cnh-ips-show that predates it (undef then: nothing was asked of the container).
sub parse_show ($out) {
    my ($l) = ($out // '') =~ /^(IPS-STATE .*)$/m or return;
    my %h = $l =~ /\b(run|image|iface|address|tree|applied|ctrl_exec)=(\S+)/g;
    return unless defined $h{run} && $h{run} =~ /\A(?:recorded|absent|invalid)\z/;
    return \%h;
}

# _version($text): the text when it is exactly X.Y.Z (digits), else undef. A version from a node is data:
# only this shape is ever put into a result line, an event or a log.
sub _version ($v) { return defined $v && $v =~ /\A[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}\z/ ? $v : undef }

sub _ver_gt ($x, $y) {
    my @x = split /\./, $x;
    my @y = split /\./, $y;
    for my $i (0 .. 2) { return 1 if $x[$i] > $y[$i]; return 0 if $x[$i] < $y[$i] }
    return 0;
}

# run(dry_run => 0|1, restart => 1|0, ctrl_exec => 1|0, image => REF, iface => NAME, address => CIDR, packages => [packages/NAME/VERSION ...])
# packages: package sets (hps-cnh-publish --index) carried as files beside the tree: the manifest lists each set's files and its
# manifest.json, cnh-ips-bootstrap puts them under srv/hps-resources/packages/NAME/VERSION/ and the restart does nothing with them.
sub run ($self, %o) {
    my @lines;
    $self->{label} = $self->{host};
    my $dry = $o{dry_run} ? 1 : 0;
    my $restart = defined $o{restart} ? ($o{restart} ? 1 : 0) : 1;
    $o{ctrl_exec} = defined $o{ctrl_exec} ? ($o{ctrl_exec} ? 1 : 0) : 1;    # carried unless --no-ctrl-exec
    my $result = eval { $self->_run(\@lines, $dry, $restart, \%o) };
    unless ($result) {
        my $e = $@;
        $e = HPS::CarryIn::Stop->new(1, 'internal', Scalar::Util::blessed($e) && $e->can('message') ? $e->message : "$e") unless Scalar::Util::blessed($e) && $e->isa('HPS::CarryIn::Stop');
        (my $msg = $e->{msg}) =~ s/\s+\z//;
        my $word = $e->{rc} == 3 || $e->{rc} == 4 ? 'refused' : $e->{rc} == 2 ? 'usage' : 'failed';
        push @lines, "CARRY-IN $word $self->{label} step=$e->{step} $msg";
        $self->_ev($word eq 'failed' ? 'warning' : 'notice', $word eq 'failed' ? 'failed' : 'refused',
            "hps-node carry-in $self->{label}: by $self->{by}: $word at step $e->{step}: $msg") unless $dry || $e->{rc} == 2;
        return { rc => $e->{rc}, lines => \@lines };
    }
    return { rc => 0, lines => \@lines };
}

sub _run ($self, $lines, $dry, $restart, $o) {
    my $reg = $self->{registry};
    my $withce = $o->{ctrl_exec} ? 1 : 0;
    my $given = grep { defined $o->{$_} } qw(image iface address);
    _stop(2, 'options', '--image, --iface and --address are options for the restart: not with --no-restart') if $given && !$restart;
    _stop(2, 'options', '--image and --iface are both needed when either is given (--address is optional)')
        if $given && !(defined $o->{image} && defined $o->{iface});
    _stop(2, 'options', "image '$o->{image}' is not a plain image reference") if defined $o->{image} && !_valid_image($o->{image});
    _stop(2, 'options', "interface '$o->{iface}' is not a valid interface name") if defined $o->{iface} && !_valid_iface($o->{iface});
    _stop(2, 'options', "address '$o->{address}' is not an IPv4 address/prefix") if defined $o->{address} && !_valid_cidr($o->{address});
    my $wait = $o->{wait} // $self->{wait};
    _stop(2, 'options', "--wait must be 0 to $MAX_WAIT seconds") unless $wait =~ /\A[0-9]{1,4}\z/ && $wait <= $MAX_WAIT;

    # 1 host
    my $mac = $self->_resolve;
    my $name = $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : $mac;
    $self->{label} = HPS::Event::subject_token($name);
    my $type = $reg->host_exists($mac, 'TYPE') ? $reg->host_get($mac, 'TYPE') : '';
    _stop(3, 'host', "$name is not a container host (TYPE '" . ($type eq '' ? 'none' : $type) . "'; a CNH has TYPE CNH)")
        unless grep { $_ eq 'CNH' } split /,/, $type;
    my $cluster = eval { $reg->active_cluster };
    my $ip = defined $cluster && $reg->cluster_exists($cluster, 'network_dhcp_ip') ? $reg->cluster_get($cluster, 'network_dhcp_ip') : undef;
    _stop(3, 'host', 'the cluster has no network_dhcp_ip: this IPS\'s address, the base the CNH fetches from, is unknown')
        unless defined $ip && $ip =~ /\A[A-Za-z0-9.-]+\z/;
    my $base = "http://$ip";

    # 2 ping
    $self->_log('info', "carry-in $self->{label}: ping $mac");
    _stop(3, 'ping', "$name does not answer (not paired, not running or its agent is down): nothing was changed")
        unless $self->{runner}->can('ping') ? $self->{runner}->ping($mac) : 1;

    # 3 show
    my $show = $self->_call($mac, 'cnh-ips-show');
    my ($st, $show_absent);
    if ($show->{rc} == 3) {
        _stop(3, 'show', "$name refused: " . (_last($show->{stderr}) || 'the CNH disk is not mounted') . ': nothing was changed');
    }
    elsif ($show->{rc} == 0) {
        $st = parse_show($show->{stdout}) or _stop(1, 'show', "$name: cnh-ips-show printed no IPS-STATE line: nothing was changed");
    }
    elsif (_absent($show)) {
        $show_absent = 1;
        $self->_log('warning', "carry-in $self->{label}: the image of $name has no cnh-ips-show (it predates the carry-in)");
    }
    else {
        _stop(1, 'show', "$name: cnh-ips-show exited $show->{rc}: " . (_last($show->{stderr}) || 'no message') . ': nothing was changed');
    }
    my $before = $st ? _version($st->{ctrl_exec}) : undef;    # what the old container reported, when it could
    my $recorded = $st && $st->{run} eq 'recorded' ? 1 : 0;
    my $given_args = defined $o->{image} ? 1 : 0;
    if ($restart && !$recorded && !$given_args) {
        my $why = $show_absent ? "the image of $name predates the carry-in (no cnh-ips-show, no cnh-ips-restart) and no run arguments were given"
            : $st->{run} eq 'invalid' ? "the run arguments recorded on $name are not valid and none were given"
            : "no run arguments are recorded on $name and none were given";
        _stop(3, 'restart', "$why: give --image <ref> --iface <name> [--address <cidr>] once (it is recorded for the next time), or use --no-restart; nothing was changed");
    }

    # dry run
    if ($dry) {
        my $tmp = File::Temp->newdir(CLEANUP => 1);
        my $plan = $self->_publisher->code_only_plan(out => "$tmp", with_ctrl_exec => $withce, packages => $o->{packages} // []);
        my $t = $plan->{tarball};
        my $ce = $plan->{ctrl_exec};
        my @sets = @{ $plan->{packages} // [] };
        my ($pfiles, $pbytes) = (0, 0);
        for my $s (@sets) { $pfiles += @{ $s->{entries} }; $pbytes += $_->{size} for @{ $s->{entries} } }
        my $nf = ($ce ? 2 : 1) + $pfiles;
        my $known = $st && $st->{tree} ne '-' ? $st->{tree} : undef;
        my $same = defined $known && $known eq $t->{sha256};
        push @$lines, "carry-in dry run for $name (nothing is published, fetched or restarted)";
        push @$lines, "would publish: a code-only manifest of " . ($ce ? 'two files' : 'one file') . ", hps-system.tar.gz sha256=$t->{sha256} bytes=$t->{size} commit=$plan->{commit} (built in a scratch directory, removed)";
        push @$lines, "would carry ctrl-exec: $ce->{version} as srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz sha256=$ce->{entry}{sha256} bytes=$ce->{entry}{size} (the release this IPS serves; the inner boot server upgrades itself to it at the restart when it holds an older one; nothing else of packages/ is touched)" if $ce;
        push @$lines, 'would not carry ctrl-exec (--no-ctrl-exec): the inner boot server keeps the ctrl-exec it has' unless $ce;
        for my $s (@sets) {
            my $b = 0;
            $b += $_->{size} for @{ $s->{entries} };
            push @$lines, "would carry package set $s->{set}: " . scalar(@{ $s->{entries} }) . " files, $b bytes (each verified against its manifest.json here), as srv/hps-resources/$s->{set}/ on the CNH; a file the CNH already holds with the same sha256 is not fetched";
            push @$lines, "  $_->{path} sha256=$_->{sha256} bytes=$_->{size}" for @{ $s->{entries} };
        }
        push @$lines, "would fetch: base $base; cnh-ips-bootstrap fetches " . ($ce ? 'at most two files (a file the CNH already holds with the same sha256 is not fetched)' : 'one file') . " and leaves every other file on the CNH as it is";
        if ($same) { push @$lines, "bytes to fetch: 0, the CNH already holds this tree (tree=$known); bootstrap would find it present" }
        elsif (defined $known) { push @$lines, "bytes to fetch: $t->{size}, the tarball differs from the CNH's tree (tree=$known)" }
        else { push @$lines, "bytes to fetch: at most $t->{size}; the CNH's current tree cannot be read" . ($show_absent ? ' (its image has no cnh-ips-show)' : ' (none unpacked)') . ' and cnh-ips-bootstrap has no dry mode' }
        push @$lines, "bytes to fetch for ctrl-exec: at most $ce->{entry}{size}, none when the CNH holds the same tarball (its bootstrap counts it present); the CNH's copy cannot be read from here" if $ce;
        push @$lines, 'free space on the CNH disk: not checked here; cnh-ips-bootstrap checks it itself and refuses (3) before it fetches anything';
        push @$lines, $restart
            ? ($recorded ? "would restart: cnh-ips-restart with the recorded arguments image=$st->{image} iface=$st->{iface} address=$st->{address}"
                         : "would restart: cnh-ips-run $o->{image} $o->{iface}" . (defined $o->{address} ? " $o->{address}" : '') . ' (it records them)')
            : 'would not restart (--no-restart): the inner boot server keeps running on the old code';
        push @$lines, "CARRY-IN dry-run $self->{label} files=$nf tarball=$t->{sha256} bytes=" . (($same ? 0 : $t->{size}) + ($ce ? $ce->{entry}{size} : 0) + $pbytes) . ($ce ? " ctrl_exec=$ce->{version}" : '') . (@sets ? " package_sets=" . scalar(@sets) . " package_files=$pfiles package_bytes=$pbytes" : '') . " restart=" . ($restart ? 'yes' : 'no');
        return 1;
    }

    # 4 publish
    my $pub = eval { $self->_publisher->publish_code_only(with_ctrl_exec => $withce, packages => $o->{packages} // []) };
    unless ($pub) {
        my $e = $@;
        my ($kind, $m) = Scalar::Util::blessed($e) && $e->can('kind') ? ($e->kind, $e->message) : ('failed', "$e");
        _stop($kind eq 'refused' ? 3 : $kind eq 'notfound' ? 4 : 1, 'publish', "$m: nothing was changed on $name");
    }
    my $tar = $pub->{tarball}{sha256};
    my $ce = $pub->{ctrl_exec};
    my $carried = $ce ? _version($ce->{version}) : undef;
    _stop(1, 'publish', "the publisher named a ctrl-exec version that is not X.Y.Z: nothing was changed on $name") if $ce && !defined $carried;
    my $pfiles = $pub->{files} // ($ce ? 2 : 1);
    $self->_ev('info', 'started', "hps-node carry-in $self->{label}: by $self->{by}: manifest=$pub->{sha256} tarball=" . substr($tar, 0, 16) . " files=$pfiles" . ($ce ? " ctrl_exec=$carried" : ''));
    if ($pub->{reused}) {
        push @$lines, "CARRY-IN reused $self->{label} manifest=$pub->{sha256} files=$pfiles tarball=$tar commit=$pub->{commit} (the files are identical to the newest code-only manifest" . (defined $pub->{created_at} ? ", published $pub->{created_at}" : '') . "; no new manifest or tarball was written)";
    }
    else {
        push @$lines, "CARRY-IN published $self->{label} manifest=$pub->{sha256} files=$pfiles tarball=$tar commit=$pub->{commit}";
    }
    my @psets = @{ $pub->{packages} // [] };
    my $pfiles_n = 0;
    for my $s (@psets) {
        my $b = 0;
        $b += $_->{size} for @{ $s->{entries} };
        $pfiles_n += @{ $s->{entries} };
        push @$lines, "CARRY-IN package $self->{label}: set=$s->{set} files=" . scalar(@{ $s->{entries} }) . " bytes=$b (each verified against its manifest.json on this IPS)";
    }
    push @$lines, "CARRY-IN ctrl-exec $self->{label}: carried=$carried file=srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz sha256=$ce->{entry}{sha256} bytes=$ce->{entry}{size} (version read from the tarball)" if $ce;

    if (my $p = $pub->{prune}) {    # the prune that ends every publish (HPS::CnhPublish::prune)
        push @$lines, 'CARRY-IN ' . ($p->{error} ? "prune not done: $p->{error} (the publish is not affected)" : HPS::CnhPublish::prune_line($p));
    }

    # 5 bootstrap
    my $b = $self->_call($mac, 'cnh-ips-bootstrap', $base, $pub->{sha256});
    if ($b->{rc} != 0) {
        my $why = _last($b->{stderr}) || _last($b->{stdout}) || 'no message';
        if ($b->{rc} == 3) {
            _stop(3, 'bootstrap', "$name refused the manifest (nothing fetched, nothing changed; the old container keeps running the old code): $why");
        }
        _stop(1, 'bootstrap', "cnh-ips-bootstrap exited $b->{rc}: $why; the files are NOT in place (partial transfers are kept; a retry resumes them) and the old container keeps running the old code");
    }
    my ($bl) = $b->{stdout} =~ /^(BOOTSTRAP [0-9a-f]{64} files=\d+ fetched=\d+ present=\d+ replaced=\d+)\s*$/m;
    _stop(1, 'bootstrap', "cnh-ips-bootstrap printed no BOOTSTRAP result line; the files are not known to be in place and the old container keeps running the old code")
        unless defined $bl;
    my ($bsum, $nfiles, $nfetched) = $bl =~ /^BOOTSTRAP ([0-9a-f]{64}) files=(\d+) fetched=(\d+)/;
    _stop(1, 'bootstrap', "cnh-ips-bootstrap applied manifest $bsum, not $pub->{sha256}") unless $bsum eq $pub->{sha256};
    push @$lines, "CARRY-IN fetched $self->{label}: $bl";
    my $inplace = "the new files are in place on $name";

    my ($tree_state, $status_state, $ce_state, $after) = ('n/a', 'n/a', $ce ? 'n/a' : 'not-carried', undef);
    if ($restart) {
        # 6 restart
        my ($rr, $rl);
        if ($given_args) {
            my @a = ($o->{image}, $o->{iface}, (defined $o->{address} ? ($o->{address}) : ()));
            $rr = $self->_call($mac, 'cnh-ips-run', @a);
            ($rl) = $rr->{stdout} =~ /^(IPS running image=\S+ iface=\S+ address=\S+)\s*$/m;
            $tree_state = 'unchecked';
        }
        else {
            $rr = $self->_call($mac, 'cnh-ips-restart');
            ($rl) = $rr->{stdout} =~ /^(IPS restarted image=\S+ iface=\S+ address=\S+ tree=(?:[0-9a-f]{64}|-))\s*$/m;
        }
        my $script = $given_args ? 'cnh-ips-run' : 'cnh-ips-restart';
        if ($rr->{rc} != 0 || !defined $rl) {
            my $why = _last($rr->{stderr}) || _last($rr->{stdout}) || 'no message';
            if (_absent($rr)) {
                _stop(3, 'restart', "the image of $name has no $script; $inplace and the old container keeps running the old code: give --image/--iface/--address to restart with cnh-ips-run, or boot a node-cnh pin that has it; a retry fetches nothing");
            }
            my $state = $rr->{rc} == 3 ? "refused, nothing changed: $inplace and the old container keeps running the old code"
                : "$inplace; the container was being replaced, so it may be stopped or still on the old code (look at cnh-ips-status)";
            _stop($rr->{rc} == 3 ? 3 : 1, 'restart', "$script " . ($rr->{rc} ? "exited $rr->{rc}" : 'printed no result line') . ": $why; $state; a retry finds the files present, fetches nothing and tries the restart again");
        }
        push @$lines, "CARRY-IN restarted $self->{label}: $rl";
        if (!$given_args) {
            my ($seen) = $rl =~ /tree=(\S+)$/;
            if ($seen eq $tar) { $tree_state = 'match' }
            else {
                _stop(1, 'restart', "the restarted container's hps-system tree is " . ($seen eq '-' ? 'not known (the disk tree has no marker)' : $seen) . ", the manifest's tarball is $tar: $inplace but the container does not show it as running; a retry fetches nothing and restarts again");
            }
        }

        # 7 answer
        my $deadline = $self->{now}->() + $wait;
        my ($last, $absent_status);
        while (1) {
            my $s = $self->_call($mac, 'cnh-ips-status');
            if ($s->{rc} == 0 && $s->{stdout} =~ /^IPS ready\b/m) { $status_state = 'ready'; last }
            if (_absent($s)) { $absent_status = 1; last }
            $last = _last($s->{stdout}) || _last($s->{stderr}) || "exit $s->{rc}";
            last if $self->{now}->() >= $deadline;
            $self->{sleep}->($self->{step});
        }
        if ($absent_status) { $status_state = 'unchecked' }
        elsif ($status_state ne 'ready') {
            _stop(1, 'answer', "the inner boot server did not answer within ${wait}s of the restart ($last); $inplace and the container was restarted" . ($tree_state eq 'match' ? ' and shows the new tree' : '') . '; look at cnh-ips-status and the journal of hps-ips.service; a retry fetches nothing and restarts again');
        }

        # 8 ctrl-exec: read AFTER the restart (and the answer), by asking the container again
        if ($ce) {
            my $s = $self->_call($mac, 'cnh-ips-show');
            if ($s->{rc} == 0 && (my $st2 = parse_show($s->{stdout}))) {
                if (!exists $st2->{ctrl_exec}) { $ce_state = 'unchecked' }
                else { $after = _version($st2->{ctrl_exec}); $ce_state = defined $after ? $after : 'unreadable' }
            }
            elsif (_absent($s)) { $ce_state = 'unchecked' }
            else { $ce_state = 'unreadable' }
        }
    }
    elsif ($ce) { $ce_state = 'pending(--no-restart)' }

    if ($ce && $restart) {
        my $bv = defined $before ? $before : 'unchecked';
        my ($av, $up);
        if (defined $after) {
            $av = $after;
            $up = !defined $before ? 'unknown' : _ver_gt($after, $before) ? 'yes' : $after eq $before ? 'no' : 'unknown';
            if (_ver_gt($carried, $after) && $status_state eq 'ready') {
                _stop(1, 'ctrl-exec', "the inner boot server reports ctrl-exec $after after the restart, the carried release is $carried (before: $bv): $inplace and the container runs the new code, but it did not upgrade ctrl-exec; look at the bring-up lines 'ctrl-exec dispatcher upgrade' in its log; a retry fetches nothing and restarts again");
            }
        }
        else { ($av, $up) = ($ce_state, 'unknown') }
        push @$lines, "CARRY-IN ctrl-exec $self->{label}: carried=$carried before=$bv after=$av upgraded=$up"
            . (defined $after ? '' : ' (the version after the restart was not read: nothing is claimed about it)');
    }
    push @$lines, "CARRY-IN check $self->{label}: files=verified(bootstrap, sha256) "
        . ($restart ? "container_tree=$tree_state status=$status_state ctrl_exec=$ce_state" : 'restart=skipped (--no-restart): the running container still uses the old code until cnh-ips-restart' . ($ce ? ' ctrl_exec=pending(--no-restart)' : ' ctrl_exec=not-carried'));
    push @$lines, "CARRY-IN ok $self->{label} manifest=$pub->{sha256} files=$nfiles fetched=$nfetched restarted=" . ($restart ? 'yes' : 'no')
        . (@psets ? " package_sets=" . scalar(@psets) . " package_files=$pfiles_n" : '');
    $self->_ev('info', 'done', "hps-node carry-in $self->{label}: by $self->{by}: manifest=$pub->{sha256} files=$nfiles fetched=$nfetched restarted=" . ($restart ? 'yes' : 'no') . ($ce ? " ctrl_exec=$ce_state" : '') . (@psets ? " package_sets=" . scalar(@psets) . " package_files=$pfiles_n" : ''));
    return 1;
}

sub _publisher ($self) {
    return $self->{publisher} //= HPS::CnhPublish->new;
}

# publish(dry_run => 0|1, packages => [NAME:VERSION ...]): the part of carry-in that comes before the first call of the CNH (step 4), for a
# receiver that is not a CNH: `hps-node carry-publish` (docs/BOOTSTRAP.md, "New code and package sets for a boot server on a layer host"). The
# tarball of this IPS's hps-system tree (the exclusions of HPS::CnhPublish::system_tarball: .git, tmp, log) and the files of each package set, each
# verified against its manifest.json, are written under packages/cnh and packages/<set>/ as they are; the manifest that lists them is named by its
# sha256 and written to packages/cnh. No ctrl-exec tarball (the receiver takes the code and package sets only). A dry run builds the tarball in a scratch
# directory and writes nothing. The last line is CARRY-PUBLISH ok manifest=<sha256> files=<n> bytes=<n> ... (or dry-run, refused, failed).
# Returns {rc, lines}: rc 0 ok, 1 failed, 2 usage, 3 refused, 4 not found. Only the line on stdout has 64 hex digits; the logs carry 16.
sub publish ($self, %o) {
    my @lines;
    $self->{label} = 'carry-publish';
    $self->{host} //= '-';
    my $dry = $o{dry_run} ? 1 : 0;
    my $r = eval {
        my $pk = $o{packages} // [];
        if ($dry) {
            my $tmp = File::Temp->newdir(CLEANUP => 1);
            my $plan = $self->_publisher->code_only_plan(out => "$tmp", with_ctrl_exec => 0, packages => $pk);
            my ($t, @sets) = ($plan->{tarball}, @{ $plan->{packages} // [] });
            my ($pf, $pb) = (0, 0);
            for my $s (@sets) { $pf += @{ $s->{entries} }; $pb += $_->{size} for @{ $s->{entries} } }
            push @lines, "carry-publish dry run (nothing is published): hps-system.tar.gz sha256=$t->{sha256} bytes=$t->{size} commit=$plan->{commit} (built in a scratch directory, removed)";
            for my $s (@sets) {
                my $b = 0;
                $b += $_->{size} for @{ $s->{entries} };
                push @lines, "would carry package set $s->{set}: " . scalar(@{ $s->{entries} }) . " files, $b bytes (each verified against its manifest.json here)";
                push @lines, "  $_->{path} sha256=$_->{sha256} bytes=$_->{size}" for @{ $s->{entries} };
            }
            push @lines, "CARRY-PUBLISH dry-run files=" . (1 + $pf) . " bytes=" . ($t->{size} + $pb) . " tarball=$t->{sha256}" . (@sets ? " package_sets=" . scalar(@sets) . " package_files=$pf package_bytes=$pb" : '');
            return 1;
        }
        my $pub = $self->_publisher->publish_code_only(with_ctrl_exec => 0, packages => $pk);
        my ($pf, $pb) = (0, 0);
        my @sets = @{ $pub->{packages} // [] };
        for my $s (@sets) { $pf += @{ $s->{entries} }; $pb += $_->{size} for @{ $s->{entries} } }
        my $tar = $pub->{tarball};
        $self->_ev('info', 'done', "hps-node carry-publish: by $self->{by}: manifest=$pub->{sha256} tarball=" . substr($tar->{sha256}, 0, 16) . " files=$pub->{files}" . (@sets ? " package_sets=" . scalar(@sets) : ''));
        push @lines, "carry-publish: reused the newest code-only manifest (the files are identical" . (defined $pub->{created_at} ? ", published $pub->{created_at}" : '') . '; no new manifest or tarball was written)' if $pub->{reused};
        for my $s (@sets) {
            my $b = 0;
            $b += $_->{size} for @{ $s->{entries} };
            push @lines, "CARRY-PUBLISH package set=$s->{set} files=" . scalar(@{ $s->{entries} }) . " bytes=$b (each verified against its manifest.json here)";
        }
        if (my $p = $pub->{prune}) { push @lines, 'CARRY-PUBLISH ' . ($p->{error} ? "prune not done: $p->{error} (the publish is not affected)" : HPS::CnhPublish::prune_line($p)) }
        push @lines, "CARRY-PUBLISH ok manifest=$pub->{sha256} files=$pub->{files} bytes=" . ($tar->{size} + $pb) . " tarball=$tar->{sha256} commit=$pub->{commit}"
            . (@sets ? " package_sets=" . scalar(@sets) . " package_files=$pf" : '');
        return 1;
    };
    return { rc => 0, lines => \@lines } if $r;
    my $e = $@;
    my ($kind, $m) = Scalar::Util::blessed($e) && $e->can('kind') ? ($e->kind, $e->message) : ('failed', "$e");
    $m =~ s/\s+\z//;
    my $rc = $kind eq 'refused' ? 3 : $kind eq 'notfound' ? 4 : $kind eq 'usage' ? 2 : 1;
    my $word = $rc == 3 || $rc == 4 ? 'refused' : $rc == 2 ? 'usage' : 'failed';
    push @lines, "CARRY-PUBLISH $word step=publish $m: nothing was published";
    return { rc => $rc, lines => \@lines };
}

1;
