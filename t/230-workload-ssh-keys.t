#!/usr/bin/env perl
# access.ssh_keys: the keys of a workload definition are merged into the
# cloud-init user_data of every VM that has a seed, when the seed is composed
# for vm-seed-write (create, status). Each key is checked at define; a
# definition without the field composes the same seed bytes as before.
use strict;
use warnings;
use Test::More;
use JSON::PP;
use MIME::Base64 ();
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;
use HPS::Workload;

sub key_line {
    my ($type, $fill, $comment) = @_;
    my $blob = MIME::Base64::encode_base64(pack('N/a* N/a*', $type, $fill x 32), '');
    return "$type $blob" . (defined $comment ? " $comment" : '');
}

my $K1 = key_line('ssh-ed25519', 'a', 'one@test');
my $K2 = key_line('ssh-ed25519', 'b', 'two@test');
my $K3 = key_line('ssh-rsa',     'c');

sub err_of {
    my ($code) = @_;
    return eval { $code->(); 1 } ? undef : $@;
}

sub def_with {
    my ($keys, $ud) = @_;
    my $d = StorageFixture::base_def();
    if (defined $keys) { $d->{access}{ssh_keys} = $keys } else { delete $d->{access}{ssh_keys} }
    $d->{vms}[0]{seed} = { user_data => $ud } if defined $ud;
    return $d;
}

sub merged {
    my ($ud, @keys) = @_;
    return HPS::Workload::_merge_keys($ud, [@keys]);
}

