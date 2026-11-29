#!/usr/bin/env perl
# hps-onboard assign refuses a profile whose image the pin lacks, as repin does (docs/OPERATOR.md,
# HPS::Onboard::_check_pin_has_image). STARTER and profiles outside the image map are unaffected.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;

my $base = tempdir(CLEANUP => 1);
my $res  = tempdir(CLEANUP => 1);
my $reg  = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db");
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
$reg->os_set('x86_64:nixos:26.05', 'kernel', 'bzImage');

sub make_pin {
    my ($pin, @profiles) = @_;
    for my $p (@profiles) {
        make_path("$res/nixos/$pin/$p");
        open my $fh, '>', "$res/nixos/$pin/$p/boot.json" or die $!;
        print {$fh} '{"init":"/x"}';
        close $fh;
        for my $f (qw(bzImage initrd)) {
            open my $af, '>', "$res/nixos/$pin/$p/$f" or die $!;
            print {$af} "x\n";
            close $af;
        }
    }
}
make_pin('pin-new', qw(audit node-cnh node-builder));    # built after step 7: no node-converged, no node-base
make_pin('pin-old', qw(audit node-cnh node-converged node-base));

my @h = map { sprintf('52:54:00:00:01:%02x', $_) } 1 .. 7;
$reg->host_set($_, 'STATE', 'HELD') for @h;
my $ob = HPS::Onboard->new(registry => $reg, resources => $res);
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; my $e = $@; return ref $e ? $e : undef }
my %a = (type => 'SCH', os => 'x86_64:nixos:26.05');

my $e = err_of(sub { $ob->assign($h[0], { %a, profile => 'CONVERGED', pin => 'pin-new' }) });
is($e && $e->kind, 'refused', 'CONVERGED on a pin without node-converged is refused (exit 3)');
like($e->message, qr/\APin pin-new has no node-converged image, which host profile CONVERGED boots; give a pin that holds it\z/, 'same wording as repin');
is($reg->host_get($h[0], 'STATE'), 'HELD', 'a refused host stays HELD');
ok(!$reg->host_exists($h[0], 'HOST_PROFILE'), 'and nothing is written');

$e = err_of(sub { $ob->assign($h[1], { %a, profile => 'DEFAULT', pin => 'pin-new' }) });
like($e && $e->message, qr/has no node-base image, which host profile DEFAULT boots/, 'DEFAULT names node-base');

$e = err_of(sub { $ob->assign($h[2], { %a, profile => 'CONVERGED', pin => 'pin-old' }) });
is($e, undef, 'CONVERGED on a pin that holds node-converged is assigned');
is($reg->host_get($h[2], 'STATE'), 'NETWORK_BOOT', '... and boots');

$e = err_of(sub { $ob->assign($h[3], { %a, type => 'CNH', profile => 'CONTAINER_HOST', pin => 'pin-new' }) });
is($e, undef, 'CONTAINER_HOST on a pin with node-cnh is assigned');
$e = err_of(sub { $ob->assign($h[4], { %a, profile => 'BUILDER', pin => 'pin-old' }) });
like($e && $e->message, qr/Pin pin-old has no node-builder image, which host profile BUILDER boots/, 'BUILDER on a pin without node-builder is refused');

$e = err_of(sub { $ob->assign($h[5], { %a, profile => 'STARTER' }) });
is($e, undef, 'STARTER takes no pin and is unaffected');
$e = err_of(sub { $ob->assign($h[6], { %a, profile => 'SOMETHING_ELSE', pin => 'pin-new' }) });
is($e, undef, 'a profile outside the image map is not checked');

$e = err_of(sub { $ob->assign($h[0], { %a, profile => 'CONVERGED', pin => 'pin-not-built-yet' }) });
is($e, undef, 'a pin directory that does not exist yet is still accepted, as before');

done_testing;
