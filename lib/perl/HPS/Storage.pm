package HPS::Storage;
# IPS-side driver of a node's storage role. Every node action is a ctrl-exec
# script (node-manager/nixos-26/scripts/); this module decides which scripts to
# call, in which order, with which arguments and which stdin document, and
# records what happened in the host registry.
#
# plan($op) returns the calls as a list of hashes with the input document
# REDACTED (no key). run($op) sends the real
# documents through a runner object (see HPS::Storage::Runner::HpsRun).
#
# Key material is read from HPS::Keysafe only inside the closure that builds
# the document for the one call that needs it, and appears in no plan, log
# line, registry value or error message.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP;
use POSIX qw(strftime);
use HPS::Registry;
use HPS::Keysafe;
use HPS::Event ();
use HPS::Issues ();
use HPS::Storage::Consumers ();

my $POOL_RE = qr/^[a-z][a-z0-9_.-]*$/;
my $ZVOL_RE = qr{^[A-Za-z0-9][A-Za-z0-9_.:/-]*$};
my $IQN_RE  = qr/^iqn\.[A-Za-z0-9._:-]+$/;
# LIO (rtslib-fb utils.py) refuses an IQN without a second dot after the date:
# re.match(r"iqn\.[0-9]{4}-[0-1][0-9]\..*\..*"). Checked here so the refusal is early.
my $LIO_IQN_RE = qr/^iqn\.[0-9]{4}-[0-1][0-9]\..*\..*/;
my $ADDR_RE = qr/^[0-9A-Fa-f:.]+$/;
my $DS_RE   = qr{^([a-z][a-z0-9_.-]*)/enc/(?:vm/)?([A-Za-z0-9_-]+)$};    # <pool>/enc/<name> or <pool>/enc/vm/<name>
my $DS_ENC_RE = qr{^([a-z][a-z0-9_.-]*)/enc(?:/(?:vm/)?[A-Za-z0-9_-]+)?$};    # those, or <pool>/enc itself
my $SIZE_RE = qr/^[1-9][0-9]*[KMGT]$/;
# The write properties zfs-set may change, and the cluster keys that give new
# zvols (and <pool>/enc at create) their value. The first value is ZFS's own
# default: a key at it passes nothing, so the dataset inherits.
my %ZFS_PROP = (sync => [qw(standard always disabled)], logbias => [qw(latency throughput)]);
my %ZVOL_KEY = (sync => 'storage_zvol_sync', logbias => 'storage_zvol_logbias');
my %ZVOL_KEY_VALUES = (storage_zvol_sync => [qw(standard disabled)], storage_zvol_logbias => [qw(latency throughput)]);
# A pool disk: a /dev/disk/by-id name, with or without that directory.
my $DISK_RE = qr{^(?:/dev/disk/by-id/)?[A-Za-z0-9][A-Za-z0-9_.:+-]*$};
# A leaf vdev as zpool status names it: a by-id name without the directory.
my $VDEV_RE = qr{^[A-Za-z0-9][A-Za-z0-9_.:+-]{0,127}$};
my $KEY     = 'enc';    # the keysafe name of <pool>/enc's key
# The I/O figures a measurement records (docs/REGISTRY-KEYS.md).
our @IO_KEYS = qw(storage_read_mbps storage_write_mbps storage_fsync_ms storage_fsync_max_ms storage_pool_write_mbps storage_pool_write_method storage_measured_at);

my %OPS = (
    'up' => '_steps_up', 'down' => '_steps_down', 'create' => '_steps_create',
    'destroy' => '_steps_destroy', 'trim-check' => '_steps_trim', 'status' => '_steps_status',
    'zvol-create' => '_steps_zvol_create', 'zvol-destroy' => '_steps_zvol_destroy', 'zvol-grow' => '_steps_zvol_grow',
    'zvol-list' => '_steps_zvol_list', 'export' => '_steps_export', 'unexport' => '_steps_unexport', 'revoke' => '_steps_revoke',
    'vdev-online' => '_steps_vdev_online', 'zfs-set' => '_steps_zfs_set', 'measure' => '_steps_measure',
    'pool-detach' => '_steps_pool_detach', 'pool-attach' => '_steps_pool_attach',
    'controller-show' => '_steps_controller_show', 'controller-release' => '_steps_controller_release', 'controller-help' => '_steps_controller_help',
);
# The issue kind that stands while a pool that was a mirror runs on one disk (hps-issue-rules.conf).
my $NOREDUNDANCY_KIND = 'pool-no-redundancy';

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub ops { my @sorted = sort keys %OPS; return @sorted }

# new(host => MAC|HOSTNAME, pool => NAME, allow_any_pool_name => 0|1,
#     registry => $reg, keysafe => $ks, runner => $obj,
#     logger => sub ($level, $msg), now => sub, sleep => sub ($s), wait => SECONDS)
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    my $ks  = $opt{keysafe}  // HPS::Keysafe->new(registry => $reg);
    my $self = bless {
        registry => $reg, keysafe => $ks,
        runner   => $opt{runner} // HPS::Storage::Runner::HpsRun->new,
        logger   => $opt{logger} // \&_default_logger,
        now      => $opt{now} // sub { time },
        sleep    => $opt{sleep} // sub ($s) { sleep $s },
        wait     => $opt{wait} // 0,
        pool_arg => $opt{pool},
        any_pool => $opt{allow_any_pool_name} ? 1 : 0,
        vendor   => $opt{vendor},
        ips_url  => $opt{ips_url},
    }, $class;
    $self->{mac} = $self->_resolve_host($opt{host});
    return $self;
}

sub mac ($self)  { return $self->{mac} }

# A MAC in any format, else a registry HOSTNAME (whole value or first label).
sub _resolve_host ($self, $host) {
    _fail('usage', 'a host (MAC or HOSTNAME) is required') unless defined $host && length $host;
    my $reg = $self->{registry};
    my $mac = eval { $reg->resolve_mac($host) };
    if (defined $mac) {
        _fail('notfound', "No such host: $host") unless $reg->host_exists($mac);
        return $mac;
    }
    for my $m ($reg->host_list_all) {
        my $name = $reg->host_exists($m, 'HOSTNAME') ? $reg->host_get($m, 'HOSTNAME') : undef;
        next unless defined $name;
        (my $first = $name) =~ s/\..*//;
        return $m if $name eq $host || $first eq $host;
    }
    _fail('notfound', "No host in the registry matches: $host");
}

#--- logging -----------------------------------------------------------------------

sub _default_logger ($level, $msg) {
    print STDERR "hps-storage: $msg\n";
    return if $ENV{HPS_STORAGE_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-storage: $msg");
    };
    return;
}

sub _log ($self, $level, $msg) { $self->{logger}->($level, $msg); return }

#--- registry helpers --------------------------------------------------------------

sub _stamp ($self) { return strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($self->{now}->())) }

sub _get ($self, $key) {
    my $reg = $self->{registry};
    return $reg->host_exists($self->{mac}, $key) ? $reg->host_get($self->{mac}, $key) : undef;
}

sub _set ($self, $key, $value) { $self->{registry}->host_set($self->{mac}, $key, $value); return }

sub _unset ($self, $key) {
    my $reg = $self->{registry};
    $reg->host_unset($self->{mac}, $key) if $reg->host_exists($self->{mac}, $key);
    return;
}