#--- the merge
{
    is(scalar merged("#cloud-config\nhostname: a\n", $K1), "#cloud-config\nhostname: a\nssh_authorized_keys:\n  - \"$K1\"\n",
        'no list yet: a top-level ssh_authorized_keys is appended');
    is(scalar merged("#cloud-config\nhostname: a", $K1), "#cloud-config\nhostname: a\nssh_authorized_keys:\n  - \"$K1\"\n",
        'a user_data without a final newline gets one first');
    my $ud = "#cloud-config\nhostname: a\nssh_authorized_keys:\n  - $K1\nruncmd:\n  - [true]\n";
    is(scalar merged($ud, $K1, $K2), "#cloud-config\nhostname: a\nssh_authorized_keys:\n  - $K1\n  - \"$K2\"\nruncmd:\n  - [true]\n",
        'an existing list keeps its lines; only the missing key is added, in the list');
    is(scalar merged($ud, $K1), $ud, 'every key already listed: the user_data is unchanged');
    is(scalar merged($ud, "$K1 other comment"), $ud, 'the same key under another comment is the same key');
    is(scalar merged("#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n", $K2),
        "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n  - \"$K2\"\n", 'a quoted existing key is recognised');
    is(scalar merged("#cloud-config\nssh_authorized_keys:\n- $K1\nx: 1\n", $K2),
        "#cloud-config\nssh_authorized_keys:\n- $K1\n- \"$K2\"\nx: 1\n", 'a list at the key\'s own indent keeps that indent');
    is(scalar merged("#cloud-config\nssh_authorized_keys: []\nx: 1\n", $K1),
        "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\nx: 1\n", 'an empty flow list becomes a block list');
    is(scalar merged("#cloud-config\nssh_authorized_keys:\nx: 1\n", $K1),
        "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\nx: 1\n", 'a list key with no items gets its items');
    is(scalar merged("#cloud-config\nwrite_files:\n  - path: /a\n    content: |\n      ssh_authorized_keys:\n", $K1),
        "#cloud-config\nwrite_files:\n  - path: /a\n    content: |\n      ssh_authorized_keys:\nssh_authorized_keys:\n  - \"$K1\"\n",
        'an indented ssh_authorized_keys inside another value is not the top-level key');
    is(scalar merged("#cloud-config\nx: 1\n", $K1, $K1, "$K1 again", $K2), "#cloud-config\nx: 1\nssh_authorized_keys:\n  - \"$K1\"\n  - \"$K2\"\n",
        'a key given twice is added once');

    for my $c (
        [ "#!/bin/sh\necho hi\n",                                       qr/does not start with #cloud-config/, 'a shell script' ],
        [ "x: 1\n",                                                     qr/does not start with #cloud-config/, 'no #cloud-config line' ],
        [ "#cloud-config\nusers:\n  - default\n",                       qr/users: list/,                      'a users: list' ],
        [ "#cloud-config\nssh_authorized_keys: [$K1]\n",                qr/not a block list/,                 'a flow list with items' ],
        [ "#cloud-config\nssh_authorized_keys:\n  - {a: b}\n",          qr/more than plain key lines/,        'a mapping item' ],
        [ "#cloud-config\nssh_authorized_keys:\n  - a\n    - b\n",      qr/more than plain key lines|unevenly/, 'a nested line' ],
        [ "#cloud-config\nssh_authorized_keys:\n  - a\n- b\n",          qr/unevenly/,                         'uneven indent' ],
        [ "#cloud-config\nssh_authorized_keys:\n  - a\nssh_authorized_keys:\n  - b\n", qr/more than once/,   'the key twice' ],
        [ "#cloud-config\r\nx: 1\r\n",                                  qr/carriage returns/,                 'CRLF' ],
    ) {
        my ($t, $re, $what) = @$c;
        my ($out, $why) = merged($t, $K1);
        ok(!defined $out, "$what: refused");
        like($why // '', $re, "$what: says why");
    }
}

#--- define-time checks of the keys
{
    my $secret = 'PRIVATE-MARKER-9f3a';
    my @bad = (
        [ 'nonsense',                                                         'not a key' ],
        [ "-----BEGIN OPENSSH PRIVATE KEY-----$secret",                       'private key material' ],
        [ "command=\"id\" $K1",                                               'an options field' ],
        [ "$K1\n$K2",                                                         'two lines' ],
        [ "$K1\n",                                                            'a trailing newline' ],
        [ key_line('ssh-dss', 'd'),                                           'an unknown type' ],
        [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 " . ('x' x 3000),                 'too long' ],
        [ "ssh-rsa " . substr($K1, 12),                                       'a blob of another type' ],
        [ "$K1 comment\twith tab",                                            'a control character in the comment' ],
        [ 5,                                                                  'a number' ],
        [ [ $K1 ],                                                            'a list' ],
        [ undef,                                                              'null' ],
    );
    for my $b (@bad) {
        my ($v, $what) = @$b;
        my $d = def_with([ $K1, $v ]);
        my $e = err_of(sub { HPS::Workload::validate($d, layout => StorageFixture::layout()) });
        ok($e && $e->kind eq 'refused', "$what: refused");
        like($e ? $e->message : '', qr/workload 't0' access: ssh_keys\[1\] is not a public key line/, "$what: names the workload and the key index");
        unlike($e ? $e->message : '', qr/\Q$secret\E|command=|AAAAC3NzaC1lZDI1NTE5/, "$what: the value is not echoed");
    }
    my $e = err_of(sub { HPS::Workload::validate(def_with([ map { key_line('ssh-ed25519', 'a', "c$_") } 1 .. 33 ]), layout => StorageFixture::layout()) });
    like($e ? $e->message : '', qr/ssh_keys has 33 keys; at most 32/, 'more than 32 keys');
    $e = err_of(sub { HPS::Workload::validate(def_with('x'), layout => StorageFixture::layout()) });
    like($e ? $e->message : '', qr/ssh_keys must be a list/, 'not a list');

    for my $t (qw(ssh-ed25519 ssh-rsa ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com)) {
        my $v = eval { HPS::Workload::validate(def_with([ key_line($t, 'k', 'c') ]), layout => StorageFixture::layout()) };
        ok($v, "type $t is accepted") or diag $@;
    }

    # a seed the keys cannot go into
    $e = err_of(sub { HPS::Workload::validate(def_with([$K1], "#!/bin/sh\necho hi\n"), layout => StorageFixture::layout()) });
    ok($e && $e->kind eq 'refused', 'keys and a seed that is not #cloud-config: refused');
    like($e ? $e->message : '', qr/workload 't0' vm 't0-app': access\.ssh_keys cannot be added to the seed: user_data does not start with #cloud-config/,
        'it names the workload and the VM');
    ok(eval { HPS::Workload::validate(def_with([], "#!/bin/sh\necho hi\n"), layout => StorageFixture::layout()); 1 }, 'an empty key list leaves any seed alone');
    ok(eval { HPS::Workload::validate(def_with(undef, "#!/bin/sh\necho hi\n"), layout => StorageFixture::layout()); 1 }, 'no keys field leaves any seed alone');
    $e = err_of(sub { HPS::Workload::validate(def_with([$K1], "#cloud-config\n# " . ('x' x 65500) . "\n"), layout => StorageFixture::layout()) });
    like($e ? $e->message : '', qr/user_data with access\.ssh_keys is \d+ bytes; at most 65536/, 'a user_data the keys would make too big');
}

#--- create: the keys reach the seed the node gets; status; no field = same bytes
{
    my $ud = "#cloud-config\nhostname: p1\nssh_authorized_keys:\n  - $K1\n";
    my $f = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($f, def_with([ $K1, $K2 ], $ud));
    my $wl = $f->{wl}->();
    my ($sp) = grep { $_->{script} eq 'vm-seed-write' } @{ $wl->plan('create', 't0') };
    like($sp->{input}, qr/^<seed: user_data \d+ bytes; sha256 [0-9a-f]{64}>$|^<seed: user_data \d+ bytes, /, 'the plan shows sizes, never a key');
    unlike($sp->{input}, qr/ssh-ed25519/, 'the plan input does not carry a key');
    unlike(join(' ', @{ $sp->{args} }), qr/ssh-|AAAA/, 'no key is ever an argument');
    my $r = $wl->run('create', 't0');
    ok($r->{ok}, 'create ok');
    my @calls = grep { $_->{script} eq 'vm-seed-write' } $f->{ce}->calls;
    is(scalar @calls, 2, 'both VMs get a seed: the second is made of the keys alone');
    is(decode_json($calls[0]{input})->{user_data}, "$ud  - \"$K2\"\n", 'the node gets the seed with the second key merged in, the first not repeated');
    ok(!grep({ /ssh-ed25519|AAAAC3/ } @{ $f->{log} }), 'no key is logged');
    my $st = $wl->run('status', 't0');
    my ($app) = grep { $_->{vm} eq 't0-app' } @{ $st->{vms} };
    is($app->{seed}, 'as written', 'status: the composed seed is the one written');
    StorageFixture::write_def($f, def_with([ $K1, $K2, $K3 ], $ud));
    $st = $f->{wl}->()->run('status', 't0');
    ($app) = grep { $_->{vm} eq 't0-app' } @{ $st->{vms} };
    like($app->{seed}, qr/changed since create/, 'a key added to the definition later shows as a changed seed');
}

{
    # no access keys: the seed is the definition's, byte for byte
    my $ud = "#!/bin/sh\necho hi\n";
    my $d  = def_with(undef, $ud);
    my $v  = HPS::Workload::validate($d, layout => StorageFixture::layout());
    my $s  = HPS::Workload::_vm_seed($v, $v->{vms}[0]);
    is_deeply($s, { user_data => $ud }, 'no keys: the seed is the definition\'s');
    is(HPS::Workload::_seed_doc($s), JSON::PP->new->utf8->canonical->encode({ user_data => $ud }), 'and its document bytes are unchanged');
    is(HPS::Workload::_vm_seed($v, $v->{vms}[1]), undef, 'no seed stays no seed');
    $d = def_with([], $ud);
    $v = HPS::Workload::validate($d, layout => StorageFixture::layout());
    is_deeply(HPS::Workload::_vm_seed($v, $v->{vms}[0]), { user_data => $ud }, 'an empty list: unchanged too');
}

#--- define: a note for a VM the keys do not reach
{
    my $f = StorageFixture::setup_workload(no_def => 1);
    my $nb = { name => 't0', project => 'lab', access => { ssh_keys => [$K1] }, vms => [
        { name => 't0-net', memory_mib => 512, vcpus => 1, boot => 'network', compute_host => 'sch-001', nets => ['mgmt'] },
        { name => 't0-bare', memory_mib => 512, vcpus => 1, image => 'debian-13-generic-amd64', compute_host => 'sch-001', nets => ['mgmt'],
          disks => [ { name => 'root', size => '10G', legs => [ { host => 'sch-001', pool => 'lab' } ] } ] },
        { name => 't0-ok', memory_mib => 512, vcpus => 1, image => 'debian-13-generic-amd64', compute_host => 'sch-001', nets => ['mgmt'],
          seed => { user_data => "#cloud-config\n" },
          disks => [ { name => 'root', size => '10G', legs => [ { host => 'sch-001', pool => 'lab' } ] } ] },
    ] };
    my $r = $f->{wl}->()->define('t0', JSON::PP->new->encode($nb), dry_run => 1);
    is(scalar @{ $r->{notes} // [] }, 2, 'two notes: the network-boot VM and the VM that gets a seed of the keys');
    like($r->{notes}[0], qr/no effect on VM t0-net: it boots from the network and has no seed/, 'the network-boot note');
    like($r->{notes}[1], qr/reaches VM t0-bare through a seed that create composes for it: only the keys, for the image's default user/, 'the keys-seed note');
    delete $nb->{access};
    $r = $f->{wl}->()->define('t0', JSON::PP->new->encode($nb), dry_run => 1);
    ok(!exists $r->{notes}, 'no keys: no notes');
}

#--- a definition stored before the keys were read: never refused, seed as stored
{
    my $dss = key_line('ssh-dss', 'd', "odd\tcomment");     # a type outside the list, a control character: the old check let it by
    my $old = sub {
        my ($keys, $ud) = @_;
        my $d = def_with($keys, $ud);
        $d->{access}{console} = JSON::PP::true;
        return $d;
    };
    my @legacy = (
        [ 'a key type outside the list',        $old->([ $dss, $K1 ], "#cloud-config\nhostname: a\n") ],
        [ 'a shell-script seed with keys',      $old->([$K1], "#!/bin/sh\necho hi\n") ],
        [ 'a seed with a users: list and keys', $old->([$K1], "#cloud-config\nusers:\n  - default\n") ],
        [ 'a flow-list seed and keys',          $old->([$K1], "#cloud-config\nssh_authorized_keys: [$K2]\n") ],
        [ 'more than 32 keys',                  $old->([ map { key_line('ssh-ed25519', 'a', "c$_") } 1 .. 40 ], "#cloud-config\nx: 1\n") ],
    );
    for my $l (@legacy) {
        my ($what, $def) = @$l;
        # the workload exists (a record), its stored definition is the legacy one
        my $f = StorageFixture::setup_workload(no_def => 1);
        my $base = def_with(undef, ($def->{vms}[0]{seed} ? $def->{vms}[0]{seed}{user_data} : "#cloud-config\n"));
        StorageFixture::write_def($f, $base);
        ok($f->{wl}->()->run('create', 't0')->{ok}, "$what: the workload is created");
        my $r0 = $f->{reg}->cluster_get_json('lab', 'workload_t0');    # a record made before this change has no seed_keys mark
        delete $r0->{vms}{'t0-app'}{seed_keys};
        $f->{reg}->cluster_set('lab', 'workload_t0', $r0);
        StorageFixture::write_def($f, $def);
        my $wl = $f->{wl}->();
        my $stored = $wl->show_definition('t0');
        like($stored, qr/ssh_keys/, "$what: the stored definition carries the keys");
        for my $op (qw(start stop status destroy)) {
            my $e = err_of(sub { $wl->plan($op, 't0') });
            ok(!$e, "$what: $op loads it") or diag "$e";
        }
        my $e = err_of(sub { $wl->run('status', 't0') });
        ok(!$e, "$what: status runs") or diag "$e";
        my $st = $wl->run('status', 't0');
        my ($app) = grep { $_->{vm} eq 't0-app' } @{ $st->{vms} };
        is($app->{seed}, 'as written', "$what: status reads as written");
        $e = err_of(sub { HPS::Workload::validate(def_with(@{$def}{qw(access)} ? [ @{ $def->{access}{ssh_keys} } ] : undef, $def->{vms}[0]{seed}{user_data}), layout => StorageFixture::layout(), lenient_keys => 1) });
        ok(!$e, "$what: the lenient load accepts it") or diag "$e";
        # define of the same text refuses (the strict check lives there)
        my $text = JSON::PP->new->encode($def);
        my $f2 = StorageFixture::setup_workload(no_def => 1);
        $e = err_of(sub { $f2->{wl}->()->define('t0', $text, dry_run => 1) });
        # the 32-key case and the dss key and the two seed cases are refused; the flow list too
        ok($e && $e->kind eq 'refused', "$what: define refuses it");
        # create of a workload that does not exist yet refuses too
        my $f3 = StorageFixture::setup_workload(no_def => 1);
        StorageFixture::write_def($f3, $def);
        $e = err_of(sub { $f3->{wl}->()->plan('create', 't0') });
        ok($e && $e->kind eq 'refused', "$what: create of a new workload refuses it");
    }

    # keys that cannot be merged: the seed goes out as stored, with a note (create --resume of an existing workload)
    my $f = StorageFixture::setup_workload(no_def => 1);
    my $legacy = $old->([$K1], "#!/bin/sh\necho hi\n");
    StorageFixture::write_def($f, $legacy);
    my $wl = $f->{wl}->();
    $wl->_rec_set('t0', { name => 't0', state => 'creating', vms => {}, done => [] });
    my $plan = $wl->plan('create', 't0', resume => 1);
    my ($sp) = grep { $_->{script} eq 'vm-seed-write' } @$plan;
    ok($sp, 'create --resume of an existing workload plans the seed');
    my ($v) = HPS::Workload::validate($legacy, layout => StorageFixture::layout(), lenient_keys => 1);
    my ($seed, $why) = HPS::Workload::_vm_seed($v, $v->{vms}[0]);
    is_deeply($seed, { user_data => "#!/bin/sh\necho hi\n" }, 'an unmergeable seed is used as stored');
    like($why, qr/does not start with #cloud-config/, 'with the reason');
}

#--- a flavour's key in both places: the seed bytes are the stored seed's
{
    my $ud = "#cloud-config\nhostname: g\nssh_authorized_keys:\n  - $K1\nwrite_files:\n  - path: /x\n    content: |\n      a\nfinal_message: \"done\"\n";
    my $def = def_with([$K1], $ud);
    my $f = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($f, $def);
    my $wl = $f->{wl}->();
    ok($wl->run('create', 't0')->{ok}, 'create ok');
    my ($call) = grep { $_->{script} eq 'vm-seed-write' } $f->{ce}->calls;
    is(decode_json($call->{input})->{user_data}, $ud, 'the user_data written is the stored one, byte for byte');
    is(decode_json($call->{input})->{user_data} eq $ud ? 1 : 0, 1, 'identical');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    is($rec->{vms}{'t0-app'}{seed_sha256}, HPS::Workload::_seed_sha({ user_data => $ud }), 'seed_sha256 is the stored seed\'s');
    my $st = $f->{wl}->()->run('status', 't0');
    my ($app) = grep { $_->{vm} eq 't0-app' } @{ $st->{vms} };
    is($app->{seed}, 'as written', 'status reads as written');

    # a record made before this change (no seed_keys mark, sha of the stored seed): status compares the stored seed
    my $legacy = def_with([ $K1, $K2 ], $ud);    # a key the seed never carried
    delete $rec->{vms}{'t0-app'}{seed_keys};
    $f->{reg}->cluster_set('lab', 'workload_t0', $rec);
    StorageFixture::write_def($f, $legacy);
    $st = $f->{wl}->()->run('status', 't0');
    ($app) = grep { $_->{vm} eq 't0-app' } @{ $st->{vms} };
    is($app->{seed}, 'as written', 'an older record: a key listed in access but never in the seed does not read as a changed seed');
}

#--- a VM with no seed gets one made of the keys alone, at the first create
{
    my $f = StorageFixture::setup_workload(no_def => 1);
    my $d = def_with([ $K1, $K2 ]);    # no VM has a seed; both boot from a disk image
    StorageFixture::write_def($f, $d);
    my $wl = $f->{wl}->();
    my @plan = grep { $_->{script} eq 'vm-seed-write' } @{ $wl->plan('create', 't0') };
    is(scalar @plan, 2, 'the plan has a vm-seed-write for each disk VM');
    is_deeply($plan[0]{args}, [ 't0-app', '--disk', '/dev/md/t0-app-root' ], 'on the boot disk, as for a seeded VM');
    like($plan[0]{input}, qr/^<seed: user_data \d+ bytes, no network_config, meta_data \d+ bytes; sha256 [0-9a-f]{64}>$/, 'the plan shows sizes only');
    unlike(join(' ', map { $_->{input} } @plan), qr/ssh-ed25519|AAAA/, 'and never a key');
    my @scripts = map { $_->{script} } @{ $wl->plan('create', 't0') };
    my ($iw) = grep { $scripts[$_] eq 'vm-image-write' } 0 .. $#scripts;
    is($scripts[ $iw + 1 ], 'vm-seed-write', 'right after the VM\'s vm-image-write');
    ok($wl->run('create', 't0')->{ok}, 'create ok');
    my @calls = grep { $_->{script} eq 'vm-seed-write' } $f->{ce}->calls;
    is(scalar @calls, 2, 'the node is called for both VMs');
    my $doc = decode_json($calls[0]{input});
    is_deeply([ sort keys %$doc ], [ qw(meta_data user_data) ], 'the document carries user_data and meta_data only');
    is($doc->{user_data}, "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n  - \"$K2\"\nntp:\n  pools: []\n  servers: [\"192.0.2.1\"]\n",
        'user_data is #cloud-config, the key list and the time service (the boot server alone, no pool), nothing else');
    is($doc->{meta_data}, "instance-id: t0-app\nlocal-hostname: t0-app\n", 'meta_data names the instance and sets the hostname to the VM name, as vm-seed-write does');
    is(decode_json($calls[1]{input})->{meta_data}, "instance-id: t0-db\nlocal-hostname: t0-db\n", 'each VM is named for itself');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    for my $v (qw(t0-app t0-db)) {
        ok($rec->{vms}{$v}{seed_named}, "$v: the record marks the seed as one that sets the hostname");
        like($rec->{vms}{$v}{seed_sha256}, qr/^[0-9a-f]{64}$/, "$v: the record keeps the seed's sha256");
        ok($rec->{vms}{$v}{seed_keys}, "$v: and the seed_keys mark, as a seeded VM has");
        ok($rec->{vms}{$v}{seed_planned}, "$v: and the mark that create planned the seed");
    }
    is($rec->{vms}{'t0-app'}{seed_sha256}, HPS::Workload::_seed_sha($doc), 'seed_sha256 is the sha of the document sent');
    is_deeply($rec->{vms}{'t0-app'}{seed_ntp}, ['192.0.2.1'], 'the record keeps the time servers the seed named');
    # a workload created before the time service was added: no seed_ntp, its seed has none, and reads as written
    {
        my $r = $f->{reg}->cluster_get_json('lab', 'workload_t0');
        my $was = $r->{vms}{'t0-app'}{seed_sha256};
        my $o = decode_json($calls[0]{input});
        $o->{user_data} =~ s/ntp:.*\z//s;
        delete $r->{vms}{'t0-app'}{seed_ntp};
        $r->{vms}{'t0-app'}{seed_sha256} = HPS::Workload::_seed_sha($o);
        $f->{reg}->cluster_set('lab', 'workload_t0', $r);
        my $s = $f->{wl}->()->run('status', 't0');
        is($s->{vms}[0]{seed}, 'as written', 'a record with no seed_ntp compares the seed without the time service');
        $r->{vms}{'t0-app'}{seed_ntp} = ['192.0.2.1'];
        $r->{vms}{'t0-app'}{seed_sha256} = $was;
        $f->{reg}->cluster_set('lab', 'workload_t0', $r);
    }
    ok(!grep({ /ssh-ed25519|AAAAC3/ } @{ $f->{log} }), 'no key is logged');
    my $st = $f->{wl}->()->run('status', 't0');
    is_deeply([ map { $_->{seed} } @{ $st->{vms} } ], [ 'as written', 'as written' ], 'status: the seed made of the keys is the one written');
    # a workload created before the hostname was set: its seed had the instance-id only, no seed_named mark
    {
        my $old = decode_json($calls[0]{input});
        $old->{meta_data} = "instance-id: t0-app\n";
        my $r = $f->{reg}->cluster_get_json('lab', 'workload_t0');
        delete $r->{vms}{'t0-app'}{seed_named};
        $r->{vms}{'t0-app'}{seed_sha256} = HPS::Workload::_seed_sha($old);
        $f->{reg}->cluster_set('lab', 'workload_t0', $r);
        $st = $f->{wl}->()->run('status', 't0');
        is($st->{vms}[0]{seed}, 'as written', 'a seed written before the hostname was set still reads as written');
        is_deeply(scalar HPS::Workload::_keys_seed(def_with([ $K1, $K2 ]), { name => 't0-app', boot => 'disk' }, 0)->{meta_data}, "instance-id: t0-app\n", 'the older form is the instance-id only');
        $r->{vms}{'t0-app'}{seed_named} = 1;
        $r->{vms}{'t0-app'}{seed_sha256} = HPS::Workload::_seed_sha($doc);
        $f->{reg}->cluster_set('lab', 'workload_t0', $r);
    }
    StorageFixture::write_def($f, def_with([ $K1, $K2, $K3 ]));
    $st = $f->{wl}->()->run('status', 't0');
    like($st->{vms}[0]{seed}, qr/changed since create/, 'a key added later shows as a changed seed');
    StorageFixture::write_def($f, def_with(undef));
    $st = $f->{wl}->()->run('status', 't0');
    is($st->{vms}[0]{seed}, 'written at create; the definition has none now', 'keys removed later: said so');
}

{
    # a network-boot VM gets the note only; a definition without keys is unchanged; keys that are not usable add nothing
    my $f = StorageFixture::setup_workload(no_def => 1);
    my $d = def_with([$K1]);
    $d->{vms}[1] = { name => 't0-net', memory_mib => 512, vcpus => 1, boot => 'network', compute_host => 'sch-001', nets => ['mgmt'] };
    StorageFixture::write_def($f, $d);
    my @s = map { $_->{args}[0] } grep { $_->{script} eq 'vm-seed-write' } @{ $f->{wl}->()->plan('create', 't0') };
    is_deeply(\@s, ['t0-app'], 'a network-boot VM gets no seed step');
    my $v = HPS::Workload::validate($d, layout => StorageFixture::layout());
    is(scalar HPS::Workload::_keys_seed($v, $v->{vms}[1]), undef, 'the keys seed is undef for a network-boot VM');
    $d = def_with(undef);
    $v = HPS::Workload::validate($d, layout => StorageFixture::layout());
    is(scalar HPS::Workload::_keys_seed($v, $v->{vms}[0]), undef, 'no keys: no seed');
    $d = def_with([]);
    $v = HPS::Workload::validate($d, layout => StorageFixture::layout());
    is(scalar HPS::Workload::_keys_seed($v, $v->{vms}[0]), undef, 'an empty list: no seed');
    $d = def_with([$K1], "#cloud-config\nhostname: own\n");
    $v = HPS::Workload::validate($d, layout => StorageFixture::layout());
    is(scalar HPS::Workload::_keys_seed($v, $v->{vms}[0]), undef, 'a VM with a seed of its own: the keys go into that seed, not a second one');
    my $f2 = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($f2, def_with(undef));
    ok(!grep({ $_->{script} eq 'vm-seed-write' } @{ $f2->{wl}->()->plan('create', 't0') }), 'a definition without keys has no vm-seed-write, as before');
    my $f3 = StorageFixture::setup_workload(no_def => 1);
    my $rec0 = do { StorageFixture::write_def($f3, def_with(undef)); $f3->{wl}->()->run('create', 't0'); $f3->{reg}->cluster_get_json('lab', 'workload_t0') };
    ok(!grep({ exists $rec0->{vms}{$_}{seed_planned} || exists $rec0->{vms}{$_}{seed_sha256} || exists $rec0->{vms}{$_}{seed_keys} } keys %{ $rec0->{vms} }),
        'a record made without keys carries no seed marks (the record is as before)');
}

#--- resume: a create that planned the seed plans it again; one that did not, does not
{
    my $f = StorageFixture::setup_workload(no_def => 1, ce => { rc => { 'vm-seed-write' => [ 1, 0 ] } });
    StorageFixture::write_def($f, def_with([$K1]));
    my $wl = $f->{wl}->();
    my $e = err_of(sub { $wl->run('create', 't0') });
    ok($e, 'create stops at the failing vm-seed-write');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    is($rec->{state}, 'creating', 'the workload stays creating');
    ok($rec->{vms}{'t0-app'}{seed_planned}, 'the record says the seed was planned');
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 't0', resume => 1);
    ok($r->{ok}, 'create --resume finishes');
    my @run = grep { $_->{script} eq 'vm-seed-write' && !$_->{skipped} } @{ $r->{steps} };
    is_deeply([ sort map { $_->{args}[0] } @run ], [ 't0-app', 't0-db' ], 'resume runs the seed steps that were not done');
    $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    is($rec->{state}, 'created', 'created');
}

#--- a workload that exists already: nothing changes, whatever the definition says now
{
    # made without keys: a record of the old shape (no seed_sha256, seed_keys or seed_planned)
    my $f = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($f, def_with(undef));
    ok($f->{wl}->()->run('create', 't0')->{ok}, 'a workload is created without keys');
    my $rec = $f->{reg}->cluster_get_json('lab', 'workload_t0');
    my $before = JSON::PP->new->canonical->encode($rec);
    my %out;
    for my $keys (undef, [$K1, $K2]) {
        StorageFixture::write_def($f, def_with($keys));
        my $wl = $f->{wl}->();
        my $tag = defined $keys ? 'keys' : 'none';
        for my $op (qw(start stop status destroy)) {
            $out{$op}{$tag} = JSON::PP->new->canonical->encode($wl->plan($op, 't0'));
        }
        my $st = $f->{wl}->()->run('status', 't0');
        $out{run_status}{$tag} = JSON::PP->new->canonical->encode([ map { my %v = %$_; delete $v{utilisation}; \%v } @{ $st->{vms} } ]);
        ok(!grep({ exists $_->{seed} } @{ $st->{vms} }), "status with $tag in the definition: no seed field, as before");
    }
    for my $op (sort keys %out) {
        is($out{$op}{keys}, $out{$op}{none}, "$op of an existing workload is the same with keys in the definition as without");
    }
    is(JSON::PP->new->canonical->encode($f->{reg}->cluster_get_json('lab', 'workload_t0')), $before, 'none of it changed the record');
    # create --resume of a create the old code started: no seed step is added for a VM that had none
    my $g = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($g, def_with([$K1]));
    my $wg = $g->{wl}->();
    $wg->_rec_set('t0', { name => 't0', state => 'creating', class => 3, done => [], vms => { 't0-app' => { host => 'sch-001', state => 'creating' }, 't0-db' => { host => 'sch-001', state => 'creating' } } });
    ok(!grep({ $_->{script} eq 'vm-seed-write' } @{ $wg->plan('create', 't0', resume => 1) }), 'create --resume of a record without the mark plans no seed for a VM that had none');
}

#--- the time service of the seed HPS composes: the boot server alone, no pool
{
    my $f = StorageFixture::setup_workload(no_def => 1);
    my $wl = $f->{wl}->();
    my $app = { name => 't0-app', boot => 'disk', nets => ['mgmt'] };
    my $db  = { name => 't0-db',  boot => 'disk', nets => ['db'] };
    my $both = { name => 'x', boot => 'disk', nets => [ 'db', 'mgmt', 'mgmt' ] };
    is_deeply([ $wl->_ntp_servers($app) ], ['192.0.2.1'], '_ntp_servers: the boot server of a network that holds its address');
    is_deeply([ $wl->_ntp_servers($db) ], [], '_ntp_servers: a network the boot server has no address on: none');
    is_deeply([ $wl->_ntp_servers($both) ], ['192.0.2.1'], '_ntp_servers: once, however many NICs');
    is_deeply([ $wl->_ntp_servers({ name => 'y', nets => ['nosuch'] }) ], [], '_ntp_servers: a network that is not in the layout: none');
    is_deeply([ $wl->_ntp_servers({ name => 'y' }) ], [], '_ntp_servers: no nets: none');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', 'not-an-address');
    is_deeply([ $wl->_ntp_servers($app) ], [], '_ntp_servers: an address that is not IPv4: none');
    $f->{reg}->cluster_unset('lab', 'network_dhcp_ip');
    is_deeply([ $wl->_ntp_servers($app) ], [], '_ntp_servers: no network_dhcp_ip: none, and no death');
    $f->{reg}->cluster_set('lab', 'network_dhcp_ip', '192.0.2.1');

    my $d = HPS::Workload::validate(def_with([$K1]), layout => StorageFixture::layout());
    my $with = HPS::Workload::_keys_seed($d, $d->{vms}[0], 1, ['192.0.2.1']);
    is($with->{user_data}, "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\nntp:\n  pools: []\n  servers: [\"192.0.2.1\"]\n", '_keys_seed: the ntp: block names the server and no pool');
    is(HPS::Workload::_keys_seed($d, $d->{vms}[0], 1, [])->{user_data}, "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n", '_keys_seed: an empty list: no ntp: block');
    is(HPS::Workload::_keys_seed($d, $d->{vms}[0], 1)->{user_data}, "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n", '_keys_seed: no list given: no ntp: block');
    like(HPS::Workload::_keys_seed($d, $d->{vms}[0], 1, [ '192.0.2.1', '10.0.0.1' ])->{user_data}, qr/servers: \["192\.0\.2\.1", "10\.0\.0\.1"\]/, '_keys_seed: two servers');

    # a seed the author supplies is not altered by the time service: only the keys are merged, as before
    my $own = "#cloud-config\nhostname: a\n";
    my $d2 = HPS::Workload::validate(def_with([$K1], $own), layout => StorageFixture::layout());
    my ($seed) = HPS::Workload::_vm_seed($d2, $d2->{vms}[0]);
    is($seed->{user_data}, "#cloud-config\nhostname: a\nssh_authorized_keys:\n  - \"$K1\"\n", 'an author\'s seed gets the keys and no ntp: block');
    my $f2 = StorageFixture::setup_workload(no_def => 1);
    StorageFixture::write_def($f2, def_with([$K1], $own));
    ok($f2->{wl}->()->run('create', 't0')->{ok}, 'create ok with an author\'s seed');
    my ($call) = grep { $_->{script} eq 'vm-seed-write' && $_->{args}[0] eq 't0-app' } $f2->{ce}->calls;
    unlike(decode_json($call->{input})->{user_data}, qr/ntp/, 'the seed written for it has no ntp');
    my $rec2 = $f2->{reg}->cluster_get_json('lab', 'workload_t0');
    ok(!exists $rec2->{vms}{'t0-app'}{seed_ntp}, 'and its record has no seed_ntp');

    # a VM on a network without a boot server address: keys only, no ntp, no seed_ntp
    my $f3 = StorageFixture::setup_workload(no_def => 1);
    my $d3 = def_with([$K1]);
    $d3->{vms}[1]{nets} = ['db'];
    StorageFixture::write_def($f3, $d3);
    ok($f3->{wl}->()->run('create', 't0')->{ok}, 'create ok');
    my ($c3) = grep { $_->{script} eq 'vm-seed-write' && $_->{args}[0] eq 't0-db' } $f3->{ce}->calls;
    is(decode_json($c3->{input})->{user_data}, "#cloud-config\nssh_authorized_keys:\n  - \"$K1\"\n", 'a guest on a network with no boot server address gets no ntp block');
    my $rec3 = $f3->{reg}->cluster_get_json('lab', 'workload_t0');
    ok(!exists $rec3->{vms}{'t0-db'}{seed_ntp}, 'and no seed_ntp in its record');
    is($f3->{wl}->()->run('status', 't0')->{vms}[1]{seed}, 'as written', 'status reads it as written');
}

done_testing;
