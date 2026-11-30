package HPS::Allocation;
# The allocation of a tenant (docs/TENANTS.md): the share of the cluster a tenant
# may use, set by the cluster operator and held at define. Stored as the cluster
# key tenant_allocation_<tenant>, a JSON object:
#
#   { mem_mib, vcpus, disk_gib, workloads, nets => [layout network names],
#     segments => how many VXLAN segments the tenant may make itself (0 when not given; HPS::Segment),
#     hosts => [the compute hosts of the tenant's workloads, one or several, distinct] (optional; HPS::Placement
#       chooses among them at tenant define when there are several). An allocation stored with the older scalar
#       host reads as hosts => [host]; hosts() is the one accessor and nothing is rewritten,
#     labels => [the labels the tenant may ask for in a definition's needs (HPS::Labels), distinct] (optional; absent when none),
#     disk_hosts => [one or two storage hosts that hold the copies of every disk] (optional),
#     single_copy => 1 when the operator chose one copy (optional), set_at, set_by }
#
# Where a tenant's disks go is the operator's choice, made once and stated: two disk_hosts (every
# disk is mirrored across them, so the guest sees one ordinary disk that is already mirrored) or one
# disk host with single_copy. A disk host that is the compute host gives a local leg there (it needs a
# pool of its own); any other gives a remote leg HPS makes at create. With several compute hosts every disk
# host is a storage host that is none of them: all copies are remote. single_copy alone, with a host,
# names that host as the one disk host. An allocation with none of these (one stored before the choice
# existed) is read as it is: placement() says "unchosen" and a tenant define under it is refused. It is
# never read as either answer.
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
use HPS::Labels ();

my $NAME_RE = qr/\A[a-z][a-z0-9-]{0,31}\z/;
my $HOST_RE = qr/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,62}\z/;
# The most compute hosts one allocation names.
our $HOSTS_MAX = 16;
# A network name: up to 40 characters (a vxlan segment <tenant>-<short>); hand-written networks are shorter.
my $NET_RE  = qr/\A[a-z][a-z0-9-]{0,39}\z/;

