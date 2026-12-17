package HPS::Onboard;
# Onboarding of held hosts: list, show the stored audit, assign a role, repin.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use POSIX ();
use Time::Local ();
use Cwd ();
use File::Basename ();
use HPS::Registry;
use HPS::Pins;
use HPS::Event ();
use HPS::Starter ();
use HPS::Keysafe ();
use HPS::Labels ();
use HPS::HiddenDrives ();
use HPS::AuditFacts ();
use HPS::Roles ();

package HPS::Onboard::Error {
    # kind: usage (2), refused (3), notfound (4), failed (1)
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

# CNH: container host (CS-3.11). BLD: image builder (docs/BUILDER.md). BSL: the bootstrap layer of a
# disk host (docs/STATE.md), a machine HPS does not boot (registered by hand, hps-onboard add): the boot
# server sends the copy of its state to a paired host of this type.
# BASE: the base, the machine that runs the cluster's own machines (docs/WORKLOADS.md "The base"): it runs guests as a compute host
# does, holds no pool and takes no tenant's machine. It is the host's only role word.
my %TYPES = map { $_ => 1 } qw(SCH TCH DRH CNH BLD BSL BASE);

# Host keys an operator may set through hps-onboard (assign --host-key, set-key):
# name => [value regex, what a value looks like, effect note].
my %HOST_KEYS = (
    boot_bridge => [ qr/^br-[a-z0-9-]{1,12}\z/, 'br-NAME (br- and 1 to 12 of a-z 0-9 -)',
                     'read at boot (hps-net): reboot the node for it to take effect' ],
    boot_console => [ qr/^ttyS[0-3]\z/, 'ttyS0, ttyS1, ttyS2 or ttyS3 (the serial port that carries the console of a netboot)',
                     'read when the IPS issues the boot script: reboot the node for it to take effect' ],
);

sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    return bless { registry => $reg, resources => $opt{resources}, forget_cmd => $opt{forget_cmd},
                   logger => $opt{logger} // \&_default_logger, now => $opt{now} // sub { time } }, $class;
}

# The event lines go to syslog (HPS_ONBOARD_NO_SYSLOG=1 keeps a test quiet).
sub _default_logger ($level, $msg) {
    return if $ENV{HPS_ONBOARD_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-onboard: $msg");
    };
    return;
}

sub registry ($self) { return $self->{registry} }

# Directory of the NixOS pins: <resources>/nixos. Resources default as
# lib/hps-system.sh: HPS_RESOURCES, else ${HPS_BASE:-/srv}/hps-resources.
sub nixos_dir ($self) {
    my $res = $self->{resources} // $ENV{HPS_RESOURCES}
        // (($ENV{HPS_BASE} // '/srv') . '/hps-resources');
    return "$res/nixos";
}

sub _fail ($kind, $msg) { die HPS::Onboard::Error->new($kind, $msg) }

# Hosts whose STATE is HELD, as [{mac, audit_at, ...}], sorted by MAC.
sub list_held ($self) {
    my $reg = $self->{registry};
    my @held;
    for my $mac ($reg->host_list_all) {
        my $state = $reg->host_get($mac, 'STATE');
        next unless defined $state && $state eq 'HELD';
        my $at = $reg->host_get($mac, 'audit_at');
        my $hidden = $self->hidden_count($mac);
        push @held, { mac => $mac, state => $state, audit_at => $at, has_audit => $reg->host_exists($mac, 'audit') ? 1 : 0, hidden_drives => $hidden };
    }
    return @held;
}

# hidden_count($mac): how many drives the host's stored audit says a controller holds and does not present to the OS
# (0 when none or when there is no audit; HPS::HiddenDrives, from the stored list or the kernel messages).
sub hidden_count ($self, $mac) {
    my $reg = $self->{registry};
    return 0 unless $reg->host_exists($mac, 'audit');
    my $a = eval { $reg->host_get_json($mac, 'audit') };
    return 0 unless ref $a eq 'HASH';
    my $n = eval { HPS::HiddenDrives::summary($a)->{count} };
    return defined $n ? $n : 0;
}

# Every host, as [{mac, state, init_ok, init_at}], sorted by MAC. init_ok is
# 'true', 'false' or undef (no init result reported); init_at is the finished_at
# of the last reported init.
sub list_all ($self) {
    my $reg = $self->{registry};
    my @all;
    for my $mac ($reg->host_list_all) {
        my $res = $reg->host_get_json($mac, 'init_result');
        my $ok  = $reg->host_get($mac, 'init_ok');
        push @all, {
            mac     => $mac,
            state   => $reg->host_get($mac, 'STATE'),
            init_ok => $ok,
            init_at => (ref $res eq 'HASH' ? ($res->{finished_at} || $res->{received_at}) : undef),
        };
    }
    return @all;
}

# {mac, identity => {key => raw value, audit excluded}, audit => decoded|undef, audit_at,
#  macs => [{mac, ifname, driver, speed}]|undef, boot_mac_last}. Any recorded MAC of the host finds it.
sub show ($self, $mac) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my %identity;
    for my $key ($reg->host_list($m)) {
        next if $key eq 'audit' || $key eq 'macs' || $key eq 'nets' || $key eq 'init_result' || $key eq 'init_result_prev' || $key eq 'labels' || $key eq 'labels_audit';
        $identity{$key} = $reg->host_get($m, $key);
    }
    return {
        mac      => $m,
        state    => $identity{STATE},
        identity => \%identity,
        audit    => $reg->host_get_json($m, 'audit'),
        audit_at => $identity{audit_at},
        macs     => scalar($reg->host_get_json($m, 'macs')),
        boot_mac_last => $identity{boot_mac_last},
        powered_off_at => $identity{powered_off_at},
        nets     => $reg->host_get_json($m, 'nets'),
        labels   => { audit => [ HPS::Labels::audit($reg, $m) ], operator => [ HPS::Labels::operator($reg, $m) ] },
        init      => $reg->host_get_json($m, 'init_result'),
        init_prev => $reg->host_get_json($m, 'init_result_prev'),
        init_ok   => $identity{init_ok},
        pair_window => $self->pair_window($m),
    };
}

#--- network attachment --------------------------------------------------------
# The network layout is the cluster key network_layout (cluster-bootstrap
# --network-add): {"<name>": {cidr, vlan, bridge, purpose, nic?}}. The implicit
# 'provisioning' network is not in it and is not attachable. A host's attached
# networks are the host key nets, a JSON list of layout names; the node reads
# both and builds the bridges (net-bridge-ensure).

# The layout hash of the active cluster, or undef when none was defined.
sub network_layout ($self) {
    my $reg = $self->{registry};
    return $reg->cluster_get_json($reg->active_cluster, 'network_layout');
}

# attach_nets($mac, \@names): REPLACE the host's attached networks with @names
# (an empty list clears the key). Every name must be in the layout. Returns
# {mac, nets => [names]}. Nothing is written when any name is refused.
sub attach_nets ($self, $mac, $names) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my @names = @{ $names // [] };
    my %seen;
    for my $n (@names) {
        _fail('usage', "network name '$n' must match ^[a-z][a-z0-9-]*\$") unless $n =~ /^[a-z][a-z0-9-]*\z/;
        _fail('usage', "'provisioning' is the implicit network; it is not attached") if $n eq 'provisioning';
        _fail('usage', "network '$n' given twice") if $seen{$n}++;
    }
    if (@names) {
        my $layout = $self->network_layout;
        _fail('notfound', 'The cluster has no network layout (cluster-bootstrap --network-add)')
            unless ref $layout eq 'HASH';
        for my $n (@names) {
            _fail('notfound', "Network '$n' is not in the network layout (" . join(', ', sort keys %$layout) . ')')
                unless exists $layout->{$n};
        }
        $reg->host_set($m, 'nets', [@names]);
    }
    elsif ($reg->host_exists($m, 'nets')) {
        $reg->host_unset($m, 'nets');
    }
    return { mac => $m, nets => [@names] };
}

