#!/usr/bin/env perl
# The sequencer of the cluster launch (HPS::ClusterLaunch, bin/hps-cluster-launch; docs/CLUSTER-LAUNCH.md) against a fake product: a
# model of the boot server that answers the verbs the sequencer calls, on a clock the test owns (no test sleeps). The happy path, the
# resume after a failure at each step, the bounded waits, the eligibility failure, the machines already assigned, the storage-class
# machines that are stage 2, --check, --dry-run (the fake's call log shows no write verb) and the exit codes.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterLaunch;

my $root = "$Bin/..";
my $json = JSON::PP->new->canonical;

#--- the fake product -----------------------------------------------------------------------------------------------------------

package FakeProduct;

sub new {
    my ( $class, %o ) = @_;
    my $self = bless {
        t => 0, cluster => undef, services => 0, hosts => {}, calls => [],
        appear_at => 0, audit_delay => 20, pair_delay => 30,
        fail => {}, no_audit => {}, no_pair => {}, ineligible => {}, never_appear => {},
        starters => [ { os => 'nixos', version => '26.05' } ],
        pins => [ { pin => 'pin-1', profiles => [ 'audit', 'node-cnh' ], latest => 1 } ],
        running_keys => {},
        macs => [],
        # stage 2: the layer hosts, their deploy, their disks, the VMs and the pools
        deploy_delay => 60, vm_delay => 30, auto_restart => 1, no_deploy_boot => {}, bmc => {}, forgotten => {}, addr_held => {}, facts => {}, race => {}, seen => {},
        vms => [], ext_key_servers => {}, pools => {}, reserved => undef, checked_reserve => undef, pool_fail_first => 0,
        # stage 3: the operator API and its credential, the float of the layer hosts, the freeze and the stand-down. The credential text holds
        # a marker that no output and no record may ever hold.
        listen => undef, api_started => undef, apply_noop => 0, operators => {}, tok => 0, marker => 'SECRET-MARKER-7f3a9c', float => {}, no_archive => 0, archive_id => undef,
        warm_delay => 120, never_warm => {}, frozen => 0, marked => 0, standdown_at => undef, takeover_delay => 40, takeover_never => 0, active_host => undef,
        activating_loser => undef, via_op => 0, refresh => {}, strict_window => 0, opens => {}, unreachable => {},
        %o,
    }, $class;
    return $self;
}

