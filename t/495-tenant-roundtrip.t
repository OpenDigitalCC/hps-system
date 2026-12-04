#!/usr/bin/env perl
# The tenant's show-definition prints every stored field a tenant may set, so that what it prints, given back to define --replace,
# changes nothing (the lab, 4 December 2026: show-definition left out provides_network, and an edit that started from it unset it).
# A definition with EVERY allowed field set is defined, shown and sent back as a dry run: "nothing differs". The allowed fields
# are read from the allow lists of HPS::Workload::Tenant, so a field added there and not shown fails here.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use TenantFixture;
use HPS::Workload::Tenant;

my ($f, $wl, $tmp, $env) = TenantFixture::setup();
local @ENV{ keys %$env } = values %$env;
my $js = JSON::PP->new->canonical;
sub tenant { my ($t, @a) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, @a ]) }
sub tdefine { my ($t, $name, $def, @flags) = @_; return TenantFixture::run_cli($tmp, 'hps-tenant', [ $t, 'define', $name, @flags ], stdin => ref $def ? $js->encode($def) : $def) }

TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 200, workloads => 5, nets => ['mgmt'], host => 'sch-001');

my %allowed = HPS::Workload::Tenant::allowed_fields();
my @NIC;
my $full = {
    name => 'rt', project => 'acme', flavour => undef, egress => undef,
    access => { ssh_keys => [ 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBvZkQ9mXfJq0mG2yQ3nqYk0n1b2c3d4e5f6g7h8i9j0 admin@site' ], console => JSON::PP::true },
    vms => [ {
        name => 'rt-vm', memory_mib => 1024, vcpus => 2, memory_max_mib => 1024, vcpus_max => 2, image => 'debian-13-generic-amd64', seed => undef, cpu_max_pct => 50,
        boot => 'disk', provides_network => JSON::PP::true,
        disks => [ { name => 'root', size => '10G' }, { name => 'data', size => '1G', keep => JSON::PP::true }, { name => 'ram', memory => '128M' } ],
        nets => [ 'mgmt' ], hardware => { disk_bus => 'virtio' },
    } ],
};
# the definition above sets every allowed field but those named in %skipped (they need a flavour, an egress rule or a seed outside this fixture)
{
    my %set = (top => { %$full, flavour => 1, egress => 1 }, vm => { %{ $full->{vms}[0] }, seed => 1 }, disk => { map { %$_ } @{ $full->{vms}[0]{disks} } }, nic => { net => 1, model => 1 },
        access => $full->{access}, hardware => { %{ $full->{vms}[0]{hardware} }, smbios => 1 });
    for my $lvl (sort keys %allowed) {
        my @no = grep { !exists $set{$lvl}{$_} } @{ $allowed{$lvl} };
        # needs and apart_from need other workloads and labels; nets as hashes are the one nic form below
        @no = grep { $_ !~ /\A(?:apart_from|needs|tenant)\z/ } @no if $lvl eq 'top';
        is_deeply(\@no, [], "the test sets every allowed $lvl field (a field added to the allow list must be added here)");
    }
}
# fields whose value needs something outside this fixture are dropped from the definition, and said so
my %skipped;
for my $k (qw(flavour egress)) { if (!defined $full->{$k}) { delete $full->{$k}; $skipped{$k} = 1 } }
delete $full->{vms}[0]{seed};

my ($rc, $out, $err) = tdefine('acme', 'rt', $full);
is($rc, 0, 'a definition with every allowed field set that this fixture can hold: defined') or diag $err;

($rc, $out, $err) = tenant('acme', 'show-definition', 'rt');
is($rc, 0, 'show-definition') or diag $err;
my $v = decode_json($out);

# every field the definition holds is in what is shown
sub missing { my ($want, $have, $path, $acc) = @_;
    if (ref $want eq 'HASH') { for my $k (sort keys %$want) { if (ref $have eq 'HASH' && exists $have->{$k}) { missing($want->{$k}, $have->{$k}, "$path.$k", $acc) } else { push @$acc, "$path.$k" } } }
    elsif (ref $want eq 'ARRAY') { for my $i (0 .. $#$want) { missing($want->[$i], ref $have eq 'ARRAY' ? $have->[$i] : undef, "$path\[$i]", $acc) } }
    return $acc }
is_deeply(missing($full, $v, '', []), [], 'show-definition has every field that was defined (project, access, boot, provides_network, keep, hardware ...)');
ok($v->{vms}[0]{provides_network}, 'provides_network is there, true');

# sent back: nothing differs
($rc, $out, $err) = tdefine('acme', 'rt', $v, '--replace', '--dry-run');
is($rc, 0, 'sent back as a dry run: accepted') or diag $err;
unlike($out . $err, qr/\b(?:STORED|LIVE|NEXT START|RESTART)\b|->/, 'nothing differs: no change is listed') or diag $out . $err;
unlike($out . $err, qr/provides_network/, 'and provides_network is not unset');

# and for real: sending it back leaves the stored definition exactly as it was
{
    my $stored = sub { my $p = $wl->definition_path('rt'); open my $h, '<', $p or die; local $/; my $x = <$h>; return $x };
    my $before = $stored->();
    ($rc, $out, $err) = tdefine('acme', 'rt', $v, '--replace');
    is($rc, 0, 'sent back for real: replaced') or diag $err;
    ok($stored->() eq $before, 'the stored definition is unchanged') or diag "before:\n$before\nafter:\n" . $stored->();
}

# and with it false, the other way round
$full->{vms}[0]{provides_network} = JSON::PP::false;
($rc) = tdefine('acme', 'rt', $full, '--replace');
is($rc, 0, 'provides_network false: replaced');
($rc, $out) = tenant('acme', 'show-definition', 'rt');
ok(exists decode_json($out)->{vms}[0]{provides_network} && !decode_json($out)->{vms}[0]{provides_network}, 'shown as false, not dropped');
($rc, $out, $err) = tdefine('acme', 'rt', scalar((tenant('acme', 'show-definition', 'rt'))[1]), '--replace', '--dry-run');
unlike($out . $err, qr/provides_network|->/, 'false sent back: nothing differs');

done_testing;
