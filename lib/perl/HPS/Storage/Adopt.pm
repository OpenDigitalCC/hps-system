package HPS::Storage::Adopt;
# hps-storage <to-host> adopt-pool --from <from-host> [--apply]: the cluster VM of a disk host takes
# over the pool its bare machine made (docs/BOOTSTRAP.md "Taking over the host's pool").
#
# The VM is a host record of its own, with its own MAC, so its ZFS host id is not the one that last
# had the pool and its keysafe holds no key for it. This module checks that the two records are the
# two layers of one machine, imports the pool on the VM (the one forced import of the product, in the
# node script storage-pool-adopt, after the checks), copies the pool key from one MAC to the other
# inside HPS::Keysafe, moves what the host record says about the pool (storage_pool, storage_redundancy,
# storage_exports with the portals of the new host, storage_state), marks both records, writes one
# HPS-EVENT line, and then runs the ordinary `up` of HPS::Storage on the VM.
#
# Not here: renaming a host, rewriting workload legs or IQNs that carry the old host name, re-pointing
# mirror legs of other hosts. The dry run lists them (affected).
#
# Every refusal is an HPS::Keysafe::Error of kind 'refused' ("adopt-pool refused (<name>): ...", exit
# 3 of hps-storage) raised before anything is written or any node script is called. The key is read and
# written only by HPS::Keysafe::copy_key and same_key: it is in no argument, no plan, no log line and no
# message of this module.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP;
use POSIX qw(strftime);
use HPS::Registry;
use HPS::Keysafe;
use HPS::Storage;
use HPS::Event ();

my $KEY    = 'enc';
my $SCRIPT = 'storage-pool-adopt';
# the refusals, each a word of the message and a case of the tests
our @REFUSALS = qw(same-host from-no-pool from-no-state from-no-key to-has-pool to-has-key already-adopted
    not-same-machine to-not-paired to-agent-silent from-pool-active to-no-address to-no-storage-address
    to-pool-imported);

sub _refuse ($name, $msg) { die HPS::Keysafe::Error->new('refused', "adopt-pool refused ($name): $msg") }

# new(registry =>, keysafe =>, runner =>, logger => sub ($level, $msg), now => sub, wait => SECONDS,
#     storage => sub ($host) giving an HPS::Storage)
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    return bless {
        registry => $reg,
        keysafe  => $opt{keysafe} // HPS::Keysafe->new(registry => $reg),
        runner   => $opt{runner} // HPS::Storage::Runner::HpsRun->new,
        logger   => $opt{logger} // sub ($level, $msg) { print STDERR "hps-storage: $msg\n" },
        now      => $opt{now} // sub { time },
        wait     => $opt{wait} // 0,
        storage  => $opt{storage},
    }, $class;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

sub _st ($self, $host) {
    return $self->{storage}->($host) if $self->{storage};
    return HPS::Storage->new(host => $host, registry => $self->{registry}, keysafe => $self->{keysafe}, runner => $self->{runner},
        logger => $self->{logger}, now => $self->{now}, wait => $self->{wait});
}

sub _stamp ($self) { return strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($self->{now}->())) }

sub _get ($self, $mac, $key) {
    my $reg = $self->{registry};
    return $reg->host_exists($mac, $key) ? $reg->host_get($mac, $key) : undef;
}

sub _get_json ($self, $mac, $key) {
    my $reg = $self->{registry};
    return $reg->host_exists($mac, $key) ? eval { $reg->host_get_json($mac, $key) } : undef;
}

sub _label ($self, $mac) {
    my $n = $self->_get($mac, 'HOSTNAME');
    return defined $n && length $n ? HPS::Registry::short_name($n) : $mac;
}

sub _has ($v) { return defined $v && length $v ? 1 : 0 }

my $json = JSON::PP->new->canonical;

