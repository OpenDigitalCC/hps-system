#!/usr/bin/env perl
# Rebuild L9: a disk held in the memory of the compute host ("memory": "8G"; docs/WORKLOADS.md "A disk held in memory").
# The definition (every rule in both directions, the size bounds exactly), the one function every memory budget goes through
# (HPS::Capacity::vm_memory_mib) and each budget it feeds: the stored definitions' summary, the allocation of a tenant, the room
# check of a define, the capacity report, placement, move's room check, the COMMITTED line; what create, start, stop, destroy,
# status, grow-disk and suspend do and do not do for such a disk; the tenant's allow list and view; drain.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;
use HPS::Workload;
use HPS::Workload::Move;
use HPS::Workload::Drain;
use HPS::Workload::Tenant;
use HPS::Workload::List;
use HPS::Capacity;

$SIG{__DIE__} = sub { return if $^S; die ref $_[0] && $_[0]->can('message') ? $_[0]->message . "\n" : $_[0] };
my $layout = StorageFixture::layout();
sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub msg { my ($e) = @_; return !defined $e ? '' : ref $e ? $e->message : "$e" }
sub kind { my ($e) = @_; return ref $e ? $e->kind : 'plain' }

# a network-boot machine with memory disks only (the storage host of a short-lived nested test cluster)
sub md_def {
    my (%o) = @_;
    return { name => $o{name} // 'nest', project => 'lab',
        vms => [ { name => $o{vm} // 'sch-n', memory_mib => $o{mem} // 4096, vcpus => 2, boot => 'network', nets => ['mgmt'], compute_host => $o{host} // 'ca',
            disks => [ { name => 'scratch', memory => $o{memory} // '8G', %{ $o{disk} // {} } } ] } ] };
}
sub refuses {
    my ($mut, $re, $label) = @_;
    my $d = md_def();
    $mut->($d);
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(defined $e && ref $e, "$label: refused") or return;
    is($e->kind, 'refused', "$label: kind refused");
    like($e->message, $re, "$label: reason named");
    return;
}

#=== the definition: accepted
{
    my $ok = HPS::Workload::validate(md_def(), layout => $layout);
    is_deeply($ok->{vms}[0]{disks}[0], { name => 'scratch', memory => '8G', legs => [] }, 'a memory disk is {name, memory} with no legs and no size');
    is($ok->{vms}[0]{provides_storage}, 1, 'a network-boot machine with a memory disk is a storage provider (the nested storage host): it starts first');
    is($ok->{vms}[0]{compute}, 'ca', 'its compute host is the compute_host');
    for my $good ('64M', '65536M', '64G', '512M', '8G', '1G') {
        my $e = err_of(sub { HPS::Workload::validate(md_def(memory => $good), layout => $layout) });
        ok(!$e, "memory '$good' is accepted") or diag msg($e);
    }
    $ok = HPS::Workload::validate(md_def(disk => { mbps_max => 40, iops_max => 3000 }), layout => $layout);
    is($ok->{vms}[0]{disks}[0]{mbps_max}, 40, 'an explicit mbps_max is kept (QEMU throttling applies to any disk)');
    is($ok->{vms}[0]{disks}[0]{iops_max}, 3000, 'an explicit iops_max is kept');
}

#=== the definition: refused
refuses(sub { $_[0]{vms}[0]{disks}[0]{size} = '20G' }, qr/memory excludes size/, 'memory with a size');
refuses(sub { $_[0]{vms}[0]{disks}[0]{legs} = [ { host => 'sch-001', pool => 'lab' } ] }, qr/memory excludes legs/, 'memory with legs');
refuses(sub { $_[0]{vms}[0]{disks}[0]{host_disk} = 'ata-X' }, qr/memory excludes host_disk/, 'memory with host_disk');
refuses(sub { $_[0]{vms}[0]{disks}[0]{mbps_max_derived} = 'x' }, qr/memory excludes mbps_max_derived/, 'memory with a derived limit');
refuses(sub { $_[0]{vms}[0]{disks}[0]{image} = 'x' }, qr/unknown field 'image'/, 'memory with an image (not a key of a disk at all)');
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = '63M' }, qr/memory must be at least 64 MiB/, '63M, one under the least');
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = '65537M' }, qr/memory must be at most 64G/, '65537M, one over the cap');
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = '65G' }, qr/memory must be at most 64G/, '65G');
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = '1T' }, qr/memory must be at most 64G/, '1T');
for my $bad ('8', '8g', '1.5G', '0G', '08G', '-8G', '', '8 G', "8G\n", '8GB', 'G') {
    my $shown = $bad =~ s/\n/\\n/gr;
    refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = $bad }, qr/memory must match/, "memory '$shown'");
}
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = ['8G'] }, qr/memory must match/, 'memory a list');
refuses(sub { $_[0]{vms}[0]{disks}[0]{memory} = undef }, qr/memory must match/, 'memory null');
refuses(sub { $_[0]{vms}[0]{disks}[0]{mbps_max} = 0 }, qr/mbps_max must be a whole number/, 'a limit out of range is refused as for any disk');
refuses(sub { $_[0]{vms}[0]{mem_hard_limit_mib} = 4096 + 128 }, qr/mem_hard_limit_mib must be at least memory_mib \+ the memory disks \(8192 MiB\) \+ 128/, 'the hard limit counts the memory disk');
{
    my $d = md_def();
    $d->{vms}[0]{mem_hard_limit_mib} = 4096 + 8192 + 128;
    ok(!err_of(sub { HPS::Workload::validate($d, layout => $layout) }), 'the hard limit exactly at memory + disks + 128 is accepted');
    $d = md_def(memory => '8G');
    delete $d->{vms}[0]{disks};
    $d->{vms}[0]{mem_hard_limit_mib} = 4096 + 127;
    like(msg(err_of(sub { HPS::Workload::validate($d, layout => $layout) })), qr/mem_hard_limit_mib must be at least memory_mib \+ 128 \(QEMU/, 'with no memory disk the old message and rule stand');
}
{
    # the first disk of a disk-boot machine gets the image: never a memory disk; a later one is fine; a network-boot one may be all memory
    my $d = md_def();
    delete $d->{vms}[0]{boot};
    $d->{vms}[0]{image} = 'debian-13-generic-amd64';
    like(msg(err_of(sub { HPS::Workload::validate($d, layout => $layout) })), qr/first disk of a VM that boots from its disk gets the image, so it cannot be a disk held in memory/, 'a disk-boot machine whose first disk is a memory disk is refused');
    unshift @{ $d->{vms}[0]{disks} }, { name => 'root', size => '10G', legs => [ { host => 'ca', pool => 'lab' } ] };
    my $e = err_of(sub { HPS::Workload::validate($d, layout => $layout) });
    ok(!$e, 'with a root disk first, a memory disk second is accepted') or diag msg($e);
    my $n = md_def();
    push @{ $n->{vms}[0]{disks} }, { name => 'scratch2', memory => '1G' };
    ok(!err_of(sub { HPS::Workload::validate($n, layout => $layout) }), 'a network-boot machine may have memory disks only, several');
}

#=== the one function, and the summary every stored-definition budget reads
{
    my $vm = { memory_mib => 4096, disks => [ { name => 'a', memory => '8G' }, { name => 'r', size => '10G', legs => [] }, { name => 'b', memory => '512M' } ] };
    is(HPS::Capacity::vm_memory_mib($vm), 4096 + 8192 + 512, 'vm_memory_mib: memory plus the sum of the memory disks');
    is(HPS::Capacity::memdisk_total($vm), 8192 + 512, 'memdisk_total: the disks alone');
    is(HPS::Capacity::vm_memory_mib({ memory_mib => 1024 }), 1024, 'no disks key: the memory alone');
    is(HPS::Capacity::vm_memory_mib({ memory_mib => 1024, disks => [ { name => 'r', size => '10G' } ] }), 1024, 'no memory disk: the memory alone');
    my $e = err_of(sub { HPS::Capacity::vm_memory_mib({ memory_mib => 1024, disks => [ { name => 'a', memory => 'lots' } ] }) });
    is(kind($e), 'refused', 'a memory size that is not a size is a refusal, never a zero');
    my $sum = HPS::Capacity::summarise('nest', md_def());
    is($sum->{mem_mib}, 4096 + 8192, 'summary: the workload counts memory plus the disk');
    is($sum->{vms}[0]{mem_mib}, 12288, 'summary: so does the VM, which every host figure reads');
    is($sum->{vms}[0]{memdisk_mib}, 8192, 'summary: the disk part is named');
    is($sum->{disk_mib}, 0, 'summary: it counts for nothing in the disk figure');
    is_deeply($sum->{legs}, [], 'summary: and no leg of any pool');
    my $d = md_def();
    $d->{vms}[0]{disks}[0]{memory} = 'junk';
    like(msg(err_of(sub { HPS::Capacity::summarise('nest', $d) })), qr/a memory disk has no size like 8G/, 'summary: a memory disk that cannot be counted refuses the count');
}

#=== the room check of a define: memory plus disk against the host's guest memory (limit 10000 MiB), exactly and one over
{
    my ($f, $wl) = MoveFixture::setup();
    my $at = sub { my ($mem, $memory, $name) = @_; return md_def(name => $name // 'nest', mem => $mem, memory => $memory) };
    my $e = err_of(sub { $wl->define('nest', MoveFixture::js($at->(2000, '8001M'))) });
    is(kind($e), 'refused', 'room: 2000 + 8001 is one MiB over 10000: refused');
    like(msg($e), qr/compute host ca: memory 0 MiB committed and 10001 MiB requested exceed the 10000 MiB it gives guests/, 'room: the text counts the disk');
    ok(!-e $wl->definition_path('nest'), 'room: nothing was written');
    ok(!err_of(sub { $wl->define('nest', MoveFixture::js($at->(2000, '8000M'))) }), 'room: 2000 + 8000 is exactly 10000: accepted');
    # the stored one counts as committed for the next
    $e = err_of(sub { $wl->define('next', MoveFixture::js(md_def(name => 'next', vm => 'sch-m', mem => 256, memory => '64M', host => 'ca'))) });
    like(msg($e), qr/memory 10000 MiB committed and 320 MiB requested/, 'room: what is stored counts memory and disk together');
    ok(!err_of(sub { $wl->define('next', MoveFixture::js(md_def(name => 'next', vm => 'sch-m', mem => 256, memory => '64M', host => 'cb'))) }), 'room: another host has its own room');
    # a plain machine of the same memory but no memory disk is not held to the disk figure
    my $plain = md_def(name => 'plain', vm => 'sch-p', mem => 9000, host => 'cc');
    delete $plain->{vms}[0]{disks};
    ok(!err_of(sub { $wl->define('plain', MoveFixture::js($plain)) }), 'room: a machine with no memory disk counts its memory alone');
    # the capacity report
    my $rep = HPS::Capacity::report($wl);
    my %h = map { $_->{host} => $_ } @{ $rep->{hosts} };
    is($h{ca}{mem_mib}{committed}, 10000, 'report: the host row commits memory plus disk');
    is($h{ca}{mem_mib}{remaining}, 0, 'report: remaining is the limit less both');
    is($h{cc}{mem_mib}{committed}, 9000, 'report: a machine with no memory disk commits its memory');
    is($rep->{total}{mem_mib}{committed}, 10000 + 320 + 9000, 'report: the total counts them');
    is_deeply($rep->{pools}, [], 'report: a memory disk is no pool commitment');
    like(HPS::Capacity::render($rep), qr/^  ca\s+1\s+10000\s+10000\s+0\s/m, 'report text: the committed figure is memory plus disk');
}

#=== the tenant's allocation: memory counts the disk, disk does not
sub tmem {
    my ($wl, $name, %o) = @_;
    my $def = { name => $name, vms => [ { name => "$name-vm", memory_mib => $o{mem} // 1024, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'],
        disks => [ { name => 'root', size => '10G' }, { name => 'scratch', memory => $o{memory} // '2G' } ] } ] };
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', $name, MoveFixture::js($def));
    return $wl->define($name, $text, as_tenant => 'acme');
}
{
    my ($f, $wl) = MoveFixture::setup(hosts => ['ca']);
    TenantFixture::alloc($f, 'acme', hosts => ['ca'], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 4096 + 8192, vcpus => 16, disk_gib => 500, workloads => 20);
    local $MoveFixture::LIMIT{ca} = 100000;
    my $e = err_of(sub { tmem($wl, 't1', mem => 4096, memory => '8193M') });
    is(kind($e), 'refused', 'tenant: 4096 + 8193 is one MiB over the allocation of 12288: refused');
    like(msg($e), qr/tenant acme: memory would exceed the allocation: limit 12288 MiB, in use 0 MiB, requested 12289 MiB; 12288 MiB remain/, 'tenant: the text counts the disk');
    ok(!-e $wl->definition_path('t1'), 'tenant: nothing was written');
    ok(!err_of(sub { tmem($wl, 't1', mem => 4096, memory => '8G') }), 'tenant: exactly at the allocation: accepted') or diag msg($@);
    my $def = MoveFixture::def_of($wl, 't1');
    is_deeply($def->{vms}[0]{disks}[1], { name => 'scratch', memory => '8G' }, 'tenant: the stored disk is {name, memory}: HPS gave it no legs');
    ok(exists $def->{vms}[0]{disks}[0]{legs}, 'tenant: the root disk still got its legs');
    $e = err_of(sub { tmem($wl, 't2', mem => 256, memory => '64M') });
    like(msg($e), qr/memory would exceed the allocation: limit 12288 MiB, in use 12288 MiB, requested 320 MiB; 0 MiB remain/, 'tenant: the use is memory plus disk');
    my $u = HPS::Capacity::usage(HPS::Capacity::definitions($wl), 'acme');
    is($u->{mem_mib}, 12288, 'usage: memory plus the memory disk');
    is($u->{disk_mib}, 20 * 1024, 'usage: the disk figure is the root disk only (10G, two legs), the memory disk is not in it');
    # set --tenant of an operator's workload with a memory disk is held the same way
    my $op = md_def(name => 'op', vm => 'op-vm', host => 'ca', mem => 256, memory => '64M');
    $wl->define('op', MoveFixture::js($op));
    $e = err_of(sub { $wl->set_tenant('op', 'acme') });
    like(msg($e), qr/memory would exceed the allocation: limit 12288 MiB, in use 12288 MiB, requested 320 MiB; 0 MiB remain/, 'set --tenant: held by memory plus disk');
}
{
    # the allocation of exactly the machine and a disk only for the disk: a tenant that may use the disk's memory
    my ($f, $wl) = MoveFixture::setup(hosts => ['ca']);
    TenantFixture::alloc($f, 'acme', hosts => ['ca'], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 20000, vcpus => 16, disk_gib => 20, workloads => 20);
    local $MoveFixture::LIMIT{ca} = 100000;
    ok(!err_of(sub { tmem($wl, 't1', mem => 1024, memory => '16G') }), 'tenant: a 16G memory disk uses no disk allocation (disk 20 GiB holds the root disk, two legs)') or diag msg($@);
}

#=== placement of a tenant's machine counts the disk
{
    my ($f, $wl) = MoveFixture::setup(hosts => [ 'ca', 'cb' ]);
    @MoveFixture::LIMIT{qw(ca cb)} = (10000, 10000);
    my $e = err_of(sub { tmem($wl, 'p1', mem => 2048, memory => '8G') });
    is(kind($e), 'refused', 'placement: 2048 + 8192 fits no host of 10000: refused');
    ok(!-e $wl->definition_path('p1'), 'placement: nothing was written');
    ok(!err_of(sub { tmem($wl, 'p1', mem => 1808, memory => '8G') }), 'placement: 1808 + 8192 = 10000 fits') or diag msg($@);
    $e = err_of(sub { tmem($wl, 'p2', mem => 1808, memory => '8G') });
    ok(!$e, 'placement: the second goes to the other host') or diag msg($e);
    is_deeply([ sort map { MoveFixture::def_of($wl, $_)->{vms}[0]{compute_host} } qw(p1 p2) ], [ 'ca', 'cb' ], 'placement: one on each, the disk counted in the free memory of the first');
}

#=== the tenant's allow list and view
{
    my ($f, $wl) = MoveFixture::setup();
    my $t = TenantFixture::tdef('tw');
    push @{ $t->{vms}[0]{disks} }, { name => 'scratch', memory => '2G' };
    my $text = HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t));
    my $raw = decode_json($text);
    is_deeply($raw->{vms}[0]{disks}[1], { name => 'scratch', memory => '2G' }, 'tenant define: memory is on the allow list, and the disk is left without legs');
    is_deeply(HPS::Workload::Tenant::view($raw)->{vms}[0]{disks}[1], { name => 'scratch', memory => '2G' }, 'tenant view: the disk shows as sent, with no host');
    $t->{vms}[0]{disks}[1]{legs} = [];
    like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) })), qr/legs is not available to a tenant/, 'tenant define: legs still refused on a memory disk');
    $t->{vms}[0]{disks}[1] = { name => 'scratch', memory => '2G', size => '1G' };
    like(msg(err_of(sub { $wl->define('tw', HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)), as_tenant => 'acme') })), qr/memory excludes size/, 'tenant define: memory with size refused by the definition check');
    $t->{vms}[0]{disks}[1] = { name => 'scratch', memory => '2G', host_disk => 'x' };
    like(msg(err_of(sub { HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)) })), qr/host_disk is not available to a tenant/, 'tenant define: host_disk still refused');
    pop @{ $t->{vms}[0]{disks} } while @{ $t->{vms}[0]{disks} } > 1;
    $t->{vms}[0]{disks}[1] = { name => 'scratch', memory => '1M' };
    like(msg(err_of(sub { $wl->define('tw', HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)), as_tenant => 'acme') })), qr/memory must be at least 64 MiB/, 'tenant define: under 64M refused');
    $t->{vms}[0]{disks} = [ { name => 'scratch', memory => '2G' } ];
    like(msg(err_of(sub { $wl->define('tw', HPS::Workload::Tenant::prepare($wl, 'acme', 'tw', MoveFixture::js($t)), as_tenant => 'acme') })), qr/first disk of a VM that boots from its disk/, 'tenant define: a memory disk first is refused');
}

