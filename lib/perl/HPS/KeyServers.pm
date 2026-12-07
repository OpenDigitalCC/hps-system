package HPS::KeyServers;
# The key servers of a cluster and whether each answers (docs/STATE-KEYS.md, docs/OPERATOR.md "hps-key-servers"). Read-only:
# nothing is written to the registry, the hosts or the key servers.
#
# Where the facts come from:
#   - the hosts: every registered host whose TYPE has BSL (a disk host with the bootstrap layer);
#   - the key server list, the threshold, whether the volume is open, and each server as the host sees it: the host's own
#     `state-key status`, asked through the one fixed call `state-key-remote status` of the layer's allowlist (the call
#     `hps-bootstrap state-key HOST status` makes); a host that is not paired, or does not answer, is named as such;
#   - whether a server answers now, from the boot server: GET <url>/adv, available only for HTTP 200, a short timeout;
#   - the recovery key server: the cluster key key_server_recovery (URLs), set with hps-cluster-config. A recovery key server
#     is normally not running, so its not answering is expected.
# No key file and no state.jwe content is read or shown: URLs, counts and states only.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use POSIX qw(strftime);
use JSON::PP ();
use HPS::Registry;

our $PROBE_TIMEOUT = 3;
our $RECOVERY_KEY  = 'key_server_recovery';