# Same value, whatever the form it was stored in.
sub _same ($a, $b) {
    return 1 if !defined $a && !defined $b;
    return 0 if !defined $a || !defined $b;
    return $json->allow_nonref->encode($a) eq $json->allow_nonref->encode($b) ? 1 : 0;
}

#--- the two layers of one machine -------------------------------------------------------------

# _bootstrap_of($vm): ($bsl_mac, $why) when $vm is the cluster VM of a bootstrap host that says so too:
# the VM's bootstrap_host names a record of TYPE BSL whose cluster_vm has this VM as registry_mac.
sub _bootstrap_of ($self, $vm) {
    my $reg = $self->{registry};
    my $b = $self->_get($vm, 'bootstrap_host');
    return (undef, "$vm has no bootstrap_host") unless _has($b);
    my $bm = eval { HPS::Registry::normalise_mac($b) };
    return (undef, "bootstrap_host of $vm ($b) is not a MAC") unless defined $bm;
    return (undef, "bootstrap_host of $vm names $bm, which is not a host record") unless $reg->host_exists($bm);
    my %type = map { $_ => 1 } split /,/, ($self->_get($bm, 'TYPE') // '');
    return (undef, "bootstrap_host of $vm names $bm, which is not of TYPE BSL") unless $type{BSL};
    my $cv = $self->_get_json($bm, 'cluster_vm');
    return (undef, "$bm has no cluster_vm record naming $vm") unless ref $cv eq 'HASH' && ($cv->{registry_mac} // '') eq $vm;
    return ($bm, undef);
}

# _one_machine($bsl, $other): the registry's own statement that the bootstrap host $bsl and the record
# $other are one machine: the same record, or one lists the other's key among its NIC MACs (the host key
# `macs`, HPS::Registry host_macs; the MAC index gives each MAC one host). Returns the words saying
# which, or undef.
sub _one_machine ($self, $bsl, $other) {
    my $reg = $self->{registry};
    return "$other is the bootstrap host record itself" if $bsl eq $other;
    return "the NIC list of $bsl holds $other" if grep { $_ eq $other } $reg->host_macs($bsl);
    return "the NIC list of $other holds $bsl" if grep { $_ eq $bsl } $reg->host_macs($other);
    return;
}

# _same_machine($from, $to): ({direction, evidence => [..]}) or a refusal.
sub _same_machine ($self, $from, $to) {
    my @why;
    for my $dir (qw(forward reverse)) {
        my ($vm, $bare) = $dir eq 'forward' ? ($to, $from) : ($from, $to);
        my ($bsl, $w) = $self->_bootstrap_of($vm);
        unless (defined $bsl) { push @why, "$dir ($vm the cluster VM): $w"; next }
        my $m = $self->_one_machine($bsl, $bare);
        unless (defined $m) { push @why, "$dir: $vm is the cluster VM of bootstrap host $bsl, but nothing in the registry says $bare is a record of that machine"; next }
        return { direction => $dir, evidence => [
            "cluster VM $vm names bootstrap host $bsl (bootstrap_host), and $bsl names $vm (cluster_vm.registry_mac)",
            "$bare and $bsl are one machine: $m",
        ] };
    }
    _refuse('not-same-machine', "the two records are not shown to be the two layers of one machine: " . join('; ', @why)
        . ". The registry holds no other link between a bootstrap host and an earlier bare-metal record.");
}

#--- the checks --------------------------------------------------------------------------------

sub _ping ($self, $mac) {
    my $r = $self->{runner};
    return 0 unless $r->can('ping');
    return $r->ping($mac) ? 1 : 0;
}

# The state of the pair and the rules of the markers. Returns the mode: new (a first adopt), resume (a
# first adopt that stopped part way), finish (only the last steps are left), reverse (the way back: the
# pool was adopted from $to by $from and goes back).
sub _mode ($self, $from, $to, $pool, $ks) {
    my ($by, $from_of) = map { $self->_get($from, $_) } qw(storage_adopted_by storage_adopted_from);
    my ($to_by, $to_of) = map { $self->_get($to, $_) } qw(storage_adopted_by storage_adopted_from);
    my $jr = $self->_get_json($to, 'storage_last');
    my $progress = ref $jr eq 'HASH' && ($jr->{op} // '') eq 'adopt-pool' && !$jr->{ok} && ($jr->{from} // '') eq $from ? 1 : 0;
    my $mode;
    if (_has($by)) {
        _refuse('already-adopted', "the pool of $from was adopted by $by already" . ($by eq $to ? ' and both records are marked: it is done (hps-storage ' . $to . ' up brings it up)' : ''))
            if $by ne $to || (_has($to_of) && $to_of eq $from);
        $mode = 'finish';    # from is marked, to is not yet: the markers were interrupted
    }
    elsif (_has($from_of)) {
        _refuse('already-adopted', "the pool of $from was adopted from $from_of: it goes back to that host only, once, and not again")
            unless $from_of eq $to && _has($to_by) && $to_by eq $from && !_has($to_of) && $ks->same_key($from, $to, $KEY)
                && ($self->_get($to, 'storage_pool') // '') eq $pool;
        $mode = 'reverse';
    }
    elsif (_has($to_of) || _has($to_by)) {
        _refuse('already-adopted', "$to carries an adopt marker of another pool move (storage_adopted_" . (_has($to_of) ? "from $to_of" : "by $to_by") . ')');
    }
    else {
        $mode = $progress ? 'resume' : 'new';
    }
    return ($mode, $progress);
}

sub _check ($self, $from, $to, $from_st, $to_st) {
    my $ks = $self->{keysafe};
    my @checks;
    _refuse('same-host', "the pool is taken from another host than $to") if $from eq $to;
    my $pool = $self->_get($from, 'storage_pool');
    _refuse('from-no-pool', "host $from records no storage_pool") unless _has($pool);
    my $state = $self->_get($from, 'storage_state');
    _refuse('from-no-state', "host $from records no storage_state: its pool was never brought up by HPS") unless _has($state);
    _refuse('from-no-key', "no '$KEY' key is held for host $from: the pool cannot be unlocked") unless $ks->has_key($from, $KEY);
    push @checks, "from $from records pool $pool, storage_state $state and holds the '$KEY' key";

    my ($mode, $progress) = $self->_mode($from, $to, $pool, $ks);
    my $to_pool = $self->_get($to, 'storage_pool');
    my $to_key  = $ks->has_key($to, $KEY);
    if ($mode eq 'new') {
        _refuse('to-has-pool', "host $to records a pool ($to_pool) already") if _has($to_pool);
        _refuse('to-has-key', "a '$KEY' key is held for host $to already: a new key would not be the pool's") if $to_key;
        push @checks, "to $to records no pool and holds no '$KEY' key";
    }
    else {
        _refuse('to-has-pool', "host $to records pool $to_pool, not $pool") if _has($to_pool) && $to_pool ne $pool;
        _refuse('to-has-key', "host $to holds an '$KEY' key that is not the key of $from") if $to_key && !$ks->same_key($from, $to, $KEY);
        push @checks, "to $to is in the state of a $mode of this adopt: its pool and key, where it has them, are the pool's";
    }
    my $machine = $self->_same_machine($from, $to);
    push @checks, @{ $machine->{evidence} };

    my $paired = $self->_get($to, 'ctrl_exec_paired_at');
    _refuse('to-not-paired', "host $to is not paired (no ctrl_exec_paired_at): its agent cannot be asked to import the pool") unless _has($paired);
    _refuse('to-agent-silent', "the agent of $to does not answer") unless $self->_ping($to);
    push @checks, "to $to is paired and its agent answers";
    my $answers = $self->_ping($from);
    _refuse('from-pool-active', "host $from has storage_state '$state' and its agent answers: its pool may be imported there; run hps-storage $from down and stop that host's use of the disks first")
        if $state ne 'down' && $answers;
    push @checks, $state eq 'down'
        ? "from $from has storage_state down" . ($answers ? ' (its agent answers: down does not export the pool; the disks must be the VM\'s only)' : '')
        : "from $from has storage_state $state and its agent does not answer";
    return { from => $from, to => $to, pool => $pool, mode => $mode, progress => $progress, direction => $machine->{direction},
        evidence => $machine->{evidence}, checks => \@checks, from_state => $state };
}

#--- what moves --------------------------------------------------------------------------------

sub _ip_int ($ip) { return unpack('N', pack('C4', split /\./, $ip)) }

sub _in_subnet ($ip, $cidr) {
    return 0 unless defined $ip && $ip =~ /\A[0-9]+(?:\.[0-9]+){3}\z/ && defined $cidr && $cidr =~ m{\A([0-9.]+)/([0-9]{1,2})\z};
    my ($net, $p) = ($1, $2);
    my $mask = $p == 0 ? 0 : (0xFFFFFFFF << (32 - $p)) & 0xFFFFFFFF;
    return (_ip_int($ip) & $mask) == (_ip_int($net) & $mask) ? 1 : 0;
}

# The portal of an export on the new host: on the same storage network as the old portal, at the host's
# address there (HPS::Workload::Tenant::host_storage_address, the function that gives a new disk's
# export its portal); an old portal outside every storage network (the registry address, the default of
# a new export) becomes the new host's registry address.
sub _new_portal ($self, $to, $old) {
    my $reg = $self->{registry};
    my $c = $reg->active_cluster;
    my @vl = sort { $a <=> $b } map { /\Anetwork_storage_vlan([0-9]+)_subnet\z/ ? $1 : () } $reg->cluster_list($c);
    for my $v (@vl) {
        next unless _in_subnet($old, $reg->cluster_get($c, "network_storage_vlan${v}_subnet"));
        require HPS::Workload::Tenant;
        my ($addr, $why) = HPS::Workload::Tenant::host_storage_address($reg, $c, $self->_label($to), $to, 'storage host', $v);
        _refuse('to-no-storage-address', $why) unless defined $addr;
        return $addr;
    }
    my $ip = $self->_get($to, 'IP');
    _refuse('to-no-address', "host $to has no IP in the registry for the export portal $old") unless _has($ip);
    return $ip;
}

sub _exports ($self, $ctx, $from_st) {
    my @old = $from_st->exports;
    my @out = map { { %$_, portal => $self->_new_portal($ctx->{to}, $_->{portal}), portal_was => $_->{portal} } } @old;
    return \@out;
}

# The writes on the records, in order: [mac, key, value]; a value of undef is an unset.
sub _export_records ($ctx) { return [ map { my $e = $_; +{ map { $_ => $e->{$_} } qw(zvol iqn initiator portal) } } @{ $ctx->{exports} } ] }

sub _record_writes ($self, $ctx) {
    my ($from, $to) = @$ctx{qw(from to)};
    my $red = $self->_get_json($from, 'storage_redundancy');
    return (
        [ $to => storage_pool       => $ctx->{pool} ],
        [ $to => storage_redundancy => (ref $red eq 'HASH' ? $red : undef) ],
        [ $to => storage_exports    => (@{ $ctx->{exports} } ? _export_records($ctx) : undef) ],
        [ $to => storage_state      => 'down' ],
    );
}

sub _marker_writes ($ctx) {
    return (
        [ $ctx->{from} => storage_adopted_by   => $ctx->{to} ],
        [ $ctx->{to}   => storage_adopted_from => $ctx->{from} ],
    );
}

sub _show ($v) { return !defined $v ? '(unset)' : ref $v ? $json->encode($v) : $v }

#--- what the adopt leaves stale (listed, not changed) ------------------------------------------

sub _walk ($node, $path, $cb) {
    if (ref $node eq 'HASH') {
        $cb->($node, $path);
        _walk($node->{$_}, "$path/$_", $cb) for sort keys %$node;
    }
    elsif (ref $node eq 'ARRAY') {
        my $i = 0;
        _walk($_, "$path/" . $i++, $cb) for @$node;
    }
    return;
}

# Every workload record, kept-disk record and stored definition whose legs name $from (by name, FQDN
# or any of its MACs), or name one of its exports by IQN or portal, as stored; and each export with the
# portal it will have. `stale` names what no longer holds after the adopt.
sub _affected ($self, $ctx) {
    my $reg = $self->{registry};
    my ($from, $to) = @$ctx{qw(from to)};
    my $c = $reg->active_cluster;
    my %mac = map { $_ => 1 } $reg->host_macs($from);
    my $short = HPS::Registry::short_name($self->_get($from, 'HOSTNAME') // '');
    my $from_ip = $self->_get($from, 'IP');
    my (%iqn, %portal);
    for my $e (@{ $ctx->{exports} }) { $iqn{ $e->{iqn} } = 1; $portal{ $e->{portal_was} } = $e->{portal} }
    $portal{$from_ip} = $self->_get($to, 'IP') if _has($from_ip) && !exists $portal{$from_ip} && _has($self->_get($to, 'IP'));
    my $is_from = sub ($ref) {
        return 0 unless defined $ref && !ref $ref;
        my $m = eval { HPS::Registry::normalise_mac($ref) };
        return 1 if defined $m && $mac{$m};
        return length $short && HPS::Registry::short_name($ref) eq $short ? 1 : 0;
    };
    my @found;
    my $scan = sub ($record, $doc) {
        _walk($doc, '', sub ($n, $path) {
            my $by_host    = $is_from->($n->{host});
            my $by_compute = $is_from->($n->{compute_host});
            my $by_export  = !$by_host && ((defined $n->{iqn} && !ref $n->{iqn} && $iqn{ $n->{iqn} })
                || (defined $n->{iqn} && defined $n->{portal} && !ref $n->{portal} && exists $portal{ $n->{portal} }));
            return unless $by_host || $by_compute || $by_export;
            my %e = (record => $record, path => length $path ? $path : '/');
            for my $k (qw(host compute_host pool dataset iqn portal)) { $e{$k} = $n->{$k} if defined $n->{$k} && !ref $n->{$k} }
            my @stale;
            push @stale, 'host' if $by_host;
            push @stale, 'compute_host' if $by_compute;
            push @stale, 'portal' if defined $e{portal} && exists $portal{ $e{portal} } && $portal{ $e{portal} } ne $e{portal};
            push @stale, 'iqn-names-the-old-host' if length $short && defined $e{iqn} && $e{iqn} =~ /:\Q$short\E:/;
            $e{stale} = \@stale;
            push @found, \%e;
        });
    };
    for my $key (sort grep { /\Aworkload(?:kept)?_[a-z][a-z0-9-]*\z/ && !/_destroyed\z/ } $reg->cluster_list($c)) {
        my $doc = eval { $reg->cluster_get_json($c, $key) };
        $scan->("cluster key $key", $doc) if ref $doc;
    }
    my $dir = eval { $reg->workload_dir($c) };
    if (defined $dir && -d $dir && opendir(my $dh, $dir)) {
        for my $f (sort grep { /\A[a-z][a-z0-9-]*\.json\z/ } readdir $dh) {
            open(my $fh, '<', "$dir/$f") or next;
            local $/;
            my $text = <$fh>;
            close $fh;
            my $doc = eval { JSON::PP->new->decode($text) };
            $scan->("definition workloads/$f", $doc) if ref $doc;
        }
        closedir $dh;
    }
    my @exports = map { {
        zvol => $_->{zvol}, iqn => $_->{iqn}, initiator => $_->{initiator}, portal_was => $_->{portal_was}, portal_now => $_->{portal},
        stale => [ ($_->{portal_was} ne $_->{portal} ? 'portal' : ()),
                   (length $short && $_->{initiator} =~ /:\Q$short\E:/ ? 'initiator-names-the-old-host' : ()) ],
    } } @{ $ctx->{exports} };
    return { legs => \@found, exports => \@exports,
        note => 'listed, not changed: adopt-pool renames no host, rewrites no workload leg or IQN and re-points no mirror leg of another host' };
}

#--- the plan ----------------------------------------------------------------------------------

sub _up_plan ($ctx) {
    my $pool = $ctx->{pool};
    my @s = ( { script => 'storage-pool-import', args => [$pool] },
        { script => 'dataset-unlock', args => ["$pool/enc"], input => '{"key_hex":"<redacted: 64 hex, from the keysafe>"}' } );
    push @s, { script => 'iscsi-export', args => [ $_->{zvol}, '--iqn', $_->{iqn}, '--initiator', $_->{initiator}, '--portal', $_->{portal} ] } for @{ $ctx->{exports} };
    return \@s;
}

sub _plan ($self, $ctx, $apply) {
    my ($from, $to) = @$ctx{qw(from to)};
    my @steps = ("node $to: $SCRIPT $ctx->{pool} --force-foreign (the only forced import; it tries the plain import first)");
    push @steps, $self->{keysafe}->same_key($from, $to, $KEY)
        ? "keysafe: host $to holds the '$KEY' key of $from already: nothing to copy"
        : "keysafe: copy the '$KEY' key of host $from to host $to (the key is not shown or passed anywhere)";
    for my $w ($self->_record_writes($ctx)) {
        my ($mac, $k, $v) = @$w;
        my $cur = $k eq 'storage_pool' || $k eq 'storage_state' ? $self->_get($mac, $k) : $self->_get_json($mac, $k);
        push @steps, "registry $mac: $k " . (_same($cur, $v) ? 'is ' : '= ') . _show($v) . (_same($cur, $v) ? ' already' : '');
    }
    for my $w (_marker_writes($ctx)) {
        push @steps, "registry $w->[0]: $w->[1] = $w->[2]" . (($self->_get($w->[0], $w->[1]) // '') eq $w->[2] ? ' (set already)' : '');
    }
    push @steps, "event: one HPS-EVENT line (kind storage, state done)";
    push @steps, "then the ordinary up of $to: " . join('; ', map { join(' ', $_->{script}, @{ $_->{args} }) } @{ _up_plan($ctx) });
    return { op => 'adopt-pool', dry_run => $apply ? 0 : 1, from => $from, to => $to, from_name => $self->_label($from), to_name => $self->_label($to),
        pool => $ctx->{pool}, mode => $ctx->{mode}, direction => $ctx->{direction}, evidence => $ctx->{evidence}, checks => $ctx->{checks},
        node_calls => [ { script => $SCRIPT, args => [ $ctx->{pool}, '--force-foreign' ] }, @{ _up_plan($ctx) } ],
        steps => \@steps, exports => $ctx->{exports}, affected => $self->_affected($ctx) };
}

#--- adopt -------------------------------------------------------------------------------------

# adopt(from => HOST, to => HOST, apply => 0|1): the plan (hash, dry_run => 1) or, with apply, the plan
# as it was carried out plus the result of up.
sub adopt ($self, %a) {
    my $from_st = $self->_st($a{from});
    my $to_st   = $self->_st($a{to});
    my ($from, $to) = ($from_st->mac, $to_st->mac);
    my $ctx = $self->_check($from, $to, $from_st, $to_st);
    $ctx->{exports} = $self->_exports($ctx, $from_st);
    my $plan = $self->_plan($ctx, $a{apply} ? 1 : 0);
    return $plan unless $a{apply};
    return $self->_apply($ctx, $plan, $to_st);
}

sub _set_if ($self, $mac, $key, $value) {
    my $reg = $self->{registry};
    my $cur = ($key eq 'storage_pool' || $key eq 'storage_state' || $key =~ /\Astorage_adopted_/) ? $self->_get($mac, $key) : $self->_get_json($mac, $key);
    return 0 if _same($cur, $value);
    if (defined $value) { $reg->host_set($mac, $key, $value) }
    elsif ($reg->host_exists($mac, $key)) { $reg->host_unset($mac, $key) }
    return 1;
}

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub _apply ($self, $ctx, $plan, $to_st) {
    my ($from, $to, $pool) = @$ctx{qw(from to pool)};
    my $reg = $self->{registry};
    my $prev_last = $self->_get_json($to, 'storage_last');
    my $journal = sub ($extra = {}) { $reg->host_set($to, 'storage_last', { op => 'adopt-pool', ok => 0, at => $self->_stamp, from => $from, script => $SCRIPT, %$extra }) };
    $journal->() unless $ctx->{progress};
    $self->_log('info', "adopt-pool $pool: from $from to $to (mode $ctx->{mode})");

    # 1. the node imports the pool
    my @args = ($pool, '--force-foreign');
    $self->_log('info', "call $SCRIPT @args");
    my $r = $self->{runner}->call(mac => $to, script => $SCRIPT, args => [@args], input => undef);
    $self->_log('info', "$SCRIPT exit $r->{rc}");
    my $imported = 0;
    if ($r->{rc} == 3 && ($r->{stdout} // '') =~ /^POOL-ADOPT \S+ already-imported-here/m) {
        unless ($ctx->{progress} || $ctx->{mode} eq 'finish') {
            if (defined $prev_last) { $reg->host_set($to, 'storage_last', $prev_last) } elsif ($reg->host_exists($to, 'storage_last')) { $reg->host_unset($to, 'storage_last') }
            _refuse('to-pool-imported', "pool $pool is imported on $to already, and not by an adopt of this pool that stopped part way: nothing was changed");
        }
        $self->_log('info', "pool $pool is imported on $to already (an earlier run of this adopt): the import step is done");
        $imported = 1;
    }
    elsif ($r->{rc} != 0) {
        $journal->({ rc => $r->{rc} + 0 });
        my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
        my ($words) = ($r->{stdout} // '') =~ /^(POOL-ADOPT .*)$/m;
        _fail($r->{rc} == 3 ? 'refused' : 'failed', "adopt-pool: step 1 $SCRIPT exited $r->{rc}" . (defined $words ? " ($words)" : '') . (length $last ? ": $last" : ''));
    }

    # 2. the key, then 3. the record of the pool, then 4. the markers, then 5. the event
    my $copy = $self->{keysafe}->copy_key($from, $to, $KEY);
    $self->_log('info', "adopt-pool $pool: keysafe key $copy ($from to $to)");
    for my $w ($self->_record_writes($ctx), _marker_writes($ctx)) {
        my ($mac, $k, $v) = @$w;
        $self->_log('info', "adopt-pool $pool: $mac $k " . ($self->_set_if($mac, $k, $v) ? 'written' : 'already so'));
    }
    HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'storage', subject => $self->_label($to), state => 'done',
        text => "adopt-pool pool $pool of host $plan->{from_name} ($from) taken over by $plan->{to_name} ($to), $ctx->{direction}, mode $ctx->{mode}");

    # 6. the ordinary up
    my $up = $to_st->run('up');
    return { %$plan, dry_run => 0, applied => 1, node_stdout => $r->{stdout}, key => $copy, imported_before => $imported, up => $up };
}

1;

__END__

=head1 NAME

HPS::Storage::Adopt - the cluster VM of a disk host takes over the pool of its bare machine

=head1 SYNOPSIS

  my $r = HPS::Storage::Adopt->new(registry => $reg, keysafe => $ks, runner => $run, logger => $log)
      ->adopt(from => 'old-host', to => 'cluster-vm', apply => 0);

=cut
