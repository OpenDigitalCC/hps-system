#!/usr/bin/env perl
# A tenant's forwarded syslog (docs/LOGGING.md "A tenant's forwarded lines"): the cluster key
# syslog_tenant_forwarders and its validation, the host-name rule of the directory, hps-log tenant
# (the filters, the redaction, the exit codes, through the module and the CLI) and the rotation,
# compression and pruning of tenant/<tenant>/<host>/<date>.log. A temp log tree and a temp registry.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IO::Compress::Gzip qw(gzip $GzipError);
use JSON::PP;
use POSIX qw(tzset);
use Time::Local qw(timegm);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl";
use HPS::ClusterConfig;
use HPS::Log;
use HPS::LogRotate;
use HPS::Registry;

$ENV{TZ} = 'UTC';
tzset();

my $base = tempdir(CLEANUP => 1);
my $logd = "$base/log";
my $bin  = "$Bin/../bin/hps-log";
$ENV{HPS_CONFIG_BASE}     = $base;
$ENV{HPS_SYSTEM_REGISTRY} = "$base/system.db";

sub spew { my ($f, @l) = @_; make_path($f =~ s{/[^/]+\z}{}r); open(my $fh, '>', $f) or die "$f: $!"; print {$fh} map { "$_\n" } @l; close $fh }
sub ls { my $d = shift; my @f; my $w; $w = sub { my $p = shift; opendir(my $dh, $p) or return; for my $n (sort grep { !/\A\.\.?\z/ } readdir $dh) { my $q = "$p/$n"; -d $q ? $w->($q) : push @f, $q =~ s{\A\Q$d\E/}{}r } }; $w->($d); return @f }
sub tl { my ($t, $host, $msg, $day) = @_; return "Dec  ${\ ($day // 3)} $t 172.31.199.1 [$host] app[7]: $msg" }

#--- the key ----------------------------------------------------------------------------------
my $q = HPS::ClusterConfig::question('syslog_tenant_forwarders');
ok($q, 'the key is in the catalogue');
is($q->{rule}, 'tenantfwd', '... with its own rule');
ok(!$q->{required}, '... optional');
sub bad { my $v = shift; return HPS::ClusterConfig::validate_value($q, $v) }
is(bad(''), undef, 'key: empty (none) is valid');
is(bad('172.31.199.1=acme'), undef, 'key: one forwarder');
is(bad('172.31.199.1=acme, 172.31.199.2=beta-2'), undef, 'key: several, comma and space');
is(bad("172.31.199.1=acme 172.31.199.2=beta"), undef, 'key: several, space only');
like(bad('172.31.199.1'), qr/not <address>=<tenant>/, 'key: no tenant is refused');
like(bad('acme=172.31.199.1'), qr/not an IPv4 address/, 'key: the two the wrong way round is refused');
like(bad('172.31.199.300=acme'), qr/not an IPv4 address/, 'key: an octet over 255 is refused');
like(bad('127.0.0.1=acme'), qr/loopback/, 'key: loopback is refused (the boot server\'s own lines are not a tenant\'s)');
like(bad('0.0.0.0=acme'), qr/loopback, 0\.0\.0\.0/, 'key: 0.0.0.0 is refused');
like(bad('255.255.255.255=acme'), qr/broadcast/, 'key: broadcast is refused');
like(bad('172.31.199.1=Acme'), qr/tenant 'Acme' must be/, 'key: an upper-case tenant is refused');
like(bad('172.31.199.1=../x'), qr/tenant '\.\.\/x' must be/, 'key: a tenant that is a path is refused');
like(bad('172.31.199.1=-acme'), qr/must be 1 to 32/, 'key: a tenant that starts with a dash is refused');
like(bad('172.31.199.1=' . ('a' x 33)), qr/must be 1 to 32/, 'key: a tenant of 33 characters is refused');
is(bad('172.31.199.1=' . ('a' x 32)), undef, 'key: a tenant of 32 characters is valid');
like(bad('172.31.199.1=acme,172.31.199.1=beta'), qr/named twice/, 'key: an address twice is refused');
like(bad('172.31.199.1=a=b'), qr/not <address>=<tenant>/, 'key: two equals signs are refused');
like(bad(join ',', map { "172.31.199.$_=t$_" } 1 .. 17), qr/more than 16/, 'key: 17 forwarders are refused');
is(bad(join ',', map { "172.31.199.$_=t$_" } 1 .. 16), undef, 'key: 16 forwarders are valid');
my ($pairs) = HPS::ClusterConfig::tenant_forwarders('172.31.199.1=acme 172.31.199.2=beta');
is_deeply($pairs, [ [ '172.31.199.1', 'acme' ], [ '172.31.199.2', 'beta' ] ], 'tenant_forwarders: the pairs in order');

