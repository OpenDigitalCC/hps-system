package SegmentFixture;
# Shared setup for the segment tests: TenantFixture's registry (sch-001, sch-002, tch-001) with three
# transit hosts (tch-001 to tch-003, NixOS, addresses on 10.11.0.0/24), a layout with the VLAN networks
# mgmt and db, a transit network and one hand-written vxlan network, and a fake runner that can fail per
# host and script.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use TenantFixture;

our $TRANSIT = { cidr => '10.11.2.0/24', vlan => 112, bridge => 'br-transit', purpose => 'transit' };
our %TCH = ('525400000003' => [ 'tch-001', '10.11.0.12' ], '525400000012' => [ 'tch-002', '10.11.0.13' ], '525400000013' => [ 'tch-003', '10.11.0.14' ]);

package HostCE {
    # call(): ok unless fail{"<mac> <script>"} = [rc, stderr]; records every call.
    sub new { return bless { calls => [], fail => {} }, shift }
    sub call {
        my ($s, %c) = @_;
        push @{ $s->{calls} }, { %c };
        my $x = $s->{fail}{"$c{mac} $c{script}"};
        return { rc => $x->[0], stdout => '', stderr => $x->[1] } if $x;
        return { rc => 0, stdout => "$c{script}: done\n", stderr => '' };
    }
    sub calls { return @{ $_[0]{calls} } }
    sub reset { $_[0]{calls} = []; return }
}

# setup(): ($f, $wl, $tmp, \%env) as TenantFixture::setup, plus the transit hosts and the layout.
sub setup {
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    my $reg = $f->{reg};
    for my $m (sort keys %TCH) {
        my ($name, $ip) = @{ $TCH{$m} };
        $reg->host_set($m, 'STATE', 'NETWORK_BOOT');
        $reg->host_set($m, 'HOSTNAME', $name);
        $reg->host_set($m, 'TYPE', 'TCH');
        $reg->host_set($m, 'os_id', 'x86_64:nixos:26.05');
        $reg->host_set($m, 'IP', $ip);
        $reg->host_set($m, 'NETMASK', '255.255.255.0');
    }
    $reg->cluster_set('lab', 'network_cidr', '10.11.0.0/24');
    $reg->cluster_set('lab', 'network_layout', { %{ StorageFixture::layout() }, transit => $TRANSIT,
        client => { kind => 'vxlan', vni => 1100, over => 'transit', bridge => 'br-client', purpose => 'workload' } });
    return ($f, $wl, $tmp, $env);
}

1;
