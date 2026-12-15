package HPS::Roles;
# The roles of a host and whether an audited machine can take each (docs/OPERATOR.md, "Adopt, audit, role").
# evaluate(\%facts) takes HPS::AuditFacts::facts() and gives one row per role the product knows:
#   {role, name, type, profiles, via, available, eligible, checked, why, source}
# available   the product builds the role (0: designed in the original code or named by the owner, not built)
# eligible    the machine's audited facts allow the role (always 0 for a role that is not available)
# checked     0 when the audit does not hold the fact the rule needs (eligible is then 1 and why says so)
# source      the file and lines the rule is derived from
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();

use constant MIB => 1048576;
# bootstrap/scripts/boot-disk-layout:74-78 and 227-231: the smallest boot disk leaves MIN_STATE_MIB (16384) after
# BIOS 1 + ESP 512 + boot 8192 + persist 1024 + 2 MiB of table.
use constant LAYER_MIN_MIB => 1 + 512 + 8192 + 1024 + 2 + 16384;

sub _gib ($bytes) { return sprintf('%.1f GiB', $bytes / (1024**3)) }

# [role, name, type word, profiles, via, available, rule]
my @ROLES = (
    [ 'sch',  'Storage host',          'SCH',  ['STARTER'],         'assign', 1, \&_sch ],
    [ 'tch',  'Compute host (KVM)',    'TCH',  ['STARTER'],         'assign', 1, \&_virt ],
    [ 'base', 'Base host',             'BASE', ['STARTER'],         'assign', 1, \&_virt ],
    [ 'cnh',  'Container host (podman)', 'CNH', ['CONTAINER_HOST'], 'assign', 1, \&_cnh ],
    [ 'bld',  'Image builder',         'BLD',  ['BUILDER'],         'assign', 1, \&_bld ],
    [ 'bsl',  'Layer host (boot disk)', 'BSL', [],                  'add',    1, \&_bsl ],
    [ 'tch-docker', 'Docker host',     'TCH',  [],                  'none',   0, undef,
      'not available: the original configure menu named a Docker profile of the compute host (boot_TCH_DOCKER) and nothing builds it; the container host runs podman' ],
    [ 'drh',  'Disaster recovery host', 'DRH', [],                  'none',   0, undef,
      'not designed yet' ],
);

my %SOURCE = (
    sch  => 'lib/perl/HPS/Storage.pm:224-245 (a pool is made of 1 to 4 whole /dev/disk/by-id disks); docs/OPERATOR.md "storage host"',
    tch  => 'node-manager/nixos-26/scripts/vm-define:846 (every guest is a KVM domain); lib/starter/nixos.roles:27 (libvirt, qemu)',
    base => 'node-manager/nixos-26/scripts/vm-define:846; lib/starter/nixos.roles:31 (the base runs guests as a compute host does)',
    cnh  => 'docs/CONTAINER-HOST.md:3-8 (podman and the node base; metal and guests alike)',
    bld  => 'docs/BUILDER.md:21-27 (one persistent disk, formatted by builder-disk-prepare)',
    bsl  => 'bootstrap/scripts/boot-disk-layout:74-78 and 227-231 (the boot disk must leave 16384 MiB for the state volume); :214-217 (a pool label is refused)',
    'tch-docker' => 'lib/functions.d/ipxe-menu-functions.sh:339 (boot_TCH_DOCKER, the original menu item)',
    drh  => 'lib/functions.d/ipxe-menu-functions.sh:342-345 (the original menu item); lib/perl/HPS/Onboard.pm:33 (accepted as a word, no profile or image)',
);

sub _sch ($f) {
    return (undef, 'the audit holds no disk list') unless $f->{sections}{block};
    my $n = $f->{data_disk_count};
    return (1, "$n whole disk" . ($n == 1 ? '' : 's') . ' for a pool (largest ' . _gib($f->{largest_data_disk_bytes}) . ')') if $n;
    my $all = $f->{disk_count};
    return (0, $all ? "no disk a pool may use: the $all disk" . ($all == 1 ? ' is' : 's are') . ' read-only, removable or on USB'
                    : 'no disk: a storage host needs at least one whole disk for its pool');
}

sub _virt ($f) {
    my $v = $f->{cpu}{virt};
    return (undef, 'the audit holds no CPU flags') unless defined $v;
    return $v ? (1, 'hardware virtualisation is available (vmx or svm)')
              : (0, 'no hardware virtualisation (neither vmx nor svm in the CPU flags): guests are KVM and cannot run');
}

sub _cnh ($f) { return (1, 'runs containers; no hardware fact is required') }

sub _bld ($f) {
    return (undef, 'the audit holds no disk list') unless $f->{sections}{block};
    return $f->{data_disk_count} ? (1, 'a local disk for builds and the repository (' . _gib($f->{largest_data_disk_bytes}) . ')')
                                 : (0, 'no disk: the builder keeps its store and the site repository on a local disk');
}

sub _bsl ($f) {
    return (undef, 'the audit holds no disk list') unless $f->{sections}{block};
    my $need = LAYER_MIN_MIB * MIB;
    my @ok = grep { $_->{data_candidate} && $_->{size_bytes} >= $need && !grep({ /zfs|zpool/ } @{ $_->{content} }) } @{ $f->{disks} };
    return (1, 'a boot disk of ' . _gib($ok[0]{size_bytes}) . ' (the layer needs ' . _gib($need) . ')') if @ok;
    my ($big) = sort { $b <=> $a } map { $_->{size_bytes} // 0 } grep { $_->{data_candidate} } @{ $f->{disks} };
    return (0, 'no disk of ' . _gib($need) . ' or more for the layer (the state volume needs 16 GiB beyond the boot partitions)'
        . ($big ? '; the largest usable disk is ' . _gib($big) : '; the machine has no usable disk'));
}

# evaluate(\%facts): the rows, in the order above.
sub evaluate ($facts) {
    my ($T, $F) = (JSON::PP::true, JSON::PP::false);
    my @rows;
    for my $r (@ROLES) {
        my ($role, $name, $type, $profiles, $via, $avail, $rule, $why_na) = @$r;
        my %row = (role => $role, name => $name, type => $type, profiles => $profiles, via => $via,
            available => $avail ? $T : $F, source => $SOURCE{$role});
        if (!$avail) {
            @row{qw(eligible checked why)} = ($F, $F, $why_na);
        }
        else {
            my ($ok, $why) = $rule->($facts);
            if (!defined $ok) { @row{qw(eligible checked why)} = ($T, $F, "not checked: $why") }
            else              { @row{qw(eligible checked why)} = ($ok ? $T : $F, $T, $why) }
        }
        push @rows, \%row;
    }
    return @rows;
}

# The role rows that a TYPE word names: SCH,TCH names sch and tch.
sub rows_for_type ($rows, $type) {
    my %want = map { $_ => 1 } grep { length } split /,/, ($type // '');
    return grep { $want{ $_->{type} } && $_->{role} ne 'tch-docker' } @$rows;
}

sub role_names () { return map { $_->[0] } @ROLES }

1;
