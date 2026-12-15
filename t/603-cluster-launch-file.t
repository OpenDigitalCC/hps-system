#!/usr/bin/env perl
# The definition file of the cluster launch (docs/CLUSTER-LAUNCH.md): HPS::ClusterLaunch::parse_text and parse_file. The example file
# parses; every bad key, value and combination is refused with its line; every error is reported, not only the first.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterLaunch;

my $root = "$Bin/..";

# parse(TEXT): ( definition, errors )
sub parse { return HPS::ClusterLaunch::parse_text( $_[0], 'f' ) }

my $min = "name = lab\ninterface = eth1\n";

# --- the example file ---
{
    my ( $def, $err ) = HPS::ClusterLaunch::parse_file("$root/operator-menu/examples/cluster.conf");
    is_deeply( $err, [], 'the example file parses with no error' ) or diag join "\n", @{$err};
    is( scalar @{ $def->{hosts} }, 5, 'five hosts' );
    is_deeply( [ map { $_->{role} } @{ $def->{hosts} } ], [qw(tch tch tch sch-layer sch-layer)], 'their roles, in the order of the file' );
    is( $def->{cluster}{name}, 'example', 'the cluster name' );
    is( $def->{cluster}{service_address}, '192.0.2.2', 'the service address' );
    is( $def->{adopt}, 'listed', 'adopt' );
    is( $def->{wait_audit}, 900, 'the audit wait' );
    is( $def->{wait_pair}, 900, 'the pairing wait' );
    is( $def->{hosts}[0]{profile}, 'STARTER', 'a host profile' );
    is( $def->{hosts}[0]{name}, 'tch-001', 'a host name' );
    is( $def->{hosts}[3]{data_disk}, 'largest', 'a stage 2 key is carried' );
    is( $def->{hosts}[4]{boot_disk}, 'ata-EXAMPLE_SSD_0001', 'a by-id disk name' );
    ok( length $def->{digest}, 'the file has a digest' );
    # every key the example mentions is a key the parser knows, and every key the parser knows is in the example
    open( my $fh, '<', "$root/operator-menu/examples/cluster.conf" ) or die;
    my $text = do { local $/; <$fh> };
    close $fh;
    for my $k ( @HPS::ClusterLaunch::CLUSTER_KEYS, @HPS::ClusterLaunch::LAUNCH_KEYS ) {
        like( $text, qr/^(?:# )?\Q$k\E = /m, "the example documents $k" );
    }
    for my $f (@HPS::ClusterLaunch::HOST_FIELDS) {
        like( $text, qr/^(?:# )?host\.\d+\.\Q$f\E = /m, "the example documents host.N.$f" );
    }
}

# --- defaults, spelling and empty values ---
{
    my ( $def, $err ) = parse( $min . "host.1.mac = 52:54:00:AA:00:09\nhost.1.role = tch\n" );
    is_deeply( $err, [], 'the smallest file is good' );
    is( $def->{hosts}[0]{mac}, '52:54:00:aa:00:09', 'a MAC is kept in lower-case colon form' );
    is( $def->{adopt}, 'listed', 'adopt defaults to listed' );
    is( $def->{wait_audit}, 900, 'the waits default to 900' );
    ( $def, $err ) = parse( $min . "host.1.mac = 5254 00AA0009\nhost.1.role = tch\n" );
    like( $err->[0], qr/host\.1\.mac: a MAC address/, 'a space in a MAC is refused' );
    ( $def, $err ) = parse( $min . "host.1.mac = 5254.00aa.0009\nhost.1.role = tch\n" );
    ok( @{$err}, 'a dotted MAC is refused' );
    ( $def, $err ) = parse( $min . "host.1.mac = 525400aa0009\nhost.1.role = tch\n" );
    is_deeply( $err, [], 'twelve hex digits are a MAC' );
    is( $def->{hosts}[0]{mac}, '52:54:00:aa:00:09', '... written with colons' );
    ( $def, $err ) = parse( $min . "description =\ndns_domain =\n" );
    is_deeply( $err, [], 'an empty value is no answer' );
    ok( !exists $def->{cluster}{dns_domain}, '... and sets nothing' );
    ( $def, $err ) = parse( "# a comment\n\n   name   =   lab  \n  interface=eth1\n" );
    is_deeply( $err, [], 'comments, blank lines and spacing' );
    is( $def->{cluster}{name}, 'lab', 'the value is trimmed' );
    ( $def, $err ) = parse( $min . "adopt = all\nlaunch.wait_audit_seconds = 30\nlaunch.wait_pair_seconds = 40\n" );
    is_deeply( [ $def->{adopt}, $def->{wait_audit}, $def->{wait_pair} ], [ 'all', 30, 40 ], 'the launch keys' );
}

# --- every bad key and value, each reported with its line ---
my @BAD = (
    [ 'an unknown key',                   $min . "colour = red\n",                                   qr/f line 3: 'colour' is not a key of the definition file/ ],
    [ 'a line that is not key = value',   $min . "just words\n",                                     qr/f line 3: not a key = value line/ ],
    [ 'a key given twice',                $min . "name = other\n",                                   qr/f line 3: name is given twice/ ],
    [ 'a host key given twice',           $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.mac = 52:54:00:aa:00:0a\nhost.1.role = tch\n", qr/f line 4: host\.1\.mac is given twice/ ],
    [ 'a bad cluster name',               "name = 9lab\ninterface = eth1\n",                         qr/f line 1: name: a cluster name starts with a letter/ ],
    [ 'a name with two hyphens',          "name = a--b\ninterface = eth1\n",                         qr/f line 1: name:/ ],
    [ 'a bad DNS domain',                 $min . "dns_domain = bad_domain\n",                        qr/f line 3: dns_domain:/ ],
    [ 'a bad interface',                  "name = lab\ninterface = eth1;id\n",                       qr/f line 2: interface:/ ],
    [ 'a bad network',                    $min . "network = 192.0.2.1\nips_ip = 192.0.2.1\n",       qr/f line 3: network: a network is A\.B\.C\.0\/N/ ],
    [ 'a network without the address',    $min . "network = 192.0.2.0/24\n",                         qr/network and ips_ip go together/ ],
    [ 'a bad service address',            $min . "service_address = 192.0.2.300\n",                  qr/f line 3: service_address: an IPv4 address/ ],
    [ 'a bad range size',                 $min . "dhcp_range_size = 0\n",                            qr/f line 3: dhcp_range_size:/ ],
    [ 'a bad range',                      $min . "dhcp_range = 192.0.2.1\n",                         qr/f line 3: dhcp_range: START-END/ ],
    [ 'a bad storage network',            $min . "storage_network = 10.31.0.0/8\n",                  qr/f line 3: storage_network:/ ],
    [ 'a bad storage count',              $min . "storage_count = 11\n",                             qr/f line 3: storage_count: a whole number from 1 to 10/ ],
    [ 'a bad start_services',             $min . "start_services = maybe\n",                         qr/f line 3: start_services: yes or no/ ],
    [ 'a bad onboard mode',               $min . "onboard_new_machines = never\n",                   qr/f line 3: onboard_new_machines: offer or audit/ ],
    [ 'a bad audit count',                $min . "audit_max_concurrent = 1001\n",                    qr/f line 3: audit_max_concurrent:/ ],
    [ 'a bad adopt',                      $min . "adopt = some\n",                                   qr/f line 3: adopt: listed, all or none/ ],
    [ 'a bad wait',                       $min . "launch.wait_audit_seconds = 0\n",                  qr/f line 3: launch\.wait_audit_seconds:/ ],
    [ 'a wait that is too long',          $min . "launch.wait_pair_seconds = 86401\n",               qr/f line 3: launch\.wait_pair_seconds:/ ],
    [ 'a missing name',                   "interface = eth1\n",                                      qr/name the cluster/ ],
    [ 'a missing interface',              "name = lab\n",                                            qr/name the interface/ ],
    [ 'a bad MAC',                        $min . "host.1.mac = 52:54:00:aa:00\nhost.1.role = tch\n", qr/f line 3: host\.1\.mac: a MAC address/ ],
    [ 'a bad MAC digit',                  $min . "host.1.mac = 52:54:00:aa:00:0g\nhost.1.role = tch\n", qr/f line 3: host\.1\.mac/ ],
    [ 'an unknown role',                  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch\n", qr/f line 4: host\.1\.role: a role: tch, sch-layer, cnh, bld, ignore, not 'sch'/ ],
    [ 'an empty role',                    $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role =\n", qr/host\.1\.role is empty: choose a role/ ],
    [ 'no role at all',                   $min . "host.1.mac = 52:54:00:aa:00:09\n",                 qr/host\.1\.role is empty/ ],
    [ 'no MAC',                           $min . "host.1.role = tch\n",                              qr/host\.1 has no mac/ ],
    [ 'a bad profile',                    $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.profile = starter\n", qr/f line 5: host\.1\.profile:/ ],
    [ 'a bad OS',                         $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.os = nixos\n", qr/f line 5: host\.1\.os: ARCH:NAME:VERSION/ ],
    [ 'a bad host name',                  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.name = Tch_1\n", qr/f line 5: host\.1\.name:/ ],
    [ 'a field that is not a host field', $min . "host.1.colour = red\n",                            qr/f line 3: host\.1\.colour: 'colour' is not a field of a host/ ],
    [ 'host number 0',                    $min . "host.0.mac = 52:54:00:aa:00:09\n",                 qr/host numbers start at 1/ ],
    [ 'a host key with no field',         $min . "host.1 = x\n",                                     qr/a host key is host\.N\.FIELD/ ],
    [ 'a stage 2 key on a compute host',  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.boot_disk = largest\n", qr/f line 5: host\.1\.boot_disk is for the role sch-layer, and host\.1 is tch/ ],
    [ 'a bad boot disk',                  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.boot_disk = /dev/sda\n", qr/f line 5: host\.1\.boot_disk:/ ],
    [ 'a bad data disk',                  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.data_disk = two disks\n", qr/f line 5: host\.1\.data_disk:/ ],
    [ 'a bad host address',               $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.address = ten\n", qr/f line 5: host\.1\.address: an IPv4 address/ ],
    [ 'a bad VM name',                    $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_name = Sch_1\n", qr/f line 5: host\.1\.vm_name: a VM name: 1 to 17/ ],
    [ 'a VM name that is too long',       $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_name = abcdefghijklmnopqr\n", qr/f line 5: host\.1\.vm_name:/ ],
    [ 'a bad VM MAC',                     $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_mac = 52:54:00\n", qr/f line 5: host\.1\.vm_mac: a MAC address/ ],
    [ 'a VM memory that is too small',    $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_memory = 256\n", qr/f line 5: host\.1\.vm_memory:/ ],
    [ 'a VM memory that is not a number', $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_memory = 8G\n", qr/f line 5: host\.1\.vm_memory:/ ],
    [ 'no VM CPUs',                       $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_vcpus = 0\n", qr/f line 5: host\.1\.vm_vcpus:/ ],
    [ 'a bad reserve',                    $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.reserve = 100\n", qr/f line 5: host\.1\.reserve:/ ],
    [ 'a bad pool name',                  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.pool = 9pool\n", qr/f line 5: host\.1\.pool: a pool name/ ],
    [ 'a VM key on a compute host',       $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.vm_name = x\n", qr/f line 5: host\.1\.vm_name is for the role sch-layer, and host\.1 is tch/ ],
    [ 'a pool on a compute host',         $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.1.pool = x\n", qr/f line 5: host\.1\.pool is for the role sch-layer/ ],
    [ 'the same address twice',           $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.address = 192.0.2.30\nhost.2.mac = 52:54:00:aa:00:0a\nhost.2.role = sch-layer\nhost.2.address = 192.0.2.30\n", qr/host\.2\.address 192\.0\.2\.30 is already host\.1/ ],
    [ 'the same VM MAC twice',            $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.vm_mac = 52:54:00:bb:00:01\nhost.2.mac = 52:54:00:aa:00:0a\nhost.2.role = sch-layer\nhost.2.vm_mac = 52:54:00:BB:00:01\n", qr/host\.2\.vm_mac 52:54:00:bb:00:01 is already host\.1/ ],
    [ 'a bad deploy boot wait',           $min . "launch.wait_deploy_boot = 0\n",                     qr/f line 3: launch\.wait_deploy_boot:/ ],
    [ 'a bad disk boot wait',             $min . "launch.wait_disk_boot = 100000\n",                  qr/f line 3: launch\.wait_disk_boot:/ ],
    [ 'a bad VM wait',                    $min . "launch.wait_vm = soon\n",                           qr/f line 3: launch\.wait_vm:/ ],
    [ 'a key server that is not http',    $min . "launch.key_server = https://192.0.2.40\n",          qr/f line 3: launch\.key_server: http:\/\/NAME or http:\/\/ADDRESS/ ],
    [ 'a key server with a path',         $min . "launch.key_server = http://192.0.2.40:7500/adv\n",  qr/f line 3: launch\.key_server:/ ],
    [ 'a key server port below 1024',     $min . "launch.key_server_port = 80\n",                     qr/f line 3: launch\.key_server_port: a port from 1024 to 65535/ ],
    [ 'a profile on an ignored machine',  $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = ignore\nhost.1.profile = STARTER\n", qr/host\.1\.profile has no meaning for the role ignore/ ],
    [ 'the same MAC twice',               $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.2.mac = 52:54:00:aa:00:09\nhost.2.role = tch\n", qr/host\.2\.mac 52:54:00:aa:00:09 is already host\.1/ ],
    [ 'the same MAC in another spelling', $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = tch\nhost.2.mac = 525400AA0009\nhost.2.role = cnh\n", qr/host\.2\.mac 52:54:00:aa:00:09 is already host\.1/ ],
);
for my $b (@BAD) {
    my ( $name, $text, $re ) = @{$b};
    my ( $def, $err ) = parse($text);
    ok( scalar( grep { $_ =~ $re } @{$err} ), "refused: $name" ) or diag join "\n", @{$err};
}

# --- the stage 2 keys ---
{
    my ( $def, $err ) = parse( $min . "host.1.mac = 52:54:00:aa:00:09\nhost.1.role = sch-layer\nhost.1.address = 192.0.2.30\nhost.1.vm_name = sch-9\nhost.1.vm_mac = 52:54:00:BB:00:01\n"
        . "host.1.vm_memory = 4096\nhost.1.vm_vcpus = 2\nhost.1.reserve = 2048\nhost.1.pool = tank\nhost.1.name = bsl-001\n" );
    is_deeply( $err, [], 'every stage 2 key of a storage-class host is good' ) or diag join "\n", @{$err};
    is_deeply( [ map { $def->{hosts}[0]{$_} } qw(vm_name vm_mac vm_memory vm_vcpus reserve pool) ], [ 'sch-9', '52:54:00:bb:00:01', 4096, 2, 2048, 'tank' ], '  and is carried, a MAC in lower-case colon form' );
    is( $def->{wait_deploy_boot}, 900, 'the deploy boot wait defaults to 900' );
    is( $def->{wait_disk_boot}, 900, 'the disk boot wait defaults to 900' );
    is( $def->{wait_vm}, 2700, 'the VM wait defaults to 2700' );
    is( $def->{key_server_port}, 7500, 'the key server port defaults to 7500' );
    is_deeply( $def->{key_servers}, [], 'no key server by default' );
    ( $def, $err ) = parse( $min . "launch.wait_deploy_boot = 30\nlaunch.wait_disk_boot = 40\nlaunch.wait_vm = 50\nlaunch.key_server_port = 7600\n"
        . "launch.key_server = http://192.0.2.40:7500 http://k.example\nlaunch.key_server = http://192.0.2.41\n" );
    is_deeply( $err, [], 'the stage 2 launch keys parse' ) or diag join "\n", @{$err};
    is_deeply( [ @{$def}{qw(wait_deploy_boot wait_disk_boot wait_vm key_server_port)} ], [ 30, 40, 50, 7600 ], '  with their values' );
    is_deeply( $def->{key_servers}, [ 'http://192.0.2.40:7500', 'http://k.example', 'http://192.0.2.41' ], '  and the key servers of every line, in order' );
    ( $def, $err ) = parse($min);
    is_deeply( [ @{$def}{qw(wait_warm wait_takeover move boot_bridge)} ], [ 3600, 600, 1, 'br-prov' ], 'the stage 3 keys have their defaults' ) or diag join "\n", @{$err};
    ( $def, $err ) = parse( $min . "launch.wait_services = 20\nlaunch.wait_warm = 30\nlaunch.wait_takeover = 40\nlaunch.move = no\nlaunch.boot_bridge = br-x\nlaunch.operator_credential = /srv/op/x.cred\nlaunch.ips_image_archive = ABCDEF012345\n" );
    is_deeply( $err, [], 'the stage 3 launch keys parse' ) or diag join "\n", @{$err};
    is_deeply( [ @{$def}{qw(wait_services wait_warm wait_takeover move boot_bridge operator_credential ips_image_archive)} ], [ 20, 30, 40, 0, 'br-x', '/srv/op/x.cred', 'abcdef012345' ], '  with their values' );
    for my $bad ( "launch.move = maybe", "launch.operator_credential = rel/x.cred", "launch.boot_bridge = prov", "launch.ips_image_archive = xyz", "launch.wait_warm = 0" ) {
        ( undef, $err ) = parse( $min . "$bad\n" );
        ok( scalar @{$err}, "refused: $bad" );
    }
    is_deeply( [ map { $_->[1] } @HPS::ClusterLaunch::STEPS ], [qw(check create services offered audit eligibility assign pair networks layer deploy diskboot statevol hostvm storagevm pool operator warm cutover float report)], 'the 21 steps' );
    is( HPS::ClusterLaunch::step_number('diskboot'), 12, 'a step name is a step number' );
    is( HPS::ClusterLaunch::step_number('DEPLOY'), 11, '... in any case' );
    is( HPS::ClusterLaunch::step_number('21'), 21, 'and a number is itself' );
    is( HPS::ClusterLaunch::step_number('Cutover'), 19, 'the names of stage 3 too' );
    ok( !defined HPS::ClusterLaunch::step_number('22'), 'a number past the last step is none' );
    ok( !defined HPS::ClusterLaunch::step_number('stage2'), 'the old name stage2 is none' );
}

# every error is reported
{
    my ( $def, $err ) = parse("colour = red\nname = 9\nhost.1.mac = zz\nhost.1.role = nope\n");
    cmp_ok( scalar @{$err}, '>=', 4, 'a file with several faults reports all of them' );
}

# --- the roles, the order of the hosts and the files ---
{
    my ( $def, $err ) = parse( $min . "host.7.mac = 52:54:00:aa:00:07\nhost.7.role = bld\nhost.2.mac = 52:54:00:aa:00:02\nhost.2.role = cnh\n" );
    is_deeply( $err, [], 'host numbers need not be consecutive' );
    is_deeply( [ map { $_->{n} } @{ $def->{hosts} } ], [ 7, 2 ], 'the hosts are taken in the order they first appear' );
    for my $r (qw(tch sch-layer cnh bld ignore)) {
        ( $def, $err ) = parse( $min . "host.1.mac = 52:54:00:aa:00:07\nhost.1.role = $r\n" );
        is_deeply( $err, [], "the role $r is known" );
    }
}
{
    my $d = tempdir( CLEANUP => 1 );
    eval { HPS::ClusterLaunch::parse_file("$d/missing.conf") };
    like( $@, qr/is not a readable file/, 'a missing file is no answer' );
    open( my $fh, '>', "$d/big.conf" ) or die;
    print {$fh} "# x\n" x ( $HPS::ClusterLaunch::MAX_FILE / 4 + 10 );
    close $fh;
    eval { HPS::ClusterLaunch::parse_file("$d/big.conf") };
    like( $@, qr/is larger than/, 'a file past the size limit is refused' );
    open( $fh, '>', "$d/ok.conf" ) or die;
    print {$fh} $min;
    close $fh;
    my ( $a ) = HPS::ClusterLaunch::parse_file("$d/ok.conf");
    open( $fh, '>>', "$d/ok.conf" ) or die;
    print {$fh} "# more\n";
    close $fh;
    my ($b) = HPS::ClusterLaunch::parse_file("$d/ok.conf");
    isnt( $a->{digest}, $b->{digest}, 'the digest follows the bytes of the file' );
}

# --- the keys the New cluster program reads are the cluster keys of the file ---
{
    open( my $fh, '<', "$root/operator-menu/bin/hps-menu-newcluster" ) or die;
    my $src = do { local $/; <$fh> };
    close $fh;
    my ($list) = $src =~ /my \@FILE_KEYS\s*=\s*qw\(([^)]*)\)/s;
    my @theirs = sort split ' ', $list;
    is_deeply( \@theirs, [ sort @HPS::ClusterLaunch::CLUSTER_KEYS ], 'hps-menu-newcluster and the launch read the same cluster keys' );
}

done_testing();
