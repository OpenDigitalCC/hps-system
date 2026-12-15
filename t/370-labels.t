#!/usr/bin/env perl
# Labels on hosts (docs/TENANTS.md, "Labels"): the label syntax, the matching rule, the labels the audit derives
# from what it already records (the PCI list: gpu), the operator verbs (hps-onboard label-add, label-remove,
# labels) in process and on the command line, that an audit label cannot be removed, the events, and the audit
# path (bin/hps-audit-labels).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Registry;
use HPS::Onboard;
use HPS::Labels;
use HPS::Log;

#--- the syntax
{
    my @good = ('gpu', 'nvme', 'location=rack-a', 'a', 'a-b-c', 'gpu=a100', 'zone=1', 'x=0.5_y-z', 'a' . ('b' x 31), 'a=' . ('1' x 32));
    ok(HPS::Labels::valid($_), "valid: $_") for @good;
    my @bad = ('', 'GPU', '1gpu', '-gpu', 'gpu=', '=a', 'gpu==a', 'gpu=A', 'gpu=-a', 'gpu=.a', 'gpu=a b', 'gp u', 'gpu=a=b', "gpu\n", "gpu=a\n", 'a' . ('b' x 32), 'a=' . ('1' x 33),
        'gpu;id', 'gpu$x', 'gpu/x', '../gpu', 'gpu_x', 'gpu:a');
    ok(!HPS::Labels::valid($_), 'not valid: ' . ($_ =~ s/\n/\\n/gr)) for @bad;
    ok(!HPS::Labels::valid(undef), 'not valid: undef');
    ok(!HPS::Labels::valid(['gpu']), 'not valid: a list');
    ok(!HPS::Labels::valid({}), 'not valid: an object');
    is(HPS::Labels::name('location=rack-a'), 'location', 'name of a name=value label');
    is(HPS::Labels::name('gpu'), 'gpu', 'name of a name label');
}

#--- the matching rule
{
    my @have = ('gpu=a100', 'location=rack-a', 'nvme');
    ok(HPS::Labels::matches('gpu', \@have), 'name matches name=value');
    ok(HPS::Labels::matches('nvme', \@have), 'name matches name');
    ok(HPS::Labels::matches('gpu=a100', \@have), 'name=value matches exactly that');
    ok(!HPS::Labels::matches('gpu=h100', \@have), 'name=value does not match another value');
    ok(!HPS::Labels::matches('nvme=x', \@have), 'name=value does not match the bare name');
    ok(!HPS::Labels::matches('location=rack-b', \@have), 'another place');
    ok(!HPS::Labels::matches('gp', \@have), 'a prefix of a name is not a match');
    ok(!HPS::Labels::matches('gpu-big', \@have), 'a longer name is not a match');
    ok(!HPS::Labels::matches('ssd', \@have), 'a label the set does not have');
    ok(!HPS::Labels::matches('gpu', []), 'nothing in the set');
    ok(!HPS::Labels::matches('Gpu', \@have), 'not a label at all');
    ok(HPS::Labels::matches('gpu', ['gpu']), 'name matches itself');
    ok(!HPS::Labels::matches('gpu=a100', ['gpu']), 'name=value is not met by a bare name');
    is_deeply([ HPS::Labels::missing([ 'gpu', 'ssd', 'nvme', 'zone=1' ], \@have) ], [ 'ssd', 'zone=1' ], 'missing: the needs not met, in order');
    is_deeply([ HPS::Labels::union([ 'b', 'a' ], ['b', 'c']) ], [ 'a', 'b', 'c' ], 'union: each once, sorted');
}

