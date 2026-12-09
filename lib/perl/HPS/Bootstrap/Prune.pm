package HPS::Bootstrap::Prune;
# hps-bootstrap image-list and image-prune: the layer images, the held package sets and the failed-build logs under
# <resources>/bootstrap/, and which of them are kept and why (docs/BOOTSTRAP.md, "Listing and pruning the held images").
# The model is that of hps-pins prune (HPS::Pins): an image is kept when something references it (the image a new deploy
# would use, a slot of a layer host, a host's bootstrap_version), then the newest N of the rest, and only the remainder is
# removed. Dry run unless apply is given. A removal is by exact path under the bootstrap directory, never a glob.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';
use JSON::PP ();
use File::Find ();
use File::Path ();
use POSIX qw(strftime);
use HPS::Registry;
use HPS::Event ();
use HPS::Bootstrap::Deploy ();

our $FAILED_DAYS = 14;

sub fail_with ($code, $msg) { die { code => $code, msg => $msg } }

sub new ($class, %o) {
    my $res = $o{resources} || $ENV{HPS_RESOURCES} || (($ENV{HPS_BASE} || '/srv') . '/hps-resources');
    return bless {
        resources => $res,
        registry  => $o{registry} // HPS::Registry->new,
        logger    => $o{logger} // \&_default_logger,
        now       => $o{now} // sub { time },
    }, $class;
}

sub _default_logger ($level, $msg) {
    print STDERR "hps-bootstrap: $msg\n";
    return if $ENV{HPS_BOOTSTRAP_NO_SYSLOG};
    eval {
        local $SIG{__WARN__} = sub { };
        system('logger', '-t', 'hps', '-p', "local0.$level", "hps-bootstrap: $msg");
    };
    return;
}

sub human_size ($b) {
    return sprintf('%.1f GB', $b / 1e9) if $b >= 1e9;
    return sprintf('%.1f MB', $b / 1e6) if $b >= 1e6;
    return "$b B";
}

sub root ($self) { return "$self->{resources}/bootstrap" }

# tree_size($path): the bytes of the regular files under a path; a link is counted for itself and never followed
sub tree_size ($path) {
    my $n = 0;
    File::Find::find({ no_chdir => 1, wanted => sub { my @s = lstat $File::Find::name; $n += $s[7] if @s && -f _ } }, $path);
    return $n;
}

sub _names ($dir) {
    opendir(my $dh, $dir) or return ();
    my @n = sort grep { !/\A\./ } readdir $dh;
    closedir $dh;
    return @n;
}

# images(): every directory of 12 hex digits under bootstrap/, newest first (the order of hps-bootstrap deploy: the time of
# manifest.json, then the id). published is true when the directory holds a manifest.json, which is what deploy requires.
sub images ($self) {
    my $root = $self->root;
    my @img;
    for my $id (grep { /\A[0-9a-f]{12}\z/ } _names($root)) {
        next if -l "$root/$id" || !-d "$root/$id";
        my $pub = -f "$root/$id/manifest.json";
        my $built = (stat($pub ? "$root/$id/manifest.json" : "$root/$id"))[9] // 0;
        push @img, { id => $id, path => "$root/$id", published => $pub ? 1 : 0, built => $built, size => tree_size("$root/$id") };
    }
    return sort { $b->{built} <=> $a->{built} || $b->{id} cmp $a->{id} } @img;
}

# current(): the image a new deploy would use, by the rule of hps-bootstrap deploy itself (HPS::Bootstrap::Deploy::published)
sub current ($self) {
    my $d = HPS::Bootstrap::Deploy->new(resources => $self->{resources}, registry => $self->{registry}, runner => 1);
    return eval { $d->published(undef) };
}

