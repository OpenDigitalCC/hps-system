#!/usr/bin/env perl
# IPS-50 (lab fault): a create cut part way (the session died) is finished by create --resume at every cut point. A node model keeps
# what each call leaves on the disk: mirror-create and zvol-create make a volume (idempotent), vm-image-write refuses a disk with
# data unless the write is its own marked write and --resume-own is given (as the node script does), and the seed needs an image.
# Table: each step of the create, cut before it ran and after it ran (its result on the disk, not recorded), each resumed to a
# machine that defines and starts; the image write also cut part way through. A disk that held data before the create is never
# written over, whatever the cut.
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use WorkloadLegs;
use StorageFixture;

package CutCE {
    our @ISA = ('FakeCE');
    # state: vol (volume made), data ('' | 'theirs' | 'image' | 'part'), marker (disk the script's own write began on), seeded
    sub model { my ($s, %o) = @_; $s->{m} = { vol => 0, data => '', marker => '', seeded => 0, defined => 0, %o }; $s->{cut} = undef; return $s }
    sub call {
        my ($self, %c) = @_;
        my ($sc, @a) = ($c{script}, @{ $c{args} // [] });
        my $m = $self->{m};
        my $cut = $self->{cut};
        my $hit = $cut && $cut->{script} eq $sc && !$cut->{spent};
        die "SESSION DIED before $sc\n" if $hit && $cut->{when} eq 'before' && ($cut->{spent} = 1);
        my %r;
        if ($sc eq 'vm-image-write') {
            my ($force, $own) = (scalar(grep { $_ eq '--force' } @a), scalar(grep { $_ eq '--resume-own' } @a));
            my $dev = $a[ (grep { $a[$_] eq '--disk' } 0 .. $#a)[0] + 1 ];
            if ($m->{data} ne '' && !$force && !($own && $m->{marker} eq $dev)) { %r = (rc => 3, stdout => '', stderr => "refused: $dev has data in its first sector; it has been written to already\n") }
            else {
                $m->{marker} = $dev unless $force;
                $m->{data} = 'part';
                push @{ $self->{calls} }, { %c };
                if ($hit && $cut->{when} eq 'during' && ($cut->{spent} = 1)) { die "SESSION DIED during $sc\n" }
                $m->{data} = 'image';
                %r = (rc => 0, stdout => "IMAGE written\n", stderr => '');
            }
        }
        elsif ($sc eq 'mirror-create' || $sc eq 'storage-zvol-create') { $m->{vol} = 1 }
        elsif ($sc eq 'vm-seed-write') { %r = (rc => 3, stdout => '', stderr => "no root filesystem\n") unless $m->{data} eq 'image'; $m->{seeded} = 1 unless %r }
        elsif ($sc eq 'vm-define') { $m->{defined} = 1 }
        my $res = %r ? do { push @{ $self->{calls} }, { %c } unless $sc eq 'vm-image-write' && $r{rc} == 0; { stdout => '', stderr => '', %r } } : $self->SUPER::call(%c);
        die "SESSION DIED after $sc\n" if $hit && $cut->{when} eq 'after' && ($cut->{spent} = 1);
        return $res;
    }
}

sub fixture {
    my %o = @_;
    my $f = WorkloadLegs::setup();
    bless $f->{ce}, 'CutCE';
    $f->{ce}->model(%o);
    return $f;
}
sub rec { my ($f) = @_; return WorkloadLegs::rec($f) }
sub tried { my ($f, $code) = @_; my $ok = eval { $code->(); 1 }; return $ok ? undef : (ref $@ ? $@->message : "$@") }
sub done { my ($f) = @_; return join ',', @{ rec($f)->{done} // [] } }

my @steps = qw(image-fetch mirror-create vm-image-write vm-seed-write net-bridge-ensure vm-define);
my @cuts;
for my $s (@steps) {
    push @cuts, [ $s, 'before' ], [ $s, 'after' ];
}
push @cuts, [ 'vm-image-write', 'during' ];

for my $c (@cuts) {
    my ($step, $when) = @$c;
    my $f = fixture();
    my $wl = $f->{wl}->();
    $f->{ce}{cut} = { script => $step, when => $when };
    my $e = tried($f, sub { $wl->run('create', 't0') });
    like($e, qr/SESSION DIED $when $step/, "cut $when $step: the create died there");
    is(rec($f)->{state}, 'creating', "cut $when $step: the record says creating");
    $f->{ce}{cut} = undef;
    $f->{ce}{calls} = [];
    my $r;
    $e = tried($f, sub { $r = $wl->run('create', 't0', resume => 1) });
    is($e, undef, "cut $when $step: create --resume finishes") or diag $e;
    is(rec($f)->{state}, 'created', "cut $when $step: the machine is created");
    ok($f->{ce}{m}{defined} && $f->{ce}{m}{seeded} && $f->{ce}{m}{data} eq 'image', "cut $when $step: defined, seeded, the whole image on the disk");
    $e = tried($f, sub { $wl->run('start', 't0') });
    is($e, undef, "cut $when $step: the machine starts") or diag $e;
    ok((grep { $_ eq 'vm-start' } $f->{ce}->scripts), "cut $when $step: vm-start was called");
    # the flag is passed on the resume only when the record says the image write was the step being attempted
    my @own = grep { $_->{script} eq 'vm-image-write' && grep { $_ eq '--resume-own' } @{ $_->{args} } } $f->{ce}->calls;
    is(scalar(@own), ($step eq 'vm-image-write' ? 1 : 0), "cut $when $step: --resume-own " . ($step eq 'vm-image-write' ? 'on the image write' : 'not passed'));
}

# the image write cut during or after: the resume writes it again with --resume-own, once, and says so
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $f->{ce}{cut} = { script => 'vm-image-write', when => 'during' };
    tried($f, sub { $wl->run('create', 't0') });
    $f->{ce}{cut} = undef;
    $f->{ce}{calls} = [];
    my $r = $wl->run('create', 't0', resume => 1);
    my @w = grep { $_->{script} eq 'vm-image-write' } $f->{ce}->calls;
    is(scalar(@w), 1, 'one image write on the resume') or diag join(' | ', map { join(' ', $_->{script}, @{ $_->{args} }) } @w);
    ok((grep { $_ eq '--resume-own' } @{ $w[0]{args} }), 'with --resume-own');
    ok(!(grep { $_ eq '--force' } @{ $w[0]{args} }), 'never --force');
    like(join("\n", @{ $r->{notes} }), qr/vm-image-write of t0-vm is made again.*cut during it.*this create's own/, 'the resume says what it did');
}

# the volume is not on this create's record (a kept disk attached, or a record from another create): the write's own mark is not enough, no flag
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $f->{ce}{cut} = { script => 'vm-image-write', when => 'before' };
    tried($f, sub { $wl->run('create', 't0') });
    $f->{ce}{cut} = undef;
    my $rec = rec($f);
    $rec->{done} = [ grep { !/\Amirror:/ } @{ $rec->{done} } ];
    $f->{reg}->cluster_set('lab', 'workload_t0', $rec);
    $f->{ce}{calls} = [];
    tried($f, sub { $wl->run('create', 't0', resume => 1) });
    ok(!(grep { grep { $_ eq '--resume-own' } @{ $_->{args} } } grep { $_->{script} eq 'vm-image-write' } $f->{ce}->calls), 'the root volume not on the record as made by this create: no --resume-own');
}

# the record does not say the image write was being attempted (it was never reached): the write is the plain one, no flag
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $f->{ce}{cut} = { script => 'vm-image-write', when => 'before' };
    tried($f, sub { $wl->run('create', 't0') });
    $f->{ce}{cut} = undef;
    my $rec = rec($f);
    delete $rec->{attempting};
    $f->{reg}->cluster_set('lab', 'workload_t0', $rec);
    $f->{ce}{calls} = [];
    tried($f, sub { $wl->run('create', 't0', resume => 1) });
    ok(!(grep { grep { $_ eq '--resume-own' } @{ $_->{args} } } grep { $_->{script} eq 'vm-image-write' } $f->{ce}->calls), 'no attempt on record for the image write: no --resume-own');
}

# a plain create that finished never passes the flag
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    $wl->run('create', 't0');
    ok(!(grep { grep { $_ eq '--resume-own' || $_ eq '--force' } @{ $_->{args} } } grep { $_->{script} eq 'vm-image-write' } $f->{ce}->calls), 'an uncut create passes neither flag');
}

# data that was on the disk before this create: refused, never written over, with or without a cut
for my $cut ('', 'before', 'after') {
    my $f = fixture(data => 'theirs');
    my $wl = $f->{wl}->();
    $f->{ce}{cut} = { script => 'vm-image-write', when => $cut } if $cut;
    my $e = tried($f, sub { $wl->run('create', 't0') });
    like($e, qr/first sector|SESSION DIED/, "their data" . ($cut ? ", cut $cut the write" : '') . ': the create does not go on');
    $f->{ce}{cut} = undef;
    $e = tried($f, sub { $wl->run('create', 't0', resume => 1) });
    like($e, qr/first sector/, 'a resume is refused by vm-image-write: ' . ($cut || 'no cut'));
    is($f->{ce}{m}{data}, 'theirs', 'and their data is still on the disk');
    ok(!(grep { $_->{script} eq 'vm-image-write' && grep { $_ eq '--force' } @{ $_->{args} } } $f->{ce}->calls), 'no write was ever forced');
    unlike(done($f), qr/write:/, 'the write is not recorded');
}

# a kept disk attached (made before this create): its volume is not this create's own, so no resume-own is ever passed
{
    my $f = fixture();
    my $wl = $f->{wl}->();
    my $e = tried($f, sub { $wl->run('create', 't0', dry_run => 1) });
    is($e, undef, 'dry run of the plain create');
    ok(!(grep { grep { $_ eq '--resume-own' } @{ $_->{args} } } $f->{ce}->calls), 'a plan with nothing cut passes no --resume-own');
}

done_testing;