# nets($mac): [{name, cidr, vlan, bridge, purpose}] for the attached networks
# (layout fields; a name no longer in the layout shows with undef fields).
sub nets ($self, $mac) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $attached = $reg->host_get_json($m, 'nets');
    return [] unless ref $attached eq 'ARRAY';
    my $layout = $self->network_layout;
    $layout = {} unless ref $layout eq 'HASH';
    return [ map { { name => $_, %{ $layout->{$_} // {} } } } @$attached ];
}

#--- labels ----------------------------------------------------------------------------
# A host carries labels (HPS::Labels): what the audit derived (host key labels_audit, written by the audit path only)
# and what the operator set (host key labels). The operator verbs touch the second set; a label that comes from the
# audit is not removed here (a new audit re-derives it), but the operator may add any label.

# The host of a label verb: a MAC in any format, else a registry host name (the whole HOSTNAME or its first label), the
# way hps-node resolves a host. An unknown name is refused (not found) with the name; a name that more than one host
# carries is refused, naming the hosts.
sub _label_host ($self, $host) {
    my $reg = $self->{registry};
    _fail('usage', 'a host (MAC or host name) is required') unless defined $host && length $host;
    my $m = eval { $reg->resolve_mac($host) };
    if (defined $m) {
        _fail('notfound', "No such host: $host") unless $reg->host_exists($m);
        return $m;
    }
    my @hit;
    for my $k (sort $reg->host_list_all) {
        my $name = $reg->host_exists($k, 'HOSTNAME') ? $reg->host_get($k, 'HOSTNAME') : undef;
        next unless defined $name;
        (my $first = $name) =~ s/\..*//s;
        push @hit, $k if $name eq $host || $first eq $host;
    }
    my $shown = $host =~ s/[^A-Za-z0-9._:=-]/?/gr;
    _fail('notfound', "No host in the registry matches: $shown") unless @hit;
    _fail('refused', "The host name $shown matches more than one host (" . join(', ', @hit) . '); use the MAC of the one meant') if @hit > 1;
    return $hit[0];
}

# _host_key($host): the host key of a MAC (any format) or of a registry host name (the whole HOSTNAME or its first label), the way the
# label verbs resolve one (_label_host): an unknown name is refused (notfound), a name more than one host carries is refused naming the
# hosts. A MAC that is no host is the caller's own notfound. Text that is neither a MAC nor a plausible host name is a usage error.
sub _host_key ($self, $host) {
    my $m = eval { $self->{registry}->resolve_mac($host) };
    return $m if defined $m;
    _fail('usage', 'Invalid MAC address or host name: ' . ($host // '')) unless defined $host && $host =~ /\A[A-Za-z0-9][A-Za-z0-9.-]{0,254}\z/;
    return $self->_label_host($host);
}

sub _check_label ($self, $label) {
    _fail('usage', 'label ' . (defined $label && !ref $label ? ($label =~ s/[^A-Za-z0-9._=-]/?/gr) : '?') . " must be a $HPS::Labels::RULE") unless HPS::Labels::valid($label);
    return "$label";
}

sub _label_event ($self, $m, $text) {
    my $name = $self->{registry}->host_exists($m, 'HOSTNAME') ? $self->{registry}->host_get($m, 'HOSTNAME') : undef;
    my $op = HPS::Event::acting_user('unknown');
    eval {
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'node', subject => $name // $m, state => 'done', text => "$text of host $m by $op");
        1;
    };
    return;
}

# host_labels($host): a MAC or a host name; {mac, audit => [labels], operator => [labels], labels => [the union]}.
sub host_labels ($self, $mac) {
    my $m = $self->_label_host($mac);
    my $reg = $self->{registry};
    my @a = HPS::Labels::audit($reg, $m);
    my @o = HPS::Labels::operator($reg, $m);
    return { mac => $m, audit => \@a, operator => \@o, labels => [ HPS::Labels::union(\@a, \@o) ] };
}

# all_labels(): [{mac, hostname, audit, operator, labels}] for every host, by MAC.
sub all_labels ($self) {
    my $reg = $self->{registry};
    return [ map { my $r = $self->host_labels($_); $r->{hostname} = $reg->host_exists($_, 'HOSTNAME') ? $reg->host_get($_, 'HOSTNAME') : undef; $r } $reg->host_list_all ];
}

# label_add($host, $label): the operator sets a label (any label, one the audit gave too). Returns
# {mac, label, changed (0 when the operator already had it), audit (1 when the audit gives it as well)}.
sub label_add ($self, $mac, $label) {
    my $l = $self->_check_label($label);
    _fail('refused', "label $l is reserved: a name that starts with " . $HPS::Labels::RESERVED_PREFIX . ' is a hardware note derived from the audit; add your own note under another name')
        if HPS::Labels::reserved($l);
    my $m = $self->_label_host($mac);
    my $reg = $self->{registry};
    my @o = HPS::Labels::operator($reg, $m);
    my $audit = (grep { $_ eq $l } HPS::Labels::audit($reg, $m)) ? 1 : 0;
    return { mac => $m, label => $l, changed => 0, audit => $audit } if grep { $_ eq $l } @o;
    $reg->host_set($m, 'labels', [ HPS::Labels::union(\@o, [$l]) ]);
    $self->_label_event($m, "label $l added");
    return { mac => $m, label => $l, changed => 1, audit => $audit };
}

# label_remove($mac, $label): the operator takes back a label they set. A label only the audit gives is refused
# (refused): it is derived from the audit and comes back with the next audit. Returns {mac, label, changed (0
# when the operator had not set it), audit (1 when the audit still gives it)}.
sub label_remove ($self, $mac, $label) {
    my $l = $self->_check_label($label);
    my $m = $self->_label_host($mac);
    my $reg = $self->{registry};
    my @o = HPS::Labels::operator($reg, $m);
    my $audit = (grep { $_ eq $l } HPS::Labels::audit($reg, $m)) ? 1 : 0;
    my $set = (grep { $_ eq $l } @o) ? 1 : 0;
    _fail('refused', "label $l comes from the audit of host $m and cannot be removed here; it is derived again from every audit") if $audit && !$set;
    return { mac => $m, label => $l, changed => 0, audit => 0 } unless $set;
    my @left = grep { $_ ne $l } @o;
    if (@left) { $reg->host_set($m, 'labels', [@left]) }
    else { $reg->host_unset($m, 'labels') }
    $self->_label_event($m, "label $l removed");
    return { mac => $m, label => $l, changed => 1, audit => $audit };
}

sub _validate_args ($self, $a) {
    my $type = $a->{type};
    _fail('usage', 'type is required') unless defined $type && length $type;
    my @t = split /,/, $type, -1;
    my %seen;
    for my $t (@t) {
        _fail('usage', "type '$type' must be a comma list of SCH, TCH, DRH, CNH, BLD, BSL, BASE")
            unless $TYPES{$t} && !$seen{$t}++;
    }
    _fail('usage', "type '$type': BASE is the base host and takes no other role (it runs the cluster's own machines and holds no pool)")
        if @t > 1 && $seen{BASE};
    my $profile = $a->{profile};
    _fail('usage', "profile '" . ($profile // '') . "' must match ^[A-Z][A-Z0-9_]*\$")
        unless defined $profile && $profile =~ /^[A-Z][A-Z0-9_]*\z/;
    my $os = $a->{os};
    _fail('usage', 'os is required (arch:name:version)')
        unless defined $os && $os =~ /^[^:\s\/]+:[^:\s\/]+:[^:\s\/]+\z/;
    my $pin = $a->{pin};
    if ($profile eq 'STARTER') {
        # The stock starter (hps-starter) is no built image: nothing to pin.
        _fail('usage', 'profile STARTER boots the stock starter of the OS release and takes no pin')
            if defined $pin && length $pin;
        return 1;
    }
    _fail('usage', "pin '" . ($pin // '') . "' must match ^[a-z0-9][a-z0-9.-]+\$")
        unless defined $pin && $pin =~ /^[a-z0-9][a-z0-9.-]+\z/;
    return 1;
}

# host_keys(\@specs): @specs are "name=value" strings; returns {name => value}.
# Refuses (usage) a key outside the allowlist, a value that does not match it,
# a malformed spec or a repeated name.
sub host_keys ($self, $specs) {
    my %out;
    for my $s (@{ $specs // [] }) {
        my ($k, $v) = $s =~ /^([^=]+)=(.*)$/s
            or _fail('usage', "host key '$s' must be name=value");
        my $spec = $HOST_KEYS{$k}
            or _fail('usage', "host key '$k' is not settable here; allowed: " . join(', ', sort keys %HOST_KEYS));
        _fail('usage', "host key $k: value '$v' must be $spec->[1]") unless $v =~ $spec->[0];
        _fail('usage', "host key $k given twice") if exists $out{$k};
        $out{$k} = $v;
    }
    return \%out;
}

# set_key($mac, \@specs): set allowlisted host keys on an existing host (any state).
# Returns {mac, state, keys => {name => value}, notes => [..]}.
sub set_key ($self, $mac, $specs) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    my $keys = $self->host_keys($specs);
    _fail('usage', 'set-key needs at least one --host-key name=value') unless %$keys;
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    $reg->host_set($m, $_, $keys->{$_}) for sort keys %$keys;
    return { mac => $m, state => $reg->host_get($m, 'STATE'), keys => $keys,
             notes => [ map { "$_: $HOST_KEYS{$_}[2]" } sort keys %$keys ] };
}

# deploy_boot($mac, off => 0|1): the RAM boot of the bootstrap image for the deployment of a layer host (BSL;
# docs/BOOTSTRAP.md, "Deployment"). A host registered by hand is UNMANAGED and boots from its disk; the host key
# RESCUE=true makes the boot server answer its next network boot with the boot function of its os_id, and os_id
# x86_64:debian:13 routes that to ipxe_boot_debian, which serves the published bootstrap image. off removes RESCUE
# (the host boots from its disk again) and leaves os_id. version => V (12 hex digits) names the image to serve (host key
# bootstrap_version; otherwise the newest published one, debian_bootstrap_version). Returns {mac, state, on, os_id, version}.
sub deploy_boot ($self, $mac, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($m, 'TYPE') // '');
    _fail('refused', "host $mac is not a bootstrap layer host (TYPE '" . ($reg->host_get($m, 'TYPE') // '') . "'): only BSL hosts are booted for a deployment")
        unless $type{BSL};
    _fail('usage', "--version and --off do not go together") if $opt{off} && defined $opt{version};
    _fail('usage', "--version '$opt{version}' is not a bootstrap image version (12 hex digits, the directory name under bootstrap/)")
        if defined $opt{version} && $opt{version} !~ /^[0-9a-f]{12}$/;
    if ($opt{off}) {
        $reg->host_unset($m, 'RESCUE') if $reg->host_exists($m, 'RESCUE');
        # the deployment is done and the host is told to boot from its disk: the boot server may now send it there
        $reg->host_unset($m, 'deploy_pending') if $reg->host_exists($m, 'deploy_pending');
        return { mac => $m, state => $reg->host_get($m, 'STATE'), on => 0, os_id => $reg->host_get($m, 'os_id') };
    }
    $reg->host_set($m, 'os_id', 'x86_64:debian:13');
    $reg->host_set($m, 'bootstrap_version', $opt{version}) if defined $opt{version};
    $reg->host_set($m, 'RESCUE', 'true');
    return { mac => $m, state => $reg->host_get($m, 'STATE'), on => 1, os_id => 'x86_64:debian:13', version => $reg->host_get($m, 'bootstrap_version') // 'newest published' };
}

# unset_key($mac, \@names, dry_run => 0|1): remove allowlisted host keys (the same
# names set_key may set, and only those) from an existing host. A key the host does
# not have is reported as not set, not an error. With dry_run nothing is written.
# Returns {mac, state, dry_run, keys => [{key, old}]} (old undef: was not set).
sub unset_key ($self, $mac, $names, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    my (@keys, %seen);
    for my $k (@{ $names // [] }) {
        _fail('usage', "host key '$k' must be a name only (unset-key removes the key; no =VALUE)") if $k =~ /=/;
        _fail('usage', "host key '$k' is not settable here; allowed: " . join(', ', sort keys %HOST_KEYS))
            unless $HOST_KEYS{$k};
        _fail('usage', "host key $k given twice") if $seen{$k}++;
        push @keys, $k;
    }
    _fail('usage', 'unset-key needs at least one --host-key NAME') unless @keys;
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my @r;
    for my $k (sort @keys) {
        my $old = $reg->host_exists($m, $k) ? $reg->host_get($m, $k) : undef;
        $reg->host_unset($m, $k) if defined $old && !$opt{dry_run};
        push @r, { key => $k, old => $old };
    }
    return { mac => $m, state => $reg->host_get($m, 'STATE'), dry_run => ($opt{dry_run} ? 1 : 0), keys => \@r };
}

# colon_mac($mac12): aa:bb:cc:dd:ee:ff, as the DHCP file writes it.
sub _colon_mac ($m) { return join ':', unpack '(A2)*', $m }

# reservations: what the boot server's DHCP reservation file says, host by host, and
# whether it agrees with the registry. Read-only: nothing is regenerated or reloaded.
# The reserved MAC is the one build_dhcp_addresses_file gives the line to
# (host_reserved_mac): the host's boot_mac_last when it is one of the host's recorded
# MACs, else the host key; the host's other MACs get pool addresses. A host without a
# HOSTNAME and IP has no line to make. Returns
# {file, file_present, hosts => [{mac, hostname, ip, reserved_mac, other_macs => [..],
#  expected, file_mac, status}], other_lines => N}. status:
#   ok          the file has exactly the line the registry gives
#   differs     the file has a line for the address or the reserved MAC, but not this one
#   missing     the file has no line for this host (not generated yet, or skipped)
#   no-file     there is no file at all
#   no-address  the host has no HOSTNAME or IP, so no line is made for it
# file_mac: the MAC the file reserves this host's address for (undef when none).
sub reservations ($self) {
    my $reg = $self->{registry};
    my $cluster = $reg->active_cluster;
    my $file = $reg->cluster_dir($cluster) . '/services/dhcp_addresses';
    my (%by_mac, %by_ip, $present);
    if (open(my $fh, '<', $file)) {
        $present = 1;
        while (my $l = <$fh>) {
            chomp $l;
            next if $l =~ /^\s*(?:#|$)/;
            my ($m, $ip, $name) = split /,/, $l, 3;
            next unless defined $m && defined $ip;
            $m = lc $m;
            $by_mac{$m} //= $l;
            $by_ip{$ip} //= [ $m, $l ];
        }
        close $fh;
    }
    my (@hosts, %claimed);
    for my $h (sort $reg->host_list_all) {
        my $hostname = $reg->host_exists($h, 'HOSTNAME') ? $reg->host_get($h, 'HOSTNAME') : undef;
        my $ip       = $reg->host_exists($h, 'IP')       ? $reg->host_get($h, 'IP')       : undef;
        my @macs = $reg->host_macs($h);
        my $last = $reg->host_exists($h, 'boot_mac_last') ? eval { HPS::Registry::normalise_mac($reg->host_get($h, 'boot_mac_last')) } : undef;
        my $reserved = (defined $last && grep { $_ eq $last } @macs) ? $last : $h;
        my %r = (mac => $h, hostname => $hostname, ip => $ip, reserved_mac => _colon_mac($reserved),
                 other_macs => [ map { _colon_mac($_) } grep { $_ ne $reserved } @macs ]);
        if (!defined $hostname || !length $hostname || !defined $ip || !length $ip) {
            @r{qw(expected file_mac status)} = (undef, undef, 'no-address');
        }
        else {
            (my $label = $hostname) =~ s/\..*//s;
            $r{expected} = "$r{reserved_mac},$ip,$label";
            my $by_ip = $by_ip{$ip};
            $r{file_mac} = $by_ip ? $by_ip->[0] : undef;
            $claimed{ $by_ip->[1] } = 1 if $by_ip;
            $claimed{ $by_mac{ $r{reserved_mac} } } = 1 if $by_mac{ $r{reserved_mac} };
            $r{status} = !$present ? 'no-file'
                : (($by_ip && $by_ip->[1] eq $r{expected}) ? 'ok'
                : ($by_ip || $by_mac{ $r{reserved_mac} }) ? 'differs' : 'missing');
        }
        push @hosts, \%r;
    }
    my $other = $present ? scalar(grep { !$claimed{$_} } map { $_->[1] } values %by_ip) : 0;
    return { file => $file, file_present => ($present ? 1 : 0), hosts => \@hosts, other_lines => $other };
}

sub assign ($self, $mac, $a) {
    my $reg = $self->{registry};
    $self->_validate_args($a);
    my $m = eval { $reg->resolve_mac($mac) };
    _fail('usage', "Invalid MAC address: $mac") unless defined $m;
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $state = $reg->host_get($m, 'STATE');
    $state = '(none)' unless defined $state;
    _fail('refused', "Host $m is $state, not adopted: it must be adopted (hps-onboard adopt $m) and audited before a role can be assigned")
        if $state eq 'OFFERED';
    _fail('refused', "Host $m is IGNORED: it boots from its own disk; hps-onboard unignore $m, then adopt it, before a role can be assigned")
        if $state eq 'IGNORED';
    _fail('refused', "Host $m is in state $state; only HELD hosts can be assigned")
        unless $state eq 'HELD';
    my $hk = $self->host_keys($a->{host_keys});
    my @elig_notes = $self->_check_role_allowed($m, $a);
    _fail('notfound', "OS $a->{os} is not in the OS registry") unless $reg->os_exists($a->{os});
    # assign has never required the pin directory to exist; one that does is verified.
    # A pin that exists must hold the image the profile boots (as repin and boot-mode --pinned
    # require); STARTER has no pin and a profile outside the image map is not checked.
    if (defined $a->{pin} && -d $self->nixos_dir . "/$a->{pin}") {
        $self->_check_pin_has_image($a->{pin}, $a->{profile});
        $self->_verify_pin($a->{pin});
    }

    $reg->host_set($m, 'TYPE',        $a->{type});
    $reg->host_set($m, 'HOST_PROFILE', $a->{profile});
    $reg->host_set($m, 'PROFILE',      $a->{profile});
    $reg->host_set($m, 'os_id',        $a->{os});
    if (defined $a->{pin}) { $reg->host_set($m, 'system_pin', $a->{pin}) }
    elsif ($reg->host_exists($m, 'system_pin')) { $reg->host_unset($m, 'system_pin') }
    $reg->host_set($m, 'storage_note', $a->{storage_note})
        if defined $a->{storage_note} && length $a->{storage_note};
    $reg->host_set($m, 'assigned_at',  $reg->timestamp);
    $reg->host_set($m, $_, $hk->{$_}) for sort keys %$hk;
    my @notes = (@elig_notes, $self->_default_boot_bridge($m, $a->{type}, $hk));

    # IP/hostname allocation stays in Bash (host_network_configure). The hook
    # is a program path run as: $HPS_ONBOARD_NETCONF_CMD <mac>. It runs before
    # STATE is written because host_network_configure sets STATE=CONFIGURED.
    my $cmd = $ENV{HPS_ONBOARD_NETCONF_CMD};
    if (defined $cmd && length $cmd) {
        system($cmd, $m) == 0
            or _fail('failed', "Network configuration hook failed for $m (exit " . ($? >> 8) . ')');
    }
    $reg->host_set($m, 'STATE', 'NETWORK_BOOT');
    return { mac => $m, state => 'NETWORK_BOOT', hidden_drives => $self->hidden_count($m), notes => \@notes };
}

# _default_boot_bridge($m, $type, \%hk): a host that runs guests (a TCH or BASE word in its type) needs the host key
# boot_bridge, or its first workload fails at net-bridge-ensure ("not built: prov"). When the cluster's network_layout has
# a network with uplink boot, assign sets the key to that network's bridge, unless --host-key boot_bridge was given or
# the host already has one. A layout with no such network (or more than one) sets nothing. Returns the lines to print.
sub _default_boot_bridge ($self, $m, $type, $hk) {
    my $reg = $self->{registry};
    return () unless grep { $_ eq 'TCH' || $_ eq 'BASE' } _type_words($type);
    return () if exists $hk->{boot_bridge} || $reg->host_exists($m, 'boot_bridge');
    my $layout = eval { $self->network_layout };
    my @boot = ref $layout eq 'HASH'
        ? grep { ref $layout->{$_} eq 'HASH' && ($layout->{$_}{uplink} // '') eq 'boot' } sort keys %$layout : ();
    return ('boot_bridge is not set: the cluster network layout has no network with uplink boot, so guests have no boot bridge (hps-onboard set-key --host-key boot_bridge=br-NAME)')
        unless @boot;
    return ('boot_bridge is not set: the network layout has ' . scalar(@boot) . ' networks with uplink boot (' . join(', ', @boot)
            . '); choose one with hps-onboard set-key --host-key boot_bridge=br-NAME') if @boot > 1;
    my $bridge = $layout->{ $boot[0] }{bridge};
    return ("boot_bridge is not set: network '$boot[0]' has no usable bridge name (hps-onboard set-key --host-key boot_bridge=br-NAME)")
        unless defined $bridge && $bridge =~ $HOST_KEYS{boot_bridge}[0];
    $reg->host_set($m, 'boot_bridge', $bridge);
    return ("boot_bridge set to $bridge (the uplink-boot network '$boot[0]'; read at boot, so the node picks it up on its first boot)");
}

# reaudit($mac): ask a held host to audit again. Marks the stored audit stale
# (host key audit_stale=true); the next boot request of the held host serves the
# audit image, and the node_audit intake clears the mark when the new audit is
# stored. Only a HELD host is audited, so any other state is refused.
# (The audit JSON carries schema "hps-audit/1" but the code holds no version
# constant, so a schema change does not mark audits stale by itself.)
# Returns {mac, state, had_audit}.
sub reaudit ($self, $mac) {
    my $reg = $self->{registry};
    my $m = eval { HPS::Registry::normalise_mac($mac) };
    _fail('usage', "Invalid MAC address: $mac") unless defined $m;
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $state = $reg->host_get($m, 'STATE');
    $state = '(none)' unless defined $state;
    _fail('refused', "Host $m is in state $state; only HELD hosts are audited")
        unless $state eq 'HELD';
    my $had = $reg->host_exists($m, 'audit') ? 1 : 0;
    $reg->host_set($m, 'audit_stale', 'true');
    return { mac => $m, state => $state, had_audit => $had };
}

#--- adopt or ignore, audit, then role --------------------------------------------------
# The states of a machine's first steps (docs/OPERATOR.md "Adopt, audit, role"):
#   OFFERED  a machine the registry did not know asked to boot and the cluster key onboard_new_machines is offer: it is
#            waiting (the hold script) for adopt or ignore; nothing about it is audited.
#   IGNORED  the person said no: every boot request is answered with the way back to its own disk.
#   HELD     adopted: audited (the audit image, up to audit_max_concurrent at once), then waits for a role.
# Unset, onboard_new_machines is audit: an unknown machine is HELD and audited at once, as before.

# onboard_mode(): offer or audit. Anything but the value offer is audit, so a cluster that never set the key behaves as
# it did before the key existed.
sub onboard_mode ($self) {
    my $v = eval { $self->_cluster_val('onboard_new_machines') };
    return (defined $v && $v eq 'offer') ? 'offer' : 'audit';
}

# One host key's value, or undef.
sub _hv ($self, $m, $key) {
    my $reg = $self->{registry};
    return $reg->host_exists($m, $key) ? $reg->host_get($m, $key) : undef;
}

# _onboard_event($m, $pri, $text): an HPS-EVENT line, kind node, state done (a point event).
sub _onboard_event ($self, $m, $pri, $text) {
    my $name = $self->_hv($m, 'HOSTNAME');
    my $op = HPS::Event::acting_user('unknown');
    eval {
        HPS::Event::log_event($self->{logger}, pri => $pri, kind => 'node', subject => $name // $m, state => 'done', text => "$text of host $m by $op");
        1;
    };
    return;
}

sub _iso ($epoch) { return POSIX::strftime('%Y-%m-%d %H:%M:%S UTC', gmtime($epoch)) }

# _offer_row($m): what is known of a machine without an audit.
sub _offer_row ($self, $m) {
    my $last = $self->_hv($m, 'last_boot_at');
    $last = undef unless defined $last && $last =~ /\A[0-9]+\z/;
    my $cnt = $self->_hv($m, 'offer_count');
    return {
        mac => $m, state => $self->_hv($m, 'STATE'), address => $self->_hv($m, 'offer_ip'),
        vendor => $self->_hv($m, 'offer_vendor'), product => $self->_hv($m, 'offer_product'), serial => $self->_hv($m, 'offer_serial'),
        first_seen => $self->_hv($m, 'initialised_at'), last_seen => (defined $last ? _iso($last) : undef), last_seen_epoch => $last,
        requests => (defined $cnt && $cnt =~ /\A[0-9]+\z/ ? $cnt + 0 : 0),
        ignored_at => $self->_hv($m, 'ignored_at'),
    };
}

# offered(ignored => 0|1): the machines waiting for adopt or ignore (the ignored ones with ignored => 1), first seen first.
sub offered ($self, %opt) {
    my $reg = $self->{registry};
    my $want = $opt{ignored} ? 'IGNORED' : 'OFFERED';
    my @rows = map { $self->_offer_row($_) } grep { ($self->_hv($_, 'STATE') // '') eq $want } $reg->host_list_all;
    return sort { ($a->{first_seen} // '') cmp ($b->{first_seen} // '') || $a->{mac} cmp $b->{mac} } @rows;
}

# adopt($mac|'all', dry_run => 0|1): OFFERED -> HELD. The next boot request of the machine runs the audit exactly as an
# unknown machine's does when the cluster audits at once. Nothing is serialised here: every machine is its own record.
# Returns {dry_run, adopted => [{mac, had_audit}]}.
sub adopt ($self, $arg, %opt) {
    my $reg = $self->{registry};
    my @macs;
    if (defined $arg && $arg eq 'all') {
        @macs = map { $_->{mac} } $self->offered;
    }
    else {
        my $m = $self->_host_key($arg);
        _fail('notfound', "No such host: $arg") unless $reg->host_exists($m);
        my $state = $self->_hv($m, 'STATE') // '(none)';
        _fail('refused', "Host $m is IGNORED; hps-onboard unignore $m first") if $state eq 'IGNORED';
        _fail('refused', "Host $m is in state $state; only OFFERED machines can be adopted (hps-onboard offered lists them)")
            unless $state eq 'OFFERED';
        @macs = ($m);
    }
    my @done;
    for my $m (@macs) {
        my $had = $reg->host_exists($m, 'audit') ? 1 : 0;
        unless ($opt{dry_run}) {
            $reg->host_set($m, 'STATE', 'HELD');
            $reg->host_set($m, 'adopted_at', $reg->timestamp);
            $reg->host_unset($m, 'audit_started_at') if $reg->host_exists($m, 'audit_started_at');
            $self->_onboard_event($m, 'notice', 'adopted: its next boot runs the audit');
        }
        push @done, { mac => $m, had_audit => $had };
    }
    return { dry_run => ($opt{dry_run} ? 1 : 0), adopted => \@done };
}

# ignore($host, dry_run => 0|1): OFFERED or HELD -> IGNORED. Refused (refused) for a machine that has a role: assigned,
# paired or registered by hand. Returns {mac, changed, from, dry_run}.
sub ignore ($self, $host, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($host);
    _fail('notfound', "No such host: $host") unless $reg->host_exists($m);
    my $state = $self->_hv($m, 'STATE') // '(none)';
    return { mac => $m, changed => 0, from => $state, dry_run => ($opt{dry_run} ? 1 : 0) } if $state eq 'IGNORED';
    _fail('refused', "Host $m is in state $state; only an OFFERED or HELD machine can be ignored (a machine with a role is forgotten, not ignored)")
        unless $state eq 'OFFERED' || $state eq 'HELD';
    _fail('refused', "Host $m has a role (TYPE " . $self->_hv($m, 'TYPE') . '); it is not ignored')
        if defined $self->_hv($m, 'TYPE') && length $self->_hv($m, 'TYPE');
    unless ($opt{dry_run}) {
        $reg->host_set($m, 'STATE', 'IGNORED');
        $reg->host_set($m, 'ignored_at', $reg->timestamp);
        $reg->host_unset($m, 'audit_started_at') if $reg->host_exists($m, 'audit_started_at');
        $self->_onboard_event($m, 'notice', "ignored (was $state): it is sent to its own disk at every boot");
    }
    return { mac => $m, changed => 1, from => $state, dry_run => ($opt{dry_run} ? 1 : 0) };
}

# unignore($host): IGNORED -> OFFERED. Returns {mac, changed}.
sub unignore ($self, $host, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($host);
    _fail('notfound', "No such host: $host") unless $reg->host_exists($m);
    my $state = $self->_hv($m, 'STATE') // '(none)';
    _fail('refused', "Host $m is in state $state; only an IGNORED machine can be unignored") unless $state eq 'IGNORED';
    unless ($opt{dry_run}) {
        $reg->host_set($m, 'STATE', 'OFFERED');
        $reg->host_unset($m, 'ignored_at') if $reg->host_exists($m, 'ignored_at');
        $reg->host_unset($m, 'ignore_log_day') if $reg->host_exists($m, 'ignore_log_day');
        $self->_onboard_event($m, 'notice', 'unignored: offered again');
    }
    return { mac => $m, changed => 1, dry_run => ($opt{dry_run} ? 1 : 0) };
}

# _audit_of($m): the decoded audit of a host that has a current one, else undef (none stored, or marked stale by reaudit).
sub _audit_of ($self, $m) {
    my $reg = $self->{registry};
    return unless $reg->host_exists($m, 'audit');
    return if ($self->_hv($m, 'audit_stale') // '') eq 'true';
    my $a = eval { $reg->host_get_json($m, 'audit') };
    return ref $a eq 'HASH' ? $a : undef;
}

# roles($host): the audited facts and each role with eligible, available and why. Refused (refused) for a machine with
# no current audit.
sub roles ($self, $host) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($host);
    _fail('notfound', "No such host: $host") unless $reg->host_exists($m);
    my $audit = $self->_audit_of($m);
    _fail('refused', "Host $m has not been audited (state " . ($self->_hv($m, 'STATE') // '(none)') . '); a role is chosen from the audit'
        . ((($self->_hv($m, 'STATE') // '') eq 'OFFERED') ? " (hps-onboard adopt $m)" : '') ) unless $audit;
    my $facts = HPS::AuditFacts::facts($audit);
    my @rows = HPS::Roles::evaluate($facts);
    return {
        mac => $m, hostname => $self->_hv($m, 'HOSTNAME'), state => $self->_hv($m, 'STATE'), audit_at => $self->_hv($m, 'audit_at'),
        facts => $facts,
        labels => { audit => [ HPS::Labels::audit($reg, $m) ], operator => [ HPS::Labels::operator($reg, $m) ] },
        roles => \@rows,
    };
}

# _check_role_allowed($m, \%assign_args): in a cluster that offers (onboard_new_machines=offer) a role is assigned only to
# an audited machine, and only a role its audit allows unless override_eligibility. In a cluster that audits at once
# nothing is refused and each problem is a note. Returns the notes.
sub _check_role_allowed ($self, $m, $a) {
    my $enforce = $self->onboard_mode eq 'offer';
    my $audit = $self->_audit_of($m);
    unless ($audit) {
        _fail('refused', "Host $m has not been audited: it must be audited before a role can be assigned (hps-onboard reaudit $m, or wait for the audit)")
            if $enforce;
        return ();
    }
    my @rows = HPS::Roles::rows_for_type([ HPS::Roles::evaluate(HPS::AuditFacts::facts($audit)) ], $a->{type});
    my @bad = grep { !$_->{eligible} } @rows;
    return () unless @bad;
    my $why = join('; ', map { "$_->{type}: $_->{why}" } @bad);
    if ($enforce && !$a->{override_eligibility}) {
        _fail('refused', "Host $m is not eligible for the role: $why (hps-onboard roles $m; --override-eligibility is the operator's decision)");
    }
    if ($a->{override_eligibility}) {
        $self->_onboard_event($m, 'notice', "role $a->{type} assigned over the audit (override-eligibility): $why");
        return ("eligibility overridden: $why");
    }
    return ("eligibility (not enforced: cluster key onboard_new_machines is audit): $why");
}

# The pin named by <nixos>/latest; fails (notfound) when it is missing or empty.
sub _latest_pin ($self) {
    my $file = $self->nixos_dir . '/latest';
    open my $fh, '<', $file or _fail('notfound', "No latest pin: cannot read $file");
    my $pin = <$fh> // '';
    close $fh;
    $pin =~ s/\s+//g;
    _fail('notfound', "No latest pin: $file is empty") unless length $pin;
    return $pin;
}

# A pin is usable when its directory holds at least one profile directory and
# every profile directory has a boot.json that parses.
sub _check_pin_artefacts ($self, $pin) {
    my $dir = $self->nixos_dir . "/$pin";
    _fail('notfound', "Pin $pin does not exist under " . $self->nixos_dir) unless -d $dir;
    opendir my $dh, $dir or _fail('failed', "Cannot read $dir: $!");
    my @profiles = sort grep { !/^\./ && $_ ne 'ipxe' && -d "$dir/$_" } readdir $dh;
    closedir $dh;
    _fail('notfound', "Pin $pin has no profile directories") unless @profiles;
    for my $prof (@profiles) {
        my $file = "$dir/$prof/boot.json";
        _fail('notfound', "Pin $pin is incomplete: $prof has no boot.json") unless -f $file;
        open my $fh, '<', $file or _fail('failed', "Cannot read $file: $!");
        my $text = do { local $/; <$fh> };
        close $fh;
        my $ok = eval { JSON::PP::decode_json($text); 1 };
        _fail('notfound', "Pin $pin is incomplete: $prof/boot.json is not valid JSON") unless $ok;
    }
    return 1;
}

# The image directory of a pin that a host profile boots: the same map as
# nixos_image_profile in lib/functions.d/nixos-boot-functions.sh (a test holds the
# two together). CONVERGED and DEFAULT stay in it: a host record may still name them,
# and a pin built before the node-role profiles left the build still holds their images.
my %PROFILE_IMAGE = (CONVERGED => 'node-converged', CONTAINER_HOST => 'node-cnh',
                     BUILDER => 'node-builder', DEFAULT => 'node-base');

sub image_for_profile ($class, $host_profile) {
    return $PROFILE_IMAGE{$host_profile // ''};
}

# A host moved to a pin must find the image its profile boots in that pin: a pin built
# after the node-role profiles were retired holds only audit, node-cnh and node-builder,
# and a CONVERGED or DEFAULT host sent to it would fail at its next boot. A host profile
# outside the map is not checked here.
sub _check_pin_has_image ($self, $pin, $host_profile) {
    my $img = HPS::Onboard->image_for_profile($host_profile) // return 1;
    return 1 if -d $self->nixos_dir . "/$pin/$img";
    _fail('refused', "Pin $pin has no $img image, which host profile $host_profile boots; give a pin that holds it");
}

# A pin whose served files differ from boot.json or SHA256SUMS is refused, naming
# the file (IPS-05). A pin with no recorded hashes (built before IPS-05) passes.
sub _verify_pin ($self, $pin) {
    my $r = eval { HPS::Pins->new(registry => $self->{registry}, resources => $self->{resources})->verify_pin($pin) };
    unless ($r) {
        my $err = $@;
        _fail('notfound', "Pin $pin cannot be verified: " . (ref $err ? $err->message : $err));
    }
    return 1 if $r->{ok};
    _fail('refused', "Pin $pin failed verification: " . join('; ', map { "$_->{file}: $_->{reason}" } @{ $r->{failures} }));
}

# repin($mac, {pin => P | to_latest => 1, dry_run => 0|1}): change an assigned host's
# system_pin. Rollout and rollback are this registry change. The previous pin
# is kept as system_pin_previous. Returns {mac, from, to}. With dry_run every
# check runs but nothing is written; the result then also has dry_run => 1 and
# changes => [{key, old, new}] for each key the repin would write.
sub repin ($self, $mac, $a) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    my $pin = $a->{pin};
    _fail('usage', 'give exactly one of pin and to_latest')
        if ($a->{to_latest} && defined $pin) || (!$a->{to_latest} && !defined $pin);
    $pin = $self->_latest_pin if $a->{to_latest};
    _fail('usage', "pin '$pin' must match ^[a-z0-9][a-z0-9.-]+\$") unless $pin =~ /^[a-z0-9][a-z0-9.-]+\z/;
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $state = $reg->host_get($m, 'STATE');
    _fail('refused', "Host $m has no STATE; only assigned hosts can be repinned") unless defined $state && length $state;
    _fail('refused', "Host $m is HELD; assign it first") if $state eq 'HELD';
    _fail('refused', "Host $m boots the stock starter (profile STARTER), which has no pin")
        if ($reg->host_get($m, 'HOST_PROFILE') // '') eq 'STARTER';
    my $old = $reg->host_get($m, 'system_pin');
    _fail('refused', "Host $m is already pinned to $pin") if defined $old && $old eq $pin;
    $self->_check_pin_artefacts($pin);
    $self->_check_pin_has_image($pin, $reg->host_get($m, 'HOST_PROFILE'));
    $self->_verify_pin($pin);

    if ($a->{dry_run}) {
        # What the write below would change, key by key; nothing is written, no node is called.
        my $had_prev = $reg->host_exists($m, 'system_pin_previous');
        my $prev     = $had_prev ? $reg->host_get($m, 'system_pin_previous') : undef;
        my @changes  = ({ key => 'system_pin', old => $old, new => $pin });
        if (defined $old && length $old) {
            unshift @changes, { key => 'system_pin_previous', old => $prev, new => $old }
                unless defined $prev && $prev eq $old;
        }
        elsif ($had_prev) {
            unshift @changes, { key => 'system_pin_previous', old => $prev, new => undef };
        }
        push @changes, { key => 'repinned_at',
            old => ($reg->host_exists($m, 'repinned_at') ? $reg->host_get($m, 'repinned_at') : undef),
            new => '(the time of the repin)' };
        return { mac => $m, from => $old, to => $pin, dry_run => 1, changes => \@changes };
    }

    if (defined $old && length $old) { $reg->host_set($m, 'system_pin_previous', $old) }
    else                             { $reg->host_unset($m, 'system_pin_previous') if $reg->host_exists($m, 'system_pin_previous') }
    $reg->host_set($m, 'system_pin',  $pin);
    $reg->host_set($m, 'repinned_at', $reg->timestamp);
    return { mac => $m, from => $old, to => $pin };
}

#--- boot mode: pinned image or stock starter ------------------------------------
# boot_mode($mac, {mode => 'starter'|'pinned', os => ID, pin => PIN, dry_run => 0|1}):
# switch an assigned host between the two ways of booting, IN PLACE. Only the keys
# that decide what the host boots next time change: HOST_PROFILE, PROFILE, os_id,
# system_pin. Identity, address, hostname, TYPE, keys, pool, exports and workload
# records are not touched. The values being replaced are kept in the host key
# boot_mode_previous (strings only), so the way back restores them exactly.
# Returns {mac, from, to, dry_run, changes => [{key, old, new}], next_steps => [text]}.
# Every refusal is kind 'refused' (exit 3), raised before anything is written.

my @BOOT_MODE_KEYS = qw(HOST_PROFILE PROFILE os_id system_pin);
# The profiles a host record may name for a pinned boot. CONVERGED and DEFAULT stay here
# although no build makes their images any more: a record (boot_mode_previous of a host
# that went to the starter) still names them, and the way back must read it.
my %IMAGE_PROFILES = map { $_ => 1 } qw(CONVERGED CONTAINER_HOST BUILDER DEFAULT);

# The tree this code runs from (lib/starter/<os>.roles and .caps live in it).
sub tree ($self) {
    return $self->{tree} //= Cwd::abs_path(File::Basename::dirname(__FILE__) . '/../../..');
}

# The role words of lib/starter/<os>.roles that name a package line (not the * line);
# undef when the OS has no role list.
sub starter_roles ($self, $os) {
    my $file = $self->tree . "/lib/starter/$os.roles";
    open my $fh, '<', $file or return;
    my %w;
    while (my $l = <$fh>) {
        $l =~ s/#.*//;
        $w{$1} = 1 if $l =~ /^([A-Za-z][A-Za-z0-9_]*):/;
    }
    close $fh;
    return \%w;
}

# What the starter boot path of an OS carries, from lib/starter/<os>.caps (one word
# per line, # comments). A word is there only when the boot line and the bundle of
# that OS do the thing (docs/STARTER.md "Capabilities"); a test holds the two together.
sub starter_caps ($self, $os) {
    my $file = $self->tree . "/lib/starter/$os.caps";
    my %c;
    if (open my $fh, '<', $file) {
        while (my $l = <$fh>) { $l =~ s/#.*//; $l =~ s/\s+//g; $c{$l} = 1 if length $l }
        close $fh;
    }
    return \%c;
}

sub _current_mode ($self, $m) {
    return (($self->{registry}->host_get($m, 'HOST_PROFILE') // '') eq 'STARTER') ? 'starter' : 'pinned';
}

sub boot_mode ($self, $mac, $a) {
    my $reg  = $self->{registry};
    my $mode = $a->{mode} // '';
    _fail('usage', 'boot-mode needs --starter or --pinned') unless $mode eq 'starter' || $mode eq 'pinned';
    _fail('usage', '--os is for --starter') if $mode eq 'pinned' && defined $a->{os};
    _fail('usage', '--pin is for --pinned') if $mode eq 'starter' && defined $a->{pin};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $state = $reg->host_get($m, 'STATE');
    _fail('refused', "Host $m has no STATE or is HELD: boot-mode is for assigned hosts (assign it first)")
        if !defined $state || !length $state || $state eq 'HELD';
    _fail('refused', "Host $m is in state $state: only a host in NETWORK_BOOT boots from a profile")
        unless $state eq 'NETWORK_BOOT';
    my $from = $self->_current_mode($m);
    _fail('refused', "Host $m already boots " . ($mode eq 'starter' ? 'the stock starter (HOST_PROFILE STARTER)' : 'a pinned image') . '; nothing to change')
        if $from eq $mode;

    my %cur = map { $_ => ($reg->host_exists($m, $_) ? $reg->host_get($m, $_) : undef) } @BOOT_MODE_KEYS;
    my $prev = $reg->host_exists($m, 'boot_mode_previous') ? $reg->host_get_json($m, 'boot_mode_previous') : undef;
    my (@order, %new);    # %new: key => value, undef = unset

    if ($mode eq 'starter') {
        my $os_id = $a->{os} // $cur{os_id};
        _fail('refused', "Host $m has no os_id; give --os arch:name:version")
            unless defined $os_id && length $os_id;
        _fail('usage', "os '$os_id' must be arch:name:version") unless $os_id =~ /^[^:\s\/]+:([^:\s\/]+):([^:\s\/]+)\z/;
        my ($os, $ver) = ($1, $2);
        _fail('refused', "OS $os_id is not in the OS registry") unless $reg->os_exists($os_id);
        my $roles = $self->starter_roles($os)
            or _fail('refused', "There is no starter for OS '$os': no lib/starter/$os.roles");
        my $type = $reg->host_get($m, 'TYPE');
        my @t = grep { length } split /,/, ($type // '');
        _fail('refused', "Host $m has no TYPE; the starter role lists need a role") unless @t;
        my @uncovered = grep { !$roles->{$_} } @t;
        _fail('refused', "Host $m has role(s) " . join(', ', @uncovered) . ' that the starter role list for ' . $os
            . ' does not cover (lib/starter/' . "$os.roles has: " . join(', ', sort keys %$roles) . ')') if @uncovered;
        $self->_starter_present($os, $ver);
        my $pool = $reg->host_get($m, 'storage_pool');
        if (defined $pool && length $pool) {
            my $has = eval { HPS::Keysafe->new(registry => $reg)->has_key($m, 'enc') };
            _fail('refused', "Host $m has a pool ($pool) but the pool key cannot be read from the IPS keysafe"
                . (defined $has ? '' : ': ' . (ref $@ && $@->can('message') ? $@->message : ($@ || 'unknown error')))
                . '; the pool could not be unlocked after the starter boot') unless $has;
        }
        my $bridge = $reg->host_get($m, 'boot_bridge');
        if (defined $bridge && length $bridge && !$self->starter_caps($os)->{boot_bridge}) {
            _fail('refused', "Host $m has boot_bridge $bridge and the starter for OS '$os' cannot carry a boot bridge"
                . " (no boot_bridge capability in lib/starter/$os.caps): guests on its provisioning network would have no bridge");
        }
        my %rec = map { $_ => $cur{$_} } grep { defined $cur{$_} } @BOOT_MODE_KEYS;
        $rec{at} = $reg->timestamp;
        @order = qw(boot_mode_previous HOST_PROFILE PROFILE os_id system_pin);
        %new = (boot_mode_previous => \%rec, HOST_PROFILE => 'STARTER', PROFILE => 'STARTER',
                os_id => $os_id, system_pin => undef);
    }
    else {
        my $pin = $a->{pin};
        my %back = ref $prev eq 'HASH' ? %$prev : ();
        _fail('refused', "Host $m has no boot_mode_previous record; give --pin PIN (and it boots profile CONVERGED). There is no previous record to return to: none was recorded, or accept-move released it")
            if !defined $pin && !%back;
        my $profile = $back{HOST_PROFILE} // 'CONVERGED';
        _fail('refused', "Profile $profile is not a built image profile (CONVERGED, CONTAINER_HOST, BUILDER, DEFAULT)")
            unless $IMAGE_PROFILES{$profile};
        $pin //= $back{system_pin};
        if (defined $pin && length $pin) {
            _fail('usage', "pin '$pin' must match ^[a-z0-9][a-z0-9.-]+\$") unless $pin =~ /^[a-z0-9][a-z0-9.-]+\z/;
            eval { $self->_check_pin_artefacts($pin); $self->_check_pin_has_image($pin, $back{HOST_PROFILE} // $profile); $self->_verify_pin($pin); 1 }
                or do { my $e = $@; _fail('refused', 'The pin to return to is unusable: ' . (ref $e ? $e->message : $e)) };
        }
        @order = (qw(system_pin os_id PROFILE HOST_PROFILE boot_mode_previous));
        %new = (system_pin => $pin, os_id => ($back{os_id} // $cur{os_id}),
                PROFILE => ($back{PROFILE} // (%back ? undef : $profile)), HOST_PROFILE => ($back{HOST_PROFILE} // $profile),
                boot_mode_previous => undef);
    }

    my @changes;
    for my $k (@order) {
        my $old = $k eq 'boot_mode_previous' ? $prev : $cur{$k};
        my $new = $new{$k};
        my $same = (!defined $old && !defined $new) || (defined $old && defined $new && !ref $old && !ref $new && $old eq $new);
        push @changes, { key => $k, old => $old, new => $new } unless $same;
    }
    my $res = { mac => $m, from => $from, to => $mode, dry_run => $a->{dry_run} ? 1 : 0, changes => \@changes,
                next_steps => $self->_boot_mode_steps($m) };
    return $res if $a->{dry_run};
    for my $c (@changes) {
        if (defined $c->{new}) { $reg->host_set($m, $c->{key}, $c->{new}) }
        else                   { $reg->host_unset($m, $c->{key}) }
    }
    return $res;
}

#--- accepting a move: releasing the way back ------------------------------------
# accept_move($mac, dry_run => 0|1, operator => NAME): remove the host's way-back
# records, boot_mode_previous and system_pin_previous, once the host has been seen
# to work since the change that wrote them. Nothing else removes them, so a pin they
# name could never be released. It deletes no pin. Every refusal (kind 'refused') is
# raised before anything is written, and a dry run runs the same checks:
#  - the host has neither record;
#  - boot_mode_previous on a host that boots a pinned image (HOST_PROFILE not STARTER):
#    that record is the way back of a move that is not in effect, not one to accept;
#  - the record has no readable date, so no switch time is known;
#  - the host has not booted and paired since the switch. The switch time is the 'at'
#    of boot_mode_previous, or repinned_at when only system_pin_previous exists (the
#    later of the two when both exist). It needs last_boot_at after the switch,
#    ctrl_exec_paired_at after the switch and not before last_boot_at, and init_ok
#    'true' with the init_result received_at (else finished_at) after the switch.
# Returns {mac, hostname, dry_run, operator, released => [{key, value}], since, evidence
# => [text], pins => [{pin, left => [reason]}]}; pins is undef when the registry's pin
# references could not be read.
sub _epoch ($t) {
    return unless defined $t;
    $t =~ s/\A\s+|\s+\z//g;
    return $t + 0 if $t =~ /\A[0-9]+\z/;
    my ($y, $mo, $d, $h, $mi, $s) = $t =~ /\A(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)/ or return;
    return eval { Time::Local::timegm($s, $mi, $h, $d, $mo - 1, $y) };
}

sub accept_move ($self, $mac, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $has_bm = $reg->host_exists($m, 'boot_mode_previous');
    my $has_pp = $reg->host_exists($m, 'system_pin_previous');
    _fail('refused', "Host $m has neither boot_mode_previous nor system_pin_previous; there is nothing to release")
        unless $has_bm || $has_pp;
    my $get = sub ($k) { my $v = $reg->host_exists($m, $k) ? $reg->host_get($m, $k) : undef; $v =~ s/\s+\z// if defined $v; $v };

    my $bm;
    if ($has_bm) {
        $bm = eval { $reg->host_get_json($m, 'boot_mode_previous') };
        _fail('refused', "Host $m has a boot_mode_previous that is not a record of values; it is not released")
            unless ref $bm eq 'HASH';
        _fail('refused', "Host $m boots a pinned image (HOST_PROFILE " . ($get->('HOST_PROFILE') // '-') . ") and carries boot_mode_previous: "
            . 'it is the way back of a move that is not in effect, so there is no move to accept')
            if $self->_current_mode($m) eq 'pinned';
    }

    # When the change that wrote the records happened.
    my ($since, $since_text, @from);
    if ($has_bm) {
        $since_text = $bm->{at};
        $since = _epoch($since_text);
        _fail('refused', "Host $m: boot_mode_previous has no readable 'at' date, so the switch time is unknown and the boots cannot be compared with it")
            unless defined $since;
        push @from, "boot_mode_previous.at $since_text";
    }
    if ($has_pp) {
        my $rt = $get->('repinned_at');
        my $re = _epoch($rt);
        if (defined $re) {
            push @from, "repinned_at $rt";
            if (!defined $since || $re > $since) { $since = $re; $since_text = $rt }
        }
        _fail('refused', "Host $m: system_pin_previous is recorded but repinned_at is missing or unreadable, so the repin time is unknown and the boots cannot be compared with it")
            unless defined $since;
    }

    # The host has been seen to work since: booted, paired, and its init reported ok.
    my (@bad, @good);
    my $lb_t = $get->('last_boot_at');
    my $lb   = _epoch($lb_t);
    if (defined $lb && $lb > $since) { push @good, "last_boot_at $lb_t" }
    else { push @bad, 'last_boot_at ' . (defined $lb_t ? "is $lb_t, not after the switch" : 'is not recorded') }
    my $pa_t = $get->('ctrl_exec_paired_at');
    my $pa   = _epoch($pa_t);
    if (defined $pa && $pa > $since && (!defined $lb || $pa >= $lb)) { push @good, "ctrl_exec_paired_at $pa_t" }
    else { push @bad, 'ctrl_exec_paired_at ' . (!defined $pa_t ? 'is not recorded (the host is not paired)'
        : $pa <= $since ? "is $pa_t, not after the switch" : "is $pa_t, before last_boot_at (paired for an earlier boot)") }
    my $ok = $get->('init_ok');
    my $ir = eval { $reg->host_exists($m, 'init_result') ? $reg->host_get_json($m, 'init_result') : undef };
    my $it = ref $ir eq 'HASH' ? ($ir->{received_at} // $ir->{finished_at}) : undef;
    my $ie = _epoch($it);
    if (defined $ok && $ok eq 'true' && defined $ie && $ie > $since) { push @good, "init_ok true (init_result $it)" }
    else {
        push @bad, 'init_ok ' . (!defined $ok ? 'is not recorded' : $ok ne 'true' ? "is $ok, not true"
            : !defined $ie ? 'is true but init_result has no readable time' : "is true but its init_result ($it) is not after the switch");
    }
    _fail('refused', "Host $m has not booted and paired successfully since the switch ($since_text; from " . join(', ', @from)
        . '); the way back stays: ' . join('; ', @bad))
        if @bad;

    my @released;
    push @released, { key => 'boot_mode_previous', value => $bm } if $has_bm;
    push @released, { key => 'system_pin_previous', value => $get->('system_pin_previous') } if $has_pp;

    # Which pins lose their last reference because of it. Nothing is deleted.
    my %named;
    $named{ $get->('system_pin_previous') } = 1 if $has_pp && length($get->('system_pin_previous') // '');
    $named{ $bm->{system_pin} } = 1 if $has_bm && defined $bm->{system_pin} && length $bm->{system_pin};
    my $refs = eval { HPS::Pins->new(registry => $reg, resources => $self->{resources}, now => $self->{now}, logger => sub { })->references };
    my $pins = $refs ? [ map { my $p = $_;
        +{ pin => $p, left => [ grep { !/\A(?:system_pin_previous|boot_mode_previous) of \Q$m\E\z/ } @{ $refs->{$p} // [] } ] } } sort keys %named ] : undef;

    my $name = $get->('HOSTNAME');
    my $op   = $opt{operator} // HPS::Event::acting_user('unknown');
    my $res  = { mac => $m, hostname => $name, dry_run => $opt{dry_run} ? 1 : 0, operator => $op, released => \@released,
                 since => $since_text, evidence => \@good, pins => $pins };
    return $res if $opt{dry_run};

    $reg->host_unset($m, $_->{key}) for @released;
    my $what = join ' and ', map {
        $_->{key} eq 'system_pin_previous' ? "system_pin_previous $_->{value}"
            : 'boot_mode_previous (' . join(', ', map { "$_ $bm->{$_}" } grep { defined $bm->{$_} } (@BOOT_MODE_KEYS, 'at')) . ')'
    } @released;
    my $free = $pins ? join(', ', map { $_->{pin} } grep { !@{ $_->{left} } } @$pins) : '';
    eval {
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'node', subject => $name // $m, state => 'done',
            text => "accept-move: way back released for host $m by $op: $what"
                . (length $free ? "; no reference left to pin $free (not deleted)" : ''));
        1;
    };
    return $res;
}

#--- retype: a BASE host becomes a bootstrap layer host, and back ---------------------
# retype($host, to => 'BSL,BASE'|'BASE', apply => 0|1, powered_off => 0|1): change the TYPE of a known host IN PLACE, from BASE
# (network-boots the starter, STATE NETWORK_BOOT) to BSL,BASE (a deployed bootstrap layer host that runs the machines of the base as
# host VMs, STATE UNMANAGED as hps-onboard add leaves it), and the reverse. Nothing else is a retype. A dry run unless apply.
#
# What is kept is everything that is still true of the machine: identity (MAC, macs, audit and its hardware evidence, hostname, address,
# netmask, zfs_hostid, labels), BMC keys and the credential link, boot_bridge, boot_console, nets, boot_mac_last. What is reset is what
# belongs to the life the host leaves: the pairing and the agent registration, the init result, the profile and OS it booted, the
# storage_state of a probe, the boot-stalled watch. Forward, the OS and profile (and TYPE and STATE) go into the key retype_prev; the
# way back writes them out again, so the host network-boots the starter as before.
#
# Refused (kind refused, exit 3, nothing written): another change of TYPE; a host with workloads recorded on it (forward); a host
# with host VMs or a cluster VM (back); a host in the wrong STATE; a host not known to be powered off (powered_off_at of
# hps-node power-off, and no BMC power-on after it; the product cannot read the machine's power by itself, so without that record
# the operator states it with powered_off => 1); a record that carries boot_mode_previous or system_pin_previous (forward); a way
# back with no retype_prev.
# Returns {mac, hostname, fqdn, from, to, dry_run, powered_off => text, steps => [text], changes => [{key, old, new}], kept => [key]}.
my @RETYPE_STARTER_LIFE = qw(HOST_PROFILE PROFILE os_id system_pin repinned_at assigned_at FORCE_INSTALL last_boot_at ctrl_exec_paired_at ctrl_exec_paired
    pair_reboots pair_fetch_at pair_window_at pair_failed_at boot_watch init_result init_result_prev init_ok storage_state storage_up_at
    storage_down_at storage_last);
my @RETYPE_LAYER_LIFE = qw(RESCUE bootstrap_version last_boot_at ctrl_exec_paired_at ctrl_exec_paired pair_reboots pair_fetch_at
    pair_window_at pair_failed_at pair_open_at pair_open_by pair_open_seconds pair_open_used_at boot_watch init_result init_result_prev
    init_ok state_generation);
my @RETYPE_PREV_KEYS = qw(HOST_PROFILE PROFILE os_id system_pin assigned_at repinned_at);

sub _type_words ($type) { my @w = sort grep { length } split /,/, ($type // ""); return @w }

# The power of the machine as the registry knows it: (text) or a refusal.
sub _retype_powered_off ($self, $m, $stated) {
    my $reg = $self->{registry};
    my $get = sub ($k) { my $v = $reg->host_exists($m, $k) ? $reg->host_get($m, $k) : undef; $v =~ s/\s+\z// if defined $v; $v };
    my ($off, $on) = ($get->('powered_off_at'), $get->('bmc_power_on_at'));
    if (defined $off && length $off) {
        _fail('refused', "Host $m was powered off by hps-node power-off at $off, and the BMC powered it on again at $on: power it off again (hps-node power-off) before the retype")
            if defined $on && $on =~ /\A[0-9]+\z/ && $off =~ /\A[0-9]+\z/ && $on > $off;
        return "powered_off_at $off (hps-node power-off; cleared at the host's next network boot or pairing)";
    }
    return 'stated by the operator (--powered-off); the registry holds no powered_off_at' if $stated;
    _fail('refused', "Host $m is not known to be powered off: the registry has no powered_off_at (set by hps-node power-off, cleared at its next network boot or pairing), "
        . 'and the product cannot read the power of a machine itself. Power it off with hps-node power-off, or state that it is off with --powered-off');
}

sub retype ($self, $mac, %o) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $want = $o{to};
    _fail('usage', 'retype needs --type BSL,BASE (from BASE) or --type BASE (from BSL,BASE)') unless defined $want && length $want;
    my $to = join ',', sort map { uc } grep { length } split /,/, $want;
    my @cur = _type_words($reg->host_get($m, 'TYPE'));
    my $from = join ',', @cur;
    my $fwd = $from eq 'BASE' && $to eq 'BASE,BSL';
    my $back = $from eq 'BASE,BSL' && $to eq 'BASE';
    my $shown_from = $reg->host_get($m, 'TYPE') // '';
    $shown_from =~ s/\s+\z//;
    $shown_from = '(none)' unless length $shown_from;
    _fail('refused', "Host $m has TYPE $shown_from and is already of the type asked for: nothing to change") if $from eq $to;
    _fail('refused', "Host $m: TYPE $shown_from to $want is not a retype this verb makes: only BASE to BSL,BASE, and BSL,BASE back to BASE")
        unless $fwd || $back;
    my $label = $to eq 'BASE' ? 'BASE' : 'BSL,BASE';
    my $name = $reg->host_get($m, 'HOSTNAME');
    my $agent = eval { $self->agent_name($m) };
    _fail('refused', "Host $m has no usable FQDN: " . ($@ =~ s/\s+\z//r)) unless defined $agent;
    my $state = $reg->host_get($m, 'STATE') // '';
    $state =~ s/\s+\z//;
    my $get = sub ($k) { my $v = $reg->host_exists($m, $k) ? $reg->host_get($m, $k) : undef; $v =~ s/\s+\z// if defined $v; $v };

    # the refusals, all before anything is written
    if ($fwd) {
        _fail('refused', "Host $m is in state " . (length $state ? $state : '(none)') . ': only a BASE host that network-boots the starter (STATE NETWORK_BOOT) is retyped to a bootstrap layer host')
            unless $state eq 'NETWORK_BOOT';
        my @wl = $self->workloads_on($m);
        _fail('refused', "Host $m still has workloads recorded on it as their compute host (" . join(', ', @wl)
            . '): release each with hps-workload release (a machine that is a host VM of the layer is no workload) and retype again') if @wl;
        my @prev = grep { $reg->host_exists($m, $_) } qw(boot_mode_previous system_pin_previous);
        _fail('refused', "Host $m carries " . join(' and ', @prev) . ': hps-onboard accept-move (or boot-mode --pinned) first, so no pin is left named by a record the retype would not carry')
            if @prev;
    }
    else {
        _fail('refused', "Host $m is in state " . (length $state ? $state : '(none)') . ': only a bootstrap layer host (STATE UNMANAGED) is retyped back to BASE')
            unless $state eq 'UNMANAGED';
        my @vms = grep { $reg->host_exists($m, $_) } qw(host_vms cluster_vm);
        _fail('refused', "Host $m still has " . join(' and ', map { $_ eq 'host_vms' ? 'host VMs' : 'a cluster VM' } @vms)
            . ' recorded: take them away first (hps-bootstrap host-vm-remove HOST NAME --apply, or cluster-vm HOST --remove --apply)') if @vms;
        _fail('refused', "Host $m has no retype_prev: it was not made a bootstrap layer host by hps-onboard retype, so there is no OS and profile to put back. "
            . 'Forget it and assign it again (hps-onboard forget, then assign --type BASE --profile STARTER)')
            unless $reg->host_exists($m, 'retype_prev');
    }
    my $prev_rec = $back ? eval { $reg->host_get_json($m, 'retype_prev') } : undef;
    _fail('refused', "Host $m has a retype_prev that is not a record of values: it cannot be put back") if $back && ref $prev_rec ne 'HASH';
    my $power = $self->_retype_powered_off($m, $o{powered_off});

    # the changes: key, old value, new value (undef: removed)
    my $by = $o{operator} // HPS::Event::acting_user('unknown');
    my $stamp = $reg->timestamp;
    my %new;     # key => new value, undef = remove
    my @order;
    my $put = sub ($k, $v) { push @order, $k unless exists $new{$k}; $new{$k} = $v };
    if ($fwd) {
        my %rec = map { $_ => $get->($_) } grep { defined $get->($_) } ('TYPE', 'STATE', @RETYPE_PREV_KEYS);
        $rec{at} = $stamp;
        $rec{by} = $by;
        $put->('retype_prev', \%rec);
        $put->($_, undef) for @RETYPE_STARTER_LIFE;
        $put->('TYPE', 'BSL,BASE');
        $put->('retyped_by', $by);
        $put->('retyped_at', $stamp);
        $put->('STATE', 'UNMANAGED');
    }
    else {
        $put->($_, undef) for @RETYPE_LAYER_LIFE;
        for my $k (@RETYPE_PREV_KEYS) { $put->($k, defined $prev_rec->{$k} && !ref $prev_rec->{$k} ? $prev_rec->{$k} : undef) }
        $put->('retype_prev', undef);
        $put->('TYPE', 'BASE');
        $put->('retyped_by', $by);
        $put->('retyped_at', $stamp);
        $put->('STATE', (defined $prev_rec->{STATE} && !ref $prev_rec->{STATE} && length $prev_rec->{STATE}) ? $prev_rec->{STATE} : 'NETWORK_BOOT');
    }
    my @changes;
    for my $k (@order) {
        my $old = $reg->host_exists($m, $k) ? ($k eq 'retype_prev' ? eval { $reg->host_get_json($m, $k) } : $get->($k)) : undef;
        my $nv = $new{$k};
        my $same = (!defined $old && !defined $nv) || (defined $old && defined $nv && !ref $old && !ref $nv && $old eq $nv);
        push @changes, { key => $k, old => $old, new => $nv } unless $same;
    }
    my %touched = map { $_->{key} => 1 } @changes;
    my @kept = grep { !$touched{$_} && $_ ne 'UPDATED' } sort $reg->host_list($m);

    my @steps = ("would remove ctrl-exec agent $agent (the pairing of the life the host leaves)",
        'would write the keys below; STATE last',
        'would leave the DHCP reservation and the DNS name as they are (address and name are kept)');
    my $res = { mac => $m, hostname => $name, fqdn => $agent, from => $fwd ? 'BASE' : 'BSL,BASE', to => $label, dry_run => $o{apply} ? 0 : 1,
                powered_off => $power, changes => \@changes, kept => \@kept, steps => \@steps, by => $by };
    return $res unless $o{apply};

    # apply: the agent registration first (a failure leaves the host as it was), then the keys, STATE last, then the event
    @steps = ();
    if (defined $self->_forget_cmd) {
        my ($rc, $out) = $self->_hook('agent', $agent);
        if ($rc == 0)    { push @steps, "removed ctrl-exec agent $agent" }
        elsif ($rc == 4) { push @steps, "no ctrl-exec agent registered as $agent" }
        else             { _fail('failed', "removing the ctrl-exec agent $agent failed (exit $rc); the host is as it was: $out") }
    }
    else { push @steps, "ctrl-exec agent $agent NOT removed: no forget hook (HPS_ONBOARD_FORGET_CMD)" }
    for my $c (@changes) {
        if (defined $c->{new}) { $reg->host_set($m, $c->{key}, $c->{new}) }
        else                   { $reg->host_unset($m, $c->{key}) if $reg->host_exists($m, $c->{key}) }
    }
    push @steps, "host $m is TYPE $label, STATE " . ($new{STATE} // '-') . ' (' . scalar(@changes) . ' key(s) changed, ' . scalar(@kept) . ' kept)';
    $res->{steps} = \@steps;
    eval {
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'node', subject => $name // $m, state => 'done',
            text => "hps-onboard retype: host $m ($agent) changed from TYPE $res->{from} to $label by $by, STATE " . ($new{STATE} // '-')
                . "; powered off: $power");
        1;
    };
    return $res;
}

# The starter and its repository for OS/release are synced and read back clean.
sub _starter_present ($self, $os, $ver) {
    my $rows = eval { HPS::Starter->new(resources => $self->{resources})->verify($os, $ver) };
    unless ($rows) {
        my $e = $@;
        _fail('refused', "No starter and repository for $os $ver on this IPS: " . (ref $e && $e->can('message') ? $e->message : $e)
            . " (hps-starter sync $os)");
    }
    my %kinds = map { $_->{kind} => 1 } @$rows;
    for my $k (qw(starter repository)) {
        _fail('refused', "No $k for $os $ver on this IPS (hps-starter sync $os)") unless $kinds{$k};
    }
    for my $r (@$rows) {
        _fail('refused', "The $r->{kind} for $os $ver does not verify: " . join('; ', @{ $r->{bad} })
            . " (hps-starter verify $os --release $ver)") if @{ $r->{bad} };
    }
    return 1;
}

# Printed, never run: what an operator does for the change to take effect.
sub _boot_mode_steps ($self, $m) {
    my $name = $self->{registry}->host_get($m, 'HOSTNAME') // $m;
    return [
        'The change takes effect at the next boot of the host; it does not reboot it or stop anything.',
        "hps-workload drain $name           # stops or suspends the guests, marks the host not placeable",
        "hps-node power-off $name           # graceful: guests, mirrors, targets and pools stop first",
        "hps-bmc on $name                   # power on; the host netboots in the new mode",
        "hps-workload undrain $name         # after it has paired and storage is up",
    ];
}

#--- a machine HPS does not boot: register by hand, open its pairing window --------------------------
# add($mac, {type, hostname, ip}): a host record for a machine HPS does not netboot (a plain Debian
# "bootstrap layer" host): STATE=UNMANAGED, the address and name an operator chose, checked against
# the same records the network hook allocates from (host keys IP and HOSTNAME, the IPS address, the
# DHCP reservation file, workload NIC rows, unexpired leases; an address in network_reserved is
# accepted when nothing else holds it, and stays reserved) so DHCP and DNS never
# hand the address or the name to anything else. The DHCP and DNS files are regenerated through the
# hook (hps-forget-hook.sh dns-dhcp). Only the roles in %ADD_TYPES may be given.
# pair_open($host, seconds => N): the operator opens the host's pairing window; see below.

my %ADD_TYPES = (BSL => 'a bootstrap layer host (a plain Debian machine HPS does not boot)',
                  BASE => 'only with BSL (--type BSL,BASE): the bootstrap layer host that also runs the machines of the cluster itself');
our ($PAIR_MIN, $PAIR_MAX) = (60, 600);    # the job runner and the dispatcher stop at 600 s (HPS::Jobs)

sub _ip_int ($ip) {
    return unless defined $ip && $ip =~ /\A(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\z/;
    return if grep { $_ > 255 } ($1, $2, $3, $4);
    return ($1 << 24) | ($2 << 16) | ($3 << 8) | $4;
}

sub _int_ip ($n) { return join '.', map { ($n >> $_) & 255 } (24, 16, 8, 0) }

# _cluster_val($key): the active cluster's value, quotes stripped, or undef.
sub _cluster_val ($self, $key) {
    my $reg = $self->{registry};
    my $c = $reg->active_cluster;
    return unless $reg->cluster_exists($c, $key);
    my $v = $reg->cluster_get($c, $key);
    return unless defined $v;
    $v =~ s/\A\s*"|"\s*\z//g;
    return $v;
}

# The addresses and names something already holds, other than host $m itself:
# {ips => {ip => why}, names => {label => why}}.
sub _held ($self, $m) {
    my $reg = $self->{registry};
    my (%ips, %names);
    my $dhcp = $self->_cluster_val('network_dhcp_ip');
    $ips{$dhcp} = 'the boot server (network_dhcp_ip)' if defined $dhcp && length $dhcp;
    $names{ips} = 'the boot server (ips)';
    # network_reserved is not a holder: it keeps the allocator off an address so that an operator can
    # give it to a chosen machine (--ip); any other holder of the address still refuses it.
    for my $h (sort $reg->host_list_all) {
        next if $h eq $m;
        my $label = $reg->host_exists($h, 'HOSTNAME') ? HPS::Registry::short_name($reg->host_get($h, 'HOSTNAME')) : undef;
        my $who = "host $h" . (defined $label && length $label ? " ($label)" : '');
        $names{$label} = $who if defined $label && length $label;
        for my $k ('IP', map { "storage${_}_ip" } 0 .. 7) {
            next unless $reg->host_exists($h, $k);
            my $v = $reg->host_get($h, $k);
            $ips{$v} = $who if defined $v && length $v;
        }
    }
    my $services = $reg->cluster_dir($reg->active_cluster) . '/services';
    if (open(my $fh, '<', "$services/dhcp_addresses")) {
        while (my $l = <$fh>) {
            chomp $l;
            next if $l =~ /^\s*(?:#|$)/;
            my (undef, $ip, $name) = split /,/, $l, 3;
            $ips{$ip} //= 'a DHCP reservation' if defined $ip && length $ip;
            $names{ lc $name } //= 'a DHCP reservation' if defined $name && length $name;
        }
        close $fh;
    }
    if (open(my $fh, '<', "$services/workload_hosts")) {
        while (my $l = <$fh>) {
            my ($kind, @f) = split ' ', $l;
            next unless defined $kind;
            if ($kind eq 'host' && @f >= 3) { $ips{ $f[1] } //= 'a workload NIC'; $names{ $f[2] } //= 'a workload NIC' }
            elsif ($kind eq 'wild' && @f >= 2) { $names{ $f[0] } //= 'a workload name'; $ips{ $f[1] } //= 'a workload name' }
        }
        close $fh;
    }
    return { ips => \%ips, names => \%names };
}

# An unexpired dnsmasq lease of $ip held by a MAC other than $m: that MAC, else undef.
sub _leased_to_other ($self, $ip, $m) {
    my $file = $ENV{HPS_DNSMASQ_LEASES} // '/var/lib/misc/dnsmasq.leases';
    open(my $fh, '<', $file) or return;
    my $now = $self->{now}->();
    while (my $l = <$fh>) {
        my ($exp, $lmac, $lip) = split ' ', $l;
        next unless defined $lip && $lip eq $ip && $exp =~ /\A[0-9]+\z/;
        next unless $exp == 0 || $exp > $now;
        (my $n = lc $lmac) =~ tr/://d;
        return $lmac if $n ne $m;
    }
    return;
}

sub add ($self, $mac, $a) {
    my $reg = $self->{registry};
    my $m = eval { HPS::Registry::normalise_mac($mac) };
    _fail('usage', 'Invalid MAC address: ' . ($mac // '')) unless defined $m;
    _fail('usage', "MAC address $mac is a group (multicast) or all-zero address and cannot be a host's")
        if hex(substr($m, 0, 2)) & 1 || $m eq '000000000000';

    # the type: only roles that may be registered by hand
    my $type = $a->{type};
    _fail('usage', 'type is required (--type BSL)') unless defined $type && length $type;
    my (%seen, @t);
    for my $t (split /,/, $type, -1) {
        _fail('usage', "type '$t' cannot be registered by hand; the roles that can: "
            . join(', ', map { "$_ ($ADD_TYPES{$_})" } sort keys %ADD_TYPES)) unless $ADD_TYPES{$t};
        _fail('usage', "type '$t' given twice") if $seen{$t}++;
        push @t, $t;
    }
    _fail('usage', "type '$type': BASE is registered by hand only together with BSL (--type BSL,BASE), and takes no other role")
        if $seen{BASE} && (!$seen{BSL} || @t != 2);

    my $name = $a->{hostname};
    _fail('usage', 'hostname is required (--hostname NAME)') unless defined $name && length $name;
    _fail('usage', "hostname '" . ($name =~ s/[^A-Za-z0-9._-]/?/gr) . "' must be one host label: a-z 0-9 and -, 1 to 63 characters, not starting or ending with -")
        unless $name =~ /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i;
    my $label = lc $name;
    my $fqdn = eval { HPS::Registry::fqdn_of($label, $reg->cluster_dns_domain) };
    _fail('usage', 'hostname ' . ($@ =~ s/\s+\z//r)) unless defined $fqdn;

    my $ip = $a->{ip};
    _fail('usage', 'ip is required (--ip A.B.C.D)') unless defined $ip && length $ip;
    my $n = _ip_int($ip);
    _fail('usage', "address '" . ($ip =~ s/[^0-9.]/?/gr) . "' is not a dotted IPv4 address") unless defined $n;

    # the provisioning network
    my $cidr = $self->_cluster_val('network_cidr');
    _fail('notfound', 'The cluster has no network_cidr: its provisioning network is not defined') unless defined $cidr && length $cidr;
    my ($cnet, $plen) = $cidr =~ m{\A([0-9.]+)/([0-9]{1,2})\z} ? ($1, $2) : ();
    my $base = defined $cnet ? _ip_int($cnet) : undef;
    _fail('failed', "The cluster's network_cidr '$cidr' cannot be read") unless defined $base && $plen >= 8 && $plen <= 30;
    my $mask = (0xFFFFFFFF << (32 - $plen)) & 0xFFFFFFFF;
    my ($lo, $hi) = ($base & $mask, ($base & $mask) | (~$mask & 0xFFFFFFFF));
    _fail('refused', "Address $ip is outside the provisioning network $cidr") if $n < $lo || $n > $hi;
    _fail('refused', "Address $ip is the network or broadcast address of $cidr") if $n == $lo || $n == $hi;

    # what is taken
    _fail('refused', "MAC $m is already in the registry" . ($reg->host_exists($m) ? '' : ' (as another MAC of host ' . $reg->mac_index->{$m} . ')'))
        if defined $reg->mac_index->{$m};
    my $held = $self->_held($m);
    _fail('refused', "Address $ip is already held by $held->{ips}{$ip}") if exists $held->{ips}{$ip};
    _fail('refused', "Name $label is already held by $held->{names}{$label}") if exists $held->{names}{$label};
    if (defined(my $lm = $self->_leased_to_other($ip, $m))) {
        _fail('refused', "Address $ip is leased to $lm by the DHCP server; give another address or wait for the lease to end");
    }

    my @notes;
    my ($s, $e) = map { $self->_cluster_val($_) } qw(network_static_start network_static_end);
    my ($sn, $en) = (_ip_int($s), _ip_int($e));
    push @notes, "address $ip is outside the static range $s-$e; dnsmasq's reservation for it keeps it from other machines"
        if defined $sn && defined $en && ($n < $sn || $n > $en);

    # write; STATE last, so a half-written record is never UNMANAGED
    my $by = HPS::Event::acting_user('unknown');
    $reg->host_set($m, 'IP', $ip);
    $reg->host_set($m, 'NETMASK', _int_ip($mask));
    $reg->host_set($m, 'HOSTNAME', $label);
    $reg->host_set($m, 'TYPE', join(',', @t));
    $reg->host_set($m, 'added_by', $by);
    $reg->host_set($m, 'added_at', $reg->timestamp);
    # a host added by hand is not deployed yet: until deploy-boot --off its boot requests are held, never answered with
    # its (blank) disk (ipxe_layer_undeployed). A host added before this key existed has none and boots from its disk.
    $reg->host_set($m, 'deploy_pending', 'true');
    $reg->host_set($m, 'STATE', 'UNMANAGED');
    my @steps = ("registered host $m: $fqdn $ip type " . join(',', @t) . ' state UNMANAGED (HPS does not boot it)');

    if (defined $self->_forget_cmd) {
        my ($rc, $out) = $self->_hook('dns-dhcp');
        if ($rc != 0) {
            $reg->host_remove($m);
            _fail('failed', "regenerating the DHCP and DNS files failed (exit $rc), so the host is not registered: $out");
        }
        push @steps, 'regenerated DHCP and DNS files, dnsmasq reloaded';
    }
    else { push @steps, 'DHCP and DNS files NOT regenerated: no hook (HPS_ONBOARD_FORGET_CMD)' }
    eval {
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'node', subject => $label, state => 'created',
            text => "hps-onboard add: host $m registered by $by: $fqdn $ip type " . join(',', @t) . ' state UNMANAGED');
        1;
    };
    return { mac => $m, hostname => $label, fqdn => $fqdn, ip => $ip, type => join(',', @t), state => 'UNMANAGED',
             added_by => $by, steps => \@steps, notes => \@notes };
}

# pair_window($mac): the hand-opened pairing window of a host (host keys pair_open_at, pair_open_by,
# pair_open_seconds, pair_open_used_at): {state => none|open|used|expired, opened_at, by, seconds, ends_at, left,
# used_at}. open: inside its seconds and not used; used: a pairing used it; expired: its seconds are over.
sub pair_window ($self, $m) {
    my $reg = $self->{registry};
    my $get = sub ($k) { my $v = $reg->host_exists($m, $k) ? $reg->host_get($m, $k) : undef; $v =~ s/\s+\z// if defined $v; $v };
    my $at = $get->('pair_open_at');
    return { state => 'none' } unless defined $at && $at =~ /\A[0-9]+\z/;
    my $secs = $get->('pair_open_seconds');
    $secs = 0 unless defined $secs && $secs =~ /\A[0-9]+\z/;
    my $now  = $self->{now}->();
    my $left = $at + $secs - $now;
    my $used = $get->('pair_open_used_at');
    my $state = defined $used && length $used ? 'used' : $left > 0 && $now >= $at ? 'open' : 'expired';
    return { state => $state, opened_at => $at + 0, by => $get->('pair_open_by'), seconds => $secs + 0, ends_at => $at + $secs,
             left => ($left > 0 ? $left : 0), used_at => (defined $used && length $used ? $used : undef) };
}

# pair_open($host, seconds => N): open the pairing window of an UNMANAGED host (a MAC or a name). Every other
# state pairs when it boots. Clears the previous pairing marks as the boot path does (nixos_pairing_boot_begin),
# sets the keys that stand for the boot event, and opens the dispatcher's window through the hook
# (hps-forget-hook.sh pair-window N). When the dispatcher's window does not open, the keys are taken back.
# Returns {mac, hostname, fqdn, seconds, ends_at, by}.
sub pair_open ($self, $host, %o) {
    my $reg = $self->{registry};
    my $m = $self->_label_host($host);
    my $secs = $o{seconds};
    $secs = $ENV{CTRL_EXEC_PAIR_WINDOW} // 300 unless defined $secs;
    _fail('usage', "seconds '$secs' must be a whole number from $PAIR_MIN to $PAIR_MAX")
        unless $secs =~ /\A[0-9]{1,4}\z/ && $secs >= $PAIR_MIN && $secs <= $PAIR_MAX;
    my $state = $reg->host_get($m, 'STATE');
    $state = '(none)' unless defined $state && length $state;
    _fail('refused', "Host $m is in state $state: only a host registered by hand (STATE UNMANAGED) has its pairing window opened by an operator; "
        . 'a host that HPS boots pairs when it boots (its window starts when it has fetched its boot image)')
        unless $state eq 'UNMANAGED';
    my ($ip, $name) = map { $reg->host_exists($m, $_) ? $reg->host_get($m, $_) : undef } qw(IP HOSTNAME);
    _fail('refused', "Host $m has no registered address or name, so a pairing request cannot be bound to it; register it with hps-onboard add")
        unless defined $ip && length $ip && defined $name && length $name;
    my $fqdn = eval { $self->agent_name($m) };
    _fail('refused', "Host $m has no usable FQDN: " . ($@ =~ s/\s+\z//r)) unless defined $fqdn;
    _fail('refused', 'no pairing hook: set HPS_ONBOARD_FORGET_CMD (scripts/hps-forget-hook.sh); the dispatcher window cannot be opened') unless defined $self->_forget_cmd;

    my $by  = HPS::Event::acting_user('unknown');
    my $now = $self->{now}->();
    for my $k (qw(ctrl_exec_paired_at ctrl_exec_paired pair_open_used_at)) {
        $reg->host_unset($m, $k) if $reg->host_exists($m, $k);
    }
    $reg->host_set($m, 'pair_open_by', $by);
    $reg->host_set($m, 'pair_open_seconds', $secs);
    $reg->host_set($m, 'pair_open_at', $now);
    my ($rc, $out) = $self->_hook('pair-window', $secs);
    if ($rc != 0) {
        $reg->host_unset($m, $_) for qw(pair_open_at pair_open_by pair_open_seconds);
        $out =~ s/\s+\z//;
        _fail('failed', "the dispatcher's pairing window did not open (exit $rc), so none is open for $m: $out");
    }
    eval {
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'pairing', subject => $m, state => 'requested',
            text => "hps-onboard pair-open: window for host $m ($fqdn) opened by $by for ${secs}s");
        1;
    };
    return { mac => $m, hostname => $name, fqdn => $fqdn, seconds => $secs + 0, ends_at => $now + $secs, by => $by };
}

#--- forgetting a host -------------------------------------------------------------
# forget($mac, dry_run => 0|1): remove a host that will not come back (each
# nested-node run boots a VM with a new MAC, so the registry otherwise keeps
# every one). Refuses a host with storage exports, a pool or workloads recorded.
# Then, in this order, so a failure leaves the host in the
# registry for a second try: the ctrl-exec agent registration is removed, the
# registry host is removed, the DHCP/DNS files are regenerated. The IPS-side
# steps are the program in $HPS_ONBOARD_FORGET_CMD (scripts/hps-forget-hook.sh):
# `agent <fqdn>` and `dns-dhcp`; without it they are reported as not done.
# Returns {mac, hostname, fqdn, dry_run, steps => [text...]}, one line per removal.

sub _forget_cmd ($self) {
    my $cmd = $self->{forget_cmd} // $ENV{HPS_ONBOARD_FORGET_CMD};
    return (defined $cmd && length $cmd) ? $cmd : undef;
}

# _hook($verb, @args): run the forget hook; (rc, output).
sub _hook ($self, $verb, @args) {
    my $cmd = $self->_forget_cmd or return (undef, '');
    my $pid = open(my $out, '-|') // _fail('failed', "cannot run $cmd: $!");
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        exec($cmd, $verb, @args) or POSIX::_exit(127);
    }
    my $text = do { local $/; <$out> };
    close $out;
    return ($? >> 8, $text // '');
}

# The agent name a host registers under: its FQDN, or the FQDN of hps-<mac> for
# a host that has no HOSTNAME yet (what hps-node-init names such a node).
sub agent_name ($self, $mac) {
    my $reg = $self->{registry};
    my $name = $reg->host_get($mac, 'HOSTNAME');
    $name = "hps-$mac" unless defined $name && length $name;
    return HPS::Registry::fqdn_of($name, $reg->cluster_dns_domain);
}

# Every value of a key named host or compute_host in a decoded structure.
sub _host_refs ($v, $out = []) {
    if (ref $v eq 'HASH') {
        for my $k (sort keys %$v) {
            if (($k eq 'host' || $k eq 'compute_host') && defined $v->{$k} && !ref $v->{$k}) { push @$out, $v->{$k} }
            else { _host_refs($v->{$k}, $out) }
        }
    }
    elsif (ref $v eq 'ARRAY') { _host_refs($_, $out) for @$v }
    return $out;
}

# Names of the workloads with an instance record that names this host (by MAC,
# label or FQDN). A destroyed workload keeps only its definition file and is not
# a reason to keep the host.
sub workloads_on ($self, $mac) {
    my $reg = $self->{registry};
    my $cluster = $reg->active_cluster;
    my $label = HPS::Registry::short_name($reg->host_get($mac, 'HOSTNAME'));
    my @found;
    for my $key (grep { /^workload_[a-z][a-z0-9-]*\z/ && !/_destroyed\z/ } $reg->cluster_list($cluster)) {
        my $rec = $reg->cluster_get_json($cluster, $key);
        next unless ref $rec eq 'HASH';
        my $hit = 0;
        for my $ref (@{ _host_refs($rec) }) {
            my $m = eval { HPS::Registry::normalise_mac($ref) };
            if ((defined $m && $m eq $mac) || (length $label && HPS::Registry::short_name($ref) eq $label)) { $hit = 1; last }
        }
        (my $name = $key) =~ s/^workload_//;
        push @found, $name if $hit;
    }
    return @found;
}

# _forget_refusals($mac, $force): (\@why, \@discard). @why are the reasons forget is
# refused. With $force the recorded pool is no reason but a thing forget discards
# (hps-onboard forget --force, owner ruling 2026-11-16); storage exports and
# workloads still refuse: other hosts' targets and the workload records depend on them.
sub _forget_refusals ($self, $mac, $force = 0) {
    my $reg = $self->{registry};
    my (@why, @discard);
    my $ex = $reg->host_exists($mac, 'storage_exports') ? $reg->host_get_json($mac, 'storage_exports') : undef;
    push @why, 'storage exports are recorded (' . scalar(@$ex) . ')' if ref $ex eq 'ARRAY' && @$ex;
    my $pool = $reg->host_get($mac, 'storage_pool');
    if (defined $pool && length $pool) {
        if ($force) { push @discard, "recorded pool entry $pool" }
        else        { push @why, "a pool is recorded ($pool); --force forgets the host and discards it" }
    }
    my @wl = $self->workloads_on($mac);
    push @why, 'workloads are recorded (' . join(', ', @wl) . ')' if @wl;
    return (\@why, \@discard);
}

sub forget ($self, $mac, %opt) {
    my $reg = $self->{registry};
    my $m = $self->_host_key($mac);
    _fail('notfound', "No such host: $mac") unless $reg->host_exists($m);
    my $hostname = $reg->host_get($m, 'HOSTNAME');
    my $agent = eval { $self->agent_name($m) };
    _fail('refused', "Host $m has no usable FQDN: $@") unless defined $agent;
    my @freed = $reg->host_macs($m);
    my ($why, $discard) = $self->_forget_refusals($m, $opt{force});
    _fail('refused', "Host $m is not forgotten: " . join('; ', @$why)) if @$why;

    my @steps;
    my $res = { mac => $m, hostname => $hostname, fqdn => $agent, dry_run => $opt{dry_run} ? 1 : 0, force => $opt{force} ? 1 : 0, steps => \@steps };
    if ($opt{dry_run}) {
        push @steps, "would remove ctrl-exec agent $agent";
        push @steps, "would remove registry host $m" . (defined $hostname ? " ($hostname)" : '');
        push @steps, "would discard $_" for @$discard;
        push @steps, 'would free MACs ' . join(', ', @freed) if @freed > 1;
        push @steps, 'would regenerate DHCP and DNS files and reload dnsmasq';
        return $res;
    }
    if (defined $self->_forget_cmd) {
        my ($rc, $out) = $self->_hook('agent', $agent);
        if ($rc == 0)    { push @steps, "removed ctrl-exec agent $agent" }
        elsif ($rc == 4) { push @steps, "no ctrl-exec agent registered as $agent" }
        else             { _fail('failed', "removing the ctrl-exec agent $agent failed (exit $rc); the host is still in the registry: $out") }
    }
    else { push @steps, "ctrl-exec agent $agent NOT removed: no forget hook (HPS_ONBOARD_FORGET_CMD)" }

    $reg->host_remove($m);
    push @steps, "removed registry host $m" . (defined $hostname ? " ($hostname)" : '');
    push @steps, "discarded $_" for @$discard;
    push @steps, 'freed MACs ' . join(', ', @freed) if @freed > 1;

    if (defined $self->_forget_cmd) {
        my ($rc, $out) = $self->_hook('dns-dhcp');
        _fail('failed', "the host and its agent are removed, but regenerating the DHCP and DNS files failed (exit $rc): $out")
            if $rc != 0;
        push @steps, 'regenerated DHCP and DNS files, dnsmasq reloaded';
    }
    else { push @steps, 'DHCP and DNS files NOT regenerated: no forget hook (HPS_ONBOARD_FORGET_CMD)' }
    return $res;
}

# prune_agents(dry_run => 0|1): remove the ctrl-exec agent registrations that are
# not the agent of a registry host. A registry host's agent is the one under its
# FQDN (agent_name); everything else is stale: stale-* records, duplicates such as
# an old short-name or hps-<mac> registration of a host now known by name, and
# agents of hosts that were forgotten. Returns {keep, stale, removed, failed}.
sub prune_agents ($self, %opt) {
    my $reg = $self->{registry};
    defined $self->_forget_cmd or _fail('refused', 'no forget hook: set HPS_ONBOARD_FORGET_CMD (scripts/hps-forget-hook.sh)');
    my %keep;
    for my $mac ($reg->host_list_all) {
        my $n = eval { $self->agent_name($mac) };
        $keep{$n} = $mac if defined $n;
    }
    # The IPS's own agent (ips-admin, ips.<domain>) is no registry host. Pruning
    # it cut the operator API off at every lab chain run (2026-11-11: "unknown
    # agent: not a registered agent: ips.lab.hps" until the next IPS start).
    my $dom = eval { $reg->cluster_dns_domain };
    $keep{"ips.$dom"} = 'ips' if defined $dom && length $dom;
    my ($rc, $out) = $self->_hook('agents');
    _fail('failed', "listing the dispatcher's agents failed (exit $rc): $out") if $rc != 0;
    my (@have, @stale, @kept);
    @have = grep { length } map { s/\s+//gr } split /\n/, $out;
    for my $a (sort @have) { push @{ $keep{$a} ? \@kept : \@stale }, $a }
    my (@removed, @failed);
    unless ($opt{dry_run}) {
        for my $a (@stale) {
            my ($r, $o) = $self->_hook('agent', $a);
            if ($r == 0 || $r == 4) { push @removed, $a } else { push @failed, "$a (exit $r)" }
        }
    }
    return { keep => \@kept, stale => \@stale, removed => \@removed, failed => \@failed, dry_run => $opt{dry_run} ? 1 : 0 };
}

#--- audit presentation -------------------------------------------------------
# render_audit($audit): the hps-audit/1 document as text for a sysadmin.
# Pure function (no registry); missing parts print as "unknown".

sub _unk ($v) { return (defined $v && length $v) ? $v : 'unknown' }

sub _lscpu_field ($cpu, $name) {
    return unless ref $cpu eq 'HASH' && ref $cpu->{lscpu} eq 'ARRAY';
    for my $e (@{ $cpu->{lscpu} }) {
        next unless ref $e eq 'HASH' && defined $e->{field};
        (my $f = $e->{field}) =~ s/:\s*$//;
        return $e->{data} if $f eq $name;
    }
    return;
}

sub _audit_dmi ($a) {
    my $d = ref $a->{dmi} eq 'HASH' ? $a->{dmi} : {};
    return "Machine\n"
        . "  Vendor:  " . _unk($d->{sys_vendor}) . "\n"
        . "  Product: " . _unk($d->{product_name}) . "\n"
        . "  Serial:  " . _unk($d->{product_serial}) . "\n";
}

sub _audit_cpu_mem ($a) {
    my $model   = _lscpu_field($a->{cpu}, 'Model name');
    my $sockets = _lscpu_field($a->{cpu}, 'Socket(s)');
    my $cpus    = _lscpu_field($a->{cpu}, 'CPU(s)');
    my $kb = ref $a->{memory} eq 'HASH' ? $a->{memory}{MemTotal} : undef;
    my $gib = (defined $kb && $kb =~ /^\d+$/) ? sprintf('%.1f GiB', $kb / 1048576) : 'unknown';
    return "CPU and memory\n"
        . "  CPU:    " . _unk($model) . ", sockets " . _unk($sockets) . ", logical CPUs " . _unk($cpus) . "\n"
        . "  Memory: $gib\n";
}

# PCI storage controllers named from `lspci -k -mm` lines.
sub _pci_storage ($a) {
    my @names;
    for my $line (split /\n/, (defined $a->{pci} && !ref $a->{pci} ? $a->{pci} : '')) {
        my ($slot, @q) = $line =~ /^(\S+)\s+"([^"]*)"\s+"([^"]*)"\s+"([^"]*)"/ or next;
        next unless $q[0] =~ /RAID|SAS|SATA|Serial Attached|Non-Volatile|Mass storage|SCSI/i;
        push @names, "$slot $q[1] $q[2] ($q[0])";
    }
    return @names;
}

my $PCI_ADDR_RE = qr/^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/i;
my %SMART_ARRAY_DRIVER = (hpsa => 1, smartpqi => 1);

# Disks (lsblk type disk) as [{name, model}].
sub _lsblk_disks ($a) {
    my $bd = ref $a->{block} eq 'HASH' && ref $a->{block}{blockdevices} eq 'ARRAY' ? $a->{block}{blockdevices} : [];
    return grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'disk' } @$bd;
}

# The Smart Array driver (hpsa/smartpqi) bound to a PCI device, or undef:
# a PCI address in /sys/bus/pci/drivers/<drv>/, else a SCSI host whose
# proc_name is that driver.
sub _smart_array_driver ($a) {
    my $sc = ref $a->{storage_controllers} eq 'HASH' ? $a->{storage_controllers} : {};
    my $drv = ref $sc->{pci_drivers} eq 'HASH' ? $sc->{pci_drivers} : {};
    for my $name (sort keys %SMART_ARRAY_DRIVER) {
        my $list = $drv->{$name};
        next unless ref $list eq 'ARRAY';
        my @bound = grep { defined && /$PCI_ADDR_RE/ } @$list;
        return "$name bound to " . join(', ', @bound) if @bound;
    }
    for my $h (ref $sc->{scsi_hosts} eq 'ARRAY' ? @{ $sc->{scsi_hosts} } : ()) {
        next unless ref $h eq 'HASH' && defined $h->{driver} && $SMART_ARRAY_DRIVER{ $h->{driver} };
        return "$h->{driver} SCSI host " . ($h->{host} // '?');
    }
    return;
}

# Controller mode from the evidence available. Returns {verdict, evidence[]}.
#   RAID    any LOGICAL VOLUME disk, or a host reporting hba_mode_enabled=0
#   HBA     a host reports hba_mode_enabled=1, or (Smart Array driver bound,
#           no LOGICAL VOLUME, at least one disk with a native vendor model)
#   UNKNOWN otherwise
# hpsa on some firmware reports no hba_mode_enabled file at all, so the second
# HBA rule is what identifies the common case.
sub controller_verdict ($a) {
    my $sc = ref $a->{storage_controllers} eq 'HASH' ? $a->{storage_controllers} : {};
    my @hosts = grep { ref $_ eq 'HASH' } (ref $sc->{scsi_hosts} eq 'ARRAY' ? @{ $sc->{scsi_hosts} } : ());
    my @hba1 = grep { defined $_->{hba_mode_enabled} && $_->{hba_mode_enabled} eq '1' } @hosts;
    my @hba0 = grep { defined $_->{hba_mode_enabled} && $_->{hba_mode_enabled} eq '0' } @hosts;
    my @disks = _lsblk_disks($a);
    my @lv = grep { ($_->{model} // '') =~ /LOGICAL VOLUME/i } @disks;
    my $lv = (@lv || $sc->{raid_mode_indicator}) ? 1 : 0;
    my @native = grep { defined $_->{model} && length $_->{model} && $_->{model} !~ /LOGICAL VOLUME/i } @disks;
    my $driver = _smart_array_driver($a);

    my @ev;
    push @ev, 'hba_mode_enabled=1 on ' . join(', ', map { $_->{host} // '?' } @hba1) if @hba1;
    push @ev, 'hba_mode_enabled=0 on ' . join(', ', map { $_->{host} // '?' } @hba0) if @hba0;
    push @ev, 'a LOGICAL VOLUME disk is present' if $lv;

    if ($lv || @hba0) {
        push @ev, 'hba_mode_enabled=1 is also reported: conflicting evidence, treated as RAID' if @hba1;
        return { verdict => 'RAID', evidence => \@ev };
    }
    return { verdict => 'HBA', evidence => \@ev } if @hba1;
    if ($driver && @native) {
        my %seen;
        my @models = grep { !$seen{$_}++ } map { $_->{model} } @native;
        push @ev, "driver $driver; no LOGICAL VOLUME disk; native disk model(s): " . join(', ', @models)
                . ' (inferred: no hba_mode_enabled attribute was reported)';
        return { verdict => 'HBA', evidence => \@ev };
    }
    push @ev, $driver ? "driver $driver but no disk with a native model is visible" : 'no Smart Array driver binding found';
    return { verdict => 'UNKNOWN', evidence => \@ev };
}

sub _audit_controllers ($a) {
    my $sc = ref $a->{storage_controllers} eq 'HASH' ? $a->{storage_controllers} : {};
    my $out = "Storage controllers\n";
    $out .= "  PCI: $_\n" for _pci_storage($a);
    my @hosts = ref $sc->{scsi_hosts} eq 'ARRAY' ? @{ $sc->{scsi_hosts} } : ();
    my $reported = 0;
    for my $h (@hosts) {
        next unless ref $h eq 'HASH';
        my $m = $h->{hba_mode_enabled};
        $reported = 1 if defined $m;
        my $word = !defined $m ? 'mode not reported'
                 : $m eq '1'   ? 'HBA mode'
                 : $m eq '0'   ? 'RAID mode - NOT acceptable, see brief'
                 :               "mode value '$m'";
        my @extra = map { "$_ $h->{$_}" } grep { defined $h->{$_} && length $h->{$_} } qw(transport_mode firmware_revision);
        $out .= '  ' . _unk($h->{host}) . ' (' . _unk($h->{driver}) . "): $word" . (@extra ? ' [' . join(', ', @extra) . ']' : '') . "\n";
    }
    $out .= "  No controller reported hba_mode_enabled.\n" unless $reported;
    $out .= "  A LOGICAL VOLUME disk is present: controller in RAID mode - NOT acceptable, see brief\n"
        if $sc->{raid_mode_indicator};
    my $v = controller_verdict($a);
    my $text = $v->{verdict} eq 'RAID' ? 'RAID mode detected'
             : $v->{verdict} eq 'HBA'  ? 'HBA mode'
             :                           'unknown (no RAID indicator, no HBA evidence)';
    $out .= "  Verdict: $text\n";
    $out .= "    evidence: $_\n" for @{ $v->{evidence} };
    return $out;
}

# Kernel messages from hpsa about devices it added, removed, masked or skipped:
# the usual reason a drive the iLO reports healthy is absent from the OS.
sub _audit_hidden_drives ($a) {
    my $dm = ref $a->{dmesg} eq 'ARRAY' ? $a->{dmesg} : [];
    my @hit = grep { defined && !ref && /hpsa.*(?:scsi|dev|added|removed|masked|unknown|skip)/i } @$dm;
    return '' unless @hit;
    @hit = @hit[ ($#hit >= 11 ? $#hit - 11 : 0) .. $#hit ];
    return "Drives the OS cannot see (last " . scalar(@hit) . " hpsa kernel messages about devices)\n"
         . join('', map { "  $_\n" } @hit);
}

# by-id names per kernel device name, from `ls -l /dev/disk/by-id` text.
sub _by_id_map ($text) {
    my %map;
    for my $line (split /\n/, (defined $text && !ref $text ? $text : '')) {
        next unless $line =~ /\s(\S+)\s+->\s+\.\.\/\.\.\/(\S+)\s*$/;
        push @{ $map{$2} }, $1;
    }
    return \%map;
}

sub _best_by_id ($names) {
    my @n = grep { !/-part\d+$/ } @{ $names // [] };
    my ($pref) = grep { /^(?:ata|scsi|nvme|usb|virtio)-/ } @n;
    return $pref // $n[0] // '(none)';
}

# What an audit shows already on a disk: blkid signatures and zpool labels.
sub _disk_content ($name, $names, $a) {
    my @found;
    for my $line (split /\n/, (defined $a->{blkid} && !ref $a->{blkid} ? $a->{blkid} : '')) {
        next unless $line =~ m{^(/dev/\Q$name\E(?:p?\d+)?):\s*(.*)$};
        my ($dev, $rest) = ($1, $2);
        my ($type)  = $rest =~ /\bTYPE="([^"]*)"/;
        my ($label) = $rest =~ /\bLABEL="([^"]*)"/;
        push @found, "$dev " . ($type // 'signature') . (defined $label ? " label=$label" : '');
    }
    my $zp = defined $a->{zpool_import} && !ref $a->{zpool_import} ? $a->{zpool_import} : '';
    for my $block (split /(?=^\s*pool:\s)/m, $zp) {
        my ($pool) = $block =~ /^\s*pool:\s*(\S+)/m or next;
        my $hit = $block =~ m{\b\Q$name\E(?:p?\d+)?\b};
        $hit ||= grep { index($block, $_) >= 0 } @{ $names // [] };
        push @found, "zpool label: $pool" if $hit;
    }
    return @found;
}

sub _audit_disks ($a) {
    my $bd = ref $a->{block} eq 'HASH' && ref $a->{block}{blockdevices} eq 'ARRAY' ? $a->{block}{blockdevices} : [];
    my @disks = grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'disk' } @$bd;
    my $map = _by_id_map($a->{disk_by_id});
    my $out = "Disks\n";
    $out .= "  No disks reported.\n" unless @disks;
    for my $d (@disks) {
        my $name = $d->{name} // '';
        my $names = $map->{$name};
        $out .= "  /dev/disk/by-id/" . _best_by_id($names) . "\n";
        $out .= "    size " . _unk($d->{size}) . ", model " . _unk($d->{model}) . "\n";
        my @c = _disk_content($name, $names, $a);
        $out .= @c ? join('', map { "    content: $_\n" } @c) : "    content: none seen (no blkid or zpool signature)\n";
    }
    return $out;
}

sub _audit_nics ($a) {
    my $links = ref $a->{net} eq 'HASH' && ref $a->{net}{link} eq 'ARRAY' ? $a->{net}{link} : [];
    my $out = "Network interfaces\n";
    my $n = 0;
    for my $l (@$links) {
        next unless ref $l eq 'HASH';
        next if ($l->{link_type} // '') eq 'loopback' || ($l->{ifname} // '') eq 'lo';
        my $state = $l->{operstate} // 'UNKNOWN';
        my $flags = ref $l->{flags} eq 'ARRAY' ? $l->{flags} : [];
        $state .= ', link up' if grep { $_ eq 'LOWER_UP' } @$flags;
        $out .= '  ' . _unk($l->{ifname}) . '  ' . _unk($l->{address}) . "  $state\n";
        $n++;
    }
    $out .= "  None reported.\n" unless $n;
    return $out;
}

sub render_audit ($audit, %opt) {
    return "No audit data.\n" unless ref $audit eq 'HASH';
    # The structured list directly after Disks, the kernel messages it was read from under it as the raw evidence.
    my $disks = _audit_disks($audit) . HPS::HiddenDrives::render($audit, mac => $opt{mac});
    return join "\n", grep { length } _audit_dmi($audit), _audit_cpu_mem($audit),
        _audit_controllers($audit), $disks, _audit_hidden_drives($audit),
        _audit_nics($audit);
}

1;
