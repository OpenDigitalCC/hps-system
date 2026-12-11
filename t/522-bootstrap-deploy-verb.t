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

$r = $d->run(%base, key_servers => [ 'http://tang-a.local', 'http://192.0.2.7:7500' ]);
like("@{ $calls[-1]{args} }", qr/--key-server http:\/\/tang-a\.local --key-server http:\/\/192\.0\.2\.7:7500/, 'each --key-server is passed on, in order');
unlike("@{ $calls[0]{args} }", qr/--key-server/, 'none given: none passed');

# the console: none given, the host's registered boot_console; one that is not ttyS0 to ttyS3 is not passed
$reg->host_set('525400aabb01', boot_console => 'ttyS2');
$r = $d->run(%base);
like("@{ $calls[-1]{args} }", qr/--console ttyS2/, 'no --console: the host\x27s boot_console key is passed');
$r = $d->run(%base, console => 'ttyS1');
like("@{ $calls[-1]{args} }", qr/--console ttyS1/, 'and --console wins');
$reg->host_set('525400aabb01', boot_console => 'tty9;x');
$r = $d->run(%base);
unlike("@{ $calls[-1]{args} }", qr/--console/, 'a boot_console that is not ttyS0 to ttyS3 is not passed');
$reg->host_set('525400aabb01', boot_console => '');