#--- what an allocation permits (HPS::Labels::permits)
{
    my @al = ('gpu', 'location=rack-a', 'zone=1');
    ok(HPS::Labels::permits('gpu', \@al), 'a listed bare name permits the bare name');
    ok(HPS::Labels::permits('gpu=a100', \@al), 'a listed bare name permits every name=value of it');
    ok(HPS::Labels::permits('gpu=nvidia-a100-pcie-40gb', \@al), 'including a model');
    ok(HPS::Labels::permits('location=rack-a', \@al), 'a listed name=value permits exactly that');
    ok(!HPS::Labels::permits('location', \@al), 'a listed name=value does not permit the bare name');
    ok(!HPS::Labels::permits('location=rack-b', \@al), 'nor another value');
    ok(!HPS::Labels::permits('zone', \@al), 'zone=1 does not permit the bare zone');
    ok(!HPS::Labels::permits('zone=2', \@al), 'nor zone=2');
    ok(!HPS::Labels::permits('nvme', \@al), 'a name the allocation does not list');
    ok(!HPS::Labels::permits('nvme=x', \@al), 'nor a value of it');
    ok(!HPS::Labels::permits('gp', \@al), 'a prefix of a listed name is not covered');
    ok(!HPS::Labels::permits('gpu-big=1', \@al), 'a longer name is not covered');
    ok(!HPS::Labels::permits('gpu', []), 'an allocation with no labels permits nothing');
    ok(!HPS::Labels::permits('Gpu', \@al), 'a need that is not a label is never permitted');
    ok(!HPS::Labels::permits('gpu=', \@al), 'nor an empty value');
    ok(HPS::Labels::matches('gpu', ['gpu=a100']) && !HPS::Labels::permits('gpu', ['gpu=a100']), 'matching a host is unchanged: the bare gpu is met by gpu=a100, but an allocation listing gpu=a100 does not permit it');
}

