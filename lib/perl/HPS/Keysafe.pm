package HPS::Keysafe;
# Secret store for the IPS: raw random keys on disk, root-only.
#
#   ${config_base}/clusters/<cluster>/keysafe/            0700, owned by the running uid
#   ${config_base}/clusters/<cluster>/keysafe/<mac12>/    0700, one dir per host
#   .../<mac12>/<name>.key                                0600, 32 random bytes
#   .../<purpose>.hmac                                    0600, 32 random bytes
#
# Key material never enters the registry JSON, an image or a log. It is
# returned only by get_or_create_key and cluster_secret; no other method and
# no error message carries it. A directory or file that is group/world
# accessible, a symlink, or not owned by the running uid is refused (kind
# 'perms') and never chmod'ed silently; repair_permissions is the operator's
# explicit call.
#
# A new key file or a new stored secret is copied to the other disk hosts before the call returns
# (HPS::State::KeyWait, docs/STATE.md): when the cluster has a target (a paired host of type BSL) the
# call waits until each holds a generation that has the new file, or dies with kind 'refused' naming the
# target; the file stays in the keysafe. While it is unconfirmed a marker <file>.pending holds the
# generation, and the next call that would give out the file confirms first. With no target nothing
# is waited for. new(state_sync => sub ($keysafe, $generation, $marker)) replaces the wait (for tests),
# new(state_sync_opts => {...}) passes options to HPS::State::KeyWait::confirm.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Fcntl qw(O_WRONLY O_RDONLY O_CREAT O_EXCL O_NOFOLLOW);
use IO::Handle;
use HPS::Registry;
use HPS::Generation ();
use HPS::Freeze ();