# figure => [min, max, what]
our %FIGURES = (
    mem_mib   => [ 256, 16_777_216, 'memory in MiB' ],
    vcpus     => [ 1,   4096,       'virtual CPUs' ],
    disk_gib  => [ 1,   1_048_576,  'disk in GiB, counted per leg' ],
    workloads => [ 1,   10_000,     'workloads' ],
);
# segments is a figure of its own: 0 is a value (the default), not a refusal.
our @SEGMENTS_RANGE = (0, 1000);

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
    my $seg = defined $in->{segments} ? $in->{segments} : 0;
    _fail('refused', "segments (VXLAN segments the tenant may make) must be a whole number $SEGMENTS_RANGE[0] to $SEGMENTS_RANGE[1]")
        unless !ref $seg && $seg =~ /\A(?:0|[1-9][0-9]*)\z/ && $seg >= $SEGMENTS_RANGE[0] && $seg <= $SEGMENTS_RANGE[1];
    $out{segments} = $seg + 0;
    my $nets = $in->{nets};
    _fail('refused', 'nets must be a non-empty list of network names') unless ref $nets eq 'ARRAY' && @$nets;
    my %seen;
    for my $n (@$nets) {
        _fail('refused', "nets holds a value that is not a network name ($NET_RE)") unless defined $n && !ref $n && $n =~ $NET_RE;
        if (exists $o{layout}) {
            my $l = ref $o{layout} eq 'HASH' ? $o{layout}{$n} : undef;
            _fail('refused', "network '$n' is not in the cluster's network_layout") unless ref $l eq 'HASH' && defined $l->{bridge};
            _fail('refused', "network '$n' is a fabric (emulated switch): a tenant cannot attach to it") if ($l->{kind} // '') eq 'fabric';
        }
        $seen{$n} = 1;
    }
    $out{nets} = [ sort keys %seen ];
    my @hosts;
    if (defined $in->{hosts}) {
        _fail('refused', 'give the compute host as host or as hosts, not both') if defined $in->{host};
        _fail('refused', "hosts is a list of one to $HOSTS_MAX compute hosts") unless ref $in->{hosts} eq 'ARRAY' && @{ $in->{hosts} } >= 1 && @{ $in->{hosts} } <= $HOSTS_MAX;
        my %dup;
        for my $h (@{ $in->{hosts} }) {
            _fail('refused', "a compute host must be a host name or MAC ($HOST_RE)") unless defined $h && !ref $h && $h =~ $HOST_RE;
            _fail('refused', "the compute host '$h' is given twice") if $dup{$h}++;
            push @hosts, "$h";
        }
    }
    elsif (defined $in->{host}) {
        _fail('refused', "host must be a host name or MAC ($HOST_RE)") unless !ref $in->{host} && $in->{host} =~ $HOST_RE;
        @hosts = ("$in->{host}");
    }
    $out{hosts} = [@hosts] if @hosts;
    my $labels = $in->{labels};
    if (defined $labels) {
        _fail('refused', "labels must be a list of labels ($HPS::Labels::RULE)") unless ref $labels eq 'ARRAY';
        my %lseen;
        for my $l (@$labels) {
            _fail('refused', "the allocation holds a value that is not a label ($HPS::Labels::RULE)") unless HPS::Labels::valid($l);
            _fail('refused', "the label '$l' is given twice") if $lseen{$l}++;
        }
        $out{labels} = [ sort keys %lseen ] if %lseen;
    }
    my $single = $in->{single_copy};
    $single = ($single ? 1 : 0) if JSON::PP::is_bool($single);
    _fail('refused', 'single_copy is 1, or left out') if defined $single && (ref $single || $single !~ /\A[01]\z/);
    $single = undef unless $single;
    my $dh = $in->{disk_hosts};
    if (defined $dh) {
        _fail('refused', 'the disk hosts are one or two storage hosts') unless ref $dh eq 'ARRAY' && @$dh >= 1 && @$dh <= 2;
        my %seen;
        for my $h (@$dh) {
            _fail('refused', "a disk host must be a host name or MAC ($HOST_RE)") unless defined $h && !ref $h && $h =~ $HOST_RE;
            _fail('refused', "the disk host '$h' is given twice: the two copies of a disk are on two hosts") if $seen{$h}++;
        }
        _fail('refused', 'disk hosts need the compute host (host) too') unless @hosts;
        if (@hosts > 1) {
            my %compute = map { $_ => 1 } @hosts;
            for my $h (@$dh) {
                _fail('refused', "the disk host '$h' is also a compute host: with several compute hosts every copy is on a storage host that is none of them") if $compute{$h};
            }
        }
        $dh = [ map {"$_"} @$dh ];
    }
    _fail('refused', 'single copy alone means one copy on the compute host, and the allocation has several compute hosts: name a storage host as the disk host, or give one compute host')
        if !defined $dh && $single && @hosts > 1;
    $dh = [ $hosts[0] ] if !defined $dh && $single && @hosts == 1;    # single copy alone: on the compute host
    if (defined $dh) {
        _fail('refused', 'two disk hosts are a mirror: give one disk host with single copy, or two disk hosts, not single copy with two') if @$dh == 2 && $single;
        _fail('refused', 'one disk host is a single copy: say so with single copy, or give two disk hosts to mirror') if @$dh == 1 && !$single;
        $out{disk_hosts} = $dh;
    }
    $out{single_copy} = 1 if $single;
    _fail('refused', 'say where the copies of the disks go (two disk hosts to mirror) or that there is one copy (single copy)')
        if $o{require_choice} && !defined $out{disk_hosts} && !$out{single_copy};
    return \%out;
}

# placement(\%allocation): how the disks of the tenant's workloads are placed:
# {mode => 'mirrored', hosts => [A, B]}, {mode => 'single-copy', hosts => [A]} or {mode => 'unchosen',
# hosts => []} (an allocation stored before the choice existed). Never dies.
sub placement ($a) {
    return { mode => 'unchosen', hosts => [] } unless ref $a eq 'HASH';
    my @h = ref $a->{disk_hosts} eq 'ARRAY' ? @{ $a->{disk_hosts} } : ();
    return { mode => 'mirrored', hosts => [@h] } if @h == 2 && !$a->{single_copy};
    return { mode => 'single-copy', hosts => (@h ? [@h] : [ (hosts($a))[0] // () ]) } if $a->{single_copy};
    return { mode => 'unchosen', hosts => [] };
}

# hosts(\%allocation): the compute hosts, in the order stored: hosts, else the older scalar host, else none.
# The one accessor: nothing else reads host or hosts directly.
sub hosts ($a) {
    my @h;
    if (ref $a eq 'HASH') {
        if (ref $a->{hosts} eq 'ARRAY') { @h = @{ $a->{hosts} } }
        elsif (defined $a->{host} && !ref $a->{host}) { @h = ("$a->{host}") }
    }
    return @h;    # in scalar context, how many
}

# labels(\%allocation): the labels the tenant may ask for, sorted; none for an allocation without them.
sub labels ($a) {
    my @l = ref $a eq 'HASH' && ref $a->{labels} eq 'ARRAY' ? sort @{ $a->{labels} } : ();
    return @l;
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