# a Tang URL as hps-bootstrap deploy accepts it for KEY_SERVERS: http://name or http://a.b.c.d, an optional port
my $URL_RE = qr{\Ahttp://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?\z};

sub new ($class, %o) {
    return bless {
        registry => $o{registry} // HPS::Registry->new,
        runner   => $o{runner},                      # call(mac =>, script =>, args =>) -> {rc, stdout, stderr}
        probe    => $o{probe} // \&probe_http,       # ($url) -> HTTP status (0: no answer)
        now      => $o{now} // sub { time },
        timeout  => $o{timeout} // $PROBE_TIMEOUT,
    }, $class;
}

sub norm_url ($u) {
    return unless defined $u;
    $u =~ s/\s+//g;
    $u =~ s{/+\z}{};
    return $u =~ $URL_RE ? lc $u : undef;
}

# probe_http($url, $timeout): the HTTP status of GET <url>/adv, 0 when nothing answered in time. Uses curl from PATH.
sub probe_http ($url, $timeout = $PROBE_TIMEOUT) {
    return 0 unless defined norm_url($url);
    my $pid = open(my $fh, '-|', 'curl', '-s', '-o', '/dev/null', '-w', '%{http_code}', '--max-time', $timeout, '--', "$url/adv");
    return 0 unless $pid;
    my $code = do { local $/; <$fh> };
    close $fh;
    $code = '' unless defined $code;
    return $code =~ /\A([0-9]{3})\z/ ? $1 + 0 : 0;
}

# parse_status($text): the facts of `state-key status` (text form) of one host. Unknown lines are ignored.
#   { open, mounted, threshold, listed, policy_source, recovery_key, servers => [ {url, state} ] }
sub parse_status ($text) {
    my %r = (open => undef, mounted => undef, threshold => undef, listed => undef, policy_source => undef, recovery_key => undef, servers => []);
    for my $line (split /\n/, $text // '') {
        if ($line =~ /\Avolume:\s+open\b/)                    { $r{open} = 1 }
        elsif ($line =~ /\Avolume:\s+closed\b/)               { $r{open} = 0 }
        elsif ($line =~ /\Amounted:\s+(yes|no)\b/)            { $r{mounted} = $1 eq 'yes' ? 1 : 0 }
        elsif ($line =~ /\Apolicy:\s+threshold\s+([0-9]+)\s+of\s+([0-9]+)\s+\(from the (\w+)\)/) { @r{qw(threshold listed policy_source)} = ($1 + 0, $2 + 0, $3) }
        elsif ($line =~ /\Arecovery key:\s+present\b/)        { $r{recovery_key} = 'present' }
        elsif ($line =~ /\Arecovery key:\s+none\b/)           { $r{recovery_key} = 'none' }
        elsif ($line =~ /\Akey server:\s+(\S+)\s+(reachable|unreachable)\b/) {
            my $u = norm_url($1);
            push @{ $r{servers} }, { url => $u, state => $2 } if defined $u;
        }
    }
    return \%r;
}

sub recovery_urls ($self) {
    my $reg = $self->{registry};
    my $v = eval { $reg->cluster_get($reg->active_cluster, $RECOVERY_KEY) };
    return {} unless defined $v;
    $v =~ s/\A\s*"|"\s*\z//g;
    return { map { $_ => 1 } grep { defined } map { norm_url($_) } split /[\s,]+/, $v };
}

sub bsl_hosts ($self) {
    my $reg = $self->{registry};
    my @out;
    for my $mac (sort $reg->host_list_all) {
        my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
        next unless $type{BSL};
        my $name = $reg->host_get($mac, 'HOSTNAME');
        push @out, { mac => $mac, host => (defined $name && length $name ? $name : $mac) };
    }
    return @out;
}

# served_by: the registered host a URL names (its address or its name), else undef
sub _served_by ($self, $url) {
    my ($h) = $url =~ m{\Ahttp://([^:/]+)};
    return unless defined $h;
    my $reg = $self->{registry};
    for my $mac ($reg->host_list_all) {
        my $ip   = $reg->host_get($mac, 'IP') // '';
        my $name = lc($reg->host_get($mac, 'HOSTNAME') // '');
        next unless length $ip || length $name;
        return $name || $mac if ($ip eq $h) || (length $name && ($h eq $name || $h eq "$name.local"));
    }
    return;
}

sub _one_line ($s) {
    $s = '' unless defined $s;
    $s =~ s/\s+/ /g;
    $s =~ s/\A | \z//g;
    return length $s > 160 ? substr($s, 0, 160) : $s;
}

# list(): the whole document. Calls the hosts one after another and probes each distinct URL once.
sub list ($self) {
    my $now = $self->{now}->();
    my $recovery = $self->recovery_urls;
    my $reg = $self->{registry};
    my (@hosts, %server, @order);
    for my $h ($self->bsl_hosts) {
        my $rec = { host => $h->{host}, mac => $h->{mac}, read => 'not paired', error => undef, read_at => undef,
            volume => { open => undef, mounted => undef, threshold => undef, listed => undef, policy_source => undef, recovery_key => undef },
            urls => [] };
        my $paired = $reg->host_get($h->{mac}, 'ctrl_exec_paired_at') // $reg->host_get($h->{mac}, 'ctrl_exec_paired');
        my %seen_by_host;
        if ($paired && $self->{runner}) {
            my $r = $self->{runner}->call(mac => $h->{mac}, script => 'state-key-remote', args => ['status']);
            $rec->{read_at} = $self->{now}->();
            if ($r->{rc} == 0) {
                my $p = parse_status($r->{stdout});
                if (defined $p->{threshold} || @{ $p->{servers} }) {
                    $rec->{read} = 'ok';
                    $rec->{volume}{$_} = $p->{$_} for qw(open mounted threshold listed policy_source recovery_key);
                    %seen_by_host = map { $_->{url} => $_->{state} } @{ $p->{servers} };
                    $rec->{urls} = [ map { $_->{url} } @{ $p->{servers} } ];
                } else {
                    $rec->{read} = 'failed';
                    $rec->{error} = 'the answer of state-key status was not understood';
                }
            } else {
                $rec->{read} = 'failed';
                $rec->{error} = _one_line($r->{stderr} // '') || "state-key status exit $r->{rc}";
            }
        }
        $rec->{_seen} = \%seen_by_host;
        for my $u (@{ $rec->{urls} }) {
            if (!$server{$u}) {
                $server{$u} = { url => $u, volumes => [] };
                push @order, $u;
            }
            push @{ $server{$u}{volumes} }, { host => $h->{host}, mac => $h->{mac}, seen_from_host => $seen_by_host{$u} eq 'reachable' ? JSON::PP::true : JSON::PP::false };
        }
        push @hosts, $rec;
    }
    # a recovery key server that no host lists yet is still a server of the cluster: it is shown with no volumes
    for my $u (sort keys %$recovery) {
        next if $server{$u};
        $server{$u} = { url => $u, volumes => [] };
        push @order, $u;
    }
    my %avail;
    for my $u (@order) {
        my $t = $self->{now}->();
        my $code = $self->{probe}->($u, $self->{timeout}) // 0;
        $avail{$u} = $code == 200 ? 1 : 0;
        my $s = $server{$u};
        $s->{role}       = $recovery->{$u} ? 'recovery' : 'normal';
        $s->{served_by}  = $self->_served_by($u);
        $s->{available}  = $avail{$u} ? JSON::PP::true : JSON::PP::false;
        $s->{http}       = $code;
        $s->{checked_at} = $t;
    }
    for my $rec (@hosts) {
        my $seen = delete $rec->{_seen};
        my $v = $rec->{volume};
        $v->{open} = _bool($v->{open});
        $v->{mounted} = _bool($v->{mounted});
        $rec->{answering_from_boot_server} = scalar grep { $avail{$_} } @{ $rec->{urls} };
        $rec->{answering_from_host} = $rec->{read} eq 'ok' ? scalar(grep { $seen->{$_} eq 'reachable' } @{ $rec->{urls} }) : undef;
        # whether the volume opens at its next start: the host's own view when it was read (it is the host that asks the key
        # servers), else the boot server's; no answer without a threshold
        if (defined $v->{threshold}) {
            my ($n, $basis) = defined $rec->{answering_from_host} ? ($rec->{answering_from_host}, 'host') : ($rec->{answering_from_boot_server}, 'boot server');
            $rec->{opens_at_next_start} = $n >= $v->{threshold} ? JSON::PP::true : JSON::PP::false;
            $rec->{opens_basis} = $basis;
        } else {
            $rec->{opens_at_next_start} = undef;
            $rec->{opens_basis} = undef;
        }
    }
    return {
        schema     => 1,
        checked_at => $now,
        checked_at_iso => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $now),
        probe_timeout_s => $self->{timeout} + 0,
        recovery_key => $RECOVERY_KEY,
        servers    => [ map { $server{$_} } @order ],
        hosts      => \@hosts,
    };
}

sub _bool ($v) { return defined $v ? ($v ? JSON::PP::true : JSON::PP::false) : undef }

# render($doc): the text form
sub render ($doc) {
    my $out = "# checked $doc->{checked_at_iso}; a server answers when GET <url>/adv gives HTTP 200 (timeout $doc->{probe_timeout_s} s)\n";
    for my $s (@{ $doc->{servers} }) {
        my $state = $s->{available} ? 'available' : $s->{role} eq 'recovery' ? 'not running (expected: recovery key server)' : 'not answering';
        $out .= "key server $s->{url} $state" . ($s->{role} eq 'recovery' ? ' [recovery]' : '') . "\n";
        $out .= "  on $s->{served_by}\n" if defined $s->{served_by};
        $out .= "  wrapped for by $_->{host} (seen from the host: " . ($_->{seen_from_host} ? 'reachable' : 'unreachable') . ")\n" for @{ $s->{volumes} };
    }
    for my $h (@{ $doc->{hosts} }) {
        my $v = $h->{volume};
        $out .= "host $h->{host} read $h->{read}" . (defined $h->{error} ? ": $h->{error}" : '') . "\n";
        next unless $h->{read} eq 'ok';
        $out .= '  volume ' . (!defined $v->{open} ? 'unknown' : $v->{open} ? 'open' : 'closed') . ", threshold $v->{threshold} of $v->{listed}"
            . ", $h->{answering_from_host} answer from the host, $h->{answering_from_boot_server} from the boot server"
            . ', opens at next start: ' . ($h->{opens_at_next_start} ? 'yes' : 'no') . " (by the $h->{opens_basis})\n";
    }
    return $out;
}

1;