#--- derivation from the audit: only what the audit already records
my $NVIDIA = qq{04:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090]" -ra1 "ASUSTeK Computer Inc." "Device 87b3"} . qq{\n};
my $NVIDIA_K = qq{04:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090]" -ra1 "ASUSTeK Computer Inc." "Device 87b3" "nouveau"} . qq{\n};
my $COMPUTE = qq{41:00.0 "3D controller" "NVIDIA Corporation" "GH100 [H100 PCIe]" -ra1 "NVIDIA Corporation" "Device 1234"\n};
my $AMD = qq{0a:00.0 "Display controller" "Advanced Micro Devices, Inc. [AMD/ATI]" "Aldebaran/MI200 [Instinct MI250X]" -r02 "Advanced Micro Devices, Inc. [AMD/ATI]" "Device 0b0c"\n};
my $AMDVGA = qq{0b:00.0 "VGA compatible controller" "Advanced Micro Devices, Inc. [AMD/ATI]" "Navi 21 [Radeon RX 6900 XT]" -rc1 "Sapphire" "Device e438"\n};
my $ILO = qq{01:00.1 "VGA compatible controller" "Hewlett-Packard Company" "Integrated Lights-Out Standard Embedded Video" -r01 "Hewlett-Packard Company" "iLO4"\n};
my $MATROX = qq{0d:00.0 "VGA compatible controller" "Matrox Electronics Systems Ltd." "MGA G200eH" -r00 "Hewlett-Packard Company" "iLO4"\n};
my $ASPEED = qq{03:00.0 "VGA compatible controller" "ASPEED Technology, Inc." "ASPEED Graphics Family" -r41 "ASPEED Technology, Inc." "ASPEED Graphics Family"\n};
my $INTEL = qq{00:02.0 "VGA compatible controller" "Intel Corporation" "UHD Graphics 630" -r02 "Dell" "Device 0b1c"\n};
my $NVAUDIO = qq{04:00.1 "Audio device" "NVIDIA Corporation" "GA102 High Definition Audio Controller" -ra1 "ASUSTeK Computer Inc." "Device 87b3"\n};
my $NVBRIDGE = qq{00:01.0 "PCI bridge" "NVIDIA Corporation" "Bridge" -ra1\n};
my $A100 = qq{81:00.0 "3D controller" "NVIDIA Corporation" "GA100 [A100 PCIe 40GB]" -ra1 "NVIDIA Corporation" "Device 145f"\n};
my $A100B = qq{82:00.0 "3D controller" "NVIDIA Corporation" "GA100 [A100 PCIe 40GB]" -ra1 "NVIDIA Corporation" "Device 145f"\n};
my $AMDIGPU = qq{07:00.0 "VGA compatible controller" "Advanced Micro Devices, Inc. [AMD/ATI]" "Cezanne [Radeon Graphics]" -rc9 "Lenovo" "Device 50e1"\n};
my $NOBRACKET = qq{05:00.0 "3D controller" "NVIDIA Corporation" "Tesla P4 Board" -ra1\n};
my $TWOBRACKET = qq{06:00.0 "3D controller" "NVIDIA Corporation" "GA102GL [RTX A6000] [RTX A6000]" -ra1\n};
my $LONG = qq{08:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090 Ti Founders Edition]" -ra1\n};
my $LONGDASH = qq{09:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 [GeForce RTX 3090 Ti Abcd Efgh]" -ra1\n};
my $ODD = qq{0c:00.0 "VGA compatible controller" "NVIDIA Corporation" "GP104 [GeForce  GTX/1080_Ti]" -ra1\n};
my $EMPTYBR = qq{0e:00.0 "VGA compatible controller" "NVIDIA Corporation" "GA102 []" -ra1\n};
my $SYMBOLS = qq{0f:00.0 "VGA compatible controller" "NVIDIA Corporation" "+++ [***]" -ra1\n};
my $G = 'gpu=nvidia-geforce-rtx-3090';    # the label $NVIDIA gives
my $HOSTBR = qq{00:00.0 "Host bridge" "Intel Corporation" "Xeon E7 v4 DMI2" -r01 "Dell" "Device 0000"\n};
{
    my $d = sub { return [ HPS::Labels::derive({ schema => 'hps-audit/1', pci => $_[0] }) ] };
    is_deeply($d->($NVIDIA), ['gpu=nvidia-geforce-rtx-3090'], 'an NVIDIA display device gives gpu=<model>, never the bare gpu');
    is_deeply($d->($NVIDIA_K), ['gpu=nvidia-geforce-rtx-3090'], 'lspci -k adds the driver column: the same label');
    is_deeply($d->($COMPUTE), ['gpu=nvidia-h100-pcie'], 'a 3D controller of a GPU vendor gives its model');
    is_deeply($d->($AMD), ['gpu=amd-instinct-mi250x'], 'an AMD/ATI display controller gives gpu=amd-<model>');
    is_deeply($d->($AMDVGA), ['gpu=amd-radeon-rx-6900-xt'], 'an AMD/ATI VGA device gives gpu=amd-<model>');
    is_deeply($d->($A100), ['gpu=nvidia-a100-pcie-40gb'], 'the example of the ruling: GA100 [A100 PCIe 40GB]');
    is_deeply($d->($AMDIGPU), ['gpu=amd-radeon-graphics'], 'integrated AMD graphics are named by model like any other');
    is_deeply($d->($NOBRACKET), ['gpu=nvidia-tesla-p4-board'], 'a device text with no square brackets is used whole');
    is_deeply($d->($TWOBRACKET), ['gpu=nvidia-rtx-a6000'], 'the last square-bracketed part is the name');
    is_deeply($d->($LONG), ['gpu=nvidia-geforce-rtx-3090-ti-found'], 'a long name is cut to the label rule (value at most 32 characters)');
    ok(length((split /=/, $d->($LONG)->[0])[1]) <= 32, 'the cut value is within 32 characters');
    is_deeply($d->($LONGDASH), ['gpu=nvidia-geforce-rtx-3090-ti-abcd'], 'a cut that ends on a dash drops the dash');
    is_deeply($d->($ODD), ['gpu=nvidia-geforce-gtx-1080-ti'], 'every run of characters outside a-z 0-9 is one dash');
    is_deeply($d->($EMPTYBR), ['gpu=nvidia-ga102'], 'empty brackets: the device text');
    is_deeply($d->($SYMBOLS), [], 'a device text that names nothing gives no label (never an invalid one)');
    is_deeply($d->($A100 . $A100B), ['gpu=nvidia-a100-pcie-40gb'], 'two devices of one model give the label once');
    is_deeply($d->($A100 . $NVIDIA), [ 'gpu=nvidia-a100-pcie-40gb', 'gpu=nvidia-geforce-rtx-3090' ], 'two models give two labels, sorted');
    is_deeply($d->($A100 . $AMDIGPU . $AMD), [ 'gpu=amd-instinct-mi250x', 'gpu=amd-radeon-graphics', 'gpu=nvidia-a100-pcie-40gb' ], 'GPUs of both vendors');
    ok(!(grep { $_ eq 'gpu' } $d->($NVIDIA . $COMPUTE . $AMD)->@*), 'the bare gpu is never given');
    is(HPS::Labels::gpu_model('NVIDIA Corporation', 'GA100 [A100 PCIe 40GB]'), 'nvidia-a100-pcie-40gb', 'gpu_model: the example');
    is(HPS::Labels::gpu_model('Intel Corporation', 'UHD Graphics 630'), undef, 'gpu_model: a vendor that is not decided on gives nothing');
    is(HPS::Labels::gpu_model('NVIDIA Corporation', undef), undef, 'gpu_model: no device text gives nothing');
    is_deeply($d->($HOSTBR . $ILO), [], 'the iLO\'s own video gives nothing');
    is_deeply($d->($MATROX), [], 'the Matrox video of a BMC gives nothing');
    is_deeply($d->($ASPEED), [], 'the ASPEED video of a BMC gives nothing');
    is_deeply($d->($INTEL), [], 'an Intel display device is not decided on: nothing');
    is_deeply($d->($NVAUDIO . $NVBRIDGE), [], 'a device of the vendor that is not display class gives nothing');
    is_deeply($d->($HOSTBR . $ILO . $NVIDIA . $MATROX), [$G], 'a BMC video and a GPU: the GPU\'s label, once');
    is_deeply($d->(''), [], 'an empty PCI list');
    is_deeply($d->("garbage\nnot a pci line\n"), [], 'text that is not an lspci list');
    is_deeply([ HPS::Labels::derive({ schema => 'hps-audit/1' }) ], [], 'an audit without a PCI list gives nothing (no guess)');
    is_deeply([ HPS::Labels::derive({ pci => { x => 1 } }) ], [], 'a PCI value that is not text gives nothing');
    is_deeply([ HPS::Labels::derive(undef) ], [], 'no audit gives nothing');
    is_deeply([ HPS::Labels::derive('x') ], [], 'a document that is not an object gives nothing');
    is(scalar(@HPS::Labels::AUDIT_RULES), 2, 'two rules: gpu and hw (the hook takes more, each from a recorded fact)');
is_deeply([ map { $_->[0] } @HPS::Labels::AUDIT_RULES ], [ 'gpu', 'hw' ], 'the rule names');
    is(ref $HPS::Labels::AUDIT_RULES[0][1], 'CODE', 'a rule is a name and a sub');
    {
        local @HPS::Labels::AUDIT_RULES = ( [ one => sub { return ('a-one') } ], [ many => sub { return ( 'b=1', 'b=2', 'a-one', 'BAD', 'c=' ) } ], [ none => sub { return () } ] );
        is_deeply([ HPS::Labels::derive({}) ], [ 'a-one', 'b=1', 'b=2' ], 'a rule may return a list: each valid label once, sorted, an invalid one dropped');
    }
}

#--- the registry, the operator verbs
my $base = tempdir(CLEANUP => 1);
local $ENV{HPS_CONFIG_BASE}         = $base;
local $ENV{HPS_SYSTEM_REGISTRY}     = "$base/system.db";
local $ENV{HPS_ONBOARD_NETCONF_CMD} = '';
local $ENV{HPS_ONBOARD_NO_SYSLOG}   = 1;
local $ENV{ENVEXEC_CALLER_NAME}     = 'alice';
my $reg = HPS::Registry->new;
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
my ($ga, $gb, $gc) = ('52:54:00:00:00:01', '52:54:00:00:00:02', '52:54:00:00:00:03');
my @LOG;
my $ob = HPS::Onboard->new(registry => $reg, logger => sub { push @LOG, "$_[0] $_[1]" });
for my $m ($ga, $gb, $gc) { $reg->host_set($m, 'STATE', 'NETWORK_BOOT') }
$reg->host_set($ga, 'HOSTNAME', 'node-a');
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return; return ref $@ ? $@ : undef }