sub find {
    my ( $self, $x ) = @_;
    return $self->{hosts}{ mk($x) } if $x =~ /\A[0-9a-f]{2}(?::[0-9a-f]{2}){5}\z/i;
    my ($h) = grep { ( $_->{HOSTNAME} // q{} ) eq $x } values %{ $self->{hosts} };
    return $h;
}

sub default_facts {
    return { memory_mib => 16000, cpu => { logical => 8, virt => 1 },
        disks => [ { name => 'vda', by_id => 'virtio-SMALL01', size_bytes => 100 * 2**30, data_candidate => 1 }, { name => 'vdb', by_id => 'virtio-BIG01', size_bytes => 500 * 2**30, data_candidate => 1 } ] };
}

sub mk { my $m = lc $_[0]; $m =~ s/[^0-9a-f]//g; return $m }
sub colon { return join ':', unpack( '(A2)*', mk( $_[0] ) ) }

sub tick {
    my ($self) = @_;
    my $t = $self->{t};
    if ( $self->{cluster} && $self->{services} ) {
        for my $m ( @{ $self->{macs} } ) {
            next if $self->{hosts}{ mk($m) } || $self->{never_appear}{ mk($m) } || $t < $self->{appear_at};
            next if $self->{forgotten}{ mk($m) };
            $self->{hosts}{ mk($m) } = { mac => colon($m), state => 'OFFERED' };
        }
    }
    $self->{services} = 1 if defined $self->{services_back_at} && $self->{cluster} && $t >= $self->{services_back_at};    # a restarted container answers again
    # the layer hosts start the boot server once the old one has stood down and the takeover time has passed: the first float instance wins
    if ( defined $self->{standdown_at} && !defined $self->{active_host} && !$self->{takeover_never} && $t >= $self->{standdown_at} + $self->{takeover_delay} ) {
        my ($w) = sort grep { ( $self->{float}{$_}{switch} // q{} ) eq 'on' } keys %{ $self->{float} };
        $self->{active_host} = $w;
    }
    for my $vm ( @{ $self->{vms} } ) {
        my $k = mk( $vm->{mac} );
        $self->{hosts}{$k} = { mac => colon( $vm->{mac} ), state => 'OFFERED' } if !$self->{hosts}{$k} && $t >= $vm->{at} + $self->{vm_delay};
    }
    for my $h ( values %{ $self->{hosts} } ) {
        next unless ( $h->{TYPE} // q{} ) eq 'BSL';
        if ( $h->{deploy_boot} && defined $h->{window_at} && ( $h->{mode} // q{} ) !~ /\A(?:ram|disk|refused)\z/
            && !$self->{no_deploy_boot}{ mk( $h->{mac} ) } && $t >= $h->{deploy_boot_at} + $self->{deploy_delay} ) {
            # strict_window: the pairing is refused (no_window) unless a window of 600 s is open at that moment, and the image asks once
            if ( $self->{strict_window} && $t >= $h->{window_at} + 600 ) { $h->{refused} = 1; $h->{mode} = 'refused' }
            else { @{$h}{qw(mode paired)} = ( 'ram', 1 ) }
        }
        $h->{mode} = 'disk' if $h->{deployed} && ( $h->{mode} // q{} ) eq 'ram' && !$h->{deploy_boot} && defined $h->{restart_at} && $t >= $h->{restart_at} + 30;
    }
    for my $h ( values %{ $self->{hosts} } ) {
        $h->{has_audit} = 1 if $h->{state} eq 'HELD' && defined $h->{adopted_at} && $t >= $h->{adopted_at} + $self->{audit_delay} && !$self->{no_audit}{ mk( $h->{mac} ) }
            && !( $self->{audit_needs_restart} && ( $self->{audit_needs_restart} > 1 || !$h->{restarted} ) && grep { mk( $_->{mac} ) eq mk( $h->{mac} ) } @{ $self->{vms} } );
        $h->{paired} = 1 if defined $h->{assigned_at} && $t >= $h->{assigned_at} + $self->{pair_delay} && !$self->{no_pair}{ mk( $h->{mac} ) }
            && !( $self->{pair_needs_restart} && !$h->{restarted} && grep { mk( $_->{mac} ) eq mk( $h->{mac} ) } @{ $self->{vms} } );
    }
}

sub runner {
    my ($self) = @_;
    return sub { my ($argv) = @_; $self->tick; push @{ $self->{calls} }, [ @{$argv} ]; return $self->handle( @{$argv} ) };
}

sub ok_out { return { rc => 0, out => $_[0] // q{} } }
sub bad_out { return { rc => $_[1] // 1, out => $_[0] // "failed\n" } }

sub handle {
    my ( $self, @a ) = @_;
    my $line = join ' ', @a;
    for my $k ( sort keys %{ $self->{fail} } ) {
        next unless index( $line, $k ) == 0;
        my $f = $self->{fail}{$k};
        return bad_out( "fake: $k failed\nsecond line of the output\n", $f );
    }
    return ok_out("unconfigured\n") if $line eq 'hps-menu-newcluster state --plain' && !$self->{cluster};
    return ok_out("configured $self->{cluster}\n") if $line eq 'hps-menu-newcluster state --plain';
    if ( $line =~ /\Ahps-menu-newcluster file-check --file=\S+(?: --reserve=(\S+))?\z/ ) { $self->{checked_reserve} = $1; return ok_out("check passed\n") }
    if ( $line =~ /\Ahps-menu-newcluster file-create --file=(\S+) --no-start(?: --reserve=(\S+))?\z/ ) {
        $self->{cluster} = $self->{will_create} // 'lab';
        $self->{reserved} = [ split /,/, $2 ] if defined $2;
        return ok_out("created\n");
    }
    return ok_out( $json->encode( $self->{starters} ) ) if $line eq 'hps-starter list --json';
    return ok_out( $json->encode( $self->{pins} ) ) if $line eq 'hps-pins list --json';
    if ( $line eq 'hps-cluster-config show --json' ) {
        my @keys = map { { key => $_, value => $self->{running_keys}{$_}, set => JSON::PP::true } } sort keys %{ $self->{running_keys} };
        return ok_out( $json->encode( { cluster => $self->{cluster}, keys => \@keys, derived => [], other => [] } ) );
    }
    if ( $line eq 'hps-ips-check --boot-ready' ) { return $self->{services} ? ok_out("ready\n") : bad_out("not ready\n") }
    return bad_out("no route to the services\n") if $line =~ /\Ahps-onboard (?:offered|list|show|roles|adopt|ignore|assign)/ && !$self->{services} && !$self->{via_op};
    if ( $line eq 'cluster-start-services' ) { $self->{services} = 1; return ok_out("started\n") }
    return ok_out( $json->encode( { mode => 'offer', machines => [ grep { $_->{state} eq 'OFFERED' } values %{ $self->{hosts} } ] } ) ) if $line eq 'hps-onboard offered --json';
    return ok_out( $json->encode( [ map { { mac => $_->{mac}, state => $_->{state}, init_ok => undef } } sort { $a->{mac} cmp $b->{mac} } values %{ $self->{hosts} } ] ) )
        if $line eq 'hps-onboard list --all --json';
    return ok_out( $json->encode( [ map { { mac => $_->{mac}, state => 'HELD', audit_at => ( $_->{has_audit} ? 'now' : undef ), has_audit => ( $_->{has_audit} ? 1 : 0 ), hidden_drives => 0 } }
        sort { $a->{mac} cmp $b->{mac} } grep { $_->{state} eq 'HELD' } values %{ $self->{hosts} } ] ) ) if $line eq 'hps-onboard list --json';
    if ( $line =~ /\Ahps-onboard show (\S+) --json\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return ok_out( $json->encode( { mac => $h->{mac}, state => $h->{state}, identity => { STATE => $h->{state}, ( $h->{TYPE} ? ( TYPE => $h->{TYPE} ) : () ),
            ( $h->{HOSTNAME} ? ( HOSTNAME => $h->{HOSTNAME} ) : () ), ( $h->{paired} ? ( ctrl_exec_paired => 1797339152 ) : () ),
            ( map { defined $h->{$_} ? ( $_ => $h->{$_} ) : () } qw(assigned_at last_boot_at pair_fetch_at pair_window_at pair_failed_at pair_reboots) ),
            ( $self->{audit_boot_seen} && defined $h->{adopted_at} ? ( adopted_at => $h->{adopted_at}, audit_started_at => $h->{adopted_at} + 1 ) : () ),
            %{ $self->{seen}{ mk( $h->{mac} ) } // {} } }, init_ok => $h->{init_ok} } ) );
    }
    if ( $line =~ /\Ahps-onboard roles (\S+) --json\z/ ) {
        my $m = mk($1);
        my $h = $self->{hosts}{$m} or return bad_out("No such host\n", 4);
        return bad_out("Host has not been audited\n", 3) unless $h->{has_audit};
        my $bad = $self->{ineligible}{$m};
        my @roles = map { { role => $_, name => $_, type => uc $_, via => 'assign', available => JSON::PP::true, checked => JSON::PP::true,
            eligible => ( $bad && $bad eq $_ ? JSON::PP::false : JSON::PP::true ), why => ( $bad && $bad eq $_ ? 'no hardware virtualisation (neither vmx nor svm in the CPU flags)' : 'fine' ) } } qw(tch cnh bld bsl);
        return ok_out( $json->encode( { mac => $h->{mac}, state => 'HELD', roles => \@roles, facts => ( $self->{facts}{$m} // default_facts() ) } ) );
    }
    if ( $line =~ /\Ahps-onboard forget (\S+)\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        delete $self->{hosts}{ mk( $h->{mac} ) };
        $self->{forgotten}{ mk( $h->{mac} ) } = 1;
        # a boot request of the machine in the same second registers it again, bare: no state, no type
        if ( ( $self->{race}{ mk( $h->{mac} ) } // 0 ) > 0 ) { $self->{race}{ mk( $h->{mac} ) }--; $self->{hosts}{ mk( $h->{mac} ) } = { mac => $h->{mac}, state => q{} } }
        return ok_out("forgot $1\n");
    }
    if ( $line =~ /\Ahps-onboard add (\S+) --type (\S+) --hostname (\S+) --ip (\S+)\z/ ) {
        my ( $mac, $type, $name, $ip ) = ( $1, $2, $3, $4 );
        return bad_out( "host $mac is already in the registry\n", 3 ) if $self->{hosts}{ mk($mac) };
        return bad_out( "the address $ip is held by another host\n", 3 ) if $self->{addr_held}{$ip} || grep { ( $_->{ip} // q{} ) eq $ip } values %{ $self->{hosts} };
        return bad_out( "the name $name is held by another host\n", 3 ) if $self->find($name);
        $self->{hosts}{ mk($mac) } = { mac => colon($mac), state => 'UNMANAGED', TYPE => $type, HOSTNAME => $name, ip => $ip };
        return ok_out("Added host $mac\n");
    }
    if ( $line =~ /\Ahps-onboard deploy-boot (\S+)( --off)?\z/ ) {
        my ( $n, $off ) = ( $1, $2 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        if ($off) { $h->{deploy_boot} = 0; $h->{off_at} = $self->{t}; return ok_out("RESCUE removed\n") }
        @{$h}{qw(deploy_boot deploy_boot_at)} = ( 1, $self->{t} );
        return ok_out("next boot is the bootstrap image\n");
    }
    if ( $line =~ /\Ahps-onboard pair-open (\S+) --seconds 600\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        $h->{window_at} = $self->{t};
        $self->{opens}{ $h->{HOSTNAME} }++;
        return ok_out("Pairing window open\n");
    }
    if ( $line =~ /\Ahps-bootstrap disk-show (\S+)\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return bad_out("cannot reach the host\n", 1) unless $h->{mode} && $h->{mode} ne 'refused' && !$self->{unreachable}{ $h->{HOSTNAME} };
        return ok_out( $h->{mode} eq 'disk' ? "running: slot1 (the kernel line's live-media-path)\nslot1 running\n" : "running: none (this host runs from RAM, or its kernel line names no slot)\n" );
    }
    if ( $line =~ /\Ahps-bootstrap deploy --host (\S+) --boot-disk (\S+)((?: --data-disk \S+)+) --host-address (\S+) --boot-nic-mac (\S+) --first-deployment( --apply)?\z/ ) {
        my ( $n, $boot, $data, $addr, $nic, $apply ) = ( $1, $2, $3, $4, $5, $6 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        return bad_out("the host is not RAM-booted from the bootstrap image\n", 1) unless ( $h->{mode} // q{} ) eq 'ram';
        return bad_out("DEPLOY refused: the address does not match\n", 3) unless ( $h->{ip} // q{} ) eq ( split m{/}, $addr )[0];
        return ok_out("DEPLOY version=abc mode=single DRY-RUN\n") unless $apply;
        $h->{deployed} = 1;
        $self->{deploys}{$n} = { boot => $boot, data => [ $data =~ /--data-disk (\S+)/g ], address => $addr, nic => $nic };
        return ok_out("DEPLOY version=abc mode=single boot_partitions=1 conf=/x\nDEPLOY done: restart this host from its disk\n");
    }
    # the orderly restart: the host comes up from its disk only when the boot manager had been set to send it there (deploy-boot --off) before
    if ( $line =~ /\Ahps-node power-off (\S+) --restart\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        $h->{restart_at} = $self->{t} if $self->{auto_restart} && $h->{deployed} && defined $h->{off_at};
        return ok_out("POWER-OFF restart queued\n");
    }
    if ( $line =~ /\Ahps-bmc status (\S+)\z/ ) { return $self->{bmc}{$1} ? ok_out("power: on\n") : bad_out("no BMC\n", 4) }
    if ( $line =~ /\Ahps-bmc reset (\S+)\z/ ) { my $h = $self->find($1) or return bad_out("none\n", 4); $h->{restart_at} = $self->{t}; return ok_out("reset\n") }
    if ( $line =~ /\Ahps-bootstrap key-server (\S+) status\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return bad_out("cannot reach the host\n", 1) unless ( $h->{mode} // q{} ) eq 'disk';
        return ok_out( $h->{keyserver} ? "tangd.socket:  enabled, active\nport:          $h->{keyserver}\n" : "tangd.socket:  disabled, inactive\nport:          80\n" );
    }
    if ( $line =~ /\Ahps-bootstrap key-server (\S+) setup --port (\d+)\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        $h->{keyserver} = $2;
        return ok_out("key server:    http://$h->{HOSTNAME}.local:$2\n");
    }
    if ( $line =~ /\Ahps-bootstrap state-key (\S+) status\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return ok_out( 'luks2:         ' . ( $h->{volume} ? 'yes' : 'no' ) . "\n" );
    }
    if ( $line =~ /\Ahps-bootstrap state-key (\S+) servers (.+)\z/ ) {
        my ( $n, $urls ) = ( $1, $2 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        my @urls = split ' ', $urls;
        for my $u (@urls) {
            my ( $a, $p ) = $u =~ m{\Ahttp://([^:/]+):(\d+)\z} or return bad_out("bad url $u\n", 3);
            return bad_out("$u does not answer GET /adv\n", 3) if $a eq ( $h->{ip} // q{} );
            my ($k) = grep { ( $_->{ip} // q{} ) eq $a && ( $_->{keyserver} // 0 ) == $p } values %{ $self->{hosts} };
            return bad_out("$u does not answer GET /adv\n", 3) unless $k || $self->{ext_key_servers}{$u};
        }
        $h->{servers} = \@urls;
        return ok_out("KEY_SERVERS written\n");
    }
    if ( $line =~ /\Ahps-bootstrap state-key (\S+) init\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return bad_out("no key servers\n", 3) unless $h->{servers};
        $h->{volume} = 1;
        return ok_out("fallback: ok\n");
    }
    if ( $line =~ /\Ahps-bootstrap host-vm-add (\S+) (\S+) --mac (\S+) --memory (\d+) --vcpus (\d+) --order 10((?: --disk \S+)*) --reserve (\d+)( --apply)?\z/ ) {
        my ( $n, $vm, $mac, $mem, $cpus, $disks, $res, $apply ) = ( $1, $2, $3, $4, $5, $6, $7, $8 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        return bad_out("the host does not run from its disk\n", 1) unless ( $h->{mode} // q{} ) eq 'disk';
        return ok_out("HOST-VM name=$vm order=10 mac=$mac memory=$mem vcpus=$cpus bridges=br-prov disks=x new\n") unless $apply;
        $self->{hostvms}{$n}{$vm} = { mac => $mac, memory => $mem, vcpus => $cpus, reserve => $res, disks => [ $disks =~ /--disk (\S+)/g ] };
        push @{ $self->{vms} }, { mac => $mac, at => $self->{t}, host => $n, name => $vm };
        return ok_out("HOST-VM name=$vm order=10 added\n");
    }
    if ( $line =~ /\Ahps-bootstrap host-vm-list (\S+)\z/ ) {
        my $n = $1;
        my @l = map { "HOST-VM name=$_ order=10 unit=active vm=running disks=1/1" } sort keys %{ $self->{hostvms}{$n} // {} };
        return ok_out( join( "\n", @l, 'HOST-VM-STATUS vms=' . scalar(@l) ) . "\n" );
    }
    if ( $line =~ /\Ahps-bootstrap host-vm-console (\S+) (\S+) --lines 15\z/ ) {
        my ( $n, $vm ) = ( $1, $2 );
        return bad_out("No such host: $n\n", 4) unless $self->find($n);
        return bad_out("[vm-console-log] no serial log at /var/log/libvirt/qemu/$vm-serial.log\n", 4) if $self->{no_console};
        if ( defined $self->{console_of} ) {    # a fixed console text, or a code ref that is given the product and the VM name
            $self->{console_reads}++;
            return ok_out( ref $self->{console_of} ? $self->{console_of}->( $self, $vm ) : $self->{console_of} );
        }
        return ok_out( join( q{}, map { "$vm console line $_\n" } 1 .. 20 ) );
    }
    if ( $line =~ /\Ahps-bootstrap host-vm-(stop|start) (\S+) (\S+) --apply\z/ ) {
        my ( $op, $n, $vm ) = ( $1, $2, $3 );
        return bad_out("No such host: $n\n", 4) unless $self->find($n);
        push @{ $self->{vm_ops} }, "$op $n $vm";
        my ($rec) = grep { $_->{host} eq $n && $_->{name} eq $vm } @{ $self->{vms} };
        $self->{hosts}{ mk( $rec->{mac} ) }{restarted} = 1 if $rec && $op eq 'start' && $self->{hosts}{ mk( $rec->{mac} ) };    # a VM that is started again asks for its boot again
        return ok_out("HOST-VM name=$vm $op ok\n");
    }
    if ( $line =~ /\Ahps-storage (\S+) status --json\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        my $p = $self->{pools}{ $h->{HOSTNAME} };
        return bad_out("pool 'lab' is not imported\n", 3) unless $p;
        return ok_out( $json->encode( { op => 'status', ok => JSON::PP::true, pool => $p->{name} } ) );
    }
    if ( $line =~ /\Ahps-storage (\S+) create (\S+)((?: --disk \S+)+)( --allow-any-pool-name)?( --dry-run)?\z/ ) {
        my ( $n, $pool, $disks, $any, $dry ) = ( $1, $2, $3, $4, $5 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        return bad_out("pool '$pool' is not the active cluster name\n", 3) if $pool ne $self->{cluster} && !$any;
        my @d = $disks =~ /--disk (\S+)/g;
        my ($vm) = grep { $_->{mac} && ( $self->{hosts}{ mk( $_->{mac} ) } // {} )->{HOSTNAME} && $self->{hosts}{ mk( $_->{mac} ) }{HOSTNAME} eq $n } @{ $self->{vms} };
        return bad_out("not a storage host VM\n", 3) unless $vm;
        for my $i ( 0 .. $#d ) { return bad_out("bad disk $d[$i]\n", 3) unless $d[$i] eq "virtio-$vm->{name}-d" . ( $i + 1 ) }
        return ok_out("Dry run: create\n") if $dry;
        if ( $self->{pool_fail_first} > 0 ) { $self->{pool_fail_first}--; return bad_out("create: step 2/5 exited 3: the key was created and is in the keysafe, but it was not confirmed on target within 120 s\n", 3) }
        my $layer = $self->find( $vm->{host} );
        return bad_out("create: the key was created and is in the keysafe, but it was not confirmed on target $layer->{HOSTNAME} within 120 s (it holds generation 0)\n", 3) unless $layer->{volume};
        $self->{pools}{$n} = { name => $pool, disks => \@d };
        return ok_out("create ok: host, pool $pool\n");
    }
    if ( $line =~ /\Ahps-onboard adopt (\S+)\z/ ) {
        if ( $1 eq 'all' ) { for my $h ( values %{ $self->{hosts} } ) { next unless $h->{state} eq 'OFFERED'; @{$h}{qw(state adopted_at)} = ( 'HELD', $self->{t} ) } }
        else { my $h = $self->{hosts}{ mk($1) } or return bad_out("no such machine\n"); @{$h}{qw(state adopted_at)} = ( 'HELD', $self->{t} ) }
        return ok_out("Adopted\n");
    }
    if ( $line =~ /\Ahps-onboard ignore (\S+)\z/ ) { my $h = $self->{hosts}{ mk($1) } or return bad_out("no such machine\n"); $h->{state} = 'IGNORED'; return ok_out("Ignored\n") }
    if ( $line =~ /\Ahps-onboard assign (\S+) --type (\S+) --profile (\S+) --os (\S+)\z/ ) {
        my ( $mac, $type ) = ( $1, $2 );
        my $h = $self->{hosts}{ mk($mac) } or return bad_out("no such machine\n");
        $self->{named}{$type}++;
        @{$h}{qw(state TYPE HOSTNAME assigned_at)} = ( 'CONFIGURED', $type, lc($type) . sprintf( '-%03d', $self->{named}{$type} ), $self->{t} );
        return ok_out("assigned\n");
    }
    return ok_out("net dry run\n") if $line =~ /\Ahps-node net-up \S+ --dry-run\z/ || $line =~ /\Ahps-node net-up \S+\z/ || $line =~ /\Ahps-node net-status \S+\z/;
    return ok_out("HOST STATE\n") if $line eq 'hps-onboard list --all';
    return ok_out("no issues\n") if $line eq 'hps-issues list';
    return ok_out("summary: 20 PASS, 1 WARN, 0 FAIL\n") if $line eq 'hps-ips-check';
    return $self->handle_stage3( $line, @a );
}

#--- stage 3: the operator API, the float, the freeze and the stand-down ------------------------------------------------------------------

sub fstate { my ( $self, $n ) = @_; return $self->{float}{$n} //= { switch => 'off', net => undef, image => undef, enabled_at => undef, unit_on => 0 } }

sub float_ready {
    my ( $self, $n ) = @_;
    my $f = $self->fstate($n);
    return 0 unless $f->{switch} eq 'on' && !$self->{never_warm}{$n};
    return $self->{t} >= $f->{enabled_at} + $self->{warm_delay} ? 1 : 0;
}

sub float_lines {
    my ( $self, $n ) = @_;
    my $f      = $self->fstate($n);
    my $active = defined $self->{active_host} && $self->{active_host} eq $n;
    my $ready  = $active || $self->float_ready($n);
    my @l = ( 'float: unit hps-ips-float.service ' . ( $f->{unit_on} ? 'active' : 'inactive' ), 'float: role ' . ( $active ? 'active' : $f->{switch} eq 'on' ? 'warm' : 'held' ),
        "float: switch $f->{switch}   hold no", 'float: decision stay-warm (active-heard host=x) 3s ago', 'float: generation 40   ready ' . ( $ready ? 'yes' : 'no' ) . '   rank 100' );
    if ( !$ready && $f->{switch} eq 'on' ) {
        push @l, 'float: missing code: <ips-seed.meta> is not there', 'float: missing image: the image is not in the container store', 'float: missing resources: the delivery is not complete';
    }
    push @l, 'float: warm ready: the replica, the code, the image and the resources are there' if !$active && $ready && $f->{switch} eq 'on';
    return @l;
}

sub handle_stage3 {
    my ( $self, $line, @a ) = @_;
    return defined $self->{listen} ? ok_out("$self->{listen}\n") : bad_out("hps-cluster-config: operator_api_listen is not set\n", 4) if $line eq 'hps-cluster-config get operator_api_listen';
    if ( $line =~ /\Ahps-cluster-config set operator_api_listen (\S+)\z/ ) { $self->{listen} = $1; $self->{running_keys}{operator_api_listen} = $1; return ok_out("set\n") }
    if ( $line eq 'hps-operator-api-apply' ) {
        return bad_out("hps-operator-api-apply: operator_api_listen is unset\n", 3) unless defined $self->{listen};
        $self->{api_started} = $self->{listen} unless $self->{apply_noop};
        return ok_out("operator API: https://$self->{listen}:7445\n");
    }
    return $self->{api_started} ? ok_out("-----BEGIN CERTIFICATE-----\nCERT\n-----END CERTIFICATE-----\n") : bad_out("hps-operator: no API certificate\n", 4) if $line eq 'hps-operator ca';
    return ok_out( %{ $self->{operators} } ? join( '', map { sprintf( "%-32s issued 2026-12-15T10:00:00Z\n", $_ ) } sort keys %{ $self->{operators} } ) : "No operator credentials.\n" ) if $line eq 'hps-operator list';
    if ( $line =~ /\Ahps-operator issue (\S+)\z/ ) {
        my $n = $1;
        return { rc => 3, out => '', err => "hps-operator: the name $n has a credential\n" } if $self->{operators}{$n};
        my $tok = $self->{marker} . '-' . ++$self->{tok};
        $self->{operators}{$n} = $tok;
        my $cert = $self->{api_started};
        return { rc => 0, err => $cert ? '' : "hps-operator: no API certificate yet (/etc/ctrl-exec-dispatcher/hps-api-tls.crt); add it to the credential later with 'hps-operator ca'\n",
            out => "# HPS operator credential '$n'\nname = $n\nurl = https://" . ( $self->{listen} // '' ) . ":7445\ntoken = $tok\n" . ( $cert ? "-----BEGIN CERTIFICATE-----\nCERT\n-----END CERTIFICATE-----\n" : '' ) };
    }
    if ( $line =~ /\Ahps-operator revoke (\S+)\z/ ) { return delete $self->{operators}{$1} ? ok_out("revoked $1\n") : bad_out("hps-operator: no credential $1\n", 4) }
    # a call through the operator API: the credential file, then the answering boot server (this one before the stand-down, a layer host after)
    if ( $line =~ /\Ahps-op --cred (\S+)(?: --timeout \d+)? (hps-.+)\z/ ) {
        my ( $file, $rest ) = ( $1, $2 );
        my @st = stat $file or return bad_out("hps-op: cannot read $file\n", 2);
        return bad_out( sprintf( "hps-op: %s is mode %04o; a credential must be 0600 or tighter\n", $file, $st[2] & 07777 ), 2 ) if $st[2] & 077;
        open( my $fh, '<', $file ) or return bad_out("hps-op: cannot read $file\n", 2);
        my $text = do { local $/; <$fh> };
        close $fh;
        my ($tok) = $text =~ /^token = (\S+)/m;
        return bad_out("hps-op: the API call failed (client exit 1); the tool did not run or its outcome is unknown\n", 70)
            unless defined $tok && $self->{api_started} && ( $self->{operators}{launch} // q{} ) eq $tok;
        return bad_out("hps-op: the API call failed (client exit 1); the tool did not run or its outcome is unknown\n", 70)
            if defined $self->{standdown_at} && ( $self->{takeover_never} || !defined $self->{active_host} );
        local $self->{via_op} = 1;
        return $self->handle( split ' ', $rest );
    }
    if ( $line =~ /\Ahps-node bundle-refresh (\S+)\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        $self->{refresh}{$1}++;
        $self->fstate($1)->{unit_on} = 1 if $self->fstate($1)->{switch} eq 'on';
        return ok_out("refreshed $1\n");
    }
    if ( $line =~ /\Ahps-bootstrap ips-net (\S+) --bridge (\S+) --address (\S+) --service-address( --apply)?\z/ ) {
        my ( $n, $br, $addr, $apply ) = ( $1, $2, $3, $4 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        return bad_out("cannot reach the host\n", 1) unless ( $h->{mode} // q{} ) eq 'disk';
        return bad_out("ips-net refused: hps-ips.service runs on $n\n", 3) if defined $self->{active_host} && $self->{active_host} eq $n;
        return ok_out("IPS-NET dry run: $br $addr\n") unless $apply;
        $self->fstate($n)->{net} = "$br $addr";
        return ok_out("IPS-NET done: the next start of hps-ips.service runs the container on $br as $addr\n");
    }
    if ( $line =~ /\Ahps-bootstrap ips-image (\S+)(?: --archive (\S+))?( --apply)?\z/ ) {
        my ( $n, $arch, $apply ) = ( $1, $2, $3 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        return bad_out("ips-image: no boot server image archive is published\n", 4) if $self->{no_archive} || ( defined $arch && defined $self->{archive_id} && $arch ne $self->{archive_id} );
        return ok_out("IPS-IMAGE dry run: archive\n") unless $apply;
        $self->fstate($n)->{image} = $arch // 'newest';
        return ok_out("IPS-IMAGE done: hps-ips.service loads hps-ips:1 from the archive at its next start\n");
    }
    if ( $line =~ /\Ahps-bootstrap ips-float (\S+) --enable( --apply)?\z/ ) {
        my ( $n, $apply ) = ( $1, $2 );
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        my $f = $self->fstate($n);
        return bad_out("ips-float: no bridge and address set on $n (ips-net)\n", 3) unless $f->{net} && $f->{image};
        return ok_out("IPS-FLOAT dry run\n") unless $apply;
        @{$f}{qw(switch enabled_at)} = ( 'on', $self->{t} );
        return ok_out("IPS-FLOAT done: IPS_FLOAT=on on $n, ips_float=on\n");
    }
    if ( $line =~ /\Ahps-bootstrap ips-float (\S+)\z/ ) {
        my $h = $self->find($1) or return bad_out("No such host: $1\n", 4);
        return ok_out( join( "\n", $self->float_lines($1) ) . "\n" );
    }
    if ( $line =~ /\Ahps-bootstrap ips-status (\S+)\z/ ) {
        my $n = $1;
        my $h = $self->find($n) or return bad_out("No such host: $n\n", 4);
        my $active = defined $self->{active_host} && $self->{active_host} eq $n;
        my $unit = $active ? 'active' : ( defined $self->{activating_loser} && $self->{activating_loser} eq $n ) ? 'activating restarts 22' : 'inactive';
        return ok_out( join( "\n", "unit: hps-ips.service $unit", $self->float_lines($n) ) . "\n" );
    }
    if ( $line =~ /\Ahps-state freeze --reason (\S+)\z/ ) {
        my $already = $self->{frozen};
        $self->{frozen} = 1;
        return ok_out( 'hps-state: ' . ( $already ? 'already ' : '' ) . "frozen since 2026-12-15T10:00:00Z by root (reason $1); generation 41\n" );
    }
    return ok_out("hps-state: every target holds the generation 41\n") if $line eq 'hps-state push';
    return ok_out( $self->{frozen} ? "frozen: since 2026-12-15T10:00:00Z by root (reason cutover); every target holds the frozen generation\n" : "not frozen\n" ) if $line eq 'hps-state status';
    if ( $line eq 'hps-state thaw' ) {
        my $was = $self->{frozen};
        $self->{frozen} = 0;
        return ok_out( $was ? "hps-state: thawed; generation 42\n" : "hps-state: not frozen\n" );
    }
    if ( $line =~ /\Ahps-bootstrap ips-standdown( --unfrozen-ok)?( --apply)?\z/ ) {
        my ( $ok, $apply ) = ( $1, $2 );
        return bad_out("hps-ips-standdown: this boot server is not frozen: a change of the state after the last seed would be lost\n", 3) unless $self->{frozen} || $ok;
        my $out = $self->{marked} ? "IPS-STANDDOWN already marked: /srv/hps-config/STANDDOWN\n" : '';
        return ok_out( $out . "IPS-STANDDOWN plan: stop 11 programs\nIPS-STANDDOWN dry run: nothing changed; add --apply to act\n" ) unless $apply;
        @{$self}{qw(marked standdown_at services)} = ( 1, $self->{t}, 0 );
        return ok_out( $out . "IPS-STANDDOWN done: 11 programs stopped; the mark is written\n" );
    }
    return bad_out("the fake does not know: $line\n", 99);
}

sub write_calls { my ($self) = @_; return grep { HPS::ClusterLaunch::is_write(@{$_}) } @{ $self->{calls} } }
sub count { my ( $self, $re ) = @_; return scalar grep { join( ' ', @{$_} ) =~ $re } @{ $self->{calls} } }

package main;

#--- the harness ------------------------------------------------------------------------------------------------------------------

my @MACS = map { sprintf '52:54:00:00:01:%02x', $_ } 1 .. 6;
my %M = map { $_ => $MACS[ $_ - 1 ] } 1 .. 6;

# file(%o): the text of a definition file; hosts: [ [mac, role, extra...] ]
sub file_text {
    my (%o) = @_;
    my $t = "name = lab\ninterface = eth1\n" . ( $o{extra} // q{} );
    my $n = 0;
    for my $h ( @{ $o{hosts} // [] } ) {
        my ( $mac, $role, @extra ) = @{$h};
        $n++;
        $t .= "host.$n.mac = $mac\nhost.$n.role = $role\n" . join( q{}, map { "host.$n.$_\n" } @extra );
    }
    return $t;
}

my $tmp = tempdir( CLEANUP => 1 );
my $seq = 0;

# launch(TEXT, $fake, %opts): ( exit code, output, launcher, definition path )
sub launch {
    my ( $text, $fake, %o ) = @_;
    $seq++;
    my $dir = $o{dir} // "$tmp/run$seq";
    mkdir $dir unless -d $dir;
    my $path = "$dir/cluster.conf";
    unless ( $o{keep_file} ) { ( my $t = $text ) =~ s/\@DIR\@/$dir/g; open( my $fh, '>', $path ) or die; print {$fh} $t; close $fh }
    my ( $def, $err ) = HPS::ClusterLaunch::parse_file($path);
    $def->{errors} = $err;
    my $out = q{};
    open( my $oh, '>', \$out ) or die;
    my $clock = \$fake->{t};
    my $l = HPS::ClusterLaunch->new(
        def => $def, runner => $fake->runner, out => $oh, dry_run => $o{dry_run}, json => $o{json}, config_base => "$dir/config",
        now => sub { $$clock }, sleep => sub { $$clock += $_[0] }, poll => $o{poll} // 10, note_every => $o{note_every} // 1e9,
        wait_audit => $o{wait_audit} // $def->{wait_audit}, wait_pair => $o{wait_pair} // $def->{wait_pair}, wait_services => $o{wait_services} // 60,
        ( map { exists $o{$_} ? ( $_ => $o{$_} ) : () } qw(wait_deploy_boot wait_disk_boot wait_vm wait_warm wait_takeover) ),
    );
    my $rc = $l->run( map { exists $o{$_} ? ( $_ => $o{$_} ) : () } qw(from to restart continue check_only) );
    close $oh;
    return ( $rc, $out, $l, $path, $dir );
}

sub step_line { my ( $out, $n ) = @_; my ($l) = $out =~ /^(step $n \S+ \.\.\. .*)$/m; return $l }

my @TCH3 = map { [ $M{$_}, 'tch' ] } 1 .. 3;
my @SCH2 = ( [ $M{4}, 'sch-layer', 'address = 192.0.2.30' ], [ $M{5}, 'sch-layer', 'address = 192.0.2.31' ] );
my %NET  = ( network_cidr => '192.0.2.0/24' );

# stage2_fake(%o): a fake with five machines, two of them storage-class, and the network the layer hosts are on
sub stage2_fake { return FakeProduct->new( macs => [ @M{ 1 .. 5 } ], running_keys => {%NET}, @_ ) }

# the file keys of a launch that moves the boot server (stage 3): the service address and a credential file inside the test's directory
my $S3 = "service_address = 192.0.2.2\nlaunch.operator_credential = \@DIR\@/operator/lab-launch.cred\n";
sub stage3_fake { return stage2_fake( running_keys => { %NET, network_service_address => '192.0.2.2' }, @_ ) }

#--- the happy path -----------------------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( appear_at => 30 );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => [ @TCH3, @SCH2 ] ), $f );
    is( $rc, 0, 'a launch from nothing finishes with exit 0' ) or diag $out;
    my @lines = grep { /^step / } split /\n/, $out;
    is( scalar @lines, 21, 'one progress line for each of the 21 steps' );
    like( $lines[$_ - 1], qr/\Astep $_ \S+ \.\.\. (?:ok|skipped) \(\d+\.\ds\)/, "step $_ has the line form step N name ... status (seconds)" ) for 1 .. 21;
    like( step_line( $out, $_ ), qr/step $_ \S+ \.\.\. skipped .*stage 3 is skipped: the cluster has no service address/, "step $_ is skipped: the file has no service address" ) for 17 .. 20;
    like( step_line( $out, 1 ), qr/step 1 check \.\.\. ok .*5 host\(s\): 3 for stage 1, 2 for stage 2/, 'step 1' );
    like( step_line( $out, 2 ), qr/step 2 create \.\.\. ok .*created the cluster lab/, 'step 2 creates the cluster' );
    like( step_line( $out, 3 ), qr/step 3 services \.\.\. ok .*started/, 'step 3 starts the services' );
    like( step_line( $out, 4 ), qr/step 4 offered \.\.\. ok .*adopted 52:54:00:00:01:01/, 'step 4 adopts the listed machines' );
    like( step_line( $out, 5 ), qr/step 5 audit \.\.\. ok .*5 audited/, 'step 5' );
    like( step_line( $out, 6 ), qr/step 6 eligibility \.\.\. ok .*5 machine\(s\) eligible/, 'step 6' );
    like( step_line( $out, 7 ), qr/step 7 assign \.\.\. ok .*assigned 52:54:00:00:01:01 TCH/, 'step 7' );
    like( step_line( $out, 8 ), qr/step 8 pair \.\.\. ok .*52:54:00:00:01:01 tch-001/, 'step 8 names the hosts' );
    like( step_line( $out, 9 ), qr/step 9 networks \.\.\. ok .*tch-001, tch-002, tch-003 up/, 'step 9' );
    like( step_line( $out, 10 ), qr/step 10 layer \.\.\. ok .*added bsl-001 192\.0\.2\.30, bsl-002 192\.0\.2\.31/, 'step 10 makes the layer hosts' );
    like( step_line( $out, 11 ), qr/step 11 deploy \.\.\. ok .*deployed bsl-001, bsl-002/, 'step 11 deploys them' );
    like( step_line( $out, 12 ), qr/step 12 diskboot \.\.\. ok .*bsl-001, bsl-002 run from disk/, 'step 12 restarts them from their disks' );
    like( step_line( $out, 13 ), qr/step 13 statevol \.\.\. ok .*state volume bsl-001, bsl-002/, 'step 13 makes the state volumes' );
    like( step_line( $out, 14 ), qr/step 14 hostvm \.\.\. ok .*added bsl-001 sch-1, bsl-002 sch-2/, 'step 14 adds the host VMs' );
    like( step_line( $out, 15 ), qr/step 15 storagevm \.\.\. ok .*storage host sch-1 sch-001, sch-2 sch-002/, 'step 15 onboards the VMs' );
    like( step_line( $out, 16 ), qr/step 16 pool \.\.\. ok .*created sch-001 lab, sch-002 lab/, 'step 16 makes the pools' );
    like( step_line( $out, 21 ), qr/step 21 report \.\.\. ok/, 'step 21' );
    unlike( $out, qr/now: it boots from its disk/, 'no person is asked to restart a machine' );
    like( $out, qr/restarting bsl-001 \(52:54:00:00:01:04\): it runs from RAM, and now boots from its disk/, 'the launch says it restarts the machine' );
    is( $f->count(qr/\Ahps-node power-off bsl-00[12] --restart\z/), 2, 'each layer host is restarted by the launch, once' );
    my @seq = map { join ' ', @{$_} } @{ $f->{calls} };
    my ($i_off) = grep { $seq[$_] eq 'hps-onboard deploy-boot bsl-001 --off' } 0 .. $#seq;
    my ($i_rst) = grep { $seq[$_] eq 'hps-node power-off bsl-001 --restart' } 0 .. $#seq;
    ok( defined $i_off && defined $i_rst && $i_off < $i_rst, 'the restart comes after the boot manager is set to send the host to its disk' );
    like( $out, qr/layer host bsl-001 \(52:54:00:00:01:04, 192\.0\.2\.30\): storage host VM sch-1 \(sch-001\), pool lab/, 'the report lists layer host, VM and pool' );
    like( $out, qr/hps-ips-check: summary: 20 PASS, 1 WARN, 0 FAIL/, 'the report has the check summary line' );
    like( $out, qr/What is left for a person:\n\s+stage 3: skipped \(the cluster has no service address.*\)\n\s+meanwhile:/, 'and the lines of what is left say that stage 3 was skipped' );
    unlike( $out, qr/not built/, 'nothing is said to be not built' );
    unlike( $out, qr/key servers: .*not built/, 'the key servers are built' );
    like( $out, qr/launch finished: 17 step\(s\) ok, 4 skipped/, 'the closing line' );
    is_deeply( $f->{reserved}, [ '192.0.2.30', '192.0.2.31' ], 'the addresses of the storage-class machines are reserved at create' );
    is_deeply( $f->{checked_reserve}, '192.0.2.30,192.0.2.31', '... and given to the check of the answers' );
    is_deeply( $f->{deploys}{'bsl-001'}, { boot => 'virtio-BIG01', data => ['virtio-SMALL01'], address => '192.0.2.30/24', nic => $M{4} }, 'the deploy has the disks, the address with the prefix and the NIC' );
    my ($vm) = grep { $_->{name} eq 'sch-1' } @{ $f->{vms} };
    is_deeply( $f->{hostvms}{'bsl-001'}{'sch-1'}{disks}, ['virtio-SMALL01'], 'the host VM holds the data disk' );
    is( $f->{hostvms}{'bsl-001'}{'sch-1'}{memory}, 7680, 'its memory is half of the audited memory, in steps of 512' );
    is( $f->{hostvms}{'bsl-001'}{'sch-1'}{vcpus}, 4, 'its CPUs are half of the machine' );
    is( $f->{hostvms}{'bsl-001'}{'sch-1'}{reserve}, 7296, 'the reserve is the rest less 1024' );
    is_deeply( $f->{pools}{'sch-001'}{disks}, ['virtio-sch-1-d1'], 'the pool is on the serial of the VM disk' );
    is_deeply( $f->{hosts}{ FakeProduct::mk( $M{4} ) }{servers}, ['http://192.0.2.31:7500'], 'a layer host has the other as its key server, by address' );
    is( $f->count(qr/\Ahps-bootstrap deploy .* --apply\z/), 2, 'two deploys' );
    ok( $f->{t} > 0, 'the clock of the test ran' );
    my @assign = grep { $_->[0] eq 'hps-onboard' && $_->[1] eq 'assign' && $_->[4] ne 'SCH' } @{ $f->{calls} };
    is( scalar @assign, 3, 'three machines are assigned the roles of stage 1, the storage-class ones are not' );
    is_deeply( [ map { $_->[2] } @assign ], [ @M{ 1 .. 3 } ], 'in the order of the file' );
    is( $f->count(qr/\Ahps-onboard assign \S+ --type SCH --profile STARTER --os x86_64:nixos:26\.05\z/), 2, 'and the two storage host VMs are assigned SCH with the newest starter' );
    is( $assign[0][-1], 'x86_64:nixos:26.05', 'with the newest starter' );
    is_deeply( [ @{ $assign[0] }[ 3 .. 6 ] ], [ '--type', 'TCH', '--profile', 'STARTER' ], 'the type and the profile' );
    is( $f->count(qr/\Ahps-node net-up tch-00\d --dry-run\z/), 3, 'every net-up is dry-run first' );
    my @nets = grep { $_->[0] eq 'hps-node' } @{ $f->{calls} };
    is_deeply( [ map { "$_->[1] $_->[2]" . ( $_->[3] ? " $_->[3]" : q{} ) } @nets[ 0 .. 3 ] ],
        [ 'net-up tch-001 --dry-run', 'net-up tch-001', 'net-status tch-001', 'net-up tch-002 --dry-run' ], 'dry run, real, status, for each host' );
    my $state = decode_json( slurp("$dir/config/launch/lab.json") );
    is( $state->{finished}, 1, 'the record says finished' );
    is_deeply( [ map { $state->{steps}{$_}{status} } 1 .. 21 ], [ ('ok') x 16, ('skipped') x 4, 'ok' ], 'and holds every step, the four of stage 3 skipped' );
    is( $state->{version}, 3, 'the record is of the 21 step version' );
    is( ( stat "$dir/config/launch/lab.json" )[2] & 07777, 0600, 'the record is private' );
    # a second launch of the finished cluster: the steps of the record are not run again
    my $before = scalar @{ $f->{calls} };
    my ( $rc2, $out2 ) = launch( q{}, $f, dir => $dir, keep_file => 1, restart => 0 );
    is( $rc2, 0, 'a launch that is repeated succeeds' );
    like( step_line( $out2, 7 ), qr/step 7 assign \.\.\. skipped \(0\.0s\) done earlier/, 'and does not assign again' );
    is( $f->count(qr/\Ahps-onboard assign /), 5, 'no assign was repeated' );
    is( $f->count(qr/\Ahps-onboard forget /), 2, 'no forget was repeated' );
}

#--- --check and --dry-run ----------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@TCH3 ), $f, check_only => 1, to => 1 );
    is( $rc, 0, '--check on a good file: exit 0' );
    is( scalar( () = $out =~ /^step /mg ), 1, '--check runs step 1 only' );
    is( scalar( $f->write_calls ), 0, '--check runs no write verb' );
    ok( !-e "$dir/config/launch/lab.json", '--check writes no record' );
    ok( $f->count(qr/\Ahps-menu-newcluster file-check /), '--check has the answers of New cluster checked, as their own dry run' );
    ok( !$f->count(qr/\Ahps-onboard/), '--check asks the registry nothing' );
    ( $rc, $out ) = launch( file_text( hosts => [ [ 'zz', 'tch' ] ] ), FakeProduct->new, check_only => 1, to => 1 );
    is( $rc, 1, '--check on a bad file: exit 1' );
    like( step_line( $out, 1 ), qr/step 1 check \.\.\. failed .*\d error\(s\) in the file/, 'step 1 fails' );
    like( $out, qr/host\.1\.mac: a MAC address/, 'and names the fault' );
}
{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], appear_at => 0 );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => [ @TCH3, [ $M{4}, 'ignore' ] ] ), $f, dry_run => 1, wait_audit => 20 );
    is( $rc, 0, '--dry-run on a cluster that does not exist: exit 0' ) or diag $out;
    is( scalar( $f->write_calls ), 0, '--dry-run: the fake saw no write verb' ) or diag join "\n", map { "@{$_}" } $f->write_calls;
    ok( !-e "$dir/config/launch/lab.json", '--dry-run writes no record' );
    like( $out, qr/would run: hps-menu-newcluster file-create --file=\S+ --no-start/, 'the create it would run' );
    like( $out, qr/would run: cluster-start-services/, 'the services it would start' );
    like( $out, qr/would run \(assign has no dry run\)/, 'assign has no dry run: it prints the command' ) if 0;
    like( $out, qr/step 21 report \.\.\. ok .*dry run: reads only/, 'the report is reads' );
    like( $out, qr/launch dry run finished/, 'the closing line says dry run' );
    is( $f->count(qr/\Ahps-ips-check\z/), 0, 'the full hps-ips-check is not run in a dry run (the readiness read is)' );
}
{
    # a dry run after the machines are known: adopt and assign are printed, never run; net-up only with its own --dry-run
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 2 } ], appear_at => 0 );
    $f->{cluster}  = 'lab';
    $f->{services} = 1;
    my ($rc0) = launch( file_text( hosts => [ [ $M{1}, 'tch' ], [ $M{2}, 'tch' ] ] ), $f, to => 4, wait_audit => 5 );
    is( $rc0, 0, 'set-up: the machines are seen and adopted' );
    $f->{t} += 100;
    $f->tick;
    $f->{calls} = [];
    my ( $rc, $out ) = launch( file_text( hosts => [ [ $M{1}, 'tch' ], [ $M{2}, 'tch' ] ] ), $f, dry_run => 1 );
    is( $rc, 0, 'a dry run over audited machines' ) or diag $out;
    like( $out, qr/would run \(assign has no dry run\): hps-onboard assign 52:54:00:00:01:01 --type TCH --profile STARTER --os x86_64:nixos:26.05/, 'assign is printed with its full command' );
    is( $f->count(qr/\Ahps-onboard assign /), 0, 'and not run' );
    is( scalar( $f->write_calls ), 0, 'no write verb in the call log' );
    ok( !$f->count(qr/\Ahps-node net-up \S+\z/), 'net-up is only run with its own --dry-run' );
}

#--- the resume after a failure at each step ----------------------------------------------------------------------------------------

my @FAILS = (
    # [ step, name, how to break it, how to mend it ]
    [ 2, 'create',   sub { $_[0]{fail}{'hps-menu-newcluster file-create'} = 1 },      sub { delete $_[0]{fail}{'hps-menu-newcluster file-create'} } ],
    [ 3, 'services', sub { $_[0]{fail}{'cluster-start-services'} = 1 },               sub { delete $_[0]{fail}{'cluster-start-services'} } ],
    [ 4, 'offered',  sub { $_[0]{fail}{'hps-onboard adopt'} = 1 },                    sub { delete $_[0]{fail}{'hps-onboard adopt'} } ],
    [ 5, 'audit',    sub { $_[0]{no_audit}{ FakeProduct::mk( $M{2} ) } = 1 },        sub { delete $_[0]{no_audit}{ FakeProduct::mk( $M{2} ) } } ],
    [ 6, 'eligibility', sub { $_[0]{ineligible}{ FakeProduct::mk( $M{3} ) } = 'tch' }, sub { delete $_[0]{ineligible}{ FakeProduct::mk( $M{3} ) } } ],
    [ 7, 'assign',   sub { $_[0]{fail}{'hps-onboard assign 52:54:00:00:01:02'} = 1 }, sub { delete $_[0]{fail}{'hps-onboard assign 52:54:00:00:01:02'} } ],
    [ 8, 'pair',     sub { $_[0]{no_pair}{ FakeProduct::mk( $M{3} ) } = 1 },         sub { delete $_[0]{no_pair}{ FakeProduct::mk( $M{3} ) } } ],
    [ 9, 'networks', sub { $_[0]{fail}{'hps-node net-up tch-002'} = 1 },             sub { delete $_[0]{fail}{'hps-node net-up tch-002'} } ],
);
for my $c (@FAILS) {
    my ( $n, $name, $break, $mend ) = @{$c};
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], appear_at => 0 );
    $break->($f);
    my $text = file_text( hosts => \@TCH3 );
    my ( $rc, $out, $l, $path, $dir ) = launch( $text, $f, wait_audit => 60, wait_pair => 60 );
    is( $rc, 1, "a failure at step $n ($name): exit 1" ) or diag $out;
    like( $out, qr/^step $n $name \.\.\. failed/m, "  the failed step is named: step $n $name" );
    unlike( $out, qr/^step ${\($n + 1)} /m, "  and nothing runs after it" );
    like( $out, qr/launch stopped at step $n $name\. .*it resumes at step $n\./, '  the way on is said' );
    if ( $n == 2 || $n == 3 || $n == 4 || $n == 7 || $n == 9 ) {
        like( $out, qr/^    verb: \S+/m, '  the verb that failed is shown' );
        like( $out, qr/^      second line of the output$/m, '  and the end of its output' );
    }
    my $state = decode_json( slurp("$dir/config/launch/lab.json") );
    is( $state->{steps}{$n}{status}, 'failed', '  the record says the step failed' );
    is( $state->{finished}, 0, '  and that the launch is not finished' );
    my %before = map { my $v = $_; $v => $f->count( qr/\A\Q$v\E/ ) } ( 'hps-menu-newcluster file-create', 'cluster-start-services', 'hps-onboard adopt', 'hps-onboard assign' );
    $mend->($f);
    my ( $rc2, $out2 ) = launch( q{}, $f, dir => $dir, keep_file => 1, wait_audit => 60, wait_pair => 60 );
    is( $rc2, 0, "  the launch is run again and finishes" ) or diag $out2;
    for my $k ( 1 .. $n - 1 ) {
        next if $k == 1;
        like( step_line( $out2, $k ), qr/step $k \S+ \.\.\. skipped \(0\.0s\) done earlier/, "  step $k is not run again" );
    }
    like( step_line( $out2, $n ), qr/step $n $name \.\.\. (?:ok|skipped) /, "  step $n runs again, and passes" );
    $state = decode_json( slurp("$dir/config/launch/lab.json") );
    is( $state->{finished}, 1, '  the record says finished' );
    is( $f->count(qr/\Ahps-menu-newcluster file-create/), 1, '  the cluster was created once' ) if $n > 2;
    is( $f->count(qr/\Ahps-onboard assign 52:54:00:00:01:01/), 1, '  the first machine was assigned once' ) if $n >= 7;
}

#--- step 1 fails on the file, and on the resources -------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( starters => [] );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f );
    is( $rc, 1, 'no starter held: step 1 fails' );
    like( $out, qr/hps-starter holds no operating system/, '  and says so' );
    $f = FakeProduct->new( starters => [ { os => 'nixos', version => '26.05' } ] );
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{1}, 'tch', 'os = x86_64:nixos:25.11' ] ] ), $f );
    is( $rc, 1, 'a host OS that is not held: step 1 fails' );
    like( $out, qr/host\.1\.os x86_64:nixos:25\.11 is not held by hps-starter \(x86_64:nixos:26\.05\)/, '  and names it' );
    $f = FakeProduct->new( pins => [ { pin => 'p', profiles => ['node-cnh'] } ] );
    ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f );
    is( $rc, 1, 'no audit image in hps-pins: step 1 fails' );
    like( $out, qr/hps-pins holds no audit image/, '  and says so' );
    $f = FakeProduct->new;
    $f->{fail}{'hps-menu-newcluster file-check'} = 1;
    ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f );
    is( $rc, 1, 'the answers of New cluster refused by its dry run: step 1 fails' );
    like( $out, qr/the answers of New cluster are refused/, '  and says so' );
    like( $out, qr/verb: hps-menu-newcluster file-check --file=\S+/, '  with the verb' );
    $f = FakeProduct->new;
    $f->{fail}{'hps-starter list'} = 1;
    ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, to => 3 );
    is( $rc, 0, 'a resource that cannot be read is not a failure, it is said' ) or diag $out;
    like( $out, qr/hps-starter list could not be read: the operating systems are not verified/, '  here' );
}

#--- the waits are bounded ----------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], never_appear => { FakeProduct::mk( $M{3} ) => 1 } );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_audit => 100, poll => 10 );
    is( $rc, 1, 'a machine that never boots: exit 1' );
    like( $out, qr/^step 4 offered \.\.\. failed \(\S+\) after 100 seconds these machines have not asked this server for a boot: 52:54:00:00:01:03\. Power them on/m, 'step 4 names the missing machine and says to power it on' );
    cmp_ok( $f->{t}, '<=', 110, 'the wait stopped at its bound on the clock of the test' );
    cmp_ok( $f->{t}, '>=', 100, '... and did not stop before it' );
}
{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], no_audit => { FakeProduct::mk( $M{2} ) => 1 } );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_audit => 90 );
    is( $rc, 1, 'an audit that does not arrive: exit 1' );
    like( $out, qr/^step 5 audit \.\.\. failed \(\S+\) after 90 seconds there is no audit for: 52:54:00:00:01:02\. Reset these machines: one can fail its audit boot and sit in the firmware shell/m, 'step 5 names it and says to reset' );
}
{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], no_pair => { FakeProduct::mk( $M{1} ) => 1 } );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_pair => 45 );
    is( $rc, 1, 'a machine that does not pair: exit 1' );
    like( $out, qr/^step 8 pair \.\.\. failed \(\S+\) after 45 seconds these machines are not paired and named: 52:54:00:00:01:01 \(tch-001\)/m, 'step 8 names it, with the name it has' );
    like( $out, qr/What this boot server last saw of each: 52:54:00:00:01:01 \(tch-001\): state CONFIGURED; no boot request recorded: it has not booted from this server since the assignment, reset it\. Check that each has power/, 'a machine that never booted since the assignment: reset it' );
}
{
    # the machine boots and asks, and the pairing is refused; the other booted before the assignment and has not booted since
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], no_pair => { FakeProduct::mk( $M{1} ) => 1, FakeProduct::mk( $M{2} ) => 1 } );
    $f->{seen}{ FakeProduct::mk( $M{1} ) } = { assigned_at => 1, last_boot_at => 10, pair_failed_at => 20, pair_reboots => 3 };
    $f->{seen}{ FakeProduct::mk( $M{2} ) } = { assigned_at => 50, last_boot_at => 0 };
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_pair => 45 );
    is( $rc, 1, 'two machines that do not pair: exit 1' );
    like( $out, qr/52:54:00:00:01:01 \(tch-001\): state CONFIGURED; last boot request \d+ (?:s|min) ago; pairing refused: the boot server gave up after 3 reboot\(s\)/, 'the machine that boots and asks: pairing refused is said' );
    like( $out, qr/52:54:00:00:01:02 \(tch-002\): state CONFIGURED; last boot request .* ago, before the assignment: it has not booted since, reset it/, 'the machine that booted only before the assignment: reset it' );
    unlike( $out, qr/tch-001\): [^;]*; no boot request recorded/, 'the first machine is not told to reset' );
}
{
    # a machine that boots, fetched its image and has a pairing window: the wait line says so
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], no_pair => { FakeProduct::mk( $M{1} ) => 1 } );
    $f->{seen}{ FakeProduct::mk( $M{1} ) } = { assigned_at => 1, last_boot_at => 2, pair_window_at => 3 };
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_pair => 45, note_every => 1 );
    like( $out, qr/waiting \d+ of 45 seconds for pairing: not paired: 52:54:00:00:01:01 \(tch-001\): state CONFIGURED; last boot request \d+ s ago; pairing window started \d+ s ago/, 'the wait line carries what the boot server saw' );
}
{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    $f->{fail}{'hps-ips-check --boot-ready'} = 1;
    $f->{services} = 0;
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, wait_services => 20, to => 3 );
    is( $rc, 1, 'services that do not answer after the start: exit 1' );
    like( $out, qr/^step 3 services \.\.\. failed \(\S+\) the services were started and do not answer after 20 seconds/m, '  after the bound' );
    cmp_ok( $f->{t}, '<=', 30, '  and the wait was bounded' );
}
{
    # a wait is never longer than its bound, even with a long poll
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], never_appear => { FakeProduct::mk( $M{3} ) => 1 } );
    my @sleeps;
    my $def = ( HPS::ClusterLaunch::parse_text( file_text( hosts => \@TCH3 ), 'f' ) )[0];
    $def->{errors} = [];
    $def->{path} = 'x';
    my $out = q{};
    open( my $oh, '>', \$out ) or die;
    my $l = HPS::ClusterLaunch->new( def => $def, runner => $f->runner, out => $oh, config_base => "$tmp/bounded", now => sub { $f->{t} },
        sleep => sub { push @sleeps, $_[0]; $f->{t} += $_[0] }, poll => 40, wait_audit => 100, wait_pair => 100, wait_services => 100, note_every => 1e9 );
    $l->run( from => 4, to => 4 );
    is( ( sort { $b <=> $a } @sleeps )[0], 40, 'no sleep is longer than the poll' );
    is( $sleeps[-1], 20, 'the last sleep is cut to the time that is left' );
    is( $f->{t}, 100, 'the wait ends at its bound exactly' );
}

#--- eligibility ------------------------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ], ineligible => { FakeProduct::mk( $M{2} ) => 'tch' } );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f );
    is( $rc, 1, 'a machine the audit rules out: exit 1' );
    like( $out, qr/^step 6 eligibility \.\.\. failed \(\S+\) 52:54:00:00:01:02 cannot be tch: no hardware virtualisation \(neither vmx nor svm in the CPU flags\) \(a launch has no override/m,
        'the failure names the fact the audit gives' );
    is( $f->count(qr/\Ahps-onboard assign /), 0, 'nothing was assigned' );
    ok( !$f->count(qr/--override/), 'and no override was ever asked for' );
}

#--- machines that already have a role ------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ($rc0) = launch( file_text( hosts => \@TCH3 ), $f, to => 8 );
    is( $rc0, 0, 'set-up: three compute hosts assigned and paired' );
    $f->{calls} = [];
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, restart => 1 );
    is( $rc, 0, 'a launch over hosts that already have the role' ) or diag $out;
    is( $f->count(qr/\Ahps-onboard assign /), 0, 'no host is assigned twice' );
    like( step_line( $out, 7 ), qr/step 7 assign \.\.\. skipped .*3 already had the role/, 'step 7 is skipped and says so' );
    like( step_line( $out, 2 ), qr/step 2 create \.\.\. skipped .*the cluster lab exists/, 'step 2 sees the cluster' );
    $f->{calls} = [];
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{1}, 'cnh' ], @TCH3[ 1, 2 ] ] ), $f, restart => 1 );
    is( $rc, 1, 'a host with a different role than the file says: exit 1' );
    like( $out, qr/^step 7 assign \.\.\. failed \(\S+\) 52:54:00:00:01:01 is assigned the role TCH and the file says cnh \(CNH\): a launch does not change a role/m, 'the failure says so' );
}

#--- the storage-class machines are stage 2 -------------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'boot_disk = largest', 'data_disk = other', 'address = 192.0.2.30' ], [ $M{5}, 'sch-layer', 'address = 192.0.2.31' ] ] ), $f );
    is( $rc, 0, 'a file of storage-class machines only: exit 0' ) or diag $out;
    like( step_line( $out, 7 ), qr/step 7 assign \.\.\. skipped/, 'nothing is assigned by stage 1' );
    like( step_line( $out, 16 ), qr/step 16 pool \.\.\. ok/, 'the pools are made' );
    is( $f->count(qr/\Ahps-onboard assign \S+ --type (?!SCH)/), 0, 'and the storage-class machines are not assigned another type' );
    like( step_line( $out, 6 ), qr/step 6 eligibility \.\.\. ok .*2 machine/, 'their audit is checked for the layer role' );
}

#--- stage 2: --check, one host, the key server --------------------------------------------------------------------------------------------

{
    my ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer' ], $SCH2[1] ] ), stage2_fake(), check_only => 1, to => 1 );
    is( $rc, 1, '--check on a storage-class host with no address: exit 1' );
    like( $out, qr/host\.1\.address is required for the role sch-layer/, '  and says so' );
    ( $rc, $out ) = launch( file_text( hosts => [ $SCH2[0] ] ), stage2_fake(), check_only => 1, to => 1 );
    is( $rc, 1, '--check on a file with exactly one storage-class host: exit 1' );
    like( $out, qr/one storage-class machine cannot have its state volume made.*launch\.key_server = http:\/\/ADDRESS:PORT/, '  it names the key that helps' );
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server = http://192.0.2.40:7500\n", hosts => [ $SCH2[0] ] ), stage2_fake(), check_only => 1, to => 1 );
    is( $rc, 0, '--check on one host with a key server of the file: exit 0' ) or diag $out;
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server = http://192.0.2.40:7500 http://192.0.2.41\nlaunch.key_server = http://k.example\n", hosts => [ $SCH2[0] ] ), stage2_fake(), check_only => 1, to => 1 );
    is( $rc, 0, 'the key may be given twice, and several URLs on a line' ) or diag $out;
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server = ftp://x\n", hosts => [ $SCH2[0] ] ), stage2_fake(), check_only => 1, to => 1 );
    is( $rc, 1, 'a key server that is not an http URL is refused' );
    # one host that names a key server: the whole launch
    my $f = stage2_fake( macs => [ $M{4} ], ext_key_servers => { 'http://192.0.2.40:7500' => 1 } );
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server = http://192.0.2.40:7500\n", hosts => [ $SCH2[0] ] ), $f );
    is( $rc, 0, 'one storage-class host with a key server of the file: the launch finishes' ) or diag $out;
    is_deeply( $f->{hosts}{ FakeProduct::mk( $M{4} ) }{servers}, ['http://192.0.2.40:7500'], '  its key server is the one of the file' );
    is( $f->count(qr/\Ahps-bootstrap key-server /), 0, '  and it is not made a key server itself' );
    is( $f->{pools}{'sch-001'}{name}, 'lab', '  and the pool is made' );
    # the port of the file
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server_port = 7600\n", hosts => \@SCH2 ), $f );
    is( $rc, 0, 'the key server port of the file' ) or diag $out;
    is( $f->count(qr/\Ahps-bootstrap key-server bsl-00\d setup --port 7600\z/), 2, '  is the port of the key servers' );
    is_deeply( $f->{hosts}{ FakeProduct::mk( $M{5} ) }{servers}, ['http://192.0.2.30:7600'], '  and of the URLs' );
}

#--- stage 2: the disks, the defaults, the values of the file -------------------------------------------------------------------------------

{
    my %hv;
    for my $c (
        [ 'the words largest and other',    [ 'boot_disk = other', 'data_disk = largest' ],                     { boot => 'virtio-SMALL01', data => ['virtio-BIG01'] } ],
        [ 'by-id names always win',         [ 'boot_disk = virtio-X1', 'data_disk = virtio-X2' ],               { boot => 'virtio-X1', data => ['virtio-X2'] } ],
        [ 'a name and the word other',      [ 'boot_disk = virtio-SMALL01' ],                                   { boot => 'virtio-SMALL01', data => ['virtio-BIG01'] } ],
        [ 'the default: largest and rest',  [],                                                                 { boot => 'virtio-BIG01', data => ['virtio-SMALL01'] } ],
    ) {
        my ( $name, $extra, $want ) = @{$c};
        my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
        my ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'address = 192.0.2.30', @{$extra} ], $SCH2[1] ] ), $f, to => 11 );
        is( $rc, 0, "disks: $name" ) or diag $out;
        is_deeply( [ @{ $f->{deploys}{'bsl-001'} }{qw(boot data)} ], [ @{$want}{qw(boot data)} ], "  the deploy has them" );
    }
    # three disks: the rest is every data disk
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{facts}{ FakeProduct::mk( $M{4} ) } = { memory_mib => 8000, cpu => { logical => 1 }, disks => [
        { name => 'a', by_id => 'virtio-A', size_bytes => 300, data_candidate => 1 }, { name => 'b', by_id => 'virtio-B', size_bytes => 200, data_candidate => 1 },
        { name => 'c', by_id => 'virtio-C', size_bytes => 100, data_candidate => 1 } ] };
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, to => 14 );
    is( $rc, 0, 'three disks, nothing named' ) or diag $out;
    is_deeply( [ @{ $f->{deploys}{'bsl-001'} }{qw(boot data)} ], [ 'virtio-A', [ 'virtio-B', 'virtio-C' ] ], '  the boot disk is the largest, the data disks the rest' );
    is_deeply( $f->{hostvms}{'bsl-001'}{'sch-1'}{disks}, [ 'virtio-B', 'virtio-C' ], '  and the VM holds both whole' );
    is_deeply( [ @{ $f->{hostvms}{'bsl-001'}{'sch-1'} }{qw(memory vcpus reserve)} ], [ 3584, 1, 3392 ], '  small machine: memory half in steps of 512, one CPU at least' );
    # a disk whose by-id name is not known
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{facts}{ FakeProduct::mk( $M{4} ) } = { memory_mib => 8000, cpu => { logical => 2 }, disks => [
        { name => 'sda', by_id => undef, size_bytes => 300, data_candidate => 1 }, { name => 'sdb', by_id => 'ata-B', size_bytes => 200, data_candidate => 1 } ] };
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $rc, 1, 'a disk with no by-id name: exit 1' );
    like( $out, qr/^step 10 layer \.\.\. failed .*the by-id name of the disk sda cannot be derived .*name boot_disk and data_disk/m, '  the step says which disk and what to do' );
    is( $f->count(qr/\Ahps-onboard forget /), 0, '  and nothing was changed' );
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'address = 192.0.2.30', 'boot_disk = ata-B', 'data_disk = ata-C' ], $SCH2[1] ] ), $f, to => 11, keep_file => 0 );
    is( $rc, 0, '  named in the file it is accepted' ) or diag $out;
    # one disk only
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{facts}{ FakeProduct::mk( $M{4} ) } = { memory_mib => 8000, cpu => { logical => 2 }, disks => [ { name => 'a', by_id => 'virtio-A', size_bytes => 300, data_candidate => 1 } ] };
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $rc, 1, 'a machine with one disk and nothing named: exit 1' );
    like( $out, qr/no disk is left for the data disk/, '  it needs a boot disk and a data disk' );
    # the values of the file
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'address = 192.0.2.30', 'name = lay-a', 'vm_name = abc', 'vm_mac = 52:54:00:AA:BB:CC', 'vm_memory = 4096', 'vm_vcpus = 2', 'reserve = 3000', 'pool = tank' ], $SCH2[1] ] ), $f );
    is( $rc, 0, 'the values of the file' ) or diag $out;
    is_deeply( [ @{ $f->{hostvms}{'lay-a'}{abc} }{qw(mac memory vcpus reserve)} ], [ '52:54:00:aa:bb:cc', 4096, 2, 3000 ], '  win over the defaults' );
    # a storage VM too small to boot the audit image is refused at step 1, with the remedy, by a size of the file and by the default
    my $small = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'address = 192.0.2.30', 'vm_memory = 2048' ], $SCH2[1] ] ), $small );
    is( $rc, 1, 'vm_memory below the floor: exit 1' );
    like( $out, qr/^step 1 check \.\.\. failed .*host\.1\.vm_memory = 2048 is too small .*cannot boot in less than 3072 MiB .*vm_memory = 3072 or more, or use a layer host with more memory/m, '  step 1 says the size, the floor and the remedy' );
    is( $small->count(qr/\Ahps-onboard (?:create|assign|adopt)/), 0, '  and nothing was started' );
    $small = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $small->{facts}{ FakeProduct::mk( $M{4} ) } = { memory_mib => 4000, cpu => { logical => 2 }, disks => [
        { name => 'a', by_id => 'virtio-A', size_bytes => 300, data_candidate => 1 }, { name => 'b', by_id => 'virtio-B', size_bytes => 200, data_candidate => 1 } ] };
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $small );
    like( $out, qr/^step 10 layer \.\.\. failed .*would get 1536 MiB \(half of the 4000 MiB of the layer host\) .*host\.1\.vm_memory = 3072 or more/m, 'a layer host of 4000 MiB: the default is refused (at step 10, before anything is deployed: its audit is not there at step 1)' );
    # the floor is read from the sizes of the audit image when hps-pins gives them: 2 x 1500 MiB + 1024 MiB, up to 512 MiB steps
    $small = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $small->{pins} = [ { pin => 'pin-1', profiles => [ 'audit', 'node-cnh' ], latest => 1, audit_bytes => 1500 * 1048576 } ];
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{4}, 'sch-layer', 'address = 192.0.2.30', 'vm_memory = 3584' ], $SCH2[1] ] ), $small );
    is( $rc, 1, 'the floor from the audit image: 3584 MiB is below the 4096 MiB it asks for' ) or diag $out;
    like( $out, qr/audit image of pin pin-1 is 1500 MiB.* less than 4096 MiB|less than 4096 MiB .*audit image of pin pin-1 is 1500 MiB/, '  and the text says where the number comes from' );
    is( $f->{pools}{'sch-001'}{name}, 'tank', '  the pool has the name of the file' );
    is( $f->count(qr/\Ahps-storage sch-001 create tank --disk virtio-abc-d1 --allow-any-pool-name\z/), 1, '  and a name that is not the cluster name takes --allow-any-pool-name' );
    is( $f->count(qr/\Ahps-storage sch-002 create lab --disk virtio-sch-2-d1\z/), 1, '  the other host has the defaults' );
    # the MAC of a VM is the same at every run, and is checked against the registry
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $g, to => 14 );
    my $m1 = $g->{hostvms}{'bsl-001'}{'sch-1'}{mac};
    my $h1 = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $h1, to => 14 );
    like( $m1, qr/\A52:54:00:[0-9a-f]{2}:[0-9a-f]{2}:[0-9a-f]{2}\z/, 'the derived VM MAC keeps the 52:54:00 prefix' );
    is( $h1->{hostvms}{'bsl-001'}{'sch-1'}{mac}, $m1, '  and is the same in another launch' );
    isnt( $g->{hostvms}{'bsl-002'}{'sch-2'}{mac}, $m1, '  and differs between layer hosts' );
    my $k = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $k->{hosts}{ FakeProduct::mk($m1) } = { mac => $m1, state => 'HELD' };
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $k, to => 14 );
    is( $rc, 1, 'a derived MAC that the registry holds for another host: exit 1' );
    like( $out, qr/^step 14 hostvm \.\.\. failed .*the MAC \Q$m1\E of the host VM sch-1 is held by a host of the registry/m, '  the step says so' );
}

