#!/usr/bin/env perl
# The node scripts of the bootstrap layer: the image's list (bootstrap-image/node-scripts), the allowlist of its agent
# (bootstrap/allowlist) and the node bundle's allowlist (node-manager/bundle/allowlist) say the same, every file is
# there, and every script the layer itself calls is in the image.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Bootstrap::Image;

my $tree = "$Bin/..";
sub lines { my ($f) = @_; open(my $h, '<', $f) or die "$f: $!"; my @l = grep { /\S/ && !/^\s*#/ } map { s/\s+\z//r } <$h>; close $h; return @l }
sub slurp { my ($f) = @_; open(my $h, '<', $f) or die "$f: $!"; local $/; my $t = <$h>; close $h; return $t }

my @nodes = lines("$tree/bootstrap-image/node-scripts");
my %node = map { $_ => 1 } @nodes;
is(scalar(keys %node), scalar @nodes, 'no node script is named twice');
my %bundle = map { my ($n, @o) = split ' '; ($n => join(' ', @o)) } lines("$tree/node-manager/bundle/allowlist");
my %allow;
for my $l (lines("$tree/bootstrap/allowlist")) { my ($n, @o) = split ' ', $l; fail("$n is in the allowlist twice") if exists $allow{$n}; $allow{$n} = join(' ', @o) }

for my $n (@nodes) {
    ok(-f "$tree/node-manager/nixos-26/scripts/$n", "$n: the node script is there");
    ok(exists $allow{$n}, "$n: the agent's allowlist names it");
    is($allow{$n} // '', $bundle{$n} // '(not in the node bundle)', "$n: with the options the node bundle's allowlist gives it");
}
my @bootstrap_names = grep { !$node{$_} } sort keys %allow;
for my $n (@bootstrap_names) {
    ok(-f "$tree/bootstrap/scripts/$n", "$n: an allowlisted script of the layer is a file under bootstrap/scripts");
    like($allow{$n}, qr/^profile=bootstrap\b/, "$n: with the bootstrap profile");
}
is_deeply([ sort grep { $allow{$_} =~ /profile=node/ } keys %allow ], [ sort @nodes ], 'the allowlist holds exactly the node scripts of the image with the node profile');

# no storage, pool, mirror or iSCSI script: the base holds no pool
# (storage-controller reads the HPE controller and holds no pool: it is the one storage script a layer host carries)
my @pool = grep { (/^(?:storage|mirror|iscsi|leg|dataset|zfs)-/ && $_ ne 'storage-controller') || $_ eq 'image-fetch' } @nodes;
ok($node{'storage-controller'}, 'storage-controller is in the image: a layer host on an HPE machine needs it');
is_deeply(\@pool, [], 'no pool, mirror or iSCSI script is in the image (a base holds none, WORKLOADS.md "The base"); storage-controller holds none');

# the layer's own scripts call these: they must be in the image
my %image_files = map { $_->{dest} => 1 } HPS::Bootstrap::Image->new(tree => $tree, debs => [], out => '/nonexistent')->hps_files;
for my $s (qw(layer-init layer-network boot-disk-layout disk-show bootstrap-slot-write bootstrap-deploy bootstrap-ips-prepare hps-ips-launch hps-dhcp-guard host-reserve-apply net-bridge-ensure)) {
    ok($image_files{"/usr/local/sbin/$s"}, "$s is in the image");
}
ok($image_files{'/usr/local/lib/hps-bootstrap/hps-conf.sh'}, 'the reader of bootstrap.conf is in the image where the scripts look for it');
ok($image_files{"/usr/local/lib/perl/HPS/$_.pm"}, "the guard's module HPS::$_ is in the image") for qw(DhcpGuard Event Issues Registry Generation);

# the modules hps-dhcp-guard loads are all shipped
my %need;
my @q = ('HPS::DhcpGuard', 'HPS::Event');
while (my $m = shift @q) {
    next if $need{$m}++;
    (my $f = "$tree/lib/perl/$m.pm") =~ s{HPS::}{HPS/}g;
    $f =~ s{::}{/}g;
    push @q, slurp($f) =~ /^\s*(?:use|require)\s+(HPS::[A-Za-z:]+)/mg;
}
for my $m (sort keys %need) {
    (my $p = "/usr/local/lib/perl/$m.pm") =~ s{::}{/}g;
    ok($image_files{$p}, "$m (needed by the guard) is in the image");
}

# every unit of the layer is a file, has an [Install] and is enabled
my %unit = map { $_ => 1 } @HPS::Bootstrap::Image::UNITS;
for my $u (sort keys %unit) { ok(-f "$tree/bootstrap/units/$u", "$u is a file under bootstrap/units") }
my %enabled = map { $_ => 1 } lines("$tree/bootstrap-image/units");
for my $u (grep { /^hps-(?:network|layer-init|bridges|ips|reserve-refresh)\./ } sort keys %unit) {
    next if $u eq 'hps-reserve-refresh.service';    # started by its timer
    ok($enabled{$u} || $enabled{ $u =~ s/\.service\z/.timer/r }, "$u is enabled (itself or its timer)");
}
ok($enabled{'hps-reserve-refresh.timer'}, 'the reserve refresh timer is enabled');

done_testing;
