#!/usr/bin/env perl
# The job kind workload-autostart <mac> [--after-job <id>]: its argument check
# (Perl and, in scripts/tests, Bash), its command, and the runner holding it back
# until the storage-up job it names has run, whatever the order of the two files.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::Jobs;

my $RUNNER = "$Bin/../bin/hps-jobs";
sub slurp { open(my $fh, '<:raw', $_[0]) or return ''; local $/; my $t = <$fh>; close $fh; return $t }
sub spit  { open(my $fh, '>:raw', $_[0]) or die "$_[0]: $!"; print {$fh} $_[1]; close $fh; chmod 0755, $_[0] if $_[2] }

#--- the allowlist
ok((grep { $_ eq 'workload-autostart' } HPS::Jobs::kinds()), 'workload-autostart is a job kind');
my $mac = '525400000001';
is(HPS::Jobs::validate('workload-autostart', $mac), undef, '<mac> is allowed');
is(HPS::Jobs::validate('workload-autostart', $mac, '--after-job', 'aabbccdd'), undef, '<mac> --after-job <id> is allowed');
for my $bad (
    [], ['aa:bb:cc:dd:ee:01'], ['sch-001'], [$mac, '--after-job'], [$mac, '--after-job', 'XYZ'], [$mac, '--after-job', 'aabbccd'],
    [ $mac, '--after-job', 'aabbccdd', 'x' ], [ $mac, '--dry-run' ], [ $mac, '--vm', 'aabbccdd' ], [ $mac, '--after-job', "aabbccdd\n" ],
    ['525400000001;x'], ['AABBCCDDEE01'],
) {
    like(HPS::Jobs::validate('workload-autostart', @$bad) // '', qr/^workload-autostart: /, 'refused: ' . join(' ', map { s/\n/\\n/r } @$bad));
}
is(HPS::Jobs::validate('workload-autostart', $mac, '--after-job', 'aabbccdd', '--on-storage-arrival'), undef, '<mac> --after-job <id> --on-storage-arrival is allowed');
for my $bad ([ $mac, '--on-storage-arrival' ], [ $mac, '--after-job', 'aabbccdd', '--dry-run' ], [ $mac, '--after-job', 'aabbccdd', '--on-storage-arrival', 'x' ],
    [ $mac, '--after-job', 'aabbccdd', '--on-storage-arrival ' ]) {
    like(HPS::Jobs::validate('workload-autostart', @$bad) // '', qr/^workload-autostart: /, 'refused: ' . join(' ', @$bad));
}
#--- --after-net-job: the host's net-up (the parts come in this order: net, storage, flag)
for my $ok ([ $mac, '--after-net-job', 'aabbccdd' ], [ $mac, '--after-net-job', 'aabbccdd', '--after-job', '11223344' ],
    [ $mac, '--after-net-job', 'aabbccdd', '--after-job', '11223344', '--on-storage-arrival' ]) {
    is(HPS::Jobs::validate('workload-autostart', @$ok), undef, 'allowed: ' . join(' ', @$ok));
}
for my $bad ([ $mac, '--after-net-job' ], [ $mac, '--after-net-job', 'XYZ' ], [ $mac, '--after-job', '11223344', '--after-net-job', 'aabbccdd' ],
    [ $mac, '--after-net-job', 'aabbccdd', '--after-net-job', 'aabbccdd' ], [ $mac, '--after-net-job', 'aabbccdd', '--on-storage-arrival' ],
    [ $mac, '--after-net-job', 'aabbccdd', '--after-job', '11223344', 'x' ], [ $mac, '--after-net-job', "aabbccdd\n" ]) {
    like(HPS::Jobs::validate('workload-autostart', @$bad) // '', qr/^workload-autostart: /, 'refused: ' . join(' ', map { s/\n/\\n/r } @$bad));
}
like(HPS::Jobs::validate('workload-autostart-retry', $mac, '--after-net-job', 'aabbccdd') // '', qr/^workload-autostart-retry: /, 'the retry job has no net-up to follow');
is_deeply([ HPS::Jobs::command('workload-autostart', [ $mac, '--after-net-job', 'aabbccdd', '--after-job', '11223344' ], workload => 'hw') ],
    [ 'hw', 'autostart', $mac, '--after-net-job', 'aabbccdd', '--after-job', '11223344' ], 'command: with both');
like(HPS::Jobs::validate('workload-autostart-retry', $mac, '--after-job', 'aabbccdd', '--on-storage-arrival') // '', qr/^workload-autostart-retry: /, 'the flag is for workload-autostart only');
is_deeply([ HPS::Jobs::command('workload-autostart', [ $mac, '--after-job', 'aabbccdd', '--on-storage-arrival' ], workload => 'hw') ],
    [ 'hw', 'autostart', $mac, '--after-job', 'aabbccdd', '--on-storage-arrival' ], 'command: with --on-storage-arrival');
is_deeply([ HPS::Jobs::command('workload-autostart', [$mac], workload => 'hw') ], [ 'hw', 'autostart', $mac ], 'command: autostart <mac>');
is_deeply([ HPS::Jobs::command('workload-autostart', [ $mac, '--after-job', 'aabbccdd' ], workload => 'hw') ],
    [ 'hw', 'autostart', $mac, '--after-job', 'aabbccdd' ], 'command: with --after-job');
is((HPS::Jobs::command('workload-autostart', [$mac]))[0], 'hps-workload', 'default command name');
cmp_ok(HPS::Jobs::timeout_for('workload-autostart'), '>=', 1800, 'it may start many guests');
is(HPS::Jobs::lane_of('workload-autostart'), 'work', 'it runs in the work lane');

#--- waiting_for / the runner
sub world {
    my $root = tempdir(CLEANUP => 1);
    mkdir "$root/bin";
    spit("$root/bin/hps-storage", "#!/usr/bin/env bash\necho \"storage \$*\" >> \"$root/calls.log\"\nexit \$(cat \"$root/storage.rc\" 2>/dev/null || echo 0)\n", 1);
    spit("$root/bin/hps-node", "#!/usr/bin/env bash\necho \"node \$2 \$1\" >> \"$root/calls.log\"\nexit \$(cat \"$root/net.rc\" 2>/dev/null || echo 0)\n", 1);
    spit("$root/bin/hps-workload", "#!/usr/bin/env bash\necho \"workload \$*\" >> \"$root/calls.log\"\nexit 0\n", 1);
    my $late  = HPS::Jobs->new(dir => "$root/jobs", now => sub { time });
    my $early = HPS::Jobs->new(dir => "$root/jobs", now => sub { time - 100 });
    $late->ensure_dirs;
    return ($root, $early, $late);
}
sub run_once {
    my ($root) = @_;
    local $ENV{HPS_STORAGE_CMD}  = "$root/bin/hps-storage";
    local $ENV{HPS_WORKLOAD_CMD} = "$root/bin/hps-workload";
    local $ENV{HPS_NODE_CMD}     = "$root/bin/hps-node";
    return `perl "$RUNNER" --once --dir "$root/jobs" 2>&1`;
}
sub calls { return split /\n/, slurp("$_[0]/calls.log") }

{
    my ($root, $early, $late) = world();
    my $up = $late->submit('storage-up', $mac);
    my $au = $early->submit('workload-autostart', $mac, '--after-job', $up);    # its file sorts BEFORE the storage-up
    my ($first) = $late->pending;
    like($first, qr/-\Q$au\E\.json\z/, 'fixture: the autostart file is the oldest');
    is(scalar $late->waiting_for($first), $up, 'waiting_for names the storage-up it follows');
    my ($second) = ($late->pending)[1];
    is(scalar $late->waiting_for($second), undef, 'the storage-up waits for nothing');
    run_once($root);
    is_deeply([ calls($root) ], [ "storage $mac up --wait 120", "workload autostart $mac --after-job $up" ], 'the storage-up ran first, then the autostart');
    ok(-f "$root/jobs/done/$au.result.json", 'the autostart finished');
}

{
    my ($root, $early, $late) = world();
    my $au = $early->submit('workload-autostart', $mac, '--after-job', 'deadbeef');
    my ($n) = $late->pending;
    is(scalar $late->waiting_for($n), undef, 'a job id nothing in the queue has: not waited for (the verb refuses it)');
    run_once($root);
    is_deeply([ calls($root) ], [ "workload autostart $mac --after-job deadbeef" ], 'it runs');
    my $plain = $late->submit('workload-autostart', $mac);
    ($n) = $late->pending;
    is(scalar $late->waiting_for($n), undef, 'without --after-job: not waited for');
}

{
    # a storage-up that fails still lets the autostart run: the verb is the one to refuse it
    my ($root, $early, $late) = world();
    spit("$root/storage.rc", "1\n");
    my $up = $late->submit('storage-up', $mac);
    my $au = $early->submit('workload-autostart', $mac, '--after-job', $up);
    run_once($root);
    is_deeply([ calls($root) ], [ "storage $mac up --wait 120", "workload autostart $mac --after-job $up" ], 'storage-up failed: the autostart still runs, to refuse itself');
    ok(-f "$root/jobs/failed/$up.result.json", 'and the storage-up result is in failed/ for it to read');
}

{
    # workload-autostart-retry follows the storage-up it names, whatever the order of the files
    my ($root, $early, $late) = world();
    my $up = $late->submit('storage-up', $mac);
    my $rt = $early->submit('workload-autostart-retry', $mac, '--after-job', $up);
    my ($first) = $late->pending;
    like($first, qr/-\Q$rt\E\.json\z/, 'fixture: the retry file is the oldest');
    is(scalar $late->waiting_for($first), $up, 'waiting_for names the storage-up the retry follows');
    run_once($root);
    is_deeply([ calls($root) ], [ "storage $mac up --wait 120", "workload autostart-retry $mac --after-job $up" ], 'the storage-up ran first, then the retry');
}

{
    # a compute host: the autostart (oldest file) is held until the net-up it names has run
    my ($root, $early, $late) = world();
    my $net = $late->submit('net-up', $mac);
    my $au  = $early->submit('workload-autostart', $mac, '--after-net-job', $net);
    my ($first) = $late->pending;
    like($first, qr/-\Q$au\E\.json\z/, 'fixture: the autostart file is the oldest');
    is(scalar $late->waiting_for($first), $net, 'waiting_for names the net-up it follows');
    is(scalar $late->waiting_for(($late->pending)[1]), undef, 'the net-up waits for nothing');
    run_once($root);
    is_deeply([ calls($root) ], [ "node $mac net-up", "workload autostart $mac --after-net-job $net" ], 'the net-up ran first, then the autostart');
    ok(-f "$root/jobs/done/$au.result.json", 'the autostart finished');
}

{
    # a storage host: waits for the net-up, then the storage-up, whatever the order of the files
    my ($root, $early, $late) = world();
    my $net = $late->submit('net-up', $mac);
    my $up  = $late->submit('storage-up', $mac);
    my $au  = $early->submit('workload-autostart', $mac, '--after-net-job', $net, '--after-job', $up);
    my ($first) = $late->pending;
    like($first, qr/-\Q$au\E\.json\z/, 'fixture: the autostart file is the oldest');
    is(scalar $late->waiting_for($first), $net, 'both pending: the net-up is named first');
    run_once($root);
    my @c = calls($root);
    is($c[-1], "workload autostart $mac --after-net-job $net --after-job $up", 'the autostart ran last');
    is(scalar(@c), 3, 'after both');
    is(scalar $late->waiting_for($first), undef, 'nothing is waited for once both are done');
}

{
    # a failed net-up still lets the autostart run, to refuse itself (like the storage-up)
    my ($root, $early, $late) = world();
    spit("$root/net.rc", "1\n");
    my $net = $late->submit('net-up', $mac);
    my $au  = $early->submit('workload-autostart', $mac, '--after-net-job', $net);
    run_once($root);
    is_deeply([ calls($root) ], [ "node $mac net-up", "workload autostart $mac --after-net-job $net" ], 'net-up failed: the autostart still runs, to refuse itself');
    ok(-f "$root/jobs/failed/$net.result.json", 'and the net-up result is in failed/ for it to read');
}

{
    # retry-originated autostart (another host, already up): names the storage-up of the storage host only
    my ($root, $early, $late) = world();
    my $net = $late->submit('net-up', '525400000009');    # some other host's net-up in the queue
    my $au  = $early->submit('workload-autostart', $mac, '--after-job', 'deadbeef', '--on-storage-arrival');
    my ($first) = $late->pending;
    is(scalar $late->waiting_for($first), undef, 'it waits for no net-up that is not its own');
}

done_testing;