#=== create, start, status, stop, destroy of a machine with a memory disk: HPS makes and removes nothing of it
sub fixture {
    my (%o) = @_;
    my $f = StorageFixture::setup_workload(no_def => 1, %o);
    StorageFixture::write_def($f, $o{def} // md_def(host => 'sch-001'));
    return $f;
}
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    my $plan = $wl->plan('create', 'nest');
    is_deeply([ map { $_->{script} } @$plan ], [ 'net-bridge-ensure', 'vm-define' ], 'create plan: the bridge and the define; no zvol, no export, no image, no image write, no seed, no mirror');
    is_deeply($plan->[1]{args}, [ 'sch-n', '--memory', 4096, '--vcpus', 2, '--boot', 'network', '--mem-disk', 8192, '--net', 'br-mgmt' ],
        'vm-define gets the disk as --mem-disk <MiB>, in place of --disk <device>');
    my $r = $wl->run('create', 'nest');
    ok($r->{ok}, 'create ok');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_nest');
    is_deeply($rec->{vms}{'sch-n'}{disks}{scratch}, { md => 'memory:8G', legs => [], memory => '8G' }, 'the record names the disk and its size, with no legs');
    $f->{ce}{calls} = [];
    my $s = $wl->plan('start', 'nest');
    is_deeply([ map { $_->{script} } @$s ], [ 'vm-status', 'vm-define', 'vm-status', 'vm-start' ], 'start plan: no mirror-assemble; the node script makes the store');
    $wl->run('start', 'nest');
    $f->{ce}{calls} = [];
    $wl->run('stop', 'nest');
    is_deeply([ $f->{ce}->scripts ], ['vm-stop'], 'stop: vm-stop only (it removes the store)');
    $f->{ce}{calls} = [];
    $r = $wl->run('destroy', 'nest');
    ok($r->{ok}, 'destroy ok');
    is_deeply([ $f->{ce}->scripts ], [ 'vm-stop', 'vm-undefine' ], 'destroy: vm-stop and vm-undefine only; nothing of the disk is removed by HPS');
    is(scalar(grep { grep { /memory|mem-disk/ } @{ $_->{args} } } grep { $_->{script} !~ /^vm-define$/ } $f->{ce}->calls), 0, 'no destroy call names the disk');
}
{
    # an old node image: define is replayed from the record; the recorded arguments are the ones used
    my $f = fixture();
    my $wl = $f->{wl}->();
    $wl->run('create', 'nest');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_nest');
    is_deeply([ @{ $rec->{vms}{'sch-n'}{define} }[ 5 .. 9 ] ], [ '--boot', 'network', '--mem-disk', 8192, '--net' ], 'the recorded vm-define arguments hold --mem-disk, so a re-define on another node gets it');
}
{
    # status: the node's MEMDISK line, and the verb prints it
    my $f = fixture(ce => { out => { 'vm-status' => "NIC sch-n 0 - br-mgmt 52:54:00:12:34:56 vlans=-\nMEMDISK sch-n vda 8192 present\nVM sch-n running\n" } });
    my $wl = $f->{wl}->();
    $wl->run('create', 'nest');
    my $v = $wl->run('status', 'nest')->{vms}[0];
    is($v->{state}, 'running', 'status: the state');
    is_deeply($v->{memory_disks}, [ { disk => 'scratch', memory => '8G', present => 1 } ], 'status: the disk, its size, and its store is there');
    ok(!exists $v->{memdisk_seen}, 'status: no working field left in the answer');
    $f->{ce}{out}{'vm-status'} = "MEMDISK sch-n vda 8192 absent\nVM sch-n shut off\n";
    $v = $wl->run('status', 'nest')->{vms}[0];
    is_deeply($v->{memory_disks}, [ { disk => 'scratch', memory => '8G', present => 0 } ], 'status: no store there while the machine is off');
    $f->{ce}{out}{'vm-status'} = "VM sch-n shut off\n";
    $v = $wl->run('status', 'nest')->{vms}[0];
    is_deeply($v->{memory_disks}, [ { disk => 'scratch', memory => '8G', present => undef } ], 'status: a node that did not say gives present undef, never a guess');
}
{
    # a disk-boot machine: the memory disk is the second, so its target is vdb
    my $d = md_def(host => 'sch-001');
    delete $d->{vms}[0]{boot};
    $d->{vms}[0]{image} = 'debian-13-generic-amd64';
    unshift @{ $d->{vms}[0]{disks} }, { name => 'root', size => '10G', legs => [ { host => 'sch-001', pool => 'lab' } ] };
    my $f = fixture(def => $d, ce => { out => { 'vm-status' => "MEMDISK sch-n vdb 8192 present\nVM sch-n running\n" } });
    my $wl = $f->{wl}->();
    my $plan = $wl->plan('create', 'nest');
    my @sc = map { $_->{script} } @$plan;
    is(scalar(grep { /zvol/ } @sc), 1, 'create: one zvol (the root disk), none for the memory disk');
    my @def = grep { $_->{script} eq 'vm-define' } @$plan;
    my $a = $def[0]{args};
    my ($i) = grep { $a->[$_] eq '--mem-disk' } 0 .. $#$a;
    my ($j) = grep { $a->[$_] eq '--disk' } 0 .. $#$a;
    ok(defined $i && defined $j && $j < $i, 'vm-define: the root --disk, then the --mem-disk, in the order of the disks');
    $wl->run('create', 'nest');
    my $v = $wl->run('status', 'nest')->{vms}[0];
    is_deeply($v->{memory_disks}, [ { disk => 'scratch', memory => '8G', present => 1 } ], 'status: the target vdb is the second disk');
}
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $wl->run('create', 'nest');
    my $e = err_of(sub { $wl->plan('grow-disk', 'nest', vm => 'sch-n', disk => 'scratch', size => '16G') });
    is(kind($e), 'refused', 'grow-disk of a memory disk is refused');
    like(msg($e), qr/disk 'scratch' is held in memory \(8G\).*grow-disk does not apply/, 'grow-disk says why');
    $wl->run('start', 'nest');
    $e = err_of(sub { $wl->plan('suspend', 'nest') });
    is(kind($e), 'refused', 'suspend of a machine with a memory disk is refused');
    like(msg($e), qr/VM sch-n has a disk held in memory \(scratch 8G\).*empty disk/, 'suspend says why');
}

