package HPS::Operator;
# Operator credentials for the IPS's own ctrl-exec API (docs/OPERATOR.md).
#
# An operator credential is an opaque random token. The IPS keeps only its
# SHA-256, in the keysafe (stored secret "operator-<name>": JSON
# {"sha256": <hex>, "issued": <epoch>[, "tenant": <name>]}), and shows the token
# once, at issue. A credential may be bound to one tenant (docs/TENANTS.md): the
# name is kept in the same record, beside the digest (it is not a secret), and the
# digest handling is the same.
# The HPS auth hook (scripts/ctrl-exec-auth-hook.sh) runs as the API's user
# (ctrl-exec), which cannot read the root-only keysafe, so every issue and
# revoke rewrites the hook's view: <dispatcher conf dir>/hps-operators, one
# "<name> <sha256>[ <tenant>]" line per live credential (the third field only for
# a tenant credential; a two-field line is a full operator), root:ctrl-exec 0640. A digest of
# a 256-bit random token gives nothing away. The keysafe is the record;
# export() rebuilds the file from it (IPS start runs it).
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA qw(sha256_hex);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use JSON::PP;
use HPS::Keysafe;

package HPS::Operator::Error {
    # kind: usage, refused, notfound, failed
    sub new ($class, $kind, $message) { return bless { kind => $kind, message => $message }, $class }
    sub kind ($self)    { return $self->{kind} }
    sub message ($self) { return $self->{message} }
}

my $NAME_RE  = qr/\A[a-z][a-z0-9-]{0,31}\z/;
my $TOKEN_RE = qr/\Ahpsop_[0-9a-f]{64}\z/;
my $PREFIX   = 'operator-';

sub _fail ($kind, $msg) { die HPS::Operator::Error->new($kind, $msg) }

# new(keysafe => $ks, export_path => $path [, group => 'ctrl-exec', now => sub])
sub new ($class, %opt) {
    my $conf = $ENV{CTRL_EXEC_DISPATCHER_CONF_DIR} // '/etc/ctrl-exec-dispatcher';
    return bless {
        keysafe     => $opt{keysafe} // HPS::Keysafe->new,
        export_path => $opt{export_path} // "$conf/hps-operators",
        group       => $opt{group} // 'ctrl-exec',
        now         => $opt{now} // sub { time },
    }, $class;
}

sub keysafe ($self)     { return $self->{keysafe} }
sub export_path ($self) { return $self->{export_path} }

sub valid_name ($name) { return defined $name && $name =~ $NAME_RE ? 1 : 0 }