# the audit path: store_audit writes labels_audit and nothing else
{
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $NVIDIA });
    is_deeply([ HPS::Labels::store_audit($reg, $ga) ], [$G], 'store_audit returns the labels');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), [$G], 'and writes them as the host key labels_audit');
    ok(!$reg->host_exists($ga, 'labels'), 'the operator\'s key is not written');
    $reg->host_set($gb, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $MATROX });
    is_deeply([ HPS::Labels::store_audit($reg, $gb) ], [], 'a host with no GPU: nothing');
    ok(!$reg->host_exists($gb, 'labels_audit'), 'and no key');
    is_deeply([ HPS::Labels::store_audit($reg, $gc) ], [], 'a host with no audit: nothing');
    ok(!$reg->host_exists($gc, 'labels_audit'), 'and no key');
    # a new audit derives again: the GPU is gone
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR });
    HPS::Labels::store_audit($reg, $ga);
    ok(!$reg->host_exists($ga, 'labels_audit'), 'a new audit without the GPU removes the audit label');
    $reg->host_set($ga, 'audit', { schema => 'hps-audit/1', pci => $HOSTBR . $NVIDIA });
    HPS::Labels::store_audit($reg, $ga);
}

# list
{
    my $r = $ob->host_labels($ga);
    is_deeply([ @$r{qw(audit operator labels)} ], [ [$G], [], [$G] ], 'labels: the audit set shown apart');
    is($r->{mac}, '525400000001', 'with the normalised MAC');
    $r = $ob->host_labels($gb);
    is_deeply([ @$r{qw(audit operator labels)} ], [ [], [], [] ], 'a host with none');
    is($ob->host_labels('525400000001')->{mac}, '525400000001', 'a MAC without colons finds the host');
}

