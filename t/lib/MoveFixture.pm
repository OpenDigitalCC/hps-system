package MoveFixture;
# Shared setup for the move tests (hps-workload move, HPS::Workload::Move): TenantFixture's cluster with compute
# hosts ca, cb, cc (pool lab) and tch-001 (thin), the storage hosts sch-001 and sch-002 (addresses 192.0.2.11 and
# .12), the tenant acme with an allocation of ca, cb, cc and tch-001 and two disk hosts, and a simulated node
# runner that remembers what is defined, running and assembled on each host, so a create, start, stop, move, start
# and destroy can be run in process and each call asserted.
use strict;
use warnings;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Tenant;

package MoveSim {
    our @ISA = ('FakeCE');

    sub new {
        my ($c) = @_;
        my $s = FakeCE::new($c);
        @$s{qw(domain mirror down once)} = ({}, {}, {}, {});
        return $s;
    }

    # fail_once($mac, $script, $rc): the next call of that script on that host exits $rc
    sub fail_once { my ($s, $mac, $script, $rc) = @_; $s->{once}{"$mac $script"} = $rc // 1; return }

    sub call {
        my ($s, %c) = @_;
        push @{ $s->{calls} }, {%c};
        $s->{hook}->($s, %c) if $s->{hook};
        my ($mac, $script, @a) = ($c{mac}, $c{script}, @{ $c{args} });
        return { rc => 1, stdout => '', stderr => "the dispatcher reply was not a run result (hps-run exit 1)\n" } if $s->{down}{$mac};
        if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return { rc => $rc, stdout => '', stderr => "boom from $script\n" } }
        my $ok = sub { return { rc => 0, stdout => $_[0] // "ok $script\n", stderr => '' } };
        if ($script eq 'vm-define') {
            # the real vm-define refuses a --disk whose device is not there (the lab, 4 December 2026): a mirror's device /dev/md/<name> exists on a host only
            # while the mirror is assembled there
            for my $i (0 .. $#a - 1) {
                next unless $a[$i] eq '--disk' && $a[$i + 1] =~ m{\A/dev/md/(.+)\z};
                return { rc => 3, stdout => '', stderr => "[vm-define] refused: --disk '$a[$i + 1]' does not exist\n" } unless exists $s->{mirror}{"$mac $1"};
            }
            $s->{domain}{"$mac $a[0]"} = 'shut off'; return $ok->("VM $a[0] defined mac=52:54:00:aa:bb:01\n") }
        if ($script eq 'vm-undefine') { delete $s->{domain}{"$mac $a[0]"}; return $ok->("VM $a[0] undefined\n") }
        if ($script eq 'vm-start') { $s->{domain}{"$mac $a[0]"} = 'running'; return $ok->() }
        if ($script eq 'vm-stop') { $s->{domain}{"$mac $a[0]"} = 'shut off' if exists $s->{domain}{"$mac $a[0]"}; return $ok->() }
        if ($script eq 'vm-status') {
            my $st = $s->{domain}{"$mac $a[0]"};
            return { rc => 4, stdout => '', stderr => "[vm-status] $a[0] is not defined\n" } unless defined $st;
            return $ok->("NIC $a[0] 0 - br-mgmt 52:54:00:aa:bb:01 vlans=-\nVM $a[0] $st\n");
        }
        if ($script eq q(storage-zvol-list) && $s->{zvols}) { my $z = $s->{zvols}{"$mac $a[0]"} // {}; return $ok->(join q(), map { "$_ $z->{$_}\n" } sort keys %$z) }
        if ($script eq 'mirror-create' || $script eq 'mirror-assemble') { $s->{mirror}{"$mac $a[0]"} = 'clean'; return $ok->() }
        if ($script eq 'mirror-stop') { delete $s->{mirror}{"$mac $a[0]"}; return $ok->() }
        if ($script eq 'mirror-status') {
            my $st = $s->{mirror}{"$mac $a[0]"};
            return { rc => 3, stdout => '', stderr => "[mirror-status] refused: $a[0] is not a mirror on this node\n" } unless defined $st;
            return $ok->("ARRAY $a[0] array_state=absent\nLEGSTATE iscsi:192.0.2.11:iqn.x session=logged-in device=absent member=unknown\nMIRROR $a[0] absent\n") if $st eq 'absent+session';
            return $ok->("ARRAY $a[0] array_state=$st\nLEGSTATE iscsi:192.0.2.11:iqn.x session=logged-in device=running member=in-sync\nMIRROR $a[0] $st\n");
        }
        pop @{ $s->{calls} };    # the base runner records it again
        return $s->SUPER::call(%c);
    }

    sub on { my ($s, $mac) = @_; return grep { $_->{mac} eq $mac } $s->calls }
    sub scripts_on { my ($s, $mac) = @_; return map { $_->{script} } $s->on($mac) }
    sub reset { $_[0]{calls} = []; return }
}

our %LIMIT;

# setup(%o): ($f, $wl, $sim): the fixture, a driver on the simulated runner whose host limits come from %LIMIT, and the runner.
sub setup {
    my %o = @_;
    my ($f, undef, $tmp, $env) = TenantFixture::setup();
    TenantFixture::add_compute($f, 'ca', 'cb', 'cc');
    $f->{reg}->host_set($StorageFixture::MAC, 'IP', '192.0.2.11');
    $f->{reg}->host_set($TenantFixture::MAC2, 'IP', '192.0.2.12');
    $f->{reg}->host_set($TenantFixture::MAC3, 'ctrl_exec_paired_at', 1000);
    $f->{reg}->host_set($TenantFixture::MAC3, 'IP', '192.0.2.13');
    %LIMIT = (ca => 10000, cb => 10000, cc => 10000, 'sch-001' => 10000, 'sch-002' => 10000, 'tch-001' => 10000);
    my %name = reverse %{ $f->{macs} };
    $name{$StorageFixture::MAC} = 'sch-001';
    $name{$TenantFixture::MAC2} = 'sch-002';
    $name{$TenantFixture::MAC3} = 'tch-001';
    my $sim = $o{sim} // MoveSim->new;    # sim => a MoveSim subclass object (GrowFixture's)
    my $wl = $f->{wl}->(runner => $sim, storage => sub { $f->{mk}->(host => $_[0], runner => $sim) },
        limits_probe => sub {
            my ($mac) = @_;
            my $n = $name{$mac} // 'unknown';
            return defined $LIMIT{$n} ? ({ mem_mib => $LIMIT{$n}, cpus => 8 }, undef) : (undef, 'the node did not answer');
        }, pool_probe => sub { (102400, undef) });
    $f->{sim} = $sim;
    $sim->{names} = { %name };
    @$f{qw(tmp env)} = ($tmp, $env);
    $f->{names} = \%name;
    TenantFixture::alloc($f, 'acme', hosts => $o{hosts} // [ 'ca', 'cb', 'cc', 'tch-001' ], disk_hosts => [ 'sch-001', 'sch-002' ],
        mem_mib => 20000, vcpus => 16, disk_gib => 500, workloads => 20);
    return ($f, $wl, $sim);
}

sub js { return JSON::PP->new->canonical->encode($_[0]) }

# tdefine($wl, $name, %o): a tenant's workload defined as hps-tenant does, HPS choosing the host; the stored definition.
sub tdefine {
    my ($wl, $name, %o) = @_;
    my $def = TenantFixture::tdef($name, %o);
    $def->{apart_from} = $o{apart_from} if $o{apart_from};
    $def->{needs} = $o{needs} if $o{needs};
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', $name, js($def));
    $wl->define($name, $text, as_tenant => 'acme');
    return decode_json(TenantFixture::slurp($wl->definition_path($name)));
}

# stopped($wl, $name, %o): defined, created, started and stopped (so the record holds its MACs); the definition.
sub stopped {
    my ($wl, $name, %o) = @_;
    my $d = tdefine($wl, $name, %o);
    $wl->run('create', $name);
    $wl->run('start', $name);
    $wl->run('stop', $name);
    return $d;
}

sub def_of { my ($wl, $n) = @_; return decode_json(TenantFixture::slurp($wl->definition_path($n))) }
sub rec_of { my ($f, $n) = @_; return $f->{reg}->cluster_get_json('lab', "workload_$n") }
sub mac { my ($f, $n) = @_; return TenantFixture::mac_of($f, $n) }
sub exports_of { my ($f, $host) = @_; my $m = mac($f, $host); return $f->{reg}->host_exists($m, 'storage_exports') ? $f->{reg}->host_get_json($m, 'storage_exports') : [] }
sub init_of { my ($f, $host) = @_; return $f->{reg}->initiator_iqn(mac($f, $host)) }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }
sub events { my ($f, $re) = @_; return grep { /$re/ } @{ $f->{log} } }

1;
