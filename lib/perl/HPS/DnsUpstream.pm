package HPS::DnsUpstream;
# The cluster as the DNS upstream of the routers under it (IPS-64, docs/NETWORKING-DNS.md).
# What the boot server's dnsmasq is told, generated from the registry alone:
#
#   services/dns_servers     dnsmasq --servers-file (re-read at SIGHUP): one
#                              server=/<segment>.<cluster domain>/<router address>
#                            per segment whose router (a machine with provides_network that has a
#                            leg on the segment) has a leased or reserved address outside every
#                            segment, then server=<upstream> for each network_dns_upstream
#   services/dns_permit.nft  an nftables file that admits DNS to the resolver's addresses only
#                            from the permitted sources (dnsmasq has no source list of its own)
#
# The cluster's own domain is answered by the main dnsmasq.conf (domain= and local=/<domain>/ with
# the hosts file); a segment's domain is more specific than the cluster's, so its forward wins.
#
# plan(%in) is pure: it takes what the registry holds as plain data and returns the plan with the
# reason of every line. gather($reg, $cluster) reads the registry (cluster keys, the layout, the
# workload records, the reservations, the leases). Nothing here writes a registry key or calls a node.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Workload::List ();

my $IP_RE = qr/\A(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\z/;

sub _ip2n ($ip) { return unpack('N', pack('C4', split /\./, $ip)) }
sub _n2ip ($n)  { return join '.', unpack('C4', pack('N', $n)) }

# network_of('10.1.2.3/24'): '10.1.2.0/24', or undef when it is not an IPv4 network.
sub network_of ($cidr) {
    my ($ip, $p) = ($cidr // '') =~ m{\A([0-9.]+)/([0-9]{1,2})\z};
    return unless defined $ip && $ip =~ $IP_RE && $p <= 32;
    my $mask = $p == 0 ? 0 : (0xFFFFFFFF << (32 - $p)) & 0xFFFFFFFF;
    return _n2ip(_ip2n($ip) & $mask) . "/$p";
}

sub _list ($v) { return grep { length } split /[,\s]+/, $v // '' }

# plan(domain, mode, upstream => [], permit => [], listen => [], ips_ip, own_cidr => [{cidr, reason}],
#      layout => {}, vms => [{workload, vm, provides_network, nics => [{net, mac}], addresses => [{net, ip, source, reserved?}]}])
sub plan (%in) {
    my $domain = lc($in{domain} // '');
    my $layout = $in{layout} // {};
    my @upstream = @{ $in{upstream} // [] };
    my @listen = grep { defined && length } ($in{ips_ip}, @{ $in{listen} // [] });
    my %is_listen = map { $_ => 1 } @listen;
    my $p = { domain => $domain, mode => $in{mode} // 'root', upstream => \@upstream, listen => \@listen,
        forwards => [], noforward => [], permit => [], warnings => [] };

    my @vxlan = sort grep { ref $layout->{$_} eq 'HASH' && ($layout->{$_}{kind} // '') eq 'vxlan' && ($layout->{$_}{purpose} // '') eq 'workload' } keys %$layout;
    my %is_vxlan = map { $_ => 1 } grep { ref $layout->{$_} eq 'HASH' && ($layout->{$_}{kind} // '') eq 'vxlan' } keys %$layout;

    # --- one forward per segment, to the router that declares provides_network on it
    my %router_src;
    for my $seg (@vxlan) {
        my $fqdn = "$seg.$domain";
        my @routers = sort { $a->{workload} cmp $b->{workload} || $a->{vm} cmp $b->{vm} }
            grep { $_->{provides_network} && grep { defined $_->{net} && $_->{net} eq $seg } @{ $_->{nics} // [] } } @{ $in{vms} // [] };
        if (!@routers) {
            push @{ $p->{noforward} }, { segment => $seg, domain => $fqdn, reason => "no machine declares provides_network with a leg on $seg" };
            next;
        }
        my $r = $routers[0];
        my $why_more = @routers > 1 ? '; also declared by ' . join(', ', map { "$_->{workload}/$_->{vm}" } @routers[ 1 .. $#routers ]) . ' (only the first by name is used)' : '';
        my @out = grep { defined $_->{net} && $_->{net} ne $seg && !$is_vxlan{ $_->{net} } } @{ $r->{addresses} // [] };
        if (!@out) {
            my @any = map { $_->{net} // '?' } @{ $r->{addresses} // [] };
            push @{ $p->{noforward} }, { segment => $seg, domain => $fqdn, workload => $r->{workload}, vm => $r->{vm},
                reason => "$r->{vm} of $r->{workload} declares provides_network on $seg but has no leased or reserved address on a network outside the segments"
                    . (@any ? ' (it has one on ' . join(', ', @any) . ')' : ' (it has none on any network)') . $why_more };
            next;
        }
        my $a = $out[0];
        my $how = $a->{source} eq 'dhcp-lease' ? ($a->{reserved} ? 'its reserved lease' : 'its lease') : 'its reservation (no lease now)';
        if ($is_listen{ $a->{ip} }) {
            push @{ $p->{noforward} }, { segment => $seg, domain => $fqdn, workload => $r->{workload}, vm => $r->{vm},
                reason => "$r->{vm}'s address $a->{ip} is an address this resolver answers on: a forward there would loop" };
            next;
        }
        push @{ $p->{forwards} }, { segment => $seg, domain => $fqdn, address => $a->{ip}, workload => $r->{workload}, vm => $r->{vm}, net => $a->{net}, source => $a->{source},
            reason => "$r->{vm} of $r->{workload} declares provides_network with a leg on $seg; its address on $a->{net} is $a->{ip}, $how"
                . (@out > 1 ? '; it has other outside legs (' . join(', ', map { "$_->{net} $_->{ip}" } @out[ 1 .. $#out ]) . '), the first by NIC order is used' : '') . $why_more };
        $router_src{ $a->{ip} } = "outside address of $r->{vm} ($r->{workload}), the router of $seg";
    }
    # a router on no segment of the layout still declares provides_network: its outside addresses may ask
    for my $vm (sort { $a->{workload} cmp $b->{workload} || $a->{vm} cmp $b->{vm} } grep { $_->{provides_network} } @{ $in{vms} // [] }) {
        for my $a (grep { defined $_->{net} && !$is_vxlan{ $_->{net} } } @{ $vm->{addresses} // [] }) {
            $router_src{ $a->{ip} } //= "outside address of $vm->{vm} ($vm->{workload}), a machine that declares provides_network";
        }
    }

    # --- who may ask
    my %seen;
    my $add = sub ($cidr, $kind, $reason) { return if $seen{$cidr}++; push @{ $p->{permit} }, { cidr => $cidr, kind => $kind, reason => $reason } };
    $add->($_->{cidr}, 'own', $_->{reason}) for @{ $in{own_cidr} // [] };
    $add->("$_/32", 'router', $router_src{$_}) for sort { _ip2n($a) <=> _ip2n($b) } keys %router_src;
    $add->(network_of($_) // $_, 'configured', 'network_dns_permit') for @{ $in{permit} // [] };

    # --- what everything else goes to
    if (@upstream) {
        $p->{rest} = ($p->{mode} eq 'forward' ? 'every name that is not the cluster\'s own is forwarded to ' : 'every name that is not the cluster\'s own or a segment\'s is forwarded to ')
            . join(', ', @upstream) . ' (network_dns_upstream, mode ' . $p->{mode} . ')';
    } else {
        $p->{rest} = 'no network_dns_upstream: names that are not the cluster\'s own or a segment\'s are refused; the cluster answers its own names only';
        push @{ $p->{warnings} }, 'mode forward has no upstream' if $p->{mode} eq 'forward';
    }
    return $p;
}

# servers_file($plan): the text of services/dns_servers.
sub servers_file ($p) {
    my $t = "# written by hps-dns-upstream from the registry; do not edit\n"
        . "# a segment's domain goes to the router that declares provides_network on it; the rest to network_dns_upstream\n";
    $t .= "server=/$_->{domain}/$_->{address}\n" for @{ $p->{forwards} };
    $t .= "server=$_\n" for @{ $p->{upstream} };
    return $t;
}

# nft_file($plan): the text of services/dns_permit.nft. The table is declared, deleted and declared
# again, so loading the file twice replaces it. Only DNS to the resolver's own addresses is touched.
sub nft_file ($p) {
    my $addrs = join(', ', @{ $p->{listen} });
    my $set = join(', ', map { $_->{cidr} } @{ $p->{permit} });
    return "# written by hps-dns-upstream from the registry; do not edit\n"
        . "# dnsmasq cannot restrict queries by source address: this file does (nft -f; docs/NETWORKING-DNS.md)\n"
        . "table inet hps_dns_permit\n"
        . "delete table inet hps_dns_permit\n"
        . "table inet hps_dns_permit {\n"
        . "\tset permitted {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { $set }\n\t}\n"
        . "\tchain input {\n\t\ttype filter hook input priority -5; policy accept;\n"
        . "\t\tip daddr { $addrs } udp dport 53 ip saddr != \@permitted drop\n"
        . "\t\tip daddr { $addrs } tcp dport 53 ip saddr != \@permitted drop\n"
        . "\t\t# what else dnsmasq serves (TFTP, DHCP) is not offered on these addresses to anyone\n"
        . "\t\tip daddr { $addrs } udp dport { 67, 69 } drop\n"
        . "\t}\n}\n";
}

# render($plan): what an operator reads before it is live.
sub render ($p) {
    my $o = "DNS upstream of the cluster (domain $p->{domain}, mode $p->{mode})\n\n";
    $o .= "Answers itself: $p->{domain} and the names of the hosts file (the main dnsmasq.conf: domain= and local=/$p->{domain}/)\n";
    $o .= "Answers on: " . join(', ', @{ $p->{listen} }) . "\n\n";
    $o .= "Forwards (services/dns_servers):\n";
    $o .= "  $_->{domain} -> $_->{address}\n    why: $_->{reason}\n" for @{ $p->{forwards} };
    $o .= "  none\n" unless @{ $p->{forwards} };
    $o .= "  everything else: $p->{rest}\n";
    if (@{ $p->{noforward} }) {
        $o .= "\nNo forward (the segment's names are not answered by the cluster):\n";
        $o .= "  $_->{domain}: $_->{reason}\n" for @{ $p->{noforward} };
    }
    $o .= "\nPermitted to resolve (services/dns_permit.nft; every other source is dropped on the addresses above):\n";
    $o .= "  $_->{cidr} ($_->{kind}): $_->{reason}\n" for @{ $p->{permit} };
    if (@{ $p->{warnings} }) { $o .= "\nWarnings:\n"; $o .= "  $_\n" for @{ $p->{warnings} } }
    return $o;
}

# gather($reg, $cluster, now => epoch, leases_file => path): the inputs of plan() from the registry.
sub gather ($reg, $c, %o) {
    my $get = sub ($k) { return $reg->cluster_exists($c, $k) ? scalar $reg->cluster_get($c, $k) : undef };
    my $json = sub ($k) { my $v = eval { $reg->cluster_exists($c, $k) ? $reg->cluster_get_json($c, $k) : undef }; return $v };
    my $str = sub ($k) { my $v = $get->($k); $v = '' unless defined $v; $v =~ s/\A\s*"?|"?\s*\z//g; return $v };
    my $layout = $json->('network_layout');
    $layout = {} unless ref $layout eq 'HASH';
    my $ips_ip = $str->('network_dhcp_ip');
    my $cidr = $str->('network_cidr');
    my @own;
    push @own, { cidr => network_of($cidr), reason => 'the provisioning network (network_cidr)' } if network_of($cidr);
    for my $n (sort keys %$layout) {
        next unless ref $layout->{$n} eq 'HASH' && ($layout->{$n}{purpose} // '') eq 'provisioning' && defined $layout->{$n}{cidr};
        my $net = network_of($layout->{$n}{cidr}) or next;
        push @own, { cidr => $net, reason => "layout network $n (purpose provisioning)" };
    }
    my $leases = HPS::Workload::List::leases($o{leases_file} // HPS::Workload::List::leases_file(), $o{now} // time);
    my @vms;
    for my $key (sort grep { /\Aworkload_[a-z][a-z0-9-]{0,31}\z/ } $reg->cluster_list($c)) {
        (my $name = $key) =~ s/\Aworkload_//;
        my $rec = $json->($key);
        next unless ref $rec eq 'HASH' && ref $rec->{vms} eq 'HASH';
        my $r = $json->("workloadnet_$name");
        my %resv = ref $r eq 'HASH' ? (map { ($_->{mac} => $_->{ip}) } map { @{ $r->{$_} } } keys %$r) : ();
        for my $vm (sort keys %{ $rec->{vms} }) {
            my $rv = $rec->{vms}{$vm};
            next unless ref $rv eq 'HASH' && $rv->{provides_network};
            push @vms, { workload => $name, vm => $vm, provides_network => 1,
                nics => [ HPS::Workload::List::nics($rv, $layout) ],
                addresses => HPS::Workload::List::addresses($rv, $layout, $leases, \%resv) };
        }
    }
    return (domain => lc $str->('network_dns_domain'), mode => ($str->('network_dns_mode') || 'root'),
        upstream => [ _list($str->('network_dns_upstream')) ], permit => [ _list($str->('network_dns_permit')) ],
        listen => [ _list($str->('network_dns_listen')) ], ips_ip => $ips_ip, own_cidr => \@own, layout => $layout, vms => \@vms);
}

# write_files($plan, $dir): write services/dns_servers and dns_permit.nft atomically; returns
# the list of names whose content changed.
sub write_files ($p, $dir) {
    require File::Path;
    File::Path::make_path($dir) unless -d $dir;
    my %files = (dns_servers => servers_file($p), 'dns_permit.nft' => nft_file($p));
    my @changed;
    for my $name (sort keys %files) {
        my $f = "$dir/$name";
        my $old;
        if (open(my $in, '<', $f)) { local $/; $old = <$in>; close $in }
        next if defined $old && $old eq $files{$name};
        my $tmp = "$f.tmp.$$";
        open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
        print {$fh} $files{$name};
        close($fh) or die "cannot write $tmp: $!\n";
        rename($tmp, $f) or die "cannot rename $tmp to $f: $!\n";
        push @changed, $name;
    }
    return @changed;
}

# state_file_name: where the shell side records whether the permit rules were loaded.
sub state_file_name { return 'dns_permit.state' }

# read_state($dir): the shell side's record: { loaded => 0|1, addresses => [..], cause => text }.
# No record is "not loaded": the rules have never been loaded by dns_regenerate or the service start.
sub read_state ($dir) {
    my $f = "$dir/" . state_file_name();
    my $line;
    if (open(my $in, '<', $f)) { $line = <$in>; close $in }
    $line //= '';
    chomp $line;
    return { loaded => 1, addresses => [ _list($1) ], cause => '' } if $line =~ /\Aloaded\s+(.*)\z/;
    return { loaded => 0, addresses => [], cause => $1 } if $line =~ /\Anot-loaded\s+(.*)\z/;
    return { loaded => 0, addresses => [], cause => 'the rules have not been loaded yet' };
}

# serving($plan, $state): one row per extra listen address (the first listen address is the
# provisioning one): { address, serving, text }. dnsmasq listens on an extra address only when the
# rules for it are loaded (create_config_dnsmasq), so this is what the next start of dnsmasq does.
sub serving ($p, $state) {
    my @l = @{ $p->{listen} };
    shift @l;
    my %ok = map { $_ => 1 } ($state->{loaded} ? @{ $state->{addresses} } : ());
    my @rows;
    for my $a (@l) {
        if ($ok{$a}) { push @rows, { address => $a, serving => 1, text => "serving on $a: the permit rules are loaded" } }
        else {
            my $why = $state->{loaded} ? 'the permit rules loaded do not include it' : $state->{cause};
            push @rows, { address => $a, serving => 0, text => "not serving on $a: the permit rules are not loaded" . (length $why ? " ($why)" : '') };
        }
    }
    return \@rows;
}

1;
