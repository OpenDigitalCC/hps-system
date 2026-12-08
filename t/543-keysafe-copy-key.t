#!/usr/bin/env perl
# HPS::Keysafe copy_key and same_key (hps-storage adopt-pool): a key of one host stored as the key of
# another, with the permission checks of the other writes, and never shown.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin qw($Bin);
use lib "$Bin/../lib/perl", "$Bin/lib";
use StorageFixture;

my ($A, $B, $C) = ('525400000001', '525400000002', '525400000003');
sub err_of { my $c = shift; eval { $c->(); 1 } and return; return $@ }
sub slurp { open(my $h, '<:raw', $_[0]) or die "$_[0]: $!"; local $/; return scalar <$h> }
sub fresh {
    my $f = StorageFixture::setup();
    my @syncs;
    $f->{ks} = HPS::Keysafe->new(registry => $f->{reg}, state_sync => sub { push @syncs, [ @_[1, 2] ] });
    $f->{syncs} = \@syncs;
    $f->{ks}->get_or_create_key($A, 'enc');
    @syncs = ();
    return $f;
}

# --- a copy
{
    my $f = fresh();
    my $ks = $f->{ks};
    my $dir = $ks->dir;
    my $r = $ks->copy_key($A, $B, 'enc');
    is($r, 'copied', 'copied');
    ok($ks->has_key($B, 'enc'), 'the target holds a key');
    ok($ks->same_key($A, $B, 'enc'), 'the same one');
    is(slurp("$dir/$A/enc.key"), slurp("$dir/$B/enc.key"), 'byte for byte');
    is(sprintf('%04o', (stat "$dir/$B/enc.key")[2] & 07777), '0600', 'the file is 0600');
    is(sprintf('%04o', (stat "$dir/$B")[2] & 07777), '0700', 'the host directory is 0700');
    is(scalar(@{ $f->{syncs} }), 1, 'the copy is confirmed to the other disk hosts as a new key is');
    like($f->{syncs}[0][1], qr{\Q$B\E/enc\.key\.pending\z}, 'for the new file');
    ok($ks->has_key($A, 'enc'), 'the source keeps its key');
    opendir(my $d, "$dir/$B") or die;
    is_deeply([ sort grep { !/^\.\.?\z/ } readdir $d ], ['enc.key'], 'nothing else in the target directory');
    is($ks->copy_key($A, $B, 'enc'), 'same', 'a second copy finds the key there');
    is(scalar(@{ $f->{syncs} }), 1, 'and confirms nothing new');
    is_deeply([ $ks->list($B) ], ['enc'], 'listed');
}

# --- refusals
{
    my $f = fresh();
    my $ks = $f->{ks};
    my $dir = $ks->dir;
    my $e = err_of(sub { $ks->copy_key($B, $C, 'enc') });
    is($e && $e->kind, 'notfound', 'a source without the key');
    ok(!$ks->has_key($C, 'enc'), 'nothing made');
    $ks->get_or_create_key($B, 'enc');
    $e = err_of(sub { $ks->copy_key($A, $B, 'enc') });
    is($e && $e->kind, 'refused', 'a target that holds another key is refused');
    unlike($e ? $e->message : '', qr/[0-9a-f]{32}/, 'the message names no key');
    ok(!$ks->same_key($A, $B, 'enc'), 'and the keys differ');
    $e = err_of(sub { $ks->copy_key($A, $A, 'enc') });
    is($e && $e->kind, 'usage', 'a host to itself');
    $e = err_of(sub { $ks->copy_key($A, $C, '../x') });
    is($e && $e->kind, 'usage', 'a bad name');
    $e = err_of(sub { $ks->copy_key($A, 'not-a-mac', 'enc') });
    is($e && $e->kind, 'usage', 'a bad MAC');
    ok(!$ks->same_key($A, $C, 'enc'), 'same_key of a host without the key is 0');
}
{
    my $f = fresh();
    my $ks = $f->{ks};
    my $dir = $ks->dir;
    chmod 0644, "$dir/$A/enc.key";
    my $e = err_of(sub { $ks->copy_key($A, $B, 'enc') });
    is($e && $e->kind, 'perms', 'a source file that is group or world readable is refused');
    ok(!-e "$dir/$B", 'and nothing is made for the target');
    chmod 0600, "$dir/$A/enc.key";
    make_path("$dir/$C");
    chmod 0755, "$dir/$C";
    $e = err_of(sub { $ks->copy_key($A, $C, 'enc') });
    is($e && $e->kind, 'perms', 'a target directory that is group or world accessible is refused');
    ok(!-e "$dir/$C/enc.key", 'and no key written there');
    chmod 0700, "$dir/$C";
    symlink("$dir/$A/enc.key", "$dir/$C/enc.key");
    $e = err_of(sub { $ks->copy_key($A, $C, 'enc') });
    ok($e, 'a target that is a symlink is not followed');
    unlink "$dir/$C/enc.key";
    chmod 0644, "$dir/$A/enc.key";
    $e = err_of(sub { $ks->same_key($A, $A, 'enc') });
    is($e && $e->kind, 'perms', 'same_key reads a file that fails the checks as a refusal, never as a key');
}

# --- a copy not confirmed to the other disk hosts leaves the marker, and the file
{
    my $f = StorageFixture::setup();
    my $ks = HPS::Keysafe->new(registry => $f->{reg}, state_sync => sub { die HPS::Keysafe::Error->new('refused', 'the host bsl did not confirm') });
    my $ok = HPS::Keysafe->new(registry => $f->{reg}, state_sync => sub { });
    $ok->get_or_create_key($A, 'enc');
    my $e = err_of(sub { $ks->copy_key($A, $B, 'enc') });
    is($e && $e->kind, 'refused', 'an unconfirmed copy is refused as a new key is');
    ok($ok->has_key($B, 'enc'), 'the file stays');
    is($ok->copy_key($A, $B, 'enc'), 'same', 'the rerun finds it');
}

done_testing;
