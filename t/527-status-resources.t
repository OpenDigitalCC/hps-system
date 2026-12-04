#!/usr/bin/env perl
# IPS-50: `status` shows both figures (what the machine has now and its maximum), what the balloon reports, and the CPUs, for the operator and
# the tenant (no host), in the text and --json; a live-changed figure is not drift; a lower the guest answered in part shows the balloon above
# the figure asked; a machine with no headroom shows nothing new; an edit part way is said.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use EditFixture;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $js = JSON::PP->new->canonical;
sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
sub machine {
    my %o = @_;
    my ($f, $wl, $sim) = EditFixture::setup();
    my $d = TenantFixture::tdef('web', mem => 1024, vcpus => 1);
    @{ $d->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4) unless $o{plain};
    $wl->define('web', HPS::Workload::Tenant::prepare($wl, 'acme', 'web', $js->encode($d)), as_tenant => 'acme');
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    return ($f, $wl, $sim);
}
sub edit { my ($wl, $set) = @_; return EditFixture::edit($wl, 'web', sub { $set->($_[0]{vms}[0]) }) }
sub text { my ($st) = @_; return $st }

# a machine with headroom, as defined
{
    my ($f, $wl) = machine();
    my $st = $wl->run('status', 'web');
    is_deeply($st->{vms}[0]{resources}, { memory_mib => 1024, memory_max_mib => 4096, balloon_mib => 1024, balloon_state => 'settled', vcpus => 1, vcpus_max => 4 }, 'both figures, the balloon and the CPUs');
    is($st->{vms}[0]{drift}, undef, 'no drift');
    edit($wl, sub { $_[0]{memory_mib} = 3072; $_[0]{vcpus} = 3 });
    $st = $wl->run('status', 'web');
    is_deeply($st->{vms}[0]{resources}, { memory_mib => 3072, memory_max_mib => 4096, balloon_mib => 3072, balloon_state => 'settled', vcpus => 3, vcpus_max => 4 }, 'after a live change: the figures now');
    is($st->{vms}[0]{drift}, undef, 'a live-changed figure is not drift');
    ok(!exists $st->{vms}[0]{waits_for_next_start}, 'and nothing waits for the next start');
}

# a lower the guest answered in part
{
    my ($f, $wl, $sim) = machine();
    edit($wl, sub { $_[0]{memory_mib} = 3072 });
    $sim->{res_gives_back} = 2500;
    edit($wl, sub { $_[0]{memory_mib} = 1024 });
    my $st = $wl->run('status', 'web');
    is($st->{vms}[0]{resources}{memory_mib}, 1024, 'the figure asked');
    is($st->{vms}[0]{resources}{balloon_mib}, 2500, 'and what the balloon is at: the guest gave back only part');
    is($st->{vms}[0]{resources}{balloon_state}, 'partial', 'and it is said partial');
    is($st->{vms}[0]{drift}, undef, 'not drift');
}

# a machine with no headroom shows nothing new
{
    my ($f, $wl) = machine(plain => 1);
    my $st = $wl->run('status', 'web');
    ok(!exists $st->{vms}[0]{resources}, 'a machine with no maximum above its figure: no resources entry');
}

# the simulated node: just after a start the balloon sits at the maximum and the node's own memory figure with it; the figure is the definition's
{
    my ($f, $wl, $sim) = machine();
    my ($inf) = values %{ $sim->{info} };
    @$inf{qw(mem balloon)} = (4096, 4096);
    my $st = $wl->run('status', 'web');
    is_deeply($st->{vms}[0]{resources}, { memory_mib => 1024, memory_max_mib => 4096, balloon_mib => 4096, balloon_state => 'settling', vcpus => 1, vcpus_max => 4 }, 'just after a start: the figure 1024, the balloon at 4096, said as settling');
    ok(!exists $st->{vms}[0]{waits_for_next_start} && !exists $st->{vms}[0]{drift}, 'and no drift line');
    @$inf{qw(mem balloon)} = (3347, 3281);
    $st = $wl->run('status', 'web');
    is($st->{vms}[0]{resources}{balloon_mib}, 3281, 'on its way down');
    is($st->{vms}[0]{resources}{memory_mib}, 1024, 'the figure still the definition\'s');
    @$inf{qw(mem balloon)} = (1024, 1024);
    $st = $wl->run('status', 'web');
    is($st->{vms}[0]{resources}{balloon_state}, 'settled', 'settled: the state says so');
}

# a lower the guest answered in part, the node's figure following the balloon: the record says what was asked
{
    my ($f, $wl, $sim) = machine();
    edit($wl, sub { $_[0]{memory_mib} = 3072 });
    $sim->{res_gives_back} = 2500;
    edit($wl, sub { $_[0]{memory_mib} = 1024 });
    my ($inf) = values %{ $sim->{info} };
    $inf->{mem} = 2500;
    my $st = $wl->run('status', 'web');
    is($st->{vms}[0]{resources}{balloon_state}, 'partial', 'the record says a lower was requested: partial, not settling');
    is($st->{vms}[0]{resources}{memory_mib}, 1024, 'the figure asked');
    ok(!exists $st->{vms}[0]{waits_for_next_start}, 'not drift');
}