#=== move of a stopped machine with a memory disk: nothing to carry; the room check counts the disk
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('nest', MoveFixture::js(md_def(mem => 2000, memory => '8000M')));
    $wl->run('create', 'nest');
    $wl->run('start', 'nest');
    $wl->run('stop', 'nest');
    $sim->reset;
    @MoveFixture::LIMIT{qw(cb)} = (9999);
    my $e = err_of(sub { HPS::Workload::Move::move($wl, 'nest', to => 'cb') });
    is(kind($e), 'refused', 'move: 2000 + 8000 does not fit a host of 9999');
    like(msg($e), qr/host 'cb' has no room: memory 0 MiB committed and 10000 MiB requested exceed the 9999 MiB it gives guests/, 'move: the room check counts the disk');
    is(MoveFixture::def_of($wl, 'nest')->{vms}[0]{compute_host}, 'ca', 'move: nothing changed');
    $MoveFixture::LIMIT{cb} = 10000;
    my $r = HPS::Workload::Move::move($wl, 'nest', to => 'cb');
    is($r->{moved}, 1, 'move: a stopped machine with a memory disk moves');
    is(scalar(grep { $_->{script} =~ /export|zvol|mirror/ } $sim->calls), 0, 'move: no export, zvol or mirror call: there is nothing to carry');
    is(MoveFixture::def_of($wl, 'nest')->{vms}[0]{compute_host}, 'cb', 'move: the definition names the new host');
    $wl->run('start', 'nest');
    my $rec = MoveFixture::rec_of($f, 'nest');
    is($rec->{vms}{'sch-n'}{host}, 'cb', 'move: and it starts there');
}
{
    # placement of a move chooses by the total
    my ($f, $wl, $sim) = MoveFixture::setup();
    TenantFixture::alloc($f, 'acme', hosts => [ 'ca', 'cb' ], disk_hosts => [ 'sch-001', 'sch-002' ], mem_mib => 40000, vcpus => 16, disk_gib => 500, workloads => 20);
    @MoveFixture::LIMIT{qw(ca cb)} = (10000, 9000);
    tmem($wl, 'mv', mem => 1000, memory => '7G');
    my $host = MoveFixture::def_of($wl, 'mv')->{vms}[0]{compute_host};
    is($host, 'ca', 'move placement: the first fits ca (1000 + 7168)');
    $wl->run('create', 'mv');
    $wl->run('start', 'mv');
    $wl->run('stop', 'mv');
    $MoveFixture::LIMIT{cb} = 8000;
    my $e = err_of(sub { HPS::Workload::Move::move($wl, 'mv') });
    like(msg($e), qr/cb: memory 0 MiB committed and 8168 MiB requested exceed the 8000 MiB it gives guests/, 'move placement: cb (8000) cannot hold 1000 + 7168');
    $MoveFixture::LIMIT{cb} = 8168;
    my $r = eval { HPS::Workload::Move::move($wl, 'mv') };
    ok($r && $r->{moved}, 'move placement: cb with exactly 8168 can') or diag msg($@);
}

