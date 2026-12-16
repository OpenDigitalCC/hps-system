package HPS::Bootstrap::Deploy;
# hps-bootstrap deploy: run bootstrap-deploy on a registered BSL host that is RAM-booted from the bootstrap image
# (ipxe_boot_debian), through ctrl-exec, with what the registry and the cluster know (docs/BOOTSTRAP.md, "Deployment").
# Dry run unless apply is given: the node script then runs its checks and prints the plan and changes nothing.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use JSON::PP ();
use HPS::Registry;
use HPS::Storage ();
use HPS::Generation ();
use HPS::Freeze ();
use HPS::Event ();
use HPS::Bootstrap::Resources ();
use File::Spec ();
use File::Temp ();
use Scalar::Util ();

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    return bless {
        resources => $res,
        registry  => $o{registry} // HPS::Registry->new,
        runner    => $o{runner} // HPS::Storage::Runner::HpsRun->new,
        system    => $o{system},
        scratch   => $o{scratch},
        resources_opts => $o{resources_opts},    # test hook: options of HPS::Bootstrap::Resources->new (sets_file, cache_file)
        move_opts => $o{move_opts},    # test hooks of HPS::Float::Move::run (out, sleep, push, root, stop_bound)
        logger    => $o{logger},       # sub ($level, $message): the event lines of ips_carry (default: logger -t hps)
    }, $class;
}

sub _log ($self, $level, $msg) {
    return $self->{logger}->($level, $msg) if $self->{logger};
    return if $ENV{HPS_NODE_NO_SYSLOG};
    local $SIG{__WARN__} = sub { };
    system('logger', '-t', 'hps', '-p', "local0.$level", "hps-bootstrap: $msg");
    return;
}