sub _record ($self, $op, $ok, $script, $rc, %extra) {
    $self->_set('storage_last', { op => $op, ok => $ok ? 1 : 0, at => $self->_stamp,
        (defined $script ? (script => $script) : ()), (defined $rc ? (rc => $rc + 0) : ()), %extra });
    return;
}

#--- pool and exports --------------------------------------------------------------

# The pool a host's storage role uses: --pool, else the pool HPS created there,
# else the active cluster (the pool is named after the cluster).
sub pool ($self, %a) {
    my $pool = $a{pool} // $self->{pool_arg} // $self->_dataset_pool($a{dataset}) // $self->_get('storage_pool')
        // eval { $self->{registry}->active_cluster };
    _fail('failed', 'No pool name and no active cluster') unless defined $pool;
    _fail('usage', "pool name '$pool' must match $POOL_RE") unless $pool =~ $POOL_RE;
    return $pool;
}

# The pool part of a <pool>/enc[/[vm/]<name>] dataset, else undef.
sub _dataset_pool ($self, $dataset) {
    return unless defined $dataset && $dataset =~ $DS_ENC_RE;
    return $1;
}

# The cluster's write policy for new zvols as node-script arguments
# (--sync V, --logbias V), only for a key that is set and not the ZFS default.
# A key with a value outside its enum is refused: it is never silently ignored.
sub _zvol_policy ($self) {
    my $reg = $self->{registry};
    my $c = eval { $reg->active_cluster };
    return () unless defined $c;
    my @args;
    for my $prop (sort keys %ZVOL_KEY) {
        my $key = $ZVOL_KEY{$prop};
        next unless $reg->cluster_exists($c, $key);
        my $v = $reg->cluster_get($c, $key);
        next if !defined $v || $v eq '';
        my @ok = @{ $ZVOL_KEY_VALUES{$key} };
        _fail('refused', "cluster key $key is '$v'; it must be one of " . join(', ', @ok)) unless grep { $_ eq $v } @ok;
        push @args, "--$prop", $v unless $v eq $ok[0];
    }
    return @args;
}

# The dataset argument of the zvol ops: <pool>/enc/<name> or <pool>/enc/vm/<name>.
sub _dataset ($self, %a) {
    my $ds = $a{dataset};
    _fail('usage', 'a dataset <pool>/enc/[vm/]<name> is required') unless defined $ds && length $ds;
    _fail('usage', "dataset '$ds' must be <pool>/enc/<name> or <pool>/enc/vm/<name>") unless $ds =~ $DS_RE;
    return $ds;
}

# The ruling: a pool is named after the active cluster.
sub _check_cluster_name ($self, $pool) {
    return if $self->{any_pool};
    my $cluster = $self->{registry}->active_cluster;
    _fail('refused', "pool '$pool' is not the active cluster name '$cluster' (use --allow-any-pool-name to override)")
        unless $pool eq $cluster;
    return;
}

# storage_exports: a JSON list of {zvol, iqn, initiator, portal}.
sub exports ($self) {
    my $reg = $self->{registry};
    return () unless $reg->host_exists($self->{mac}, 'storage_exports');
    my $list = $reg->host_get_json($self->{mac}, 'storage_exports');
    _fail('malformed', 'storage_exports is not a list') unless ref $list eq 'ARRAY';
    my @out;
    for my $e (@$list) {
        _fail('malformed', 'storage_exports entries must be objects') unless ref $e eq 'HASH';
        for my $f (qw(zvol iqn initiator portal)) {
            _fail('malformed', "storage_exports entry has no $f") unless defined $e->{$f} && !ref $e->{$f};
        }
        _fail('malformed', 'storage_exports: bad zvol')      unless $e->{zvol} =~ $ZVOL_RE;
        _fail('malformed', 'storage_exports: bad iqn')       unless $e->{iqn} =~ $IQN_RE;
        _fail('malformed', 'storage_exports: bad initiator') unless $e->{initiator} =~ $IQN_RE;
        _fail('malformed', 'storage_exports: bad portal')    unless $e->{portal} =~ $ADDR_RE;
        push @out, { map { $_ => "$e->{$_}" } qw(zvol iqn initiator portal) };
    }
    return @out;
}

#--- create arguments ------------------------------------------------------------

