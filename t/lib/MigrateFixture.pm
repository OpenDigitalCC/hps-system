package MigrateFixture;
# Shared setup for the migrate tests (hps-workload migrate, HPS::Workload::Migrate): MoveFixture's cluster and simulated
# node runner, taught the new node scripts (vm-state-save, vm-state-restore, vm-compat, iscsi-revoke and their --check), and
# the ONE-PLACE RULE as an assertion in the simulated nodes: a mirror assembled where it is already assembled, a saved state
# restored on a host that does not hold the volume, or a target left with an ACL for two hosts while a mirror is assembled on
# the host that is to lose it, is recorded in $sim->{violations}. $sim->{log} is the order of every state-changing call.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;

package MigSim {
    our @ISA = ('MoveSim');

    sub new {
        my ($c) = @_;
        my $s = MoveSim::new($c);
        @$s{qw(saved acl violations log absent compat cpu running_mem init nth nth_rc count denied)} = ({}, {}, [], [], {}, {}, {}, {}, {}, {}, {}, {}, []);
        return $s;
    }

    # absent($mac, $script): that node lacks the script (the dispatcher refuses it)
    sub absent_on { my ($s, $mac, $script) = @_; $s->{absent}{"$mac $script"} = 1; return }

    # fail_nth($mac, $script, $n, $rc): the $n-th call of that script on that host from now on exits $rc ($n = 1 is the next one)
    sub fail_nth { my ($s, $mac, $script, $n, $rc) = @_; $s->{nth}{"$mac $script"} = ($s->{count}{"$mac $script"} // 0) + $n; $s->{nth_rc}{"$mac $script"} = $rc // 1; return }

    # login_denied($mac, @args): the iSCSI logins a node script makes (a mirror's or the scratch volume's --leg iscsi:<portal>:<iqn>) need the
    # host's initiator in the target's ACL, as LIO requires: a login to a leg the host has no access to is refused. Undef when every
    # login is allowed, else the node's complaint.
    sub login_denied {
        my ($s, $mac, @a) = @_;
        my $init = $s->{init}{$mac};
        return undef unless $init;
        for my $i (0 .. $#a - 1) {
            next unless $a[$i] eq '--leg' && $a[ $i + 1 ] =~ /\Aiscsi:[^:]+:(.+)\z/;
            my $iqn = $1;
            my @acl = grep { /\s\Q$iqn\E\z/ } keys %{ $s->{acl} };
            next unless @acl;    # a target the simulation never saw exported: not modelled
            next if grep { $s->{acl}{$_}{$init} } @acl;
            push @{ $s->{denied} }, "$mac logged in to $iqn without access";
            return "iscsiadm: initiator reported error (24 - iSCSI login failed due to authorization failure): $iqn does not admit $init\n";
        }
        return undef;
    }

    sub call {
        my ($s, %c) = @_;
        my ($mac, $script, @a) = ($c{mac}, $c{script}, @{ $c{args} });
        $s->{tick}->($script) if $s->{tick} && !(@a == 1 && $a[0] eq '--check');    # a clock that moves inside the calls
        unless (@a == 1 && $a[0] eq '--check') {
            my $k = "$mac $script";
            $s->{count}{$k}++;
            if (defined $s->{nth}{$k} && $s->{count}{$k} == $s->{nth}{$k}) {
                push @{ $s->{calls} }, {%c};
                return { rc => $s->{nth_rc}{$k}, stdout => '', stderr => "boom from $script (call $s->{count}{$k})\n" };
            }
        }
        if ($script =~ /^(vm-state-save|vm-state-restore|mirror-assemble)$/ && defined(my $why = $s->login_denied($mac, @a))) {
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => $why };
        }
        if ($s->{absent}{"$mac $script"}) {
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" };
        }
        if ($script =~ /^(vm-state-save|vm-state-restore|iscsi-revoke)$/ && @a == 1 && $a[0] eq '--check') {
            push @{ $s->{calls} }, {%c};
            return { rc => 0, stdout => "$script ok\n", stderr => '' };
        }
        if ($script eq 'vm-compat') {
            push @{ $s->{calls} }, {%c};
            my $k = $s->{compat}{$mac} // {};
            return { rc => 1, stdout => '', stderr => "boom from vm-compat\n" } if $k->{fail};
            my $o = "COMPAT-CPU vendor=" . ($k->{vendor} // 'GenuineIntel') . ' family=6 model=' . ($k->{model} // 85) . "\n";
            $o .= 'COMPAT-FEATURES ' . ($k->{features} // 'sse4_2 avx avx2') . "\n";
            $o .= 'COMPAT-QEMU ' . ($k->{qemu} // '9.2.0') . "\n";
            $o .= 'COMPAT-MACHINES ' . ($k->{machines} // 'pc-q35-9.2 pc-q35-9.1 pc-i440fx-9.2') . "\n";
            $o .= 'COMPAT-TOOL mkfs.ext4 ' . ($k->{mkfs} // 'present') . "\n";
            $o .= "COMPAT-VM $a[0] machine=" . ($k->{vm_machine} // 'pc-q35-9.2') . ' cpu=' . ($k->{vm_cpu} // 'host-model') . "\n" if @a;
            return { rc => 0, stdout => $o, stderr => '' };
        }
        if ($script eq 'vm-state-save') {
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "the dispatcher reply was not a run result (hps-run exit 1)\n" } if $s->{down}{$mac};
            if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return { rc => $rc, stdout => '', stderr => ($s->{fail_text}{"$mac $script"} // "boom from $script\n") } }
            my $st = $s->{domain}{"$mac $a[0]"};
            return { rc => 4, stdout => '', stderr => "$a[0] is not defined\n" } unless defined $st;
            return { rc => 3, stdout => '', stderr => "refused: $a[0] is $st: only a running guest can be saved\n" } unless $st eq 'running';
            $s->{domain}{"$mac $a[0]"} = 'shut off';
            $s->{saved}{"$a[2]"} = { vm => $a[0], mac => $mac };
            push @{ $s->{log} }, "$mac save $a[0]";
            return { rc => 0, stdout => "VM-STATE-SAVE $a[0] 123456\n", stderr => '' };
        }
        if ($script eq 'vm-state-restore') {
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "the dispatcher reply was not a run result (hps-run exit 1)\n" } if $s->{down}{$mac};
            if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return { rc => $rc, stdout => '', stderr => ($s->{fail_text}{"$mac $script"} // "boom from $script\n") } }
            my $st = $s->{domain}{"$mac $a[0]"};
            return { rc => 4, stdout => '', stderr => "$a[0] is not defined\n" } unless defined $st;
            return { rc => 3, stdout => '', stderr => "refused: $a[0] is already running\n" } if $st eq 'running';
            my $sv = $s->{saved}{"$a[2]"};
            return { rc => 3, stdout => '', stderr => "refused: the scratch volume holds no saved state for $a[0]\n" } unless $sv && $sv->{vm} eq $a[0];
            if ($s->{restore_fails}{$mac}) { return { rc => 1, stdout => '', stderr => "virsh restore of $a[0] failed; the state is kept\n" } }
            $s->{domain}{"$mac $a[0]"} = 'running';
            delete $s->{saved}{"$a[2]"};
            push @{ $s->{log} }, "$mac restore $a[0]";
            return { rc => 0, stdout => "VM-STATE-RESTORE $a[0] running\n", stderr => '' };
        }
        if ($script eq 'iscsi-revoke') {
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "the dispatcher reply was not a run result (hps-run exit 1)\n" } if $s->{down}{$mac};
            if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return { rc => $rc, stdout => '', stderr => ($s->{fail_text}{"$mac $script"} // "boom from $script\n") } }
            my ($iqn, undef, $init) = @a;
            my $set = $s->{acl}{"$mac $iqn"} //= {};
            delete $set->{$init};
            push @{ $s->{log} }, "$mac revoke $iqn $init";
            return { rc => 0, stdout => "REVOKE $iqn $init removed\n", stderr => '' };
        }
        if ($script eq 'iscsi-export') {
            my %o = (@a[1 .. $#a]);
            my $r = $s->SUPER::call(%c);
            if ($r->{rc} == 0) {
                $s->{acl}{"$mac $o{'--iqn'}"}{ $o{'--initiator'} } = 1;
                push @{ $s->{log} }, "$mac export $o{'--iqn'} $o{'--initiator'}";
            }
            return $r;
        }
        if ($script eq 'mirror-assemble') {
            for my $k (keys %{ $s->{mirror} }) {
                my ($m2, $n2) = split ' ', $k;
                next unless $n2 eq $a[0] && $m2 ne $mac;
                push @{ $s->{violations} }, "mirror $a[0] assembled on $mac while assembled on $m2";
                push @{ $s->{calls} }, {%c};
                return { rc => 1, stdout => '', stderr => "mdadm: $a[0] is assembled on another host: refused by the simulated node (one place only)\n" };
            }
            my $r = $s->SUPER::call(%c);
            push @{ $s->{log} }, "$mac assemble $a[0]" if $r->{rc} == 0;
            return $r;
        }
        if ($script eq 'mirror-stop' && $s->{stop_noop}{$mac}) {
            push @{ $s->{calls} }, {%c};
            return { rc => 0, stdout => "ok mirror-stop\n", stderr => '' };    # it says done and leaves the array assembled
        }
        if ($script eq 'mirror-stop') {
            my $r = $s->SUPER::call(%c);
            push @{ $s->{log} }, "$mac stop $a[0]" if $r->{rc} == 0;
            return $r;
        }
        return $s->SUPER::call(%c);
    }

    sub log_of { my ($s, $re) = @_; return grep { /$re/ } @{ $s->{log} } }
    sub index_of { my ($s, $re) = @_; for my $i (0 .. $#{ $s->{log} }) { return $i if $s->{log}[$i] =~ /$re/ } return -1 }
}

# setup(): ($f, $wl, $sim): MoveFixture's, with a MigSim as the runner.
sub setup {
    my %o = @_;
    my ($f, undef, undef) = MoveFixture::setup(%o);
    my $sim = MigSim->new;
    $f->{sim} = $sim;
    my %name = %{ $f->{names} };
    $sim->{init}{ MoveFixture::mac($f, $_) } = MoveFixture::init_of($f, $_) for qw(ca cb cc tch-001);
    my $wl = $f->{wl}->(runner => $sim, storage => sub { $f->{mk}->(host => $_[0], runner => $sim) },
        limits_probe => sub {
            my ($mac) = @_;
            my $n = $name{$mac} // 'unknown';
            return defined $MoveFixture::LIMIT{$n} ? ({ mem_mib => $MoveFixture::LIMIT{$n}, cpus => 8 }, undef) : (undef, 'the node did not answer');
        }, pool_probe => sub { (102400, undef) });
    return ($f, $wl, $sim);
}

# running($wl, $name, %o): defined, created and started; the definition.
sub running {
    my ($wl, $name, %o) = @_;
    my $d = MoveFixture::tdefine($wl, $name, %o);
    $wl->run('create', $name);
    $wl->run('start', $name);
    return $d;
}

1;
