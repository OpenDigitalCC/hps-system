package HPS::HostVmWatch;
# A host VM of a layer host that libvirt has paused: an issue (kind host-vm-paused, key layer host and VM
# name, docs/ISSUES.md "A paused host VM"). Nothing else on the boot server says it: the VM is a cluster
# host, which shows as unreachable, and the layer host itself answers.
#
# hps-monitor carries it. Once per run of every host it asks each layer host that has host VMs recorded
# (registry key host_vms) for host-vm-status, in the child that already called the host for nagios-check,
# and only when that call was answered. This module holds what the monitor does with the answers:
#   report($rc, $text)         the host-vm-status stdout out of the runner's JSON, or undef (no answer, a
#                              failed script, an unreadable reply)
#   parse($stdout)             {vm => {name => {vm => state, reason => token|undef}}}, or undef unless the
#                              report is whole (it ends in the HOST-VM-STATUS line)
#   reconcile($reg, $issues, \%stdout_by_mac)
#                              opens, keeps seen and resolves the issues from the answers; a layer host
#                              with no usable answer leaves its issues exactly as they are
# The issue resolves when the layer host answers and reports the VM in any other state than paused, or when no registry record names the VM (host VM
# removed, the host no longer a layer host). A VM reported in any state other than paused (running, shut off,
# crashed, not defined) opens nothing, and resolves an open issue when the layer host answered. Nothing is resumed: that is hps-bootstrap host-vm-resume.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Issues ();
use HPS::Registry ();

use constant KIND => 'host-vm-paused';

sub issue_key ($host, $vm) {
    return HPS::Issues::make_key(KIND, { host => HPS::Registry::short_name($host), vm => $vm }, qw(host vm));
}