#--- the directory name of a host -------------------------------------------------------------
is(HPS::Log::tenant_host('Web01'), 'web01', 'host: lower-cased');
is(HPS::Log::tenant_host('web01.lab.example'), 'web01.lab.example', 'host: dots inside are kept');
is(HPS::Log::tenant_host('my_host-2'), 'my_host-2', 'host: underscore and dash');
for my $h ('..', '.', '.hidden', '../../etc', 'a/b', '/etc/passwd', 'a b', "a\nb", "a\0b", '-rf', '', 'hé', "caf\x{e9}", 'a;b', 'a$(x)', 'x' x 64) {
    is(HPS::Log::tenant_host($h), 'unsafe', 'host: ' . (length $h > 20 ? 'a name of ' . length($h) . ' characters' : '"' . ($h =~ s/\n/\\n/gr =~ s/\0/\\0/gr) . '"') . ' is unsafe');
}
is(HPS::Log::tenant_host('x' x 63), 'x' x 63, 'host: 63 characters is the longest kept');
is(HPS::Log::tenant_host(undef), 'unsafe', 'host: none is unsafe');

#--- hps-log tenant (the module) ----------------------------------------------------------------
my $now = timegm(0, 0, 12, 3, 11, 2026);    # 2026-12-03 12:00:00
spew("$logd/tenant/acme/web01/2026-12-03.log",
    tl('10:00:00', 'web01', 'started'),
    tl('10:05:00', 'web01', 'disk error on sda'),
    tl('10:06:00', 'web01', 'login with password=hunter2'),
    tl('11:00:00', 'web01', 'timed out talking to db'),
);
spew("$logd/tenant/acme/web01/2026-12-02.log", tl('23:00:00', 'web01', 'yesterday line', 2));
spew("$logd/tenant/acme/db01/2026-12-03.log",
    tl('10:02:00', 'db01', 'started'),
    tl('10:30:00', 'db01', 'checkpoint'),
);
spew("$logd/tenant/beta/x/2026-12-03.log", tl('10:00:00', 'x', 'beta line'));
spew("$logd/events.log", '2026-12-03T10:00:00Z ips.lab HPS-EVENT pri=info kind=service subject=x state=started hps: up');
spew("$logd/172.31.199.1/2026-12-03.log", tl('10:00:00', 'web01', 'must not be read by tenant'));