sub _check_name ($name) {
    _fail('usage', 'An operator name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($name // ''))
        unless valid_name($name);
    return $name;
}

sub _token () {
    open(my $fh, '<:raw', '/dev/urandom') or _fail('failed', "Cannot open /dev/urandom: $!");
    my $buf = '';
    while (length $buf < 32) {
        my $got = sysread($fh, $buf, 32 - length $buf, length $buf);
        _fail('failed', 'Cannot read /dev/urandom') unless $got;
    }
    close $fh;
    return 'hpsop_' . unpack('H*', $buf);
}

sub _record ($self, $name) {
    my $raw = $self->{keysafe}->get_secret($PREFIX . $name) // return;
    my $r = eval { decode_json($raw) };
    return unless ref $r eq 'HASH' && ($r->{sha256} // '') =~ /\A[0-9a-f]{64}\z/;
    # Fail closed: a record that carries a tenant key which is not a tenant name is
    # no credential at all. Dropping the key would turn a tenant credential into a
    # full operator.
    return if exists $r->{tenant} && !(defined $r->{tenant} && !ref $r->{tenant} && $r->{tenant} =~ $NAME_RE);
    return $r;
}

# issue($name [, tenant => $t]): a new credential, bound to tenant $t when given.
# Refused when <name> already has one (revoke it first). Returns { name, token,
# issued, tenant }; the token is in no other place.
sub issue ($self, $name, %o) {
    _check_name($name);
    my $tenant = $o{tenant};
    _fail('usage', 'A tenant name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($tenant // ''))
        if defined $tenant && !valid_name($tenant);
    _fail('refused', "Operator $name already has a credential; revoke it first")
        if $self->{keysafe}->has_secret($PREFIX . $name);
    # by => who issued it (HPS::Event::acting_user): a record, never authorisation. Kept in the
    # record only when given and a plain name; the hook's file never carries it.
    my $by = defined $o{by} && !ref $o{by} && $o{by} =~ /\A[A-Za-z0-9._\@-]{1,64}\z/ ? $o{by} : undef;
    my $token  = _token();
    my $issued = $self->{now}->();
    $self->{keysafe}->put_secret($PREFIX . $name,
        JSON::PP->new->canonical->encode({ sha256 => sha256_hex($token), issued => 0 + $issued,
            (defined $tenant ? (tenant => "$tenant") : ()), (defined $by ? (by => $by) : ()) }));
    $self->export;
    return { name => $name, token => $token, issued => $issued, tenant => $tenant, (defined $by ? (by => $by) : ()) };
}

# list([bound => 1] [, tenant => $t]): [ { name, issued, tenant[, by] } ], sorted by name; tenant is
# undef for a full operator; by only where the issuer was recorded. bound => 1 lists only the
# credentials bound to a tenant, tenant => $t only those bound to exactly $t. Never a digest or a token.
sub list ($self, %o) {
    my @out;
    for my $s ($self->{keysafe}->list_secrets($PREFIX)) {
        my $name = substr($s, length $PREFIX);
        next unless valid_name($name);
        my $r = $self->_record($name) // next;
        next if ($o{bound} || exists $o{tenant}) && !defined $r->{tenant};
        next if exists $o{tenant} && (!defined $o{tenant} || $r->{tenant} ne $o{tenant});
        push @out, { name => $name, issued => $r->{issued}, tenant => $r->{tenant},
            (defined $r->{by} && !ref $r->{by} ? (by => $r->{by}) : ()) };
    }
    return \@out;
}

# revoke($name [, tenant => $t]): the credential is gone from the keysafe and from the hook's
# file; a call with it is refused from then on. notfound when there is none. With tenant => $t
# the credential must be bound to exactly $t: an unknown name, a full operator's name and
# another tenant's login all give the same notfound, so the answer says nothing about which.
sub revoke ($self, $name, %o) {
    _check_name($name);
    if (exists $o{tenant}) {
        my $t = $o{tenant};
        _fail('usage', 'A tenant name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($t // ''))
            unless valid_name($t);
        my $r = $self->_record($name);
        _fail('notfound', "No login $name for tenant $t")
            unless $r && defined $r->{tenant} && $r->{tenant} eq $t;
    }
    _fail('notfound', "Operator $name has no credential")
        unless $self->{keysafe}->delete_secret($PREFIX . $name);
    $self->export;
    return 1;
}

# credential_text($registry, $issued): ($text, @notes). The credential file for what issue()
# returned: name, tenant (when bound), agent, url, token, and the API certificate when there is
# one. @notes are the things the operator should know (no listen address, no certificate, no
# domain), one line each, for stderr. Shared by hps-operator and the tenant login verbs; the
# text holds the token, so it goes to the one place that asked for it and is never logged.
sub credential_text ($self, $reg, $r) {
    my $value = sub ($key) {
        my $c = eval { $reg->active_cluster } // return '';
        my $v = eval { $reg->cluster_get($c, $key) } // '';
        $v =~ s/"//g;
        return $v;
    };
    my $conf   = $ENV{CTRL_EXEC_DISPATCHER_CONF_DIR} // '/etc/ctrl-exec-dispatcher';
    my $cert   = "$conf/hps-api-tls.crt";
    my $domain = lc $value->('network_dns_domain');
    my $listen = $value->('operator_api_listen');
    my $port   = $ENV{CTRL_EXEC_OPERATOR_API_PORT} // 7445;
    my $cluster = eval { $reg->active_cluster } // '';
    my $pem;
    if (open(my $fh, '<', $cert)) {
        local $/;
        my $t = <$fh>;
        close $fh;
        $pem = $t if defined $t && $t =~ /-----BEGIN CERTIFICATE-----/;
    }
    my @t = gmtime $r->{issued};
    my $when = sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]);
    my $out = "# HPS operator credential '$r->{name}' for cluster $cluster, issued $when.\n"
        . "# Keep this file mode 0600. The IPS cannot show the token again.\n"
        . "name = $r->{name}\n"
        . (defined $r->{tenant} ? "tenant = $r->{tenant}\n" : '')
        . 'agent = ' . ($domain ne '' ? "ips.$domain" : '') . "\n"
        . 'url = ' . ($listen ne '' ? "https://$listen:$port" : '') . "\n"
        . "token = $r->{token}\n";
    $out .= $pem if defined $pem;
    my @notes;
    push @notes, 'operator_api_listen is unset: no operator can reach this IPS until it is set and the IPS restarted' if $listen eq '';
    push @notes, "no API certificate yet ($cert); add it to the credential later with 'hps-operator ca'" unless defined $pem;
    push @notes, 'the cluster has no network_dns_domain; set the agent line by hand' if $domain eq '';
    return ($out, @notes);
}

# lookup($token): { name, tenant } for the token (tenant undef for a full
# operator), or undef (the rule the hook applies, here for tests and tools).
sub lookup ($self, $token) {
    return unless defined $token && $token =~ $TOKEN_RE;
    my $h = sha256_hex($token);
    for my $o (@{ $self->list }) {
        my $r = $self->_record($o->{name}) // next;
        return { name => $o->{name}, tenant => $r->{tenant} } if $r->{sha256} eq $h;
    }
    return;
}

# verify($token): the operator name the token belongs to, or undef.
sub verify ($self, $token) {
    my $l = $self->lookup($token) // return;
    return $l->{name};
}

# export(): rewrite the hook's file from the keysafe, atomically. Returns the
# number of credentials written.
sub export ($self) {
    my $path = $self->{export_path};
    (my $dir = $path) =~ s{/[^/]+\z}{};
    _fail('failed', "No directory for $path (is the dispatcher set up?)") unless -d $dir;
    my $text = "# HPS operator credentials (hps-operator): <name> <sha256 of the token> [<tenant>].\n"
        . "# Generated from the keysafe; do not edit.\n";
    my $n = 0;
    for my $o (@{ $self->list }) {
        my $r = $self->_record($o->{name}) // next;
        $text .= "$o->{name} $r->{sha256}" . (defined $r->{tenant} ? " $r->{tenant}" : '') . "\n";
        $n++;
    }
    my $tmp = sprintf('%s/.hps-operators.%d.%d', $dir, $$, int(rand(1e9)));
    my $old = umask(027);
    my $ok  = sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0640);
    my $err = "$!";
    umask($old);
    _fail('failed', "Cannot create $tmp: $err") unless $ok;
    my $wrote = syswrite($fh, $text);
    my $closed = close $fh;
    unless (defined $wrote && $wrote == length $text && $closed) {
        unlink $tmp;
        _fail('failed', "Cannot write $tmp");
    }
    chmod 0640, $tmp;
    if ($> == 0) {
        my $gid = getgrnam($self->{group});
        chown(0, $gid, $tmp) if defined $gid;
    }
    unless (rename $tmp, $path) {
        my $e = "$!";
        unlink $tmp;
        _fail('failed', "Cannot place $path: $e");
    }
    return $n;
}

1;