# add
{
    my $r = $ob->label_add($ga, 'location=rack-a');
    is_deeply([ @$r{qw(label changed audit)} ], [ 'location=rack-a', 1, 0 ], 'add: changed');
    is_deeply($reg->host_get_json($ga, 'labels'), ['location=rack-a'], 'stored as the host key labels');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), [$G], 'the audit key is not touched');
    $r = $ob->label_add($ga, 'location=rack-a');
    is($r->{changed}, 0, 'add again: nothing changed');
    $r = $ob->label_add($ga, $G);
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 1 ], 'the operator can add a label the audit gives too (and is told)');
    is_deeply($reg->host_get_json($ga, 'labels'), [ $G, 'location=rack-a' ], 'the operator set is sorted');
    $ob->label_add($gb, 'nvme');
    is_deeply($ob->host_labels($ga)->{labels}, [ $G, 'location=rack-a' ], 'the union holds each once');
    is_deeply($ob->host_labels($gb)->{labels}, ['nvme'], 'the other host has its own');
    # invalid labels and hosts
    for my $bad ('GPU', 'gpu=', '', 'a b', 'x' x 40) {
        my $e = err_of(sub { $ob->label_add($ga, $bad) });
        is($e && $e->kind, 'usage', "add '$bad': usage");
    }
    like(err_of(sub { $ob->label_add($ga, 'Bad;id') })->message, qr/Bad\?id/, 'a refusal shows the label with plain characters only');
    is(err_of(sub { $ob->label_add('52:54:00:99:99:99', 'gpu') })->kind, 'notfound', 'add to an unknown host: not found');
    is(err_of(sub { $ob->label_add('zz', 'gpu') })->kind, 'notfound', 'add to a name no host has: not found (a value that is not a MAC is a host name since 2026-12-01)');
    is(err_of(sub { $ob->label_add('', 'gpu') })->kind, 'usage', 'add with an empty host: usage');
    is_deeply($reg->host_get_json($ga, 'labels'), [ $G, 'location=rack-a' ], 'a refused add changes nothing');
}

