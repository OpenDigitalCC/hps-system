package KeepFixture;
# Shared setup for the kept-disk tests (docs/WORKLOADS.md "A disk that outlives its machine"): StorageFixture's runner-backed
# workload driver, a runner that answers storage-zvol-list from the volumes it has been told exist, and small definitions.
use strict;
use warnings;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

package KeepCE {
    our @ISA = ('FakeCE');
    # storage-zvol-list <pool>: one "<dataset> <size>" line per volume of that pool in $self->{zvols}{pool}{dataset} => size.
    sub call {
        my ($self, %c) = @_;
        if (($c{script} // '') eq 'storage-zvol-list') {
            push @{ $self->{calls} }, { %c };
            my $pool = $c{args}[0];
            my $z = $self->{zvols}{$pool} // {};
            return { rc => 0, stdout => join('', map { "$_ $z->{$_}\n" } sort keys %$z), stderr => '' };
        }
        return $self->SUPER::call(%c);
    }
}

# setup(): ($f, $wl): the fixture, host sch-001 with pool lab, and a driver. No definition is written.
sub setup {
    my $f = StorageFixture::setup_workload(no_def => 1);
    bless $f->{ce}, 'KeepCE';
    $f->{ce}{zvols} = {};
    # what storage-pool-inspect says of the pool (grow-disk looks before it grows): room for any grow here
    $f->{ce}{out}{'storage-pool-inspect'} = "lab\tsize\t1T\t0\t0\n";
    return ($f, $f->{wl}->());
}

# kdef($name, %o): one VM <name>-vm: a root disk (10G) and a kept disk "data" (size 5G unless size => ...), both single local copies on sch-001.
# keep => 0 leaves "keep" out; tenant => T sets the owner label.
sub kdef {
    my ($name, %o) = @_;
    my $d = { name => $name, project => 'lab', (defined $o{tenant} ? (tenant => $o{tenant}) : ()),
        vms => [ { name => "$name-vm", memory_mib => 1024, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'],
            disks => [ { name => 'root', size => '10G', legs => [ { host => 'sch-001', pool => 'lab' } ] },
                       { name => 'data', size => $o{size} // '5G', ($o{keep} // 1 ? (keep => JSON::PP::true) : ()), legs => $o{legs} // [ { host => 'sch-001', pool => 'lab' } ] } ] } ] };
    return $d;
}

sub rec { my ($f, $n) = @_; return $f->{reg}->cluster_get_json('lab', "workload_$n") }
sub kept_rec { my ($f, $n) = @_; return $f->{reg}->cluster_exists('lab', "workloadkept_$n") ? $f->{reg}->cluster_get_json('lab', "workloadkept_$n") : undef }
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub msg { my ($e) = @_; return !$e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }
sub scripts { my ($f) = @_; return map { $_->{script} } $f->{ce}->calls }
sub reset_calls { my ($f) = @_; $f->{ce}{calls} = []; return }
# vols($f, $dataset => $size, ...): the volumes the node says exist in pool lab
sub vols { my ($f, %v) = @_; $f->{ce}{zvols}{lab} = { %v }; return }

1;
