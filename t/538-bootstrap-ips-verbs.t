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
sub slurp { open(my $h, '<', $_[0]) or die "$_[0]: $!"; local $/; my $x = <$h>; close $h; return $x }
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->cluster_set('c1', 'network_dhcp_iface', 'br-prov');
$reg->cluster_set('c1', 'network_cidr', '192.0.2.0/24');
$reg->cluster_set('c1', 'network_layout', '{"prov":{"cidr":"192.0.2.0/24","bridge":"br-prov","purpose":"provisioning","uplink":"boot"},"wl":{"cidr":"198.51.100.0/24","bridge":"br-wl","vlan":null,"purpose":"workload"}}');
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
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => ($main::RC // 0), stdout => ($main::OUT // "IPS dry\n"), stderr => '' } }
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
# the layout names the provisioning network on the boot bridge (every cluster made with a layout): the cutover form is taken
{
    my $n = @calls;
    $d->ips_net(host => 'bsl1', bridge => 'br-prov', address => '192.0.2.5/24', service_address => 1);
    is("@{ $calls[$n]{args} }", '--bridge br-prov --address 192.0.2.5/24 --dhcp-ip 192.0.2.5 --dhcp-iface br-prov --service-address', 'the boot bridge of the layout is taken with --service-address');
}
refused(3, qr/is the bridge of the cluster network 'prov'/, 'the boot bridge of the layout without --service-address', sub { $d->ips_net(host => 'bsl1', bridge => 'br-prov', address => '10.9.0.5/24') });
refused(3, qr/is the bridge of the cluster network 'wl'/, 'another bridge of the layout with --service-address', sub { $d->ips_net(host => 'bsl1', bridge => 'br-wl', address => '10.9.0.5/24', service_address => 1) });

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

# ---- ips-seed: the code is the tarball of this boot server's own tree, made at the call; packages/cnh/latest is not consulted
make_path("$root/sys/scripts");
spew("$root/sys/scripts/run-hps.sh", "#!/bin/sh\n");
chmod 0755, "$root/sys/scripts/run-hps.sh";
spew("$root/sys/VERSION", "tree one\n");
make_path("$root/scratch");
my $ds = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new, system => "$root/sys", scratch => "$root/scratch");
sub cnh_files { opendir(my $dh, $cnh) or die; my @f = sort grep { !/\A\.\.?\z/ } readdir $dh; closedir $dh; return "@f" }
sub made_id { my @t = glob("$cnh/hps-system-*.tar.gz"); return \@t }
# a stale manifest that latest names: it must not be used
my $stale = "hps-system-0123456789abcdef.tar.gz";
spew("$cnh/$stale", "stale tree\n");
my $ssha = sha256_hex("stale tree\n");
my $man = qq({"schema":"hps-cnh-manifest/1","files":[{"path":"hps-system.tar.gz","url":"packages/cnh/$stale","sha256":"$ssha","size":11}]});
my $msha = sha256_hex($man);
spew("$cnh/manifest-$msha.json", $man);
spew("$cnh/latest", "$msha\n");
my $before = cnh_files();
$n = @calls;
$r = $ds->ips_seed(host => 'bsl1', from_replica => 1);
is($calls[$n]{script}, 'bootstrap-ips-seed', 'ips-seed runs bootstrap-ips-seed');
my ($url) = "@{ $calls[$n]{args} }" =~ m{--system-url http://192\.0\.2\.5/(packages/cnh/hps-system-[0-9a-f]{16}\.tar\.gz) };
ok($url, 'the dry run carries the URL of a tarball of the boot server\'s own tree');
unlike("@{ $calls[$n]{args} }", qr/\Q$stale\E|\Q$ssha\E/, 'and not the tarball latest names');
like("@{ $calls[$n]{args} }", qr/\A--from-replica --ips-generation 42 --max-behind 5 --system-url \S+ --system-sha256 [0-9a-f]{64} --system-size [1-9][0-9]*\z/, 'the form of the call, no --apply');
is(cnh_files(), $before, 'a dry run writes no tarball into packages/cnh');
is(scalar(@{ made_id() }), 1, '(only the stale one is there)');
like(join("\n", @{ $r->{notes} }), qr/code: hps-system-[0-9a-f]{16} of this boot server's own tree \Q$root\E\/sys .*a dry run writes no tarball/, 'and says what it would make');
my ($sha) = "@{ $calls[$n]{args} }" =~ /--system-sha256 ([0-9a-f]{64})/;
is($r->{code}, substr($sha, 0, 16), 'the result names the code id');
spew("$root/cfg/GENERATION", "44\n");
$r = $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 0, unfrozen_ok => 1, apply => 1);
my ($url2) = "@{ $calls[-1]{args} }" =~ m{--system-url http://192\.0\.2\.5/(packages/cnh/hps-system-[0-9a-f]{16}\.tar\.gz) --system-sha256 ([0-9a-f]{64}) --system-size ([1-9][0-9]*) --apply\z};
is($url2, $url, 'the apply names the same tarball the dry run named (the same tree)');
ok(-f "$root/res/$url2", 'and writes it into packages/cnh');
is(sha256_hex(do { open(my $in, '<', "$root/res/$url2") or die; binmode $in; local $/; <$in> }), $sha, 'its sha256 is the one sent');
like("@{ $calls[-1]{args} }", qr/--from-replica --ips-generation 44 --max-behind 0 /, '--max-behind and the generation go with it');
like(join("\n", @{ $r->{notes} }), qr/and written to packages\/cnh \(hps-cnh-publish --source-only; packages\/cnh\/latest is not used\)/, 'the apply says where it was written');
is(slurp("$cnh/latest"), "$msha\n", 'packages/cnh/latest is left as it was');
like(join("\n", @{ $r->{notes} }), qr/hps-bootstrap: source: this boot server is NOT frozen: a change made after this seed is lost at the cutover \(hps-state freeze\)/, 'the verb says the source is not frozen');
# --max-behind 0 asks for a frozen source (docs/STATE.md, "The freeze"): a level replica of a moving source is level for a moment only
{
    my $l0 = cnh_files();
    refused(3, qr/--max-behind 0 is refused: this boot server is not frozen.*--unfrozen-ok/, '--max-behind 0 of a source that is not frozen', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 0, apply => 1) });
    refused(3, qr/--max-behind 0 is refused: this boot server is not frozen/, '... also as a dry run', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 0) });
    is(cnh_files(), $l0, 'a refusal writes no tarball');
    refused(2, qr/--unfrozen-ok goes with --from-replica/, '--unfrozen-ok with --code', sub { $ds->ips_seed(host => 'bsl1', code => 1, unfrozen_ok => 1) });
    my $m = @calls;
    $r = $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 3);
    is(scalar(@calls), $m + 1, 'a --max-behind that is not 0 goes ahead with a source that is not frozen');
    like(join("\n", @{ $r->{notes} }), qr/source: this boot server is NOT frozen/, '... and says so');
    require HPS::Freeze;
    HPS::Freeze::freeze("$root/cfg", by => 'tester', reason => 'cutover', now => 1_800_000_000);
    my $gen = HPS::Generation::current("$root/cfg");
    $r = $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 0);
    is(scalar(@calls), $m + 2, 'a frozen source: --max-behind 0 goes ahead');
    like("@{ $calls[-1]{args} }", qr/--from-replica --ips-generation $gen --max-behind 0 /, '... with the frozen generation');
    like(join("\n", @{ $r->{notes} }), qr/hps-bootstrap: source: this boot server is frozen since 2027-01-15T08:00:00Z by tester \(reason cutover\) \(generation $gen\)/, '... and the verb says the source is frozen, since when and by whom');
    HPS::Freeze::thaw("$root/cfg");
    spew("$root/cfg/GENERATION", "44\n");
}
# the tree moves on: a new id
spew("$root/sys/VERSION", "tree two\n");
$r = $ds->ips_seed(host => 'bsl1', from_replica => 1);
my ($sha_b) = "@{ $calls[-1]{args} }" =~ /--system-sha256 ([0-9a-f]{64})/;
isnt($sha_b, $sha, 'a changed tree gives another id: the code is the tree as it is at the call');
# a tree that is not an hps-system tree
{
    my $bad = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new, system => "$root/nosys", scratch => "$root/scratch");
    my $m = @calls;
    my $l0 = cnh_files();
    my $ok = eval { $bad->ips_seed(host => 'bsl1', from_replica => 1, apply => 1); 1 };
    ok(!$ok && ref $@ eq 'HASH' && $@->{code} == 4 && $@->{msg} =~ /cannot be made.*no scripts\/run-hps\.sh/, 'refused (4): the boot server\'s own tree has no scripts/run-hps.sh');
    is(scalar @calls, $m, 'no call reached the host');
    is(cnh_files(), $l0, 'nothing written');
}
# --code
$n = @calls;
$r = $ds->ips_seed(host => 'bsl1', code => 1);
like("@{ $calls[$n]{args} }", qr{\A--code --system-url http://192\.0\.2\.5/packages/cnh/hps-system-[0-9a-f]{16}\.tar\.gz --system-sha256 $sha_b --system-size [1-9][0-9]*\z}, '--code: the dry run carries the tarball of the tree as it is, no generation, no --apply');
$r = $ds->ips_seed(host => 'bsl1', code => 1, apply => 1);
like("@{ $calls[-1]{args} }", qr{\A--code --system-url \S+ --system-sha256 $sha_b --system-size [1-9][0-9]* --apply\z}, '--code --apply');
refused(2, qr/--code goes with no/, '--code with --from-replica', sub { $ds->ips_seed(host => 'bsl1', code => 1, from_replica => 1) });
refused(2, qr/--code goes with no/, '--code with --new-cluster', sub { $ds->ips_seed(host => 'bsl1', code => 1, new_cluster => 'x1') });
refused(2, qr/--code goes with no/, '--code with --max-behind', sub { $ds->ips_seed(host => 'bsl1', code => 1, max_behind => 3) });
refused(2, qr/--code goes with no/, '--code with --replace', sub { $ds->ips_seed(host => 'bsl1', code => 1, replace => 1) });
refused(3, qr/not a bootstrap layer host/, '--code on a TCH host', sub { $ds->ips_seed(host => 'tch1', code => 1) });
refused(2, qr/--from-replica, --new-cluster or --code is required/, 'no source', sub { $ds->ips_seed(host => 'bsl1') });
refused(3, qr/an empty start is not made by this verb.*--new-cluster NAME/, 'ips-seed --empty', sub { $ds->ips_seed(host => 'bsl1', empty => 1) });
refused(2, qr/--max-behind is a number/, 'a max-behind that is not a number', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, max_behind => 'x') });
refused(3, qr/not a bootstrap layer host/, 'ips-seed on a TCH host', sub { $ds->ips_seed(host => 'tch1', from_replica => 1) });
spew("$root/cfg/GENERATION", "forty-four\n");
refused(4, qr/generation cannot be read/, 'a boot server whose generation cannot be read', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1) });
{
    my $m = @calls;
    my $listing = cnh_files();
    my $ok = eval { $ds->ips_seed(host => 'bsl1', from_replica => 1, apply => 1); 1 };
    ok(!$ok && $@->{code} == 4, 'an unreadable generation refuses an apply too');
    is(cnh_files(), $listing, 'and wrote no tarball: every refusal comes before the tarball is made');
}

