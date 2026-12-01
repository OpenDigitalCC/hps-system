#!/usr/bin/env perl
# network_layout on a trunk port: a provisioning network with uplink boot may carry vlan and untagged
# (keep|drop); the messages are plain, and the same VLAN number on the provisioning network and on any
# other network is refused.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterConfig;

sub prov {
    my (%f) = @_;
    my %n = (cidr => '10.100.1.0/24', bridge => 'br-prov', purpose => 'provisioning', uplink => 'boot', %f);
    return \%n;
}
sub layout { return JSON::PP->new->canonical->encode({ @_ }) }
sub check  { return scalar HPS::ClusterConfig::validate_layout(layout(@_)) }

# accepted
is(check(prov => prov()),                                    undef, 'uplink boot with no vlan, as before');
is(check(prov => prov(vlan => undef)),                       undef, 'vlan null, as before');
is(check(prov => prov(vlan => 110)),                         undef, 'uplink boot with a vlan');
is(check(prov => prov(vlan => 110, untagged => 'keep')),     undef, 'untagged keep');
is(check(prov => prov(vlan => 110, untagged => 'drop')),     undef, 'untagged drop');
is(check(prov => prov(vlan => 4094)),                        undef, 'vlan 4094');
is(check(prov => prov(vlan => 1)),                           undef, 'vlan 1');

# coexistence: an ordinary VLAN network and the provisioning VLAN
is(check(prov => prov(vlan => 110),
         odoo => { cidr => '10.40.0.0/24', vlan => 40, bridge => 'br-odoo', purpose => 'workload' }),
   undef, 'an ordinary VLAN network next to the provisioning VLAN');

# refused, with plain messages
like(check(prov => prov(vlan => 110, untagged => 'maybe')),  qr/network 'prov': untagged must be "keep" or "drop"/, 'untagged that is neither');
like(check(prov => prov(untagged => 'keep')),                qr/network 'prov': untagged is only for a provisioning network that has a vlan/, 'untagged without a vlan');
like(check(prov => prov(vlan => undef, untagged => 'drop')), qr/untagged is only for a provisioning network that has a vlan/, 'untagged with a null vlan');
like(check(prov => prov(vlan => 110, untagged => ['drop'])), qr/untagged must be "keep" or "drop"/, 'untagged that is not a word');
like(check(prov => prov(vlan => 110, nic => '52:54:00:aa:bb:cc')), qr/uplink boot .* takes no nic/, 'a nic with uplink boot');
like(check(prov => prov(vlan => 0)),                         qr/vlan must be 1 to 4094/, 'vlan 0');
like(check(prov => prov(vlan => 4095)),                      qr/vlan must be 1 to 4094/, 'vlan 4095');
like(check(prov => prov(vlan => 'x')),                       qr/vlan must be 1 to 4094/, 'vlan that is not a number');
like(check(flat => { cidr => '10.42.0.0/24', bridge => 'br-flat', purpose => 'workload', untagged => 'keep' }),
     qr/network 'flat': untagged is only for a provisioning network with uplink boot and a vlan/, 'untagged on a workload network');
like(check(flat => { cidr => '10.42.0.0/24', vlan => 42, bridge => 'br-flat', purpose => 'workload', untagged => 'drop' }),
     qr/untagged is only for a provisioning network with uplink boot and a vlan/, 'untagged on a workload network with a vlan');
like(check(p2 => { cidr => '10.45.0.0/24', vlan => 45, bridge => 'br-p2', purpose => 'provisioning', untagged => 'keep' }),
     qr/untagged is only for a provisioning network with uplink boot and a vlan/, 'untagged on a provisioning network without uplink boot');
like(check(prov => prov(vlan => 110), clash => { cidr => '10.43.0.0/24', vlan => 110, bridge => 'br-clash', purpose => 'workload' }),
     qr/network '(?:prov|clash)': vlan 110 is also used by '(?:prov|clash)'/, 'the same VLAN number for provisioning and for another network');
like(check(prov => prov(vlan => 110), aaa => { cidr => '10.43.0.0/24', vlan => 110, bridge => 'br-aaa', purpose => 'storage' }),
     qr/vlan 110 is also used by/, 'the same VLAN number, the other network sorting first');
like(check(prov => prov(vlan => 110, bridge => 'br-x'), x => { cidr => '10.43.0.0/24', bridge => 'br-x', purpose => 'workload' }),
     qr/bridge 'br-x' is also used by another network/, 'the same bridge is still refused');
like(check(fab => { kind => 'fabric', purpose => 'emulated-switch', bridge => 'br-fab', untagged => 'keep' }),
     qr/untagged is only for/, 'untagged on a fabric network');

done_testing;