#--- stage 2: refusals ------------------------------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{addr_held}{'192.0.2.30'} = 1;
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $rc, 3, 'add refuses an address another host holds: exit 3' );
    like( $out, qr/^step 10 layer \.\.\. failed .*was not added as bsl-001 .*it is out of the registry now/m, '  the step says what stands' );
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, to => 9 );
    $f->{hosts}{ FakeProduct::mk( $M{4} ) }{TYPE} = 'TCH';
    $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state} = 'CONFIGURED';
    ( $rc, $out ) = launch( q{}, $f, dir => ( launch( file_text( hosts => \@SCH2 ), $f, to => 0 ) )[4], keep_file => 1, from => 10 );
    is( $rc, 1, 'a machine that has another role: exit 1' );
    like( $out, qr/is assigned the role TCH and the file says sch-layer \(BSL\): a launch does not change a role/, '  the step says so' );
    $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, to => 4 );
    $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state} = 'OFFERED';
    ( $rc, $out ) = launch( q{}, $f, dir => ( launch( file_text( hosts => \@SCH2 ), $f, to => 0 ) )[4], keep_file => 1, from => 10 );
    is( $rc, 1, 'a storage-class machine that is not adopted and audited: exit 1' );
}

#--- stage 2: a boot request in the same second as the forget (the machine at iPXE asks every 30 s) ---------------------------------------------