# ---- ips-seed --new-cluster: nothing of this boot server but its cluster's name and the subnets of its networks
spew("$root/cfg/GENERATION", "44\n");
$n = @calls;
$r = $ds->ips_seed(host => 'bsl1', new_cluster => 'bsltest', dhcp_range => '10.77.0.100-10.77.0.199');
is($calls[$n]{script}, 'bootstrap-ips-seed', 'a new cluster runs bootstrap-ips-seed');
like("@{ $calls[$n]{args} }",
    qr{\A--new-cluster bsltest --own-cluster c1 --dhcp-range 10\.77\.0\.100-10\.77\.0\.199 --avoid 192\.0\.2\.0/24 --avoid 198\.51\.100\.0/24 --system-url http://192\.0\.2\.5/packages/cnh/hps-system-[0-9a-f]{16}\.tar\.gz --system-sha256 $sha_b --system-size [1-9][0-9]*\z},
    'a dry run: the name, the name of this cluster, the given settings, the subnets of the provisioning network and of network_layout, the tarball of this tree; no generation, no --apply');
is($r->{new_cluster}, 'bsltest', 'the result names the cluster');
like(join("\n", @{ $r->{notes} }), qr/code: hps-system-[0-9a-f]{16}/, 'and the code');
$r = $ds->ips_seed(host => 'bsl1', new_cluster => 'bsltest', iface => 'br-ips', address => '10.77.0.1/24', dhcp_range => '10.77.0.100-10.77.0.199',
    domain => 'bsltest.hps', static_range => '10.77.0.10-10.77.0.50', replace => 1, apply => 1);
like("@{ $calls[-1]{args} }",
    qr{\A--new-cluster bsltest --own-cluster c1 --iface br-ips --address 10\.77\.0\.1/24 --dhcp-range 10\.77\.0\.100-10\.77\.0\.199 --domain bsltest\.hps --static-range 10\.77\.0\.10-10\.77\.0\.50 --replace --avoid 192\.0\.2\.0/24 --avoid 198\.51\.100\.0/24 --system-url \S+ --system-sha256 $sha_b --system-size [1-9][0-9]* --apply\z},
    'every setting, --replace and --apply are passed');
unlike("@{ $calls[-1]{args} }", qr/ips-generation|from-replica/, 'no generation of this boot server goes with it');
$n = @calls;
my $listing = cnh_files();
refused(3, qr/the name of the cluster of this boot server: a new cluster is never a twin/, 'a name equal to this cluster', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'c1', apply => 1) });
refused(3, qr/never a twin/, 'a name equal to this cluster in capitals', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'C1') });
refused(2, qr/--new-cluster is a DNS label/, 'a name that is no DNS label', sub { $ds->ips_seed(host => 'bsl1', new_cluster => '1x') });
refused(2, qr/--new-cluster is a DNS label/, 'a name with two hyphens', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'a--b') });
refused(2, qr/--address is a\.b\.c\.d\/prefix/, 'an address with no prefix', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'x1', address => '10.77.0.1', apply => 1) });
refused(2, qr/--dhcp-range is <first>-<last>/, 'a range that is not two addresses', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'x1', dhcp_range => '10.77.0.1') });
refused(2, qr/--static-range is <first>-<last>/, 'a static range that is not two addresses', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'x1', static_range => 'a-b') });
refused(2, qr/--iface is an interface name/, 'an interface with a space', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'x1', iface => 'br 1') });
refused(2, qr/--domain is a DNS domain/, 'a domain with a space', sub { $ds->ips_seed(host => 'bsl1', new_cluster => 'x1', domain => 'a b') });
refused(2, qr/do not go together/, '--from-replica with --new-cluster', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, new_cluster => 'x1') });
refused(2, qr/go with --new-cluster/, 'a new-cluster setting without --new-cluster', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, iface => 'br-ips') });
refused(2, qr/go with --new-cluster/, '--replace without --new-cluster', sub { $ds->ips_seed(host => 'bsl1', from_replica => 1, replace => 1) });
refused(3, qr/not a bootstrap layer host/, 'a new cluster on a TCH host', sub { $ds->ips_seed(host => 'tch1', new_cluster => 'x1') });
is(cnh_files(), $listing, 'none of these refusals wrote a tarball');

