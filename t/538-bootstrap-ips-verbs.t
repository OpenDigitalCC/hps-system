#!/usr/bin/env perl
# hps-bootstrap ips-net, ips-image and ips-seed: the registry, the cluster and the files this boot server publishes decide the
# arguments, the node scripts bootstrap-ips-net, bootstrap-ips-image and bootstrap-ips-seed run through ctrl-exec (a stub of hps-run.sh
# here). Refusals before any call: not a BSL host, no host, bad values, no archive, no image name, --empty.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use HPS::Registry;
use HPS::Bootstrap::Deploy;

my $root = tempdir('bips.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
my $cnh = "$root/res/packages/cnh";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", $cnh);
sub spew { my ($f, $t) = @_; open(my $h, '>', $f) or die "$f: $!"; print {$h} $t; close $h }
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->cluster_set('c1', 'network_dhcp_iface', 'br-prov');
$reg->cluster_set('c1', 'network_cidr', '192.0.2.0/24');
$reg->cluster_set('c1', 'network_layout', '{"wl":{"cidr":"198.51.100.0/24","bridge":"br-wl","vlan":null,"purpose":"workload"}}');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);
spew("$root/cfg/GENERATION", "42\n");

# two archives: a docker-format one that names its image, an older plain one that does not
my $w = "$root/work";
make_path($w);
spew("$w/manifest.json", '[{"Config":"c.json","RepoTags":["localhost/hps-container:abc123"],"Layers":[]}]');
is(system('tar', '-cf', "$cnh/hps-container-abc123.tar", '-C', $w, 'manifest.json'), 0, 'a docker-format archive is made');
spew("$w/other", "not a docker archive\n");
is(system('tar', '-cf', "$cnh/hps-container-0f0f.tar", '-C', $w, 'other'), 0, 'a plain archive is made');
my %sha;
for my $id (qw(abc123 0f0f)) {
    open(my $in, '<', "$cnh/hps-container-$id.tar") or die; binmode $in; local $/; my $d = <$in>; close $in;
    $sha{$id} = sha256_hex($d);
    spew("$cnh/hps-container-$id.tar.sha256", "$sha{$id}  hps-container-$id.tar\n");
}
utime(1000, 1000, "$cnh/hps-container-0f0f.tar");
utime(2000, 2000, "$cnh/hps-container-abc123.tar");
spew("$cnh/hps-container-dead.tar", "no sha256 beside it\n");
utime(3000, 3000, "$cnh/hps-container-dead.tar");