# The disks of a new pool, by-id names without the directory: one (a plain
# single-vdev pool, the normal SCH shape: the mirror runs across storage
# hosts, one md leg per SCH) or two to four (one mirror of them all; a
# three-way mirror survives two disk losses), each a by-id name, none twice.
# The node checks them again.
sub _create_disks ($self, $disks) {
    $disks //= [];
    _fail('usage', 'disks must be a list') unless ref $disks eq 'ARRAY';
    _fail('usage', 'create needs one to four --disk BY-ID (one disk: a single-vdev pool, the mirror is across storage hosts; two to four: one mirror of them all)')
        unless @$disks >= 1 && @$disks <= 4;
    my (%seen, @out);
    for my $d (@$disks) {
        _fail('usage', "disk '" . ($d // '') . "' is not a /dev/disk/by-id name")
            unless defined $d && !ref $d && $d =~ $DISK_RE;
        (my $name = $d) =~ s{^/dev/disk/by-id/}{};
        _fail('usage', "disk listed twice: $name") if $seen{$name}++;
        push @out, $name;
    }
    return \@out;
}

# A pool goes on an assigned host only (not one still unassigned or HELD).
# A base host (TYPE BASE) holds no pool and is never asked for one.
sub _check_not_base ($self) {
    my $type = $self->_get('TYPE') // '';
    $type =~ s/\s+//g;
    _fail('refused', "host $self->{mac} is a base host (TYPE BASE): it holds no pool and is never given one")
        if grep { $_ eq 'BASE' } split /,/, $type;
    return;
}

sub _check_assigned ($self) {
    my $state = $self->_get('STATE');
    _fail('refused', "host $self->{mac} is not assigned (STATE is '" . ($state // '') . "'); run hps-onboard assign first")
        if !defined $state || $state eq '' || $state eq 'HELD';
    return;
}

#--- the steps -----------------------------------------------------------------------

# A step: {script, args, input_desc (redacted hash or undef), input (code
# building the real document text, or undef), after (code run on success)}.
sub _step ($script, $args, %x) { return { script => $script, args => $args, %x } }

sub _json ($data) { return JSON::PP->new->utf8->canonical->encode($data) }

sub _key_hex ($self) { return unpack('H*', $self->{keysafe}->get_or_create_key($self->{mac}, $KEY)) }

sub _up_steps ($self, $pool) {
    my @s = (
        _step('storage-pool-import', [$pool]),
        _step('dataset-unlock', ["$pool/enc"],
            input_desc => { key_hex => '<redacted: 64 hex, from the keysafe>' },
            input => sub { _json({ key_hex => $self->_key_hex }) }),
    );
    for my $e ($self->exports) {
        push @s, _step('iscsi-export', [ $e->{zvol}, '--iqn', $e->{iqn}, '--initiator', $e->{initiator}, '--portal', $e->{portal} ]);
    }
    return @s;
}

sub _steps_up ($self, %a) {
    my $pool = $self->pool(%a);
    _fail('notfound', "pool not created by HPS: no '$KEY' key held for host $self->{mac}")
        unless $self->{keysafe}->has_key($self->{mac}, $KEY);
    return $self->_up_steps($pool);
}

sub _steps_down ($self, %a) {
    $self->pool(%a);
    return map { _step('iscsi-unexport', [ $_->{iqn} ]) } $self->exports;
}

sub _steps_create ($self, %a) {
    my $pool = $self->pool(%a);
    $self->_check_cluster_name($pool);
    $self->_check_assigned;
    $self->_check_not_base;
    my $disks = $self->_create_disks($a{disks});
    my $wipe = $a{wipe} // 0;
    _fail('usage', 'wipe must be 0 or 1') unless !ref $wipe && $wipe =~ /^[01]\z/;
    my @policy = $self->_zvol_policy;
    my $measure = $a{measure} // 0;    # the CLI asks for it (hps-storage create: on unless --no-measure)
    _fail('usage', 'measure must be 0 or 1') unless !ref $measure && $measure =~ /^[01]\z/;
    return (
        _step('storage-pool-create', [ $pool, (map { ('--disk', $_) } @$disks), ($wipe ? ('--wipe') : ()), ($measure ? ('--measure') : ()), @policy ],
            input_desc => { key_hex => '<redacted: 64 hex, generated by the keysafe if absent>' },
            input => sub { _json({ key_hex => $self->_key_hex }) },
            after => sub ($r) {
                $self->_set('storage_pool', $pool);
                $self->_set('storage_created_at', $self->_stamp);
                $self->_record_io($r->{stdout}, 'create');
            }),
        $self->_up_steps($pool),
        ($measure ? $self->_measure_step($pool, 'create') : ()),
    );
}

sub _steps_destroy ($self, %a) {
    my $pool = $self->pool(%a);
    $self->_check_cluster_name($pool);
    return _step('storage-pool-destroy', [$pool]);
}

#--- one disk out of a mirrored pool, and back

# The disk of pool-detach and pool-attach: a /dev/disk/by-id name, with or without the directory, as the
# node script checks it. The name is part of what the operator states (host, pool, action and disk).
sub _one_disk ($self, $disk) {
    _fail('usage', 'a disk (its /dev/disk/by-id name) is required') unless defined $disk && !ref $disk && length $disk;
    (my $name = $disk) =~ s{^/dev/disk/by-id/}{};
    _fail('usage', "disk '$disk' is not a /dev/disk/by-id name")
        unless $name =~ $VDEV_RE && $name !~ /\.\./;
    return $name;
}

# The pool must be the one HPS recorded on this host (storage_pool, set by create): a pool nobody
# recorded here is not touched by these two verbs. The node checks the pool again.
sub _check_recorded_pool ($self, $pool) {
    my $rec = $self->_get('storage_pool');
    _fail('refused', "host $self->{mac} does not record pool '$pool' (storage_pool is '" . ($rec // '') . "'): only a pool HPS made here is detached or attached")
        unless defined $rec && $rec eq $pool;
    return;
}

# The note that a pool that was a mirror runs on one disk (host key storage_redundancy), or undef.
sub redundancy ($self) {
    my $reg = $self->{registry};
    return unless $reg->host_exists($self->{mac}, 'storage_redundancy');
    my $r = eval { $reg->host_get_json($self->{mac}, 'storage_redundancy') };
    return ref $r eq 'HASH' ? $r : undef;
}

# pool-detach POOL DISK: storage-pool-detach on the node (it takes one disk out of a two-disk mirror
# and does nothing else). The host record then says the pool has no redundancy, who detached the
# disk and when, and an issue of severity warning stays open until the pool is destroyed or
# attached to again. Refused here when the host does not record the pool, or already records that
# the pool runs on one disk. The node checks the pool and the disk again.
sub _steps_pool_detach ($self, %a) {
    my $pool = $self->pool(%a);
    $self->_check_cluster_name($pool);
    $self->_check_assigned;
    $self->_check_recorded_pool($pool);
    my $disk = $self->_one_disk($a{disk});
    my $r = $self->redundancy;
    _fail('refused', "host $self->{mac} records that pool '$r->{pool}' already runs on one disk (disk $r->{detached} was detached by $r->{by} at $r->{at}): attach a disk first")
        if $r && ($r->{pool} // '') eq $pool;
    return _step('storage-pool-detach', [ $pool, $disk ], after => sub ($res) { $self->_detached($pool, $disk) });
}

# pool-attach POOL DISK [wipe => 1]: storage-pool-attach on the node (it gives a single-disk pool a
# second disk; the disk must be whole, unused and at least as large; --wipe for a disk with a
# signature). It waits for nothing: the resilver runs on.
sub _steps_pool_attach ($self, %a) {
    my $pool = $self->pool(%a);
    $self->_check_cluster_name($pool);
    $self->_check_assigned;
    $self->_check_recorded_pool($pool);
    my $disk = $self->_one_disk($a{disk});
    my $wipe = $a{wipe} // 0;
    _fail('usage', 'wipe must be 0 or 1') unless !ref $wipe && $wipe =~ /^[01]\z/;
    return _step('storage-pool-attach', [ $pool, '--disk', $disk, ($wipe ? ('--wipe') : ()) ],
        after => sub ($res) { $self->_attached($pool, $disk) });
}

sub _issues ($self) {
    return $self->{issues} //= HPS::Issues->new(registry => $self->{registry}, now => $self->{now}, logger => sub ($l, $m) { $self->_log($l, $m) });
}

sub _short_host ($self) { return HPS::Registry::short_name($self->_get('HOSTNAME') // $self->{mac}) }

sub _redundancy_key ($self, $pool) {
    return HPS::Issues::make_key($NOREDUNDANCY_KIND, { host => $self->_short_host, pool => $pool }, qw(host pool));
}

# After a detach that worked: the host record, then the issue. A failure to open the issue is a
# warning in the log; the detach stands.
sub _detached ($self, $pool, $disk) {
    my $by = HPS::Event::acting_user('operator');
    $by = 'operator' unless defined $by && $by =~ /\A[A-Za-z0-9._\@-]{1,64}\z/;
    $self->_set('storage_redundancy', { state => 'none', pool => $pool, detached => $disk, by => $by, at => $self->_stamp });
    $self->_log('warning', "pool $pool of host $self->{mac} runs on one disk: $disk was detached by $by");
    eval {
        $self->_issues->open_issue(kind => $NOREDUNDANCY_KIND, fields => { host => $self->_short_host, pool => $pool },
            key_fields => [qw(host pool)], severity => 'warning', by => 'hps-storage',
            summary => "pool $pool of " . $self->_short_host . " has no redundancy: disk $disk was detached by $by; hps-storage pool-attach gives it a second disk",
            detail => "pool-detach $pool $disk by $by");
        1;
    } or $self->_log('warning', "pool-detach: the no-redundancy issue was not opened: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r));
    return;
}

# After an attach that worked: the pool is a mirror again, so the note goes and the issue is resolved.
sub _attached ($self, $pool, $disk) {
    my $r = $self->redundancy;
    return unless $r && ($r->{pool} // '') eq $pool;
    $self->_unset('storage_redundancy');
    $self->_resolve_redundancy($pool, "pool-attach: disk $disk attached; the pool is a mirror again (resilver running)", 'pool-attach');
    return;
}

sub _resolve_redundancy ($self, $pool, $why, $action) {
    eval {
        $self->_issues->resolve_key($self->_redundancy_key($pool), $why, resolution => { by => 'hps-storage', action => $action, result => $why });
        1;
    } or $self->_log('warning', "$action: the no-redundancy issue was not resolved: " . (ref $@ ? $@->message : $@ =~ s/\s+\z//r));
    return;
}

#--- HPE Smart Array controller (docs/STORAGE-CONTROLLER.md) ------------------------------

# One drive address as ssacli names it ([port:]box:bay, optional port letter); the node checks the
# same shape again.
my $CTRL_DRIVE_RE = qr/\A[0-9]+[A-Za-z]?(?::[0-9]+){1,2}\z/;

# The boot server's copy of HPE's ssacli: {name, url, sha256} from <resources>/vendor/hpe/. A file
# without a .sha256, or whose bytes do not match it, is refused here, before any node is called.
sub _controller_tool ($self) {
    my $vendor = $self->{vendor} // do { require HPS::Vendor; HPS::Vendor->new };
    my $f = eval { $vendor->find('hpe', qr/\Assacli-[0-9][0-9.-]*_amd64\.deb\z/) };
    if (!$f) {
        my $e = $@;
        _fail('refused', ref $e ? $e->message : $e =~ s/\s+\z//r);
    }
    return { name => $f->{name}, sha256 => $f->{sha256}, url => $self->_ips_url . "/vendor/hpe/$f->{name}" };
}

# The boot server's address as the nodes reach it (the cluster key network_dhcp_ip), as a Workload does.
sub _ips_url ($self) {
    return $self->{ips_url} if defined $self->{ips_url};
    my $reg = $self->{registry};
    my $cl = eval { $reg->active_cluster };
    _fail('refused', 'the cluster has no network_dhcp_ip: the boot server address for the vendor tool is unknown')
        unless defined $cl && $reg->cluster_exists($cl, 'network_dhcp_ip');
    return 'http://' . $reg->cluster_get($cl, 'network_dhcp_ip');
}

# controller-show: one node call; ssacli's two reads with serial numbers and WWIDs replaced by "-".
sub _steps_controller_show ($self, %a) {
    my $t = $self->_controller_tool;
    return _step('storage-controller', [ 'show', '--tool-url', $t->{url}, '--tool-sha256', $t->{sha256} ]);
}

# controller-help topic => create|delete|modify|show (none: all four): the tool's own help, read only. Fixed words
# only; the node checks them again.
my @CTRL_HELP_TOPICS = qw(create delete modify show);
sub _steps_controller_help ($self, %a) {
    my $topic = $a{topic};
    _fail('usage', 'controller help --topic is one of ' . join(', ', @CTRL_HELP_TOPICS))
        if defined $topic && !grep { $_ eq $topic } @CTRL_HELP_TOPICS;
    my $t = $self->_controller_tool;
    return _step('storage-controller', [ 'help', '--tool-url', $t->{url}, '--tool-sha256', $t->{sha256}, (defined $topic ? ('--topic', $topic) : ()) ]);
}

# controller-release slot => N, drives => 'A,B', confirm => 'A,B', apply => 0|1: one node call. The two
# drives are named twice and must be the same two; without apply the node prints the commands and
# changes nothing. Every other check (state of the drives, what holds them, what the node boots from)
# is the node's, from what it reads off the controller.
sub _steps_controller_release ($self, %a) {
    my $slot = $a{slot};
    _fail('usage', 'controller release needs --slot N (the controller slot number)') unless defined $slot && $slot =~ /\A[0-9]{1,3}\z/;
    my ($d, $c) = map { $a{$_} } qw(drives confirm);
    _fail('usage', 'controller release needs --drives A,B and --confirm-drives A,B') unless defined $d && defined $c;
    my @d = split /,/, $d, -1;
    my @c = split /,/, $c, -1;
    _fail('refused', 'exactly two drives are named, as --drives A,B') unless @d == 2;
    for my $x (@d, @c) { _fail('refused', "drive '$x' is not an address like 1I:1:1") unless $x =~ $CTRL_DRIVE_RE }
    _fail('refused', 'the two drives are the same drive') if uc $d[0] eq uc $d[1];
    _fail('refused', '--confirm-drives does not name exactly the two drives of --drives')
        unless @c == 2 && join(',', sort map { uc } @d) eq join(',', sort map { uc } @c);
    my $t = $self->_controller_tool;
    $self->_check_assigned;
    my @named = map { uc } @d;
    return _step('storage-controller', [ 'release', '--tool-url', $t->{url}, '--tool-sha256', $t->{sha256},
        '--slot', $slot, '--drives', join(',', @named), '--confirm-drives', join(',', @named), ($a{apply} ? ('--apply') : ()) ],
        after => $a{apply} ? sub ($res) { $self->_log('notice', "controller-release APPLIED on $self->{mac} by " . HPS::Event::acting_user('operator') . ": slot $slot, drives " . join(',', @named)) } : undef);
}

sub _steps_trim ($self, %a) { return _step('storage-trim-check', [ $self->pool(%a) ]) }

# Read-only: pool status, keystatus, zvols, exports. Imports nothing.
sub _steps_status ($self, %a) { return _step('storage-status', [ $self->pool(%a) ]) }

#--- zvols and exports

sub _steps_zvol_create ($self, %a) {
    my $ds = $self->_dataset(%a);
    my $size = $a{size};
    _fail('usage', 'a size like 1G is required (K, M, G or T)') unless defined $size && $size =~ $SIZE_RE;
    my $pool = $self->pool(%a, dataset => undef);    # the host's pool, not the dataset's
    _fail('refused', "dataset '$ds' is not in pool '$pool'") unless $self->_dataset_pool($ds) eq $pool;
    return _step('storage-zvol-create', [ $ds, $size, $self->_zvol_policy ]);
}

# zfs-set DATASET PROP=VALUE...: sync and logbias only, on <pool>/enc or a zvol
# under it in the host's pool (storage-zfs-set refuses the rest again).
sub _steps_zfs_set ($self, %a) {
    my $ds = $a{dataset};
    _fail('usage', 'a dataset <pool>/enc[/[vm/]<name>] is required') unless defined $ds && length $ds;
    _fail('usage', "dataset '$ds' must be <pool>/enc, <pool>/enc/<name> or <pool>/enc/vm/<name>") unless $ds =~ $DS_ENC_RE;
    my $props = $a{props} // [];
    _fail('usage', 'props must be a list of prop=value') unless ref $props eq 'ARRAY';
    _fail('usage', 'at least one of sync=standard|always|disabled, logbias=latency|throughput is required') unless @$props;
    my (%seen, @tokens);
    for my $t (@$props) {
        my ($p, $v) = defined $t && !ref $t ? $t =~ /^([a-z]+)=([a-z]+)\z/ : ();
        _fail('usage', "'" . ($t // '') . "' is not prop=value") unless defined $p;
        _fail('usage', "'$p' is not a property zfs-set changes (sync, logbias)") unless $ZFS_PROP{$p};
        _fail('usage', "$p must be one of " . join(', ', @{ $ZFS_PROP{$p} })) unless grep { $_ eq $v } @{ $ZFS_PROP{$p} };
        _fail('usage', "$p is given twice") if $seen{$p}++;
        push @tokens, "$p=$v";
    }
    my $pool = $self->pool(%a, dataset => undef);
    _fail('refused', "dataset '$ds' is not in pool '$pool'") unless $self->_dataset_pool($ds) eq $pool;
    return _step('storage-zfs-set', [ $ds, @tokens ]);
}

# Grow only: storage-zvol-grow refuses a shrink, an unknown dataset or a
# non-zvol on the node. The dataset must be in the host's pool, as for create.
sub _steps_zvol_grow ($self, %a) {
    my $ds = $self->_dataset(%a);
    my $size = $a{size};
    _fail('usage', 'a new size like 64G is required (K, M, G or T)') unless defined $size && $size =~ $SIZE_RE;
    my $pool = $self->pool(%a, dataset => undef);
    _fail('refused', "dataset '$ds' is not in pool '$pool'") unless $self->_dataset_pool($ds) eq $pool;
    return _step('storage-zvol-grow', [ $ds, $size ]);
}

sub _steps_zvol_destroy ($self, %a) {
    my $ds = $self->_dataset(%a);
    $self->_check_cluster_name(scalar $self->_dataset_pool($ds));
    for my $e (grep { $_->{zvol} eq $ds } $self->exports) {
        _fail('refused', "zvol '$ds' is exported (iqn $e->{iqn}); run unexport first");
    }
    return _step('storage-zvol-destroy', [$ds]);
}

sub _steps_zvol_list ($self, %a) { return _step('storage-zvol-list', [ $self->pool(%a) ]) }

# The export is recorded (an entry of the same iqn replaced) once the node did it.
sub _steps_export ($self, %a) {
    my $ds = $self->_dataset(%a);
    my ($iqn, $init) = ($a{iqn}, $a{initiator});
    _fail('usage', '--iqn must be an iqn name') unless defined $iqn && $iqn =~ $IQN_RE;
    _fail('usage', '--initiator must be an iqn name') unless defined $init && $init =~ $IQN_RE;
    _fail('refused', "--iqn '$iqn' would be refused by LIO: an IQN is iqn.YYYY-MM.<authority containing a dot>[:name]") unless $iqn =~ $LIO_IQN_RE;
    _fail('refused', "--initiator '$init' would be refused by LIO: an IQN is iqn.YYYY-MM.<authority containing a dot>[:name]") unless $init =~ $LIO_IQN_RE;
    my $portal = $a{portal} // $self->_get('IP');
    _fail('usage', 'no --portal given and the host has no IP in the registry') unless defined $portal;
    _fail('usage', '--portal must be a specific address') unless $portal =~ $ADDR_RE && $portal ne '0.0.0.0';
    for my $e ($self->exports) {
        _fail('refused', "iqn $iqn already exports $e->{zvol}") if $e->{iqn} eq $iqn && $e->{zvol} ne $ds;
        _fail('refused', "zvol $ds is already exported as $e->{iqn}") if $e->{zvol} eq $ds && $e->{iqn} ne $iqn;
    }
    return _step('iscsi-export', [ $ds, '--iqn', $iqn, '--initiator', $init, '--portal', $portal ],
        after => sub {
            my @keep = grep { $_->{iqn} ne $iqn } $self->exports;
            $self->_set('storage_exports', [ @keep, { zvol => $ds, iqn => $iqn, initiator => $init, portal => $portal } ]);
        });
}

# revoke: remove ONE initiator from a target (iscsi-revoke), the other half of a hand-over: the new initiator was admitted first
# (export), so the target is never left with none. The record keeps naming the last initiator admitted, so revoking the one
# it names is refused: it would leave an export that the registry says belongs to the host that was just removed.
sub _steps_revoke ($self, %a) {
    my ($iqn, $init) = ($a{iqn}, $a{initiator});
    _fail('usage', 'an iqn is required') unless defined $iqn && $iqn =~ $IQN_RE;
    _fail('usage', '--initiator must be an iqn name') unless defined $init && $init =~ $IQN_RE;
    for my $e ($self->exports) {
        _fail('refused', "initiator $init is the one the record of $iqn names: admit the other initiator with export first, then revoke this one")
            if $e->{iqn} eq $iqn && $e->{initiator} eq $init;
    }
    return _step('iscsi-revoke', [ $iqn, '--initiator', $init ]);
}

sub _steps_unexport ($self, %a) {
    my $iqn = $a{iqn};
    _fail('usage', 'an iqn is required') unless defined $iqn && $iqn =~ $IQN_RE;
    return _step('iscsi-unexport', [$iqn], after => sub {
        my @keep = grep { $_->{iqn} ne $iqn } $self->exports;
        if (@keep) { $self->_set('storage_exports', \@keep) } else { $self->_unset('storage_exports') }
    });
}

# A returned disk back into the pool (storage-vdev-online: zpool online and
# clear; never replace). The pool is the host's (or the one named).
sub _steps_vdev_online ($self, %a) {
    my $pool = $self->pool(%a);
    my $vdev = $a{vdev};
    _fail('usage', 'a vdev (its /dev/disk/by-id name, as zpool status shows it) is required') unless defined $vdev && length $vdev;
    $vdev =~ s{^/dev/disk/by-id/}{};
    _fail('usage', "vdev '$vdev' is not a /dev/disk/by-id name") unless $vdev =~ $VDEV_RE && $vdev !~ /\.\./;
    return _step('storage-vdev-online', [ $pool, $vdev ]);
}

# The zvol write test on the pool (storage-io-measure): soft after a create, so a failed
# measurement never fails the create it follows. $from: create or measure.
sub _measure_step ($self, $pool, $from) {
    return _step('storage-io-measure', [$pool], ($from eq 'create' ? (soft => 1) : ()),
        after => sub ($r) { $self->_record_io($r->{stdout}, $from) });
}

# Measure the pool of a host that exists already: the same zvol write test and
# a read test of the pool's disks. Needs the pool imported and unlocked (up).
sub _steps_measure ($self, %a) {
    my $pool = $self->pool(%a);
    $self->_check_assigned;
    return $self->_measure_step($pool, 'measure');
}

my %MEASURE_NUM = (mbps => qr/^[0-9]+\z/, ms => qr/^[0-9]+(?:\.[0-9]+)?\z/);

# _record_io($stdout, $from): the figures of the IODISK, IOREAD and IOPOOL lines
# of storage-pool-create --measure and storage-io-measure, in the host registry
# (docs/REGISTRY-KEYS.md storage_read_mbps ... storage_measured_at). Several
# disks: the lowest speed and the highest latency (the pool is as slow as its
# slowest disk). The raw-disk write and fsync figures of create are kept when a
# later measure runs: the zvol's fsync figure only fills the keys when none is
# held. Lines that do not parse are ignored.
sub _record_io ($self, $stdout, $from) {
    my (@read, @write, @p50, @max, @pool);
    my ($pw, $pp50, $pmax, $method);
    for my $line (split /\n/, ($stdout // '')) {
        my @f = split ' ', $line;
        if (($f[0] // '') eq 'IODISK') {
            next unless @f == 6 && $f[2] =~ $MEASURE_NUM{mbps} && $f[3] =~ $MEASURE_NUM{mbps}
                && $f[4] =~ $MEASURE_NUM{ms} && $f[5] =~ $MEASURE_NUM{ms};
            push @read, $f[2]; push @write, $f[3]; push @p50, $f[4]; push @max, $f[5];
        }
        elsif (($f[0] // '') eq 'IOREAD') {
            push @read, $f[2] if @f == 3 && $f[2] =~ $MEASURE_NUM{mbps};
        }
        elsif (($f[0] // '') eq 'IOPOOL') {
            next unless @f == 5 && $f[2] =~ $MEASURE_NUM{mbps} && $f[3] =~ $MEASURE_NUM{ms} && $f[4] =~ $MEASURE_NUM{ms};
            ($pw, $pp50, $pmax) = @f[ 2, 3, 4 ];
        }
        elsif (($f[0] // '') eq 'IOMETHOD') {
            $method = $f[1] if @f == 2 && $f[1] =~ /^[a-z][a-z0-9-]{0,31}\z/;
        }
    }
    my $min = sub { my ($m) = sort { $a <=> $b } @_; $m };
    my $maxf = sub { my ($m) = sort { $b <=> $a } @_; $m };
    my $any = 0;
    my %set;
    $set{storage_read_mbps} = $min->(@read) if @read;
    if (@write) {
        $set{storage_write_mbps} = $min->(@write);
        $set{storage_fsync_ms} = $maxf->(@p50);
        $set{storage_fsync_max_ms} = $maxf->(@max);
    }
    if (defined $pw) {
        $set{storage_pool_write_mbps} = $pw;
        # a node script that names no method is one from before the flush was added
        $set{storage_pool_write_method} = $method // 'random-direct';
        if (!@write && !$self->{registry}->host_exists($self->{mac}, 'storage_fsync_ms')) {
            $set{storage_fsync_ms} = $pp50;
            $set{storage_fsync_max_ms} = $pmax;
        }
    }
    return 0 unless %set;
    # this run's own figures, for the summary of a measure (the registry also holds figures of other runs)
    $self->{run_io} = { (@read ? (storage_read_mbps => $min->(@read)) : ()),
        (defined $pw ? (storage_pool_write_mbps => $pw, storage_pool_write_method => $set{storage_pool_write_method},
            zvol_fsync_ms => $pp50, zvol_fsync_max_ms => $pmax) : ()) };
    $self->_set($_, $set{$_}) for sort keys %set;
    $self->_set('storage_measured_at', strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($self->{now}->())));
    $self->_log('info', "recorded the I/O figures of host $self->{mac} (" . join(', ', map {"$_=$set{$_}"} sort keys %set) . ')');
    return 1;
}

# The recorded I/O figures as a hash (a key never measured is absent).
sub io_budget ($class_or_self, $registry, $mac) {
    my %b;
    for my $k (@IO_KEYS) {
        $b{$k} = $registry->host_get($mac, $k) if $registry->host_exists($mac, $k);
    }
    return \%b;
}

# What the registry says after a successful op.
sub _post ($self, $op, $pool, $results) {
    if ($op eq 'up' || $op eq 'create') {
        $self->_set('storage_state', 'up');
        $self->_set('storage_up_at', $self->_stamp);
    }
    elsif ($op eq 'down') {
        $self->_set('storage_state', 'down');
        $self->_set('storage_down_at', $self->_stamp);
    }
    elsif ($op eq 'destroy') {
        my $recorded = $self->_get('storage_pool');
        if (!defined $recorded || $recorded eq $pool) {
            $self->_unset($_) for (qw(storage_state storage_up_at storage_down_at storage_pool
                storage_created_at storage_exports storage_redundancy), @IO_KEYS);
        }
        $self->_resolve_redundancy($pool, "pool-destroy: pool $pool destroyed", 'pool-destroy');
    }
    elsif ($op eq 'trim-check') {
        $self->_record_trim($results);
    }
    return;
}

# The verdict is a STDOUT line of storage-trim-check ("TRIM OK" or "TRIM NOT
# REACHING <disk>"), never a stderr trace line. A runner that hands back stdout
# with stderr appended (ced run text mode) would put "+ cmd" lines last, so the
# last line starting with "TRIM " wins; failing that, the last non-empty line.
sub _record_trim ($self, $results) {
    my @lines = grep { length } map { s/\s+\z//r } split /\n/, ($results->[-1]{stdout} // '');
    my ($verdict) = reverse grep { /^TRIM / } @lines;
    $verdict //= @lines ? $lines[-1] : '';
    $self->_set('storage_trim_at', $self->_stamp);
    $self->_set('storage_trim_verdict', $verdict);
    $self->_set('storage_trim_ok', $verdict eq 'TRIM OK' ? 1 : 0);
    return;
}

#--- the consumers of a host that goes down ---------------------------------------------

# consumer_findings(no_consumer_check => 0|1): what `down` finds before it changes anything:
# {consumers, degraded => [lines], refusals => [lines]}, or {bypassed => 1} with the option, or
# {silent => 1} for a host with no exports (nothing is exported, nothing consumes). A failure of
# the check itself is a refusal: unknown is not safe.
sub consumer_findings ($self, %a) {
    my @exports = $self->exports;
    return { silent => 1, consumers => [], degraded => [], refusals => [] } unless @exports;
    return { bypassed => 1, consumers => [], degraded => [], refusals => [] } if $a{no_consumer_check};
    my $f = eval {
        HPS::Storage::Consumers->new(registry => $self->{registry}, runner => $self->{runner}, mac => $self->{mac},
            exports => \@exports, label => $self->_short_host)->check;
    };
    return $f if ref $f eq 'HASH';
    my $e = ref $@ && $@->can('message') ? $@->message : $@;
    $e =~ s/\s+\z//;
    return { consumers => [], degraded => [], refusals => ["the consumers of $self->{mac} could not be looked up: $e"] };
}

# The words of a refusal: each guest, then what to do.
sub consumer_refusal ($self, $f) {
    my $label = $self->_short_host;
    return "down refused for $label: a running guest would lose its last in-sync disk leg, or its state cannot be read; nothing was changed.\n"
        . join('', map { "  $_\n" } @{ $f->{refusals} })
        . "Stop the guest or its compute host first, or bring the other leg back (hps-workload status shows the legs); --no-consumer-check skips this check.";
}

# The line the host record and the log carry for a down that skipped the check, or a refusal.
sub _consumer_event ($self, $f) {
    my $by = HPS::Event::acting_user('operator');
    my ($pri, $state, $text) = $f->{bypassed}
        ? ('notice', 'down', "down of $self->{mac} by $by: --no-consumer-check, running consumers were not looked for")
        : ('warning', 'refused', "down of $self->{mac} by $by refused: " . scalar(@{ $f->{refusals} }) . ' guest finding(s)');
    HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => $pri, kind => 'storage', subject => $self->_short_host, state => $state, text => $text);
    return;
}

#--- plan and run ----------------------------------------------------------------------

sub _steps ($self, $op, %a) {
    my $m = $OPS{ $op // '' } // _fail('usage', 'unknown operation; one of: ' . join(', ', ops()));
    return $self->$m(%a);
}

# The ordered calls, input documents redacted: [{n, script, args, input}].
sub plan ($self, $op, %a) {
    my @steps = $self->_steps($op, %a);
    my $n = 0;
    return [ map {
        $n++;
        { n => $n, script => $_->{script}, args => [ @{ $_->{args} } ],
          input => $_->{input_desc} ? _json($_->{input_desc}) : undef }
    } @steps ];
}

# Before the first call of an operation run with a wait: let the node's agent
# answer a ping (bounded by 30 s and by the wait), so the first call does not
# meet a node whose agent is still restarting with its certificate after
# pairing. On timeout the calls go ahead as before. A runner without ping is
# not asked.
sub _await_agent ($self) {
    return 1 unless $self->{wait} > 0 && $self->{runner}->can('ping');
    my $limit = $self->{wait} < 30 ? $self->{wait} : 30;
    my $deadline = $self->{now}->() + $limit;
    while (1) {
        return 1 if $self->{runner}->ping($self->{mac});
        last if $self->{now}->() >= $deadline;
        $self->{sleep}->(2);
    }
    $self->_log('info', "agent of $self->{mac} did not answer a ping within ${limit}s; calling anyway");
    return 0;
}

# One node call, retried (only when wait > 0) while the agent is not there yet.
sub _call ($self, $st, $retry) {
    my $input = $st->{input} ? $st->{input}->() : undef;
    my $deadline = $self->{now}->() + $self->{wait};
    my $r;
    while (1) {
        $self->_log('info', "call $st->{script} " . join(' ', @{ $st->{args} }));
        $r = $self->{runner}->call(mac => $self->{mac}, script => $st->{script},
            args => [ @{ $st->{args} } ], input => $input);
        $self->_log('info', "$st->{script} exit $r->{rc}");
        last if $r->{rc} == 0 || !$retry || ($r->{rc} != 1 && $r->{rc} != 4);
        last if $self->{now}->() >= $deadline;
        $self->{sleep}->(5);
    }
    return $r;
}

# The registry's storage_last records what was changed: a read, and a release that was only planned, are not that.
sub _records ($op, %a) {
    return 0 if $op eq 'controller-show' || $op eq 'controller-help';
    return $a{apply} ? 1 : 0 if $op eq 'controller-release';
    return 1;
}

# _node_words($op, $result): the node's stdout and the whole of its stderr, after the exit status, as lines of the error.
sub _node_words ($op, $r) {
    my ($out, $err) = map { my $x = $_ // ''; $x =~ s/\s+\z//; $x } @$r{qw(stdout stderr)};
    return '' unless length $out || length $err;
    return ":\n" . (length $out ? "--- node stdout ---\n$out\n" : '') . (length $err ? "--- node stderr ---\n$err" : '');
}

# run($op, %a): executes the plan; dies with HPS::Keysafe::Error on the first
# failing call. Returns {op, mac, pool, ok, steps => [{n, script, args, rc,
# stdout, stderr}]}. With dry_run => 1 it only returns {dry_run => 1, plan}.
sub run ($self, $op, %a) {
    my $pool = $self->pool(%a);
    my $cons = $op eq 'down' ? $self->consumer_findings(%a) : undef;
    if ($a{dry_run}) {
        return { dry_run => 1, op => $op, mac => $self->{mac}, pool => $pool, plan => $self->plan($op, %a),
            ($cons ? (consumers => $cons) : ()) };
    }
    my @steps = eval { $self->_steps($op, %a) };
    if (my $e = $@) {
        $self->_log('warning', "$op refused: " . (ref $e ? $e->message : $e));
        die $e;
    }
    if ($cons && @{ $cons->{refusals} }) {
        my $text = $self->consumer_refusal($cons);
        $self->_consumer_event($cons);
        _fail('refused', $text);
    }
    $self->_consumer_event($cons) if $cons && $cons->{bypassed};
    my @extra = $cons && $cons->{bypassed} ? (consumer_check => 'skipped (--no-consumer-check)') : ();
    my (@results, $n);
    $n = 0;
    $self->_await_agent;
    for my $st (@steps) {
        $n++;
        my $r = $self->_call($st, $n == 1);
        push @results, { n => $n, script => $st->{script}, args => $st->{args}, rc => $r->{rc},
            stdout => $r->{stdout} // '', stderr => $r->{stderr} // '' };
        if ($r->{rc} != 0) {
            if ($st->{soft}) {
                $self->_log('warning', "$op: $st->{script} exited $r->{rc} (not fatal): " . ((grep { length } split /\n/, ($r->{stderr} // ''))[-1] // ''));
                next;
            }
            $self->_record($op, 0, $st->{script}, $r->{rc}, @extra) if _records($op, %a);
            $self->_record_trim(\@results) if $op eq 'trim-check';
            my $last = (grep { length } split /\n/, ($r->{stderr} // ''))[-1] // '';
            my $kind = $r->{rc} == 3 ? 'refused' : 'failed';
            # a controller call fails with what the node printed, not its last line: the tool's own words are the evidence
            # (the node filtered them: no serial number, WWID or identifier)
            _fail($kind, "$op: step $n/" . scalar(@steps) . " $st->{script} exited $r->{rc}" . _node_words($op, $r)) if $op =~ /\Acontroller-/;
            _fail($kind, "$op: step $n/" . scalar(@steps) . " $st->{script} exited $r->{rc}" . (length $last ? ": $last" : ''));
        }
        $st->{after}->($results[-1]) if $st->{after};
    }
    $self->_post($op, $pool, \@results);
    $self->_record($op, 1, undef, 0, @extra) if _records($op, %a);
    return { op => $op, mac => $self->{mac}, pool => $pool, ok => 1, steps => \@results,
        ($cons ? (consumers => $cons) : ()),
        ($op eq 'status' || $op eq 'measure' ? (io => $self->io_budget($self->{registry}, $self->{mac})) : ()),
        (($op eq 'status' || $op eq 'pool-detach') && $self->redundancy ? (redundancy => $self->redundancy) : ()),
        ($op eq 'measure' && $self->{run_io} ? (run_io => $self->{run_io}) : ()) };
}

#--- forget-key --------------------------------------------------------------------------

# Explicit operator action: remove the host's 'enc' key from the keysafe. The
# pool's data cannot be unlocked afterwards. Refused while the registry still
# records a pool unless yes => 1.
sub forget_key ($self, %a) {
    my $has = $self->{keysafe}->has_key($self->{mac}, $KEY);
    my $state = $self->_get('storage_state');
    _fail('refused', "host $self->{mac} still records storage_state '$state'; destroy the pool first or pass --yes to delete the key anyway")
        if defined $state && !$a{yes};
    return { dry_run => 1, forgot => 0, had_key => $has } if $a{dry_run};
    my $gone = $has ? $self->{keysafe}->delete_key($self->{mac}, $KEY) : 0;
    $self->_log('warning', "forget-key host $self->{mac}: " . ($gone ? 'key removed' : 'no key held'));
    return { forgot => $gone, had_key => $has };
}

#=== the default runner =======================================================================

package HPS::Storage::Runner::HpsRun;
# Calls scripts/hps-run.sh --json [--input] <mac> <script> [args], the one runner
# of HPS::Storage and HPS::Workload. Always --json: the ctrl-exec client exits 1
# whenever a script failed, whatever its real status, so only the JSON reply
# (per host: exit, stdout, stderr) says what the script did. Without input
# hps-run.sh runs
#   ctrl-exec-cli run <agent> --script <script> --json -- args
# With input (--input) it runs
#   ctrl-exec-cli run <agent> --script <script> --input - --json -- args
# with the document on the child's stdin: ctrl-exec-cli sends it as the one
# field "input" of POST /run, which an `input = raw` script reads whole from its
# stdin. `ced run` has no input option on 0.14.4. The JSON reply carries the
# node script's exit status, stdout and stderr per host. A reply that is not a run
# result is rc 1 with the reason (and what hps-run.sh wrote on stderr).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);
use JSON::PP;
use FindBin ();
use File::Spec;

sub new ($class, %opt) {
    my $default = File::Spec->catfile($FindBin::RealBin, '..', 'scripts', 'hps-run.sh');
    return bless { hps_run => $opt{hps_run} // $ENV{HPS_RUN_CMD} // $default }, $class;
}

sub _spawn ($self, $input, @cmd) {
    my $err = gensym;
    my $pid = open3(my $in, my $out, $err, @cmd);
    if (defined $input) {
        local $SIG{PIPE} = 'IGNORE';
        print {$in} $input;
    }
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
    return ($rc, $buf{out}, $buf{err});
}

# ping(mac) -> true when the node's agent answers (hps-run.sh --ping).
sub ping ($self, $mac) {
    my ($rc) = eval { $self->_spawn(undef, $self->{hps_run}, '--ping', $mac) };
    return defined $rc && $rc == 0 ? 1 : 0;
}

# call(mac, script, args, input) -> {rc, stdout, stderr}
sub call ($self, %c) {
    my $has_input = defined $c{input};
    my @cmd = ($self->{hps_run}, ($has_input ? ('--input') : ()), '--json', $c{mac}, $c{script}, @{ $c{args} });
    my ($rc, $out, $err) = eval { $self->_spawn($c{input}, @cmd) };
    return { rc => 1, stdout => '', stderr => "cannot run $self->{hps_run}: " . ($@ =~ s/ at .*//sr) } unless defined $rc;
    # The client exits non-zero when the node script fails, but its --json
    # body still carries the script's exit, stdout and stderr: parse it
    # whenever it parses, so a node failure is reported with its own words.
    my $doc = eval { JSON::PP->new->utf8->decode($out) };
    my $res = ref $doc eq 'HASH' && ref $doc->{results} eq 'ARRAY' ? $doc->{results}[0] : undef;
    return { rc => 1, stdout => '', stderr => $err . "the dispatcher reply was not a run result (hps-run exit $rc)\n" } unless ref $res eq 'HASH';
    my $exit = $res->{exit};
    $exit = 1 unless defined $exit && $exit =~ /^\d+$/;
    return { rc => $exit + 0, stdout => $res->{stdout} // '',
             stderr => ($res->{stderr} // '') . (length($res->{error} // '') ? "$res->{error}\n" : '') };    # hps-run's own banner is not the script's
}

1;

__END__

=head1 NAME

HPS::Storage - drive a node's storage role over ctrl-exec

=head1 OPERATIONS

C<up>: C<storage-pool-import POOL>, C<dataset-unlock POOL/enc> (existing key
only; no key means "pool not created by HPS"), C<iscsi-export> for each entry
of the host's C<storage_exports>; sets C<storage_state=up>.
C<down>: C<iscsi-unexport> for each export; C<storage_state=down>; the pool is
never exported. C<create> (disks => [1 to 4 by-id names], wipe => 0|1; an
assigned host only): one C<storage-pool-create POOL --disk ... [--wipe]> call
carrying the pool key on stdin, then C<up>. C<destroy>: one C<storage-pool-destroy>
call; clears the storage_* registry keys; the key stays in the keysafe.
C<create> with one disk makes a single-vdev pool (the normal SCH shape: the
mirror runs across storage hosts); two to four make one mirror of them all.
C<trim-check>, C<status> as named (C<status> is the read-only
C<storage-status>; it imports nothing). C<zvol-create DATASET SIZE>,
C<zvol-destroy DATASET> (refused while the zvol is in C<storage_exports>), C<zvol-grow DATASET SIZE>
(the new size; the node only grows an existing zvol, never shrinks it), C<zvol-list>,
C<export DATASET --iqn --initiator [--portal]> (portal defaults to the host's
registry C<IP>; recorded in C<storage_exports> after the node did it) and
C<unexport IQN> (removes the entry). A zvol is C<POOL/enc/NAME> or, for a guest disk, C<POOL/enc/vm/NAME>
(zvol-create makes the C<POOL/enc/vm> dataset when absent).
C<create> with measure => 1 (the hps-storage default; --no-measure turns it off) adds C<--measure> to C<storage-pool-create> (a raw read, write and fsync test of each disk before the pool exists) and ends with C<storage-io-measure POOL> (a write test on a temporary zvol, not fatal after a create). C<measure> (an assigned host, pool up): the same C<storage-io-measure POOL> call alone, with a read test of the pool's disks; its figures go to the host registry (L</REGISTRY KEYS (per host)>), several disks as the lowest speed and the highest latency.
C<vdev-online VDEV> (pool => POOL): one C<storage-vdev-online POOL VDEV> call: a returned disk (REMOVED, OFFLINE, FAULTED or UNAVAIL, its by-id device present again) is onlined and cleared, never replaced; exit 3 with "not present" while the disk is still away.
C<zfs-set DATASET> (props => ['sync=disabled', 'logbias=throughput']): one
C<storage-zfs-set DATASET PROP=VALUE...> call on C<POOL/enc> or a zvol under it;
only C<sync> (standard, always, disabled) and C<logbias> (latency, throughput).
The cluster keys C<storage_zvol_sync> (standard|disabled) and
C<storage_zvol_logbias> (latency|throughput) are passed to C<storage-zvol-create>
and C<storage-pool-create> as C<--sync V> / C<--logbias V> when set and not the
ZFS default, so a new zvol (and C<POOL/enc> at create) carries the cluster's
write policy; a key outside its enum refuses the op.

C<pool-detach POOL DISK>: one C<storage-pool-detach POOL DISK> call: one disk out of a pool that is one mirror of exactly two
disks, both online, no resilver or scrub, no errors (the node checks all of it; the IPS refuses a pool the host does not record).
It only detaches: no wipe, no label clear. The host record notes C<storage_redundancy>, and an issue C<pool-no-redundancy>
(severity warning, keyed host and pool) stays open until C<pool-attach> or C<destroy>. C<pool-attach POOL DISK [wipe =E<gt> 1]>:
one C<storage-pool-attach POOL --disk DISK [--wipe]> call: a second disk for a single-disk pool (whole, unused, at least as large);
it waits for nothing.

=head1 REGISTRY KEYS (per host)

C<storage_state> (up|down), C<storage_up_at>, C<storage_down_at>,
C<storage_pool>, C<storage_created_at>, C<storage_exports> (list of
C<{zvol,iqn,initiator,portal}>), C<storage_trim_at>, C<storage_trim_verdict>, C<storage_trim_ok> (0|1),
C<storage_redundancy> (C<{state,pool,detached,by,at}>, set by C<pool-detach>, removed by C<pool-attach> and C<destroy>),
C<storage_last> (C<{op,ok,at,script,rc}>). C<storage_read_mbps>, C<storage_write_mbps>, C<storage_fsync_ms>, C<storage_fsync_max_ms>, C<storage_pool_write_mbps>, C<storage_measured_at> (docs/REGISTRY-KEYS.md; cleared by destroy).

=cut
