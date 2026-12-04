#!/usr/bin/env perl
# bin/hps-workload migrate as the command line shows it: usage (2), the refusals (3, nothing changed), the help text, and
# that --to, --cold and --no-migrate are accepted only where they belong. The nodes are the hps-run shim of the fixtures
# (every vm-status says running, vm-compat says nothing usable), so a migration that goes through is covered in process (t/390).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use MoveFixture;

my ($f, $wl, $sim) = MoveFixture::setup();
my ($tmp, $env) = @$f{qw(tmp env)};
local @ENV{ keys %$env } = values %$env;
MoveFixture::tdefine($wl, 'web');
$wl->run('create', 'web');
$wl->run('start', 'web');
my $js = JSON::PP->new->canonical;
sub cli { return TenantFixture::run_cli($tmp, 'hps-workload', [@_]) }
sub state { return $js->encode([ MoveFixture::def_of($wl, 'web'), MoveFixture::rec_of($f, 'web'), MoveFixture::exports_of($f, 'sch-001') ]) }
my $before = state();

for my $c ([ ['migrate'], 'no name' ], [ [ 'migrate', 'web', 'extra' ], 'an extra argument' ], [ [ 'migrate', 'web', '--to' ], '--to with no host' ],
    [ [ 'migrate', 'web', '--force' ], '--force' ], [ [ 'migrate', 'web', '--vm', 'web-vm' ], '--vm' ], [ [ 'migrate', 'web', '--include-nodes' ], '--include-nodes' ],
    [ [ 'move', 'web', '--cold' ], '--cold on move' ], [ [ 'start', 'web', '--no-migrate' ], '--no-migrate on start' ], [ [ 'start', 'web', '--migrate' ], '--migrate on start' ], [ [ 'drain', 'ca', '--migrate', '--no-migrate' ], '--migrate with --no-migrate' ],
    [ [ 'migrate', 'web', '--no-migrate' ], '--no-migrate on migrate' ], [ [ 'drain', 'ca', '--cold' ], '--cold on drain' ]) {
    my ($args, $what) = @$c;
    my ($rc, $out, $err) = cli(@$args);
    is($rc, 2, "usage (2): $what") or diag $err;
}
my ($rc, $out, $err) = cli('--help');
like($err, qr/hps-workload migrate <name> \[--to <host>\] \[--cold\] \[--dry-run\] \[--json\]/, 'the usage lists migrate');
like($err, qr/hps-workload drain\s+<host> \[--include-nodes\] \[--migrate \| --no-migrate\]/, 'and drain\'s --no-migrate');
like($err, qr/migrate takes a RUNNING workload whose disks are all on storage hosts to another compute host, with a pause/, 'the help says what it is');
unlike($err, qr/live migration is\s+not built/, 'and no longer says live migration is not built');

($rc, $out, $err) = cli('migrate', 'ghost', '--to', 'cb');
is($rc, 3, 'no record: exit 3');
like($err, qr/workload 'ghost' has not been created/, 'says why');
($rc, $out, $err) = cli('migrate', 'web', '--to', 'nohost');
is($rc, 3, '--to a host not in the registry: 3');
($rc, $out, $err) = cli('migrate', 'web', '--to', 'ca');
is($rc, 3, '--to the current host: 3');
($rc, $out, $err) = cli('migrate', 'web', '--to', 'cb');
is($rc, 3, 'a destination whose answer to vm-compat is no use: refused (3)') or diag $err;
like($err, qr/nothing was changed/, 'and says nothing was changed');
is($out, '', 'nothing on stdout');
is(state(), $before, 'nothing changed');
($rc, $out, $err) = cli('migrate', 'web', '--to', 'cb', '--dry-run', '--json');
is($rc, 3, 'a dry run is refused for the same reason');
done_testing;