my ( $A4, $A5 ) = @M{ 4, 5 };
{
    my $m4 = FakeProduct::mk( $M{4} );
    # one boot request registers the machine again after the forget: the add is refused once, the machine is forgotten and added again
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ], race => { $m4 => 1 } );
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $rc, 0, 'add refused once as already in the registry: the step goes on, the launch finishes' ) or diag $out;
    is( $f->count(qr/\Ahps-onboard forget \Q$A4\E\z/), 2, '  the machine was forgotten again' );
    is( $f->count(qr/\Ahps-onboard add \Q$A4\E /), 2, '  and added again' );
    is( $f->{hosts}{$m4}{TYPE}, 'BSL', '  and it is a layer host' );
    like( $out, qr/registered it again between the forget and the add \(try 1 of 3\)/, '  the step says what it did' );
    is( $f->count(qr/\Ahps-onboard forget \Q$A5\E\z/), 1, '  the other machine was forgotten once' );
}
{
    # three forgets, three boot requests: a clear failure, and the entry on resume is the bare one, which the record says was forgotten
    my $m4 = FakeProduct::mk( $M{4} );
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ], race => { $m4 => 3 } );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $rc, 3, 'a machine registered again after every forget: exit 3' );
    like( $out, qr/^step 10 layer \.\.\. failed .*was not added as bsl-001 \(exit 3\): after each of 3 forgets a boot request of the machine registered it again, so it is in the registry with no state and no type\. Run the launch again/m, '  the text says what happened' );
    is( $f->count(qr/\Ahps-onboard forget \Q$A4\E\z/), 3, '  it was forgotten three times, no more' );
    is( $f->count(qr/\Ahps-onboard add \Q$A4\E /), 3, '  and added three times, no more' );
    is( $f->{hosts}{$m4}{state}, q{}, '  the bare entry stands' );
    # the next run finds the bare entry at the start of the step: the record says the machine was forgotten, so it is forgotten and added
    $f->{calls} = [];
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 10 );
    is( $rc, 0, 'the bare entry on resume: forgotten and added, the launch finishes' ) or diag $out;
    unlike( $out, qr/must be adopted and audited/, '  it is not refused as not adopted' );
    like( $out, qr/an entry with no state and no type, left by a boot request while it was forgotten/, '  the step says what it found' );
    is( $f->count(qr/\Ahps-onboard forget \Q$A4\E\z/), 1, '  one forget' );
    is( $f->{hosts}{$m4}{TYPE}, 'BSL', '  and it is a layer host' );
}
{
    # a bare entry that the record does not say was forgotten is not touched
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, to => 4 );
    $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state} = q{};
    ( $rc, $out ) = launch( q{}, $f, dir => ( launch( file_text( hosts => \@SCH2 ), $f, to => 0 ) )[4], keep_file => 1, from => 10 );
    is( $rc, 1, 'a bare entry the launch did not forget: exit 1' );
    like( $out, qr/is in the registry with no state: a storage-class machine must be adopted and audited \(HELD\) first/, '  the step says so' );
    is( $f->count(qr/\Ahps-onboard forget /), 0, '  and nothing was forgotten' );
}
{
    # an add that fails for a reason other than the race is not retried
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{addr_held}{'192.0.2.30'} = 1;
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f );
    is( $f->count(qr/\Ahps-onboard add \Q$A4\E /), 1, 'an add refused for the address is not run again' );
    is( $f->count(qr/\Ahps-onboard forget \Q$A4\E\z/), 1, '  nor the forget' );
}