#=== the COMMITTED line of hps-node resources counts the disks of the recorded define
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $wl->run('create', 'nest');
    my $c = HPS::Workload::List::committed($f->{reg}, 'lab', $StorageFixture::MAC);
    is($c->{mem_mib}, 4096 + 8192, 'COMMITTED: the machine plus its memory disk');
    is($c->{guests}, 1, 'COMMITTED: one guest');
    like(HPS::Workload::List::committed_line($c, "RESERVE guest_mem_max_mib=20000\n"), qr/\ACOMMITTED vcpus=2 mem_mib=12288 guests=1 free_mem_mib=7712 /, 'COMMITTED: the free figure is the limit less both');
}

#=== drain: never suspended; on a host with a pool it is stopped and moved; the plan says its disks are lost
sub drain_def {
    my (%o) = @_;
    # a machine whose root disk is two remote legs (it can follow the guest) and a memory disk, on ca (a host with a pool)
    my $legs = [ { host => 'sch-001', iqn => 'iqn.2026-11.hps.lab:sch-001:dm-dm-vm-root', managed => JSON::PP::true },
                 { host => 'sch-002', iqn => 'iqn.2026-11.hps.lab:sch-002:dm-dm-vm-root', managed => JSON::PP::true } ];
    return { name => 'dm', project => 'lab', class => $o{class} // 2, tenant => 'acme',
        vms => [ { name => 'dm-vm', memory_mib => 1024, vcpus => 1, image => 'debian-13-generic-amd64', nets => ['mgmt'], compute_host => 'ca',
            disks => [ { name => 'root', size => '10G', legs => $legs }, ($o{nomem} ? () : { name => 'scratch', memory => '2G' }) ] } ] };
}
{
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('dm', MoveFixture::js(drain_def()));
    $wl->run('create', 'dm');
    $wl->run('start', 'dm');
    my $s = HPS::Workload::Drain::survey($wl, MoveFixture::mac($f, 'ca'));
    is($s->{running}[0]{memdisk_mib}, 2048, 'drain survey: the memory disks of the guest, from its recorded define');
    is($s->{running}[0]{no_pool}, 0, 'drain survey: the host has a pool');
    my $p = HPS::Workload::Drain::plan($s->{running});
    is($p->[0]{action}, 'move', 'drain: a class 2 guest with a memory disk is stopped and moved even on a host with a pool, never suspended');
    like($p->[0]{note}, qr/has a disk held in memory, which a suspend would not save/, 'drain: the note says why');
    like($p->[0]{note}, qr/its memory disks \(2048 MiB\) are lost: nothing on them is saved, and they are empty when the machine starts again/, 'drain: the plan says its memory disks are lost');
    is($p->[0]{memdisk_mib}, 2048, 'drain: the plan row carries the figure');
    ok(!defined $p->[0]{state_file_bytes_estimate}, 'drain: no state file');
    my $r = HPS::Workload::Drain::drain($wl, 'ca', dry_run => 1);
    is($r->{outcome}, 'plan', 'drain --dry-run: a plan');
    my $text = HPS::Workload::Drain::render($r);
    like($text, qr/its memory disks \(2048 MiB\) are lost/, 'drain --dry-run: the printed plan has the line');
    like($text, qr/dm\/dm-vm\s+class 2\s+move/, 'drain --dry-run: the action is move');
    # class 4 is stopped as before, the line is still there
    $p = HPS::Workload::Drain::plan([ map { +{ %$_, class => 4 } } @{ $s->{running} } ]);
    is($p->[0]{action}, 'stop', 'drain: class 4 is stopped');
    like($p->[0]{note}, qr/never suspended; stopped cleanly.*are lost/, 'drain: class 4 says its disks are lost too');
    # a workload with a node VM: the memory-disk guest is stopped, never suspended
    my $g = sub { my (%o) = @_; return { workload => 'w', vm => 'v', class => 3, memory_mib => 512, node => undef, order => 0, no_pool => 0, memdisk_mib => 0, %o } };
    $p = HPS::Workload::Drain::plan([ $g->(vm => 'n', node => 'registered host x'), $g->(vm => 'm', memdisk_mib => 100, order => 1) ]);
    my %act = map { $_->{vm} => $_->{action} } @$p;
    is($act{m}, 'stop', 'drain: next to a node VM the memory-disk guest is stopped, never suspended');
    # a guest with no memory disk is untouched
    $p = HPS::Workload::Drain::plan([ $g->() ], no_migrate => 1);
    is($p->[0]{action}, 'suspend', 'drain: a guest with no memory disk on a host with a pool is suspended as before');
    unlike($p->[0]{note} // '', qr/memory disks/, 'drain: and says nothing of memory disks');
}
{
    # a network-boot machine with a memory disk is a node: stopped cleanly, the line says the disk is lost
    my ($f, $wl, $sim) = MoveFixture::setup();
    $wl->define('nest', MoveFixture::js(md_def(mem => 1024, memory => '4G')));
    $wl->run('create', 'nest');
    $wl->run('start', 'nest');
    my $s = HPS::Workload::Drain::survey($wl, MoveFixture::mac($f, 'ca'));
    my $p = HPS::Workload::Drain::plan($s->{running});
    is($p->[0]{action}, 'stop', 'drain: a network-boot machine with a memory disk is stopped');
    like($p->[0]{note}, qr/network-boot VM.*never suspended; stopped cleanly after the other guests\. its memory disks \(4096 MiB\) are lost/, 'drain: and the plan says its disks are lost');
}

done_testing;