# a node that gives no RES line (an older node image): the definition's figures, no balloon
{
    my ($f, $wl, $sim) = machine();
    delete $sim->{info};
    my $st = $wl->run('status', 'web');
    is_deeply($st->{vms}[0]{resources}, { memory_mib => 1024, memory_max_mib => 4096, balloon_state => 'settled', vcpus => 1, vcpus_max => 4 }, 'an older node: the definition\'s figures, no balloon');
}

# an edit part way
{
    my ($f, $wl, $sim) = machine();
    $sim->{res_cpu_stuck} = 1;
    err_of(sub { edit($wl, sub { $_[0]{vcpus} = 3 }) });
    my $st = $wl->run('status', 'web');
    ok($st->{vms}[0]{resources_pending}, 'status says the resources edit is part way');
}

# the tenant's answer, with no host
{
    my ($f, $wl, $tmp, $env) = TenantFixture::setup();
    local @ENV{ keys %$env } = values %$env;
    TenantFixture::alloc($f, 'acme', mem_mib => 8192, vcpus => 8, disk_gib => 100, workloads => 5, nets => ['mgmt'], host => 'sch-001');
    my $def = TenantFixture::tdef('web', mem => 1024, vcpus => 1);
    @{ $def->{vms}[0] }{qw(memory_max_mib vcpus_max)} = (4096, 4);
    my ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'define', 'web' ], stdin => $js->encode($def));
    is($rc, 0, 'defined') or diag $err;
    $wl->run('create', 'web');
    $wl->run('start', 'web');
    local $ENV{FAKE_RES_LINE} = 'RES web-vm memory-max=4096 memory-now=1024 balloon=1024 vcpus-max=4 vcpus-now=1';
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web' ]);
    is($rc, 0, 'tenant status') or diag $err;
    like($out, qr/^    memory 1024 MiB of 4096 MiB, balloon at 1024 MiB, vcpus 1 of 4 \(of which the guest has online: not known to HPS\)$/m, 'the text shows both figures, the balloon and the CPUs') or diag $out;
    unlike($out . $err, qr/\bca\b|sch-00/, 'with no host');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web', '--json' ]);
    my $j = decode_json($out);
    is_deeply($j->{vms}[0]{resources}, { memory_mib => 1024, memory_max_mib => 4096, balloon_mib => 1024, balloon_state => 'settled', vcpus => 1, vcpus_max => 4 }, '--json: the same');
    local $ENV{FAKE_RES_LINE} = 'RES web-vm memory-max=4096 memory-now=1024 balloon=2500 vcpus-max=4 vcpus-now=1';
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web' ]);
    like($out, qr/balloon at 2500 MiB \(the figure asked is 1024: the guest has not given it all back\)/, 'a lower answered in part is said') or diag $out;
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-workload', [ 'status', 'web' ]);
    like($out, qr/^    memory 1024 MiB of 4096 MiB, balloon at 2500 MiB \(the figure asked is 1024: the guest has not given it all back\), vcpus 1 of 4 \(of which the guest has online: not known to HPS\)$/m, 'the operator text says the same') or diag $out . $err;
    # a balloon that has not settled since the start: the node's memory figure follows the balloon (4096 until the guest's driver loads, then falling)
    local $ENV{FAKE_RES_LINE} = 'RES web-vm memory-max=4096 memory-now=3347 balloon=3281 vcpus-max=4 vcpus-now=1';
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web' ]);
    like($out, qr/^    memory 1024 MiB of 4096 MiB, balloon at 3281 MiB \(settling to 1024 MiB since start\), vcpus 1 of 4 /m, 'the tenant text: settling since start') or diag $out;
    unlike($out, qr/waits for next start|not given it all back/, 'no drift line and no "given back" claim') or diag $out;
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-tenant', [ 'acme', 'status', 'web', '--json' ]);
    $j = decode_json($out);
    is($j->{vms}[0]{resources}{balloon_state}, 'settling', '--json: balloon_state settling');
    is($j->{vms}[0]{resources}{memory_mib}, 1024, '--json: the figure is the definition\'s, not the balloon\'s');
    ok(!exists $j->{vms}[0]{waits_for_next_start}, '--json: nothing waits for a next start');
    ($rc, $out, $err) = TenantFixture::run_cli($tmp, 'hps-workload', [ 'status', 'web' ]);
    like($out, qr/^    memory 1024 MiB of 4096 MiB, balloon at 3281 MiB \(settling to 1024 MiB since start\)/m, 'the operator text says the same') or diag $out;
    unlike($out, qr/waits for next start/, 'the operator sees no drift line') or diag $out;
}

# at its maximum, the balloon behind the figure is still said
{
    my ($f, $wl, $sim) = machine();
    edit($wl, sub { $_[0]{memory_mib} = 4096; $_[0]{vcpus} = 4 });
    my ($inf) = values %{ $sim->{info} };
    $inf->{balloon} = 3900;
    my $st = $wl->run('status', 'web');
    is($st->{vms}[0]{resources}{balloon_mib}, 3900, 'a machine at its maximum whose balloon is not at the figure: shown');
    delete $inf->{balloon};
    $st = $wl->run('status', 'web');
    ok(!exists $st->{vms}[0]{resources}, 'and at its maximum with the balloon at the figure: nothing to say');
}

done_testing;