# report($rc, $text): the stdout of host-vm-status from the JSON of `hps-run.sh --json <host> host-vm-status`.
sub report ($rc, $text) {
    return unless defined $rc && $rc == 0;
    my $d = eval { JSON::PP::decode_json($text // '') };
    return unless ref $d eq 'HASH' && $d->{ok};
    my $r = ref $d->{results} eq 'ARRAY' ? $d->{results}[0] : undef;
    return unless ref $r eq 'HASH' && defined $r->{exit} && $r->{exit} == 0;
    return unless defined $r->{stdout} && !ref $r->{stdout};
    return $r->{stdout};
}

# parse($stdout): { name => { vm => state, reason => token or undef } } of the HOST-VM lines, undef when the
# report has no HOST-VM-STATUS line (cut short, or not the report).
sub parse ($out) {
    return unless defined $out && $out =~ /^HOST-VM-STATUS vms=[0-9]+ /m;
    my %vm;
    for my $line (split /\n/, $out) {
        next unless $line =~ /\AHOST-VM name=(\S+) /;
        my $name = $1;
        my ($state) = $line =~ /\svm=(\S+)/;
        my ($why)   = $line =~ /\sreason=(\S+)\s*\z/;
        $vm{$name} = { vm => $state // 'unknown', reason => $why };
    }
    return \%vm;
}

# layer_hosts($reg): { mac => { host (short name), vms => { name => {registry_mac, node} } } } of the hosts that
# have host VMs recorded.
sub layer_hosts ($reg) {
    my %out;
    for my $mac ($reg->host_list_all) {
        next unless $reg->host_exists($mac, 'host_vms');
        my $list = eval { $reg->host_get_json($mac, 'host_vms') };
        next unless ref $list eq 'ARRAY';
        my $host = $reg->host_exists($mac, 'HOSTNAME') ? $reg->host_get($mac, 'HOSTNAME') : undef;
        next unless defined $host;
        $host =~ s/\s+\z//;
        my %vms;
        for my $r (grep { ref $_ eq 'HASH' && defined $_->{name} && $_->{name} =~ /\A[a-z0-9][a-z0-9-]*\z/ } @$list) {
            my $node;
            my $m = eval { HPS::Registry::normalise_mac($r->{registry_mac}) };
            if (defined $m && $reg->host_exists($m, 'HOSTNAME')) {
                $node = $reg->host_get($m, 'HOSTNAME');
                $node =~ s/\s+\z//;
                $node = undef unless $node =~ /\A[A-Za-z0-9][A-Za-z0-9.-]*\z/;
            }
            $vms{ $r->{name} } = { node => $node };
        }
        next unless %vms;
        $out{$mac} = { host => HPS::Registry::short_name($host), vms => \%vms };
    }
    return \%out;
}

# is_host_vm($reg, $host, $vm): true when $vm is one of the host VMs recorded for the layer host $host (the match
# is host AND name; a registry read, no node call). The healer and the issue watcher use it to keep a host VM out
# of the workload guest path.
sub is_host_vm ($reg, $host, $vm) {
    return 0 unless defined $host && length $host && defined $vm && length $vm;
    my $short = HPS::Registry::short_name($host);
    my $layer = eval { layer_hosts($reg) } // return 0;
    return scalar grep { $_->{host} eq $short && exists $_->{vms}{$vm} } values %$layer;
}

sub summary ($host, $vm, $reason, $node) {
    return "host VM $vm on layer host $host is paused ($reason)" . (defined $node ? ", so cluster host $node is down" : '')
        . "; read the reason and the QEMU log with hps-bootstrap host-vm-list $host, resume it with hps-bootstrap host-vm-resume $host $vm --apply, or stop and start it";
}

# reconcile($reg, $issues, \%stdout_by_mac): {opened, seen, resolved} counts. A mac with no entry (or an
# entry that does not parse) is a host that did not answer: nothing about it changes.
sub reconcile ($reg, $is, $answers) {
    my %n = (opened => 0, seen => 0, resolved => 0);
    my $layer = layer_hosts($reg);
    my %open = map { $_->{key} => $_ } grep { ($_->{kind} // '') eq KIND } $is->list;
    my %recorded;
    for my $mac (sort keys %$layer) {
        my $h = $layer->{$mac};
        $recorded{ issue_key($h->{host}, $_) } = 1 for keys %{ $h->{vms} };
        my $rep = parse($answers->{$mac});
        next unless $rep;
        for my $vm (sort keys %{ $h->{vms} }) {
            my $s = $rep->{$vm} or next;
            my $key = issue_key($h->{host}, $vm);
            if ($s->{vm} eq 'paused') {
                my $reason = defined $s->{reason} && $s->{reason} =~ /\A[a-z0-9_-]{1,40}\z/ ? $s->{reason} : 'unknown';
                my $node = $h->{vms}{$vm}{node};
                my ($rec, $new) = $is->open_issue(kind => KIND, key_fields => [qw(host vm)], severity => 'warning',
                    fields => { host => $h->{host}, vm => $vm, reason => $reason, (defined $node ? (node => $node) : ()) },
                    summary => summary($h->{host}, $vm, $reason, $node),
                    detail => "host-vm-status on $h->{host}: $vm vm=paused reason=$reason", by => 'hps-monitor');
                $n{ $new ? 'opened' : 'seen' }++;
            }
            elsif ($open{$key}) {
                $is->resolve($open{$key}{id}, "host VM $vm on $h->{host} is $s->{vm}, not paused",
                    resolution => { by => 'monitor', action => 'hps-monitor host-vm-status', result => "$vm vm=$s->{vm} on $h->{host}" });
                delete $open{$key};
                $n{resolved}++;
            }
        }
    }
    for my $key (sort keys %open) {
        next if $recorded{$key};
        $is->resolve($open{$key}{id}, 'no host VM record names it any more',
            resolution => { by => 'monitor', action => 'hps-monitor host-vm-status', result => 'no host VM record names it any more' });
        $n{resolved}++;
    }
    return \%n;
}

1;
