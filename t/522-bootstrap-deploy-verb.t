#!/usr/bin/env perl
# hps-bootstrap deploy: the registry and the cluster decide the arguments, the node script runs the deployment through
# ctrl-exec (a stub of hps-run.sh here). Refusals before any call: not a BSL host, no host, no image, no disks.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use HPS::Registry;
use HPS::Bootstrap::Deploy;

my $root = tempdir('bdeploy.XXXXXX', DIR => $ENV{TMPDIR} // '/tmp', CLEANUP => 1);
$ENV{HPS_CONFIG_BASE} = "$root/cfg";
$ENV{HPS_SYSTEM_REGISTRY} = "$root/cfg/system.db";
$ENV{HPS_RESOURCES} = "$root/res";
make_path("$root/cfg/clusters/c1/cluster.db", "$root/cfg/clusters/c1/hosts", "$root/res/bootstrap/0123456789ab", "$root/res/bootstrap/ffffffffffff");
my $reg = HPS::Registry->new;
$reg->system_set('ACTIVE_CLUSTER', 'c1');
$reg->cluster_set('c1', 'network_dhcp_ip', '192.0.2.5');
$reg->host_set('525400aabb01', $_->[0], $_->[1]) for ([ TYPE => 'BSL' ], [ HOSTNAME => 'bsl1' ]);
$reg->host_set('525400aabb02', $_->[0], $_->[1]) for ([ TYPE => 'TCH' ], [ HOSTNAME => 'tch1' ]);
for my $v (qw(0123456789ab ffffffffffff)) { open(my $f, '>', "$root/res/bootstrap/$v/manifest.json") or die; print {$f} "{}\n"; close $f }
utime(1000, 1000, "$root/res/bootstrap/0123456789ab/manifest.json");
utime(2000, 2000, "$root/res/bootstrap/ffffffffffff/manifest.json");

my @calls;
{
    package FakeRunner;
    sub new { bless {}, shift }
    sub call { my ($s, %c) = @_; push @calls, \%c; return { rc => ($main::RC // 0), stdout => "DEPLOY dry\n", stderr => '' } }
}
my $d = HPS::Bootstrap::Deploy->new(resources => "$root/res", registry => $reg, runner => FakeRunner->new);
my %base = (host => 'bsl1', boot_disks => ['ata-A', 'ata-B'], data_disks => ['ata-C'], host_address => '192.0.2.10/24', boot_nic_mac => 'AA:BB:CC:DD:EE:01');

my $r = $d->run(%base);
is($r->{mac}, '525400aabb01', 'a host is found by its name');
is($r->{version}, 'ffffffffffff', 'the newest published image is used');
is($calls[0]{script}, 'bootstrap-deploy', 'the node script is bootstrap-deploy');
is("@{ $calls[0]{args} }",
   '--image-url http://192.0.2.5/bootstrap/ffffffffffff --ips 192.0.2.5 --host-address 192.0.2.10/24 --boot-nic-mac aa:bb:cc:dd:ee:01 --boot-disk ata-A --boot-disk ata-B --data-disk ata-C --host-name bsl1',
   'the arguments come from the options, the registry and the cluster; a dry run has no --apply');
ok(!defined $calls[0]{input}, 'no network layout in the cluster: no input');

$reg->cluster_set('c1', 'network_layout', '{"prov":{"bridge":"br-prov"}}');
$r = $d->run(%base, host => '52:54:00:aa:bb:01', image => '0123456789ab', apply => 1, first_deployment => 1, gateway => '192.0.2.1', console => 'ttyS1');
is($r->{version}, '0123456789ab', '--image names a published image, a MAC names the host');
like("@{ $calls[1]{args} }", qr/--first-deployment --network-layout - --apply$/, '--apply, --first-deployment and the layout on standard input are passed');
like("@{ $calls[1]{args} }", qr/--host-gateway 192\.0\.2\.1 .*--console ttyS1/, 'gateway and console are passed');
is_deeply(decode_json($calls[1]{input}), { prov => { bridge => "br-prov" } }, 'the cluster network_layout is the input of the node script');

my $n = @calls;
for my $case (
    [ { host => 'tch1' }, 3, qr/not a bootstrap layer host/ ],
    [ { host => 'nobody' }, 4, qr/no host named nobody/ ],
    [ { host => '52:54:00:aa:bb:99' }, 4, qr/no host 52:54:00:aa:bb:99 in the registry/ ],
    [ { image => 'aaaaaaaaaaaa' }, 4, qr/bootstrap\/aaaaaaaaaaaa is not published/ ],
    [ { image => 'xyz' }, 2, qr/12 hex digits/ ],
    [ { boot_disks => [] }, 2, qr/at least one --boot-disk/ ],
    [ { host_address => undef }, 2, qr/--host-address and --boot-nic-mac/ ],
) {
    my $res = eval { $d->run(%base, %{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == $case->[1] && $@->{msg} =~ $case->[2], "refused ($case->[1]): $case->[2]") or diag(explain $@);
}
is(scalar @calls, $n, 'a refusal makes no call to the host');

{
    local $main::RC = 3;
    is($d->run(%base)->{rc}, 3, 'the exit of the node script is passed on');
}

# through the program, with a stub of hps-run.sh
my $stub = "$root/hps-run.sh";
open(my $sf, '>', $stub) or die;
print {$sf} <<'SH';
#!/bin/bash
echo "$*" >> "$STUB_LOG"
cat > "$STUB_LOG.stdin" < /dev/null
echo '{"results":[{"exit":0,"stdout":"DEPLOY version=ffffffffffff boot_disks=2 dry-run\nDRY-RUN nothing was changed\n","stderr":"log line\n"}]}'
SH
close $sf;
chmod 0755, $stub;
$ENV{HPS_RUN_CMD} = $stub;
$ENV{STUB_LOG} = "$root/stub.log";
my $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap deploy --host bsl1 --boot-disk ata-A --host-address 192.0.2.10/24 --boot-nic-mac aa:bb:cc:dd:ee:01 2>$root/err`;
is($? >> 8, 0, 'the verb exits with the node script exit');
like($out, qr/DRY-RUN nothing was changed/, 'it prints what the node script printed');
open(my $lf, '<', "$root/stub.log") or die;
my $line = <$lf>;
like($line, qr/^--input --json 525400aabb01 bootstrap-deploy --image-url http:\/\/192\.0\.2\.5\/bootstrap\/ffffffffffff /, 'through hps-run.sh --input --json <mac> bootstrap-deploy (the layout is the input)');
unlike($line, qr/--apply/, 'a dry run by default');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap deploy --host tch1 --boot-disk ata-A --host-address 192.0.2.10/24 --boot-nic-mac aa:bb:cc:dd:ee:01 2>&1`;
is($? >> 8, 3, 'the verb refuses a host that is not BSL (3)');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap deploy --bogus 2>&1`;
is($? >> 8, 2, 'an unknown option is a usage error');

done_testing;
