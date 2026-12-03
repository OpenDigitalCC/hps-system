#!/usr/bin/env perl
# A create that fails part way leaves a record that names the failed step, and a plain
# retry of create (no --resume) finishes it (the lab's nested cluster, 2 December 2026:
# nt1-ips stayed `creating` after vm-define was refused, and the build script needed a
# "resume of creating" step).
use strict;
use warnings;
use Test::More;
use JSON::PP;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

sub err_of { my ($code) = @_; eval { $code->(); 1 } and return undef; return $@ }
sub script_list { my ($f) = @_; return map { "$_->{script}" } $f->{ce}->calls }
sub rec { my ($f, $n) = @_; return $f->{reg}->cluster_get_json('lab', "workload_$n") }

#--- vm-define refused (exit 3): the record names step and script, create again finishes
{
    my $f = StorageFixture::setup_workload();
    my $wl = $f->{wl}->();
    $f->{ce}{rc}{'vm-define'} = 3;
    my $e = err_of(sub { $wl->run('create', 't0') });
    is($e->kind, 'refused', 'create refused by the node: refused');
    my $r = rec($f, 't0');
    is($r->{state}, 'creating', 'the state is still creating (start refuses it, create continues it)');
    my $cf = $r->{create_failed};
    is(ref $cf, 'HASH', 'the record carries create_failed') or diag explain $r;
    is($cf->{script}, 'vm-define', 'it names the script');
    is($cf->{key}, 'define:t0-app', 'it names the step key');
    like($cf->{step}, qr/\A\d+\z/, 'and the step number');
    cmp_ok($cf->{of}, '>=', $cf->{step}, 'out of the steps of the plan');
    like($cf->{error}, qr/vm-define exited 3/, 'and the error line');
    like($cf->{at}, qr/\S/, 'and the time');

    $e = err_of(sub { $wl->run('start', 't0') });
    like($e->message, qr/not fully created \(state creating\)/, 'start is refused');
    like($e->message, qr/the create stopped at step \d+\/\d+ \(vm-define\)/, 'and the refusal names the step');
    my $st = $wl->run('status', 't0');
    is($st->{create_failed}{script}, 'vm-define', 'status carries the failed step');

    # a plain retry (no --resume) finishes the create
    delete $f->{ce}{rc}{'vm-define'};
    $f->{ce}{calls} = [];
    my $res = eval { $wl->run('create', 't0') };
    ok($res && $res->{ok}, 'create again, without --resume, finishes') or diag $@;
    $r = rec($f, 't0');
    is($r->{state}, 'created', 'state created');
    ok(!exists $r->{create_failed}, 'create_failed is gone');
    is_deeply([ grep { $_ eq 'storage-zvol-create' || $_ eq 'mirror-create' } script_list($f) ], [ 'storage-zvol-create', 'mirror-create' ],
        'only the second VM was built again (the first VM steps already done are skipped)') or diag join ' ', script_list($f);
}

#--- a node call that fails (exit 1): the same record, kind failed; --resume still works
{
    my $f = StorageFixture::setup_workload();
    my $wl = $f->{wl}->();
    $f->{ce}{rc}{'mirror-create'} = 1;
    my $e = err_of(sub { $wl->run('create', 't0') });
    is($e->kind, 'failed', 'a failing node call: failed');
    is(rec($f, 't0')->{create_failed}{script}, 'mirror-create', 'names mirror-create');
    delete $f->{ce}{rc}{'mirror-create'};
    my $res = $wl->run('create', 't0', resume => 1);
    ok($res->{ok}, '--resume finishes it as well');
    ok(!exists rec($f, 't0')->{create_failed}, 'create_failed gone');
}

#--- a failure of the retry replaces the mark, a created workload is refused as before
{
    my $f = StorageFixture::setup_workload();
    my $wl = $f->{wl}->();
    $f->{ce}{rc}{'vm-define'} = 3;
    err_of(sub { $wl->run('create', 't0') });
    my $first = rec($f, 't0')->{create_failed};
    err_of(sub { $wl->run('create', 't0') });
    is(rec($f, 't0')->{create_failed}{script}, 'vm-define', 'a second failure is recorded again');
    delete $f->{ce}{rc}{'vm-define'};
    $wl->run('create', 't0');
    my $e = err_of(sub { $wl->run('create', 't0') });
    like($e->message, qr/already exists \(state created\)/, 'create of a created workload is still refused');
    $e = err_of(sub { $wl->run('create', 't0', resume => 1) });
    like($e->message, qr/already created.*nothing to resume/, 'and so is --resume');
}

done_testing;