my $n = @calls;
for my $case (
    [ { host => 'tch1' }, 3, qr/not a bootstrap layer host/ ],
    [ { host => 'nobody' }, 4, qr/no host named nobody/ ],
    [ { host => '52:54:00:aa:bb:99' }, 4, qr/no host 52:54:00:aa:bb:99 in the registry/ ],
    [ { image => 'aaaaaaaaaaaa' }, 4, qr/bootstrap\/aaaaaaaaaaaa is not published/ ],
    [ { image => 'xyz' }, 2, qr/12 hex digits/ ],
    [ { boot_disks => [] }, 2, qr/at least one --boot-disk/ ],
    [ { host_address => undef }, 2, qr/--host-address and --boot-nic-mac/ ],
    [ { key_servers => [ 'https://tang-a.local' ] }, 2, qr/--key-server is http/ ],
    [ { key_servers => [ 'tang-a.local' ] }, 2, qr/--key-server is http/ ],
    [ { key_servers => [ 'http://tang-a.local/x' ] }, 2, qr/--key-server is http/ ],
    [ { key_servers => [ 'http://a b.local' ] }, 2, qr/--key-server is http/ ],
    [ { key_servers => [ 'http://tang-a.local:99999' ] }, 2, qr/--key-server is http/ ],
    [ { key_servers => [ 'http://localhost' ] }, 2, qr/names this host/ ],
    [ { key_servers => [ 'http://192.0.2.10' ] }, 2, qr/names this host/ ],
    [ { key_servers => [ 'http://bsl1.local' ] }, 2, qr/names this host/ ],
    [ { key_servers => [ 'http://BSL1' ] }, 2, qr/names this host/ ],
    [ { key_servers => [ 'http://tang-a.local', 'http://tang-a.local' ] }, 2, qr/given twice/ ],
) {
    my $res = eval { $d->run(%base, %{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == $case->[1] && $@->{msg} =~ $case->[2], "refused ($case->[1]): $case->[2]") or diag(explain $@);
}
is(scalar @calls, $n, 'a refusal makes no call to the host');

{
    local $main::RC = 3;
    is($d->run(%base)->{rc}, 3, 'the exit of the node script is passed on');
}

# the key steps: fixed calls, one allowlisted wrapper and one word each
$n = @calls;
for my $c ([ 'state-key', 'check', 'state-key-remote' ], [ 'state-key', 'init', 'state-key-remote' ], [ 'state-key', 'status', 'state-key-remote' ], [ 'state-key', 'open', 'state-key-remote' ],
            [ 'key-server', 'setup', 'key-server-remote' ], [ 'key-server', 'status', 'key-server-remote' ]) {
    $r = $d->remote($c->[0], 'bsl1', $c->[1]);
    is($calls[-1]{script}, $c->[2], "$c->[0] $c->[1]: the wrapper of the allowlist is called");
    is_deeply($calls[-1]{args}, [ $c->[1] ], "$c->[0] $c->[1]: its one word is the only argument");
    ok(!defined $calls[-1]{input}, "$c->[0] $c->[1]: no input");
}
is(scalar @calls, $n + 6, 'six calls');
$r = $d->remote('key-server', 'bsl1', 'setup', '--port', '7500');
is($calls[-1]{script}, 'key-server-remote', 'key-server setup --port: the wrapper of the allowlist is called');
is_deeply($calls[-1]{args}, [ 'setup', '--port', 7500 ], 'key-server setup --port: the word, the option and the port');
$r = $d->remote('key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port', '80');
is_deeply($calls[-1]{args}, [ 'setup', '--port', 7500, '--keep-port', 80 ], 'key-server setup --port --keep-port: both ports are sent');

# state-key servers: the one verb that takes arguments, the key server URLs, 1 to 8, and nothing else
$n = @calls;
$r = $d->remote('state-key', 'bsl1', 'servers', 'http://tang-a.local', 'http://192.0.2.7:7500');
is($calls[-1]{script}, 'state-key-remote', 'state-key servers: the wrapper of the allowlist is called');
is_deeply($calls[-1]{args}, [ 'servers', 'http://tang-a.local', 'http://192.0.2.7:7500' ], 'state-key servers: the word and the URLs, in order');
is(scalar @calls, $n + 1, 'one call');
# state-key discard: a dry run with no argument, the real thing with --apply, nothing else
$n = @calls;
$r = $d->remote('state-key', 'bsl1', 'discard');
is($calls[-1]{script}, 'state-key-remote', 'state-key discard: the wrapper of the allowlist is called');
is_deeply($calls[-1]{args}, [ 'discard' ], 'state-key discard: the word alone is a dry run');
$r = $d->remote('state-key', 'bsl1', 'discard', '--apply');
is_deeply($calls[-1]{args}, [ 'discard', '--apply' ], 'state-key discard --apply: the word and the option');
is(scalar @calls, $n + 2, 'two calls');
$n = @calls;
$r = $d->remote('state-key', 'bsl1', 'open');
is($calls[-1]{script}, 'state-key-remote', 'state-key open: the wrapper of the allowlist is called');
is_deeply($calls[-1]{args}, [ 'open' ], 'state-key open: the word alone');
is(scalar @calls, $n + 1, 'one call');
$n = @calls;
for my $case (
    [ [ 'state-key', 'bsl1', 'discard', '--yes' ], qr/discard takes only --apply/ ],
    [ [ 'state-key', 'bsl1', 'discard', '--apply', '--apply' ], qr/discard takes only --apply/ ],
    [ [ 'state-key', 'bsl1', 'discard', 'http://tang-a.local' ], qr/discard takes only --apply/ ],
    [ [ 'state-key', 'bsl1', 'discard', undef ], qr/discard takes only --apply/ ],
) {
    my $res = eval { $d->remote(@{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == 2 && $@->{msg} =~ $case->[1], "refused (2): $case->[1]") or diag(explain $@);
}
is(scalar @calls, $n, 'a refused discard makes no call to the host');
$n = @calls;
for my $case (
    [ [ 'state-key', 'bsl1', 'init', '--apply' ], qr/takes no argument/ ],
    [ [ 'state-key', 'bsl1', 'open', '--recovery' ], qr/takes no argument/ ],
    [ [ 'state-key', 'bsl1', 'open', '--apply' ], qr/takes no argument/ ],
    [ [ 'state-key', 'bsl1', 'status', '--apply' ], qr/takes no argument/ ],
    [ [ 'key-server', 'bsl1', 'discard' ], qr/key-server takes one of: setup status/ ],
) {
    my $res = eval { $d->remote(@{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == 2 && $@->{msg} =~ $case->[1], "refused (2): $case->[1]") or diag(explain $@);
}
is(scalar @calls, $n, 'no call to the host');
$n = @calls;
for my $case (
    [ [ 'state-key', 'bsl1', 'servers' ], qr/takes 1 to 8 key server URLs/ ],
    [ [ 'state-key', 'bsl1', 'servers', map { "http://t$_.local" } 1 .. 9 ], qr/takes 1 to 8 key server URLs/ ],
    [ [ 'state-key', 'bsl1', 'servers', 'https://tang-a.local' ], qr/a key server is http/ ],
    [ [ 'state-key', 'bsl1', 'servers', 'tang-a.local' ], qr/a key server is http/ ],
    [ [ 'state-key', 'bsl1', 'servers', '--yes' ], qr/a key server is http/ ],
    [ [ 'state-key', 'bsl1', 'servers', 'http://tang-a.local:99999' ], qr/a key server is http/ ],
    [ [ 'state-key', 'bsl1', 'servers', 'http://tang-a.local', 'http://tang-a.local' ], qr/given twice/ ],
    [ [ 'state-key', 'bsl1', 'check', 'http://tang-a.local' ], qr/takes no argument/ ],
    [ [ 'key-server', 'bsl1', 'status', 'http://tang-a.local' ], qr/takes no argument/ ],
    [ [ 'key-server', 'bsl1', 'status', '--port', '7500' ], qr/takes no argument/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '80' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '65536' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '75e2' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--name', 'x' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', 'x' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port', '7500' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port', '81' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port', '1023' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port', 'x' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep-port' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--keep-port', '80' ], qr/only --port N/ ],
    [ [ 'key-server', 'bsl1', 'setup', '--port', '7500', '--keep', '80' ], qr/only --port N/ ],
) {
    my $res = eval { $d->remote(@{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == 2 && $@->{msg} =~ $case->[1], "refused (2): $case->[1]") or diag(explain $@);
}
is(scalar @calls, $n, 'a refusal makes no call to the host');
$n = @calls;
for my $case (
    [ [ 'state-key', 'bsl1', 'close' ], 2, qr/state-key takes one of: check init status servers discard open/ ],
    [ [ 'state-key', 'bsl1', 'rotate' ], 2, qr/takes one of/ ],
    [ [ 'state-key', 'bsl1', 'Discard' ], 2, qr/takes one of/ ],
    [ [ 'state-key', 'bsl1', 'discard --apply' ], 2, qr/takes one of/ ],
    [ [ 'state-key', 'bsl1', 'init --generate' ], 2, qr/takes one of/ ],
    [ [ 'state-key', 'bsl1', undef ], 2, qr/takes one of/ ],
    [ [ 'key-server', 'bsl1', 'rotate' ], 2, qr/key-server takes one of: setup status/ ],
    [ [ 'bogus', 'bsl1', 'check' ], 2, qr/no verb/ ],
    [ [ 'state-key', 'tch1', 'check' ], 3, qr/not a bootstrap layer host/ ],
    [ [ 'state-key', 'nobody', 'check' ], 4, qr/no host named nobody/ ],
) {
    my $res = eval { $d->remote(@{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == $case->[1] && $@->{msg} =~ $case->[2], "refused ($case->[1]): $case->[2]") or diag(explain $@);
}
is(scalar @calls, $n, 'a refusal makes no call to the host');

# disk-show: one allowlisted script, no argument, a registered BSL host only
$n = @calls;
$r = $d->disk_show('bsl1');
is($calls[-1]{script}, 'disk-show', 'disk-show: the script of the allowlist is called');
is_deeply($calls[-1]{args}, [], 'disk-show: no argument');
ok(!defined $calls[-1]{input}, 'disk-show: no input');
is($r->{mac}, '525400aabb01', 'disk-show: the host is found by its name');
for my $case (
    [ [ 'tch1' ], 3, qr/not a bootstrap layer host/ ],
    [ [ 'nobody' ], 4, qr/no host named nobody/ ],
    [ [ undef ], 2, qr/--host is required/ ],
) {
    my $res = eval { $d->disk_show(@{ $case->[0] }) };
    ok(!$res && ref $@ eq 'HASH' && $@->{code} == $case->[1] && $@->{msg} =~ $case->[2], "disk-show refused ($case->[1]): $case->[2]") or diag(explain $@);
}
is(scalar @calls, $n + 1, 'disk-show: one call, none for a refusal');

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

unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 init 2>$root/err`;
is($? >> 8, 0, 'state-key HOST init: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 state-key-remote init$/, 'through hps-run.sh, the wrapper and its one word');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap key-server bsl1 status 2>$root/err`;
is($? >> 8, 0, 'key-server HOST status');
unlink "$root/stub.log";
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap key-server bsl1 setup --port 7500 2>$root/err`;
is($? >> 8, 0, 'key-server HOST setup --port N: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 key-server-remote setup --port 7500$/, 'through hps-run.sh, the wrapper, the word and the port');
for my $bad ('setup --port', 'setup --port 80', 'setup --port 1023', 'setup --port 65536', 'setup --port 7x00', 'setup --port -7500',
             'setup --port 7500 x', 'setup --port=7500', 'setup 7500', 'status --port 7500') {
    unlink "$root/stub.log";
    $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap key-server bsl1 $bad 2>&1`;
    is($? >> 8, 2, "key-server HOST $bad: a usage error (2)");
    ok(!-e "$root/stub.log", "key-server HOST $bad: the host is not called");
}
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap key-server bsl1 setup --port 7500 --keep-port 80 2>$root/err`;
is($? >> 8, 0, 'key-server HOST setup --port N --keep-port M: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 key-server-remote setup --port 7500 --keep-port 80$/, 'through hps-run.sh, the wrapper, the port and the kept port');
for my $bad ('setup --port 7500 --keep-port 7500', 'setup --port 7500 --keep-port 81', 'setup --port 7500 --keep-port x', 'setup --port 7500 --keep-port',
             'setup --keep-port 80', 'setup --port 7500 --keep 80', 'setup --port 7500 --keep-port 80 80', 'status --keep-port 80') {
    unlink "$root/stub.log";
    $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap key-server bsl1 $bad 2>&1`;
    is($? >> 8, 2, "key-server HOST $bad: a usage error (2)");
    ok(!-e "$root/stub.log", "key-server HOST $bad: the host is not called");
}
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 servers http://tang-a.local http://192.0.2.7:7500 2>$root/err`;
is($? >> 8, 0, 'state-key HOST servers URL...: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 state-key-remote servers http:\/\/tang-a\.local http:\/\/192\.0\.2\.7:7500$/, 'through hps-run.sh, the wrapper, the word and the URLs');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 servers 2>&1`;
is($? >> 8, 2, 'state-key HOST servers with no URL is a usage error (2)');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 servers tang-a.local 2>&1`;
is($? >> 8, 2, 'state-key HOST servers with a bare name is refused (2)');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 check http://tang-a.local 2>&1`;
is($? >> 8, 2, 'state-key HOST check with an argument is a usage error (2)');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 close 2>&1`;
is($? >> 8, 2, 'state-key HOST close: no such word (2)');
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 open 2>$root/err`;
is($? >> 8, 0, 'state-key HOST open: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 state-key-remote open$/, 'open: through hps-run.sh and the wrapper, the word alone');
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 discard 2>$root/err`;
is($? >> 8, 0, 'state-key HOST discard: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 state-key-remote discard$/, 'discard: through hps-run.sh and the wrapper, a dry run (no --apply)');
unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 discard --apply 2>$root/err`;
is($? >> 8, 0, 'state-key HOST discard --apply: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 state-key-remote discard --apply$/, 'discard --apply: the word and the option');
for my $bad ('discard --yes', 'discard --apply --apply', 'discard http://tang-a.local', 'open --recovery', 'open --apply', 'init --apply', 'status --apply', 'check --apply') {
    unlink "$root/stub.log";
    $out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 $bad 2>&1`;
    is($? >> 8, 2, "state-key HOST $bad: a usage error (2)");
    ok(!-e "$root/stub.log", "state-key HOST $bad: the host is not called");
}
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap state-key bsl1 2>&1`;
is($? >> 8, 2, 'state-key HOST alone is a usage error');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap deploy --host bsl1 --boot-disk ata-A --host-address 192.0.2.10/24 --boot-nic-mac aa:bb:cc:dd:ee:01 --key-server http://tang-a.local --key-server http://tang-b.local 2>$root/err`;
open($lf, '<', "$root/stub.log") or die;
my @l = <$lf>;
like($l[-1], qr/--key-server http:\/\/tang-a\.local --key-server http:\/\/tang-b\.local/, 'deploy --key-server is repeatable through the program');

unlink "$root/stub.log";
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap disk-show bsl1 2>$root/err`;
is($? >> 8, 0, 'disk-show HOST: the exit of the node script');
open($lf, '<', "$root/stub.log") or die;
like(scalar <$lf>, qr/^--json 525400aabb01 disk-show$/, 'through hps-run.sh and the script, with no argument');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap disk-show bsl1 more 2>&1`;
is($? >> 8, 2, 'disk-show HOST with another word is a usage error');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap disk-show 2>&1`;
is($? >> 8, 2, 'disk-show alone is a usage error');
$out = `$^X -I$Bin/../lib/perl $Bin/../bin/hps-bootstrap disk-show tch1 2>&1`;
is($? >> 8, 3, 'disk-show of a host that is not BSL is refused (3)');

done_testing;
