package HPS::Allocation;
# The allocation of a tenant (docs/TENANTS.md): the share of the cluster a tenant
# may use, set by the cluster operator and held at define. Stored as the cluster
# key tenant_allocation_<tenant>, a JSON object:
#
#   { mem_mib, vcpus, disk_gib, workloads, nets => [layout network names],
#     host => compute host of the tenant's workloads (optional),
#     mirror_host => storage host that holds the second copy of every disk (optional),
#     single_copy => 1 when the operator chose one copy (optional), set_at, set_by }
#
# Where a tenant's disks go is the operator's choice, made once and stated: mirror_host (every
# disk gets a local leg on host and a second leg on mirror_host, so the guest sees one ordinary
# disk that is already mirrored) or single_copy (one local leg on host). An allocation with
# neither (one stored before the choice existed) is read as it is: placement() says "unchosen"
# and a tenant define under it is refused. It is never read as either answer.
#
# disk_gib is what the cluster spends, counted per leg: a disk of 20G with two legs
# is 40 GiB (HPS::Capacity). A stored allocation that is not well formed is never
# read as "no allocation": get() dies, so every check that needs it refuses.
# Nothing here calls a node.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP ();
use HPS::Keysafe ();

my $NAME_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;
my $HOST_RE = qr/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,62}\z/;

# figure => [min, max, what]
our %FIGURES = (
    mem_mib   => [ 256, 16_777_216, 'memory in MiB' ],
    vcpus     => [ 1,   4096,       'virtual CPUs' ],
    disk_gib  => [ 1,   1_048_576,  'disk in GiB, counted per leg' ],
    workloads => [ 1,   10_000,     'workloads' ],
);

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

sub key ($tenant) { return "tenant_allocation_$tenant" }

# valid_figure($figure, $v): true for a whole number in the figure's range, as a plain value.
sub valid_figure ($figure, $v) {
    my $f = $FIGURES{$figure} or return 0;
    return defined $v && !ref $v && $v =~ /\A[1-9][0-9]*\z/ && $v >= $f->[0] && $v <= $f->[1] ? 1 : 0;
}

