#!/usr/bin/env perl
# Drives a storage controller holds and does not present to the OS (HPS::HiddenDrives): the list
# read from the kernel messages of an audit stored before the check, the list built from the node's
# sources, what hps-onboard show, list and assign print, and that nothing identifying a drive is kept.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($RealBin);
use lib "$RealBin/../lib/perl";
use JSON::PP;
use HPS::Registry;
use HPS::Onboard;
use HPS::HiddenDrives;

# The kernel messages of the DL360 Gen9 with a Smart Array P440ar in HBA mode: the SAS pair is masked.
my @dmesg = (
    '[    4.043400] hpsa 0000:03:00.0: scsi 0:3:0:0: added RAID           HP       P440ar           controller SSDSmartPathCap- En- Exp=1',
    '[    4.043410] hpsa 0000:03:00.0: scsi 0:0:0:0: added Direct-Access     ATA      Samsung SSD 870  PHYS DRV SSDSmartPathCap- En- Exp=0',
    '[    4.043434] hpsa 0000:03:00.0: scsi 0:0:1:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0',
    '[    4.043440] hpsa 0000:03:00.0: scsi 0:0:2:0: added Direct-Access     ATA      Samsung SSD 870  PHYS DRV SSDSmartPathCap- En- Exp=0',
    '[    4.043447] hpsa 0000:03:00.0: scsi 0:0:3:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0',
    '[    4.043460] hpsa 0000:03:00.0: scsi 0:0:4:0: added Enclosure          HPE      Smart Adapter    enclosure SSDSmartPathCap- En- Exp=0',
);

sub old_audit {
    return {
        schema => 'hps-audit/1', collected_at => '2026-11-09T10:00:00Z',
        dmi => { sys_vendor => 'HP', product_name => 'ProLiant DL360 Gen9' },
        pci => qq{03:00.0 "RAID bus controller" "Hewlett-Packard Company" "Smart Array Gen9 Controllers" -r01 "HP" "P440ar"\n},
        storage_controllers => { scsi_hosts => [ { host => 'host0', driver => 'hpsa' } ] },
        block => { blockdevices => [
            { name => 'sda', type => 'disk', size => '465.8G', model => 'Samsung SSD 870 EVO 500GB' },
            { name => 'sdb', type => 'disk', size => '465.8G', model => 'Samsung SSD 870 EVO 500GB' } ] },
        dmesg => [ '[0.1] unrelated', @dmesg ],
    };
}

