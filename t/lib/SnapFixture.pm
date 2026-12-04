package SnapFixture;
# Shared setup for the snapshot tests (hps-workload snapshot, snapshots, snapshot-delete, put-back; docs/WORKLOADS.md "Snapshots of a stopped
# machine's disk"): GrowFixture's tenant cluster and simulated node runner, extended to model what ZFS does with snapshots:
#   storage-zvol-snapshot take|list|destroy and storage-zvol-rollback, per host and dataset, with the snapshots in creation order;
#   a rollback past a later snapshot is refused (exit 3) unless --destroy-later is given, as ZFS refuses it (and then destroys them);
#   a host can be made to fail the next call of a script (fail_once) or to be down, so a leg failure on the second host can be shown;
#   `used` of a snapshot is what a test sets with written().
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use GrowFixture;

package SnapSim {
    our @ISA = ('GrowSim');

    sub new {
        my ($c) = @_;
        my $s = GrowSim::new($c);
        $s->{snaps} = {};      # "host dataset" => [ {name, used} ] in creation order
        $s->{rolled} = [];     # "host dataset snapshot" for each rollback that ran
        return $s;
    }
    sub key { my ($s, $mac, $ds) = @_; return ($s->name_of($mac) // $mac) . " $ds" }
    sub list_of { my ($s, $host, $ds) = @_; return @{ $s->{snaps}{"$host $ds"} // [] } }
    sub names_of { my ($s, $host, $ds) = @_; return map { $_->{name} } $s->list_of($host, $ds) }
    # written($host, $dataset, $snapshot, $bytes): the snapshot holds that much now
    sub written { my ($s, $host, $ds, $n, $bytes) = @_; $_->{used} = $bytes for grep { $_->{name} eq $n } $s->list_of($host, $ds); return }

    sub call {
        my ($s, %c) = @_;
        my ($mac, $script, @a) = ($c{mac}, $c{script}, @{ $c{args} });
        if ($script eq 'storage-zvol-destroy' && $s->list_of($s->name_of($mac) // $mac, $a[0])) {    # zfs destroy of a zvol with snapshots fails, as ZFS does
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "[storage-zvol-destroy] cannot destroy '$a[0]': volume has children (snapshots)\n" };
        }
        return $s->SUPER::call(%c) unless $script eq 'storage-zvol-snapshot' || $script eq 'storage-zvol-rollback';
        push @{ $s->{calls} }, {%c};
        my $fail = sub { return { rc => $_[0], stdout => '', stderr => "[$script] " . ($_[0] == 3 ? 'refused: ' : '') . "$_[1]\n" } };
        return $fail->(1, 'the dispatcher reply was not a run result') if $s->{down}{$mac};
        if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return $fail->($rc, 'boom (once)') }
        my $ok = sub { return { rc => 0, stdout => $_[0], stderr => '' } };
        my $me = $s->name_of($mac) // $mac;
        # fail_when => sub ($host, $script, @args): a nonzero exit makes that call fail (a leg that fails on the second host, a leg that cannot be undone)
        if (my $fw = $s->{fail_when}) { my $rc = $fw->($me, $script, @a); return $fail->($rc, 'boom (injected)') if $rc }
        if ($script eq 'storage-zvol-snapshot') {
            my ($action, $ds, $n) = @a;
            my $k = "$me $ds";
            if ($action eq 'take') {
                return $fail->(3, "'$ds@$n' exists already") if grep { $_ eq $n } $s->names_of($me, $ds);
                push @{ $s->{snaps}{$k} }, { name => $n, used => 0 };
                return $ok->("SNAP-TAKEN $ds\@$n\n");
            }
            if ($action eq 'destroy') {
                $s->{snaps}{$k} = [ grep { $_->{name} ne $n } $s->list_of($me, $ds) ];
                return $ok->("SNAP-DESTROYED $ds\@$n\n");
            }
            my @l = $s->list_of($me, $ds);
            return $ok->(join('', map { "SNAP $_->{name} used=$_->{used} referenced=1 creation=1\n" } @l) . "SNAPS $ds count=" . scalar(@l) . " used=0 volsize=1\n");
        }
        my ($ds, $n, @flags) = @a;
        my @names = $s->names_of($me, $ds);
        return $fail->(3, "'$ds\@$n' does not exist") unless grep { $_ eq $n } @names;
        my $seen = 0;
        my @later = grep { my $x = $seen; $seen = 1 if $_ eq $n; $x } @names;
        return $fail->(3, "rolling '$ds' back to '$n' would destroy the later snapshot(s) @later; give --destroy-later") if @later && !grep { $_ eq '--destroy-later' } @flags;
        my %gone = map { ($_ => 1) } @later;
        $s->{snaps}{"$me $ds"} = [ grep { !$gone{ $_->{name} } } $s->list_of($me, $ds) ];
        push @{ $s->{rolled} }, "$me $ds $n";
        return $ok->("ZVOL-ROLLBACK $ds\@$n destroyed_later=" . scalar(@later) . " volsize=1\n");
    }
}

# setup(): ($f, $wl, $sim) as GrowFixture::setup, with the snapshot-aware simulator.
sub setup {
    my $g = SnapSim->new;
    my ($f, $wl) = MoveFixture::setup(sim => $g);
    $g->{out}{'storage-pool-inspect'} = "lab\tsize\t100G\t0\t0\n";
    return ($f, $wl, $g);
}

# disk_ds($name, $vm_suffix, $disk): the dataset the tenant fixture's disk has on a storage host
sub ds { my ($name, $disk) = @_; return "lab/enc/vm/$name-$name-vm-" . ($disk // 'root') }
sub snaprec { my ($f, $n) = @_; return $f->{reg}->cluster_exists('lab', "workloadsnap_$n") ? $f->{reg}->cluster_get_json('lab', "workloadsnap_$n") : undef }
sub scripts { my ($sim) = @_; return map { $_->{script} } $sim->calls }

1;
