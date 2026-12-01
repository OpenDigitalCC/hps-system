#!/usr/bin/env perl
# hps-onboard verbs take a host by MAC or by name, as the label verbs do: show, set-key, unset-key, nets, repin, boot-mode,
# accept-move and forget. assign and reaudit stay MAC-only (a held host has no name). A name no host has is notfound, a name
# more than one host has is refused naming the hosts, text that is no name is a usage error.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

sub err_of { my ($c) = @_; eval { $c->(); 1 } and return undef; return $@ }
my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_ONBOARD_NO_SYSLOG} = 1;
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->cluster_set('lab', 'network_dns_domain', 'lab.hps');
$reg->cluster_set('lab', 'network_layout', { storage => { cidr => '10.5.0.0/24', vlan => 5, bridge => 'br-s', purpose => 'storage' } });
my ($a, $b, $c, $held) = ('5254000000a1', '5254000000a2', '5254000000a3', '5254000000f1');
$reg->host_set($a, $_->[0], $_->[1]) for [ STATE => 'UNMANAGED' ], [ HOSTNAME => 'bsl-001' ], [ IP => '10.9.0.50' ], [ TYPE => 'BSL' ];
$reg->host_set($b, $_->[0], $_->[1]) for [ STATE => 'INSTALLED' ], [ HOSTNAME => 'dup-1.lab.hps' ], [ TYPE => 'TCH' ];
$reg->host_set($c, $_->[0], $_->[1]) for [ STATE => 'INSTALLED' ], [ HOSTNAME => 'dup-1' ], [ TYPE => 'SCH' ];
$reg->host_set($held, 'STATE', 'HELD');
my $hook = "$base/hook.sh";
open(my $h, '>', $hook) or die; print {$h} "#!/bin/bash\nexit 0\n"; close $h; chmod 0755, $hook;
my $ob = HPS::Onboard->new(registry => $reg, forget_cmd => $hook);

# show by name, by first label, by MAC
is($ob->show('bsl-001')->{mac}, $a, 'show by name');
is($ob->show($a)->{mac}, $a, 'show by MAC still works');
is($ob->show('52:54:00:00:00:A1')->{mac}, $a, '... in any format');
# names that match more than one host
my $e = err_of(sub { $ob->show('dup-1') });
is($e && $e->kind, 'refused', 'a name two hosts carry is refused');
like($e && $e->message, qr/matches more than one host \($b, $c\)|matches more than one host \($c, $b\)/, '... naming the hosts');
$e = err_of(sub { $ob->show('nobody') });
is($e && $e->kind, 'notfound', 'an unknown name');
like($e && $e->message, qr/No host in the registry matches: nobody/, '... says so');
$e = err_of(sub { $ob->show('bad name') });
is($e && $e->kind, 'usage', 'text that is no MAC or host name is a usage error');
$e = err_of(sub { $ob->show('5254000000ff') });
is($e && $e->kind, 'notfound', 'an unknown MAC is notfound as before');

# the other verbs
my $r = $ob->set_key('bsl-001', ['boot_bridge=br-lab']);
is($r->{mac}, $a, 'set-key by name');
$r = $ob->unset_key('bsl-001', ['boot_bridge']);
is($r->{mac}, $a, 'unset-key by name');
is($ob->attach_nets('bsl-001', ['storage'])->{mac}, $a, 'nets --attach by name');
is(scalar @{ $ob->nets('bsl-001') }, 1, 'nets by name');
$e = err_of(sub { $ob->repin('bsl-001', { pin => 'nixos-1.2' }) });
is($e && $e->kind, 'notfound', 'repin by name reaches the host (the pin is what is missing)') or diag $e && $e->message;
unlike($e && $e->message, qr/Invalid MAC/, '... and no MAC complaint');
$e = err_of(sub { $ob->boot_mode('bsl-001', { mode => 'starter' }) });
like($e && $e->message, qr/bsl-001|Host 5254000000a1/, 'boot-mode by name reaches the host');
unlike($e && $e->message, qr/Invalid MAC/, '... no MAC complaint');
$e = err_of(sub { $ob->accept_move('bsl-001') });
like($e && $e->message, qr/neither boot_mode_previous nor system_pin_previous/, 'accept-move by name reaches the host');
$e = err_of(sub { $ob->forget('dup-1', dry_run => 1) });
is($e && $e->kind, 'refused', 'forget refuses a name two hosts carry');
my $f = $ob->forget('bsl-001', dry_run => 1);
is($f->{mac}, $a, 'forget by name (dry run)');
ok($reg->host_exists($a), '... leaves the host');
$f = $ob->forget('bsl-001');
ok(!$reg->host_exists($a), 'forget by name removes it');

# assign and reaudit take a MAC of a held host only
$e = err_of(sub { $ob->assign('bsl-001', { type => 'SCH', profile => 'X', os => 'a:b:c', pin => 'p1' }) });
is($e && $e->kind, 'usage', 'assign takes no name');
$e = err_of(sub { $ob->reaudit('dup-1') });
is($e && $e->kind, 'usage', 'reaudit takes no name');
is($ob->reaudit($held)->{mac}, $held, 'reaudit takes the MAC of a held host');

done_testing;