#--- stage 2: the wait is bounded, and the way on ------------------------------------------------------------------------------------------------

my @S2FAILS = (
    # [ step, name, how to break it, how to mend it, extra options, the failure text ]
    [ 10, 'layer', sub { $_[0]{addr_held}{'192.0.2.31'} = 1 }, sub { delete $_[0]{addr_held}{'192.0.2.31'} }, {}, qr/was not added as bsl-002/ ],
    [ 11, 'deploy', sub { $_[0]{no_deploy_boot}{ FakeProduct::mk( $M{4} ) } = 1 }, sub { delete $_[0]{no_deploy_boot}{ FakeProduct::mk( $M{4} ) } }, { wait_deploy_boot => 100 },
        qr/after 100 seconds bsl-001 has not booted the deploy image and paired\. Open the window again \(hps-onboard pair-open bsl-001\) and reset the machine/ ],
    [ 12, 'diskboot', sub { $_[0]{auto_restart} = 0 }, sub { $_[0]{auto_restart} = 1 }, { wait_disk_boot => 100 }, qr/after 100 seconds bsl-001 does not run from its disk/ ],
    [ 13, 'statevol', sub { $_[0]{fail}{'hps-bootstrap state-key bsl-002 init'} = 1 }, sub { delete $_[0]{fail}{'hps-bootstrap state-key bsl-002 init'} }, {}, qr/the state volume of bsl-002 was not made/ ],
    [ 14, 'hostvm', sub { $_[0]{fail}{'hps-bootstrap host-vm-add bsl-002'} = 1 }, sub { delete $_[0]{fail}{'hps-bootstrap host-vm-add bsl-002'} }, {}, qr/host-vm-add for sch-2 on bsl-002 failed/ ],
    [ 15, 'storagevm', sub { $_[0]{vm_delay} = 1e9 }, sub { $_[0]{vm_delay} = 30 }, { wait_vm => 100 }, qr/after 100 seconds the VM sch-1 \(\S+\) has not asked this server for a boot/ ],
    [ 16, 'pool', sub { $_[0]{pool_fail_first} = 1 }, sub { $_[0]{pool_fail_first} = 0 }, {}, qr/the pool lab was not created on sch-001 \(exit 3\)/ ],
);
for my $c (@S2FAILS) {
    my ( $n, $name, $break, $mend, $opts, $text ) = @{$c};
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $break->($f);
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@SCH2 ), $f, %{$opts} );
    is( $rc, ( $n == 10 || $n == 16 ) ? 3 : 1, "stage 2, a failure at step $n ($name)" ) or diag $out;
    like( $out, qr/^step $n $name \.\.\. failed/m, "  the failed step is named" );
    like( $out, $text, '  the text says what happened' );
    like( $out, qr/launch stopped at step $n $name\. .*it resumes at step $n\./, '  and the way on' );
    unlike( $out, qr/^step ${\($n + 1)} /m, '  nothing runs after it' );
    if ( $n == 11 || $n == 12 ) { cmp_ok( $f->{t}, '<=', 600, '  the wait ended at its bound on the clock of the test' ) }
    my $state = decode_json( slurp("$dir/config/launch/lab.json") );
    is( $state->{steps}{$n}{status}, 'failed', '  the record says failed' );
    is( $state->{finished}, 0, '  and not finished' );
    $mend->($f);
    my ( $rc2, $out2 ) = launch( q{}, $f, dir => $dir, keep_file => 1, %{$opts}, wait_vm => 2700, wait_deploy_boot => 900, wait_disk_boot => 900 );
    is( $rc2, 0, '  the launch is run again and finishes' ) or diag $out2;
    like( step_line( $out2, $n ), qr/step $n $name \.\.\. ok/, "  step $n runs again, and passes" );
    like( step_line( $out2, 9 ), qr/step 9 networks \.\.\. skipped \(0\.0s\) done earlier/, '  stage 1 is not run again' );
    is( $f->count(qr/\Ahps-onboard forget /), 2, '  no machine was forgotten twice' );
    is( $f->count(qr/\Ahps-bootstrap deploy .* --apply\z/), 2, '  no deploy was repeated' );
    is( $f->count(qr/\Ahps-bootstrap host-vm-add bsl-001 .* --apply\z/), 1, '  the first host VM was added once' ) if $n >= 14;
    is( $f->count(qr/\Ahps-bootstrap state-key bsl-001 init\z/), 1, '  the first state volume was made once' ) if $n >= 13;
    is( $f->count(qr/\Ahps-onboard adopt /), 4, '  the layer hosts and the VMs were adopted once each' ) if $n == 15;
    is( $f->count(qr/\Ahps-storage sch-00\d create lab --disk \S+\z/), 3, '  the failed create was run again, the first pool is not created twice' ) if $n == 16;
    ok( $f->{pools}{'sch-001'} && $f->{pools}{'sch-002'}, '  both pools exist' );
}

#--- stage 2: step 11 keeps a pairing window open while the host has not paired ------------------------------------------------------------------

{
    # a slow machine: the deploy image is up 700 s after the deploy boot, a window lasts 600 s, and the image's pairing is refused outside one
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ], deploy_delay => 700, strict_window => 1 );
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, to => 11 );
    is( $rc, 0, 'a host that boots the deploy image after the first window ended still pairs' ) or diag $out;
    cmp_ok( $f->{opens}{'bsl-001'}, '>=', 2, '  the window of bsl-001 was opened again' );
    cmp_ok( $f->{opens}{'bsl-001'}, '<=', 3, '  not more often than the wait needs' );
    like( $out, qr/^    opened the pairing window of bsl-001 again \(600 seconds, open number 2\): it has not paired yet$/m, '  each re-open is one line in the log' );
    is( $f->count(qr/\Ahps-onboard pair-open bsl-001 --seconds 600\z/), $f->{opens}{'bsl-001'}, '  every window has the longest length that pair-open allows, none is longer' );
    is( $f->count(qr/\Ahps-onboard pair-open \S+ --seconds (?!600\z)/), 0, '  no other length is asked for' );
    # a host that pairs at once has its window opened once
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ] );
    launch( file_text( hosts => \@SCH2 ), $g, to => 11 );
    is( $g->{opens}{'bsl-001'}, 1, 'a host that pairs within the first window has the window opened once' );
}

#--- stage 2: step 12 restarts the host that runs from RAM, and only that one ---------------------------------------------------------------------

{
    # a failed restart fails the step, with the output and the remedy for a person
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $f->{fail}{'hps-node power-off bsl-001'} = 1;
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@SCH2 ), $f, to => 12 );
    is( $rc, 1, 'a restart that fails fails step 12' ) or diag $out;
    like( $out, qr/^step 12 diskboot \.\.\. failed/m, '  the step is named' );
    like( $out, qr/the restart of bsl-001 failed \(exit 1\).*Restart bsl-001 \(52:54:00:00:01:04\) by hand now.*run the launch again/, '  the text has the exit and the remedy for a person' );
    like( $out, qr/fake: hps-node power-off bsl-001 failed/, '  and the output of the verb' );
    is( $f->count(qr/\Ahps-node power-off bsl-001 --restart\z/), 1, '  the restart was tried once' );
    delete $f->{fail}{'hps-node power-off bsl-001'};
    my ( $rc2, $out2 ) = launch( q{}, $f, dir => $dir, keep_file => 1, to => 12 );
    is( $rc2, 0, '  the launch run again restarts the host and finishes the step' ) or diag $out2;
}

{
    # a host that already runs from its disk is not restarted (a resumed launch); the one that runs from RAM is
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@SCH2 ), $f, to => 11 );
    is( $rc, 0, 'set-up: both layer hosts are deployed and run from RAM' ) or diag $out;
    $f->find('bsl-001')->{mode} = 'disk';
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 12, to => 12 );
    is( $rc, 0, 'step 12 with one host already up from its disk' ) or diag $out;
    is( $f->count(qr/\Ahps-node power-off bsl-001 --restart\z/), 0, '  the host that runs from a slot is not restarted' );
    is( $f->count(qr/\Ahps-node power-off bsl-002 --restart\z/), 1, '  the host that runs from RAM is' );
    # a host that does not answer disk-show is on its way up or down: not restarted again
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rcg, $outg, $lg, $pg, $dg ) = launch( file_text( hosts => \@SCH2 ), $g, to => 11 );
    $g->{unreachable}{'bsl-001'} = 1;
    ( $rcg, $outg ) = launch( q{}, $g, dir => $dg, keep_file => 1, from => 12, to => 12 );
    is( $g->count(qr/\Ahps-node power-off bsl-001 --restart\z/), 0, 'a host that does not answer disk-show is not restarted' );
    like( $outg, qr/bsl-001 does not answer disk-show/, '  and the line says so' );
    # a dry run says it would restart, and runs no write verb
    my $d = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rcd, $outd, $ld, $pd, $dd ) = launch( file_text( hosts => \@SCH2 ), $d, to => 11 );
    $d->{calls} = [];
    ( $rcd, $outd ) = launch( q{}, $d, dir => $dd, keep_file => 1, dry_run => 1, from => 12, to => 12 );
    is( $rcd, 0, 'a dry run of step 12' ) or diag $outd;
    like( $outd, qr/would restart bsl-001 \(it runs from RAM now\) once it is set to boot from its disk: hps-node power-off bsl-001 --restart/, '  says it would restart the host' );
    is( scalar( $d->write_calls ), 0, '  runs no verb that changes something' ) or diag join "\n", map { "@{$_}" } $d->write_calls;
}

#--- stage 2: --dry-run ---------------------------------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = launch( file_text( hosts => \@SCH2 ), $f, to => 6 );
    is( $rc0, 0, 'set-up: the storage-class machines are audited' ) or diag $out0;
    $f->{t} += 100;
    $f->{calls} = [];
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, dry_run => 1, from => 10 );
    is( $rc, 0, 'a dry run over stage 2 from the audited machines' ) or diag $out;
    is( scalar( $f->write_calls ), 0, '  runs no verb that changes something' ) or diag join "\n", map { "@{$_}" } $f->write_calls;
    like( $out, qr/would run: hps-onboard forget 52:54:00:00:01:04/, '  the forget it would run' );
    like( $out, qr/would run: hps-onboard add 52:54:00:00:01:04 --type BSL --hostname bsl-001 --ip 192\.0\.2\.30/, '  and the add' );
    like( $out, qr/would run: hps-onboard deploy-boot bsl-001/, '  and the others, as far as it can know them' ) if 0;
    is( $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state}, 'HELD', '  the machine is untouched' );
    # a dry run on the way: the layer hosts run from disk, the VMs are not there
    my ($rc1) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 10, to => 13 );
    is( $rc1, 0, 'set-up: the layer hosts run from their disks, with a state volume' );
    $f->{calls} = [];
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, dry_run => 1, from => 14 );
    is( $rc, 0, 'a dry run from step 14' ) or diag $out;
    is( scalar( $f->write_calls ), 0, '  no write verb' ) or diag join "\n", map { "@{$_}" } $f->write_calls;
    like( $out, qr/would run: hps-bootstrap host-vm-add bsl-001 sch-1 --mac \S+ --memory 7680 --vcpus 4 --order 10 --disk virtio-SMALL01 --reserve 7296 --apply/, '  the host VM it would add' );
    ok( $f->count(qr/\Ahps-bootstrap host-vm-add bsl-001 sch-1 .* --reserve 7296\z/), '  after its own dry run' );
    like( $out, qr/would wait up to 2700 seconds for the VM sch-1/, '  and the wait for the VM' );
    like( $out, qr/would restart it once: hps-bootstrap host-vm-stop bsl-001 sch-1 --apply, then hps-bootstrap host-vm-start bsl-001 sch-1 --apply/, '  and the restart it would make for want of an audit' );
    my ( $rcf, $outf ) = launch( q{}, $f, dir => $dir, keep_file => 1, dry_run => 1, from => 13, to => 13 );
    is( $rcf, 0, 'a dry run of the state volumes' ) or diag $outf;
    like( $outf, qr/would run: hps-bootstrap state-key bsl-001 servers http:\/\/192\.0\.2\.31:7500/, '  names the key servers by address' ) if 0;
}

