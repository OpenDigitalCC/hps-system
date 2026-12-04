package GrowFixture;
# Shared setup for the grow-disk tests of mirrored disks (hps-workload grow-disk, docs/WORKLOADS.md "grow-disk"): MoveFixture's
# tenant cluster (compute hosts ca, cb, cc; storage hosts sch-001 and sch-002, whose legs make a mirror) and a simulated node
# runner that knows what the grow needs of a node: the size of each volume on its host, what the initiator sees of each LUN
# after a rescan, the size of the md array, and whether the array is whole and quiet. Every call is recorded; the Nth call can be
# made to fail; a node can lack a script.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Capacity;

package GrowSim {
    our @ISA = ('MoveSim');

    sub new {
        my ($c) = @_;
        my $s = MoveSim::new($c);
        @$s{qw(zsize seen arr degraded resync absent failn n vmres old_resize)} = ({}, {}, {}, 0, 0, {}, 0, 0, [], 0);
        $s->{start_mib} = 10240;
        $s->{start_by} = {};    # a volume or array that does not start at 10G: dataset or mirror name => MiB
        $s->{known} = {};
        return $s;
    }

    # the volume a leg spec or an iqn names: ("host-name", "dataset")
    sub vol_of {
        my ($s, $spec) = @_;
        my ($host, $last) = $spec =~ /:(sch-\d+):([^:]+)\z/ or return;
        return ($host, "lab/enc/vm/$last");
    }
    sub zkey { my ($s, $host, $ds) = @_; return "$host $ds" }
    sub zsize { my ($s, $host, $ds) = @_; return $s->{zsize}{ $s->zkey($host, $ds) } // $s->start_of($ds) }
    sub start_of { my ($s, $ds) = @_; return $s->{start_by}{$ds} // $s->{start_mib} }
    sub name_of { my ($s, $mac) = @_; return $s->{names}{$mac} }
    sub mib { my ($t) = @_; return $t =~ /^(\d+)([MGT])\z/ ? $1 * { M => 1, G => 1024, T => 1048576 }->{$2} : undef }

    sub call {
        my ($s, %c) = @_;
        my ($mac, $script, @a) = ($c{mac}, $c{script}, @{ $c{args} });
        my @mine = qw(mirror-grow leg-rescan iscsi-lun-size storage-zvol-grow vm-disk-resize storage-zvol-list);
        $s->{n}++;
        if ($s->{failn} && $s->{n} == $s->{failn}) {    # the Nth call of the run fails, whatever it is
            push @{ $s->{calls} }, {%c};
            return { rc => 1, stdout => '', stderr => "[$script] boom (injected)\n" };
        }
        return $s->SUPER::call(%c) unless grep { $_ eq $script } @mine;
        push @{ $s->{calls} }, {%c};
        my $fail = sub { return { rc => $_[0], stdout => '', stderr => "[$script] " . ($_[0] == 3 ? 'refused: ' : '') . "$_[1]\n" } };
        return $fail->(1, 'the dispatcher reply was not a run result') if $s->{down}{$mac};
        if (defined(my $rc = delete $s->{once}{"$mac $script"})) { return $fail->($rc, 'boom (once)') }
        return { rc => 1, stdout => '', stderr => "script not permitted: not in scripts.conf\n" } if $s->{absent}{"$mac $script"};
        my $me = $s->name_of($mac) // $mac;
        my $ok = sub { return { rc => 0, stdout => $_[0], stderr => '' } };
        my $flag = sub { my ($f) = @_; return scalar grep { $_ eq $f } @a };
        my $arg = sub { my ($f) = @_; for my $i (0 .. $#a - 1) { return $a[ $i + 1 ] if $a[$i] eq $f } return };

        if ($script eq 'storage-zvol-grow') {
            my ($ds, $size) = @a;
            my $want = mib($size);
            my $have = $s->zsize($me, $ds);
            return $fail->(3, "'$ds' is $have MiB; $size would shrink it") if $want < $have;
            $s->{zsize}{ $s->zkey($me, $ds) } = $want;
            return $ok->("ZVOL-GROW $ds $want\n");
        }
        if ($script eq 'storage-zvol-list') {
            my %all = (%{ $s->{known} }, %{ $s->{zsize} });    # what exists (known) and what was grown
            return $ok->(join '', map { my ($h, $ds) = split / /, $_, 2; $h eq $me ? sprintf("%s %dM\n", $ds, $s->{zsize}{$_} // $all{$_}) : () } sort keys %all);
        }
        if ($script eq 'iscsi-lun-size') {
            my ($ds, undef, $iqn) = @a;
            my $sz = $s->zsize($me, $ds);
            my $need = $arg->('--size');
            return $fail->(3, "the LUN of $ds is $sz MiB, the grow is to $need") if defined $need && mib($need) > $sz;
            return $ok->(sprintf "LUN-SIZE %s iqn=%s backstore=b volsize=%d lio=-\n", $ds, $iqn, $sz * 1048576);
        }
        if ($script eq 'leg-rescan') {
            return $ok->("PROBE leg-rescan 1\n") if $flag->('--probe');
            my ($host, $ds) = $s->vol_of($a[0]);
            my $sz = $s->zsize($host, $ds);
            my $need = $arg->('--size');
            return $fail->(3, "the leg $a[0] does not present the new size yet") if defined $need && mib($need) > $sz;
            $s->{seen}{ $a[0] } = $sz;
            return $ok->(sprintf "LEG-RESCAN %s dev=sdb bytes=%d was=0\n", $a[0], $sz * 1048576);
        }
        if ($script eq 'vm-disk-resize') {
            return $ok->("PROBE vm-disk-resize 2\n") unless $s->{old_resize} || !$flag->('--probe');
            return { rc => 2, stdout => '', stderr => "usage: vm-disk-resize <vm> <source>\n" } if $s->{old_resize} && $flag->('--probe');
            push @{ $s->{vmres} }, "@a";
            # the node's own last line: the size of the device behind the guest's disk (the md array less its metadata, or the volume)
            my ($vm, $src) = @a;
            my $bytes = $src =~ m{\A/dev/md/(.+)\z} ? ($s->arr_of($mac, $1) - 4) * 1048576 : $src =~ m{\A/dev/zvol/(.+)\z} ? $s->zsize($me, $1) * 1048576 : 0;
            $bytes = 2048 * 1048576 if $s->{guest_stale};    # the guest's disk did not take the new size
            return $ok->("VM-DISK $vm vda source=$src bytes=$bytes resized=yes\n");
        }
        if ($script eq 'mirror-grow') {
            return $ok->("PROBE mirror-grow 1\n") if $flag->('--probe');
            my $name = $a[0];
            return $fail->(3, "/dev/md/$name is not assembled on this node") unless $s->{mirror}{"$mac $name"};
            my @legs = grep { defined } map { $a[$_] eq '--leg' ? $a[ $_ + 1 ] : undef } 0 .. $#a;
            my $size = $arg->('--size');
            my $arr = $s->arr_of($mac, $name);
            my $seen = (sort { $a <=> $b } map { /^local:(.+)\z/ ? $s->zsize($me, $1) : ($s->{seen}{$_} // $s->start_of(($s->vol_of($_))[1] // '')) } @legs)[0];
            my $intend = defined $size ? ($arr < mib($size) ? 1 : 0) : ($seen > $arr ? 1 : 0);
            if ($flag->('--check')) {
                return $ok->("MIRROR-GROW-CHECK $name used_kib=" . $arr * 1024 . " need=no intend=no\n") unless $intend;
                return $fail->(3, "$name is degraded") if $s->{degraded};
                return $fail->(3, "$name is resyncing") if $s->{resync};
                return $ok->("MIRROR-GROW-CHECK $name used_kib=" . $arr * 1024 . " need=yes intend=yes\n");
            }
            return $fail->(3, "leg has not grown yet (the array keeps the smaller size)") if defined $size && $seen < mib($size);
            my $kib = sub { return ($_[0] - 4) * 1024 };    # the array is a little under the legs (md keeps room for its own metadata)
            return $ok->("MIRROR-GROW $name used_kib=" . $kib->($arr) . " was_kib=" . $kib->($arr) . " grown=no resync=no\n") if $seen <= $arr || $s->{md_stuck};
            return $fail->(3, "$name is degraded") if $s->{degraded};
            return $fail->(3, "$name is resyncing") if $s->{resync};
            $s->{arr}{"$mac $name"} = $seen;
            return $ok->("MIRROR-GROW $name grown=yes\n") if $s->{no_used_kib};    # a node on an older bundle
            return $ok->("MIRROR-GROW $name used_kib=" . $kib->($seen) . " was_kib=" . $kib->($arr) . " grown=yes resync=yes\n");
        }
        die "unreachable $script";
    }

    sub arr_of { my ($s, $mac, $name) = @_; return $s->{arr}{"$mac $name"} // $s->{start_by}{$name} // $s->{start_mib} }
}

# setup(%o): ($f, $wl, $sim): MoveFixture::setup with the GrowSim in the runner's place; the pool of every host says 100 GiB.
sub setup {
    my %o = @_;
    my $g = GrowSim->new;
    my ($f, $wl) = MoveFixture::setup(%o, sim => $g);
    $g->{out}{'storage-pool-inspect'} = "lab\tsize\t100G\t0\t0\n";
    return ($f, $wl, $g);
}

# up($f, $wl, $name, %o): a tenant workload created and started (running), or only created and stopped (stopped => 1).
sub up {
    my ($f, $wl, $name, %o) = @_;
    my $def = TenantFixture::tdef($name, %o);
    if ($o{data}) {    # a second disk, kept (keep => 1) or not
        push @{ $def->{vms}[0]{disks} }, { name => 'data', size => $o{data}, ($o{keep} ? (keep => JSON::PP::true) : ()) };
    }
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', $name, MoveFixture::js($def));
    $wl->define($name, $text, as_tenant => 'acme');
    if ($o{data}) {    # the second disk does not start at 10G
        my $m = HPS::Capacity::size_mib($o{data});
        $f->{sim}{start_by}{"lab/enc/vm/$name-$name-vm-data"} = $m;
        $f->{sim}{start_by}{"$name-vm-data"} = $m;
    }
    for my $h ('sch-001', 'sch-002') {    # the volumes the create makes exist (what storage-zvol-list says)
        $f->{sim}{known}{"$h lab/enc/vm/$name-$name-vm-root"} = 10240;
        $f->{sim}{known}{"$h lab/enc/vm/$name-$name-vm-data"} = HPS::Capacity::size_mib($o{data}) if $o{data};
    }
    $wl->run('create', $name);
    $wl->run('start', $name);
    $wl->run('stop', $name) if $o{stopped};
    $f->{sim}->reset;
    return MoveFixture::def_of($wl, $name);
}

# disk_mib($wl, $tenant): the disk the tenant is counted as using (every leg).
sub disk_mib { my ($wl, $tenant) = @_; return HPS::Capacity::usage(HPS::Capacity::definitions($wl), $tenant)->{disk_mib} }

sub grown_to { my ($f, $n, $vm, $d) = @_; return MoveFixture::rec_of($f, $n)->{vms}{$vm}{disks}{$d}{grown_to} }

1;
