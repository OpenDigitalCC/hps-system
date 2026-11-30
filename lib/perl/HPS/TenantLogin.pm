package HPS::TenantLogin;
# Tenant-bound logins through the operator API (docs/TENANTS.md "Logins for a tenant"): the verbs
# login-issue, login-list and login-revoke of bin/hps-tenant-admin. A full operator issues, lists and
# revokes the logins that are bound to a tenant, and nothing else. The credential store and its
# rules are HPS::Operator's; this adds only the fences that make a remote caller safe:
#
#   - a login is always bound to a tenant (login-issue takes the tenant as its first argument and
#     checks it is a tenant name; HPS::Operator::issue is only ever called with tenant => it);
#   - the tenant must have an allocation (a login is never issued for a tenant the operator has not
#     set up);
#   - login-list shows tenant-bound logins only; login-revoke removes a login only when it is bound
#     to exactly the named tenant, and an unknown name, a full operator's name and another tenant's
#     login all get the one same answer;
#   - who issued and who revoked is recorded (HPS::Event::acting_user), for the record only.
#
# bin/hps-operator stays the root-only tool for a full operator's credential: nothing here reaches it.
use strict;
use warnings;
use feature qw(signatures);
no warnings 'experimental::signatures';

use JSON::PP;
use POSIX qw(strftime);
use HPS::Registry;
use HPS::Keysafe;
use HPS::Operator;
use HPS::Allocation;
use HPS::Event;

# 0 ok, 1 failed, 2 usage, 3 refused, 4 not found
my %EXIT = (usage => 2, refused => 3, notfound => 4, failed => 1);

sub _fail ($kind, $msg) { die HPS::Operator::Error->new($kind, $msg) }

# new([operator =>, registry =>, logger => sub ($level, $msg), by => name])
sub new ($class, %o) {
    my $reg = $o{registry} // HPS::Registry->new;
    return bless {
        registry => $reg,
        operator => $o{operator} // HPS::Operator->new(keysafe => HPS::Keysafe->new(registry => $reg)),
        logger   => $o{logger} // sub { },
        by       => $o{by} // HPS::Event::acting_user('operator'),
    }, $class;
}

sub _event ($self, $state, $tenant, $text) {
    HPS::Event::log_event($self->{logger}, pri => 'notice', kind => 'auth', subject => $tenant, state => $state, text => $text);
    return;
}

sub _tenant ($tenant) {
    _fail('usage', 'A tenant name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($tenant // ''))
        unless defined $tenant && HPS::Operator::valid_name($tenant);
    return $tenant;
}

# issue($tenant, $name): the new login, { name, token, issued, tenant, by }. The tenant is
# required and has an allocation; the name is a free operator name.
sub issue ($self, $tenant, $name) {
    _tenant($tenant);
    _fail('usage', 'A login name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($name // ''))
        unless HPS::Operator::valid_name($name);
    my $reg = $self->{registry};
    my $has = eval { HPS::Allocation::get($reg, $reg->active_cluster, $tenant) };
    _fail('refused', "tenant $tenant has no allocation; set one with hps-tenant-admin set first")
        unless $has;
    my $r = eval { $self->{operator}->issue($name, tenant => $tenant, by => $self->{by}) };
    unless ($r) {
        my $e = $@;
        $self->_event('refused', $tenant, "login $name for tenant $tenant not issued by $self->{by}")
            if ref $e && $e->can('kind') && $e->kind eq 'refused';
        die $e;
    }
    # Whatever HPS::Operator did, a login that is not bound to this tenant must not leave here.
    unless (defined $r->{tenant} && $r->{tenant} eq $tenant) {
        $self->{operator}->revoke($name);
        _fail('failed', 'the login was not bound to the tenant; it was removed');
    }
    $self->_event('done', $tenant, "login $name issued for tenant $tenant by $self->{by}");
    return $r;
}

# list([$tenant]): the tenant-bound logins, [ { name, issued, tenant[, by] } ], for one tenant or all.
sub list ($self, $tenant = undef) {
    _tenant($tenant) if defined $tenant;
    return $self->{operator}->list(defined $tenant ? (tenant => $tenant) : (bound => 1));
}

# revoke($tenant, $name): the login is gone; notfound unless it is bound to exactly $tenant.
sub revoke ($self, $tenant, $name) {
    _tenant($tenant);
    _fail('usage', 'A login name is 1-32 of a-z 0-9 -, starting with a letter: ' . ($name // ''))
        unless HPS::Operator::valid_name($name);
    my $ok = eval { $self->{operator}->revoke($name, tenant => $tenant) };
    unless ($ok) {
        my $e = $@;
        $self->_event('refused', $tenant, "login $name not revoked for tenant $tenant by $self->{by}: no such login of the tenant")
            if ref $e && $e->can('kind') && $e->kind eq 'notfound';
        die $e;
    }
    $self->_event('done', $tenant, "login $name revoked for tenant $tenant by $self->{by}");
    return 1;
}

# run($verb, \@args, [json => 1,] [out => FH]): the command line of the three verbs; returns the
# exit status. Errors are printed as "hps-tenant-admin: <message>". login-issue prints the login
# file on STDOUT and only there.
sub run ($class, $verb, $args, %o) {
    my @a = @$args;
    my $self = eval { $class->new(%o) };
    return _error($@) unless $self;
    my $rc = eval {
        if ($verb eq 'login-issue') {
            _fail('usage', 'login-issue needs a tenant and a login name') unless @a == 2;
            _fail('usage', 'login-issue takes no --json') if $o{json};
            my $r = $self->issue(@a);
            my ($text, @notes) = $self->{operator}->credential_text($self->{registry}, $r);
            print $text;
            print STDERR "hps-tenant-admin: $_\n" for @notes;
            return 0;
        }
        if ($verb eq 'login-list') {
            _fail('usage', 'login-list takes at most one tenant') if @a > 1;
            my $l = $self->list(@a);
            if ($o{json}) { print JSON::PP->new->canonical->encode($l), "\n"; return 0 }
            print "no tenant logins\n" unless @$l;
            printf "%-32s tenant %-32s issued %s%s\n", $_->{name}, $_->{tenant}, strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $_->{issued}),
                (defined $_->{by} ? " by $_->{by}" : '') for @$l;
            return 0;
        }
        if ($verb eq 'login-revoke') {
            _fail('usage', 'login-revoke needs a tenant and a login name') unless @a == 2;
            _fail('usage', 'login-revoke takes no --json') if $o{json};
            $self->revoke(@a);
            print "revoked login $a[1] of tenant $a[0]\n";
            return 0;
        }
        _fail('usage', 'unknown verb');
    };
    return defined $rc ? $rc : _error($@);
}

sub _error ($e) {
    if (ref $e && $e->can('kind')) {
        print STDERR 'hps-tenant-admin: ' . $e->message . "\n";
        return $EXIT{ $e->kind } // 1;
    }
    $e =~ s/\s+\z//;
    print STDERR "hps-tenant-admin: $e\n";
    return 1;
}

1;