my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => ($main::RC // 0), stdout => "IPS dry\n", stderr => '' } }
}
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new);
sub refused {
    my ($code, $re, $what, $sub) = @_;
    my $n = @calls;
    my $ok = eval { $sub->(); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH', "refused: $what");
    is($e->{code}, $code, "$what: exit $code") if ref $e eq 'HASH';
    like($e->{msg}, $re, "$what: the message names it") if ref $e eq 'HASH';
    is(scalar @calls, $n, "$what: no call reached the host");
}

# ---- ips-net
my $r = $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.5/24');
is($calls[0]{script}, 'bootstrap-ips-net', 'ips-net runs the node script bootstrap-ips-net');
is("@{ $calls[0]{args} }", '--bridge br-ips --address 10.9.0.5/24 --dhcp-ip 192.0.2.5 --dhcp-iface br-prov', 'a dry run: the bridge, the address and the cluster\'s two values; no --apply');
$r = $d->ips_net(host => '52:54:00:aa:bb:01', bridge => 'br-prov', address => '192.0.2.5/24', service_address => 1, apply => 1);
is("@{ $calls[1]{args} }", '--bridge br-prov --address 192.0.2.5/24 --dhcp-ip 192.0.2.5 --dhcp-iface br-prov --service-address --apply', '--service-address and --apply are passed');
$r = $d->ips_net(host => 'bsl1', default => 1);
is("@{ $calls[2]{args} }", '--default', '--default is a call of its own');
refused(3, qr/not a bootstrap layer host/, 'ips-net on a TCH host', sub { $d->ips_net(host => 'tch1', bridge => 'br-ips', address => '10.9.0.5/24') });
refused(4, qr/no host named nobody/, 'ips-net on no host', sub { $d->ips_net(host => 'nobody', bridge => 'br-ips', address => '10.9.0.5/24') });
refused(2, qr/--bridge is br-NAME/, 'a bridge that is not br-NAME', sub { $d->ips_net(host => 'bsl1', bridge => 'eth0', address => '10.9.0.5/24') });
refused(2, qr/--address is a\.b\.c\.d\/prefix/, 'an address with no prefix', sub { $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.5') });
refused(2, qr/--address is a\.b\.c\.d\/prefix/, 'an octet over 255', sub { $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.256/24') });
refused(2, qr/--address is a\.b\.c\.d\/prefix/, 'a prefix of 31', sub { $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.5/31') });
refused(2, qr/--bridge and --address are required/, 'neither bridge nor address', sub { $d->ips_net(host => 'bsl1') });
refused(2, qr/--default takes no/, '--default with a bridge', sub { $d->ips_net(host => 'bsl1', default => 1, bridge => 'br-ips') });
refused(3, qr/is the bridge of the cluster network 'wl'/, 'the bridge of a cluster network', sub { $d->ips_net(host => 'bsl1', bridge => 'br-wl', address => '10.9.0.5/24') });

# ---- ips-image
my $n = @calls;
$r = $d->ips_image(host => 'bsl1');
is($calls[$n]{script}, 'bootstrap-ips-image', 'ips-image runs bootstrap-ips-image');
is($r->{archive}, 'abc123', 'the newest published archive is used (an archive with no .sha256 is not published)');
is($r->{image}, 'localhost/hps-container:abc123', 'the image name is read from the docker-format archive, without loading it');
my $size = -s "$cnh/hps-container-abc123.tar";
is("@{ $calls[$n]{args} }", "--archive-url http://192.0.2.5/packages/cnh/hps-container-abc123.tar --sha256 $sha{abc123} --size $size --image localhost/hps-container:abc123", 'a dry run: the URL, the published sha256, the size, the image');
$r = $d->ips_image(host => 'bsl1', archive => '0f0f', image => 'hps-ips:1', apply => 1);
is("@{ $calls[-1]{args} }", "--archive-url http://192.0.2.5/packages/cnh/hps-container-0f0f.tar --sha256 $sha{'0f0f'} --size " . (-s "$cnh/hps-container-0f0f.tar") . ' --image hps-ips:1 --apply', '--archive names an older one, --image is given, --apply is passed');
refused(2, qr/cannot be read from the archive without loading it .*give --image NAME/, 'a plain archive with no --image', sub { $d->ips_image(host => 'bsl1', archive => '0f0f') });
refused(4, qr/hps-container-beef\.tar is not published/, 'an archive that is not published', sub { $d->ips_image(host => 'bsl1', archive => 'beef') });
refused(4, qr/hps-container-dead\.tar is not published/, 'an archive with no .sha256', sub { $d->ips_image(host => 'bsl1', archive => 'dead') });
refused(2, qr/hex id/, 'an archive id that is not hex', sub { $d->ips_image(host => 'bsl1', archive => '../x') });
refused(2, qr/--image is an image reference/, 'an image name in capitals', sub { $d->ips_image(host => 'bsl1', image => 'Hps') });
refused(3, qr/not a bootstrap layer host/, 'ips-image on a TCH host', sub { $d->ips_image(host => 'tch1') });

# ---- ips-seed
$n = @calls;
$r = $d->ips_seed(host => 'bsl1', from_replica => 1);
is($calls[$n]{script}, 'bootstrap-ips-seed', 'ips-seed runs bootstrap-ips-seed');
is("@{ $calls[$n]{args} }", '--from-replica --ips-generation 42 --max-behind 5', 'the boot server\'s generation at the time of the call goes with it; no tarball is published');
like($r->{system_note}, qr/packages\/cnh\/latest does not exist/, 'and the missing tarball is said');
# publish a tree: latest -> manifest -> hps-system.tar.gz
my $tb = "hps-system-0123456789abcdef.tar.gz";
spew("$cnh/$tb", "tree bytes\n");
my $tsha = sha256_hex("tree bytes\n");
my $man = qq({"schema":"hps-cnh-manifest/1","files":[{"path":"hps-system.tar.gz","url":"packages/cnh/$tb","sha256":"$tsha","size":11}]});
my $msha = sha256_hex($man);
spew("$cnh/manifest-$msha.json", $man);
spew("$cnh/latest", "$msha\n");
spew("$root/cfg/GENERATION", "44\n");
$r = $d->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 0, apply => 1);
is("@{ $calls[-1]{args} }", "--from-replica --ips-generation 44 --max-behind 0 --system-url http://192.0.2.5/packages/cnh/$tb --system-sha256 $tsha --system-size 11 --apply", 'the published tarball, its sha256 and size; --max-behind and --apply are passed');
ok(!exists $r->{system_note}, 'and nothing is said');
# a manifest with no checksum, a tarball that is gone
spew("$cnh/manifest-$msha.json", $man =~ s/"sha256":"[0-9a-f]+",//r);
$r = $d->ips_seed(host => 'bsl1', from_replica => 1);
unlike("@{ $calls[-1]{args} }", qr/--system-url/, 'a manifest that gives the tarball no sha256 seeds no hps-system');
like($r->{system_note}, qr/no sha256 or size/, 'and says why');
spew("$cnh/manifest-$msha.json", $man);
unlink "$cnh/$tb";
$r = $d->ips_seed(host => 'bsl1', from_replica => 1);
like($r->{system_note}, qr/is not in packages\/cnh/, 'a tarball that is gone (pruned) is said');
refused(3, qr/an empty start is not made by this verb.*--new-cluster NAME/, 'ips-seed --empty', sub { $d->ips_seed(host => 'bsl1', empty => 1) });
refused(2, qr/--from-replica or --new-cluster is required/, 'no source', sub { $d->ips_seed(host => 'bsl1') });
refused(2, qr/--max-behind is a number/, 'a max-behind that is not a number', sub { $d->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 'x') });
refused(3, qr/not a bootstrap layer host/, 'ips-seed on a TCH host', sub { $d->ips_seed(host => 'tch1', from_replica => 1) });
spew("$root/cfg/GENERATION", "forty-four\n");
refused(4, qr/generation cannot be read/, 'a boot server whose generation cannot be read', sub { $d->ips_seed(host => 'bsl1', from_replica => 1) });

# ---- ips-seed --new-cluster: nothing of this boot server but its cluster's name and the subnets of its networks
spew("$cnh/$tb", "tree bytes\n");
spew("$cnh/manifest-$msha.json", $man);
spew("$root/cfg/GENERATION", "44\n");
$n = @calls;
$r = $d->ips_seed(host => 'bsl1', new_cluster => 'bsltest', dhcp_range => '10.77.0.100-10.77.0.199');
is($calls[$n]{script}, 'bootstrap-ips-seed', 'a new cluster runs bootstrap-ips-seed');
is("@{ $calls[$n]{args} }",
    "--new-cluster bsltest --own-cluster c1 --dhcp-range 10.77.0.100-10.77.0.199 --avoid 192.0.2.0/24 --avoid 198.51.100.0/24 --system-url http://192.0.2.5/packages/cnh/$tb --system-sha256 $tsha --system-size 11",
    'a dry run: the name, the name of this cluster, the given settings, the subnets of the provisioning network and of network_layout, the tarball; no generation, no --apply');
is($r->{new_cluster}, 'bsltest', 'the result names the cluster');
$r = $d->ips_seed(host => 'bsl1', new_cluster => 'bsltest', iface => 'br-ips', address => '10.77.0.1/24', dhcp_range => '10.77.0.100-10.77.0.199',
    domain => 'bsltest.hps', static_range => '10.77.0.10-10.77.0.50', replace => 1, apply => 1);
is("@{ $calls[-1]{args} }",
    "--new-cluster bsltest --own-cluster c1 --iface br-ips --address 10.77.0.1/24 --dhcp-range 10.77.0.100-10.77.0.199 --domain bsltest.hps --static-range 10.77.0.10-10.77.0.50 --replace --avoid 192.0.2.0/24 --avoid 198.51.100.0/24 --system-url http://192.0.2.5/packages/cnh/$tb --system-sha256 $tsha --system-size 11 --apply",
    'every setting, --replace and --apply are passed');
unlike("@{ $calls[-1]{args} }", qr/ips-generation|from-replica/, 'no generation of this boot server goes with it');
$n = @calls;
refused(3, qr/the name of the cluster of this boot server: a new cluster is never a twin/, 'a name equal to this cluster', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'c1') });
refused(3, qr/never a twin/, 'a name equal to this cluster in capitals', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'C1') });
refused(2, qr/--new-cluster is a DNS label/, 'a name that is no DNS label', sub { $d->ips_seed(host => 'bsl1', new_cluster => '1x') });
refused(2, qr/--new-cluster is a DNS label/, 'a name with two hyphens', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'a--b') });
refused(2, qr/--address is a\.b\.c\.d\/prefix/, 'an address with no prefix', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1', address => '10.77.0.1') });
refused(2, qr/--dhcp-range is <first>-<last>/, 'a range that is not two addresses', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1', dhcp_range => '10.77.0.1') });
refused(2, qr/--static-range is <first>-<last>/, 'a static range that is not two addresses', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1', static_range => 'a-b') });
refused(2, qr/--iface is an interface name/, 'an interface with a space', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1', iface => 'br 1') });
refused(2, qr/--domain is a DNS domain/, 'a domain with a space', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1', domain => 'a b') });
refused(2, qr/do not go together/, '--from-replica with --new-cluster', sub { $d->ips_seed(host => 'bsl1', from_replica => 1, new_cluster => 'x1') });
refused(2, qr/go with --new-cluster/, 'a new-cluster setting without --new-cluster', sub { $d->ips_seed(host => 'bsl1', from_replica => 1, iface => 'br-ips') });
refused(2, qr/go with --new-cluster/, '--replace without --new-cluster', sub { $d->ips_seed(host => 'bsl1', from_replica => 1, replace => 1) });
refused(3, qr/not a bootstrap layer host/, 'a new cluster on a TCH host', sub { $d->ips_seed(host => 'tch1', new_cluster => 'x1') });
unlink "$cnh/$tb";
refused(4, qr/none is published: the tarball .* is not in packages\/cnh/, 'no published tarball', sub { $d->ips_seed(host => 'bsl1', new_cluster => 'x1') });

# ---- ips-image --remove and ips-status
$n = @calls;
$r = $d->ips_image(host => 'bsl1', remove => 1);
is($calls[$n]{script}, 'bootstrap-ips-image', '--remove runs bootstrap-ips-image');
is("@{ $calls[$n]{args} }", '--remove', 'a dry run: --remove and nothing of the archive');
$r = $d->ips_image(host => 'bsl1', remove => 1, apply => 1);
is("@{ $calls[-1]{args} }", '--remove --apply', '--apply is passed');
refused(2, qr/--remove goes with no --archive or --image/, '--remove with --archive', sub { $d->ips_image(host => 'bsl1', remove => 1, archive => 'abc123') });
refused(2, qr/--remove goes with no --archive or --image/, '--remove with --image', sub { $d->ips_image(host => 'bsl1', remove => 1, image => 'x:1') });
refused(3, qr/not a bootstrap layer host/, '--remove on a TCH host', sub { $d->ips_image(host => 'tch1', remove => 1) });
$n = @calls;
$r = $d->ips_status(host => 'bsl1');
is($calls[$n]{script}, 'ips-status', 'ips-status runs the node script ips-status');
is(scalar @{ $calls[$n]{args} }, 0, 'with no argument');
refused(3, qr/not a bootstrap layer host/, 'ips-status on a TCH host', sub { $d->ips_status(host => 'tch1') });
refused(4, qr/no host named nobody/, 'ips-status on no host', sub { $d->ips_status(host => 'nobody') });

local $main::RC = 3;
$r = $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.5/24');
is($r->{rc}, 3, 'the exit code of the node script is returned');

done_testing;