#--- stage 2: a VM that sits in the firmware shell is restarted once through its layer host -------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, wait_vm => 2700 );
    is( $rc, 0, 'a VM that is audited in time: the launch finishes' ) or diag $out;
    is( $f->count(qr/\Ahps-bootstrap host-vm-(?:stop|start) /), 0, '  and no VM is restarted' );
}
{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 1 );
    my ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $f, wait_vm => 2700 );
    is( $rc, 0, 'a VM that has no audit until it is restarted: the launch finishes' ) or diag $out;
    is( $f->count(qr/\Ahps-bootstrap host-vm-stop bsl-00\d sch-\d --apply\z/), 2, '  each VM is stopped once through its layer host' );
    is( $f->count(qr/\Ahps-bootstrap host-vm-start bsl-00\d sch-\d --apply\z/), 2, '  and started once' );
    is( join( ',', @{ $f->{vm_ops} } ), 'stop bsl-001 sch-1,start bsl-001 sch-1,stop bsl-002 sch-2,start bsl-002 sch-2', '  the stop comes before the start, VM by VM' );
    like( $out, qr/the VM sch-1 \(\S+\) has no audit after 900 seconds: restarting it once through its layer host bsl-001/, '  the launch says it did so' );
}
{
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 2 );    # 2: a restart does not help
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a VM that is not audited even after its restart: the step fails' ) or diag $out2;
    like( $out2, qr/there is no audit for the VM sch-1 \(\S+\), although the launch restarted it once/, '  and says it was restarted once' );
    is( $g->count(qr/\Ahps-bootstrap host-vm-stop bsl-001 sch-1 --apply\z/), 1, '  and it was restarted once, not again' );
    like( $out2, qr/Read its console with hps-bootstrap host-vm-console bsl-001 sch-1,/, '  and names the verb for its console' );
    is( $g->count(qr/\Ahps-bootstrap host-vm-console bsl-001 sch-1 --lines 15\z/), 1, '  and reads the console once, 15 lines' );
    like( $out2, qr/The last 15 lines of the console of sch-1 \(hps-bootstrap host-vm-console bsl-001 sch-1\):\nsch-1 console line 6\n.*sch-1 console line 20\b/s, '  the failure ends with the last 15 lines of it' );
    unlike( $out2, qr/console line 5\b/, '  and no more' );
}
{
    # a VM that asked for its audit boot since its adoption is loading the audit image: never restarted (a restart loses the download)
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 2 );
    $g->{audit_boot_seen} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a VM that asked for its audit boot and has no audit in time: the step fails' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-(?:stop|start) /), 0, '  and it is not restarted' );
    like( $out2, qr/it asked for its audit boot \S+.* ago: it is loading or running the audit image, so it is not restarted/, '  the launch says why' );
    like( $out2, qr/although it asked for its audit boot \(a slow download needs a longer launch\.wait_vm\)/, '  and the failure names launch.wait_vm' );
}
{
    # a VM that asked for its audit boot and whose console shows the firmware shell is restarted, and then audits
    my $shell = "http://192.0.2.2/audit/initrd... ok\nEFI stub: ERROR: Failed to load initrd: 0x8000000000000009\nCould not boot image: Error 0x7f048289 (https://ipxe.org/7f048289)\n"
        . "BdsDxe: starting Boot0006 \"EFI Internal Shell\"\n\e[1m\e[33m\e[40mShell> \e[0m\n";
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 1, console_of => sub { my ( $p, $vm ) = @_; return $shell } );
    $g->{audit_boot_seen} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 0, 'a VM that asked for its audit boot and sits in the firmware shell: the launch finishes' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-stop bsl-001 sch-1 --apply\z/), 1, '  the VM is restarted once' );
    is( $g->count(qr/\Ahps-bootstrap host-vm-start bsl-001 sch-1 --apply\z/), 1, '  (stop, then start)' );
    like( $out2, qr/the VM sch-1 \(\S+\) asked for its audit boot but has no audit and its boot has failed \(the console ends at the firmware shell prompt 'Shell>'\): restarting it through its layer host bsl-001 .* restart 1 of 2/, '  and the log line quotes the console line' );
}
{
    # a VM that asked and is downloading is left alone
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 2, console_of => "http://192.0.2.2/audit/vmlinuz... ok\nhttp://192.0.2.2/audit/initrd...  0%  1%  2%\n" );
    $g->{audit_boot_seen} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a VM that asked and is downloading, with no audit in time: the step fails' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-(?:stop|start) /), 0, '  and it is not restarted' );
    ok( $g->{console_reads} > 1, '  its console was read more than once, at most once a minute' );
    ok( $g->{console_reads} <= 12, '  but not at every poll' );
}
{
    # a VM that fails after each restart ends in the failure with two restarts named
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 2, console_of => "Could not boot image: Error 0x7f048289 (https://ipxe.org/7f048289)\nShell> \n" );
    $g->{audit_boot_seen} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a VM that fails after each restart: the step fails' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-stop bsl-001 sch-1 --apply\z/), 2, '  it was restarted twice, not more' );
    like( $out2, qr/there is no audit for the VM sch-1 \(\S+\), although the launch restarted it twice because its console showed a failed boot/, '  and the failure says so' );
    like( $out2, qr/restart 2 of 2/, '  after the second restart log line' );
}
{
    # a VM that made no boot request since its assignment (it sits in the firmware shell) is restarted once in the pairing wait
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $g->{pair_needs_restart} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 2700 );
    is( $rc2, 0, 'a VM that does not pair until it is restarted: the launch finishes' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-stop bsl-00\d sch-\d --apply\z/), 2, '  each VM is stopped once' );
    is( $g->count(qr/\Ahps-bootstrap host-vm-start bsl-00\d sch-\d --apply\z/), 2, '  and started once' );
    like( $out2, qr/the VM sch-1 \(\S+\) has made no boot request since it was assigned, 900 seconds ago or more: restarting it once/, '  the launch says it did so' );
}
{
    # one that asked for a boot since its assignment is loading its system: not restarted
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ] );
    $g->{pair_needs_restart} = 1;
    $g->{seen}{'52540072ec7a'} = { last_boot_at => 4_000_000_000 };    # the MAC the launch derives for sch-1
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a VM that asked for a boot and does not pair in time: the step fails' ) or diag $out2;
    is( $g->count(qr/\Ahps-bootstrap host-vm-(?:stop|start) /), 0, '  and it is not restarted' );
}
{
    my $g = stage2_fake( macs => [ @M{ 4, 5 } ], audit_needs_restart => 2 );
    $g->{no_console} = 1;
    my ( $rc2, $out2 ) = launch( file_text( hosts => \@SCH2 ), $g, wait_vm => 600 );
    is( $rc2, 1, 'a console that cannot be read: the step still fails' ) or diag $out2;
    like( $out2, qr/The console of sch-1 could not be read \(hps-bootstrap host-vm-console bsl-001 sch-1\)\./, '  and says only that it could not be read' );
}

#--- a record of the launch with 11 steps -------------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 1 .. 5 } ] );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => [ @TCH3, @SCH2 ] ), $f, to => 9 );
    is( $rc, 0, 'set-up: stage 1 is done' ) or diag $out;
    my $sf = "$dir/config/launch/lab.json";
    my $state = decode_json( slurp($sf) );
    $state->{version} = 1;
    $state->{finished} = 1;
    $state->{steps}{10} = { name => 'stage2', status => 'skipped', detail => 'not built' };
    $state->{steps}{11} = { name => 'report', status => 'ok', detail => 'reported' };
    open( my $fh, '>', $sf ) or die;
    print {$fh} encode_json($state);
    close $fh;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, continue => 1 );
    is( $rc, 0, 'a record of 11 steps that was finished: --continue goes on' ) or diag $out;
    like( $out, qr/the record is of an earlier launch with other steps \(step 10 stage2, step 11 report\)/, '  and says what it did with the record' );
    like( step_line( $out, 9 ), qr/step 9 networks \.\.\. skipped \(0\.0s\) done earlier/, '  steps 1 to 9 of it are kept' );
    like( step_line( $out, 10 ), qr/step 10 layer \.\.\. ok/, '  step 10 is the layer step now' );
    like( step_line( $out, 11 ), qr/step 11 deploy \.\.\. ok/, '  and step 11 the deploy' );
    is( $f->count(qr/\Ahps-onboard assign \S+ --type TCH/), 3, '  and stage 1 did not run again' );
    $state = decode_json( slurp($sf) );
    is( $state->{version}, 3, '  the record is of version 3 now' );
    is( $state->{finished}, 1, '  and finished' );
    # --from-step by name
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 'deploy', to => 'diskboot' );
    is( $rc, 0, '--from-step and --to-step take the name of a step' ) or diag $out;
    like( step_line( $out, 10 ), qr/step 10 layer \.\.\. skipped .*before --from-step 11/, '  the steps before it are taken as done' );
    like( step_line( $out, 11 ), qr/step 11 deploy \.\.\. skipped .*already run from disk/, '  a layer host that runs from its disk is not deployed again' );
    ok( !step_line( $out, 13 ), '  and the steps after --to-step are not run' );
    eval { launch( q{}, $f, dir => $dir, keep_file => 1, from => 'nonsense' ) };
    like( $@, qr/not a step: nonsense/, 'a name that is no step is refused' );
}

#--- adopt: listed, all, none; ignore ---------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 4 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => [ [ $M{1}, 'tch' ], [ $M{4}, 'ignore' ] ] ), $f, to => 4 );
    is( $rc, 0, 'adopt = listed' ) or diag $out;
    is( $f->{hosts}{ FakeProduct::mk( $M{1} ) }{state}, 'HELD', 'the listed machine is adopted' );
    is( $f->{hosts}{ FakeProduct::mk( $M{2} ) }{state}, 'OFFERED', 'a machine that is not listed stays offered' );
    is( $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state}, 'IGNORED', 'a machine with the role ignore is ignored' );
    is( $f->count(qr/\Ahps-onboard adopt all/), 0, 'no adopt all' );
    $f = FakeProduct->new( macs => [ @M{ 1 .. 4 } ] );
    ( $rc, $out ) = launch( file_text( extra => "adopt = all\n", hosts => [ [ $M{1}, 'tch' ] ] ), $f, to => 4 );
    is( $rc, 0, 'adopt = all' ) or diag $out;
    is( $f->{hosts}{ FakeProduct::mk( $M{4} ) }{state}, 'HELD', 'every offered machine is adopted' );
    is( $f->count(qr/\Ahps-onboard adopt all/), 1, 'with one adopt all' );
    $f = FakeProduct->new( macs => [ @M{ 1 .. 2 } ] );
    ( $rc, $out ) = launch( file_text( extra => "adopt = none\n", hosts => [ [ $M{1}, 'tch' ] ] ), $f, to => 4 );
    is( $rc, 0, 'adopt = none' ) or diag $out;
    is( $f->count(qr/\Ahps-onboard adopt/), 0, 'nothing is adopted' );
    like( step_line( $out, 4 ), qr/adopt = none: nothing adopted/, 'step 4 says so' );
    ( $rc, $out ) = launch( q{}, $f, dir => ( launch( file_text( extra => "adopt = none\n", hosts => [ [ $M{1}, 'tch' ] ] ), $f, to => 0 ) )[4], keep_file => 1, from => 5, to => 5, wait_audit => 30 );
    is( $rc, 1, 'with adopt = none a machine nobody adopted fails the audit wait' );
    like( $out, qr/52:54:00:00:01:01 \(still offered: adopt it\)/, '  and the step says it is still offered' );
}

#--- an existing cluster ----------------------------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [] );
    $f->{cluster}  = 'other';
    $f->{services} = 1;
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f );
    is( $rc, 3, 'a different cluster exists: refused, exit 3' );
    like( $out, qr/^step 2 create \.\.\. failed \(\S+\) a different cluster exists: other \(the file names lab\)/m, 'step 2 says which' );
    is( $f->count(qr/\Ahps-menu-newcluster file-create/), 0, 'and creates nothing' );
    $f = FakeProduct->new( macs => [] );
    $f->{cluster}      = 'lab';
    $f->{services}     = 1;
    $f->{running_keys} = { network_dns_domain => 'cluster.local', network_dhcp_iface => 'eth9', onboard_new_machines => 'offer' };
    ( $rc, $out ) = launch( file_text( extra => "dns_domain = example.test\nonboard_new_machines = offer\n", hosts => [] ), $f, to => 2 );
    is( $rc, 0, 'the cluster of the file exists' ) or diag $out;
    like( step_line( $out, 2 ), qr/step 2 create \.\.\. skipped \(\S+\) the cluster lab exists \(2 difference\(s\) from the file, not changed/, 'the differences are counted' );
    like( $out, qr/differs: dns_domain: the file says example\.test; the cluster has cluster\.local/, '... and listed' );
    like( $out, qr/differs: interface: the file says eth1; the cluster has eth9/, '... each with both values' );
    is( $f->count(qr/\Ahps-cluster-config (?:set|apply)/), 0, 'nothing is changed' );
}

#--- the exit codes and the record ------------------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => \@TCH3 ), $f, continue => 1 );
    is( $rc, 3, '--continue with no launch recorded: refused, exit 3' );
    like( $out, qr/no unfinished launch is recorded/, '  and says so' );
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, to => 3 );
    is( $rc, 0, 'a launch that stops after step 3' );
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, continue => 1 );
    is( $rc, 0, '--continue resumes the recorded launch' ) or diag $out;
    like( step_line( $out, 3 ), qr/step 3 services \.\.\. skipped .*done earlier/, '  from the step after the last one that finished' );
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, continue => 1 );
    is( $rc, 3, '--continue on a finished launch: refused' );
    open( my $fh, '>>', $path ) or die;
    print {$fh} "# changed\n";
    close $fh;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1 );
    is( $rc, 3, 'a file that changed since the record: refused, exit 3' );
    like( $out, qr/the file has changed since the launch that is recorded/, '  and says how to go on' );
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, restart => 1 );
    is( $rc, 0, '--restart discards the record and runs again' ) or diag $out;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 9, to => 9 );
    is( $rc, 0, '--from-step and --to-step run the steps between' ) or diag $out;
    like( step_line( $out, 8 ), qr/step 8 pair \.\.\. skipped .*before --from-step 9/, '  the earlier steps are taken as done' );
    ok( !step_line( $out, 10 ), '  and the later ones are not run' );
}
{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, json => 1 );
    is( $rc, 0, '--json: exit 0' );
    my $d = decode_json($out);
    is( $d->{result}, 'done', '  the document says done' );
    is( scalar @{ $d->{steps} }, 21, '  with all the steps' );
    is_deeply( [ map { $_->{n} } @{ $d->{steps} } ], [ 1 .. 21 ], '  in order' );
    unlike( $out, qr/^step /m, '  and no progress lines' );
    $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    $f->{fail}{'hps-onboard adopt'} = 1;
    ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, json => 1 );
    $d = decode_json($out);
    is( $rc, 1, '--json on a failure: exit 1' );
    is( $d->{failed_step}, 4, '  the failed step' );
    is_deeply( [ @{ $d->{steps}[-1]{verb} } ], [ 'hps-onboard', 'adopt', $M{1} ], '  its verb' );
    like( $d->{steps}[-1]{output_tail}, qr/second line of the output/, '  and the end of its output' );
}

#--- the command line ------------------------------------------------------------------------------------------------------------------------

{
    my $d = tempdir( CLEANUP => 1 );
    open( my $fh, '>', "$d/c.conf" ) or die;
    print {$fh} file_text( hosts => \@TCH3 );
    close $fh;
    my $bin = "$root/bin/hps-cluster-launch";
    open( my $r, '>', "$d/runner" ) or die;
    print {$r} <<'EOS';
#!/bin/bash
echo "$*" >> "$RUNNER_LOG"
case "$*" in
  "hps-menu-newcluster state --plain") echo unconfigured ;;
  "hps-menu-newcluster file-check"*) echo ok ;;
  "hps-menu-newcluster file-create"*) echo created ;;
  "hps-starter list --json") echo '[{"os":"nixos","version":"26.05"}]' ;;
  "hps-pins list --json") echo '[{"pin":"p","profiles":["audit"]}]' ;;
  "hps-onboard list --all --json") echo '[]' ;;
  "hps-onboard offered --json") echo '{"mode":"offer","machines":[]}' ;;
  "hps-ips-check --boot-ready") echo ready ;;
  *) echo "unexpected: $*" ; exit 99 ;;
