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

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    return bless {
        resources => $res,
        registry  => $o{registry} // HPS::Registry->new,
        runner    => $o{runner} // HPS::Storage::Runner::HpsRun->new,
    }, $class;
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
    return { %$r, args => \@args, mac => $mac, version => $ver };
}

# refuse_holder($mac, $name): the design's rule that an update never names the host that holds the running boot server
# (plans/steps-12-14-design.md, "An update": the standby is updated first, the holder only after the boot server has moved to the
# other host). NOT ENFORCED YET: the holder and standby state is not built (a later part of step 14), and nothing here guesses who the
# holder is. When that state exists this is the one place to refuse, with fail_with(3, "host NAME holds the boot server: ..."),
# before any call reaches the host. docs/BOOTSTRAP.md, "Updating the image", says the same.
sub refuse_holder ($self, $mac, $name) {
    return;
}

# update(%o): host, image (a published version, default the newest), apply, dry_run, rollback. A fixed call of the node script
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
    $self->refuse_holder($mac, $reg->host_get($mac, 'HOSTNAME'));
    my $r = $self->{runner}->call(mac => $mac, script => 'bootstrap-update', args => \@args);
    return { %$r, args => \@args, mac => $mac, (defined $ver ? (version => $ver) : ()) };
}

# The fixed calls of the layer's key scripts, by the operator verbs state-key and key-server of hps-bootstrap: one script of
# the allowlist and one word of its own, never an argument of the operator's. The one exception is state-key servers: its
# arguments are 1 to 8 key server URLs, each of the form check_key_servers accepts, none twice, and nothing else.
my %REMOTE = (
    'state-key'  => { script => 'state-key-remote',  words => [qw(check init status servers)] },
    'key-server' => { script => 'key-server-remote', words => [qw(setup status)] },
);

# remote($verb, $host, $word, @urls): call that script on a registered host of TYPE BSL. @urls only with state-key servers.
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
    return { %$res, mac => $mac, script => 'disk-show' };
}

1;