# An audit stored before the check: the list is built from its kernel messages.
{
    my $d = HPS::HiddenDrives::derive(old_audit());
    is($d->{count}, 2, 'two hidden drives from the stored kernel messages');
    is($d->{from}, 'kernel_messages', 'marked as from the kernel messages');
    is_deeply([ map { $_->{model} } @{ $d->{drives} } ], [ 'EG0300FCVBF', 'EG0300FCVBF' ], 'model EG0300FCVBF');
    is_deeply([ map { $_->{vendor} } @{ $d->{drives} } ], [ 'HP', 'HP' ], 'vendor HP');
    is_deeply([ map { $_->{scsi_address} } @{ $d->{drives} } ], [ '0:0:1:0', '0:0:3:0' ], 'SCSI addresses');
    is($d->{drives}[0]{controller}{pci}, '0000:03:00.0', 'controller PCI address');
    like($d->{drives}[0]{controller}{model}, qr/Smart Array Gen9/, 'controller model from lspci');
    is($d->{drives}[0]{why}, 'masked', 'why: masked');

    my $r = HPS::Onboard::render_audit(old_audit(), mac => '525400000001');
    like($r, qr/Behind the controller, not presented to the OS: 2 drives \(from the stored kernel messages\)/, 'summary line, marked');
    like($r, qr/bay 1, scsi 0:0:1:0, HP EG0300FCVBF, size unknown, masked by the driver/, 'one line for the first drive');
    like($r, qr/bay 3, scsi 0:0:3:0, HP EG0300FCVBF/, 'one line for the second drive');
    like($r, qr/predates the check; hps-onboard reaudit 525400000001 takes it again/, 'tells the operator to reaudit');
    like($r, qr/Drives the OS cannot see \(last 6 hpsa kernel messages/, 'the raw kernel block stays');
    like($r, qr/Disks\n.*Behind the controller.*Drives the OS cannot see/s, 'structured list after Disks, raw text under it');
    like(HPS::HiddenDrives::notice(old_audit()), qr/Hidden drives: 2 drives behind the controller/, 'headline notice');
}

# An old audit with no controller messages at all: not checked, never "none".
{
    my $a = old_audit();
    $a->{dmesg} = ['[0.1] unrelated'];
    my $r = HPS::Onboard::render_audit($a, mac => '525400000001');
    like($r, qr/not presented to the OS: not checked/, 'no kernel evidence is not checked');
    like($r, qr/reaudit 525400000001/, 'reaudit named');
    is(HPS::HiddenDrives::notice($a), '', 'no notice');
    # kernel messages and none masked: none found, still marked old
    $a->{dmesg} = [ grep { !/masked/ } @dmesg ];
    $r = HPS::Onboard::render_audit($a, mac => '525400000001');
    like($r, qr/not presented to the OS: none found \(from the stored kernel messages\)/, 'none masked');
}

# A node audit with its sources: one record for a drive two sources describe.
sub node_audit {
    my (%o) = @_;
    my $a = old_audit();
    my $sd = sub { my ($i, $v, $m, $b, $t) = @_; return { index => $i, vendor => $v, model => $m, size_bytes => $b, transport => $t, driver => 'hpsa', host => '0' } };
    $a->{hidden_sources} = {
        schema => 1,
        kernel_lines => [ @dmesg ],
        smartctl => { status => 'ok', drives => [
            $sd->(0, 'ATA', 'Samsung SSD 870 EVO 500GB', 500107862016, 'SATA'), $sd->(1, 'ATA', 'Samsung SSD 870 EVO 500GB', 500107862016, 'SATA'),
            $sd->(2, 'HP', 'EG0300FCVBF', 300000000000, 'SAS'), $sd->(3, 'HP', 'EG0300FCVBF', 300000000000, 'SAS') ] },
        sysfs => { status => 'ok', reason => 'the kernel exposes no SAS end devices', drives => [] },
        ses => ($o{ses} // { status => 'ok', reason => 'no SES enclosure is exposed to the OS', slots => [] }),
    };
    return $a;
}
{
    my $a = HPS::HiddenDrives::annotate(node_audit());
    my $h = $a->{hidden_drives};
    is($h->{count}, 2, 'two records, not four: the presented SSDs are left out and the sources agree');
    is_deeply($h->{drives}[0]{sources}, [ 'kernel', 'smartctl' ], 'each record names the sources that said so');
    is($h->{drives}[1]{size}, '300 GB', 'size from smartctl');
    is($h->{drives}[1]{transport}, 'SAS', 'transport');
    my $r = HPS::Onboard::render_audit($a, mac => '525400000001');
    like($r, qr/Behind the controller, not presented to the OS: 2 drives\n/, 'summary line');
    unlike($r, qr/from the stored kernel messages\)\n  Asked/, 'not marked old');
    like($r, qr/bay 1, scsi 0:0:1:0, HP EG0300FCVBF, 300 GB, SAS, masked by the driver/, 'bay, model, size, transport, why');
    like($r, qr/Asked: kernel: 2 found; smartctl: 2 found; sysfs: the kernel exposes no SAS end devices; ses: no SES enclosure is exposed to the OS/, 'the sources asked: a source with nowhere to look says why, not none found');
    unlike($r, qr/predates/, 'a current audit does not say it predates');

    # SES slots paired with the records in order
    my $s = HPS::HiddenDrives::annotate(node_audit(ses => { status => 'ok', slots => [ { enclosure => '0:0:4:0', slot => 2, status => 'OK' }, { enclosure => '0:0:4:0', slot => 4, status => 'OK' } ] }));
    is($s->{hidden_drives}{count}, 2, 'SES slots do not add drives the other sources found');
    is_deeply([ map { $_->{slot} } @{ $s->{hidden_drives}{drives} } ], [ 2, 4 ], 'slot numbers paired in order');
    is_deeply($s->{hidden_drives}{drives}[0]{sources}, [ 'kernel', 'smartctl', 'ses' ], 'SES named as a source');
}

# None: one line, with the sources asked, so "none" differs from "not checked".
{
    my $a = node_audit();
    $a->{hidden_sources}{kernel_lines} = [];
    $a->{dmesg} = [];
    $a->{hidden_sources}{smartctl} = { status => 'not available', reason => 'smartctl is not installed', drives => [] };
    HPS::HiddenDrives::annotate($a);
    is($a->{hidden_drives}{count}, 0, 'nothing found');
    my $r = HPS::Onboard::render_audit($a, mac => '525400000001');
    like($r, qr/not presented to the OS: none found\. Asked: kernel: not available \(no hpsa device message[^)]*\); smartctl: not available \(smartctl is not installed\); sysfs: the kernel exposes no SAS end devices; ses: no SES enclosure is exposed to the OS\n/, 'none, with each source and its reason');
    is(HPS::HiddenDrives::notice($a), '', 'no notice for none');
}

# A source that looked and found nothing says none found; one with nowhere to look says why.
{
    my $a = node_audit();
    $a->{hidden_sources}{sysfs} = { status => 'ok', drives => [] };
    $a->{hidden_sources}{smartctl} = { status => 'ok', reason => 'no controller it can ask', drives => [] };
    HPS::HiddenDrives::annotate($a);
    my $r = HPS::Onboard::render_audit($a, mac => '525400000001');
    like($r, qr/smartctl: no controller it can ask; sysfs: none found;/, 'reason printed for a source with nothing to ask, none found for one that looked');
}