# ---- the code comparison of disk-show and ips-status, and ips-log
{
    my $own = $ds->code_tarball(publish => 0);
    my $cnt = @calls;
    $main::OUT = "== ips ==\ncode: $own->{id} since 2026-12-08T09:00:00Z\n";
    $r = $ds->disk_show('bsl1');
    is_deeply($r->{lines}, ["code: the same as the boot server's ($own->{id})"], 'disk-show: the host has the boot server\'s code');
    $main::OUT = "== ips ==\ncode: aaaaaaaaaaaaaaaa since 2026-12-04T10:00:00Z\n";
    $r = $ds->disk_show('bsl1');
    like($r->{lines}[0], qr/\Acode: older than the boot server's \(host aaaaaaaaaaaaaaaa, boot server \Q$own->{id}\E;/, 'disk-show: the host has older code');
    $main::OUT = "unit: hps-ips.service active\ncode: aaaaaaaaaaaaaaaa since 2026-12-04T10:00:00Z\nbridge: br-ips\n";
    $r = $ds->ips_status(host => 'bsl1');
    like($r->{lines}[0], qr/\Acode: older than the boot server's/, 'ips-status says it too');
    $main::OUT = "code: not known (no ips-seed.meta)\n";
    $r = $ds->ips_status(host => 'bsl1');
    like($r->{lines}[0], qr/\Acode: not known on the host; the boot server's is \Q$own->{id}\E/, 'a host with no record is said');
    $main::OUT = "== host ==\n";
    $r = $ds->disk_show('bsl1');
    is_deeply($r->{lines}, [], 'no code line, nothing added');
    undef $main::OUT;
    $n = @calls;
    $r = $ds->ips_log(host => 'bsl1');
    is($calls[$n]{script}, 'ips-log', 'ips-log runs the node script ips-log');
    is(scalar @{ $calls[$n]{args} }, 0, 'with no argument when none is given');
    $r = $ds->ips_log(host => 'bsl1', program => 'lighttpd', lines => 200, grep => 'exited');
    is("@{ $calls[-1]{args} }", '--lines 200 --program lighttpd --grep exited', 'the three options');
    refused(2, qr/--lines is a number from 1 to 500/, '--lines 0', sub { $ds->ips_log(host => 'bsl1', lines => 0) });
    refused(2, qr/--lines is a number from 1 to 500/, '--lines 501', sub { $ds->ips_log(host => 'bsl1', lines => 501) });
    refused(2, qr/--lines is a number from 1 to 500/, '--lines x', sub { $ds->ips_log(host => 'bsl1', lines => 'x') });
    refused(2, qr/--program is a program name/, '--program ../x', sub { $ds->ips_log(host => 'bsl1', program => '../x') });
    refused(2, qr/--program is a program name/, '--program with a space', sub { $ds->ips_log(host => 'bsl1', program => 'a b') });
    refused(2, qr/--grep is one word/, '--grep with a space', sub { $ds->ips_log(host => 'bsl1', grep => 'a b') });
    refused(2, qr/--grep is one word/, '--grep with a shell character', sub { $ds->ips_log(host => 'bsl1', grep => 'a;b') });
    refused(3, qr/not a bootstrap layer host/, 'ips-log on a TCH host', sub { $ds->ips_log(host => 'tch1') });
    refused(4, qr/no host named nobody/, 'ips-log on no host', sub { $ds->ips_log(host => 'nobody') });
}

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

# ---- ips-float (docs/BOOTSTRAP.md, "The floating boot server")
$n = @calls;
$r = $d->ips_float(host => 'bsl1');
is($calls[$n]{script}, 'ips-float', 'ips-float runs the node script ips-float');
is(scalar @{ $calls[$n]{args} }, 0, 'with no argument');
$r = $d->ips_float(host => 'bsl1', json => 1);
is("@{ $calls[-1]{args} }", '--json', '--json is passed to the script');
refused(3, qr/not a bootstrap layer host/, 'ips-float on a TCH host', sub { $d->ips_float(host => 'tch1') });
refused(4, qr/no host named nobody/, 'ips-float on no host', sub { $d->ips_float(host => 'nobody') });
# the settings: bootstrap-ips-float, a dry run unless apply, one option at a time
{
    for my $c ([ enable => '--enable' ], [ disable => '--disable' ], [ hold => '--hold' ], [ release => '--release' ]) {
        my $k = @calls;
        $d->ips_float(host => 'bsl1', $c->[0] => 1);
        is($calls[$k]{script}, 'bootstrap-ips-float', "$c->[1] runs the layer script bootstrap-ips-float");
        is("@{ $calls[$k]{args} }", $c->[1], '... a dry run: no --apply');
        $d->ips_float(host => 'bsl1', $c->[0] => 1, apply => 1);
        is("@{ $calls[-1]{args} }", "$c->[1] --apply", '... --apply is passed');
    }
    $d->ips_float(host => 'bsl1', rank => 7, apply => 1);
    is("@{ $calls[-1]{args} }", '--rank 7 --apply', '--rank N --apply');
    refused(2, qr/--rank is a whole number from 1 to 999: 0/, '--rank 0', sub { $d->ips_float(host => 'bsl1', rank => 0) });
    refused(2, qr/--rank is a whole number from 1 to 999: 1000/, '--rank 1000', sub { $d->ips_float(host => 'bsl1', rank => 1000) });
    refused(2, qr/--rank is a whole number from 1 to 999: x/, '--rank x', sub { $d->ips_float(host => 'bsl1', rank => 'x') });
    refused(2, qr/do not go together/, '--enable with --disable', sub { $d->ips_float(host => 'bsl1', enable => 1, disable => 1) });
    refused(2, qr/do not go together/, '--hold with --rank', sub { $d->ips_float(host => 'bsl1', hold => 1, rank => 5) });
    refused(2, qr/--json goes with the read only form/, '--json with --enable', sub { $d->ips_float(host => 'bsl1', enable => 1, json => 1) });
    refused(2, qr/--apply goes with --enable/, '--apply with nothing to apply', sub { $d->ips_float(host => 'bsl1', apply => 1) });
    refused(3, qr/not a bootstrap layer host/, '--enable on a TCH host', sub { $d->ips_float(host => 'tch1', enable => 1) });
}

# ---- ips-state-target: the registry key only, a dry run unless apply
{
    my $mac = '525400aabb01';
    my $k = @calls;
    $r = $d->ips_state_target(host => 'bsl1', off => 1);
    is($r->{rc}, 0, 'ips-state-target --off: a dry run exits 0');
    is($r->{stdout}, "IPS-STATE-TARGET host=bsl1 state-target=off was-state-target=on dry-run\nDRY-RUN nothing was changed\n", '... and says what it would do');
    ok(!defined $reg->host_get($mac, 'ips_state_target'), '... and the key is not written');
    $r = $d->ips_state_target(host => 'bsl1', off => 1, apply => 1);
    is($r->{stdout}, "IPS-STATE-TARGET host=bsl1 state-target=off was-state-target=on\n", '--off --apply: one line');
    is($reg->host_get($mac, 'ips_state_target'), 'off', '... the key is off');
    is(scalar @calls, $k, '... and no call reached the host');
    $r = $d->ips_state_target(host => 'bsl1', on => 1);
    is($r->{stdout}, "IPS-STATE-TARGET host=bsl1 state-target=on was-state-target=off dry-run\nDRY-RUN nothing was changed\n", '--on dry run: names the change');
    is($reg->host_get($mac, 'ips_state_target'), 'off', '... and the key is still off');
    $r = $d->ips_state_target(host => 'bsl1', on => 1, apply => 1);
    is($r->{stdout}, "IPS-STATE-TARGET host=bsl1 state-target=on was-state-target=off\n", '--on --apply: one line');
    ok(!defined $reg->host_get($mac, 'ips_state_target'), '... the key is removed');
    $r = $d->ips_state_target(host => 'bsl1', on => 1, apply => 1);
    like($r->{stdout}, qr/state-target=on was-state-target=on\n\z/, '--on again: nothing to remove, no error');
    refused(2, qr/one of --off and --on is needed/, 'neither --off nor --on', sub { $d->ips_state_target(host => 'bsl1') });
    refused(2, qr/do not go together/, '--off with --on', sub { $d->ips_state_target(host => 'bsl1', off => 1, on => 1) });
    refused(3, qr/not a bootstrap layer host/, '--off on a TCH host', sub { $d->ips_state_target(host => 'tch1', off => 1) });
    refused(4, qr/no host named nobody/, '--off on no host', sub { $d->ips_state_target(host => 'nobody', off => 1) });
    $reg->host_set($mac, 'ips_float', 'on');
    refused(3, qr/float instance \(ips_float on\)/, '--off --apply on a float instance', sub { $d->ips_state_target(host => 'bsl1', off => 1, apply => 1) });
    refused(3, qr/float instance/, '--off as a dry run on a float instance', sub { $d->ips_state_target(host => 'bsl1', off => 1) });
    ok(!defined $reg->host_get($mac, 'ips_state_target'), '... and the key is not written');
    $reg->host_set($mac, 'ips_float', 'off');
    $reg->cluster_set('c1', 'ips_active_host', 'bsl1');
    refused(3, qr/holds the boot server \(ips_active_host\)/, '--off on the host that holds the boot server', sub { $d->ips_state_target(host => 'bsl1', off => 1, apply => 1) });
    $r = $d->ips_state_target(host => 'bsl1', on => 1);
    is($r->{rc}, 0, '--on is not refused for the active host');
    $reg->cluster_unset('c1', 'ips_active_host');
    $reg->host_unset($mac, 'ips_float');
}

local $main::RC = 3;
$r = $d->ips_net(host => 'bsl1', bridge => 'br-ips', address => '10.9.0.5/24');
is($r->{rc}, 3, 'the exit code of the node script is returned');

# ---- ips-op and ips-net --allow-op / --deny-op
{
    local $main::RC = 0;
    my $n0 = @calls;
    my $x = $d->ips_op(host => 'bsl1', verb => 'hps-onboard', args => [ 'list', '--json' ]);
    is($calls[$n0]{script}, 'ips-op', 'ips-op runs the node script ips-op');
    is("@{ $calls[$n0]{args} }", 'hps-onboard list --json', 'with the verb first, then its arguments, unchanged');
    is($x->{rc}, 0, 'the exit code of the script is returned');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-node', args => [ 'show', 'aa:bb_cc.dd,ee=ff@gg+hh-ii' ]);
    is($calls[$n0]{args}[2], 'aa:bb_cc.dd,ee=ff@gg+hh-ii', 'every character of the token rule passes');
    $d->ips_op(host => 'bsl1', verb => 'hps-log');
    is("@{ $calls[-1]{args} }", 'hps-log', 'a verb with no argument');
    # an IPv4 CIDR is the one "/" the operator gate admits, and the one here
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-cluster-config', args => [ 'set', 'network_dhcp_cidr', '10.0.0.1/24' ]);
    is("@{ $calls[$n0]{args} }", 'hps-cluster-config set network_dhcp_cidr 10.0.0.1/24', 'an IPv4 CIDR passes');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => [ 'w1', '10.9.0.5/8' ], input => 'x');
    is("@{ $calls[$n0]{args} }", 'hps-workload-define w1 10.9.0.5/8', 'and with an input');
}
for my $a ('10.0.0.1/24/x', '10.0.0.1/', '10.0.0.1/245', '10.0.0/24', '10.0.0.1.5/24', 'a.b.c.d/24', '/24', '10.0.0.1/2x', "10.0.0.1/24\n", 'http://10.0.0.1:7501', 'pool/enc', '10.0.0.1/24,10.0.1.1/24', '10..0.1/24') {
    (my $label = $a) =~ s/\n/\\n/g;
    refused(2, qr/argument 2 (?:is not a plain token|contains)/, "ips-op with the argument '$label'", sub { $d->ips_op(host => 'bsl1', verb => 'hps-cluster-config', args => [ 'set', $a ]) });
}
refused(3, qr/not a bootstrap layer host/, 'ips-op on a TCH host', sub { $d->ips_op(host => 'tch1', verb => 'hps-onboard', args => ['list']) });
refused(4, qr/no host named nobody/, 'ips-op on no host', sub { $d->ips_op(host => 'nobody', verb => 'hps-onboard', args => ['list']) });
refused(2, qr/takes a verb/, 'ips-op with no verb', sub { $d->ips_op(host => 'bsl1') });
for my $v ('hps-onboard;ls', '../hps-onboard', '/bin/sh', 'HPS-ONBOARD', 'hps onboard', '-x', '$(id)') {
    refused(2, qr/tool name of the operator API/, "ips-op with the verb '$v'", sub { $d->ips_op(host => 'bsl1', verb => $v, args => ['list']) });
}
for my $a ('a;b', 'a b', '$(id)', '`id`', '/etc/passwd', 'a/b', '../x', 'a..b', 'a|b', "a'b", 'a"b', '', "a\nb", ('x' x 257)) {
    (my $label = $a) =~ s/\n/\\n/g;
    $label = substr($label, 0, 20);
    refused(2, qr/argument 2 (?:is not a plain token|contains)/, "ips-op with the argument '$label'", sub { $d->ips_op(host => 'bsl1', verb => 'hps-onboard', args => [ 'list', $a ]) });
}
refused(2, qr/at most 64 arguments/, 'ips-op with 65 arguments', sub { $d->ips_op(host => 'bsl1', verb => 'hps-onboard', args => [ (1) x 65 ]) });
for my $v (@HPS::Bootstrap::Deploy::OP_NO_INPUT) {
    refused(2, qr/confidential/, "ips-op with $v, which takes a confidential input or prints a confidential result", sub { $d->ips_op(host => 'bsl1', verb => $v, args => ['x']) });
}
{
    # the list is the one the gate holds: the input=raw and output=confidential scripts of ips-admin-functions.sh
    my $fn = slurp("$Bin/../lib/functions.d/ips-admin-functions.sh");
    my @gate;
    for my $arr (qw(IPS_ADMIN_RAW_SCRIPTS IPS_ADMIN_CONFIDENTIAL_SCRIPTS)) { push @gate, split ' ', ($fn =~ /^$arr=\((.*?)\)$/m)[0] // '' }
    is_deeply([ sort @HPS::Bootstrap::Deploy::OP_NO_INPUT ], [ sort @gate ], 'the verbs refused are those of the gate that take an input or print a confidential result');
}
# ---- ips-op with an input: the two verbs, the node script ips-op-input, the input as the run's input and nowhere else
{
    my $marker = 'SECRETMARK-4711';
    my $in = qq({"name":"w1","note":"$marker"}\n) . "\0\377 tail";
    my $n0 = @calls;
    my $x = $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => [ 'w1', '--dry-run' ], input => $in);
    is($calls[$n0]{script}, 'ips-op-input', 'with an input, the node script ips-op-input runs');
    is("@{ $calls[$n0]{args} }", 'hps-workload-define w1 --dry-run', 'with the verb first, then its arguments');
    is($calls[$n0]{input}, $in, 'the input is the input of the run, byte for byte');
    unlike(join(' ', @{ $calls[$n0]{args} }), qr/\Q$marker\E/, 'and no byte of it is in an argument');
    is($x->{script}, 'ips-op-input', 'the result names the script');
    unlike(join(' ', map { defined $_ ? $_ : '' } @{$x}{qw(stdout stderr)}, @{ $x->{args} }), qr/\Q$marker\E/, 'nor in the result');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-issues-input', args => [ qw(resolve 20261112-001 --by -) ], input => "text\n");
    is($calls[$n0]{script}, 'ips-op-input', 'hps-issues-input takes an input too');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-cluster-config-apply', args => ['--dry-run'], input => "network_layout = {}\n");
    is($calls[$n0]{script}, 'ips-op-input', 'hps-cluster-config-apply takes an input too');
    is("@{ $calls[$n0]{args} }", 'hps-cluster-config-apply --dry-run', '... with its --dry-run');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => ['w1'], input => 'x' x 262144);
    is(length $calls[$n0]{input}, 262144, 'an input of exactly 262144 bytes goes');
    $n0 = @calls;
    $d->ips_op(host => 'bsl1', verb => 'hps-onboard', args => ['list']);
    is($calls[$n0]{script}, 'ips-op', 'with no input the script is ips-op');
    ok(!exists $calls[$n0]{input}, 'and the run has no input');
}
for my $v (qw(hps-bmc-credential hps-tenant-define hps-tenant-login-issue hps-bootstrap-ips-op-input hps-onboard hps-nothing)) {
    refused(3, qr/does not take an input through ips-op --input/, "ips-op --input with $v", sub { $d->ips_op(host => 'bsl1', verb => $v, args => ['x'], input => 'data') });
}
refused(3, qr/the input is empty/, 'ips-op --input with an empty input', sub { $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => ['w1'], input => '') });
refused(3, qr/over 262144 bytes/, 'ips-op --input with 262145 bytes', sub { $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => ['w1'], input => 'x' x 262145) });
refused(2, qr/argument 1 is not a plain token/, 'ips-op --input with a hostile argument', sub { $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => ['a;b'], input => 'data') });
refused(3, qr/not a bootstrap layer host/, 'ips-op --input on a TCH host', sub { $d->ips_op(host => 'tch1', verb => 'hps-workload-define', args => ['w1'], input => 'data') });
refused(2, qr/confidential input.*without --input/, 'the two verbs without --input stay refused', sub { $d->ips_op(host => 'bsl1', verb => 'hps-workload-define', args => ['w1']) });
is_deeply([ sort @HPS::Bootstrap::Deploy::OP_INPUT ], [qw(hps-cluster-config-apply hps-issues-input hps-workload-define)], 'the verbs open with an input are the three');
{
    my %no = map { $_ => 1 } @HPS::Bootstrap::Deploy::OP_NO_INPUT;
    ok($no{$_}, "$_ (open with an input) is one of the eight refused without it") for @HPS::Bootstrap::Deploy::OP_INPUT;
    # the five that stay refused with --input are the gate's list less the three
    my $fn = slurp("$Bin/../lib/functions.d/ips-admin-functions.sh");
    my @gate;
    for my $arr (qw(IPS_ADMIN_RAW_SCRIPTS IPS_ADMIN_CONFIDENTIAL_SCRIPTS)) { push @gate, split ' ', ($fn =~ /^$arr=\((.*?)\)$/m)[0] // '' }
    my %open = map { $_ => 1 } @HPS::Bootstrap::Deploy::OP_INPUT;
    is_deeply([ sort grep { !$open{$_} } @gate ], [qw(hps-bmc-credential hps-bootstrap-ips-op-input hps-console-password-reset hps-tenant-define hps-tenant-login-issue)], 'the five that stay refused are the gate\'s input=raw and confidential verbs less the three');
}
# the command line: refusals before any host is called
{
    my $cli = "$Bin/../bin/hps-bootstrap";
    my $run = sub {
        my ($stdin, @a) = @_;
        my $o = "$root/cli.out";
        my $pid = fork;
        die "fork: $!" unless defined $pid;
        if (!$pid) {
            open(STDIN, '<', $stdin) or die;
            open(STDOUT, '>', $o) or die;
            open(STDERR, '>&', \*STDOUT) or die;
            exec($^X, "-I$Bin/../lib/perl", $cli, @a) or die "exec: $!";
        }
        waitpid($pid, 0);
        return ($? >> 8, slurp($o));
    };
    spew("$root/empty", '');
    spew("$root/some", "data\n");
    my ($rc, $out) = $run->("$root/some", 'ips-op', 'bsl1', '--input', 'hps-bmc-credential', 'x');
    is($rc, 3, 'the command line: --input with hps-bmc-credential is exit 3');
    like($out, qr/\Ahps-bootstrap: hps-bmc-credential does not take an input through ips-op --input: only hps-workload-define, hps-issues-input, hps-cluster-config-apply do\n\z/, '... one line');
    ($rc, $out) = $run->("$root/empty", 'ips-op', 'bsl1', '--input', 'hps-workload-define', 'w1');
    is($rc, 3, 'the command line: an empty input is exit 3');
    like($out, qr/the input is empty/, '... and says so');
    spew("$root/big", 'x' x 262145);
    ($rc, $out) = $run->("$root/big", 'ips-op', 'bsl1', '--input', 'hps-workload-define', 'w1');
    is($rc, 3, 'the command line: an input over 262144 bytes is exit 3');
    like($out, qr/over 262144 bytes/, '... and says so');
    ($rc, $out) = $run->("$root/some", 'ips-op', 'bsl1', '--input');
    isnt($rc, 0, 'the command line: --input with no verb is a usage error');
}
{
    my $n0 = @calls;
    $d->ips_net(host => 'bsl1', allow_op => 1);
    is($calls[$n0]{script}, 'bootstrap-ips-net', '--allow-op runs bootstrap-ips-net');
    is("@{ $calls[$n0]{args} }", '--allow-op', 'with --allow-op alone: no bridge, no address');
    $d->ips_net(host => 'bsl1', deny_op => 1, apply => 1);
    is("@{ $calls[-1]{args} }", '--deny-op --apply', '--deny-op with --apply');
}
refused(2, qr/do not go together/, '--allow-op with --deny-op', sub { $d->ips_net(host => 'bsl1', allow_op => 1, deny_op => 1) });
refused(2, qr/take no --bridge/, '--allow-op with --bridge', sub { $d->ips_net(host => 'bsl1', allow_op => 1, bridge => 'br-ips', address => '10.9.0.5/24') });
refused(2, qr/take no --bridge/, '--deny-op with --default', sub { $d->ips_net(host => 'bsl1', deny_op => 1, default => 1) });
refused(3, qr/not a bootstrap layer host/, '--allow-op on a TCH host', sub { $d->ips_net(host => 'tch1', allow_op => 1) });

done_testing;