# host_mac($ref): the host key of a MAC or of a host name
sub host_mac ($self, $ref) {
    my $reg = $self->{registry};
    if ($ref =~ /^[0-9a-fA-F]{2}([:.-]?[0-9a-fA-F]{2}){5}$/) {
        my $m = $reg->resolve_mac($ref);
        return $m if $reg->host_exists($m);
        fail_with(4, "no host $ref in the registry (hps-onboard add --type BSL)");
    }
    my @hit = grep { (($reg->host_get($_, 'HOSTNAME') // '') eq $ref) } $reg->host_list_all;
    fail_with(4, "no host named $ref in the registry") unless @hit;
    fail_with(3, "more than one host is named $ref") if @hit > 1;
    return $hit[0];
}

sub published ($self, $want) {
    my $root = "$self->{resources}/bootstrap";
    my @all;
    if (opendir(my $dh, $root)) { @all = readdir $dh; closedir $dh }
    my @v = grep { /^[0-9a-f]{12}$/ && -f "$root/$_/manifest.json" } @all;
    if (defined $want) {
        fail_with(2, "--image is 12 hex digits: $want") unless $want =~ /^[0-9a-f]{12}$/;
        fail_with(4, "bootstrap/$want is not published (hps-bootstrap build)") unless grep { $_ eq $want } @v;
        return $want;
    }
    fail_with(4, 'no bootstrap image is published (hps-bootstrap build)') unless @v;
    my ($newest) = sort { (stat "$root/$b/manifest.json")[9] <=> (stat "$root/$a/manifest.json")[9] || $b cmp $a } @v;
    return $newest;
}

sub cluster_value ($self, $key) {
    my $reg = $self->{registry};
    my $v = eval { $reg->cluster_get($reg->active_cluster, $key) };
    return unless defined $v && length $v;
    $v =~ s/\A\s+|\s+\z//g;
    return $v;
}

# check_key_servers(\@urls, $host_name, $host_address): the URLs of Tang servers for KEY_SERVERS of bootstrap.conf, refused
# unless each is http://name or http://a.b.c.d with an optional :port, plain characters only, none twice, none this host.
sub check_key_servers ($self, $urls, $name, $addr) {
    my (@ok, %seen);
    my $own = defined $addr ? ($addr =~ s{/.*}{}r) : '';
    for my $u (@{ $urls // [] }) {
        fail_with(2, "--key-server is http://name.local or http://a.b.c.d[:port], the address of a Tang server: $u")
            unless defined $u && $u =~ m{\Ahttp://([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)(?::([0-9]{1,5}))?\z} && (!defined $2 || ($2 >= 1 && $2 <= 65535));
        my $h = lc $1;
        fail_with(2, "--key-server $u names this host: a host never lists itself")
            if $h eq 'localhost' || $h =~ /\A127\./ || $h eq $own || (defined $name && length $name && ($h eq lc $name || $h eq lc "$name.local"));
        fail_with(2, "--key-server $u is given twice") if $seen{$u}++;
        push @ok, $u;
    }
    return @ok;
}

# run(%o): host, boot_disks[], data_disks[], host_address, boot_nic_mac, gateway, host_name, image, ips, console, bridge,
# first_deployment, apply, no_nested, key_servers[], ips_image_archive, ips_image, ips_image_sha256. Returns { rc, stdout, stderr, args }.
sub run ($self, %o) {
    my $reg = $self->{registry};
    fail_with(2, '--host is required') unless defined $o{host} && length $o{host};
    fail_with(2, 'at least one --boot-disk is required') unless @{ $o{boot_disks} // [] };
    fail_with(2, '--host-address and --boot-nic-mac are required') unless $o{host_address} && $o{boot_nic_mac};
    my $mac = $self->host_mac($o{host});
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
    fail_with(3, "host $o{host} is not a bootstrap layer host (TYPE BSL; hps-onboard add --type BSL): its TYPE is '" . ($reg->host_get($mac, 'TYPE') // '') . "'")
        unless $type{BSL};
    my $ips = $o{ips} // $self->cluster_value('network_dhcp_ip') // fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)');
    my $ver = $self->published($o{image});
    my @args = ('--image-url', "http://$ips/bootstrap/$ver", '--ips', $ips, '--host-address', $o{host_address}, '--boot-nic-mac', lc $o{boot_nic_mac});
    push @args, map { ('--boot-disk', $_) } @{ $o{boot_disks} };
    push @args, map { ('--data-disk', $_) } @{ $o{data_disks} // [] };
    my $name = $o{host_name} // $reg->host_get($mac, 'HOSTNAME');
    push @args, '--host-name', $name if defined $name && length $name;
    push @args, '--host-gateway', $o{gateway} if $o{gateway};
    push @args, '--bridge', $o{bridge} if $o{bridge};
    # the console: the one asked for, else the host's registered boot_console (the key the RAM boot's kernel line uses), else the
    # script's default (ttyS0)
    my $console = $o{console} || $reg->host_get($mac, 'boot_console');
    push @args, '--console', $console if defined $console && $console =~ /\AttyS[0-3]\z/;
    push @args, '--no-nested' if $o{no_nested};
    push @args, '--first-deployment' if $o{first_deployment};
    if ($o{ips_image_archive}) {
        push @args, '--ips-image-archive', $o{ips_image_archive}, '--ips-image', $o{ips_image} // '', '--ips-image-sha256', $o{ips_image_sha256} // '';
    }
    push @args, map { ('--key-server', $_) } $self->check_key_servers($o{key_servers}, $name, $o{host_address});
    my $layout = $self->cluster_value('network_layout');
    push @args, '--network-layout', '-' if defined $layout;
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-deploy', args => \@args, (defined $layout ? (input => $layout) : ()));
    $self->slots_changed($mac) if $o{apply};
    return { %$r, args => \@args, mac => $mac, version => $ver };
}

# refuse_holder($mac, $name, force => 0|1): the rule that an update never names the host that holds the running boot server
# (plans/steps-12-14-design.md, "An update": the standby is updated first, the holder only after the boot server has moved to the other host;
# docs/BOOTSTRAP.md, "Updating the image"). The holder is the host the cluster key ips_active_host names (written by the boot server at its start).
# It is refused when at least one other float instance exists (HPS::State::float_instances: a state target whose host key ips_float is on), with the order
# to follow: update the warm ones first, then move the boot server (hps-bootstrap ips-float OTHER --move --apply) and update this host. A cluster
# with one layer host is not refused; neither is a host that is not the holder. force (--force-holder) overrides the rule.
sub refuse_holder ($self, $mac, $name, %o) {
    return if $o{force};
    my $active = $self->cluster_value('ips_active_host');
    return unless defined $active;
    return unless (defined $name && length $name && $active eq $name) || lc $active eq lc $mac;
    require HPS::State;
    my @others = grep { $_->{mac} ne $mac } HPS::State::float_instances($self->{registry});
    return unless @others;
    my $list = join(', ', map { $_->{name} } @others);
    fail_with(3, "host " . ($name // $mac) . " holds the boot server (ips_active_host): update the warm instance"
        . (@others > 1 ? 's' : '') . " first ($list: hps-bootstrap update " . $others[0]{name} . " --apply), then move the boot server to one of them "
        . "(hps-bootstrap ips-float " . $others[0]{name} . " --move --apply) and update " . ($name // $mac) . " last; --force-holder overrides this rule");
}

# update(%o): host, image (a published version, default the newest), apply, dry_run, rollback, force_holder. With apply the host named by the cluster
# key ips_active_host is refused while another state target exists (refuse_holder; force_holder overrides). A fixed call of the node script
# bootstrap-update on a registered host of TYPE BSL that runs from its disks: the image URL is the boot server's own, and the
# script writes the slot that is not running (no wipe, no reboot) or, with rollback, names the previous slot as the default again.
# Dry run unless apply. Returns { rc, stdout, stderr, args, mac, version }.
sub update ($self, %o) {
    my $reg = $self->{registry};
    fail_with(2, '--host is required') unless defined $o{host} && length $o{host};
    fail_with(2, '--apply and --dry-run do not go together') if $o{apply} && $o{dry_run};
    fail_with(2, '--rollback takes no --image') if $o{rollback} && defined $o{image};
    my $mac = $self->host_mac($o{host});
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
    fail_with(3, "host $o{host} is not a bootstrap layer host (TYPE BSL): its TYPE is '" . ($reg->host_get($mac, 'TYPE') // '') . "'")
        unless $type{BSL};
    my (@args, $ver);
    if ($o{rollback}) { @args = ('--rollback') }
    else {
        my $ips = $o{ips} // $self->cluster_value('network_dhcp_ip') // fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)');
        $ver = $self->published($o{image});
        @args = ('--image-url', "http://$ips/bootstrap/$ver");
    }
    push @args, '--apply' if $o{apply};
    $self->refuse_holder($mac, $reg->host_get($mac, 'HOSTNAME'), force => $o{force_holder}) if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-update', args => \@args);
    $self->slots_changed($mac) if $o{apply} && !$o{rollback};    # a rollback names the other slot as the default: the images stay
    return { %$r, args => \@args, mac => $mac, (defined $ver ? (version => $ver) : ()) };
}

# slots_changed($mac): an applied deploy or update may have written a slot, so the record of the images the slots hold
# (bootstrap_slots, written by disk_show) no longer says what they hold: it is taken away, whatever the exit code of the script,
# and hps-bootstrap image-prune refuses until disk-show has read the host again.
sub slots_changed ($self, $mac) {
    my $reg = $self->{registry};
    $reg->host_unset($mac, 'bootstrap_slots') if defined $reg->host_get_json($mac, 'bootstrap_slots');
    return;
}

# The fixed calls of the layer's key scripts, by the operator verbs state-key and key-server of hps-bootstrap: one script of
# the allowlist and one word of its own, never an argument of the operator's. The one exception is state-key servers: its
# arguments are 1 to 8 key server URLs, each of the form check_key_servers accepts, none twice, and nothing else. Another is
# state-key discard, which takes --apply or nothing (a dry run); state-key open takes no argument (never a recovery key). The last is
# key-server setup --port N (N from 1024 to 65535, digits only).
my %REMOTE = (
    'state-key'  => { script => 'state-key-remote',  words => [qw(check init status servers discard open)] },
    'key-server' => { script => 'key-server-remote', words => [qw(setup status)] },
);

# remote($verb, $host, $word, @urls): call that script on a registered host of TYPE BSL. @urls only with state-key servers
# (the URLs) and key-server setup (--port N).
# Returns { rc, stdout, stderr, mac }.
sub remote ($self, $verb, $host, $word, @urls) {
    my $r = $REMOTE{ $verb // '' } or fail_with(2, "no verb " . ($verb // ''));
    fail_with(2, '--host is required') unless defined $host && length $host;
    fail_with(2, "$verb takes one of: @{ $r->{words} }") unless defined $word && grep { $_ eq $word } @{ $r->{words} };
    if ($verb eq 'state-key' && $word eq 'servers') {
        fail_with(2, 'state-key servers takes 1 to 8 key server URLs') unless @urls >= 1 && @urls <= 8;
        my %seen;
        for my $u (@urls) {
            fail_with(2, "state-key servers: a key server is http://name.local or http://a.b.c.d[:port], the address of a Tang server: " . ($u // ''))
                unless defined $u && $u =~ m{\Ahttp://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::([0-9]{1,5}))?\z} && (!defined $1 || ($1 >= 1 && $1 <= 65535));
            fail_with(2, "state-key servers: $u is given twice") if $seen{$u}++;
        }
    }
    elsif ($verb eq 'key-server' && $word eq 'setup' && @urls) {
        # the one argument of key-server: setup --port N, N a whole number from 1024 to 65535, digits only
        fail_with(2, 'key-server setup takes only --port N [--keep-port M], N a whole number from 1024 to 65535, M 80 or 1024 to 65535 and not N')
            unless (@urls == 2 || @urls == 4) && defined $urls[0] && $urls[0] eq '--port'
            && defined $urls[1] && $urls[1] =~ /\A[0-9]{4,5}\z/ && $urls[1] >= 1024 && $urls[1] <= 65535;
        if (@urls == 4) {
            fail_with(2, 'key-server setup takes only --port N [--keep-port M], N a whole number from 1024 to 65535, M 80 or 1024 to 65535 and not N')
                unless defined $urls[2] && $urls[2] eq '--keep-port'
                && defined $urls[3] && $urls[3] =~ /\A[0-9]{2,5}\z/ && ($urls[3] == 80 || ($urls[3] >= 1024 && $urls[3] <= 65535))
                && $urls[3] != $urls[1];
            $urls[3] = $urls[3] + 0;
        }
        $urls[1] = $urls[1] + 0;
    }
    elsif ($verb eq 'state-key' && $word eq 'discard') {
        # the other argument of state-key: discard [--apply], a dry run without it
        fail_with(2, 'state-key discard takes only --apply') if @urls > 1 || (@urls && (!defined $urls[0] || $urls[0] ne '--apply'));
    }
    else {
        fail_with(2, "$verb $word takes no argument") if @urls;
    }
    my $reg = $self->{registry};
    my $mac = $self->host_mac($host);
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
    fail_with(3, "host $host is not a bootstrap layer host (TYPE BSL): its TYPE is '" . ($reg->host_get($mac, 'TYPE') // '') . "'") unless $type{BSL};
    my $res = $self->{runner}->call(mac => $mac, script => $r->{script}, args => [ $word, @urls ]);
    return { %$res, mac => $mac, script => $r->{script} };
}

# disk_show($host): the read-only disk-show script of the allowlist on a registered host of TYPE BSL, no argument.
# Returns { rc, stdout, stderr, mac, script }.
sub disk_show ($self, $host) {
    fail_with(2, '--host is required') unless defined $host && length $host;
    my $reg = $self->{registry};
    my $mac = $self->host_mac($host);
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
    fail_with(3, "host $host is not a bootstrap layer host (TYPE BSL): its TYPE is '" . ($reg->host_get($mac, 'TYPE') // '') . "'") unless $type{BSL};
    my $res = $self->{runner}->call(mac => $mac, script => 'disk-show', args => []);
    my @lines = $self->code_compare($res->{stdout});
    if ($res->{rc} == 0) {
        require HPS::Bootstrap::Prune;
        my $rec = HPS::Bootstrap::Prune::record_slots($reg, $mac, $res->{stdout}, time);
        push @lines, 'slots: ' . join('; ', map { "slot $_ " . (join(',', @{ $rec->{slots}{$_} }) || 'no image') } sort keys %{ $rec->{slots} }) . ' recorded as bootstrap_slots (hps-bootstrap image-prune reads it)' if $rec;
    }
    return { %$res, mac => $mac, script => 'disk-show', lines => \@lines };
}

# ips_status(host => $host): the read-only ips-status script of the allowlist on a registered host of TYPE BSL, no argument: the unit,
# the container, the listening sockets and the connections of the boot server container (docs/BOOTSTRAP.md, "The boot server on a disk
# host"). Returns { rc, stdout, stderr, mac, script }.
sub ips_status ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my $res = $self->{runner}->call(mac => $mac, script => 'ips-status', args => []);
    return { %$res, mac => $mac, script => 'ips-status', args => [], lines => [ $self->code_compare($res->{stdout}) ] };
}

# ips_float(host => $host, json => 0|1): the read-only ips-float script of the allowlist on a registered host of TYPE BSL: the role, the
# generation, the readiness and the peers the float daemon of the host has heard (docs/BOOTSTRAP.md, "The floating boot server").
# Returns { rc, stdout, stderr, mac, script, args }.
#
# The same verb sets what the float daemon reads (the node script bootstrap-ips-float of the allowlist, a dry run unless apply): enable or
# disable (IPS_FLOAT), rank N (IPS_FLOAT_RANK, 1 to 999), hold or release (the hold mark). One of them at a time, checked here and again by
# the script.
sub ips_float ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    if ($o{move}) {
        my @other = grep { $o{$_} } qw(enable disable hold release json);
        push @other, 'rank' if defined $o{rank};
        fail_with(2, '--move goes with no other option but --apply') if @other;
        require HPS::Float::Move;
        return HPS::Float::Move::run(deploy => $self, registry => $self->{registry}, host => $o{host}, apply => $o{apply}, %{ $self->{move_opts} // {} });
    }
    my @set = grep { $o{$_} } qw(enable disable hold release);
    push @set, 'rank' if defined $o{rank};
    if (@set) {
        fail_with(2, '--' . join(' and --', @set) . ' do not go together: one of --enable, --disable, --rank, --hold and --release at a time') if @set > 1;
        fail_with(2, '--json goes with the read only form of ips-float') if $o{json};
        my @args;
        if (defined $o{rank}) {
            fail_with(2, "--rank is a whole number from 1 to 999: $o{rank}") unless $o{rank} =~ /\A[1-9][0-9]{0,2}\z/;
            @args = ('--rank', $o{rank});
        }
        else { @args = ('--' . $set[0]) }
        push @args, '--apply' if $o{apply};
        my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-float', args => \@args);
        # the boot server records which hosts are its float instances: ips_float on|off, written once the layer script succeeded
        # (the warm loop, --move and refuse_holder count only the hosts where it is on)
        if ($o{apply} && ($r->{rc} // 1) == 0 && ($set[0] eq 'enable' || $set[0] eq 'disable')) {
            my $w = eval { $self->{registry}->host_set($mac, 'ips_float', $set[0] eq 'enable' ? 'on' : 'off'); 1 };
            $r = { %$r, stderr => ($r->{stderr} // '') . "hps-bootstrap: the host key ips_float could not be written: " . ($@ =~ s/\s+\z//r) . "\n", rc => 1 } unless $w;
        }
        return { %$r, mac => $mac, script => 'bootstrap-ips-float', args => \@args };
    }
    fail_with(2, '--apply goes with --enable, --disable, --rank, --hold or --release') if $o{apply};
    my @args = $o{json} ? ('--json') : ();
    my $res = $self->{runner}->call(mac => $mac, script => 'ips-float', args => \@args);
    return { %$res, mac => $mac, script => 'ips-float', args => \@args };
}

# ips_state_target(host =>, off => 1 | on => 1, apply => 0|1): whether the boot server sends its state to the layer host (HPS::State::targets).
# It writes only the host key ips_state_target (off: not a state target; on: the key is removed, a target as it always was) in the registry and
# calls no node script. A dry run unless apply. --off is refused (exit 3) for a float instance (ips_float on) and for the host the cluster key
# ips_active_host names. Returns { rc, stdout, stderr, mac }.
sub ips_state_target ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my $reg = $self->{registry};
    fail_with(2, 'one of --off and --on is needed') unless $o{off} || $o{on};
    fail_with(2, '--off and --on do not go together') if $o{off} && $o{on};
    my $name = eval { $reg->host_get($mac, 'HOSTNAME') };
    $name = $o{host} unless defined $name && length $name;
    my $was = (eval { $reg->host_get($mac, 'ips_state_target') } // '') =~ s/\s+//gr eq 'off' ? 'off' : 'on';
    my $new = $o{off} ? 'off' : 'on';
    if ($o{off}) {
        my $fl = (eval { $reg->host_get($mac, 'ips_float') } // '') =~ s/\s+//gr;
        fail_with(3, "host $name is a float instance (ips_float on): it must receive the state; hps-bootstrap ips-float $name --disable --apply first") if $fl eq 'on';
        my $active = $self->cluster_value('ips_active_host');
        fail_with(3, "host $name holds the boot server (ips_active_host): it is not a state target already") if defined $active && (lc $active eq lc $name || lc $active eq lc $mac);
    }
    my $out = "IPS-STATE-TARGET host=$name state-target=$new was-state-target=$was";
    if (!$o{apply}) {
        return { rc => 0, stdout => "$out dry-run\nDRY-RUN nothing was changed\n", stderr => '', mac => $mac };
    }
    if ($new eq 'off') { $reg->host_set($mac, 'ips_state_target', 'off') }
    elsif ($was eq 'off') { $reg->host_unset($mac, 'ips_state_target') }
    return { rc => 0, stdout => "$out\n", stderr => '', mac => $mac };
}

# ips_move_grant(host =>, from =>, generation =>, nonce =>, mac =>, apply =>) and ips_move_stop(host =>, apply =>): the two calls of the layer script
# bootstrap-ips-move that HPS::Float::Move makes (the planned move, docs/BOOTSTRAP.md, "The planned move"). The grant is given as arguments and is
# checked by the float daemon of the host against the float key; the stop is made on the host the boot server runs on. A dry run unless apply.
sub ips_move_grant ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    fail_with(2, "--from is a host name: " . ($o{from} // '')) unless defined $o{from} && $o{from} =~ /\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/;
    fail_with(2, "the generation is a number: " . ($o{generation} // '')) unless defined $o{generation} && $o{generation} =~ /\A[0-9]{1,15}\z/;
    fail_with(2, 'the nonce is 8 to 64 hex digits') unless defined $o{nonce} && $o{nonce} =~ /\A[0-9a-f]{8,64}\z/;
    fail_with(2, 'the MAC is 64 hex digits') unless defined $o{mac} && $o{mac} =~ /\A[0-9a-f]{64}\z/;
    my @args = ('--grant', '--from', $o{from}, '--generation', $o{generation}, '--nonce', $o{nonce}, '--mac', $o{mac});
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-move', args => \@args);
    return { %$r, mac => $mac, script => 'bootstrap-ips-move', args => \@args };
}

sub ips_move_stop ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my @args = ('--stop-active');
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-move', args => \@args);
    return { %$r, mac => $mac, script => 'bootstrap-ips-move', args => \@args };
}

# ips_log(%o): host, lines (1 to 500), program, grep: the read-only ips-log script of the allowlist on a registered host of TYPE BSL, the
# newest lines of the container's log tree on the state volume, redacted on the host. The arguments are checked here and again by the
# script. Returns { rc, stdout, stderr, mac, script, args }.
sub ips_log ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my @args;
    if (defined $o{lines}) {
        fail_with(2, "--lines is a number from 1 to 500: $o{lines}") unless $o{lines} =~ /\A[1-9][0-9]{0,2}\z/ && $o{lines} <= 500;
        push @args, '--lines', $o{lines};
    }
    if (defined $o{program}) {
        fail_with(2, "--program is a program name (letters, digits, _ . -, at most 40 characters): $o{program}")
            unless $o{program} =~ /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,39}\z/ && $o{program} !~ /\.\./;
        push @args, '--program', $o{program};
    }
    if (defined $o{grep}) {
        fail_with(2, "--grep is one word of A-Z a-z 0-9 _ . , : = @ + -, at most 64 characters: $o{grep}") unless $o{grep} =~ /\A[A-Za-z0-9_.,:=@+-]{1,64}\z/;
        push @args, '--grep', $o{grep};
    }
    my $res = $self->{runner}->call(mac => $mac, script => 'ips-log', args => \@args);
    return { %$res, mac => $mac, script => 'ips-log', args => \@args };
}

# ips_op(%o): host, verb, args: the node script ips-op of the allowlist on a registered host of TYPE BSL, which runs one operator verb in
# the boot server container of that host through the gate of the operator API (ips-admin/ips-admin-exec of the container) and returns
# its output and exit code (docs/BOOTSTRAP.md, "Operator verbs in the container"). The verb and every argument are checked here and
# again by the script: a token of 1 to 256 characters of A-Z a-z 0-9 _ . , : = @ + -, no "..", at most 64; a "/" only in an IPv4 CIDR
# (a.b.c.d/N, the one the operator gate admits) and nothing else.
# A verb that takes confidential input or prints a confidential result is refused here and by the script, except the two of @OP_INPUT,
# which are open with an input (input => BYTES, the form `ips-op HOST --input VERB`): the node script ips-op-input, declared input=raw,
# runs them with the input as the standard input of the verb. With an input any other verb is refused (exit 3, nothing sent); without
# one the six stay refused. The input is at most 262144 bytes and not empty; it travels only as the run's input, never as an argument.
# Returns { rc, stdout, stderr, mac, script, args }.
our @OP_NO_INPUT = qw(hps-bmc-credential hps-cluster-config-apply hps-workload-define hps-issues-input hps-tenant-define hps-tenant-login-issue hps-bootstrap-ips-op-input hps-console-password-reset);
our @OP_INPUT = qw(hps-workload-define hps-issues-input hps-cluster-config-apply);
our $OP_INPUT_MAX = 262144;
# the one "/" the operator gate admits (ips-admin/ips-admin-exec, CIDR_RE): an IPv4 CIDR, and nothing else
our $OP_CIDR_RE = qr{\A(?:[0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}\z};
sub ips_op ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my $verb = $o{verb};
    my @a = @{ $o{args} // [] };
    my $input = $o{input};
    fail_with(2, 'ips-op takes a verb after the host (hps-onboard, hps-issues, hps-node, ...)') unless defined $verb && length $verb;
    fail_with(2, "the verb is a tool name of the operator API (lower case letters, digits and -): $verb") unless $verb =~ /\A[a-z][a-z0-9-]{0,39}\z/;
    if (defined $input) {
        fail_with(3, "$verb does not take an input through ips-op --input: only " . join(', ', @OP_INPUT) . ' do')
            unless grep { $_ eq $verb } @OP_INPUT;
        fail_with(3, 'the input is empty') unless length $input;
        fail_with(3, "the input is over $OP_INPUT_MAX bytes (256 KiB)") if length($input) > $OP_INPUT_MAX;
    }
    else {
        fail_with(2, "$verb takes a confidential input or prints a confidential result: it is not open through ips-op without --input")
            if grep { $_ eq $verb } @OP_NO_INPUT;
    }
    fail_with(2, 'at most 64 arguments') if @a > 64;
    my $n = 0;
    for my $x (@a) {
        $n++;
        fail_with(2, "argument $n is not a plain token or an IPv4 CIDR (letters, digits and _ . , : = @ + - only, 1 to 256 characters, or a.b.c.d/N; no other / and no space)")
            unless $x =~ /\A[A-Za-z0-9_.,:=@+-]{1,256}\z/ || $x =~ $OP_CIDR_RE;
        fail_with(2, "argument $n contains '..'") if $x =~ /\.\./;
    }
    my @args = ($verb, @a);
    my $script = defined $input ? 'ips-op-input' : 'ips-op';
    my $res = $self->{runner}->call(mac => $mac, script => $script, args => \@args, (defined $input ? (input => $input) : ()));
    return { %$res, mac => $mac, script => $script, args => \@args };
}

# bsl_mac($host): the host key of a registered host of TYPE BSL, else the refusal
sub bsl_mac ($self, $host) {
    fail_with(2, '--host is required') unless defined $host && length $host;
    my $reg = $self->{registry};
    my $mac = $self->host_mac($host);
    my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
    fail_with(3, "host $host is not a bootstrap layer host (TYPE BSL): its TYPE is '" . ($reg->host_get($mac, 'TYPE') // '') . "'") unless $type{BSL};
    return $mac;
}

# The boot server container of a disk host (docs/BOOTSTRAP.md, "The boot server on a disk host"): three fixed calls of node scripts of
# the allowlist, each a dry run unless apply, each with arguments this module builds and none of the operator's own.

# ips_net(%o): host, bridge, address (a.b.c.d/prefix), service_address, default, apply. The bridge and the address of the container
# in bootstrap.conf of the host. The cluster's network_dhcp_ip and network_dhcp_iface go with the call, so that the node script can say
# what the container's services will bind to and refuse the cutover form without --service-address.
sub ips_net ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my @args;
    if ($o{allow_op} || $o{deny_op}) {
        fail_with(2, '--allow-op and --deny-op do not go together') if $o{allow_op} && $o{deny_op};
        fail_with(2, '--allow-op and --deny-op take no --bridge, --address, --service-address or --default')
            if defined $o{bridge} || defined $o{address} || $o{service_address} || $o{default};
        @args = ($o{allow_op} ? '--allow-op' : '--deny-op');
    }
    elsif ($o{default}) {
        fail_with(2, '--default takes no --bridge, --address or --service-address') if defined $o{bridge} || defined $o{address} || $o{service_address};
        @args = ('--default');
    }
    else {
        fail_with(2, '--bridge and --address are required (or --default)') unless defined $o{bridge} && defined $o{address};
        fail_with(2, "--bridge is br-NAME (letters, digits and -, at most 15 characters): $o{bridge}") unless $o{bridge} =~ /\Abr-[a-z0-9-]{1,12}\z/;
        my $oct = qr/(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/;
        fail_with(2, "--address is a.b.c.d/prefix (prefix 8 to 30): $o{address}")
            unless $o{address} =~ m{\A$oct\.$oct\.$oct\.$oct/([0-9]{1,2})\z} && $1 >= 8 && $1 <= 30;
        my $layout = $self->cluster_value('network_layout');
        if (defined $layout) {
            my $l = eval { JSON::PP->new->decode($layout) };
            if (ref $l eq 'HASH') {
                for my $n (sort keys %$l) {
                    my $b = ref $l->{$n} eq 'HASH' ? $l->{$n}{bridge} : undef;
                    # the cutover form runs the container on the boot bridge, which a layout names as the bridge of its
                    # provisioning network ("uplink": "boot"): that one bridge is allowed with --service-address
                    next if $o{service_address} && defined $b && $b eq $o{bridge} && ($l->{$n}{uplink} // '') eq 'boot';
                    fail_with(3, "--bridge $o{bridge} is the bridge of the cluster network '$n' (network_layout): the container needs a bridge of its own")
                        if defined $b && $b eq $o{bridge};
                }
            }
        }
        @args = ('--bridge', $o{bridge}, '--address', $o{address});
        my $ip = $self->cluster_value('network_dhcp_ip');
        push @args, '--dhcp-ip', $ip if defined $ip && $ip =~ /\A[0-9.]+\z/;
        my $if = $self->cluster_value('network_dhcp_iface');
        push @args, '--dhcp-iface', $if if defined $if && $if =~ /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}\z/;
        push @args, '--service-address' if $o{service_address};
    }
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-net', args => \@args);
    return { %$r, args => \@args, mac => $mac };
}

# archives($dir): the container image archives the boot server publishes, newest first: [ id, path, sha256 ]. An archive with no
# readable .sha256 is not published.
sub archives ($self) {
    my $dir = "$self->{resources}/packages/cnh";
    my @all;
    if (opendir(my $dh, $dir)) { @all = readdir $dh; closedir $dh }
    my @a;
    for my $n (grep { /\Ahps-container-[0-9a-f]+\.tar\z/ } @all) {
        my ($id) = $n =~ /\Ahps-container-([0-9a-f]+)\.tar\z/;
        next unless -f "$dir/$n" && -f "$dir/$n.sha256";
        open(my $fh, '<', "$dir/$n.sha256") or next;
        my $txt = <$fh> // '';
        close $fh;
        my ($sha) = $txt =~ /\b([0-9a-f]{64})\b/;
        next unless defined $sha;
        push @a, [ $id, "$dir/$n", $sha, (stat "$dir/$n")[9] ];
    }
    return sort { $b->[3] <=> $a->[3] || $b->[0] cmp $a->[0] } @a;
}

# archive_image($path): the image name a docker-format archive holds (RepoTags of its manifest.json), read without loading it; undef
# when the archive is not of that format or does not name exactly one image.
sub archive_image ($self, $path) {
    my $pid = open(my $fh, '-|') // return;
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        exec('tar', '-xOf', $path, 'manifest.json') or exit 127;
    }
    my $json = do { local $/; <$fh> };
    close $fh;
    return unless defined $json && length $json;
    my $m = eval { JSON::PP->new->decode($json) };
    return unless ref $m eq 'ARRAY';
    my %tags = map { ($_ => 1) } map { ref $_ eq 'HASH' && ref $_->{RepoTags} eq 'ARRAY' ? @{ $_->{RepoTags} } : () } @$m;
    return unless keys %tags == 1;
    my ($name) = keys %tags;
    return $name =~ /\A[a-z0-9][a-z0-9._\/:@-]{0,254}\z/ && $name !~ /\.\./ ? $name : undef;
}

# ips_image(%o): host, archive (the id of hps-container-<id>.tar, default the newest published), image (default: read from the
# archive), apply. The archive and its sha256 are the boot server's own files under packages/cnh.
sub ips_image ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    if ($o{remove}) {
        fail_with(2, '--remove goes with no --archive or --image') if defined $o{archive} || defined $o{image};
        my @args = ('--remove');
        push @args, '--apply' if $o{apply};
        my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-image', args => \@args);
        return { %$r, args => \@args, mac => $mac };
    }
    fail_with(2, "--archive is the hex id of hps-container-<id>.tar: $o{archive}") if defined $o{archive} && $o{archive} !~ /\A[0-9a-f]+\z/;
    my @pub = $self->archives;
    fail_with(4, 'no container image archive is published: packages/cnh holds no hps-container-<id>.tar with a .sha256') unless @pub;
    my ($pick) = defined $o{archive} ? (grep { $_->[0] eq $o{archive} } @pub) : ($pub[0]);
    fail_with(4, "hps-container-$o{archive}.tar is not published (with a .sha256) in packages/cnh") unless $pick;
    my ($id, $path, $sha) = @$pick;
    my $image = $o{image};
    if (defined $image) {
        fail_with(2, "--image is an image reference (lower case): $image") unless $image =~ /\A[a-z0-9][a-z0-9._\/:@-]{0,254}\z/ && $image !~ /\.\./;
    }
    else {
        $image = $self->archive_image($path)
            // fail_with(2, "the image name of hps-container-$id.tar cannot be read from the archive without loading it (it is not a docker-format archive with one image): give --image NAME");
    }
    my $ips = $o{ips} // $self->cluster_value('network_dhcp_ip') // fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)');
    my @args = ('--archive-url', "http://$ips/packages/cnh/hps-container-$id.tar", '--sha256', $sha, '--size', -s $path, '--image', $image);
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-image', args => \@args);
    return { %$r, args => \@args, mac => $mac, archive => $id, image => $image, sha256 => $sha };
}

# ips_load(%o): host, apply. The layer script bootstrap-ips-load: the image bootstrap.conf names (set by ips_image) loaded into the container store of
# the host, so that a warm instance holds it before it takes over (docs/BOOTSTRAP.md, "The floating boot server"). A dry run unless apply.
sub ips_load ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    my @args = $o{apply} ? ('--apply') : ();
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-load', args => \@args);
    return { %$r, args => \@args, mac => $mac };
}

# resources_id(): the sha256 of the manifest ips_resources would make now for every set (all sets), made without publishing it: what a host that
# holds these resources recorded (.ips-resources/complete). The same manifest function as ips_resources.
sub resources_id ($self) {
    my $rs = HPS::Bootstrap::Resources->new(resources => $self->{resources}, registry => $self->{registry}, %{ $self->{resources_opts} // {} });
    my @names = $rs->set_names;
    return unless @names;
    my $m = $rs->manifest(sets => \@names, skip_empty => 1);
    return $m->{sha256};
}

# code_tarball(publish => 0|1): the hps-system tarball of this boot server's own tree (/srv/hps-system, else HPS_SYSTEM_BASE), made now by
# HPS::CnhPublish::system_tarball, the function behind `hps-cnh-publish --source-only`: the tarball alone, no manifest, packages/cnh/latest
# not touched and not read. With publish the file is written under packages/cnh (the host fetches it from there); without, it is built in a
# scratch directory that is removed again and nothing is written under the served directory (the name and the sha256 are the same).
# Returns { url, sha256, size, id (the first 16 hex digits of the sha256, as in hps-system-<id>.tar.gz), tree }.
sub code_tarball ($self, %o) {
    require HPS::CnhPublish;
    my $cp = HPS::CnhPublish->new(resources => $self->{resources}, (defined $self->{system} ? (system => $self->{system}) : ()));
    my $e = eval {
        if ($o{publish}) { $cp->system_tarball }
        else {
            my $tmp = File::Temp->newdir('hps-code.XXXXXX', DIR => $self->{scratch} // File::Spec->tmpdir);
            $cp->system_tarball(out => "$tmp");
        }
    };
    if (!$e) {
        my $err = $@;
        if (Scalar::Util::blessed($err) && $err->can('message') && $err->can('kind')) {
            my %code = (usage => 2, refused => 3, notfound => 4, failed => 1);
            fail_with($code{ $err->kind } // 1, "the code of this boot server cannot be made (the function of hps-cnh-publish --source-only): " . $err->message);
        }
        die $err;
    }
    return { %$e, id => substr($e->{sha256}, 0, 16), tree => $cp->{system} };
}

# code_note($code, $apply): the line that says which code goes to the host and from where
sub code_note ($self, $c, $apply) {
    return "hps-bootstrap: code: hps-system-$c->{id} of this boot server's own tree $c->{tree} (sha256 $c->{sha256}, $c->{size} bytes), made now"
        . ($apply ? " and written to packages/cnh (hps-cnh-publish --source-only; packages/cnh/latest is not used)"
                  : '; a dry run writes no tarball: it was built in a scratch directory and removed, and --apply writes it to packages/cnh');
}

# code_compare($stdout): the lines the verb adds to what disk-show or ips-status printed: the host's code id (its `code:` line) against the
# id of this boot server's own tree, made now. The id is a hash: it says the code is not the boot server's, and the host's is older unless
# the boot server went back to older code. None when the host's output has no code line.
sub code_compare ($self, $stdout) {
    my ($line) = ($stdout // '') =~ /^code: (.*)$/m;
    return unless defined $line;
    my ($host) = $line =~ /\A([0-9a-f]{16}) since /;
    my $c = eval { $self->code_tarball(publish => 0) };
    return "code: not compared with the boot server's: " . (ref $@ eq 'HASH' ? $@->{msg} : 'the boot server\'s own code cannot be made') unless $c;
    return "code: not known on the host; the boot server's is $c->{id}" unless defined $host;
    return "code: the same as the boot server's ($c->{id})" if $host eq $c->{id};
    return "code: older than the boot server's (host $host, boot server $c->{id}; compared by id; hps-bootstrap ips-seed HOST --code puts the boot server's on it)";
}

# ips_seed(%o): host, from_replica or new_cluster or code or empty, max_behind (default 5), apply. srv and hps-system of the container on
# the state volume of the host, from the replica the host holds and the code of this boot server (from_replica), or a new cluster made by
# scripts/cluster-bootstrap.sh of that code (new_cluster NAME with iface, address, dhcp_range, domain, static_range, replace), or the code
# alone (code: hps-system/ replaced, srv untouched). The code is the tarball of the boot server's own tree made at the call (code_tarball),
# never the one packages/cnh/latest names. The boot server's generation is read here, at the time of the call, and goes with a replica seed. A new cluster takes nothing of this
# boot server but the name of its cluster and the subnets of its networks, which the host must not be put on (docs/BOOTSTRAP.md, "A new
# cluster"). --empty is refused and names --new-cluster.
sub ips_seed ($self, %o) {
    my $oct = qr/(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/;
    fail_with(2, '--from-replica, --new-cluster or --code is required') unless $o{from_replica} || $o{empty} || defined $o{new_cluster} || $o{code};
    fail_with(2, '--code goes with no --from-replica, --new-cluster, --max-behind or setting of --new-cluster: it replaces hps-system and nothing else')
        if $o{code} && ($o{from_replica} || $o{empty} || defined $o{new_cluster} || defined $o{max_behind} || $o{replace} || grep { defined $o{$_} } qw(iface address dhcp_range domain static_range));
    fail_with(2, '--from-replica and --empty do not go together') if $o{from_replica} && $o{empty};
    fail_with(2, '--unfrozen-ok goes with --from-replica') if $o{unfrozen_ok} && !$o{from_replica};
    fail_with(2, '--from-replica and --new-cluster do not go together') if $o{from_replica} && defined $o{new_cluster};
    my @nc = grep { defined $o{$_} } qw(iface address dhcp_range domain static_range);
    fail_with(2, '--iface, --address, --dhcp-range, --domain, --static-range and --replace go with --new-cluster')
        if !defined $o{new_cluster} && (@nc || $o{replace});
    my $mac = $self->bsl_mac($o{host});
    fail_with(3, 'an empty start is not made by this verb: the container makes its /srv at the first start but starts no service until a cluster is configured. Use --new-cluster NAME (docs/BOOTSTRAP.md, "A new cluster"), or seed from a replica')
        if $o{empty};
    my @args;
    my $ips = $o{ips} // $self->cluster_value('network_dhcp_ip');
    my @notes;
    if ($o{code}) {
        fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)') unless defined $ips;
        my $sys = $self->code_tarball(publish => $o{apply} ? 1 : 0);
        push @notes, $self->code_note($sys, $o{apply});
        @args = ('--code', '--system-url', "http://$ips/$sys->{url}", '--system-sha256', $sys->{sha256}, '--system-size', $sys->{size});
        push @args, '--apply' if $o{apply};
        my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-seed', args => \@args);
        return { %$r, args => \@args, mac => $mac, code => $sys->{id}, notes => \@notes };
    }
    if (defined $o{new_cluster}) {
        my $name = $o{new_cluster};
        fail_with(2, "--new-cluster is a DNS label (a letter first, letters, digits and single hyphens, at most 63 characters): $name")
            unless $name =~ /\A[A-Za-z]([A-Za-z0-9-]?[A-Za-z0-9])*\z/ && length $name <= 63 && $name !~ /--/;
        my $own = eval { $self->{registry}->active_cluster };
        fail_with(3, "the new cluster is named $name, the name of the cluster of this boot server: a new cluster is never a twin of the one that made it")
            if defined $own && lc $own eq lc $name;
        fail_with(2, "--iface is an interface name (1 to 15 characters: letters, digits, _ . : @ -): $o{iface}")
            if defined $o{iface} && $o{iface} !~ /\A[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}\z/;
        fail_with(2, "--address is a.b.c.d/prefix (prefix 8 to 30): $o{address}")
            if defined $o{address} && !($o{address} =~ m{\A$oct\.$oct\.$oct\.$oct/([0-9]{1,2})\z} && $1 >= 8 && $1 <= 30);
        fail_with(2, "--dhcp-range is <first>-<last>, two IPv4 addresses: $o{dhcp_range}")
            if defined $o{dhcp_range} && $o{dhcp_range} !~ /\A$oct\.$oct\.$oct\.$oct-$oct\.$oct\.$oct\.$oct\z/;
        fail_with(2, "--static-range is <first>-<last>, two IPv4 addresses: $o{static_range}")
            if defined $o{static_range} && $o{static_range} !~ /\A$oct\.$oct\.$oct\.$oct-$oct\.$oct\.$oct\.$oct\z/;
        fail_with(2, "--domain is a DNS domain: $o{domain}")
            if defined $o{domain} && ($o{domain} !~ /\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\z/ || length $o{domain} > 253);
        fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)') unless defined $ips;
        @args = ('--new-cluster', $name);
        push @args, '--own-cluster', $own if defined $own && length $own;
        push @args, '--iface', $o{iface} if defined $o{iface};
        push @args, '--address', $o{address} if defined $o{address};
        push @args, '--dhcp-range', $o{dhcp_range} if defined $o{dhcp_range};
        push @args, '--domain', $o{domain} if defined $o{domain};
        push @args, '--static-range', $o{static_range} if defined $o{static_range};
        push @args, '--replace' if $o{replace};
        # the subnets of this boot server's cluster: its provisioning network and every network of network_layout
        my (@avoid, %seen);
        my $cidr = $self->cluster_value('network_cidr');
        push @avoid, $cidr if defined $cidr;
        my $layout = $self->cluster_value('network_layout');
        if (defined $layout) {
            my $l = eval { JSON::PP->new->decode($layout) };
            if (ref $l eq 'HASH') {
                push @avoid, map { ref $l->{$_} eq 'HASH' && defined $l->{$_}{cidr} ? $l->{$_}{cidr} : () } sort keys %$l;
            }
        }
        push @args, map { ('--avoid', $_) } grep { m{\A[0-9.]+/[0-9]{1,2}\z} && !$seen{$_}++ } @avoid;
        my $sys = $self->code_tarball(publish => $o{apply} ? 1 : 0);
        push @notes, $self->code_note($sys, $o{apply});
        push @args, '--system-url', "http://$ips/$sys->{url}", '--system-sha256', $sys->{sha256}, '--system-size', $sys->{size};
        push @args, '--apply' if $o{apply};
        my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-seed', args => \@args);
        return { %$r, args => \@args, mac => $mac, new_cluster => $name, code => $sys->{id}, notes => \@notes };
    }
    my $behind = $o{max_behind} // 5;
    fail_with(2, "--max-behind is a number: $behind") unless $behind =~ /\A[0-9]+\z/;
    my $gen = eval { HPS::Generation::current() };
    fail_with(4, 'the boot server\'s generation cannot be read (hps-config/GENERATION)') unless defined $gen && $gen =~ /\A[0-9]+\z/;
    $ips // fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)');
    # Whether this boot server is frozen (hps-state freeze; docs/STATE.md "The freeze"). A replica that is level with a
    # source that still moves is level for a moment only, so --max-behind 0 asks for a frozen source.
    my $fz = HPS::Freeze::info(HPS::Generation::default_base());
    fail_with(3, "--max-behind 0 is refused: this boot server is not frozen, so a replica level with it is level only until its next change (hps-state freeze, then hps-state push, then this call; --unfrozen-ok goes ahead anyway)")
        if $behind == 0 && !$fz && !$o{unfrozen_ok};
    push @notes, $fz ? 'hps-bootstrap: source: this boot server is ' . HPS::Freeze::describe($fz) . " (generation $gen)"
        : 'hps-bootstrap: source: this boot server is NOT frozen: a change made after this seed is lost at the cutover (hps-state freeze)';
    @args = ('--from-replica', '--ips-generation', $gen, '--max-behind', $behind);
    my $sys = $self->code_tarball(publish => $o{apply} ? 1 : 0);
    push @notes, $self->code_note($sys, $o{apply});
    push @args, '--system-url', "http://$ips/$sys->{url}", '--system-sha256', $sys->{sha256}, '--system-size', $sys->{size};
    push @args, '--apply' if $o{apply};
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-seed', args => \@args);
    return { %$r, args => \@args, mac => $mac, generation => $gen, code => $sys->{id}, notes => \@notes };
}

# ips_resources(%o): host, sets[] (names), all, prune, recheck, apply. The sets of hps-resources (lib/ips-resource-sets.conf) the container of
# the host needs, delivered by bootstrap-ips-resources over the boot server's own HTTP, driven by a manifest this call makes now: the
# manifest is written under packages/ips-resources/ (named by its sha256, served at /packages/ips-resources/) and the call carries its
# URL, sha256 and size. The call carries no file content (docs/BOOTSTRAP.md, "Resources").
sub ips_resources ($self, %o) {
    my $mac = $self->bsl_mac($o{host});
    fail_with(2, '--dry-run and --apply do not go together') if $o{apply} && $o{dry_run};
    my $rs = HPS::Bootstrap::Resources->new(resources => $self->{resources}, registry => $self->{registry}, %{ $self->{resources_opts} // {} });
    my @names = $rs->set_names;
    my @given = @{ $o{sets} // [] };
    fail_with(2, '--all and --set do not go together') if $o{all} && @given;
    fail_with(2, 'name a set with --set NAME (repeat it for more) or take every set with --all: ' . join(', ', @names)) unless $o{all} || @given;
    for my $g (@given) { fail_with(2, "--set '$g' is not a set (" . join(', ', @names) . ')') unless grep { $_ eq $g } @names }
    my %want = map { $_ => 1 } ($o{all} ? @names : @given);
    my @sets = grep { $want{$_} } @names;
    my $ips = $o{ips} // $self->cluster_value('network_dhcp_ip') // fail_with(4, 'the cluster has no network_dhcp_ip (the boot server\'s address)');
    # --all skips a set the boot server holds nothing for (said in the notes); a set named with --set that has nothing fails
    my $m   = $rs->manifest(sets => \@sets, skip_empty => $o{all} ? 1 : 0);
    @sets   = @{ $m->{order} };
    my $rel = $rs->publish($m);
    my @args = ('--base-url', "http://$ips", '--manifest-url', "http://$ips/$rel", '--manifest-sha256', $m->{sha256}, '--manifest-size', $m->{size});
    push @args, map { ('--set', $_) } @sets;
    push @args, '--prune' if $o{prune};
    push @args, '--recheck' if $o{recheck};
    push @args, '--apply' if $o{apply};
    my ($files, $bytes) = (0, 0);
    for my $e (grep { $_->{kind} eq 'F' } @{ $m->{entries} }) { $files++; $bytes += $e->{size} }
    my @notes = map { "hps-bootstrap: $_" } @{ $m->{notes} };
    push @notes, sprintf('hps-bootstrap: manifest %s: %d set(s), %d file(s), %d bytes; checksums: %d recorded, %d cached, %d hashed',
        substr($m->{sha256}, 0, 16), scalar @sets, $files, $bytes, @{ $m->{stats} }{qw(recorded cached hashed)});
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-resources', args => \@args);
    return { %$r, args => \@args, mac => $mac, sets => \@sets, skipped => [ map { $_->[0] } @{ $m->{skipped} } ], notes => \@notes, manifest => $rel };
}

# carry_float_refusal($mac, $name): the rule of ips_carry with a restart on a floating pair (docs/BOOTSTRAP.md, "New code on a floating pair"): the
# restart of hps-ips.service on the active host is refused (exit 3, nothing changed) while this host has IPS_FLOAT=on (its own float daemon reads the
# restart as the loss of the boot server) or while another float instance (HPS::State::float_instances) reports role warm and not held (it would take
# over once the restart has lasted ips_float_takeover_seconds). One plain line names the hosts and the verbs. A peer whose report cannot be read is not
# counted: it cannot take over either. A cluster with no other float instance is not refused.
sub carry_float_refusal ($self, $mac, $name) {
    my $reg = $self->{registry};
    my $on = ($reg->host_get($mac, 'ips_float') // '') =~ s/\s+//gr;
    require HPS::State;
    my @warm;
    for my $t (HPS::State::float_instances($reg)) {
        next if $t->{mac} eq $mac;
        my $r = eval { $self->ips_float(host => $t->{mac}, json => 1) };
        next unless $r && ($r->{rc} // 1) == 0;
        my $d = eval { JSON::PP->new->decode($r->{stdout} // '') };
        next unless ref $d eq 'HASH';
        push @warm, $t->{name} if ($d->{role} // '') eq 'warm' && ($d->{held} // 'no') ne 'yes';
    }
    return unless $on eq 'on' || @warm;
    my (@verbs, @why);
    if (@warm) {
        push @why, join(', ', @warm) . (@warm > 1 ? ' are warm and not held' : ' is warm and not held') . ' and would take over the boot server during the restart';
        push @verbs, map { "hps-bootstrap ips-float $_ --hold --apply" } @warm;
    }
    if ($on eq 'on') {
        push @why, "$name has IPS_FLOAT=on and its float daemon would read the restart as a crash";
        push @verbs, "hps-bootstrap ips-float $name --disable --apply";
    }
    fail_with(3, 'nothing was changed: ' . join('; ', @why) . ': run ' . join(' and ', @verbs) . ' first (docs/BOOTSTRAP.md, "New code on a floating pair"), or carry with --no-restart');
}

# ips_carry(%o): host, from (http://A.B.C.D[:PORT]), manifest (64 hex), no_restart, apply. New code and package sets for the boot server that
# runs on the layer host HOST, from a named boot server that published them (hps-node carry-publish): the fixed call of the layer script
# bootstrap-ips-carry, a dry run unless apply (docs/BOOTSTRAP.md, "New code and package sets for a boot server on a layer host"). HOST must be the
# host the cluster key ips_active_host names (this boot server runs there) and of TYPE BSL; the script refuses a host with no IPS_IMAGE and, with
# apply, a restart on a host with IPS_FLOAT=on. The arguments are checked here and again by the script and by the operator API's gate.
sub ips_carry ($self, %o) {
    my $oct = qr/(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/;
    my $from = $o{from};
    fail_with(2, '--from and --manifest are required') unless defined $from && defined $o{manifest};
    fail_with(2, '--from is http://A.B.C.D[:PORT], an IPv4 address and an optional port, nothing else')
        unless $from =~ m{\Ahttp://$oct\.$oct\.$oct\.$oct(?::([1-9][0-9]{0,4}))?\z} && (!defined $1 || $1 <= 65535);
    fail_with(2, '--manifest is 64 lowercase hex digits') unless $o{manifest} =~ /\A[0-9a-f]{64}\z/;
    my $mac = $self->bsl_mac($o{host});
    my $reg = $self->{registry};
    my $name = $reg->host_get($mac, 'HOSTNAME');
    my $active = $self->cluster_value('ips_active_host');
    fail_with(3, 'this boot server does not know which layer host it runs on (the cluster key ips_active_host is not set): ips-carry is run through the boot server that serves now')
        unless defined $active;
    fail_with(3, "host $o{host} is not the layer host this boot server runs on ($active, ips_active_host): ips-carry is run through the operator API of the active boot server, for its own host")
        unless (defined $name && length $name && $active eq $name) || lc $active eq lc $mac;
    $self->carry_float_refusal($mac, $name // $o{host}) if $o{apply} && !$o{no_restart};
    my @args = ('--from', $from, '--manifest', $o{manifest});
    push @args, '--no-restart' if $o{no_restart};
    push @args, '--apply' if $o{apply};
    my $short = substr($o{manifest}, 0, 16);
    my $label = HPS::Event::subject_token($name // $o{host});
    my $by = HPS::Event::acting_user('operator');
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-ips-carry', args => \@args);
    my @notes;
    if ($o{apply}) {
        my $rc = $r->{rc} // 1;
        my $done = ($r->{stdout} // '') =~ /^IPS-CARRY manifest=[0-9a-f]{16} .* (?:done|nothing-to-do)$/m ? 1 : 0;
        my $ok = $rc == 0 && $done;
        HPS::Event::log_event(sub ($l, $m) { $self->_log($l, $m) }, pri => ($ok ? 'info' : 'warning'), kind => 'boot', subject => $label,
            state => ($ok ? 'done' : $rc == 3 ? 'refused' : 'failed'),
            text => "hps-bootstrap ips-carry $label: by $by: manifest=$short from $from" . ($ok ? ($o{no_restart} ? ' (no restart)' : '') : ": exit $rc"));
        push @notes, "hps-bootstrap: ips-carry: check with hps-bootstrap ips-status $o{host}: its code line names the id of the code on the volume; the container runs it once hps-ips.service has restarted"
            if $ok && !$o{no_restart};
    }
    return { %$r, args => \@args, mac => $mac, notes => \@notes };
}

# The cluster VM of a disk host (docs/BOOTSTRAP.md, "The cluster VM"). Two registry records and one file: the key cluster_vm on the
# record of the bootstrap host (JSON: registry_mac, nic_mac, memory_mib, vcpus, bridge, disks), the key bootstrap_host on the record of
# the VM (written when that record exists: an unknown MAC is held by the boot server when the VM first network-boots, and a record made
# earlier would not be held), and CLUSTER_VM_* in bootstrap.conf of the host (bootstrap-cluster-vm, which also holds every check that
# needs the host). The VM's name is fixed: the names its disks have inside it come from it.
use constant CLUSTER_VM_RESERVE_DEFAULT => 8192;    # MiB the layer keeps from the VM when nothing says otherwise: a working default, not established

sub cluster_vm_values ($self, %o) {
    my $oct = qr/[0-9a-f]{2}/;
    my $m = eval { HPS::Registry::normalise_mac($o{mac} // '') };
    fail_with(2, "--mac is a MAC address aa:bb:cc:dd:ee:ff: " . ($o{mac} // '')) unless defined $m;
    fail_with(2, "--mac $o{mac} is a group (multicast) or all-zero address: a machine's NIC has a unicast one")
        if hex(substr($m, 0, 2)) & 1 || $m eq '000000000000';
    my @disks = @{ $o{disks} // [] };
    fail_with(2, 'at least one --disk ID is required (a whole disk of the host by its name under /dev/disk/by-id)') unless @disks;
    fail_with(2, 'at most 8 disks are handed to the cluster VM (vm-define takes no more)') if @disks > 8;
    my %seen;
    for my $d (@disks) {
        fail_with(2, "--disk is a name under /dev/disk/by-id (letters, digits and . _ : @ + -): $d")
            unless $d =~ /\A[A-Za-z0-9][A-Za-z0-9._:\@\+-]{0,199}\z/ && $d !~ /\.\./;
        fail_with(2, "--disk $d is given twice") if $seen{$d}++;
    }
    fail_with(2, '--memory and --reserve do not go together') if defined $o{memory} && defined $o{reserve};
    for my $k (qw(memory vcpus)) {
        fail_with(2, "--$k is a whole number: $o{$k}") if defined $o{$k} && $o{$k} !~ /\A[1-9][0-9]{0,8}\z/;
    }
    fail_with(2, "--reserve is a whole number of MiB: $o{reserve}") if defined $o{reserve} && $o{reserve} !~ /\A(?:0|[1-9][0-9]{0,8})\z/;
    fail_with(2, "--bridge is br-NAME (letters, digits and -, at most 15 characters): $o{bridge}")
        if defined $o{bridge} && $o{bridge} !~ /\Abr-[a-z0-9-]{1,12}\z/;
    return ($m, join(':', $m =~ /($oct)/g), \@disks);
}

sub cluster_vm ($self, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $reg = $self->{registry};
    my @given = grep { defined $o{$_} } qw(mac memory reserve vcpus bridge);
    my $cur = $reg->host_exists($bsl, 'cluster_vm') ? $reg->host_get_json($bsl, 'cluster_vm') : undef;
    $cur = undef unless ref $cur eq 'HASH';
    my $js = JSON::PP->new->canonical;
    if ($o{status}) {
        fail_with(2, '--status goes with no other option') if @given || @{ $o{disks} // [] } || $o{remove} || $o{apply};
        my $r = $self->{runner}->call(mac => $bsl, script => 'cluster-vm-status', args => []);
        return { %$r, args => [], mac => $bsl };
    }
    if ($o{remove}) {
        fail_with(2, '--remove goes with no other option but --apply') if @given || @{ $o{disks} // [] };
        my @args = ('--remove');
        push @args, '--apply' if $o{apply};
        my $r = $self->{runner}->call(mac => $bsl, script => 'bootstrap-cluster-vm', args => \@args);
        my @notes;
        if ($r->{rc} == 0 && $cur) {
            my $vm = $cur->{registry_mac};
            if (!$o{apply}) {
                push @notes, "hps-bootstrap: the registry would lose cluster_vm of $bsl" . (defined $vm ? " and bootstrap_host of $vm" : '');
            }
            else {
                if (defined $vm && $vm =~ /\A[0-9a-f]{12}\z/ && $reg->host_exists($vm) && ($reg->host_get($vm, 'bootstrap_host') // '') eq $bsl) {
                    $reg->host_unset($vm, 'bootstrap_host');
                    push @notes, "hps-bootstrap: bootstrap_host removed from the record of $vm";
                }
                $reg->host_unset($bsl, 'cluster_vm');
                push @notes, "hps-bootstrap: cluster_vm removed from the record of $bsl";
            }
        }
        return { %$r, args => \@args, mac => $bsl, notes => \@notes };
    }

    my ($vm, $nic, $disks) = $self->cluster_vm_values(%o);
    fail_with(3, "host $o{host} has host VMs: a host has either a cluster VM or host VMs, never both (hps-bootstrap host-vm-remove them first)")
        if $reg->host_exists($bsl, 'host_vms');
    # refusals that need the registry, before the host is asked anything and before anything is written
    if ($cur) {
        fail_with(3, "host $o{host} has a cluster VM with the MAC " . ($cur->{nic_mac} // '?') . ": a changed MAC would change the ZFS host id the VM derives from it; take it away first (--remove --apply)")
            if ($cur->{registry_mac} // '') ne $vm;
        my @old = ref $cur->{disks} eq 'ARRAY' ? @{ $cur->{disks} } : ();
        my $same = @old <= @$disks && !grep { $old[$_] ne $disks->[$_] } 0 .. $#old;
        fail_with(3, 'the disks of the record are ' . join(', ', @old) . ": the new list must keep them in that order (the VM names its disks by position, and a pool is made on those names); more disks may follow them; to start again take the VM away first (--remove --apply)")
            unless $same;
    }
    my $owner = $reg->mac_index->{$vm};
    if (defined $owner) {
        fail_with(3, "MAC $nic is a MAC of the bootstrap host $o{host} itself: the VM needs one of its own") if $owner eq $bsl;
        fail_with(3, "MAC $nic is held by another host record: it is listed as a NIC of host $owner") if $owner ne $vm;
        # a record under this MAC is the machine with this MAC (a host is its MAC): it may be linked to this host already, or to none
        # (the VM held by the boot server before the link is written, or taken away by --remove); it may not be linked to another
        # bootstrap host, or be a bootstrap host (TYPE BSL) or run a cluster VM of its own
        my $link = $reg->host_get($vm, 'bootstrap_host');
        my %type = map { $_ => 1 } split /,/, ($reg->host_get($vm, 'TYPE') // '');
        my $why = defined $link && $link ne $bsl ? ", the cluster VM of host $link"
                : $type{BSL} ? ', a bootstrap host (TYPE BSL)'
                : $reg->host_exists($vm, 'cluster_vm') ? ', a host that runs a cluster VM of its own'
                : undef;
        fail_with(3, "MAC $nic is held by another host record ($vm" . (defined $reg->host_get($vm, 'HOSTNAME') ? ', ' . $reg->host_get($vm, 'HOSTNAME') : '') . "$why)")
            if defined $why;
    }
    for my $h (grep { $_ ne $bsl } $reg->host_list_all) {
        next unless $reg->host_exists($h, 'cluster_vm');
        my $c = $reg->host_get_json($h, 'cluster_vm');
        fail_with(3, "MAC $nic is the cluster VM of host $h") if ref $c eq 'HASH' && ($c->{registry_mac} // '') eq $vm;
    }
    for my $h (grep { $_ ne $bsl } $reg->host_list_all) {
        for my $x ($self->host_vms_of($h)) {
            fail_with(3, "MAC $nic is the host VM $x->{name} of host $h") if ($x->{registry_mac} // '') eq $vm;
        }
    }

    # the host decides the rest (the layer's own disks, disks that are not there, memory, a running VM) in a dry run that writes nothing
    # and works out the memory and the CPUs
    my @sel = ('--mac', $nic, map { ('--disk', $_) } @$disks);
    if (defined $o{memory}) { push @sel, '--memory', $o{memory} }
    else {
        my $res = $o{reserve} // $self->cluster_value('bootstrap_reserve_mem_mib') // CLUSTER_VM_RESERVE_DEFAULT;
        fail_with(2, "bootstrap_reserve_mem_mib is a whole number of MiB: $res") unless $res =~ /\A(?:0|[1-9][0-9]{0,8})\z/;
        push @sel, '--reserve', $res;
    }
    push @sel, '--vcpus', $o{vcpus} if defined $o{vcpus};
    push @sel, '--bridge', $o{bridge} if defined $o{bridge};
    my $dry = $self->{runner}->call(mac => $bsl, script => 'bootstrap-cluster-vm', args => \@sel);
    return { %$dry, args => \@sel, mac => $bsl, notes => [] } if $dry->{rc} != 0;
    my ($mem, $cpus, $bridge, $got) = ($dry->{stdout} // '') =~ /^CLUSTER-VM mac=\S+ memory=([0-9]+) vcpus=([0-9]+) bridge=(\S+) disks=(\S+) (?:new|changed|unchanged)\b/m
        or fail_with(1, 'the host answered with no CLUSTER-VM line: ' . ($dry->{stdout} // '') . ($dry->{stderr} // ''));
    my $rec = { registry_mac => $vm, nic_mac => $nic, memory_mib => $mem + 0, vcpus => $cpus + 0, bridge => $bridge, disks => $disks };
    my $linked = $reg->host_exists($vm);
    my @notes = $linked ? (sprintf('hps-bootstrap: the registry already holds a record of %s (%s, TYPE %s, STATE %s): it is the cluster VM of %s from now on',
        $nic, $reg->host_get($vm, 'HOSTNAME') // 'no name', $reg->host_get($vm, 'TYPE') // 'none', $reg->host_get($vm, 'STATE') // 'none', $o{host})) : (
        "hps-bootstrap: the registry has no record of $nic yet: the boot server holds the VM when it first network-boots, and bootstrap_host is written then; run this verb again with the same arguments (it changes nothing else)");
    return { %$dry, args => \@sel, mac => $bsl, notes => [ "hps-bootstrap: the registry would get cluster_vm on $bsl" . ($linked ? " and bootstrap_host on $vm" : ''), @notes ] }
        unless $o{apply};

    # apply: the registry first (the host's dry run has said it can be done), the file next; a failure of the file puts the registry back
    my $cur_text = $cur ? $js->encode($cur) : undef;
    my $link_was = $linked ? $reg->host_get($vm, 'bootstrap_host') : undef;
    $reg->host_set($bsl, 'cluster_vm', $rec) unless defined $cur_text && $cur_text eq $js->encode($rec);
    $reg->host_set($vm, 'bootstrap_host', $bsl) if $linked && (!defined $link_was || $link_was ne $bsl);
    my @args = ('--mac', $nic, (map { ('--disk', $_) } @$disks), '--memory', $mem, '--vcpus', $cpus, '--bridge', $bridge, '--apply');
    my $r = $self->{runner}->call(mac => $bsl, script => 'bootstrap-cluster-vm', args => \@args);
    if ($r->{rc} != 0) {
        if (defined $cur) { $reg->host_set($bsl, 'cluster_vm', $cur) } else { $reg->host_unset($bsl, 'cluster_vm') }
        if ($linked && (!defined $link_was || $link_was ne $bsl)) { if (defined $link_was) { $reg->host_set($vm, 'bootstrap_host', $link_was) } else { $reg->host_unset($vm, 'bootstrap_host') } }
        push @notes, 'hps-bootstrap: the host did not take the record: the registry is as it was';
    }
    else {
        unshift @notes, "hps-bootstrap: cluster_vm written on $bsl" . ($linked ? " and bootstrap_host on $vm" : '');
    }
    return { %$r, args => \@args, mac => $bsl, notes => \@notes, record => $rec };
}

# The host VMs of a disk host (docs/BOOTSTRAP.md, "Host VMs"): a host that has no cluster VM runs several named VMs above its layer. One
# registry key and one file per VM: the key host_vms on the record of the bootstrap host (a JSON array of objects: name, order, registry_mac,
# nic_mac, memory_mib, vcpus, bridges and disks), bootstrap_host on the record of each VM when that record exists (as for the cluster VM),
# and /hps-persist/host-vms/NAME.conf on the host (bootstrap-host-vm, which also holds every check that needs the host). The verbs are
# host-vm-add, host-vm-change, host-vm-remove, host-vm-list, host-vm-console (read only), host-vm-start, host-vm-stop and host-vm-resume; each of the first three is a
# dry run unless apply, and so are start, stop and resume.
sub host_vm_name ($self, $name) {
    fail_with(2, 'the name of a host VM is 1 to 17 characters of a-z, 0-9 and - (not first or last): ' . ($name // ''))
        unless defined $name && $name =~ /\A[a-z0-9](?:[a-z0-9-]{0,15}[a-z0-9])?\z/;
    return $name;
}

# the records of the host VMs of a bootstrap host, by name
sub host_vms_of ($self, $bsl) {
    my $reg = $self->{registry};
    my $v = $reg->host_exists($bsl, 'host_vms') ? $reg->host_get_json($bsl, 'host_vms') : undef;
    return () unless ref $v eq 'ARRAY';
    return sort { $a->{name} cmp $b->{name} } grep { ref $_ eq 'HASH' && defined $_->{name} } @$v;
}

sub host_vms_write ($self, $bsl, @recs) {
    my $reg = $self->{registry};
    if (@recs) { $reg->host_set($bsl, 'host_vms', [ sort { $a->{name} cmp $b->{name} } @recs ]) }
    elsif ($reg->host_exists($bsl, 'host_vms')) { $reg->host_unset($bsl, 'host_vms') }
    return 1;
}

# the host's answer to a call, or the refusal: node scripts of the layer answer a refusal with exit 3 and a line on stderr
sub host_vm_call ($self, $bsl, $script, @args) {
    return $self->{runner}->call(mac => $bsl, script => $script, args => \@args);
}

sub host_vm_set ($self, $mode, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $reg = $self->{registry};
    my $name = $self->host_vm_name($o{name});
    my $js = JSON::PP->new->canonical;
    my @cur = $self->host_vms_of($bsl);
    my ($old) = grep { $_->{name} eq $name } @cur;
    fail_with(3, "host $o{host} has a cluster VM: a host has either a cluster VM or host VMs, never both (hps-bootstrap cluster-vm $o{host} --remove --apply first)")
        if $reg->host_exists($bsl, 'cluster_vm');
    fail_with(3, "host $o{host} has a host VM $name already: hps-bootstrap host-vm-change changes it") if $mode eq 'add' && $old;
    fail_with(3, "host $o{host} has no host VM $name: hps-bootstrap host-vm-add makes it") if $mode eq 'change' && !$old;

    # the figures: given, else (a change) those of the record
    my %v;
    for my $k (qw(mac memory vcpus order)) {
        my $given = $o{$k};
        if (!defined $given && $old) {
            $given = { mac => $old->{nic_mac}, memory => $old->{memory_mib}, vcpus => $old->{vcpus}, order => $old->{order} }->{$k};
        }
        fail_with(2, "--$k is needed") unless defined $given;
        $v{$k} = $given;
    }
    my $m = eval { HPS::Registry::normalise_mac($v{mac}) };
    fail_with(2, "--mac is a MAC address aa:bb:cc:dd:ee:ff: $v{mac}") unless defined $m;
    fail_with(2, "--mac $v{mac} is a group (multicast) or all-zero address: a machine's NIC has a unicast one")
        if hex(substr($m, 0, 2)) & 1 || $m eq '000000000000';
    my $nic = join(':', $m =~ /([0-9a-f]{2})/g);
    for my $k (qw(memory vcpus)) { fail_with(2, "--$k is a whole number: $v{$k}") unless $v{$k} =~ /\A[1-9][0-9]{0,8}\z/ }
    fail_with(2, "--order is a whole number from 0 to 99: $v{order}") unless $v{order} =~ /\A[0-9]{1,2}\z/;
    $v{order} += 0;
    fail_with(2, "--reserve is a whole number of MiB: $o{reserve}") if defined $o{reserve} && $o{reserve} !~ /\A(?:0|[1-9][0-9]{0,8})\z/;
    my @disks = @{ $o{disks} // [] } ? @{ $o{disks} } : $old ? @{ $old->{disks} // [] } : ();
    fail_with(2, 'at most 8 disks are handed to a host VM (vm-define takes no more)') if @disks > 8;
    my %seen;
    for my $d (@disks) {
        fail_with(2, "--disk is a name under /dev/disk/by-id (letters, digits and . _ : @ + -): $d")
            unless $d =~ /\A[A-Za-z0-9][A-Za-z0-9._:\@\+-]{0,199}\z/ && $d !~ /\.\./;
        fail_with(2, "--disk $d is given twice") if $seen{$d}++;
    }
    my @bridges = @{ $o{bridges} // [] } ? @{ $o{bridges} } : $old ? @{ $old->{bridges} // [] } : ();
    fail_with(2, 'at most 4 bridges (NICs) go to a host VM') if @bridges > 4;
    %seen = ();
    for my $b (@bridges) {
        fail_with(2, "--bridge is br-NAME (letters, digits and -, at most 15 characters): $b") unless $b =~ /\Abr-[a-z0-9-]{1,12}\z/;
        fail_with(2, "--bridge $b is given twice") if $seen{$b}++;
    }

    # the SMBIOS identity: the rule of the workload definition's hardware.smbios; a change keeps what it is not given
    my $sm_re = qr/\A[A-Za-z0-9][A-Za-z0-9 ._-]{0,62}\z/;
    my %sm = ref $old && ref $old->{smbios} eq 'HASH' ? %{ $old->{smbios} } : ();
    %sm = () if $o{no_smbios};
    for my $k (qw(vendor product serial)) {
        my $g = $o{"smbios_$k"};
        next unless defined $g;
        fail_with(2, "--smbios-$k is 1 to 63 characters of letters, digits, space, . _ - (starting with a letter or digit): $g") unless $g =~ $sm_re;
        $sm{$k} = $g;
    }
    fail_with(2, '--smbios-vendor and --smbios-product are given together (the serial alone is optional)') if %sm && !(defined $sm{vendor} && defined $sm{product});

    # refusals that need the registry, before the host is asked anything and before anything is written
    if ($old) {
        fail_with(3, "host VM $name has the MAC " . ($old->{nic_mac} // '?') . ": a changed MAC would change the ZFS host id the VM derives from it; take it away first (host-vm-remove --apply)")
            if ($old->{registry_mac} // '') ne $m;
        my @od = ref $old->{disks} eq 'ARRAY' ? @{ $old->{disks} } : ();
        my $same = @od <= @disks && !grep { $od[$_] ne $disks[$_] } 0 .. $#od;
        fail_with(3, 'the disks of the record are ' . join(', ', @od) . ": the new list must keep them in that order (the VM names its disks by position, and a pool is made on those names); more disks may follow them; to start again take the VM away first (host-vm-remove --apply)")
            unless $same;
    }
    for my $x (grep { $_->{name} ne $name } @cur) {
        fail_with(3, "MAC $nic is the MAC of the host VM $x->{name} of $o{host}") if ($x->{registry_mac} // '') eq $m;
        my %theirs = map { $_ => 1 } @{ $x->{disks} // [] };
        for my $d (@disks) { fail_with(3, "disk $d is named by the host VM $x->{name}: a whole disk goes to one VM") if $theirs{$d} }
    }
    if ($mode eq 'add') {
        require HPS::Workload::HostVm;
        my ($wl) = HPS::Workload::HostVm::workloads_with_mac($reg, $m);
        fail_with(3, "MAC $nic is the NIC of VM $wl->{vm} of the workload $wl->{workload}, still recorded: release it first (hps-workload release $wl->{workload})") if $wl;
    }
    my $owner = $reg->mac_index->{$m};
    if (defined $owner) {
        fail_with(3, "MAC $nic is a MAC of the bootstrap host $o{host} itself: the VM needs one of its own") if $owner eq $bsl;
        fail_with(3, "MAC $nic is held by another host record: it is listed as a NIC of host $owner") if $owner ne $m;
        my $link = $reg->host_get($m, 'bootstrap_host');
        my %type = map { $_ => 1 } split /,/, ($reg->host_get($m, 'TYPE') // '');
        my $why = defined $link && $link ne $bsl ? ", a VM of host $link"
                : $type{BSL} ? ', a bootstrap host (TYPE BSL)'
                : $reg->host_exists($m, 'cluster_vm') || $reg->host_exists($m, 'host_vms') ? ', a host that runs VMs of its own'
                : undef;
        fail_with(3, "MAC $nic is held by another host record ($m" . (defined $reg->host_get($m, 'HOSTNAME') ? ', ' . $reg->host_get($m, 'HOSTNAME') : '') . "$why)")
            if defined $why;
    }
    for my $h (grep { $_ ne $bsl } $reg->host_list_all) {
        if ($reg->host_exists($h, 'cluster_vm')) {
            my $c = $reg->host_get_json($h, 'cluster_vm');
            fail_with(3, "MAC $nic is the cluster VM of host $h") if ref $c eq 'HASH' && ($c->{registry_mac} // '') eq $m;
        }
        for my $x ($self->host_vms_of($h)) {
            fail_with(3, "MAC $nic is the host VM $x->{name} of host $h") if ($x->{registry_mac} // '') eq $m;
        }
    }

    # the host decides the rest (the layer's own disks, disks that are not there, memory and vcpus in total, a running VM)
    my $res = $o{reserve} // $self->cluster_value('bootstrap_reserve_mem_mib') // CLUSTER_VM_RESERVE_DEFAULT;
    fail_with(2, "bootstrap_reserve_mem_mib is a whole number of MiB: $res") unless $res =~ /\A(?:0|[1-9][0-9]{0,8})\z/;
    my @sel = ('--set', $name, '--mac', $nic, '--memory', $v{memory}, '--vcpus', $v{vcpus}, '--order', $v{order}, '--reserve', $res,
        (map { ('--bridge', $_) } @bridges), (map { ('--disk', $_) } @disks),
        (map { defined $sm{$_} ? ("--smbios-$_", $sm{$_}) : () } qw(vendor product serial)));
    my $dry = $self->host_vm_call($bsl, 'bootstrap-host-vm', @sel);
    return { %$dry, args => \@sel, mac => $bsl, notes => [] } if $dry->{rc} != 0;
    my ($got_bridges) = ($dry->{stdout} // '') =~ /^HOST-VM name=\Q$name\E order=[0-9]+ mac=\S+ memory=[0-9]+ vcpus=[0-9]+ bridges=(\S+) disks=\S+ (?:new|changed|unchanged)\b/m
        or fail_with(1, 'the host answered with no HOST-VM line: ' . ($dry->{stdout} // '') . ($dry->{stderr} // ''));
    my $rec = { name => $name, order => $v{order}, registry_mac => $m, nic_mac => $nic, memory_mib => $v{memory} + 0, vcpus => $v{vcpus} + 0,
        bridges => [ split /,/, $got_bridges ], disks => [@disks], (%sm ? (smbios => { %sm }) : ()) };
    my $linked = $reg->host_exists($m);
    my @notes = $linked ? (sprintf('hps-bootstrap: the registry already holds a record of %s (%s, TYPE %s, STATE %s): it is the host VM %s of %s from now on',
        $nic, $reg->host_get($m, 'HOSTNAME') // 'no name', $reg->host_get($m, 'TYPE') // 'none', $reg->host_get($m, 'STATE') // 'none', $name, $o{host})) : (
        "hps-bootstrap: the registry has no record of $nic yet: the boot server holds the VM when it first network-boots, and bootstrap_host is written then; run this verb again with the same arguments (it changes nothing else)");
    return { %$dry, args => \@sel, mac => $bsl, notes => [ "hps-bootstrap: the registry would get host_vms ($name) on $bsl" . ($linked ? " and bootstrap_host on $m" : ''), @notes ] }
        unless $o{apply};

    # apply: the registry first (the host's dry run has said it can be done), the file next; a failure of the file puts the registry back
    my $link_was = $linked ? $reg->host_get($m, 'bootstrap_host') : undef;
    my @new = ((grep { $_->{name} ne $name } @cur), $rec);
    $self->host_vms_write($bsl, @new) unless $old && $js->encode($old) eq $js->encode($rec);
    $reg->host_set($m, 'bootstrap_host', $bsl) if $linked && (!defined $link_was || $link_was ne $bsl);
    my @args = (@sel, '--apply');
    my $r = $self->host_vm_call($bsl, 'bootstrap-host-vm', @args);
    if ($r->{rc} != 0) {
        $self->host_vms_write($bsl, @cur);
        if ($linked && (!defined $link_was || $link_was ne $bsl)) { if (defined $link_was) { $reg->host_set($m, 'bootstrap_host', $link_was) } else { $reg->host_unset($m, 'bootstrap_host') } }
        push @notes, 'hps-bootstrap: the host did not take the record: the registry is as it was';
    }
    else {
        unshift @notes, "hps-bootstrap: host_vms ($name) written on $bsl" . ($linked ? " and bootstrap_host on $m" : '');
    }
    return { %$r, args => \@args, mac => $bsl, notes => \@notes, record => $rec };
}

sub host_vm_add ($self, %o) { return $self->host_vm_set('add', %o) }
sub host_vm_change ($self, %o) { return $self->host_vm_set('change', %o) }

sub host_vm_remove ($self, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $reg = $self->{registry};
    my $name = $self->host_vm_name($o{name});
    my @cur = $self->host_vms_of($bsl);
    my ($old) = grep { $_->{name} eq $name } @cur;
    my @args = ('--remove', $name);
    push @args, '--apply' if $o{apply};
    my $r = $self->host_vm_call($bsl, 'bootstrap-host-vm', @args);
    my @notes;
    if ($r->{rc} == 0 && $old) {
        my $vm = $old->{registry_mac};
        if (!$o{apply}) {
            push @notes, "hps-bootstrap: the registry would lose host_vms ($name) of $bsl" . (defined $vm ? " and bootstrap_host of $vm" : '');
        }
        else {
            if (defined $vm && $vm =~ /\A[0-9a-f]{12}\z/ && $reg->host_exists($vm) && ($reg->host_get($vm, 'bootstrap_host') // '') eq $bsl) {
                $reg->host_unset($vm, 'bootstrap_host');
                push @notes, "hps-bootstrap: bootstrap_host removed from the record of $vm";
            }
            $self->host_vms_write($bsl, grep { $_->{name} ne $name } @cur);
            push @notes, "hps-bootstrap: host VM $name removed from the record of $bsl";
        }
    }
    return { %$r, args => \@args, mac => $bsl, notes => \@notes };
}

# start and stop: the unit of one instance, through the host; no registry key changes
sub host_vm_power ($self, $what, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $name = $self->host_vm_name($o{name});
    my @args = ("--$what", $name);
    push @args, '--apply' if $o{apply};
    my $r = $self->host_vm_call($bsl, 'bootstrap-host-vm', @args);
    return { %$r, args => \@args, mac => $bsl };
}
sub host_vm_start ($self, %o) { return $self->host_vm_power('start', %o) }
sub host_vm_stop ($self, %o) { return $self->host_vm_power('stop', %o) }

# resume: a VM libvirt has paused (an I/O error, as a rule), through the host; a dry run unless apply; --any-reason also resumes a VM
# paused for another reason (the disk check is for an I/O-error pause only); no registry key changes
sub host_vm_resume ($self, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $name = $self->host_vm_name($o{name});
    my @args = ('--resume', $name);
    push @args, '--any-reason' if $o{any_reason};
    push @args, '--apply' if $o{apply};
    my $r = $self->host_vm_call($bsl, 'bootstrap-host-vm', @args);
    return { %$r, args => \@args, mac => $bsl };
}

sub host_vm_list ($self, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $r = $self->host_vm_call($bsl, 'host-vm-status');
    my @notes;
    if ($r->{rc} == 0) {
        my %on_host = map { $_ => 1 } ($r->{stdout} // '') =~ /^HOST-VM name=(\S+)/mg;
        my %in_reg = map { $_->{name} => 1 } $self->host_vms_of($bsl);
        push @notes, "hps-bootstrap: the registry names the host VM $_ and the host has no record of it" for grep { !$on_host{$_} } sort keys %in_reg;
        push @notes, "hps-bootstrap: the host has a record of the host VM $_ and the registry does not name it" for grep { !$in_reg{$_} } sort keys %on_host;
    }
    return { %$r, args => [], mac => $bsl, notes => \@notes };
}

# console: the tail of the serial console log of one host VM (vm-console-log of the host, read only), or with qemu the QEMU process log;
# lines 1 to 2000, default 200. The arguments are checked here and again by the script; no registry key changes.
sub host_vm_console ($self, %o) {
    my $bsl = $self->bsl_mac($o{host});
    my $name = $self->host_vm_name($o{name});
    my $lines = $o{lines} // 200;
    fail_with(2, "--lines is a number from 1 to 2000: $lines") unless $lines =~ /\A[1-9][0-9]{0,3}\z/ && $lines <= 2000;
    my @args = ($name, '--lines', $lines + 0);
    push @args, '--qemu' if $o{qemu};
    my $r = $self->host_vm_call($bsl, 'vm-console-log', @args);
    return { %$r, args => \@args, mac => $bsl };
}

1;