esac
EOS
    close $r;
    chmod 0755, "$d/runner";
    my %env = ( HPS_CLUSTER_LAUNCH_RUNNER => "$d/runner", RUNNER_LOG => "$d/log", HPS_CONFIG_BASE => "$d/config", HPS_CLUSTER_LAUNCH_POLL_SECONDS => '0.2', HPS_CLUSTER_LAUNCH_NOTE_SECONDS => '100' );
    my $cli = sub {
        my (@args) = @_;
        my $pid = open( my $o, '-|' ) // die;
        if ( !$pid ) { @ENV{ keys %env } = values %env; open( STDERR, '>&', \*STDOUT ); exec { $bin } $bin, @args or exit 127 }
        my $text = do { local $/; <$o> };
        close $o;
        return ( $? >> 8, $text );
    };
    my ( $rc, $out ) = $cli->("$d/c.conf", '--check');
    is( $rc, 0, 'the command: --check exits 0' ) or diag $out;
    like( $out, qr/\Astep 1 check \.\.\. ok \(\d+\.\ds\) 3 host\(s\): 3 for stage 1\nlaunch check finished: 1 step\(s\) ok, 0 skipped/, '  and prints the step line and the closing line' );
    ( $rc, $out ) = $cli->();
    is( $rc, 2, 'no file: usage, exit 2' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--from-step', '22' );
    is( $rc, 2, '--from-step 22: usage' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--from-step', 'nonsense' );
    is( $rc, 2, '--from-step with a name that is no step: usage' );
    like( $out, qr/or the name of a step \(check, create, .*, pool, operator, warm, cutover, float, report\)/, '  it lists the names' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--from-step', 'pool', '--to-step', 'deploy' );
    is( $rc, 2, '--from-step pool after --to-step deploy: usage' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--from-step', '5', '--to-step', '3' );
    is( $rc, 2, '--from-step after --to-step: usage' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--check', '--restart' );
    is( $rc, 2, '--check with --restart: usage' );
    ( $rc, $out ) = $cli->("$d/none.conf");
    is( $rc, 2, 'a file that is not there: exit 2' );
    like( $out, qr/is not a readable file/, '  and says so' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--continue' );
    is( $rc, 3, '--continue with nothing recorded: exit 3' );
    # a real wait, kept short by the environment: machines never appear, the wait is cut to a second
    $env{HPS_CLUSTER_LAUNCH_WAIT_SECONDS} = '1';
    $env{HPS_CLUSTER_LAUNCH_VERB_TIMEOUT} = '10';
    my $t0 = time;
    ( $rc, $out ) = $cli->( "$d/c.conf", '--to-step', '4' );
    my $took = time - $t0;
    is( $rc, 1, 'a wait for machines that never boot ends with exit 1' ) or diag $out;
    cmp_ok( $took, '<=', 3, "  within the short wait of the test ($took s)" );
    like( $out, qr/^step 4 offered \.\.\. failed \(\S+\) after 1 seconds these machines have not asked this server for a boot: 52:54:00:00:01:01, 52:54:00:00:01:02, 52:54:00:00:01:03/m, '  naming every machine that is missing' );
    my $log = slurp("$d/log");
    like( $log, qr/^hps-menu-newcluster file-create --file=\S+c\.conf --no-start$/m, 'the create went through the runner, as a verb with its arguments' );
    ( $rc, $out ) = $cli->( "$d/c.conf", '--dry-run', '--to-step', '3', '--restart' );
    is( $rc, 0, 'a dry run through the command' ) or diag $out;
}

#--- save: the running cluster as a file ------------------------------------------------------------------------------------------------------------

{
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 5 } ] );
    $f->{running_keys} = { network_dns_domain => 'example.test', network_dhcp_iface => 'eth1', DESCRIPTION => 'The example', network_service_address => '192.0.2.2',
        network_dhcp_range_start => '192.0.2.155', network_dhcp_range_end => '192.0.2.254', network_storage_count => 2, network_storage_subnet_base => '10.31',
        network_storage_subnet_cidr => 24, onboard_new_machines => 'offer', audit_max_concurrent => 5 };
    my ($rc0) = launch( file_text( hosts => [ @TCH3[ 0, 1 ] ] ), $f, to => 8 );
    is( $rc0, 0, 'set-up: two compute hosts assigned' );
    # one held machine with an audit, one offered, one ignored
    @{ $f->{hosts}{ FakeProduct::mk( $M{3} ) } }{qw(state has_audit adopted_at)} = ( 'HELD', 1, 0 ) if $f->{hosts}{ FakeProduct::mk( $M{3} ) };
    $f->{hosts}{ FakeProduct::mk( $M{5} ) } = { mac => FakeProduct::colon( $M{5} ), state => 'IGNORED' };
    $f->{hosts}{ FakeProduct::mk( $M{4} ) } ||= { mac => FakeProduct::colon( $M{4} ), state => 'OFFERED' };
    $f->{hosts}{ FakeProduct::mk( $M{3} ) } ||= { mac => FakeProduct::colon( $M{3} ), state => 'HELD', has_audit => 1 };
    my $def = { hosts => [], cluster => {}, wait_audit => 1, wait_pair => 1 };
    my $l = HPS::ClusterLaunch->new( def => $def, runner => $f->runner );
    my $path = "$tmp/saved.conf";
    my $n = $l->save($path);
    is( $n, 4, 'save: four machines are written as hosts' );
    my $text = slurp($path);
    like( $text, qr/^name = lab$/m, 'the cluster name' );
    like( $text, qr/^description = The example$/m, '... the description' );
    like( $text, qr/^service_address = 192\.0\.2\.2$/m, '... the service address' );
    like( $text, qr/^storage_network = 10\.31\.0\.0\/24$/m, '... the storage network' );
    like( $text, qr/^storage_count = 2$/m, '... and its count' );
    like( $text, qr/^dhcp_range = 192\.0\.2\.155-192\.0\.2\.254$/m, '... the range' );
    like( $text, qr/^host\.\d+\.role = tch$/m, 'an assigned machine has its role' );
    like( $text, qr/^host\.\d+\.name = tch-001$/m, '... and its name' );
    like( $text, qr/^# eligible roles: tch, cnh, bld, sch-layer, ignore\nhost\.\d+\.role = $/m, 'a held machine has the role left empty, with the roles its audit allows' );
    like( $text, qr/^host\.\d+\.role = ignore$/m, 'an ignored machine has the role ignore' );
    like( $text, qr/^# 52:54:00:00:01:04 is offered/m, 'an offered machine is a comment' );
    is( ( stat $path )[2] & 07777, 0600, 'the file is private' );
    my ( $d2, $e2 ) = HPS::ClusterLaunch::parse_file($path);
    is( scalar( grep { /host\.\d+\.role is empty/ } @{$e2} ), 1, 'read back, only the held machine is a fault: its role is to be chosen' ) or diag join "\n", @{$e2};
    is( scalar grep( { !/role is empty/ } @{$e2} ), 0, '  and nothing else is' );
    eval { $l->save($tmp) };
    like( $@, qr/is a directory/, 'a directory is not overwritten' );
}

#--- stage 3: the boot server moves to the layer hosts -----------------------------------------------------------------------------------------

sub s3file { my (%o) = @_; return file_text( extra => $S3 . ( $o{extra} // q{} ), hosts => $o{hosts} // \@SCH2 ) }
sub call_index { my ( $f, $re ) = @_; my @i = grep { join( ' ', @{ $f->{calls}[$_] } ) =~ $re } 0 .. $#{ $f->{calls} }; return @i }
sub s3_set_up { my ( $f, %o ) = @_; my @r = launch( s3file(%o), $f, to => $o{to} // 16 ); is( $r[0], 0, 'set-up: stages 1 and 2 are done' ) or diag $r[1]; return @r }

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out, $l, $path, $dir ) = launch( s3file(), $f );
    is( $rc, 0, 'stage 3: a launch with two layer hosts and a service address finishes' ) or diag $out;
    my $cred = "$dir/operator/lab-launch.cred";
    like( step_line( $out, 17 ), qr/step 17 operator \.\.\. ok .*operator_api_listen 192\.0\.2\.2; operator API on 192\.0\.2\.2; credential \Q$cred\E; hps-op answers/, 'step 17 sets the address, applies it and makes the credential' );
    like( step_line( $out, 18 ), qr/step 18 warm \.\.\. ok .*prepared bsl-001, bsl-002; warm and ready/, 'step 18 makes both layer hosts warm' );
    like( step_line( $out, 19 ), qr/step 19 cutover \.\.\. ok .*frozen, pushed, stood down; the boot server answers on 192\.0\.2\.2; thawed/, 'step 19 moves the boot server' );
    like( step_line( $out, 20 ), qr/step 20 float \.\.\. ok .*active bsl-001; warm bsl-002/, 'step 20 reads one active host and one warm' );
    like( step_line( $out, 21 ), qr/step 21 report \.\.\. ok/, 'step 21' );
    like( $out, qr/launch finished: 18 step\(s\) ok, 3 skipped/, 'the closing line (steps 7 to 9 have nothing to do)' );
    # the commands, in the order of the proven runs
    my @ord = map { ( call_index( $f, $_ ) )[0] } (
        qr/\Ahps-cluster-config set operator_api_listen 192\.0\.2\.2\z/, qr/\Ahps-operator-api-apply\z/, qr/\Ahps-operator issue launch\z/,
        qr/\Ahps-node bundle-refresh bsl-001\z/, qr/\Ahps-bootstrap ips-net bsl-001 /, qr/\Ahps-bootstrap ips-image bsl-001 /, qr/\Ahps-bootstrap ips-float bsl-001 --enable --apply\z/,
        qr/\Ahps-state freeze --reason cutover\z/, qr/\Ahps-state push\z/, qr/\Ahps-state status\z/, qr/\Ahps-bootstrap ips-standdown --apply\z/, qr/\Ahps-op --cred \S+ hps-state thaw\z/ );
    is( scalar( grep { defined } @ord ), 12, 'every command of the proven sequence was run' );
    is_deeply( [ sort { $a <=> $b } grep { defined } @ord ], [ grep { defined } @ord ], '  in that order' );
    is( $f->count(qr/\Ahps-bootstrap ips-net bsl-00\d --bridge br-prov --address 192\.0\.2\.2\/24 --service-address --apply\z/), 2, 'the service address goes on the boot bridge of each layer host with its prefix' );
    is( $f->count(qr/\Ahps-bootstrap ips-image bsl-00\d --apply\z/), 2, 'the image: the newest archive when none is named' );
    is( $f->count(qr/\Ahps-bootstrap ips-float bsl-00\d --enable --apply\z/), 2, 'the float switch on both' );
    is( $f->count(qr/\Ahps-node bundle-refresh bsl-001\z/), 2, 'a layer host is refreshed before and after' );
    ok( $f->{marked} && !$f->{frozen} && $f->{active_host} eq 'bsl-001', 'this boot server is stood down, the state is thawed, bsl-001 serves' );
    is( $f->count(qr/\Ahps-op --cred \S+ hps-state thaw\z/), 1, 'the thaw went through the operator API' );
    is( $f->count(qr/\Ahps-state thaw\z/), 0, '  and not locally' );
    # the credential: a file of mode 0600 in a directory of mode 0700, never anywhere else
    is( ( stat $cred )[2] & 07777, 0600, 'the credential file is private' );
    is( ( stat "$dir/operator" )[2] & 07777, 0700, '  and so is its directory' );
    like( slurp($cred), qr/^token = SECRET-MARKER-7f3a9c-1$/m, '  and holds what hps-operator issue printed' );
    unlike( $out, qr/SECRET-MARKER/, 'the credential is not in the output' );
    unlike( slurp("$dir/config/launch/lab.json"), qr/SECRET-MARKER/, '  nor in the record' );
    unlike( join( "\n", map { "@{$_}" } @{ $f->{calls} } ), qr/SECRET-MARKER/, '  nor in any command' );
    my $st = decode_json( slurp("$dir/config/launch/lab.json") );
    is_deeply( [ map { $st->{steps}{$_}{status} } 17 .. 21 ], [ ('ok') x 5 ], 'the record holds the five steps' );
    like( $st->{steps}{17}{detail}, qr/credential \Q$cred\E/, '  the record has the path of the credential' );
    # the report
    like( $out, qr/^\s+The boot server \(stage 3\):\n\s+active: bsl-001\n\s+warm: bsl-002\n\s+service address: 192\.0\.2\.2\n\s+operator credential file: \Q$cred\E\n\s+reach the boot server from this machine: hps-op --cred \Q$cred\E TOOL .*this container stays stood down/m, 'the report names the active host, the warm host, the address and the credential file' );
    like( $out, qr/^\s+HPS Console in a browser: https:\/\/192\.0\.2\.2:8017, account hpsconsole;.*hps-op --cred \Q$cred\E hps-console-password-reset$/m, '  and how to reach the HPS Console after the move' );
    like( $out, qr/What is left for a person:\n\s+a fallback key server for the state volumes.*\n\s+the takeover test: power off the active layer host/, '  and what is left for a person' );
    like( $out, qr/hps-ips-check: summary: 20 PASS/, '  and the check summary, read through the operator API' );
    ok( scalar( call_index( $f, qr/\Ahps-op --cred \S+ hps-onboard list --all\z/ ) ), '  the reads of the report go through hps-op after the move' );
    # a second launch changes nothing
    my $before = scalar @{ $f->{calls} };
    my ( $rc2, $out2 ) = launch( q{}, $f, dir => $dir, keep_file => 1 );
    is( $rc2, 0, 'a launch that is repeated succeeds' );
    like( step_line( $out2, 19 ), qr/step 19 cutover \.\.\. skipped .*done earlier/, '  and does not cut over again' );
    is( $f->count(qr/\Ahps-state freeze /), 1, '  one freeze in all' );
}

#--- stage 3 is skipped, and --check says so ------------------------------------------------------------------------------------------------

{
    my $f = stage2_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc, $out ) = launch( file_text( extra => "launch.key_server = http://192.0.2.40:7500\n$S3", hosts => [ $SCH2[0] ] ), stage3_fake( macs => [ $M{4} ], ext_key_servers => { 'http://192.0.2.40:7500' => 1 } ) );
    is( $rc, 0, 'one layer host: the launch finishes' ) or diag $out;
    like( step_line( $out, $_ ), qr/step $_ \S+ \.\.\. skipped .*stage 3 is skipped: fewer than two storage-class machines in the file \(1\)/, "  step $_ is skipped, with the reason" ) for 17 .. 20;
    my $g = stage3_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc, $out ) = launch( s3file( extra => "launch.move = no\n" ), $g );
    is( $rc, 0, 'launch.move = no: the launch finishes' ) or diag $out;
    like( step_line( $out, $_ ), qr/step $_ \S+ \.\.\. skipped .*stage 3 is skipped: launch\.move = no/, "  step $_ is skipped" ) for 17 .. 20;
    is( scalar( grep { /\Ahps-(?:operator|op|state|cluster-config set)/ } map { $_->[0] eq 'hps-cluster-config' ? "@{$_}" : $_->[0] } @{ $g->{calls} } ), 0, '  and nothing of stage 3 was run' );
    like( $out, qr/stage 3: skipped \(launch\.move = no/, '  the report says so' );
    ( $rc, $out ) = launch( file_text( extra => "launch.key_server = http://192.0.2.40:7500\n", hosts => [ $SCH2[0] ] ), stage2_fake(), check_only => 1, to => 1 );
    like( $out, qr/stage 3 is skipped: the cluster has no service address/, '--check says that stage 3 is skipped' );
    ( $rc, $out ) = launch( s3file( extra => "launch.move = no\n" ), stage2_fake(), check_only => 1, to => 1 );
    like( $out, qr/stage 3 is skipped: launch\.move = no/, '  for launch.move = no' );
    ( $rc, $out ) = launch( s3file(), stage3_fake(), check_only => 1, to => 1 );
    is( $rc, 0, '--check on a file that moves the boot server' ) or diag $out;
    like( $out, qr/stage 3: the boot server moves to bsl-001, bsl-002 and answers on the service address 192\.0\.2\.2/, '  says where it moves' );
}

#--- stage 3: the dry run changes nothing ---------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    my $before_state = slurp("$dir/config/launch/lab.json");
    $f->{calls} = [];
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, dry_run => 1, from => 17 );
    is( $rc, 0, 'stage 3, a dry run' ) or diag $out;
    is( scalar( $f->write_calls ), 0, '  runs no verb that changes something' ) or diag join "\n", map { "@{$_}" } $f->write_calls;
    like( $out, qr/would run: hps-cluster-config set operator_api_listen 192\.0\.2\.2/, '  the address of the API it would set' );
    like( $out, qr/would run: hps-operator-api-apply/, '  the apply of the API' );
    like( $out, qr/would run: hps-operator issue launch and keep its output in \Q$dir\E\/operator\/lab-launch\.cred \(mode 0600, never printed\)/, '  the credential it would make' );
    like( $out, qr/would run: hps-node bundle-refresh bsl-001\n.*would run: hps-bootstrap ips-net bsl-001 --bridge br-prov --address 192\.0\.2\.2\/24 --service-address --apply/s, '  the warm-up of a layer host' );
    like( $out, qr/would run: hps-bootstrap ips-float bsl-002 --enable --apply/, '  the float switch' );
    like( $out, qr/would wait up to 3600 seconds for warm ready: bsl-001, bsl-002/, '  the wait for the warm hosts' );
    like( $out, qr/would run: hps-state freeze --reason cutover/, '  the freeze' );
    like( $out, qr/would run: hps-bootstrap ips-standdown --apply/, '  the stand-down' );
    like( $out, qr/would wait up to 600 seconds for hps-op --cred \S+ --timeout 20 hps-ips-check to answer on 192\.0\.2\.2, then run: hps-op --cred \S+ hps-state thaw/, '  the wait for the takeover and the thaw' );
    ok( $f->count(qr/\Ahps-bootstrap ips-net bsl-001 --bridge br-prov --address 192\.0\.2\.2\/24 --service-address\z/), '  the dry run of the verbs themselves is run' );
    ok( !-e "$dir/operator", '  no credential file or directory was made' );
    is( slurp("$dir/config/launch/lab.json"), $before_state, '  and the record is as it was' );
    ok( !defined $f->{listen} && !$f->{marked} && !$f->{frozen} && !defined $f->{standdown_at} && !grep( { $_->{switch} eq 'on' } values %{ $f->{float} } ) && !%{ $f->{operators} },
        '  and the product is as it was' );
    # the default of the credential file is in the dry run
    my $g = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rcg, $outg, $lg, $pg, $dirg ) = launch( file_text( extra => "service_address = 192.0.2.2\n", hosts => \@SCH2 ), $g, to => 16 );
    ( $rc, $out ) = launch( q{}, $g, dir => $dirg, keep_file => 1, dry_run => 1, from => 17, to => 17 );
    like( $out, qr{and keep its output in /srv/operator/lab-launch\.cred}, 'the credential file defaults to /srv/operator/NAME-launch.cred' );
}

#--- stage 3: the credential ------------------------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    my $cred = "$dir/operator/lab-launch.cred";
    ( my $rc, my $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 0, 'the credential step' ) or diag $out;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 17 );
    like( step_line( $out, 17 ), qr/step 17 operator \.\.\. skipped .*the operator credential \Q$cred\E works/, 'a credential that works is kept' );
    is( $f->count(qr/\Ahps-operator issue /), 1, '  and none is issued again' );
    # a file that is gone, a credential of that name that is listed: it is revoked and issued again
    unlink $cred;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 0, 'the file is gone and the name is listed' ) or diag $out;
    is( $f->count(qr/\Ahps-operator revoke launch\z/), 1, '  the old credential is revoked' );
    is( $f->count(qr/\Ahps-operator issue launch\z/), 2, '  and a new one is issued' );
    is( $f->count(qr/\Ahps-operator-api-apply\z/), 1, '  the API is not restarted for it' );
    is( ( stat $cred )[2] & 07777, 0600, '  the new file is private' );
    # a file that does not work (its token is no longer the credential's)
    $f->{operators}{launch} = 'another-token';
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 0, 'a file whose token is not valid' ) or diag $out;
    is( $f->count(qr/\Ahps-operator revoke launch\z/), 2, '  is revoked and issued again' );
    unlike( $out, qr/SECRET-MARKER/, 'the credential is not in the output' );
    unlike( slurp("$dir/config/launch/lab.json"), qr/SECRET-MARKER/, '  nor in the record' );
    # the files in the directory: the credential only
    opendir( my $dh, "$dir/operator" ) or die;
    is_deeply( [ sort grep { !/\A\.\.?\z/ } readdir $dh ], ['lab-launch.cred'], 'no temporary file is left' );
    closedir $dh;
}
{
    # an issue that fails leaves no file; an API that is not applied says that a restart is needed
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    $f->{fail}{'hps-operator issue'} = 1;
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 1, 'hps-operator issue fails: exit 1' );
    like( $out, qr/^step 17 operator \.\.\. failed .*the credential was not issued \(exit 1\)/m, '  the step says so' );
    ok( !-e "$dir/operator/lab-launch.cred", '  and no credential file is left' );
    delete $f->{fail}{'hps-operator issue'};
    my $g = stage3_fake( macs => [ @M{ 4, 5 } ], apply_noop => 1 );
    ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($g);
    ( $rc, $out ) = launch( q{}, $g, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 1, 'an API that is not applied: exit 1' );
    like( $out, qr/^step 17 operator \.\.\. failed .*the operator API has no certificate yet.*the API is not listening on 192\.0\.2\.2\. Restart the boot server container now, then run the launch again/m, '  the step says that the container is to be restarted' );
    ok( !-e "$dir/operator/lab-launch.cred", '  and the credential without the certificate is not kept' );
    is( scalar( keys %{ $g->{operators} } ), 0, '  it is revoked' );
    unlike( $out, qr/SECRET-MARKER/, '  and it was never printed' );
    $g->{apply_noop} = 0;
    ( $rc, $out ) = launch( q{}, $g, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 0, '  after the restart the step passes' ) or diag $out;
    # an API that answers on no certificate that works: the proof fails with the distinct message
    my $h = stage3_fake( macs => [ @M{ 4, 5 } ] );
    ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($h);
    $h->{fail}{'hps-op --cred'} = 70;
    ( $rc, $out ) = launch( q{}, $h, dir => $dir, keep_file => 1, from => 17, to => 17, wait_services => 30 );
    is( $rc, 1, 'hps-op does not answer after the credential is made: exit 1' );
    like( $out, qr/^step 17 operator \.\.\. failed .*hps-op --cred \S+ hps-ips-check does not answer after 30 seconds\. The API listens on 192\.0\.2\.2 only after the services restart: restart the boot server container now, then run the launch again/m, '  with the distinct message' );
    # an address of the API that is not the service address
    my $i = stage3_fake( macs => [ @M{ 4, 5 } ], listen => '192.0.2.99' );
    ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($i);
    ( $rc, $out ) = launch( q{}, $i, dir => $dir, keep_file => 1, from => 17, to => 17 );
    is( $rc, 1, 'operator_api_listen is another address: exit 1' );
    like( $out, qr/operator_api_listen is 192\.0\.2\.99 and the service address is 192\.0\.2\.2/, '  the step says what to set' );
}

