#!/usr/bin/env perl
# HPS::ClusterLaunch::boot_failed_reason (docs/CLUSTER-LAUNCH.md, step 15): the serial console of a storage VM in, the reason its boot
# failed out, or undef. Pure text; nothing runs.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterLaunch;

my $E = "\e";
my $failed = join q{}, map { "$_\n" } (
    'http://192.0.2.2/audit/initrd... ok',
    'EFI stub: ERROR: Failed to load initrd: 0x8000000000000009',
    'EFI stub: ERROR: efi_stub_entry() failed!',
    'Could not boot: Error 0x7f048289 (https://ipxe.org/7f048289)',
    'Could not boot image: Error 0x7f048289 (https://ipxe.org/7f048289)',
    'BdsDxe: starting Boot0006 "EFI Internal Shell" from Fv(7CB8BDBD-0000)',
    "${E}[0m${E}[37m${E}[40mUEFI Interactive Shell v2.2",
    "${E}[1m${E}[33m${E}[40mShell> ${E}[0m",
);
my $r = HPS::ClusterLaunch::boot_failed_reason($failed);
ok( defined $r, 'the real console that ends at the firmware shell: failed' );
like( $r, qr/Shell>/, '  the reason quotes the prompt' );

my $r2 = HPS::ClusterLaunch::boot_failed_reason( join q{}, map { "$_\n" } grep { !/UEFI Interactive|Shell>|BdsDxe/ } split /\n/, $failed );
like( $r2 // q{}, qr/Could not boot image: Error 0x7f048289/, 'a console that ends at Could not boot: failed, quoting that line' );

my $plain = $failed;
$plain =~ s/\e//g;
ok( defined HPS::ClusterLaunch::boot_failed_reason($plain), 'the same text with the escape characters lost: failed' );

is( HPS::ClusterLaunch::boot_failed_reason("http://192.0.2.2/audit/vmlinuz... ok\nhttp://192.0.2.2/audit/initrd...  0%  1%  2%\n"), undef, 'a download in progress: not failed' );
is(
    HPS::ClusterLaunch::boot_failed_reason("http://192.0.2.2/audit/initrd... ok\nEFI stub: Booting Linux Kernel...\n[    0.000000] Linux version 6.12.1\n[    1.234567] systemd[1]: Starting audit\n"),
    undef, 'a running audit image: not failed'
);
is(
    HPS::ClusterLaunch::boot_failed_reason( $failed . "iPXE initialising devices... ok\nhttp://192.0.2.2/audit/initrd...  0%  3%\n" ),
    undef, 'an older failed boot followed by a new attempt that is downloading: not failed'
);
is(
    HPS::ClusterLaunch::boot_failed_reason( "Could not boot image: Error 0x7f048289 (https://ipxe.org/7f048289)\nhttp://192.0.2.2/audit/vmlinuz... ok\n[    0.000000] Linux version 6.12.1\n" ),
    undef, 'an older failure followed by a running kernel: not failed'
);
is( HPS::ClusterLaunch::boot_failed_reason(q{}),         undef, 'empty text: not failed' );
is( HPS::ClusterLaunch::boot_failed_reason("\n  \n"),    undef, 'blank lines only: not failed' );
is( HPS::ClusterLaunch::boot_failed_reason(undef),       undef, 'no text: not failed' );

done_testing();