# normalise(\%in, layout => \%layout): the checked allocation (without set_at and set_by),
# or a refusal naming the figure. nets: a non-empty list of layout network names, each a
# plain (non-fabric) network when a layout is given.
sub normalise ($in, %o) {
    _fail('refused', 'the allocation must be an object') unless ref $in eq 'HASH';
    my %out;
    for my $k (sort keys %FIGURES) {
        my ($lo, $hi, $what) = @{ $FIGURES{$k} };
        _fail('refused', "$k ($what) must be a whole number $lo to $hi") unless valid_figure($k, $in->{$k});
        $out{$k} = $in->{$k} + 0;
    }
    my $nets = $in->{nets};
    _fail('refused', 'nets must be a non-empty list of network names') unless ref $nets eq 'ARRAY' && @$nets;
    my %seen;
    for my $n (@$nets) {
        _fail('refused', "nets holds a value that is not a network name ($NAME_RE)") unless defined $n && !ref $n && $n =~ $NAME_RE;
        if (exists $o{layout}) {
            my $l = ref $o{layout} eq 'HASH' ? $o{layout}{$n} : undef;
            _fail('refused', "network '$n' is not in the cluster's network_layout") unless ref $l eq 'HASH' && defined $l->{bridge};
            _fail('refused', "network '$n' is a fabric (emulated switch): a tenant cannot attach to it") if ($l->{kind} // '') eq 'fabric';
        }
        $seen{$n} = 1;
    }
    $out{nets} = [ sort keys %seen ];
    if (defined $in->{host}) {
        _fail('refused', "host must be a host name or MAC ($HOST_RE)") unless !ref $in->{host} && $in->{host} =~ $HOST_RE;
        $out{host} = "$in->{host}";
    }
    my $single = $in->{single_copy};
    $single = ($single ? 1 : 0) if JSON::PP::is_bool($single);
    _fail('refused', 'single_copy is 1, or left out') if defined $single && (ref $single || $single !~ /\A[01]\z/);
    $single = undef unless $single;
    my $mirror = $in->{mirror_host};
    if (defined $mirror) {
        _fail('refused', "the mirror host must be a host name or MAC ($HOST_RE)") unless !ref $mirror && $mirror =~ $HOST_RE;
        _fail('refused', 'give a mirror host or single copy, not both') if $single;
        _fail('refused', 'a mirror host needs the compute host (host) too') unless defined $out{host};
        _fail('refused', "the mirror host must differ from the compute host '$out{host}': a second copy on the same host protects nothing")
            if "$mirror" eq $out{host};
        $out{mirror_host} = "$mirror";
    }
    $out{single_copy} = 1 if $single;
    _fail('refused', 'say where the second copy of the disks goes (a mirror host) or that there is none (single copy)')
        if $o{require_choice} && !defined $out{mirror_host} && !$out{single_copy};
    return \%out;
}

# placement(\%allocation): how the disks of the tenant's workloads are placed:
# {mode => 'mirrored', hosts => [host, mirror_host]}, {mode => 'single-copy', hosts => [host]} or
# {mode => 'unchosen', hosts => []} (an allocation stored before the choice existed). Never dies.
sub placement ($a) {
    return { mode => 'unchosen', hosts => [] } unless ref $a eq 'HASH';
    return { mode => 'mirrored', hosts => [ grep { defined } @$a{qw(host mirror_host)} ] } if defined $a->{mirror_host};
    return { mode => 'single-copy', hosts => [ grep { defined } $a->{host} ] } if $a->{single_copy};
    return { mode => 'unchosen', hosts => [] };
}

# stored($rec): the allocation as stored, checked as strictly as a new one. Dies (refused)
# for a stored value that is not well formed.
sub _stored ($tenant, $rec) {
    my $bad = sub ($why) { _fail('refused', "the allocation of tenant $tenant is not readable ($why); the HPS operator must set it again") };
    $bad->('not an object') unless ref $rec eq 'HASH';
    my $a = eval { normalise($rec) } or $bad->(ref $@ ? $@->message : 'unreadable');
    $a->{set_at} = defined $rec->{set_at} && !ref $rec->{set_at} ? "$rec->{set_at}" : undef;
    $a->{set_by} = defined $rec->{set_by} && !ref $rec->{set_by} ? "$rec->{set_by}" : undef;
    return $a;
}

# get($reg, $cluster, $tenant): the allocation, or undef when the tenant has none. Dies when
# one is stored and unreadable.
sub get ($reg, $cluster, $tenant) {
    _fail('usage', 'a tenant name is needed') unless defined $tenant && $tenant =~ $NAME_RE;
    return unless $reg->cluster_exists($cluster, key($tenant));
    my $rec = eval { $reg->cluster_get_json($cluster, key($tenant)) };
    return _stored($tenant, $rec);
}

# tenants($reg, $cluster): the tenants that have an allocation, sorted.
sub tenants ($reg, $cluster) {
    my @t = sort map { /\Atenant_allocation_([a-z][a-z0-9-]{0,31})\z/ ? $1 : () } $reg->cluster_list($cluster);
    return @t;
}

# set($reg, $cluster, $tenant, \%allocation, at => stamp, by => name): store it.
sub set ($reg, $cluster, $tenant, $alloc, %o) {
    _fail('usage', 'a tenant name is needed') unless defined $tenant && $tenant =~ $NAME_RE;
    my $rec = { %$alloc, set_at => $o{at}, set_by => $o{by} };
    $reg->cluster_set($cluster, "tenant_allocation_$tenant", $rec);
    return $rec;
}

# unset($reg, $cluster, $tenant): remove it; true when there was one.
sub unset ($reg, $cluster, $tenant) {
    _fail('usage', 'a tenant name is needed') unless defined $tenant && $tenant =~ $NAME_RE;
    return 0 unless $reg->cluster_exists($cluster, key($tenant));
    $reg->cluster_unset($cluster, "tenant_allocation_$tenant");
    return 1;
}

1;