# remove
{
    my $r = $ob->label_remove($ga, 'location=rack-a');
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 0 ], 'remove: changed');
    is_deeply($reg->host_get_json($ga, 'labels'), [$G], 'the operator set no longer holds it');
    $r = $ob->label_remove($ga, $G);
    is_deeply([ @$r{qw(changed audit)} ], [ 1, 1 ], 'removing the operator\'s copy of an audit label: done, and the audit still gives it');
    ok(!$reg->host_exists($ga, 'labels'), 'an empty operator set removes the key');
    is_deeply($ob->host_labels($ga)->{labels}, [$G], 'the label is still there, from the audit');
    my $e = err_of(sub { $ob->label_remove($ga, $G) });
    is($e && $e->kind, 'refused', 'removing an audit label the operator did not set: refused');
    like($e->message, qr/comes from the audit/, 'the refusal says so');
    is_deeply($reg->host_get_json($ga, 'labels_audit'), [$G], 'and the audit key is intact');
    $r = $ob->label_remove($ga, 'ssd');
    is($r->{changed}, 0, 'removing a label the host does not have: nothing to do, not an error');
    is(err_of(sub { $ob->label_remove($ga, 'Gpu') })->kind, 'usage', 'a label that is not valid: usage');
    is(err_of(sub { $ob->label_remove('52:54:00:99:99:99', 'gpu') })->kind, 'notfound', 'unknown host: not found');
}

# a host name in place of the MAC (2026-12-01)
{
    $reg->host_set($gb, 'HOSTNAME', 'tch-001.lab.hps');
    my $r = $ob->label_add('node-a', 'zone=9');
    is($r->{mac}, '525400000001', 'label-add by the HOSTNAME');
    is_deeply($reg->host_get_json($ga, 'labels'), ['zone=9'], 'and the label is on that host');
    $r = $ob->label_add('node-a', 'zone=9');
    is($r->{changed}, 0, 'again: nothing changed');
    $r = $ob->host_labels('node-a');
    is_deeply([ @$r{qw(mac operator)} ], [ '525400000001', ['zone=9'] ], 'labels by the HOSTNAME');
    $r = $ob->host_labels('tch-001');
    is($r->{mac}, '525400000002', 'the first label of an FQDN HOSTNAME finds the host');
    $r = $ob->host_labels('tch-001.lab.hps');
    is($r->{mac}, '525400000002', 'so does the whole HOSTNAME');
    $r = $ob->label_remove('node-a', 'zone=9');
    is_deeply([ @$r{qw(mac changed)} ], [ '525400000001', 1 ], 'label-remove by the HOSTNAME');
    ok(!$reg->host_exists($ga, 'labels'), 'and the label is gone');
    my $e = err_of(sub { $ob->label_add('no-such-host', 'zone=9') });
    is($e && $e->kind, 'notfound', 'an unknown name: not found');
    like($e->message, qr/no-such-host/, 'the message carries the name');
    $e = err_of(sub { $ob->host_labels('no-such-host') });
    is($e && $e->kind, 'notfound', 'labels of an unknown name: not found');
    $e = err_of(sub { $ob->label_remove('no-such-host', 'zone=9') });
    is($e && $e->kind, 'notfound', 'label-remove of an unknown name: not found');
    $reg->host_set($gc, 'HOSTNAME', 'node-a.other.hps');
    $e = err_of(sub { $ob->label_add('node-a', 'zone=9') });
    is($e && $e->kind, 'refused', 'a name that two hosts carry (the same first label): refused');
    like($e->message, qr/node-a.*more than one host/, 'and says so, with the name');
    ok(!$reg->host_exists($ga, 'labels') && !$reg->host_exists($gc, 'labels'), 'and nothing was set on either');
    $e = err_of(sub { $ob->label_add('node-a', 'Bad') });
    is($e && $e->kind, 'usage', 'a bad label is still usage with a name');
    $r = $ob->label_add('node-a.other.hps', 'zone=8');
    is($r->{mac}, '525400000003', 'the whole HOSTNAME tells the two apart');
    $ob->label_remove($gc, 'zone=8');
    $reg->host_unset($gc, 'HOSTNAME');
    $reg->host_unset($gb, 'HOSTNAME');
    $r = $ob->host_labels($gc);
    is_deeply($r->{operator}, [], 'tidied');
}