sub host_name ($self, $mac) { return $self->{registry}->host_get($mac, 'HOSTNAME') // $mac }

# references(): { id => [ reasons ] } from the registry, and the layer hosts that have no slot record. A layer host (TYPE BSL) holds
# the images of its two slots in the key bootstrap_slots, written by hps-bootstrap disk-show; deploy and update take it away when they
# change a slot. A host with no such record, or one that does not parse, is named in the second value: the image it runs is unknown.
sub references ($self) {
    my $reg = $self->{registry};
    my (%ref, @unknown);
    for my $mac (sort $reg->host_list_all) {
        my $name = $self->host_name($mac);
        my %type = map { $_ => 1 } split /,/, ($reg->host_get($mac, 'TYPE') // '');
        my $v = $reg->host_get($mac, 'bootstrap_version');
        push @{ $ref{$v} }, "host $name bootstrap_version" if defined $v && $v =~ /\A[0-9a-f]{12}\z/;
        next unless $type{BSL};
        my $rec = eval { $reg->host_get_json($mac, 'bootstrap_slots') };
        if (ref $rec ne 'HASH' || ref $rec->{slots} ne 'HASH') { push @unknown, $name; next }
        for my $n (sort keys %{ $rec->{slots} }) {
            my $ids = $rec->{slots}{$n};
            for my $id (ref $ids eq 'ARRAY' ? @$ids : ()) {
                push @{ $ref{$id} }, "host $name slot $n" if defined $id && $id =~ /\A[0-9a-f]{12}\z/;
            }
        }
    }
    return (\%ref, \@unknown);
}

# plan($keep): the images with their reasons and whether each is kept. current and what a host names are kept; of the rest the
# newest $keep are kept as newest and the others are unreferenced.
sub plan ($self, $keep) {
    my $cur = $self->current;
    my ($ref, $unknown) = $self->references;
    my @rows;
    my $n = 0;
    for my $i ($self->images) {
        my @why;
        push @why, 'current' if defined $cur && $i->{id} eq $cur;
        push @why, @{ $ref->{ $i->{id} } // [] };
        my $kept = @why ? 1 : 0;
        if (!$kept) {
            if ($n < $keep) { $n++; @why = ('newest'); $kept = 1 }
            else { @why = ('unreferenced') }
        }
        push @rows, { %$i, why => \@why, keep => $kept };
    }
    return { images => \@rows, current => $cur, unknown => $unknown };
}

sub sets ($self) {
    my $root = $self->root;
    my $link = -l "$root/debs" ? readlink("$root/debs") : undef;
    my ($live) = defined $link && $link =~ m{\Asets/([^/]+)\z} ? ($1) : ();
    my @sets;
    for my $s (_names("$root/sets")) {
        next unless -d "$root/sets/$s" && !-l "$root/sets/$s";
        push @sets, { name => $s, size => tree_size("$root/sets/$s"), linked => (defined $live && $live eq $s) ? 1 : 0 };
    }
    return { sets => \@sets, debs => (defined $link ? $link : (-d "$root/debs" ? 'a plain directory' : undef)) };
}

sub failed_logs ($self) {
    my $root = $self->root;
    my $now = $self->{now}->();
    my @f;
    for my $n (grep { /\Afailed-[A-Za-z0-9._-]+\.log\z/ } _names($root)) {
        my @s = lstat "$root/$n";
        next unless @s && -f _;
        push @f, { name => $n, size => $s[7], mtime => $s[9], age_days => int(($now - $s[9]) / 86400) };
    }
    return \@f;
}

# list(): the whole picture, as image-list prints it (default keep: 1)
sub list ($self, $keep = 1) {
    my $p = $self->plan($keep);
    my $s = $self->sets;
    return { images => $p->{images}, current => $p->{current}, unknown => $p->{unknown}, sets => $s->{sets}, debs => $s->{debs}, failed => $self->failed_logs };
}

# prune(keep =>, apply =>): refused (3) with no published image or with a layer host that has no slot record. Removes the
# unreferenced images beyond the newest $keep and the failed-*.log older than 14 days. A package set is never removed: the manifest
# of an image does not record which set built it, so no set can be said to be unneeded (rebuild-check of an image needs the set of
# its inputs); sync keeps the live set and the two before it.
sub prune ($self, %o) {
    my $keep = $o{keep} // 1;
    fail_with(2, '--keep is a non-negative integer') unless $keep =~ /\A[0-9]+\z/;
    my $l = $self->list($keep);
    fail_with(3, 'no published bootstrap image (hps-bootstrap build): refusing to prune') unless defined $l->{current};
    fail_with(3, 'layer host ' . join(', ', @{ $l->{unknown} }) . ' has no slot record (bootstrap_slots), so the image it runs is not known: refusing to prune, nothing was removed; '
        . join('; ', map { "hps-bootstrap disk-show $_ records it" } @{ $l->{unknown} })) if @{ $l->{unknown} };
    my $root = $self->root;
    my (@removed, $freed);
    $freed = 0;
    my $kn = $keep == 1 ? '' : 's';
    for my $i (grep { !$_->{keep} } @{ $l->{images} }) {
        my $why = "unreferenced and older than the newest $keep unreferenced image$kn";
        $self->_remove_image($i->{id}) if $o{apply};
        push @removed, { kind => 'image', name => $i->{id}, size => $i->{size}, why => $why };
        $freed += $i->{size};
    }
    my @logs_kept;
    for my $f (@{ $l->{failed} }) {
        if ($self->{now}->() - $f->{mtime} > $FAILED_DAYS * 86400) {
            my $why = "build log older than $FAILED_DAYS days ($f->{age_days} days)";
            $self->_remove_log($f->{name}) if $o{apply};
            push @removed, { kind => 'log', name => $f->{name}, size => $f->{size}, why => $why };
            $freed += $f->{size};
        }
        else { push @logs_kept, { %$f, why => "build log of $f->{age_days} days, within $FAILED_DAYS" } }
    }
    my @sets_kept = map { { %$_, why => $_->{linked} ? 'debs links it' : 'held: the images do not record which set built them, so no set is removed' } } @{ $l->{sets} };
    my $r = { keep => $keep, images_kept => [ grep { $_->{keep} } @{ $l->{images} } ], removed => \@removed, freed => $freed,
        sets_kept => \@sets_kept, logs_kept => \@logs_kept, apply => $o{apply} ? 1 : 0, current => $l->{current} };
    if ($o{apply}) {
        my $ni = grep { $_->{kind} eq 'image' } @removed;
        HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'boot', subject => 'bootstrap-image', state => 'done',
            text => sprintf('image-prune removed %d image(s) and %d failed-build log(s), freed %d bytes, kept %d image(s), no set removed',
                $ni, scalar(@removed) - $ni, $freed, scalar @{ $r->{images_kept} }));
    }
    return $r;
}

# _remove_image($id): the exact path bootstrap/<id>, a real directory, and the id 12 hex digits; nothing else is accepted
sub _remove_image ($self, $id) {
    fail_with(2, "refusing to remove '$id': an image id is 12 hex digits") unless defined $id && $id =~ /\A[0-9a-f]{12}\z/;
    my $path = $self->root . "/$id";
    fail_with(3, "refusing to remove $path: not a directory of its own") if -l $path || !-d $path;
    File::Path::remove_tree($path, { error => \my $err });
    fail_with(1, "cannot remove $path: " . join('; ', map { my ($f, $m) = %$_; "$f: $m" } @$err)) if $err && @$err;
    return;
}

sub _remove_log ($self, $name) {
    fail_with(2, "refusing to remove '$name': a build log is failed-<stamp>.log") unless defined $name && $name =~ /\Afailed-[A-Za-z0-9._-]+\.log\z/;
    my $path = $self->root . "/$name";
    fail_with(3, "refusing to remove $path: not a regular file") if -l $path || !-f $path;
    unlink $path or fail_with(1, "cannot remove $path: $!");
    return;
}

# record_slots($mac, $stdout): the images of the two slots, from the `slots` section of disk-show, into bootstrap_slots of the host.
# Written only when a boot partition was read and a slot line was found; a slot that holds no image is an empty list. Returns the
# written record, or undef when the output holds no slot reading.
sub record_slots ($registry, $mac, $stdout, $now = time) {
    my ($sec) = ($stdout // '') =~ /^== slots ==\n(.*?)(?=^== |\z)/ms;
    return unless defined $sec && $sec !~ /^no boot partition could be read/m;
    my %slots;
    my $seen = 0;
    for my $line (split /\n/, $sec) {
        next unless $line =~ /\A\s+slot ([12]): image (\S+)/;
        $seen++;
        my ($n, $id) = ($1, $2);
        $slots{$n} //= [];
        push @{ $slots{$n} }, $id if $id =~ /\A[0-9a-f]{12}\z/ && !grep { $_ eq $id } @{ $slots{$n} };
    }
    return unless $seen;
    my $rec = { read_at => $now + 0, slots => \%slots };
    $registry->host_set($mac, 'bootstrap_slots', $rec);
    return $rec;
}

1;