# Nothing identifying a drive is in what the merge keeps, even when the node's sources hold more.
{
    my $a = node_audit();
    $a->{hidden_sources}{smartctl}{drives}[2]{serial} = 'SECRETSERIAL';
    my $json = encode_json(HPS::HiddenDrives::annotate($a)->{hidden_drives});
    unlike($json, qr/SECRETSERIAL/, 'the merged list carries only the fields it names');
}

# hps-audit-hidden: stdin to stdout; an input it cannot read is written back with exit 1.
{
    my $in = encode_json(node_audit());
    my $tmp = File::Temp->new;
    print {$tmp} $in;
    close $tmp;
    my $out = qx($^X -I$RealBin/../lib/perl $RealBin/../bin/hps-audit-hidden < $tmp);
    is($? >> 8, 0, 'hps-audit-hidden exits 0');
    is(decode_json($out)->{hidden_drives}{count}, 2, 'it adds the list');
    my $bad = File::Temp->new;
    print {$bad} 'not json';
    close $bad;
    my $o2 = qx($^X -I$RealBin/../lib/perl $RealBin/../bin/hps-audit-hidden < $bad 2>/dev/null);
    is($? >> 8, 1, 'a document it cannot decode: exit 1');
    is($o2, 'not json', 'and it is written back unchanged');
}

# hps-onboard show, list and assign.
{
    my $base = tempdir(CLEANUP => 1);
    local $ENV{HPS_CONFIG_BASE}         = $base;
    local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
    local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
    local $ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;
    make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
    my $reg = HPS::Registry->new;
    $reg->system_set('ACTIVE_CLUSTER', 'lab');
    $reg->os_set('x86_64:nixos:26.05', 'kernel', 'bzImage');
    my ($old, $new, $none) = ('52:54:00:00:00:01', '52:54:00:00:00:02', '52:54:00:00:00:03');
    $reg->host_set($old, 'STATE', 'HELD');
    $reg->host_set($old, 'audit', decode_json(encode_json(old_audit())));
    $reg->host_set($new, 'STATE', 'HELD');
    $reg->host_set($new, 'audit', decode_json(encode_json(HPS::HiddenDrives::annotate(node_audit()))));
    $reg->host_set($none, 'STATE', 'HELD');
    my $clean = old_audit();
    $clean->{dmesg} = [ grep { !/masked/ } @dmesg ];
    $reg->host_set($none, 'audit', decode_json(encode_json($clean)));

    my $cli = sub { my @cmd = ($^X, "-I$RealBin/../lib/perl", "$RealBin/../bin/hps-onboard", @_); my $o = qx(@cmd 2>&1); return ($? >> 8, $o) };
    my ($rc, $out) = $cli->('show', $new);
    is($rc, 0, 'show exits 0');
    like($out, qr/Host 525400000002\n  State: HELD\n  Hidden drives: 2 drives behind the controller, not presented to the OS/, 'notice with the headline facts, above Identity');
    like($out, qr/Disks\n.*Behind the controller, not presented to the OS: 2 drives\n/s, 'the block after Disks');
    ($rc, $out) = $cli->('show', $old);
    like($out, qr/Hidden drives: 2 drives .*\[from the stored kernel messages\]/, 'old audit: notice marked');
    like($out, qr/reaudit 525400000001 takes it again/, 'old audit: reaudit named with the MAC');
    ($rc, $out) = $cli->('show', $none);
    unlike($out, qr/Hidden drives:/, 'no notice without hidden drives');

    ($rc, $out) = $cli->('list');
    like($out, qr/^525400000001 +yes +\S.*2 hidden drives behind the controller$/m, 'list marks a host with hidden drives');
    like($out, qr/^525400000002 +yes .*2 hidden drives behind the controller$/m, 'list marks the other');
    unlike($out, qr/^525400000003.*hidden/m, 'list leaves a clean host unmarked');

    ($rc, $out) = $cli->('assign', $new, qw(--type SCH --profile CONVERGED --os x86_64:nixos:26.05 --pin nixos-26.05.20261109));
    is($rc, 0, 'assign exits 0');
    like($out, qr/Assigned 525400000002: state now NETWORK_BOOT\n  Note: 2 drives are behind the controller and not presented to the OS \(hps-onboard show 525400000002 lists them\)\./, 'assign says so in one line');
    ($rc, $out) = $cli->('assign', $none, qw(--type SCH --profile CONVERGED --os x86_64:nixos:26.05 --pin nixos-26.05.20261109));
    unlike($out, qr/Note:/, 'assign of a clean host adds no line');
}

done_testing;