# every host
{
    $ob->label_add($gc, 'zone=2');
    my $all = $ob->all_labels;
    is_deeply([ map { $_->{mac} } @$all ], [qw(525400000001 525400000002 525400000003)], 'every host, by MAC');
    is_deeply([ map { $_->{labels} } @$all ], [ [$G], ['nvme'], ['zone=2'] ], 'with its labels');
    is($all->[0]{hostname}, 'node-a', 'and the host name when there is one');
}

# a stored value that is not a label is never read as one
{
    $reg->host_set($gc, 'labels', [ 'zone=2', 'BAD', 'x y', { a => 1 } ]);
    is_deeply($ob->host_labels($gc)->{operator}, ['zone=2'], 'a stored value that is not a label is ignored');
    $reg->host_set($gc, 'labels', 'gpu');
    is_deeply($ob->host_labels($gc)->{operator}, [], 'a stored value that is not a list is ignored');
    $reg->host_set($gc, 'labels', ['zone=2']);
}

# the events name the acting user and are not withheld by the log viewer
{
    my @ev = grep { /HPS-EVENT/ } @LOG;
    ok(scalar(@ev) >= 4, 'each change is an event') or diag join "\n", @LOG;
    like($ev[0], qr/pri=notice kind=node subject=node-a state=done label location=rack-a added of host 525400000001 by alice/, 'the first: label, host, acting user');
    ok((grep { /label location=rack-a removed of host 525400000001 by alice/ } @ev), 'a removal is logged');
    ok(!(grep { /label \S+ added.*by/ && !/by alice/ } @ev), 'every line names the user');
    ok(!HPS::Log::is_secret($_), 'not withheld by hps-log: ' . ($_ =~ s/^\S+ //r)) for @ev;
    unlike($_, qr/\b(?:refused|failed|denied|error)\b/i, 'and carries no severity word') for @ev;
    my $n = scalar @ev;
    $ob->label_add($ga, $G);
    $ob->label_add($ga, $G);
    is(scalar(grep { /HPS-EVENT/ } @LOG), $n + 1, 'an add that changes nothing logs nothing');
}

#--- the command line
sub run_cli {
    my ($bin, @a) = @_;
    my $out = qx('$^X' '-I$Bin/../lib/perl' '$Bin/../bin/$bin' @{[ map {"'$_'"} @a ]} 2>&1);
    return ($? >> 8, $out);
}
{
    my ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu=a100');
    is($rc, 0, 'label-add exits 0') or diag $out;
    like($out, qr/^Added label gpu=a100 to host 525400000003$/m, 'and says what it did');
    like($out, qr/needs are checked when a workload is defined/, 'and that nothing already defined moves');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu=a100');
    is($rc, 0, 'a second add exits 0');
    like($out, qr/^Label gpu=a100 is already set on host 525400000003$/m, 'and says it was there');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $gc);
    is($rc, 0, 'labels <mac> exits 0');
    is($out, "Host 525400000003: gpu=a100 (set), zone=2 (set)\n", 'the host\'s labels, each marked');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga);
    is($out, "Host 525400000001: $G (audit, set)\n", 'an audit label the operator also set: both marks');
    $reg->host_unset($ga, 'labels');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga);
    is($out, "Host 525400000001: $G (audit)\n", 'an audit label: audit');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $gb, '--json');
    my $j = decode_json($out);
    is_deeply([ @$j{qw(mac audit operator labels)} ], [ '525400000002', [], ['nvme'], ['nvme'] ], 'labels --json');
    ($rc, $out) = run_cli('hps-onboard', 'labels');
    is($rc, 0, 'labels with no MAC exits 0');
    like($out, qr/^525400000001 +node-a +\Q$G\E \(audit\)$/m, 'every host: the first');
    like($out, qr/^525400000002 +- +nvme \(set\)$/m, 'and the second');
    ($rc, $out) = run_cli('hps-onboard', 'labels', '--json');
    is(scalar(@{ decode_json($out) }), 3, 'labels --json: every host');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $ga, $G);
    is($rc, 3, 'label-remove of an audit label: refused (3)');
    like($out, qr/comes from the audit of host 525400000001 and cannot be removed here/, 'and says why');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $gc, 'zone=2');
    is($rc, 0, 'label-remove of an operator label exits 0');
    like($out, qr/^Removed label zone=2 from host 525400000003$/m, 'and says what it did');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', $gc, 'zone=2');
    is($rc, 0, 'again: not an error');
    like($out, qr/not set by the operator/, 'and says so');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'No');
    is($rc, 2, 'a label that is not valid: usage (2)');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', '52:54:00:99:99:99', 'gpu');
    is($rc, 4, 'an unknown host: not found (4)');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc);
    is($rc, 2, 'label-add without a label: usage');
    $reg->host_set($gb, 'HOSTNAME', 'tch-001');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', 'tch-001', 'zone=7');
    is($rc, 0, 'label-add by host name exits 0') or diag $out;
    like($out, qr/^Added label zone=7 to host 525400000002$/m, 'and names the host it found');
    ($rc, $out) = run_cli('hps-onboard', 'labels', 'tch-001');
    is($out, "Host 525400000002: nvme (set), zone=7 (set)\n", 'labels by host name');
    ($rc, $out) = run_cli('hps-onboard', 'label-remove', 'tch-001', 'zone=7');
    is($rc, 0, 'label-remove by host name exits 0');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', 'tch-999', 'zone=7');
    is($rc, 4, 'an unknown host name: not found (4)');
    like($out, qr/tch-999/, 'and the message names it');
    $reg->host_set($gc, 'HOSTNAME', 'tch-001.other');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', 'tch-001', 'zone=7');
    is($rc, 3, 'a name two hosts carry: refused (3)');
    like($out, qr/tch-001.*more than one host/, 'and says so');
    $reg->host_unset($gc, 'HOSTNAME');
    $reg->host_unset($gb, 'HOSTNAME');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu', 'nvme');
    is($rc, 2, 'label-add with two labels: usage');
    ($rc, $out) = run_cli('hps-onboard', 'label-add', $gc, 'gpu', '--dry-run');
    is($rc, 2, 'an option the verb does not take is refused');
    ($rc, $out) = run_cli('hps-onboard', 'labels', $ga, $gb);
    is($rc, 2, 'labels with two MACs: usage');
    ($rc, $out) = run_cli('hps-onboard', 'show', $ga);
    like($out, qr/^Labels: \Q$G\E \(audit\)$/m, 'show lists the labels');
    unlike($out, qr/^\s+labels(?:_audit)?:/m, 'and does not dump the keys as identity');
    ($rc, $out) = run_cli('hps-onboard', 'show', $gb, '--json');
    is_deeply(decode_json($out)->{labels}, { audit => [], operator => ['nvme'] }, 'show --json carries both sets');
}