package HPS::Keysafe::Error {
    # kind: usage, refused, notfound, failed, perms, malformed
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

my $KEY_BYTES = 32;
my $NAME_RE   = qr/^[A-Za-z0-9][A-Za-z0-9_.-]*$/;

sub _fail ($kind, $msg) { die HPS::Keysafe::Error->new($kind, $msg) }

# new(registry => $reg | registry_opts => {...}, cluster => $name)
sub new ($class, %opt) {
    my $reg = $opt{registry} // HPS::Registry->new(%{ $opt{registry_opts} // {} });
    my $self = bless { registry => $reg, cluster => $opt{cluster}, state_sync => $opt{state_sync}, state_sync_opts => $opt{state_sync_opts} }, $class;
    return $self;
}

sub registry ($self) { return $self->{registry} }

# A write refuses while the state is frozen (docs/STATE.md, "The freeze"), before it writes anything.
sub _frozen ($self) {
    my $base = eval { $self->{registry}->config_base } // return;
    my $line = HPS::Freeze::refusal($base);
    _fail('refused', $line) if defined $line;
    return;
}

sub cluster ($self) {
    $self->{cluster} //= eval { $self->{registry}->active_cluster };
    _fail('failed', 'No active cluster for the keysafe') unless defined $self->{cluster};
    return $self->{cluster};
}

sub dir ($self) {
    my $cdir = eval { $self->{registry}->cluster_dir($self->cluster) };
    _fail('failed', 'Cannot locate the cluster directory') unless defined $cdir;
    return "$cdir/keysafe";
}

sub _check_name ($what, $name) {
    _fail('usage', "Invalid $what name: " . ($name // ''))
        unless defined $name && $name =~ $NAME_RE && $name !~ /\.\./;
    return $name;
}

sub _mac ($mac) {
    my $m = eval { HPS::Registry::normalise_mac($mac) };
    _fail('usage', 'Invalid MAC address: ' . ($mac // '')) unless defined $m;
    return $m;
}

#--- permission checks ---------------------------------------------------------

# Why the entry is not acceptable ('' when it is). $want: 'dir' or 'file'.
sub _perm_problem ($path, $want) {
    my @st = lstat($path);
    return 'does not exist' unless @st;
    return 'is a symlink' if -l _;
    return 'is not a directory' if $want eq 'dir' && !-d _;
    return 'is not a regular file' if $want eq 'file' && !-f _;
    return sprintf('is owned by uid %d, not %d', $st[4], $>) if $st[4] != $>;
    my $mode = $st[2] & 07777;
    return sprintf('has mode %04o (group/world accessible)', $mode) if $mode & 077;
    return '';
}

sub _check_dir ($path) {
    my $p = _perm_problem($path, 'dir');
    _fail('perms', "Keysafe directory $path $p; run the operator repair (HPS::Keysafe repair_permissions)")
        if $p;
    return 1;
}

sub _make_dir ($path) {
    return 1 if -e $path || -l $path;
    my $old = umask(077);
    my $ok  = mkdir($path, 0700);
    my $err = "$!";
    umask($old);
    _fail('failed', "Cannot create $path: $err") unless $ok || -d $path;
    return 1;
}

# Create (if absent) and check the keysafe dir; with $mac also the host dir.
sub _ensure ($self, $mac = undef) {
    my $dir = $self->dir;
    _fail('notfound', "Cluster directory for the keysafe does not exist")
        unless -d ($dir =~ s{/keysafe\z}{}r);
    $self->_frozen unless -d $dir;
    _make_dir($dir);
    _check_dir($dir);
    return $dir unless defined $mac;
    my $sub = "$dir/" . _mac($mac);
    $self->_frozen unless -d $sub;
    _make_dir($sub);
    _check_dir($sub);
    return $sub;
}

# Read-only variant: the directory must already be there and acceptable.
sub _existing ($self, $mac = undef) {
    my $dir = $self->dir;
    return unless -d $dir;
    _check_dir($dir);
    return $dir unless defined $mac;
    my $sub = "$dir/" . _mac($mac);
    return unless -d $sub;
    _check_dir($sub);
    return $sub;
}

#--- key files -------------------------------------------------------------------

sub _random ($n) {
    open(my $fh, '<:raw', '/dev/urandom') or _fail('failed', "Cannot open /dev/urandom: $!");
    my $buf = '';
    while (length $buf < $n) {
        my $got = sysread($fh, $buf, $n - length $buf, length $buf);
        _fail('failed', "Cannot read /dev/urandom: " . ($! || 'EOF')) unless $got;
    }
    close $fh;
    return $buf;
}

sub _read_key ($path, $len = $KEY_BYTES) {
    my $p = _perm_problem($path, 'file');
    _fail('perms', "Key file $path $p") if $p;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or _fail('failed', "Cannot open $path: $!");
    binmode $fh;
    my $size = -s $fh;
    _fail('perms', "Key file $path is not $len bytes") unless defined $size && $size == $len;
    my $buf = '';
    my $got = read($fh, $buf, $len);
    close $fh;
    _fail('failed', "Cannot read $path") unless defined $got && $got == $len;
    return $buf;
}

# Write 32 fresh random bytes to a temp file, then link() it into place: the
# name appears complete or not at all, and a racing creator loses cleanly.
# Returns the bytes that are now stored under $path (ours or the winner's).
# $given: the bytes to store (a copy of another host's key); absent: fresh random bytes.
sub _create_key ($path, $len = $KEY_BYTES, $given = undef) {
    my $dir = $path =~ s{/[^/]+\z}{}r;
    my $tmp = sprintf('%s/.tmp.%d.%s', $dir, $$, unpack('H*', _random(6)));
    my $old = umask(077);
    my $key = defined $given ? $given : _random($len);
    my $ok  = sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    my $err = "$!";
    umask($old);
    _fail('failed', "Cannot create a temporary key file in $dir: $err") unless $ok;
    binmode $fh;
    my $wrote = syswrite($fh, $key);
    $fh->flush;
    $fh->sync;
    my $closed = close $fh;
    if (!defined $wrote || $wrote != $len || !$closed) {
        unlink $tmp;
        _fail('failed', "Cannot write a temporary key file in $dir");
    }
    if (link($tmp, $path)) {
        unlink $tmp;
        return wantarray ? ($key, 1) : $key;
    }
    my $lerr = $!;
    unlink $tmp;
    _fail('failed', "Cannot place $path: $lerr") unless -e $path || -l $path;
    my $theirs = _read_key($path, $len);   # lost the race, or it was already there
    return wantarray ? ($theirs, 0) : $theirs;
}

# The generation counter moves after a keysafe write that has succeeded (docs/STATE.md). Returns the
# generation after the move (undef when the registry has no counter or it could not be read).
sub _bump ($self) {
    my $reg = $self->{registry};
    return unless $reg->can('generation_bump');
    my $g = $reg->generation_bump;
    return $g if defined $g;
    return eval { HPS::Generation::current($reg->config_base) };
}

# The copy of a new file to the other disk hosts (see the head of this file): $gen the generation that
# has it, $path the file. Dies, kind 'refused', when a target does not confirm.
sub _copied ($self, $gen, $path) {
    my $sync = $self->{state_sync} // \&_default_sync;
    $sync->($self, $gen, "$path.pending");
    return;
}

sub _default_sync ($self, $gen, $marker) {
    require HPS::State::KeyWait;
    HPS::State::KeyWait::confirm(registry => $self->{registry}, generation => $gen, marker => $marker, %{ $self->{state_sync_opts} // {} });
    return;
}

# A file whose creation was not confirmed (its marker is there) is confirmed before it is given out.
sub _confirm_pending ($self, $path) {
    my $marker = "$path.pending";
    return unless -f $marker;
    open(my $fh, '<', $marker) or return;
    my $gen = <$fh>;
    close $fh;
    return unless defined $gen && $gen =~ /\A([0-9]+)\s*\z/;
    $self->_copied($1 + 0, $path);
    return;
}

sub _get_or_create ($self, $dir, $file, $len = $KEY_BYTES) {
    my $path = "$dir/$file";
    if (-e $path || -l $path) {
        $self->_confirm_pending($path);
        return _read_key($path, $len);
    }
    $self->_frozen;
    my ($key, $created) = _create_key($path, $len);
    if ($created) {
        my $gen = $self->_bump;
        $self->_copied($gen, $path) if defined $gen;
    }
    return $key;
}

# The key for one host and name; created on first use. Returns raw bytes.
sub get_or_create_key ($self, $mac, $name) {
    _check_name('key', $name);
    my $dir = $self->_ensure($mac);
    return $self->_get_or_create($dir, "$name.key");
}

sub has_key ($self, $mac, $name) {
    _check_name('key', $name);
    my $dir = $self->_existing($mac) // return 0;
    return -f "$dir/$name.key" ? 1 : 0;
}

# copy_key($from_mac, $to_mac, $name): the key $name of one host is stored as the key of another
# (hps-storage adopt-pool: the VM that takes over a pool holds the pool's key under its own MAC).
# The bytes go from file to file inside this module: nothing returns them and no message names
# them. Same permission checks as the other writes (the host directory is made 0700 and checked, the
# file is 0600, linked into place complete or not at all), and the copy is confirmed to the other disk
# hosts as a new key is. Returns 'copied', or 'same' when the target already holds this very key
# (a rerun). A target that holds a different key is refused (kind 'refused'); the source must hold one
# (kind 'notfound'). The source is never changed.
sub copy_key ($self, $from_mac, $to_mac, $name) {
    _check_name('key', $name);
    _fail('usage', 'copy_key: the two hosts are one') if _mac($from_mac) eq _mac($to_mac);
    my $sdir = $self->_existing($from_mac);
    _fail('notfound', "No '$name' key is held for host " . _mac($from_mac)) unless defined $sdir && (-e "$sdir/$name.key" || -l "$sdir/$name.key");
    my $key = _read_key("$sdir/$name.key");
    my $tdir = $self->_ensure($to_mac);
    my $path = "$tdir/$name.key";
    if (-e $path || -l $path) {
        $self->_confirm_pending($path);
        _fail('refused', 'host ' . _mac($to_mac) . " already holds a different '$name' key") unless _read_key($path) eq $key;
        return 'same';
    }
    $self->_frozen;
    my ($stored, $created) = _create_key($path, $KEY_BYTES, $key);
    _fail('refused', 'host ' . _mac($to_mac) . " already holds a different '$name' key") unless $stored eq $key;
    return 'same' unless $created;
    my $gen = $self->_bump;
    $self->_copied($gen, $path) if defined $gen;
    return 'copied';
}

# same_key($mac_a, $mac_b, $name): 1 when both hosts hold the key and the two are equal, else 0. The
# answer is all that leaves; a file that fails the permission checks dies as every read does.
sub same_key ($self, $a, $b, $name) {
    _check_name('key', $name);
    my $da = $self->_existing($a);
    my $db = $self->_existing($b);
    return 0 unless defined $da && defined $db && -f "$da/$name.key" && -f "$db/$name.key";
    return _read_key("$da/$name.key") eq _read_key("$db/$name.key") ? 1 : 0;
}

# Only ever called explicitly by the operator. Returns 1 if a key was removed.
sub delete_key ($self, $mac, $name) {
    _check_name('key', $name);
    my $dir = $self->_existing($mac) // return 0;
    my $path = "$dir/$name.key";
    return 0 unless -e $path || -l $path;
    $self->_frozen;
    unlink $path or _fail('failed', "Cannot remove $path: $!");
    $self->_bump;
    return 1;
}

# Names of the keys held for a host, sorted, without the .key suffix.
sub list ($self, $mac) {
    my $dir = $self->_existing($mac) // return ();
    opendir(my $dh, $dir) or _fail('failed', "Cannot read $dir: $!");
    my @names = sort map { /^(.+)\.key\z/ && $_ !~ /^\./ ? $1 : () } readdir $dh;
    closedir $dh;
    return @names;
}

# The per-cluster secret for a purpose; created on first use.
# $bytes is the length (default 32); a purpose whose consumer needs another
# length passes it every time, and a file of another length is refused.
sub cluster_secret ($self, $purpose, $bytes = $KEY_BYTES) {
    _check_name('purpose', $purpose);
    _fail('usage', "Invalid secret length: $bytes") unless $bytes =~ /^[0-9]+\z/ && $bytes >= 1 && $bytes <= 128;
    my $dir = $self->_ensure;
    return $self->_get_or_create($dir, "$purpose.hmac", $bytes);
}

#--- stored secrets (credentials) ---------------------------------------------------

# A secret chosen by the operator (a BMC or PDU credential), unlike the random
# keys above. One file per name under <keysafe>/credentials/, dir 0700, file
# 0600, written through a temporary file and rename. The value is returned only
# by get_secret and never appears in an error message.
sub _secret_dir ($self, $create) {
    my $dir = $create ? $self->_ensure : ($self->_existing // return);
    my $sub = "$dir/credentials";
    if ($create) { _make_dir($sub) }
    elsif (!-d $sub) { return }
    _check_dir($sub);
    return $sub;
}

sub put_secret ($self, $name, $value) {
    _check_name('secret', $name);
    _fail('usage', 'An empty secret is refused') unless defined $value && length $value;
    $self->_frozen;
    my $dir  = $self->_secret_dir(1);
    my $path = "$dir/$name.cred";
    my $is_new = (-e $path || -l $path) ? 0 : 1;
    my $tmp  = sprintf('%s/.tmp.%d.%s', $dir, $$, unpack('H*', _random(6)));
    my $old  = umask(077);
    my $ok   = sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    my $err  = "$!";
    umask($old);
    _fail('failed', "Cannot create a temporary secret file in $dir: $err") unless $ok;
    binmode $fh;
    my $wrote = syswrite($fh, $value);
    my $closed = close $fh;
    if (!defined $wrote || $wrote != length $value || !$closed) {
        unlink $tmp;
        _fail('failed', "Cannot write the secret file in $dir");
    }
    unless (rename($tmp, $path)) {
        my $e = "$!";
        unlink $tmp;
        _fail('failed', "Cannot place $path: $e");
    }
    my $gen = $self->_bump;
    $self->_copied($gen, $path) if $is_new && defined $gen;
    return 1;
}

# The secret's bytes, or undef when none is stored under that name.
sub get_secret ($self, $name) {
    _check_name('secret', $name);
    my $dir  = $self->_secret_dir(0) // return;
    my $path = "$dir/$name.cred";
    return unless -e $path || -l $path;
    my $p = _perm_problem($path, 'file');
    _fail('perms', "Secret file $path $p") if $p;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or _fail('failed', "Cannot open $path: $!");
    binmode $fh;
    local $/;
    my $buf = <$fh>;
    close $fh;
    return $buf;
}

# The names of the stored secrets, sorted (without .cred); with $prefix only
# those starting with it. Never the values.
sub list_secrets ($self, $prefix = '') {
    my $dir = $self->_secret_dir(0) // return ();
    opendir(my $dh, $dir) or _fail('failed', "Cannot read $dir: $!");
    my @names = sort grep { $_ =~ $NAME_RE && index($_, $prefix) == 0 }
        map { /\A(.+)\.cred\z/ ? $1 : () } readdir $dh;
    closedir $dh;
    return @names;
}

sub has_secret ($self, $name) {
    _check_name('secret', $name);
    my $dir = $self->_secret_dir(0) // return 0;
    return -f "$dir/$name.cred" ? 1 : 0;
}

sub delete_secret ($self, $name) {
    _check_name('secret', $name);
    my $dir = $self->_secret_dir(0) // return 0;
    my $path = "$dir/$name.cred";
    return 0 unless -e $path || -l $path;
    $self->_frozen;
    unlink $path or _fail('failed', "Cannot remove $path: $!");
    $self->_bump;
    return 1;
}

#--- operator repair ---------------------------------------------------------------

# Explicit operator action: set 0700 on the directories and 0600 on the key
# files, and (as root) chown them to the running uid. Symlinks are never
# followed. Returns the paths changed.
sub repair_permissions ($self) {
    my $dir = $self->dir;
    _fail('notfound', "No keysafe directory at $dir") unless -d $dir && !-l $dir;
    $self->_frozen;
    my @changed;
    my $fix = sub ($path, $mode) {
        my @st = lstat($path) or return;
        return if -l _;
        my $touched = 0;
        if ($st[4] != $>) {
            _fail('perms', "$path is owned by uid $st[4] and cannot be taken over by uid $>")
                unless $> == 0 && chown($>, -1, $path);
            $touched = 1;
        }
        if (($st[2] & 07777) != $mode) {
            chmod($mode, $path) or _fail('failed', "Cannot chmod $path: $!");
            $touched = 1;
        }
        push @changed, $path if $touched;
    };
    $fix->($dir, 0700);
    opendir(my $dh, $dir) or _fail('failed', "Cannot read $dir: $!");
    for my $e (sort grep { $_ ne '.' && $_ ne '..' } readdir $dh) {
        my $p = "$dir/$e";
        if (-d $p && !-l $p) {
            $fix->($p, 0700);
            opendir(my $sh, $p) or next;
            for my $f (sort grep { $_ ne '.' && $_ ne '..' } readdir $sh) {
                $fix->("$p/$f", 0600) if -f "$p/$f" && !-l "$p/$f";
            }
            closedir $sh;
        }
        elsif (-f $p && !-l $p) {
            $fix->($p, 0600);
        }
    }
    closedir $dh;
    $self->_bump if @changed;
    return @changed;
}

1;
