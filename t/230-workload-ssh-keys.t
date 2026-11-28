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
    is(scalar @calls, 1, 'one VM has a seed');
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
    is(scalar @{ $r->{notes} // [] }, 2, 'two notes: the network-boot VM and the VM without a seed');
    like($r->{notes}[0], qr/no effect on VM t0-net: it boots from the network and has no seed/, 'the network-boot note');
    like($r->{notes}[1], qr/no effect on VM t0-bare: it has no seed/, 'the no-seed note');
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

done_testing;