#--- the audit path: bin/hps-audit-labels
{
    $reg->host_set($gb, 'audit', { schema => 'hps-audit/1', pci => $NVIDIA . $ILO });
    $reg->host_set($gb, 'labels_audit', ['gpu']);    # a host audited before 2026-12-01 holds the bare gpu
    my ($rc, $out) = run_cli('hps-audit-labels', $gb);
    is($rc, 0, 'hps-audit-labels exits 0');
    is($out, "$G\n", 'and prints the labels');
    is_deeply($reg->host_get_json($gb, 'labels_audit'), [$G], 'the audit key is written: the old bare gpu is rewritten to the model');
    is_deeply($reg->host_get_json($gb, 'labels'), ['nvme'], 'the operator\'s set is not touched');
    ($rc, $out) = run_cli('hps-audit-labels', '52:54:00:99:99:99');
    is($rc, 4, 'an unknown host: not found');
    ($rc, $out) = run_cli('hps-audit-labels');
    is($rc, 2, 'no MAC: usage');
    ($rc, $out) = run_cli('hps-audit-labels', 'zz');
    is($rc, 2, 'a bad MAC: usage');
    ok(!-e "$Bin/../ips-admin/hps-audit-labels", 'it is not an ips-admin script: the operator API cannot run it');
    my $list = do { local (@ARGV, $/) = ("$Bin/../lib/functions.d/ips-admin-functions.sh"); <> };
    unlike($list, qr/hps-audit-labels/, 'and is in no ips-admin list');
}

done_testing;