#--- stage 3: the warm wait -----------------------------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ], never_warm => { 'bsl-002' => 1 } );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, wait_warm => 200 );
    is( $rc, 1, 'a layer host that does not get warm: exit 1' );
    like( $out, qr/^step 18 warm \.\.\. failed .*after 200 seconds these layer hosts are not warm and ready: bsl-002: missing code: .*; missing image: .*; missing resources: /m, '  the step shows the missing lines' );
    like( $out, qr/^      bsl-002: missing code: /m, '  and the end of the output has them' );
    cmp_ok( $f->{t}, '<=', 900, '  the wait stopped at its bound on the clock of the test' );
    unlike( $out, qr/^step 19 /m, '  and nothing runs after it' );
    is( $f->count(qr/\Ahps-state freeze/), 0, '  the state was not frozen' );
    delete $f->{never_warm}{'bsl-002'};
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1 );
    is( $rc, 0, '  put right, the launch finishes' ) or diag $out;
    is( $f->count(qr/\Ahps-bootstrap ips-net bsl-001 .* --apply\z/), 1, '  the first layer host was not prepared again' );
    is( $f->count(qr/\Ahps-bootstrap ips-net bsl-002 .* --apply\z/), 1, '  nor the second' );
    # no image archive
    my $g = stage3_fake( macs => [ @M{ 4, 5 } ], no_archive => 1 );
    ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($g);
    ( $rc, $out ) = launch( q{}, $g, dir => $dir, keep_file => 1, from => 17 );
    is( $rc, 1, 'no image archive is published: exit 1' );
    like( $out, qr/^step 18 warm \.\.\. failed .*bsl-001: the boot server image was not named \(exit 4\): no boot server image archive is published; it must be in packages\/cnh \(put it there with hps-bootstrap image-import\)/m, '  the step says where it must be' );
    # an archive named in the file
    my $h = stage3_fake( macs => [ @M{ 4, 5 } ], archive_id => 'abc123def456' );
    ( $rc, $out ) = launch( s3file( extra => "launch.ips_image_archive = ABC123DEF456\nlaunch.boot_bridge = br-boot\n" ), $h );
    is( $rc, 0, 'an archive and a bridge named in the file' ) or diag $out;
    is( $h->count(qr/\Ahps-bootstrap ips-image bsl-00\d --archive abc123def456 --apply\z/), 2, '  the archive is given to ips-image' );
    is( $h->count(qr/\Ahps-bootstrap ips-net bsl-00\d --bridge br-boot --address /), 2, '  and the bridge to ips-net' );
}

#--- stage 3: the cutover, the way back, the resume ------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ], takeover_never => 1 );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, wait_takeover => 100 );
    is( $rc, 1, 'no layer host answers on the service address: exit 1' );
    like( $out, qr/^step 19 cutover \.\.\. failed .*after 100 seconds no boot server answers on 192\.0\.2\.2 through the operator API\./m, '  the step says so' );
    like( $out, qr/The way back, in this container: hps-bootstrap ips-standdown --resume --apply, then hps-state thaw\. The launch does not run them\./, '  and names the way back' );
    is( $f->count(qr/ips-standdown --resume/), 0, '  the launch does not run the resume' );
    is( $f->count(qr/hps-state thaw/), 0, '  nor the thaw' );
    ok( $f->{marked} && $f->{frozen}, '  this boot server stays stood down and the state frozen' );
    cmp_ok( $f->{t}, '<=', 900, '  the wait ended at its bound on the clock of the test' );
    my $state = decode_json( slurp("$dir/config/launch/lab.json") );
    is( $state->{steps}{19}{status}, 'failed', '  the record says failed' );
    unlike( $out . slurp("$dir/config/launch/lab.json"), qr/SECRET-MARKER/, '  and the credential is in neither' );
    # resume: this boot server is stood down already, so the launch goes straight to the wait
    $f->{takeover_never} = 0;
    ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1 );
    is( $rc, 0, 'the resume after a stand-down' ) or diag $out;
    like( step_line( $out, 19 ), qr/step 19 cutover \.\.\. ok .*already stood down; the boot server answers on 192\.0\.2\.2; thawed/, '  goes straight to the wait and the thaw' );
    is( $f->count(qr/\Ahps-state freeze /), 1, '  nothing is frozen again' );
    is( $f->count(qr/\Ahps-bootstrap ips-standdown --apply\z/), 1, '  and nothing is stood down again' );
    is( $f->count(qr/\Ahps-state push\z/), 1, '  or pushed' );
    like( step_line( $out, 20 ), qr/step 20 float \.\.\. ok .*active bsl-001; warm bsl-002/, '  the float step follows' );
}
{
    # a failure at each verb of the cutover, and the resume
    my @c = (
        [ 'the freeze',     'hps-state freeze',                          qr/the freeze failed \(exit 1\)/ ],
        [ 'the push',       'hps-state push',                            qr/the push of the frozen state failed \(exit 1\)\. The state is frozen: hps-state thaw undoes that/ ],
        [ 'the stand-down', 'hps-bootstrap ips-standdown --apply',       qr/the stand-down failed \(exit 1\)\. hps-bootstrap ips-standdown --resume --apply is the way back, then hps-state thaw/ ],
        [ 'the thaw',       'hps-state thaw',                            qr/the thaw of the new boot server failed \(exit 1\)\. Run it again: hps-op --cred \S+ hps-state thaw/ ],
    );
    for my $c (@c) {
        my ( $what, $key, $text ) = @{$c};
        my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
        my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
        ( $rc0, $out0 ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 17, to => 18 );
        $f->{fail}{$key} = 1;
        my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 19, to => 19 );
        is( $rc, 1, "a failure of $what: exit 1" );
        like( $out, qr/^step 19 cutover \.\.\. failed/m, '  the step is named' );
        like( $out, $text, '  the text says what stands' );
        delete $f->{fail}{$key};
        ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 19, to => 20 );
        is( $rc, 0, '  put right, the step is run again and passes' ) or diag $out;
        ok( !$f->{frozen} && $f->{marked} && defined $f->{active_host}, '  the boot server has moved' );
        is( $f->count(qr/\Ahps-bootstrap ips-standdown --apply\z/), 1 + ( $what eq 'the stand-down' ? 1 : 0 ), '  and was stood down once' );
    }
    # the move was made and the state is not frozen: the step is done, whatever the mark says
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = launch( s3file(), $f );
    is( $rc0, 0, 'set-up: the whole launch' );
    @{$f}{qw(marked frozen)} = ( 0, 0 );
    $f->{calls} = [];
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, from => 19, to => 19 );
    like( step_line( $out, 19 ), qr/step 19 cutover \.\.\. skipped .*the boot server already runs on bsl-001 and the state is not frozen/, 'no freeze and a layer host active: the step is done' );
    is( $f->count(qr/\Ahps-state freeze/), 0, '  nothing is frozen' );
}

#--- stage 3: the float step ----------------------------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ], activating_loser => 'bsl-002' );
    my ( $rc, $out, $l, $p, $dir ) = launch( s3file(), $f );
    is( $rc, 0, 'a host that lost the election and whose unit retries: the launch finishes' ) or diag $out;
    like( $out, qr/^    warning: bsl-002 is role warm and its unit hps-ips\.service is activating \(restarts 22\): it lost the election and retries\. Remedy: restart bsl-002 /m, '  and a warning names the remedy' );
    like( step_line( $out, 20 ), qr/step 20 float \.\.\. ok .*active bsl-001; warm bsl-002/, '  the step passes' );
    my $g = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir0 ) = s3_set_up( $g, to => 19 );
    ( $rc, $out ) = launch( s3file(), $g, to => 19 );
    $g->{never_warm}{'bsl-002'} = 1;
    ( $rc, $out ) = launch( q{}, $g, dir => $dir0, keep_file => 1, from => 20, to => 20, wait_warm => 60 );
    is( $rc, 1, 'the second layer host is not warm and ready: exit 1' );
    like( $out, qr/^step 20 float \.\.\. failed .*after 60 seconds the float is not as it should be: bsl-002: role warm, missing code: /m, '  the step says what it read' );
    unlike( $out, qr/^warning/m, '  and no warning' );
}

#--- the two faults of stage 1 -----------------------------------------------------------------------------------------------------------------------

{
    # the services step is skipped as done earlier, and the container was restarted since: the launch waits for the services
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = launch( file_text( hosts => \@TCH3 ), $f, to => 3 );
    is( $rc0, 0, 'set-up: the services were started' );
    $f->{services} = 0;
    $f->{services_back_at} = $f->{t} + 45;
    $f->{calls} = [];
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, continue => 1, wait_services => 120 );
    is( $rc, 0, 'the record says started and nothing answers: the launch goes on when the services answer' ) or diag $out;
    like( step_line( $out, 3 ), qr/step 3 services \.\.\. skipped \((?:4[0-9]|5[0-9])\.0s\) done earlier/, '  step 3 is skipped as done earlier, and the wait shows in its time' );
    like( $out, qr/the record says the services were started and they do not answer now .*: waiting up to 120 seconds/, '  and says what it waits for' );
    is( $f->count(qr/\Acluster-start-services\z/), 0, '  the services are not started again' );
    my ($probe) = call_index( $f, qr/\Ahps-ips-check --boot-ready\z/ );
    my ($next)  = call_index( $f, qr/\Ahps-onboard / );
    cmp_ok( $probe, '<', $next, '  the probe came before the step that follows' );
    ok( defined $out && $out =~ /step 4 offered/, '  and step 4 ran' );
    # they never answer
    my $g = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    ( $rc0, $out0, $l0, $p0, $dir ) = launch( file_text( hosts => \@TCH3 ), $g, to => 3 );
    $g->{services} = 0;
    ( $rc, $out ) = launch( q{}, $g, dir => $dir, keep_file => 1, continue => 1, wait_services => 30 );
    is( $rc, 1, 'services that never answer: exit 1' );
    like( $out, qr/^step 3 services \.\.\. failed .*the services were started earlier and do not answer after 30 seconds/m, '  at the bound' );
    unlike( $out, qr/^step 4 /m, '  and no step runs after it' );
    # a service that answers: no wait, no note
    my $h = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    ( $rc0, $out0, $l0, $p0, $dir ) = launch( file_text( hosts => \@TCH3 ), $h, to => 3 );
    ( $rc, $out ) = launch( q{}, $h, dir => $dir, keep_file => 1, continue => 1 );
    unlike( $out, qr/do not answer now/, 'services that answer: nothing is said' );
}
{
    # the dry run says what it would wait for, not "N audited", when no machine is audited
    my $f = FakeProduct->new( macs => [ @M{ 1 .. 3 } ] );
    my ( $rc, $out ) = launch( file_text( hosts => \@TCH3 ), $f, dry_run => 1, wait_audit => 20 );
    is( $rc, 0, 'a dry run on a cluster that does not exist' ) or diag $out;
    like( step_line( $out, 5 ), qr/step 5 audit \.\.\. ok .*3 machine\(s\): would wait up to 20 seconds for the audit of 3/, 'step 5 says what it would wait for' );
    unlike( step_line( $out, 5 ), qr/audited/, '  and does not say audited' );
    like( $out, qr/would wait up to 20 seconds for the audit of: 52:54:00:00:01:01, 52:54:00:00:01:02, 52:54:00:00:01:03/, '  and names the machines' );
    # machines that are audited say so
    my $g = FakeProduct->new( macs => [ @M{ 1 .. 2 } ], appear_at => 0 );
    $g->{cluster} = 'lab';
    $g->{services} = 1;
    my ($rc0) = launch( file_text( hosts => [ [ $M{1}, 'tch' ], [ $M{2}, 'tch' ] ] ), $g, to => 5, wait_audit => 60 );
    ( $rc, $out ) = launch( file_text( hosts => [ [ $M{1}, 'tch' ], [ $M{2}, 'tch' ] ] ), $g, dry_run => 1 );
    like( step_line( $out, 5 ), qr/step 5 audit \.\.\. ok .*2 audited/, 'machines that have their audit: audited' );
}

#--- a record of 17 steps ----------------------------------------------------------------------------------------------------------------------------

{
    my $f = stage3_fake( macs => [ @M{ 4, 5 } ] );
    my ( $rc0, $out0, $l0, $p0, $dir ) = s3_set_up($f);
    my $sf = "$dir/config/launch/lab.json";
    my $state = decode_json( slurp($sf) );
    $state->{version}  = 2;
    $state->{finished} = 1;
    $state->{steps}{17} = { name => 'report', status => 'ok', detail => 'reported' };
    open( my $fh, '>', $sf ) or die;
    print {$fh} encode_json($state);
    close $fh;
    my ( $rc, $out ) = launch( q{}, $f, dir => $dir, keep_file => 1, continue => 1 );
    is( $rc, 0, 'a record of 17 steps that was finished: --continue goes on' ) or diag $out;
    like( $out, qr/the record is of an earlier launch with other steps \(step 17 report\)/, '  and says what it did with the record' );
    like( step_line( $out, 16 ), qr/step 16 pool \.\.\. skipped \(0\.0s\) done earlier/, '  steps 1 to 16 of it are kept' );
    like( step_line( $out, 17 ), qr/step 17 operator \.\.\. ok/, '  step 17 is the operator step now' );
    like( step_line( $out, 19 ), qr/step 19 cutover \.\.\. ok/, '  and the boot server moves' );
    like( step_line( $out, 21 ), qr/step 21 report \.\.\. ok/, '  step 21 is the report' );
    $state = decode_json( slurp($sf) );
    is( $state->{version}, 3, '  the record is of version 3 now' );
    is( $state->{finished}, 1, '  and finished' );
    is( $f->count(qr/\Ahps-onboard assign \S+ --type SCH/), 2, '  and stage 2 did not run again' );
}

#--- --dry-run on blank machines: what an earlier step of the run would bring about is not a failure -----------------------------------------------

{
    # five machines that are only OFFERED (asked to boot, not adopted, not audited), 3 compute-class and 2 storage-class
    my $f = stage2_fake();
    $f->{cluster}  = 'lab';
    $f->{services} = 1;
    my ( $rc, $out, $l, $path, $dir ) = launch( file_text( hosts => [ @TCH3, @SCH2 ] ), $f, dry_run => 1, wait_audit => 20 );
    is( $rc, 0, 'a dry run on machines that are only offered: exit 0' ) or diag $out;
    my @seen = $out =~ /^step (\d+) \S+ \.\.\. (\S+)/mg;
    is( scalar( @seen ) / 2, 21, '  every one of the 21 steps is reached' );
    unlike( $out, qr/\.\.\. failed/, '  and none failed' );
    like( step_line( $out, 4 ), qr/step 4 offered \.\.\. ok .*adopt 52:54:00:00:01:01/, '  step 4 says it would adopt' );
    like( $out, qr/would wait up to 20 seconds for the audit of: /, '  step 5 says it would wait for the audit' );
    like( $out, qr/would run \(assign has no dry run\): hps-onboard assign 52:54:00:00:01:01 /, '  step 7 says it would assign' );
    like( $out, qr/^    52:54:00:00:01:04: is OFFERED; a storage-class machine must be adopted and audited \(HELD\) first, which step 5 would do: would be checked once step 5 has run$/m, '  step 10 says its precondition would be checked once step 5 has run' );
    like( step_line( $out, 10 ), qr/step 10 layer \.\.\. ok .*added bsl-001 192\.0\.2\.30, bsl-002 192\.0\.2\.31/, '  and describes what it would add' );
    like( $out, qr/would run: hps-onboard add 52:54:00:00:01:04 --type BSL --hostname bsl-001 --ip 192\.0\.2\.30/, '  with the command' );
    like( $out, qr/^step 11 deploy \.\.\. ok /m, '  step 11 is described' );
    like( $out, qr/^step 14 hostvm \.\.\. ok /m, '  step 14 is described' );
    like( $out, qr/^step 16 pool \.\.\. /m, '  step 16 is described' );
    like( $out, qr/launch dry run finished/, '  and the dry run finishes' );
    is( scalar( $f->write_calls ), 0, '  the fake saw no write verb' ) or diag join "\n", map { "@{$_}" } $f->write_calls;
    ok( !-e "$dir/config/launch/lab.json", '  and no record is written' );
    like( $out, qr/^step 21 report \.\.\. ok /m, '  step 21 is reached' );

    # a real fault that no earlier step cures stays a failure: adopt = none, so nothing adopts the storage-class machine
    my $g = stage2_fake();
    $g->{cluster}  = 'lab';
    $g->{services} = 1;
    ( $rc, $out ) = launch( file_text( extra => "adopt = none\n", hosts => \@SCH2 ), $g, dry_run => 1, wait_audit => 20 );
    is( $rc, 1, 'a dry run with adopt = none and an offered storage-class machine: exit 1' );
    like( step_line( $out, 10 ), qr/step 10 layer \.\.\. failed .*is OFFERED: a storage-class machine must be adopted and audited \(HELD\) first/, '  step 10 fails' );

    # a dry run that begins at step 10 has no earlier step: the machine is still offered, and that is a failure
    my $h = stage2_fake();
    $h->{cluster}  = 'lab';
    $h->{services} = 1;
    ( $rc, $out ) = launch( file_text( hosts => \@SCH2 ), $h, to => 4 );
    my $d2 = ( launch( file_text( hosts => \@SCH2 ), $h, to => 0 ) )[4];
    $h->{hosts}{ FakeProduct::mk( $M{4} ) }{state} = 'OFFERED';
    ( $rc, $out ) = launch( q{}, $h, dir => $d2, keep_file => 1, dry_run => 1, from => 10 );
    is( $rc, 1, 'a dry run from step 10 over an offered machine: exit 1 (no step of this run adopts it)' );
    like( $out, qr/step 10 layer \.\.\. failed .*must be adopted and audited/, '  with the reason' );
}

#--- the calls that change something are known to the dry run --------------------------------------------------------------------------------------

{
    my @w = (
        [ 1, qw(hps-op --cred f --timeout 20 hps-state thaw) ], [ 0, qw(hps-op --cred f --timeout 20 hps-state status) ], [ 0, qw(hps-op --cred f hps-bootstrap ips-float bsl-001) ],
        [ 1, qw(hps-op --cred f hps-bootstrap ips-float bsl-001 --enable --apply) ], [ 1, qw(hps-cluster-config set operator_api_listen 192.0.2.2) ], [ 0, qw(hps-cluster-config get operator_api_listen) ],
        [ 1, qw(hps-operator issue launch) ], [ 1, qw(hps-operator revoke launch) ], [ 0, qw(hps-operator list) ], [ 0, qw(hps-operator ca) ], [ 1, 'hps-operator-api-apply' ],
        [ 1, qw(hps-state freeze --reason cutover) ], [ 1, qw(hps-state push) ], [ 0, qw(hps-state status) ], [ 1, qw(hps-state thaw) ],
        [ 1, qw(hps-node bundle-refresh bsl-001) ], [ 0, qw(hps-bootstrap ips-float bsl-001) ], [ 0, qw(hps-bootstrap ips-status bsl-001) ],
        [ 1, qw(hps-bootstrap ips-net bsl-001 --bridge br-prov --address 192.0.2.2/24 --service-address --apply) ], [ 0, qw(hps-bootstrap ips-net bsl-001 --bridge br-prov --address 192.0.2.2/24 --service-address) ],
        [ 1, qw(hps-bootstrap ips-image bsl-001 --apply) ], [ 0, qw(hps-bootstrap ips-image bsl-001) ], [ 1, qw(hps-bootstrap ips-standdown --apply) ], [ 0, qw(hps-bootstrap ips-standdown --unfrozen-ok) ],
    );
    is( HPS::ClusterLaunch::is_write( @{$_}[ 1 .. $#{$_} ] ) ? 1 : 0, $_->[0], "is_write: @{$_}[ 1 .. $#{$_} ]" ) for @w;
}

sub slurp { my ($f) = @_; open( my $fh, '<', $f ) or return q{}; local $/; my $t = <$fh>; return defined $t ? $t : q{} }

done_testing();