my $log = HPS::Log->new(log_dir => $logd, tenants => [ 'acme', 'beta', 'nofiles' ], now => $now);
my $r = $log->tenant_log('acme', lines => 100);
is($r->{target}, 'tenant', 'tenant: the target');
is($r->{tenant}, 'acme', 'tenant: its name');
is_deeply($r->{hosts}, [ 'db01', 'web01' ], 'tenant: the hosts read, sorted');
is($r->{count}, 7, 'tenant: every line of every host and day');
is(join(',', map { $_->{epoch} } @{ $r->{lines} }), join(',', sort { $a <=> $b } map { $_->{epoch} } @{ $r->{lines} }), 'tenant: merged by time, newest last');
is($r->{lines}[0]{message}, 'yesterday line', 'tenant: the older day comes first');
is_deeply([ sort keys %{ { map { $_->{source} => 1 } @{ $r->{lines} } } } ], [ 'tenant/acme/db01', 'tenant/acme/web01' ], 'tenant: the source of a line is its tenant and host');
ok((grep { $_->{message} =~ /beta line|must not be read/ } @{ $r->{lines} }) == 0, 'tenant: nothing of another tenant, of the views or of the forwarder\'s address directory');
is($r->{redacted}, 1, 'tenant: the redaction counts the line it withheld');
my ($red) = grep { $_->{redacted} } @{ $r->{lines} };
is($red->{message}, '[redacted]', 'tenant: a line that names a secret is withheld, as in every other view');
ok(!grep({ ($_->{message} // '') =~ /hunter2/ } @{ $r->{lines} }), 'tenant: ... and its text is nowhere in the result');
is($r->{hosts_capped}, JSON::PP::false(), 'tenant: not capped');

$r = $log->tenant_log('acme', host => 'WEB01', lines => 100);
is($r->{count}, 5, 'tenant --host: one host (the name is lower-cased as it is filed)');
is_deeply($r->{hosts}, ['web01'], 'tenant --host: that host only');
$r = $log->tenant_log('acme', lines => 2);
is($r->{count}, 2, 'tenant --lines: the newest N');
is($r->{lines}[1]{message}, 'timed out talking to db', 'tenant --lines: ... the newest last');
$r = $log->tenant_log('acme', lines => 100, grep => 'checkpoint');
is($r->{count}, 1, 'tenant --grep: one word');
$r = $log->tenant_log('acme', lines => 100, 'min_level' => 'warning');
is($r->{count}, 2, 'tenant --min-level warning: the error and the warning, never the redacted line');
$r = $log->tenant_log('acme', lines => 100, since => '90m');
is($r->{count}, 2, 'tenant --since: only the last 90 minutes (the day file of yesterday is not read)');
$r = $log->tenant_log('acme', lines => 100, grep => 'redacted');
is($r->{count}, 1, 'tenant --grep is matched after redaction');

sub err_of { my ($code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : $@ }
my $e = err_of(sub { $log->tenant_log('gamma') });
ok($e && $e->kind eq 'notfound', 'tenant with no forwarder: notfound (exit 4)');
like($e->message, qr/no forwarder is named for tenant gamma/, '... and says so');
$e = err_of(sub { $log->tenant_log('nofiles') });
ok($e && $e->kind eq 'notfound', 'tenant with a forwarder and no lines directory: notfound (exit 4)');
like($e->message, qr/no lines of tenant nofiles yet/, '... and says so');
$e = err_of(sub { $log->tenant_log('acme', host => 'nosuch') });
ok($e && $e->kind eq 'notfound', 'tenant --host with no such host directory: notfound');
$e = err_of(sub { $log->tenant_log('acme', host => '../beta/x') });
ok($e && $e->kind eq 'usage', 'tenant --host that is a path: usage, never a path built from it');
$e = err_of(sub { $log->tenant_log('acme', host => '..') });
ok($e && $e->kind eq 'usage', 'tenant --host ..: usage');
$e = err_of(sub { $log->tenant_log('../beta') });
ok($e && $e->kind eq 'usage', 'tenant name that is a path: usage');
$e = err_of(sub { $log->tenant_log('Acme') });
ok($e && $e->kind eq 'usage', 'tenant name in upper case: usage');
$e = err_of(sub { $log->tenant_log('acme', lines => 501) });
ok($e && $e->kind eq 'usage', 'tenant --lines over 500: usage, the limits of the other verbs');
$e = err_of(sub { $log->tenant_log('acme', grep => 'two words') });
ok($e && $e->kind eq 'usage', 'tenant --grep with a space: usage');
my $unk = HPS::Log->new(log_dir => $logd, tenants => undef, now => $now);
$e = err_of(sub { $unk->tenant_log('acme') });
ok($e && $e->kind eq 'failed', 'tenant when the key cannot be read: failed (never "no lines")');

# a symlinked host directory is not followed; the read of hosts is bounded
symlink("$logd/tenant/beta/x", "$logd/tenant/acme/linked") or die;
$r = $log->tenant_log('acme', lines => 100);
is_deeply($r->{hosts}, [ 'db01', 'web01' ], 'tenant: a symlinked host directory is not followed');
make_path(map { "$logd/tenant/many/h$_" } 1 .. 205);
spew("$logd/tenant/many/h1/2026-12-03.log", tl('10:00:00', 'h1', 'one'));
my $many = HPS::Log->new(log_dir => $logd, tenants => ['many'], now => $now);
$r = $many->tenant_log('many');
is($r->{hosts_capped}, JSON::PP::true(), 'tenant: more than 200 host directories are capped and the result says so');
ok(@{ $r->{hosts} } <= 200, 'tenant: at most 200 host directories are read');

#--- the CLI -------------------------------------------------------------------------------------
my $reg = HPS::Registry->new(config_base => $base, system_registry => "$base/system.db", lock_timeout => 1);
make_path("$base/clusters/lab/cluster.db", "$base/clusters/lab/hosts");
$reg->system_set('ACTIVE_CLUSTER', 'lab');
sub run {
    my @args = @_;
    local $ENV{HPS_LOG} = $logd;
    my $out = "$base/out.$$";
    my $err = "$base/err.$$";
    system("$^X $bin " . join(' ', map { "'$_'" } @args) . " > $out 2> $err");
    my $rc = $? >> 8;
    my ($o, $er) = map { open(my $fh, '<', $_) or return ''; local $/; my $t = <$fh>; $t } ($out, $err);
    return ($rc, $o, $er);
}
my ($rc, $out, $err) = run('tenant', 'acme');
is($rc, 4, 'cli tenant with the key unset (no forwarder): exit 4') or diag $err;
$reg->cluster_set('lab', 'syslog_tenant_forwarders', '172.31.199.1=acme, 172.31.199.9=nofiles');
($rc, $out, $err) = run('tenant', 'acme', '--lines', '3');
is($rc, 0, 'cli tenant: exit 0') or diag $err;
like($out, qr/\A\S+Z info    web01 app: /m, 'cli tenant: the lines in the common form') or diag $out;
is(scalar(() = $out =~ /\n/g), 3, 'cli tenant --lines 3: three lines');
unlike($out, qr/hunter2/, 'cli tenant: the secret is not printed');
($rc, $out) = run('tenant', 'acme', '--host', 'db01', '--json', '--lines', '100');
is($rc, 0, 'cli tenant --host --json: exit 0');
my $j = decode_json($out);
is($j->{count}, 2, 'cli tenant --json: the two lines of the host');
is($j->{tenant}, 'acme', 'cli tenant --json: the tenant');
($rc, $out, $err) = run('tenant', 'gamma');
is($rc, 4, 'cli tenant with no forwarder: exit 4');
like($err, qr/no forwarder is named for tenant gamma/, 'cli: ... and says so');
($rc, $out, $err) = run('tenant', 'nofiles');
is($rc, 4, 'cli tenant with a forwarder and no lines directory: exit 4');
($rc) = run('tenant');
is($rc, 2, 'cli tenant with no name: usage');
($rc) = run('tenant', 'acme', 'beta');
is($rc, 2, 'cli tenant with two names: usage');
($rc, $out, $err) = run('tenant', 'acme', '--host', '../x');
is($rc, 2, 'cli tenant --host with a path: usage');
($rc, $out, $err) = run('ips', '--host', 'web01');
is($rc, 2, 'cli: --host belongs to tenant only (usage)');
like($err, qr/--host is an option of tenant only/, 'cli: ... and says so');
($rc) = run('events', 'acme');
is($rc, 2, 'cli: the other verbs take no tenant name');

#--- rotation, compression, pruning ---------------------------------------------------------------
my $rnow = timegm(0, 0, 3, 13, 10, 2026);    # 2026-11-13 03:00:00
my $rd = "$base/rot";
for my $f ('tenant/acme/web01/2026-11-13.log', 'tenant/acme/web01/2026-11-12.log', 'tenant/acme/web01/2026-11-01.log',
    'tenant/acme/db01/2026-11-02.log.gz', 'tenant/beta/h/2026-10-01.log', 'tenant/acme/web01/notes.txt',
    'tenant/acme/web01/deeper/2026-10-01.log', '10.0.0.5/2026-11-12.log', 'ips/hps/2026-11-12.log') {
    spew("$rd/$f", "Nov 12 10:00:00 10.0.0.9 [web01] app: line");
}
utime($rnow - 7200, $rnow - 7200, "$rd/$_") or die $_ for qw(tenant/acme/web01/2026-11-13.log tenant/acme/web01/2026-11-12.log tenant/acme/web01/2026-11-01.log tenant/beta/h/2026-10-01.log tenant/acme/web01/deeper/2026-10-01.log 10.0.0.5/2026-11-12.log ips/hps/2026-11-12.log);
my $rot = HPS::LogRotate->new(log_dir => $rd, now => $rnow, hup => sub { 1 }, keep => { other => 7 });
my @paths = sort map { $_->{path} =~ s{\A\Q$rd\E/}{}r } $rot->files;
ok((grep { $_ eq 'tenant/acme/web01/2026-11-12.log' } @paths), 'files: a tenant day file is found, three levels down');
ok((grep { $_ eq 'tenant/acme/db01/2026-11-02.log.gz' } @paths), 'files: a compressed tenant day file is found');
ok(!(grep { /notes\.txt|deeper/ } @paths), 'files: a file that is not a day file, and a level deeper, are not entered');
ok((grep { $_ eq '10.0.0.5/2026-11-12.log' } @paths) && (grep { $_ eq 'ips/hps/2026-11-12.log' } @paths), 'files: the other trees as before');

my ($c, $ce) = $rot->compress;
is_deeply($ce, [], 'compress: no error');
my %c = map { ($_ =~ s{\A\Q$rd\E/}{}r) => 1 } @$c;
ok($c{'tenant/acme/web01/2026-11-12.log'} && $c{'tenant/acme/web01/2026-11-01.log'}, 'compress: the tenant day files of earlier days are gzipped');
ok(!$c{'tenant/acme/web01/2026-11-13.log'}, 'compress: today\'s tenant day file is never touched');
ok(-f "$rd/tenant/acme/web01/2026-11-12.log.gz" && !-e "$rd/tenant/acme/web01/2026-11-12.log", 'compress: the .gz is there and the plain file gone');

my ($p, $pe) = $rot->prune;
is_deeply($pe, [], 'prune: no error');
my %p = map { ($_ =~ s{\A\Q$rd\E/}{}r) => 1 } @$p;
ok($p{'tenant/acme/web01/2026-11-01.log.gz'}, 'prune: a tenant day file older than log_retention_days is deleted');
ok($p{'tenant/acme/db01/2026-11-02.log.gz'}, 'prune: ... a compressed one too (the 7 day key, not a view\'s)');
ok($p{'tenant/beta/h/2026-10-01.log.gz'}, 'prune: ... and another tenant\'s');
ok(!-d "$rd/tenant/beta", 'prune: the directories left empty go with them, up to tenant/<tenant>');
ok(!-d "$rd/tenant/acme/db01", 'prune: ... the host directory too');
ok(-f "$rd/tenant/acme/web01/2026-11-12.log.gz" && -f "$rd/tenant/acme/web01/2026-11-13.log", 'prune: files inside the retention stay');
ok(-f "$rd/tenant/acme/web01/notes.txt" && -f "$rd/tenant/acme/web01/deeper/2026-10-01.log", 'prune: what is not a day file is left alone');
ok(-d "$rd/tenant/acme/web01" && -d "$rd/tenant/acme", 'prune: a directory that still holds files stays');

my $r2 = $rot->run_once(force => 1);
is_deeply($r2->{errors}, [], 'run_once: no error with a tenant tree');

# the reader reads what the rotation compressed
my $gl = HPS::Log->new(log_dir => $rd, tenants => ['acme'], now => $rnow);
my $gr = $gl->tenant_log('acme', lines => 10);
ok($gr->{count} >= 1, 'tenant: reads the gzipped day files the rotation made');

done_testing;
