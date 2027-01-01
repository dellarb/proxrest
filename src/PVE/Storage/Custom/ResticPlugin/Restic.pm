package PVE::Storage::Custom::ResticPlugin::Restic;

# Restic command runner, repository access and recovery-point catalogue.
# The repository is the only catalogue: everything here is rebuilt from
# `restic snapshots --json` on every call.

use strict;
use warnings;

use Errno qw(ENOENT);
use Digest::SHA qw(sha256_hex);
use Fcntl qw(:DEFAULT :mode);
use File::Temp;
use JSON;
use File::Path qw(make_path remove_tree);
use POSIX qw(strftime :sys_wait_h);
use Time::HiRes qw(usleep clock_gettime CLOCK_MONOTONIC);
use Sys::Hostname qw(hostname);

use PVE::Tools qw(run_command file_read_firstline);

our $APP_TAG = 'proxrest';
our $SCHEMA = 1;
our $RESTIC = '/usr/bin/restic';
our $BACKUP_LOCK_DEADLINE;
# How long a command waits for another client's repository lock (restic --retry-lock; only lock
# conflicts are retried). A shorter command or delete-operation timeout shortens it.
our $LOCK_WAIT = 300;
my $LOCK_WAIT_MARGIN = 15;    # left for the command itself before its timeout kills it
our $UNSHARE = '/usr/bin/unshare';
our $STATE_DIR = '/var/lib/proxrest';
our $BOOT_ID_FILE = '/proc/sys/kernel/random/boot_id';

# restic exit codes (restic >= 0.17)
our %EXIT = (
    0 => 'ok',
    1 => 'fatal error',
    3 => 'source data could not be read completely',
    10 => 'repository does not exist',
    11 => 'failed to lock repository',
    12 => 'wrong repository password',
    130 => 'interrupted',
);

my $SAFE_VALUE_RE = qr/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
my $UUID_RE = qr/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
my $COMPONENT_RE = qr/^[a-z][a-z0-9-]{0,63}$/;

sub safe_value {
    my ($v) = @_;
    return defined($v) && $v =~ $SAFE_VALUE_RE;
}

# Fail closed: PVE (pve-container 6.1.x) refuses to restore a privileged container from
# external backup-provider storage, so a backup that cannot be recovered natively is not created.
sub require_unprivileged_ct {
    my ($vmid, $conf) = @_;
    die "container $vmid is privileged: PVE cannot natively restore privileged container backups from"
        . " a backup-provider storage, so this backup was refused (convert it to an unprivileged"
        . " container or back it up to a different storage)\n"
        if !$conf->{unprivileged};
    return 1;
}

sub check_value {
    my ($what, $v) = @_;
    die "invalid $what '" . ($v // '') . "'\n" if !safe_value($v);
    return $v;
}

sub new_uuid {
    open(my $fh, '<', '/proc/sys/kernel/random/uuid') or die "cannot generate uuid: $!\n";
    my $u = <$fh>;
    close($fh);
    chomp $u;
    ($u) = $u =~ m/^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/
        or die "bad uuid\n";
    return $u;
}

# ---------- configuration / secrets ----------

sub secret_path {
    my ($storeid, $kind) = @_;
    die "bad secret kind\n" if $kind !~ m/^(restic-pw|rest-pw)$/;
    return "/etc/pve/priv/storage/${storeid}.${kind}";
}

sub set_secret {
    my ($storeid, $kind, $value) = @_;
    my $path = secret_path($storeid, $kind);
    if (!defined($value) || $value eq '') {
        unlink $path;
        return;
    }
    die "secret must not contain newlines\n" if $value =~ m/[\r\n]/;
    mkdir "/etc/pve/priv/storage";
    PVE::Tools::file_set_contents($path, "$value\n", 0600, 1);
}

sub is_rest {
    my ($scfg) = @_;
    return ($scfg->{'restic-repo'} // '') =~ m!^rest:https?://!;
}

sub repo_location {
    my ($scfg) = @_;
    my $repo = $scfg->{'restic-repo'} // die "restic-repo not configured\n";
    if ($repo =~ m!^rest:(https?)://([^/\s@]+)(/[^\s@]*)?$!) {
        return $repo;
    }
    die "restic-repo must be an absolute local path or rest:http(s)://host[:port]/path"
        . " (without embedded credentials)\n"
        if $repo !~ m!^/! || $repo =~ m![\0\n]! || $repo =~ m!/\.\.(/|$)!;
    return $repo;
}

# Display form, never containing credentials.
sub repo_display {
    my ($scfg) = @_;
    return eval { repo_location($scfg) } // '<invalid>';
}

# ---------- TLS pinning ----------
# Default: system CAs. With 'restic-fingerprint' the server certificate is fetched when the storage is saved,
# compared with the pin and stored as the only trusted CA for this storage (restic --cacert semantics).

sub pin_path { return "/etc/pve/priv/storage/$_[0].ca.pem" }

# 'sha256:AA:BB..', 'aa bb ..' or plain hex -> 'AA:BB:..' (uppercase, 32 bytes) or undef.
sub normalize_fingerprint {
    my ($f) = @_;
    return undef if !defined($f);
    $f =~ s/^\s*//;
    $f =~ s/\s*$//;
    return undef if !length($f);
    $f =~ s/^sha-?256[:=\s]*//i;
    $f =~ s/[\s:_-]//g;
    return undef if $f !~ m/^[0-9a-fA-F]{64}$/;
    return join(':', uc($f) =~ m/(..)/g);
}

# A value that is present but is not a fingerprint must never fall back to system trust.
sub configured_fingerprint {
    my ($scfg) = @_;
    my $raw = $scfg->{'restic-fingerprint'};
    return undef if !defined($raw) || $raw eq '';
    my $fp = normalize_fingerprint($raw)
        or die "restic-fingerprint must be a SHA-256 fingerprint (64 hex digits)\n";
    return $fp;
}

# Fail closed for pinned HTTPS storages whose local trust material is gone.
# RESTIC_CACERT must never point at a missing file: restic would fall back to system trust.
sub pinned_ca {
    my ($scfg, $storeid) = @_;
    my $fp = configured_fingerprint($scfg);
    return undef if !defined($fp);
    my $pin = pin_path($storeid);
    my $pem = eval { PVE::Tools::file_get_contents($pin) } if -f $pin;
    die "$storeid: pinned certificate for restic-fingerprint is missing ($pin) - refusing to"
        . " connect with system trust\n" if !-f $pin;
    # restic trusts the whole file: it must be the certificate the fingerprint was verified for
    my $have = eval { certificate_fingerprint($pem // '') };
    die "$storeid: pinned certificate $pin is unusable or does not match restic-fingerprint -"
        . " refusing to connect with system trust\n" if !defined($have) || $have ne $fp;
    return $pin;
}

sub https_endpoint {
    my ($scfg) = @_;
    my ($scheme, $host, $port) = rest_endpoint($scfg) or return;
    return $scheme eq 'https' ? ($host, $port) : ();
}

# ($scheme, $host, $port) of a REST repository; an IPv6 literal is returned without its brackets.
sub rest_endpoint {
    my ($scfg) = @_;
    my ($scheme, $host, $port) = ($scfg->{'restic-repo'} // '')
        =~ m!^rest:(https?)://(\[[^\]]+\]|[^/:\s]+)(?::(\d+))?! or return;
    $host =~ s/^\[|\]$//g;
    return ($scheme, $host, $port // ($scheme eq 'https' ? 443 : 80));
}

# Returns ($pem, $fingerprint, $trusted) for the presented leaf certificate. $trusted reports the
# system trust store only; a configured fingerprint never depends on it.
sub fetch_server_cert {
    my ($host, $port) = @_;
    ($host) = $host =~ m/^([A-Za-z0-9.:_-]+)$/ or die "invalid host name\n";
    ($port) = $port =~ m/^(\d+)$/ or die "invalid port\n";
    local $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
    my ($out, $err) = ('', '');
    # openssl matches an address only against IP subject names, and needs brackets around IPv6
    my $is_ip = $host =~ m/:/ || $host =~ m/^\d+(?:\.\d+){3}$/;
    my $connect = ($host =~ m/:/ ? "[$host]" : $host) . ":$port";
    # -verify_return_error makes openssl abort on an untrusted chain: the certificate is still
    # printed, so the fingerprint can be compared whatever the system trust store says.
    eval { PVE::Tools::run_command(['openssl', 's_client', '-connect', $connect,
        ($is_ip ? ('-verify_ip', $host) : ('-servername', $host, '-verify_hostname', $host)), '-showcerts'], input => '', timeout => 20,
        outfunc => sub { $out .= "$_[0]\n" }, errfunc => sub { $err .= "$_[0]\n" }, noerr => 1) };
    my ($pem) = $out =~ m/(-----BEGIN CERTIFICATE-----\n.*?-----END CERTIFICATE-----\n)/s;
    die "no TLS certificate received from $host:$port\n" if !$pem;
    my $trusted = $out =~ m/Verification: OK/ ? 1 : 0;
    my $fp = certificate_fingerprint($pem);
    return ($pem, $fp, $trusted);
}

# SHA-256 fingerprint ('AA:BB:..') of the first certificate in a PEM text.
sub certificate_fingerprint {
    my ($pem) = @_;
    ($pem) = $pem =~ m/(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)/s
        or die "no certificate in PEM text\n";
    my ($out, $err) = ('', '');
    PVE::Tools::run_command(['openssl', 'x509', '-noout', '-fingerprint', '-sha256'], input => $pem,
        outfunc => sub { $out .= $_[0] }, errfunc => sub { $err .= $_[0] });
    $out =~ s/^.*=//;
    return normalize_fingerprint($out) // die "could not compute certificate fingerprint\n";
}

# ---------- local mount guard ----------

sub mount_paths {
    my %paths;
    open(my $fh, '<', '/proc/self/mountinfo') or die "cannot read mountinfo: $!\n";
    while (my $line = <$fh>) {
        my ($id, undef, undef, undef, $path) = split(/ /, $line);
        $path =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        $paths{$id} = $path;
    }
    close($fh);
    return \%paths;
}

sub mountpoints {
    my $paths = mount_paths();
    return { map { $paths->{$_} => $_ } keys %$paths };
}

sub local_path {
    my ($path) = @_;
    return '/' . join('/', grep { length && $_ ne '.' } split m!/!, $path);
}

sub mount_guard_path {
    my ($scfg) = @_;
    my $mp = $scfg->{is_mountpoint};
    return undef if !defined($mp) || $mp =~ m/^(no|0|off)$/i;
    return local_path(repo_location($scfg)) if $mp =~ m/^(yes|1|on)$/i;
    die "invalid explicit repository mount point\n" if $mp !~ m!^/! || $mp =~ m!/[.][.](/|$)!;
    return local_path($mp);
}

sub below_path {
    my ($path, $parent) = @_;
    return $path ne $parent && ($parent eq '/' || index($path, "$parent/") == 0);
}

sub handle_mount_id {
    my ($handle) = @_;
    my $fd = fileno($handle);
    open(my $info, '<', "/proc/self/fdinfo/$fd") or die "cannot read repository mount handle: $!\n";
    while (my $line = <$info>) {
        return $1 if $line =~ /^mnt_id:\s+(\d+)$/;
    }
    die "repository handle has no mount ID\n";
}

sub fd_path {
    return "/proc/$$/fd/" . fileno($_[0]);
}

sub local_binding {
    my ($scfg, $storeid) = @_;
    return if !exists $scfg->{'restic-local-binding'};
    my $binding = eval { decode_json($scfg->{'restic-local-binding'}) };
    die "$storeid: invalid local repository binding\n"
        if ref($binding) ne 'ARRAY' || @$binding != 3
        || grep { !defined($_) || ref($_) } @$binding;
    die "$storeid: invalid local repository binding\n"
        if $binding->[0] !~ m!^/! || $binding->[1] !~ /\A[0-9a-f]{64}\z/
        || $binding->[2] !~ /\A[0-9a-f]{64}\z/;
    return @$binding;
}

sub check_repository_mount {
    my ($handle, $repo, $expected, $storeid) = @_;
    my $id = handle_mount_id($handle);
    my $mounts = mount_paths();
    my $mp = $mounts->{$id};
    die "$storeid: repository mount changed or is not mounted\n" if !defined($mp);
    die "$storeid: expected mount point '$expected', repository is on '$mp'\n"
        if defined($expected) && $expected ne $mp;
    die "$storeid: repository is outside its mount point '$mp'\n"
        if $repo ne $mp && !below_path($repo, $mp);
    die "$storeid: unexpected mount below repository '$repo'\n"
        if grep { below_path($_, $repo) } values %$mounts;
    return ($mp, $id);
}

# Walk from an open root so neither a symlink nor a parent rename can redirect a lookup.
sub open_repository {
    my ($repo, $expected, $storeid, $create, $guard) = @_;
    die "$storeid: repository is outside the explicit mount point '$guard'\n"
        if defined($guard) && $repo ne $guard && !below_path($repo, $guard);
    sysopen(my $handle, '/', O_RDONLY | O_DIRECTORY) or die "cannot open /: $!\n";
    my $path_walked = '';
    my $guard_id = defined($guard) && $guard eq '/' ? handle_mount_id($handle) : undef;
    my $created_on;
    for my $dir (grep { length } split m!/!, $repo) {
        my $path = fd_path($handle) . "/$dir";
        my $next;
        if (!sysopen($next, $path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)) {
            die "$storeid: cannot open local repository directory '$repo': $!\n"
                if !$create || $! != ENOENT;
            die "$storeid: explicit mount point '$guard' is not mounted\n"
                if defined($guard) && !defined($guard_id);
            my (undef, $id) = check_repository_mount($handle, $repo, $expected, $storeid);
            $created_on //= $id;
            die "$storeid: repository mount changed during setup\n" if $created_on ne $id;
            mkdir(untaint($path), 0700) or die "$storeid: cannot create '$repo': $!\n";
            sysopen($next, $path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                or die "$storeid: cannot open new repository directory '$repo': $!\n";
        }
        $handle = $next;
        $path_walked .= "/$dir";
        if (defined($guard) && $path_walked eq $guard) {
            $guard_id = handle_mount_id($handle);
            die "$storeid: explicit mount point '$guard' is not mounted\n"
                if (mount_paths()->{$guard_id} // '') ne $guard;
        }
    }
    my ($mp, $id) = check_repository_mount($handle, $repo, $expected, $storeid);
    die "$storeid: repository mount changed during setup\n"
        if defined($created_on) && $created_on ne $id;
    return ($handle, $mp, $id, $guard_id);
}

sub config_fingerprint {
    my ($session, $allow_missing) = @_;
    my $storeid = $session->{storeid};
    my $path = fd_path($session->{anchor}) . '/config';
    if (!sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)) {
        return undef if $allow_missing && $! == ENOENT;
        die "$storeid: cannot read local repository config: $!\n";
    } else {
        die "$storeid: invalid local repository config file\n"
            if !-f $fh || handle_mount_id($fh) ne $session->{id};
        my $n = read($fh, my $data, 65537);
        die "$storeid: invalid local repository config size\n" if !$n || $n > 65536 || !eof($fh);
        return sha256_hex($data);
    }
}

sub check_fingerprint {
    my ($session) = @_;
    my $seen = config_fingerprint($session);
    die "$session->{storeid}: local repository config does not match the expected repository\n"
        if defined($session->{fingerprint}) && $seen ne $session->{fingerprint};
}

sub local_session {
    my ($scfg, $storeid, %opts) = @_;
    my $repo = local_path(repo_location($scfg));
    my ($expected, undef, $fingerprint) = local_binding($scfg, $storeid);
    my $legacy = mount_guard_path($scfg);
    die "$storeid: local repository has no recorded mount or explicit mount guard\n"
        if !defined($expected) && !$legacy && !$opts{setup};
    my ($anchor, $mount, $id, $guard_id) = open_repository($repo, $expected, $storeid, $opts{create}, $legacy);
    my $session = { anchor => $anchor, repo => $repo, mount => $mount, id => $id,
        guard => $legacy, guard_id => $guard_id, fingerprint => $fingerprint, storeid => $storeid };
    check_fingerprint($session) if !$opts{setup} || defined($fingerprint);
    return $session;
}

sub recheck_local_session {
    my ($session, $when, $setup) = @_;
    return if !$session;
    my $storeid = $session->{storeid};
    my $ok = eval {
        my ($current, undef, $id, $guard_id) =
            open_repository($session->{repo}, $session->{mount}, $storeid, 0, $session->{guard});
        my @old = stat($session->{anchor});
        my @new = stat($current);
        @old && @new && $id eq $session->{id} && $old[0] == $new[0] && $old[1] == $new[1]
            && ($guard_id // '') eq ($session->{guard_id} // '');
    };
    die "$storeid: repository mount changed $when" . ($@ ? ": $@" : "\n") if !$ok;
    check_fingerprint($session) if !$setup || defined($session->{fingerprint});
}

sub check_mount_guard {
    my ($scfg, $storeid) = @_;
    return if is_rest($scfg);
    return local_session($scfg, $storeid);
}

# ---------- restic invocation ----------

sub restic_env {
    my ($scfg, $storeid, $credentials, $session) = @_;

    my $pwfile = $credentials ? $credentials->{file} : secret_path($storeid, 'restic-pw');
    die "$storeid: restic repository password not configured\n" if !-f $pwfile;

    my $env = {
        RESTIC_REPOSITORY => repo_location($scfg),
        RESTIC_PASSWORD_FILE => $pwfile,
        RESTIC_CACHE_DIR => "/var/cache/proxrest/$storeid",
        RESTIC_PROGRESS_FPS => '0.1',
        HOME => '/root',
    };
    if (is_rest($scfg) && defined($scfg->{username})) {
        my $restpw = $credentials ? $credentials->{rest}
            : file_read_firstline(secret_path($storeid, 'rest-pw'));
        die "$storeid: REST username set but no REST password configured\n"
            if !defined($restpw);
        $env->{RESTIC_REST_USERNAME} = $scfg->{username};
        $env->{RESTIC_REST_PASSWORD} = $restpw;
    }
    if (is_rest($scfg)) {
        $env->{RESTIC_CACERT} = pinned_ca($scfg, $storeid);
        return ($env);
    }

    $session //= local_session($scfg, $storeid);
    $env->{RESTIC_REPOSITORY} = fd_path($session->{anchor});
    return ($env, $session);
}

# vzdump/pvedaemon run with taint checks; every value passed to exec has been
# validated (repository syntax, tag charset, uuid format) before this point.
sub untaint {
    my ($v) = @_;
    return undef if !defined($v);
    die "refusing value with NUL byte\n" if $v =~ m/\0/;
    ($v) = $v =~ m/^(.*)$/s;
    return $v;
}

sub untaint_env {
    my ($env) = @_;
    return { map { untaint($_) => untaint($env->{$_}) } keys %$env };
}

# Strip anything that looks like credentials from text we are about to log.
sub redact {
    my ($text) = @_;
    return '' if !defined($text);
    $text =~ s!(https?://)[^/\s@]+@!$1<redacted>@!g;
    return $text;
}

# Run restic with an argument vector (never a shell string).
# Returns ($exitcode, $stdout). Dies on non-zero exit unless noerr => 1.
# opts: input (string or '<&FD'), timeout, noerr, errfunc, outfunc (line cb),
sub run {
    my ($scfg, $storeid, $args, %opts) = @_;

    my ($raw_env, $session) = restic_env($scfg, $storeid, $opts{credentials}, $opts{session});
    recheck_local_session($session, "before running restic", $opts{setup_session});
    if ($opts{require_empty_local} && $session) {
        # Use the same pinned path that restic will initialize.
        if (opendir(my $dir, $raw_env->{RESTIC_REPOSITORY})) {
            local $! = 0;
            my @entries = readdir($dir);
            die "cannot read local repository destination: $!\n" if $!;
            die "local repository destination is not empty\n" if grep { $_ ne '.' && $_ ne '..' } @entries;
        } elsif ($! != ENOENT) {
            die "cannot open local repository destination: $!\n";
        }
    }
    my $env = untaint_env($raw_env);
    local @ENV{ keys %$env } = values %$env;
    local $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
    local $ENV{RESTIC_PASSWORD}; # never inherit
    delete $ENV{RESTIC_PASSWORD};

    my $out = '';
    my $err = '';
    my $outfunc = $opts{outfunc} // sub { $out .= "$_[0]\n" };
    my $errfunc = sub {
        my $l = redact($_[0]);
        $err = substr($err . "$l\n", -65536); # keep the tail: the fatal line comes last
        $opts{errfunc}->($l) if $opts{errfunc};
    };

    my %rc = (outfunc => $outfunc, errfunc => $errfunc);
    $rc{input} = $opts{input} if defined($opts{input});
    $rc{timeout} = $opts{timeout} if $opts{timeout};

    # callers (vzdump, pvedaemon) may ignore SIGCHLD, which breaks waitpid
    local $SIG{CHLD} = 'DEFAULT';
    my $code = 0;
    my @cmd = map { untaint($_) } ($RESTIC, @$args);
    $rc{input} = untaint($rc{input}) if defined($rc{input}) && $rc{input} =~ m/^<&\d+$/;
    if (defined($BACKUP_LOCK_DEADLINE)) {
        my $remaining = $BACKUP_LOCK_DEADLINE - clock_gettime(CLOCK_MONOTONIC);
        die "backup operation timed out while holding the Proxmox cluster lock\n" if $remaining <= 0;
        $rc{timeout} = $remaining if !$rc{timeout} || $rc{timeout} > $remaining;
    }
    if (takes_lock($args)) {
        my $wait = $LOCK_WAIT;
        $wait = $rc{timeout} - $LOCK_WAIT_MARGIN if $rc{timeout} && $rc{timeout} - $LOCK_WAIT_MARGIN < $wait;
        push @cmd, '--retry-lock', int($wait) . 's' if $wait >= 1;
        @cmd = lock_owner_command(@cmd);
    }
    eval { run_command(\@cmd, %rc) };
    if (my $e = $@) {
        if ($e =~ m/\bfailed: exit code (\d+)$/m || $e =~ m/^exit code (\d+)$/m) {
            $code = $1;
        } else {
            die "restic $args->[0] failed: " . redact($e);
        }
    }
    recheck_local_session($session, "while running restic", $opts{setup_session});
    # exit 11: name the holders so the operator can see what blocks the repository
    $err .= lock_summary($scfg, $storeid) if $code == 11 && $args->[0] ne 'unlock';
    if ($code != 0 && !$opts{noerr}) {
        my $why = $EXIT{$code} // "exit code $code";
        my $tail = $err;
        $tail =~ s/\s+$//;
        $tail = substr($tail, -2000) if length($tail) > 2000;
        die "restic $args->[0] failed ($why): $tail\n";
    }
    return wantarray ? ($code, $out, $err) : $out;
}

# ---------- repository locks ----------
# restic records each lock holder as JSON (hostname, pid, time, exclusive) and never removes a dead one
# on its own. `restic unlock` is not safe to run automatically: it also removes any other host's lock
# that looks older than 30 minutes, and two hosts may share a hostname. So every lock-taking restic
# command runs in a private UTS namespace whose hostname carries this machine's random boot ID, and only
# a lock bearing it is ever removed automatically, by deleting that one lock object.
#
#   stale       taken by this machine and its process is gone (or taken before its last reboot)
#   active      its process is running here (a reused PID also counts: the lock is then kept)
#   unverified  same hostname but no proof this machine took it
#   remote      recorded by another host
#   unknown     unreadable or without a usable PID
sub takes_lock {
    my ($args) = @_;
    return $args->[0] =~ /\A(?:backup|forget|prune|check)\z/ && !grep { $_ eq '--no-lock' } @$args;
}

sub boot_id {
    open(my $fh, '<', $BOOT_ID_FILE) or return undef;
    my $id = <$fh> // '';
    $id =~ s/[-\s]//g;
    return $id =~ /\A([0-9a-f]{32})\z/ ? $1 : undef;
}

sub lock_hostname {
    my $boot = boot_id() // return undef;
    my ($node) = hostname() =~ /\A([A-Za-z0-9._-]{1,27})/ or return undef;
    return "$node.prx-$boot";    # at most 64 characters, the kernel's hostname limit
}

# Boot IDs this machine has tagged locks with: a lock from an earlier one cannot have a live holder.
sub known_boots {
    open(my $fh, '<', "$STATE_DIR/boot-ids") or return {};
    return { map { /\A([0-9a-f]{32})$/ ? ($1 => 1) : () } <$fh> };
}

sub record_boot {
    my $boot = boot_id() // return;
    return if known_boots()->{$boot};
    mkdir $STATE_DIR, 0700;
    open(my $fh, '>>', "$STATE_DIR/boot-ids") or return;
    print $fh "$boot\n";
    close($fh);
}

my $can_tag;
sub can_tag_locks {
    $can_tag //= ($> == 0 && -x $UNSHARE
        && eval { run_command([$UNSHARE, '--uts', '/bin/true'], quiet => 1); 1 }) ? 1 : 0;
    return $can_tag;
}

# unshare and sh both exec, so restic keeps the process ID that signals and timeouts are sent to.
# Without a namespace the command still runs; its lock is then left to the operator.
sub lock_owner_command {
    my (@cmd) = @_;
    my $name = lock_hostname();
    return @cmd if !defined($name) || !can_tag_locks();
    record_boot();
    return (map { untaint($_) } ($UNSHARE, '--uts', '/bin/sh', '-c', 'hostname "$1"; shift; exec "$@"',
        'proxrest-restic', $name, @cmd));
}

sub classify_lock {
    my ($lock, $localhost, $alive, $own, $boots) = @_;
    my $host = $lock->{hostname} // '';
    my $pid = $lock->{pid} // '';
    if (defined($own) && $host eq $own) {
        return 'unknown' if $pid !~ /\A[1-9]\d*\z/;
        return $alive->($pid) ? 'active' : 'stale';
    }
    return 'stale' if $host =~ /\.prx-([0-9a-f]{32})\z/ && $boots && $boots->{$1}
        && defined($own) && index($own, ".prx-$1") < 0;
    return 'remote' if $host ne $localhost;
    return 'unknown' if $pid !~ /\A[1-9]\d*\z/;
    return $alive->($pid) ? 'active' : 'unverified';
}

sub pid_alive {
    my ($pid) = @_;
    # tainted input (lock JSON, /proc): kill() refuses it under -T, so untaint digits only
    ($pid) = ($pid // '') =~ /^([1-9]\d*)$/ or return 0;
    return 0 if !kill(0, $pid) && !$!{EPERM};
    # a killed, not yet reaped process holds nothing
    open(my $fh, '<', "/proc/$pid/stat") or return 1;
    return (<$fh> // '') =~ /\) Z / ? 0 : 1;
}

sub lock_holders {
    my ($scfg, $storeid) = @_;
    my $ids = run($scfg, $storeid, ['list', 'locks', '--no-lock'], timeout => 60);
    my ($own, $boots) = (lock_hostname(), known_boots());
    my @holders;
    for my $id (split(/\n/, $ids)) {
        die "invalid repository lock ID\n" if $id !~ /\A[0-9a-f]{64}\z/;
        my $raw = eval { run($scfg, $storeid, ['cat', 'lock', '--no-lock', $id], noerr => 1, timeout => 60) };
        my $lock = defined($raw) ? eval { decode_json($raw) } : undef;
        my $entry = ref($lock) eq 'HASH' ? $lock : {};
        my $state = ref($lock) eq 'HASH'
            ? classify_lock($lock, hostname(), \&pid_alive, $own, $boots) : 'unknown';
        push @holders, { %$entry, id => $id, state => $state };
    }
    return @holders;
}

sub describe_lock {
    my ($h) = @_;
    return sprintf("lock %s: %s%s, pid %s on %s since %s", substr($h->{id}, 0, 8), $h->{state},
        $h->{exclusive} ? ' (exclusive)' : '', $h->{pid} // '?', $h->{hostname} // '?', $h->{time} // '?');
}

# One line per holder, for error messages (ids shortened, no credentials involved).
sub lock_summary {
    my ($scfg, $storeid) = @_;
    my @h = eval { lock_holders($scfg, $storeid) };
    return join('', map { "\n  " . describe_lock($_) } @h);
}

# HTTP client for a REST repository, with the storage's credentials and TLS trust. Never follows
# redirects: the credentials belong to the configured endpoint.
sub rest_client {
    my ($scfg, $storeid, %args) = @_;
    require HTTP::Tiny;
    require MIME::Base64;
    my $base = repo_location($scfg);
    $base =~ s/^rest://;
    die "invalid repository URL for a REST query\n" if $base =~ /[?#]/;
    $base =~ s!/*$!/!;
    my $ca = pinned_ca($scfg, $storeid);
    my %headers = (Accept => 'application/vnd.x.restic.rest.v2');
    if (defined($scfg->{username})) {
        my $pw = file_read_firstline(secret_path($storeid, 'rest-pw'));
        die "REST password missing\n" if !defined($pw);
        $headers{Authorization} = 'Basic ' . MIME::Base64::encode_base64("$scfg->{username}:$pw", '');
    }
    my $http = HTTP::Tiny->new(verify_SSL => 1, max_redirect => 0, default_headers => \%headers,
        (defined($ca) ? (SSL_options => { SSL_ca_file => $ca }) : ()), %args);
    return ($http, $base);
}

# Delete exactly one lock object. Append-only REST servers permit this for locks.
sub remove_lock {
    my ($scfg, $storeid, $id) = @_;
    ($id) = $id =~ /\A([0-9a-f]{64})\z/ or die "invalid repository lock ID\n";
    if (is_rest($scfg)) {
        my ($http, $base) = rest_client($scfg, $storeid, timeout => 10);
        my $res = $http->delete(untaint("${base}locks/$id"));
        die "REST server refused to delete the lock ($res->{status})\n"
            if !$res->{success} && $res->{status} != 404;
        return;
    }
    my $session = local_session($scfg, $storeid);
    unlink(fd_path($session->{anchor}) . "/locks/$id") or $! == ENOENT
        or die "cannot delete the lock: $!\n";
    recheck_local_session($session, 'while deleting a lock');
}

# Remove the locks this machine provably left behind; report every other holder and leave it alone.
# Success is claimed only for locks verified absent afterwards. Returns that number.
# $logfunc->(level, message).
sub clear_stale_locks {
    my ($scfg, $storeid, $logfunc) = @_;
    my @holders = lock_holders($scfg, $storeid);
    my @stale;
    for my $h (@holders) {
        if ($h->{state} eq 'stale') {
            push @stale, $h;
        } elsif ($h->{state} eq 'active') {
            $logfunc->('info', 'repository ' . describe_lock($h));
        } else {
            $logfunc->('warn', 'repository ' . describe_lock($h) . ' - left in place, ownership cannot be'
                . " proven. Once no client is using the repository, run 'proxrest unlock $storeid'");
        }
    }
    return 0 if !@stale;
    my %failed;
    for my $h (@stale) {
        next if eval { remove_lock($scfg, $storeid, $h->{id}); 1 };
        $failed{ $h->{id} } = $@ =~ s/\s+\z//r;
    }
    # a delete reporting success is not proof: confirm against the repository before claiming it
    my %left = eval { map { $_->{id} => 1 } lock_holders($scfg, $storeid) };
    if (my $e = $@) {
        $logfunc->('err', 'stale lock removal could not be verified (' . ($e =~ s/\s+\z//r)
            . '); check the repository locks');
        return 0;
    }
    my $removed = 0;
    for my $h (@stale) {
        if ($left{ $h->{id} }) {
            $logfunc->('err', 'stale repository ' . describe_lock($h) . ' was not removed ('
                . ($failed{ $h->{id} } // 'still listed') . ')');
        } else {
            $logfunc->('warn', 'removed stale repository ' . describe_lock($h)
                . ', left by an interrupted process on this host (verified absent)');
            $removed++;
        }
    }
    return $removed;
}

# Cancellation must stay a failure of the task, never be downgraded to a warning.
sub interrupted {
    my ($error) = @_;
    return ($error // '') =~ /interrupted by signal|\(interrupted\)|\(exit 130\)|received interrupt/;
}

# A wrong password is refused when a changed one is saved. An unreachable repository is not proof
# of anything and may be saved.
sub verify_credentials {
    my ($scfg, $storeid, $secrets) = @_;
    my $stored = sub {
        my $path = secret_path($storeid, $_[0]);
        return -f $path ? file_read_firstline($path) : undef;
    };
    my $pw = exists($secrets->{'restic-password'}) ? $secrets->{'restic-password'} : $stored->('restic-pw');
    return if !length($pw // '');
    my $rest = exists($secrets->{password}) ? $secrets->{password} : $stored->('rest-pw');
    die "passwords must not contain newlines or NUL bytes\n" if grep { /[\r\n\0]/ } $pw, $rest // '';
    my $tmp = File::Temp->new(TMPDIR => 1, TEMPLATE => 'proxrest-XXXXXX');
    print {$tmp} "$pw\n" or die "could not write temporary repository password\n";
    close($tmp) or die "could not close temporary repository password\n";

    my ($state, $detail) = probe($scfg, $storeid, timeout => 8,
        credentials => { file => $tmp->filename, rest => $rest });
    return if $state eq 'ok';
    die "The Restic repository password is incorrect. The previous settings were kept.\n"
        if $state eq 'wrong-password';
    die "The REST server rejected the username or password. The previous settings were kept.\n"
        if ($detail // '') =~ /\b(?:401 Unauthorized|403 Forbidden)\b/;
    warn "proxrest: $storeid: the new credentials could not be verified (repository $state); saved anyway\n";
    return;
}

# Probe the repository and classify the result. Never initializes anything.
# Returns 'ok', 'absent', 'wrong-password', 'locked', 'unavailable'.
sub probe {
    my ($scfg, $storeid, %opts) = @_;
    my ($code, undef, $err) = eval {
        run($scfg, $storeid, ['cat', 'config', '--no-lock'], noerr => 1, timeout => 60, %opts);
    };
    if (my $e = $@) {
        return ('unavailable', $e);
    }
    return ('ok') if $code == 0;
    return ('absent', $err) if $code == 10;
    return ('wrong-password', $err) if $code == 12;
    return ('locked', $err) if $code == 11;
    return ('unavailable', $err);
}

# PVE's storage-create hook runs under the storage configuration lock. Use
# temporary credentials and bound network operations before saving anything.
sub setup_repository {
    my ($scfg, $storeid, $repo_pw, $rest_pw, $attach_only) = @_;
    die "repository password is required\n" if !defined($repo_pw) || $repo_pw eq '';
    die "passwords must not contain newlines or NUL bytes\n"
        if $repo_pw =~ /[\r\n\0]/ || ($rest_pw // '') =~ /[\r\n\0]/;
    die "REST username and password are both required for authentication\n"
        if is_rest($scfg) && !!length($scfg->{username} // '') != !!length($rest_pw // '');

    my $tmp = File::Temp->new(TMPDIR => 1, TEMPLATE => 'proxrest-XXXXXX');
    print {$tmp} "$repo_pw\n" or die "could not write temporary repository password\n";
    close($tmp) or die "could not close temporary repository password\n";

    my %opts = (timeout => 8, credentials => { file => $tmp->filename, rest => $rest_pw });
    if (!is_rest($scfg)) {
        my $session = local_session($scfg, $storeid, setup => 1, create => !$attach_only);
        return setup_local_repository($scfg, $storeid, $session, \%opts, $attach_only);
    }

    my ($state) = probe($scfg, $storeid, %opts);
    return if $state eq 'ok';
    die "The Restic repository password is incorrect.\n" if $state eq 'wrong-password';
    die "Could not open the Restic repository. Check the location, network and REST credentials.\n"
        if $state ne 'absent';
    eval { run($scfg, $storeid, ['init', '--no-cache'], %opts, require_empty_local => 1) };
    die "Could not initialize the Restic repository. Check that the destination is empty and writable.\n" if $@;
}

# Use one pinned directory for the entire local setup. Fingerprint the same bytes
# before and after authentication so the stored ID and fingerprint describe one config.
sub setup_local_repository {
    my ($scfg, $storeid, $session, $opts, $attach_only, $init_only) = @_;
    my %run_opts = (%$opts, session => $session, setup_session => 1);
    my $fingerprint = config_fingerprint($session, 1);
    my ($code, $out) = run($scfg, $storeid, ['cat', 'config', '--no-lock'], %run_opts, noerr => 1);
    die "The Restic repository password is incorrect.\n" if $code == 12;
    if ($code == 10 && !defined($fingerprint) && !$attach_only) {
        warn "proxrest: $storeid: backups on the root filesystem share space with the host system\n"
            if $session->{mount} eq '/';
        eval { run($scfg, $storeid, ['init', '--no-cache'], %run_opts, require_empty_local => 1) };
        if (my $error = $@) {
            die "Could not initialize the Restic repository. Check that the destination is empty and writable. $error";
        }
        $fingerprint = config_fingerprint($session);
        (undef, $out) = run($scfg, $storeid, ['cat', 'config', '--no-lock'], %run_opts);
    } elsif ($code != 0 || !defined($fingerprint)) {
        die "$storeid: could not open existing local Restic repository\n";
    } elsif ($init_only) {
        die "refusing to initialize: repository already exists\n";
    }
    my $id = config_id($out) // die "$storeid: invalid Restic repository ID\n";
    $session->{fingerprint} = $fingerprint;
    recheck_local_session($session, 'during setup');
    return encode_json([$session->{mount}, $id, $fingerprint]);
}

# Explicit repository initialization. Refuses if anything already answers.
sub init_repo {
    my ($scfg, $storeid) = @_;
    if (!is_rest($scfg)) {
        die "$storeid: refusing to initialize an enrolled repository\n"
            if exists($scfg->{'restic-local-binding'});
        die "$storeid: repository requires an explicit mount guard\n" if !mount_guard_path($scfg);
        my $session = local_session($scfg, $storeid, setup => 1, create => 1);
        setup_local_repository($scfg, $storeid, $session, { timeout => 60 }, 0, 1);
        return;
    }

    my ($state, $detail) = probe($scfg, $storeid);
    die "refusing to initialize: repository already exists\n" if $state eq 'ok';
    die "refusing to initialize: wrong password for existing repository\n"
        if $state eq 'wrong-password';
    die "refusing to initialize: repository state '$state' - " . redact($detail // '') . "\n"
        if $state ne 'absent';
    run($scfg, $storeid, ['init']);
}

# ---------- tags ----------

sub extra_tags {
    my ($scfg) = @_;
    return [grep { length } split(/[;\s]+/, $scfg->{'restic-extra-tags'} // '')];
}

sub tags_to_hash {
    my ($tags) = @_;
    my $h = {};
    for my $t (@{ $tags // [] }) {
        if ($t =~ m/^([a-z][a-z0-9-]*):(.*)$/) {
            # duplicated keys make a snapshot ambiguous
            $h->{_dup}->{$1} = 1 if exists $h->{$1};
            $h->{$1} = $2;
        } else {
            $h->{_flag}->{$t} = 1;
        }
    }
    return $h;
}

# Common tags for every snapshot of one logical backup.
sub base_tags {
    my ($b) = @_;
    my @t = (
        $APP_TAG,
        "schema:$SCHEMA",
        'ns:' . check_value('namespace', $b->{ns}),
        'type:' . ($b->{type} =~ m/^(qemu|lxc)$/ ? $b->{type} : die "bad type\n"),
        'vmid:' . ($b->{vmid} =~ m/^[1-9][0-9]{2,8}$/ ? $b->{vmid} : die "bad vmid\n"),
        'guest:' . check_value('guest id', $b->{guest}),
        'backup:' . ($b->{uuid} =~ $UUID_RE ? $b->{uuid} : die "bad backup uuid\n"),
    );
    push @t, 'name:' . $b->{name} if safe_value($b->{name});
    push @t, map { check_value('extra tag', $_) } @{ $b->{extra_tags} // [] };
    return @t;
}

# ---------- orphan cleanup ----------

# restic snapshot time (RFC 3339, fractional seconds, Z or +hh:mm) -> epoch, undef if unparsable.
sub snapshot_epoch {
    my ($t) = @_;
    return undef if ($t // '') !~ m/^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)$/;
    require Time::Local;
    my $e = Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1);
    if ($7 ne 'Z') {
        my ($sign, $h, $m) = $7 =~ m/^([+-])(\d\d):(\d\d)$/;
        my $off = ($h * 3600 + $m * 60) * ($sign eq '-' ? -1 : 1);
        $e -= $off;
    }
    return $e;
}

# Split uncommitted groups into those old enough to remove and those left alone.
# A group is eligible only when EVERY snapshot is at least $min_age seconds old and parsable.
sub select_orphans {
    my ($incomplete, $snaps, $now, $min_age) = @_;
    my %time = map { $_->{id} => snapshot_epoch($_->{time}) } @$snaps;
    my (@old, @young);
    for my $g (@$incomplete) {
        my @t = map { $time{$_} } @{ $g->{snapshots} };
        my $ok = @t && !grep { !defined($_) || $now - $_ < $min_age } @t;
        push @{ $ok ? \@old : \@young }, $g;
    }
    return (\@old, \@young);
}

# ---------- catalogue ----------

# Read-only catalogue commands may use more parallel connections to a REST server: restic's default of
# 5 makes loading hundreds of small snapshot files latency-bound (900 snapshots: 10 s at 50 ms round
# trip with 5 connections, 3.8 s with 16). Bounded, REST only, never used for backups.
our $REST_READ_CONNECTIONS = 16;
sub read_options {
    my ($scfg) = @_;
    return is_rest($scfg) ? ('-o', "rest.connections=$REST_READ_CONNECTIONS") : ();
}

sub list_snapshots {
    my ($scfg, $storeid, $uuid, $complete) = @_;
    die "bad backup uuid\n" if defined($uuid) && $uuid !~ $UUID_RE;
    # Restic ORs repeated --tag options and ANDs tags in a single option.
    my @tags = defined($uuid)
        ? ("$APP_TAG,backup:$uuid", "$APP_TAG,notes-for:$uuid", "$APP_TAG,metadata-for:$uuid")
        : ($APP_TAG);
    # --no-lock: snapshot files are immutable; listing must work read-only and
    # must not contend with running backups.
    my $snapshot_error;
    my $out = run($scfg, $storeid, ['snapshots', '--json', '--no-lock', read_options($scfg), map { ('--tag', $_) } @tags],
        timeout => 300, errfunc => sub { $snapshot_error //= $_[0] if $_[0] =~ /failed to load snapshot/i });
    # Restic skips unreadable snapshots with exit status 0, including ones whose tags it cannot see.
    # A caller about to delete must not act on that: a point whose commit was skipped looks uncommitted.
    if (defined($snapshot_error)) {
        die "incomplete restic snapshot listing: $snapshot_error\n" if $complete || defined($BACKUP_LOCK_DEADLINE);
        warn "proxrest: '$storeid': some snapshots could not be read, so backups may be missing from this"
            . " listing: $snapshot_error\n";
    }
    my $list = eval { decode_json($out) };
    die "unable to parse restic snapshot list: $@" if $@;
    die "unexpected restic snapshot list\n" if ref($list) ne 'ARRAY';
    return $list;
}

sub note_identity {
    my ($snap) = @_;
    my $tags = tags_to_hash($snap->{tags});
    my ($uuid, $revision, $edit) = @{$tags}{'notes-for', 'notes-revision', 'notes-edit'};
    return if !$tags->{_flag}->{$APP_TAG} || exists($tags->{backup}) || keys %{ $tags->{_dup} // {} };
    return if ($uuid // '') !~ $UUID_RE || ($edit // '') !~ $UUID_RE || ($revision // '') !~ /\A[1-9][0-9]{0,11}\z/;
    return if ($snap->{id} // '') !~ /\A[0-9a-f]{64}\z/;
    return ($uuid, $revision, $edit);
}

my $NOTES_FILE = 'notes.json';
my $METADATA_FILE = 'metadata.json';

sub read_notes {
    my ($scfg, $storeid, $point, $reader) = @_;
    my $snap = $point->{note_snapshot} or return undef;
    $reader //= sub { catalogue_file($scfg, $storeid, @_) };
    my ($raw, $error) = $reader->($snap, "/$NOTES_FILE");
    die "$error\n" if defined($error);
    my $data = eval { decode_json($raw) };
    die "invalid notes for recovery point $point->{uuid}\n"
        if ref($data) ne 'HASH' || ($data->{backup_uuid} // '') ne $point->{uuid}
        || !defined($data->{notes}) || ref($data->{notes});
    return $data->{notes};
}

sub metadata_uuids {
    my ($snap) = @_;
    my @tags = @{ $snap->{tags} // [] };
    return if !grep { $_ eq $APP_TAG } @tags;
    my %uuids;
    for my $tag (@tags) {
        next if $tag !~ /\Ametadata-for:(.+)\z/ || $1 !~ $UUID_RE;
        $uuids{substr($tag, length('metadata-for:'))} = 1;
    }
    return keys %uuids;
}

sub read_metadata {
    my ($scfg, $storeid, $point, $reader) = @_;
    my $uuid = $point->{uuid};
    die "invalid or conflicting metadata revisions for recovery point $uuid\n" if $point->{metadata_error};
    my $snap = $point->{metadata_snapshot};
    return { protected => 0, notes => read_notes($scfg, $storeid, $point, $reader) } if !$snap;

    $reader //= sub { catalogue_file($scfg, $storeid, @_) };
    my ($raw, $error) = $reader->($snap, "/$METADATA_FILE");
    die "$error\n" if defined($error);
    my $data = eval { decode_json($raw) };
    die "invalid or unsupported metadata for recovery point $uuid\n"
        if ref($data) ne 'HASH' || ($data->{backup_uuid} // '') ne $uuid
        || ($data->{schema} // '') ne '1' || ($data->{revision} // '') ne $point->{metadata_revision}
        || !exists($data->{notes}) || ref($data->{notes})
        || ($data->{protected} // '') !~ /\A[01]\z/;
    return $data;
}

sub read_protected {
    my ($scfg, $storeid, $point) = @_;
    return 0 if !$point->{metadata_snapshot} && !$point->{metadata_error};
    return read_metadata($scfg, $storeid, $point)->{protected};
}

sub write_metadata {
    my ($scfg, $storeid, $point, $attribute, $value) = @_;
    my $uuid = $point->{uuid};
    my $data = read_metadata($scfg, $storeid, $point);
    $data->{$attribute} = $value;
    my $revision = ($point->{metadata_revision} // 0) + 1;
    die "backup metadata revision limit reached\n" if $revision > 999999999999;
    die "backup notes exceed 64 KiB when encoded\n"
        if length(encode_json({ backup_uuid => $uuid, notes => $data->{notes} })) > 65536;
    my $input = encode_json({ schema => 1, backup_uuid => $uuid, revision => $revision,
        notes => $data->{notes}, protected => 0 + $data->{protected} });
    run($scfg, $storeid, ['backup', '--stdin', '--stdin-filename', $METADATA_FILE, '--host', hostname(),
        '--tag', "$APP_TAG,metadata-for:$uuid,metadata-revision:$revision"], input => $input, timeout => 300);
    return;
}

sub metadata_head {
    my ($members) = @_;
    my %by_revision;
    for my $member (@$members) {
        my ($snap, $tags) = @{$member}{qw(snap tags)};
        my $revision = $tags->{'metadata-revision'};
        return (metadata_error => 1) if exists($tags->{backup}) || exists($tags->{'notes-for'})
            || keys %{ $tags->{_dup} // {} } || ($revision // '') !~ /\A[1-9][0-9]{0,11}\z/
            || ($snap->{id} // '') !~ /\A[0-9a-f]{64}\z/;
        $by_revision{$revision}->{$snap->{id}} = $snap;
    }
    my ($latest) = sort { $b <=> $a } keys %by_revision;
    return if !defined($latest);
    my @heads = values %{ $by_revision{$latest} };
    return (metadata_error => 1) if @heads != 1;
    return (metadata_snapshot => $heads[0], metadata_revision => $latest);
}

sub snapshot_size {
    my ($snap) = @_;
    my $s = $snap->{summary} // {};
    return $s->{total_bytes_processed} // 0;
}

sub fmt_time {
    my ($epoch) = @_;
    return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($epoch));
}

sub volname_for {
    my ($type, $vmid, $epoch, $uuid) = @_;
    return "$type/$vmid/" . fmt_time($epoch) . "/$uuid";
}

sub parse_archive_name {
    my ($name) = @_;
    $name =~ s!^backup/!!;
    if ($name =~ m!^(qemu|lxc)/([1-9][0-9]{2,8})/(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)/([0-9a-f-]{36})$!) {
        my ($type, $vmid, $time, $uuid) = ($1, $2, $3, $4);
        die "bad backup uuid in volume name\n" if $uuid !~ $UUID_RE;
        return { type => $type, vmid => $vmid, time => $time, uuid => $uuid };
    }
    die "unable to parse restic volume name '$name'\n";
}

# Group provider snapshots into logical recovery points.
# Returns ($points, $rejected): points are complete and validated, rejected
# are commit records that failed validation (with reason). Groups without a
# commit are incomplete and are only reported via $incomplete.
sub group_points {
    my ($snaps) = @_;

    my (%by_uuid, %notes, %note_members, %metadata_members);
    for my $s (@$snaps) {
        my $t = tags_to_hash($s->{tags});
        next if !$t->{_flag}->{$APP_TAG};
        for my $uuid (metadata_uuids($s)) {
            push @{ $metadata_members{$uuid} }, { snap => $s, tags => $t };
            $by_uuid{$uuid} //= [];
        }
        if (defined(my $uuid = $t->{backup})) {
            push @{ $by_uuid{$uuid} }, { snap => $s, tags => $t };
        } elsif (exists($t->{'notes-for'})) {
            my ($uuid, $revision, $edit) = note_identity($s);
            next if !defined($uuid);
            push @{ $note_members{$uuid} }, { snap => $s, tags => $t };
            $by_uuid{$uuid} //= [];
            my $previous = $notes{$uuid};
            # A revision advances the last observed one. Concurrent edits on different nodes can
            # share a revision, so break ties consistently without relying on host clocks.
            if (!$previous || $revision > $previous->{note_revision}
                || ($revision == $previous->{note_revision} && $edit gt $previous->{note_edit})) {
                $notes{$uuid} = { note_snapshot => $s, note_revision => $revision, note_edit => $edit };
            }
        }
    }

    my (@points, @rejected, @incomplete);
    UUID: for my $uuid (sort keys %by_uuid) {
        my $members = $by_uuid{$uuid};
        my @commits = grep { ($_->{tags}->{component} // '') eq 'commit' } @$members;

        my $reject = sub { push @rejected, { uuid => $uuid, reason => $_[0] }; };

        if (!@commits) {
            my @orphans = (@$members, @{ $note_members{$uuid} // [] }, @{ $metadata_members{$uuid} // [] });
            my %seen;
            @orphans = grep { !$seen{ $_->{snap}->{id} }++ } @orphans;
            push @incomplete, {
                uuid => $uuid,
                snapshots => [map { $_->{snap}->{id} } @orphans],
                newest => (sort map { $_->{snap}->{time} } @orphans)[-1],
                tags => $orphans[0]->{tags},
                members => scalar(@$members),
            };
            next;
        }
        if ($uuid !~ $UUID_RE) { $reject->('malformed backup uuid'); next; }
        if (@commits > 1) { $reject->('duplicate commit records'); next; }

        my $c = $commits[0];
        my $ct = $c->{tags};
        if (($ct->{schema} // '') ne $SCHEMA) { $reject->("unsupported schema '" . ($ct->{schema} // '') . "'"); next; }
        if ($ct->{_dup} && %{ $ct->{_dup} }) { $reject->('duplicate tag keys on commit'); next; }
        for my $k (qw(ns type vmid guest time parts)) {
            if (!defined($ct->{$k})) { $reject->("commit lacks '$k'"); next UUID; }
        }
        if ($ct->{type} !~ m/^(qemu|lxc)$/ || $ct->{vmid} !~ m/^[1-9][0-9]{2,8}$/ || $ct->{time} !~ m/^\d{1,12}$/) {
            $reject->('malformed commit tags'); next;
        }

        if (!safe_value($ct->{ns}) || !safe_value($ct->{guest})
            || (defined($ct->{name}) && !safe_value($ct->{name}))) {
            $reject->('malformed identity tags'); next;
        }

        my %components;
        for my $part (split(/\+/, $ct->{parts}, -1)) {
            if ($part !~ $COMPONENT_RE || $part eq 'commit') { $reject->("malformed part '$part'"); next UUID; }
            if (exists($components{$part})) { $reject->("duplicate part '$part'"); next UUID; }
            my @m = grep { ($_->{tags}->{component} // '') eq $part } @$members;
            if (!@m) { $reject->("missing component '$part'"); next UUID; }
            if (@m > 1) { $reject->("ambiguous component '$part'"); next UUID; }
            my $mt = $m[0]->{tags};
            if ($mt->{_dup} && %{ $mt->{_dup} }) { $reject->("duplicate tag keys on '$part'"); next UUID; }
            for my $k (qw(schema ns type vmid guest name)) {
                if (($mt->{$k} // '') ne ($ct->{$k} // '')) {
                    $reject->("component '$part' has foreign '$k'"); next UUID;
                }
            }
            if (($m[0]->{snap}->{hostname} // '') ne ($c->{snap}->{hostname} // '')) {
                $reject->("component '$part' has foreign hostname"); next UUID;
            }
            $components{$part} = $m[0]->{snap};
        }
        if (@$members != 1 + keys %components) { $reject->('undeclared components'); next; }
        if (!$components{config}) { $reject->('missing mandatory config component'); next; }
        if ($ct->{type} eq 'lxc' ? !$components{rootfs} : !grep { /^disk-/ } keys %components) {
            $reject->('missing mandatory guest payload'); next;
        }

        my $size = 0;
        $size += snapshot_size($_) for values %components;

        push @points, {
            uuid => $uuid,
            type => $ct->{type},
            vmid => int($ct->{vmid}),
            ns => $ct->{ns},
            guest => $ct->{guest},
            name => $ct->{name},
            node => $c->{snap}->{hostname},
            ctime => int($ct->{time}),
            commit => $c->{snap},
            components => \%components,
            size => $size || 1,
            volname => 'backup/' . volname_for($ct->{type}, $ct->{vmid}, $ct->{time}, $uuid),
            %{ $notes{$uuid} // {} },
            metadata_head($metadata_members{$uuid} // []),
        };
    }

    @points = sort { $a->{ctime} <=> $b->{ctime} || $a->{uuid} cmp $b->{uuid} } @points;
    return (\@points, \@rejected, \@incomplete);
}

# ---------- disposable validation cache ----------
#
# Validating one recovery point costs two restic invocations (manifest and guest config read-back).
# For routine inventory browsing the result is remembered, one small JSON file per successfully
# validated point, under the storage's existing local cache directory. The cache is only an
# optimisation of "validation already succeeded for exactly these immutable snapshots":
#   * the repository stays authoritative: membership always comes from `restic snapshots`;
#   * the key covers the repository ID, the validation schema version, the commit snapshot ID and the
#     exact component snapshot IDs, so any change of membership is a miss;
#   * only successes are stored (a rejection or a transient failure is never remembered);
#   * only browsing (use_cache) reads it; restore, retention and deletion always validate afresh;
#   * entries hold no credentials and no guest configuration;
#   * any missing, malformed, foreign-owned or wrongly-permitted entry is simply a miss, and every
#     cache failure is swallowed: removing the whole directory only makes the next listing slower.
our $CACHE_ROOT = '/var/cache/proxrest';
our $VALIDATION_SCHEMA = 1;
my $CACHE_SUBDIR = 'catalogue';
my $CACHE_ENTRY_MAX = 65536;

# Restic repository ID (`restic cat config`), undef when it cannot be read.
sub repo_identity {
    my ($scfg, $storeid) = @_;
    if (!is_rest($scfg) && exists($scfg->{'restic-local-binding'})) {
        my $session = eval { local_session($scfg, $storeid) } or return undef;
        return (local_binding($scfg, $storeid))[1];
    }
    my $out = eval { run($scfg, $storeid, ['cat', 'config', '--no-lock'], timeout => 120) };
    return config_id($out);
}

sub config_id {
    my ($out) = @_;
    my $c = defined($out) ? eval { decode_json($out) } : undef;
    return (ref($c) eq 'HASH' && !ref($c->{id}) && ($c->{id} // '') =~ /\A([0-9a-f]{64})\z/) ? $1 : undef;
}

sub cache_key {
    my ($repo, $point) = @_;
    require Digest::SHA;
    my @members = map { "$_=$point->{components}->{$_}->{id}" } sort keys %{ $point->{components} };
    my $digest = Digest::SHA::sha256_hex(join("\0", 'proxrest-validation', $repo, $VALIDATION_SCHEMA,
        $point->{commit}->{id}, @members));
    # The inputs come from restic output, which PVE's daemons treat as tainted; the hex digest is
    # a safe file name once it has been matched explicitly (rename/unlink refuse tainted paths).
    my ($safe) = $digest =~ /\A([0-9a-f]{64})\z/ or die "bad cache key\n";
    return $safe;
}

sub cache_entry {
    my ($repo, $point) = @_;
    return {
        v => $VALIDATION_SCHEMA, repo => $repo, uuid => $point->{uuid}, commit => $point->{commit}->{id},
        components => { map { $_ => $point->{components}->{$_}->{id} } keys %{ $point->{components} } },
    };
}

# The cache directory, created root-only (0700) when missing; undef when it cannot be trusted.
sub cache_dir {
    my ($storeid, $create) = @_;
    return undef if ($storeid // '') !~ /\A([A-Za-z0-9][A-Za-z0-9._-]*)\z/;
    my $parent = "$CACHE_ROOT/$1";
    my $dir = "$parent/$CACHE_SUBDIR";
    my $trusted = sub {
        my @st = lstat($_[0]) or return 0;
        return S_ISDIR($st[2]) && $st[4] == $> && !($st[2] & 0077);
    };
    return $dir if $trusted->($dir);
    return undef if !$create || -e $dir || -l $dir;
    for my $d ($parent, $dir) {
        next if -d $d && !-l $d;
        my $old = umask(0077);
        my $ok = mkdir($d, 0700);
        umask($old);
        return undef if !$ok;
    }
    return $trusted->($dir) ? $dir : undef;
}

# A cache file kept beside the catalogue directory, never inside it: the catalogue's contents are
# one entry per validated recovery point (the validation-cache harness counts them). The store's
# own directory (0700 root) is created when missing; undef when it cannot be trusted.
sub usage_cache_file {
    my ($storeid) = @_;
    return undef if ($storeid // '') !~ /\A([A-Za-z0-9][A-Za-z0-9._-]*)\z/;
    my $parent = "$CACHE_ROOT/$1";
    my $trusted = sub {
        my @st = lstat($_[0]) or return 0;
        return S_ISDIR($st[2]) && $st[4] == $> && !($st[2] & 0077);
    };
    if (!$trusted->($parent)) {
        return undef if -e $parent || -l $parent;
        my $old = umask(0077);
        my $ok = mkdir($parent, 0700);
        umask($old);
        return undef if !$ok && !$trusted->($parent);
    }
    return $trusted->($parent) ? "$parent/usage.json" : undef;
}

# Read one entry file safely; undef on any irregularity.
sub cache_read_file {
    my ($path) = @_;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or return undef;
    my @st = stat($fh);
    return undef if !@st || !S_ISREG($st[2]) || $st[4] != $> || ($st[2] & 0077) || $st[3] != 1
        || $st[7] > $CACHE_ENTRY_MAX;
    my $raw = '';
    my $n = sysread($fh, $raw, $CACHE_ENTRY_MAX);
    return undef if !defined($n);
    my $e = eval { decode_json($raw) };
    return ref($e) eq 'HASH' ? $e : undef;
}

# Has exactly this point already been validated (same repository, schema, commit and components)?
sub cache_lookup {
    my ($dir, $repo, $point) = @_;
    my $hit = eval {
        my $key = cache_key($repo, $point);
        my $e = cache_read_file("$dir/$key.json") or return 0;
        my $want = cache_entry($repo, $point);
        return 0 if ref($e->{components}) ne 'HASH' || keys(%{ $e->{components} }) != keys(%{ $want->{components} });
        for my $k (qw(v repo uuid commit)) {
            return 0 if ref($e->{$k}) || ($e->{$k} // '') ne $want->{$k};
        }
        for my $c (keys %{ $want->{components} }) {
            return 0 if ref($e->{components}->{$c}) || ($e->{components}->{$c} // '') ne $want->{components}->{$c};
        }
        return 1;
    };
    return $hit ? 1 : 0;
}

# Atomic write: temporary file in the same directory, then rename. Never dies; returns undef on
# success or the reason it could not write (the caller reports it once and carries on).
sub cache_store {
    my ($dir, $repo, $point) = @_;
    my $failure;
    eval {
        my $key = cache_key($repo, $point);
        my $tmp = "$dir/.tmp.$$." . int(rand(1e9));
        my $old = umask(0077);
        my $ok = sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        my $why = "$!";
        umask($old);
        if (!$ok) { $failure = "cannot create entry: $why"; return; }
        my $json = JSON->new->canonical->encode(cache_entry($repo, $point));
        my $written = syswrite($fh, $json);
        # Evaluate everything derived from tainted restic output in its own statement: rename and
        # unlink die if tainted data was touched earlier in the same statement.
        my $complete = (defined($written) && $written == length($json)) ? 1 : 0;
        my $closed = close($fh) ? 1 : 0;
        if (!$complete || !$closed) {
            $failure = "cannot write entry: $!";
            unlink($tmp);
        } elsif (!rename($tmp, "$dir/$key.json")) {
            $failure = "cannot write entry: $!";
            unlink($tmp);
        }
    };
    $failure //= "cannot write entry: $@" if $@;
    return $failure;
}

# Opportunistically drop entries that can no longer match: other repositories, other schema versions,
# changed membership, vanished points and abandoned temporary files. $current maps the cache key
# of every point in the repository's current listing. $only_uuid limits the sweep to one backup when
# the listing was filtered.
sub cache_sweep {
    my ($dir, $repo, $current, $only_uuid) = @_;
    eval {
        opendir(my $dh, $dir) or return;
        for my $name (readdir($dh)) {
            my $path;
            if ($name eq 'usage.json') {
                # left in the catalogue directory by earlier versions; the usage cache lives beside it now
                unlink("$dir/usage.json");
                next;
            }
            if ($name =~ /\A(\.tmp\.[0-9]+\.[0-9]+)\z/) {
                my $f = "$dir/$1";
                my $mtime = (lstat($f))[9];
                unlink($f) if defined($mtime) && time() - $mtime > 3600;
                next;
            }
            # readdir names are tainted under -T; only the captured (untainted) text becomes a path
            next if $name !~ /\A(([0-9a-f]{64})\.json)\z/;
            my ($file, $key) = ($1, $2);
            $path = "$dir/$file";
            next if $current->{$key};
            my $e = cache_read_file($path);
            # entries of another backup are untouched by a filtered listing, unless unreadable
            next if $only_uuid && $e && ($e->{repo} // '') eq $repo && ($e->{uuid} // '') ne $only_uuid;
            unlink($path);
        }
        closedir($dh);
    };
}

# ---------- batch read-back through one restic mount ----------
#
# Validating a point costs two `restic dump` processes (about 1 s per point, each re-opening the
# repository). When several points need validation (a cold cache) ONE `restic mount` serves all the
# same files as ordinary reads. The validation rules are unchanged: the same files are read from the
# same immutable snapshots and handed to validate_point. The mount is an accelerator only:
#   * any problem (no FUSE, mount failed or died, unreadable file, short-ID collision, timeout) falls
#     back to `restic dump` for that file, so a rejection is never decided from a mount problem;
#   * it is used for inventory browsing only (use_cache), never for restore, deletion or retention;
#   * it is read-only, root-private (0700 directory under /run/proxrest), and always torn down.
our $BATCH_MIN = 3;            # fewer uncached points than this are validated one by one
our $RUNDIR = '/run/proxrest';
our $MOUNT_READY_TIMEOUT = 120; # seconds until the mount must expose the snapshots
our $MOUNT_READ_TIMEOUT = 120;  # seconds for one file read
my $mount_seq = 0;

# Remove mounts left behind by workers that were killed without cleaning up (SIGKILL, power loss).
sub sweep_stale_catalogue_mounts {
    return if !-d $RUNDIR;
    opendir(my $dh, $RUNDIR) or return;
    my @names = readdir($dh);
    closedir($dh);
    for my $name (@names) {
        next if $name !~ /\A(cat-([0-9]+)-[0-9]+)\z/;
        my ($dirname, $pid) = ($1, $2);
        next if $pid == $$ || kill(0, $pid);   # the owner is still running
        my $priv = "$RUNDIR/$dirname";
        if (open(my $pf, '<', "$priv/restic.pid")) {
            my ($rp) = (<$pf> // '') =~ /\A([0-9]+)/;
            close($pf);
            if ($rp && open(my $cl, '<', "/proc/$rp/cmdline")) {
                my $cmd = do { local $/; <$cl> } // '';
                close($cl);
                kill('KILL', $rp) if $cmd =~ /restic\0mount\0/;
            }
        }
        eval { run_command(['fusermount3', '-u', '-z', "$priv/m"], noerr => 1, quiet => 1) };
        remove_tree($priv) if !mountpoints()->{"$priv/m"};
    }
}

# Mount the proxrest snapshots read-only and return a session, or die. $snaps is the full snapshot
# list (used to detect short-ID collisions: the mount names snapshots by their first 8 hex digits).
sub catalogue_mount_open {
    my ($scfg, $storeid, $snaps, $first_id) = @_;
    sweep_stale_catalogue_mounts();
    make_path($RUNDIR, { mode => 0711 });
    my $priv = "$RUNDIR/cat-$$-" . ++$mount_seq;
    my $mnt = "$priv/m";
    remove_tree($priv) if -d $priv && !mountpoints()->{$mnt};
    mkdir($priv, 0700) or die "mkdir $priv: $!\n";
    chmod(0700, $priv);
    mkdir($mnt, 0700) or die "mkdir $mnt: $!\n";

    my %by_short;
    $by_short{ substr($_->{id}, 0, 8) }++ for @$snaps;
    my $self = bless { priv => $priv, mnt => $mnt, collide => { map { $_ => 1 } grep { $by_short{$_} > 1 } keys %by_short } },
        'PVE::Storage::Custom::ResticPlugin::Restic::CatalogueMount';
    my $ok = eval {
        my ($raw_env, $session) = restic_env($scfg, $storeid);
        $self->{session} = $session;
        my $env = untaint_env($raw_env);
        my @read_opts = read_options($scfg);
        my $pid = fork() // die "fork failed: $!\n";
        if (!$pid) {
            # a failure before exec must never return into the PVE worker
            eval {
                @ENV{ keys %$env } = values %$env;
                delete $ENV{RESTIC_PASSWORD};
                open(STDIN, '<', '/dev/null');
                open(STDOUT, '>', "$priv/mount.log");
                open(STDERR, '>&', \*STDOUT);
                $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
                exec(map { untaint($_) } ($RESTIC, 'mount', '--no-lock', @read_opts, '--tag', $APP_TAG, $mnt))
                    or die "exec failed: $!\n";
            };
            POSIX::_exit(255);
        }
        $self->{pid} = $pid;
        if (open(my $pf, '>', "$priv/restic.pid")) { print $pf "$pid\n"; close($pf); }
        # install cancellation handlers: leave nothing behind when the worker is told to stop
        for my $sig (qw(TERM INT HUP)) {
            $self->{old_sig}{$sig} = $SIG{$sig};
            $SIG{$sig} = sub {
                $self->close();
                $SIG{$sig} = 'DEFAULT';
                kill($sig, $$);
            };
        }
        my ($short) = ($first_id // '') =~ /\A([0-9a-f]{8})/ or die "bad snapshot id\n";
        my $end = time() + $MOUNT_READY_TIMEOUT;
        until (-d "$mnt/ids/$short") {
            if (waitpid($pid, WNOHANG) != 0) {
                delete $self->{pid};
                my $log = eval { PVE::Tools::file_get_contents("$priv/mount.log", 8192) } // '';
                die "restic mount exited early: " . redact($log) . "\n";
            }
            die "restic mount did not expose the snapshots in time\n" if time() > $end;
            usleep(50_000);
        }
        recheck_local_session($session, "while opening the catalogue");
        1;
    };
    if (!$ok) {
        my $e = $@ || "mount failed\n";
        $self->close();
        die $e;
    }
    return $self;
}

package PVE::Storage::Custom::ResticPlugin::Restic::CatalogueMount;

use strict;
use warnings;
use Fcntl qw(O_RDONLY O_NOFOLLOW);
use POSIX qw(:sys_wait_h);
use Time::HiRes qw(usleep);
use File::Path qw(remove_tree);
use PVE::Tools qw(run_command);

sub DESTROY { $_[0]->close() if $_[0]->{priv} && !$_[0]->{closed} }

# Warm restic's caches for the files about to be read. Over a high-latency link every first read costs
# several round trips, so a few short-lived helper processes read a share each concurrently; the
# listing itself still reads and validates every file in order. Helpers only read, hold no state and
# are reaped by close(). $paths are mount-relative names such as "ids/1a2b3c4d/manifest.json".
our $PREFETCH_WORKERS = 16;
sub prefetch {
    my ($self, $paths) = @_;
    return if $self->{closed} || $self->{broken} || !@$paths;
    my $n = @$paths < $PREFETCH_WORKERS ? scalar(@$paths) : $PREFETCH_WORKERS;
    for my $w (0 .. $n - 1) {
        my @mine = map { $paths->[$_] } grep { $_ % $n == $w } 0 .. $#$paths;
        my $pid = fork();
        next if !defined($pid);
        if (!$pid) {
            $SIG{$_} = 'DEFAULT' for qw(TERM INT HUP);
            eval {
                local $SIG{ALRM} = sub { POSIX::_exit(0) };
                alarm($PVE::Storage::Custom::ResticPlugin::Restic::MOUNT_READ_TIMEOUT);
                for my $rel (@mine) {
                    next if $rel !~ m!\A(ids/[0-9a-f]{8}/[A-Za-z0-9][A-Za-z0-9._-]{0,127})\z!;
                    if (sysopen(my $fh, "$self->{mnt}/$1", O_RDONLY | O_NOFOLLOW)) {
                        my $buf;
                        sysread($fh, $buf, 1024 * 1024 + 1);
                        close($fh);
                    }
                }
            };
            POSIX::_exit(0);
        }
        push @{ $self->{helpers} }, $pid;
    }
}

# Same contract as catalogue_file: ($content, $error). Anything unusual is delegated to `$fallback`
# (restic dump), which stays the authority for "missing", "too large" and transient failures.
sub read {
    my ($self, $snap, $path, $fallback) = @_;
    my $id = $snap->{id} // '';
    my ($short) = $id =~ /\A([0-9a-f]{8})[0-9a-f]{56}\z/;
    my ($file) = $path =~ m!\A(/[A-Za-z0-9][A-Za-z0-9._-]{0,127})\z!;
    return $fallback->() if !defined($short) || !defined($file) || $self->{broken} || $self->{closed}
        || $self->{collide}->{$short}
        || (($snap->{summary} // {})->{total_bytes_processed} // 0) > 1024 * 1024;
    my $limit = 1024 * 1024;
    my $raw;
    my $ok = eval {
        local $SIG{ALRM} = sub { die "read timed out\n" };
        alarm($PVE::Storage::Custom::ResticPlugin::Restic::MOUNT_READ_TIMEOUT);
        sysopen(my $fh, "$self->{mnt}/ids/$short$file", O_RDONLY | O_NOFOLLOW) or die "open: $!\n";
        my $n = sysread($fh, $raw, $limit + 1);
        die "read: $!\n" if !defined($n);
        close($fh);
        1;
    };
    alarm(0);
    if (!$ok) {
        # One failed read only costs that file a `restic dump`. The mount is abandoned for the rest of
        # this listing when it stopped answering, its process is gone, or reads keep failing.
        my $why = "$@";
        $self->{fallbacks}++;
        $self->{consecutive}++;
        $self->{broken} = 1 if $why =~ /timed out/ || $self->{consecutive} >= 5
            || (defined($self->{pid}) && !kill(0, $self->{pid}));
        $self->{last_error} = $why =~ s/\s+\z//r;
        return $fallback->();
    }
    $self->{consecutive} = 0;
    return (undef, "$path is too large") if length($raw) > $limit;
    return ($raw, undef);
}

# Idempotent teardown: unmount, stop restic, remove the private directory. Never dies.
sub close {
    my ($self) = @_;
    return if $self->{closed}++;
    my $mnt = $self->{mnt};
    eval { run_command(['fusermount3', '-u', '-z', $mnt], noerr => 1, quiet => 1) } if defined($mnt) && $mnt =~ m!\A/run/proxrest/cat-[0-9]+-[0-9]+/m\z!;
    for my $h (@{ delete $self->{helpers} // [] }) {
        kill('KILL', $h);
        waitpid($h, 0);
    }
    if (my $pid = delete $self->{pid}) {
        kill('TERM', $pid);
        for (1 .. 100) { last if waitpid($pid, WNOHANG) != 0; usleep(100_000) }
        if (waitpid($pid, WNOHANG) == 0) { kill('KILL', $pid); waitpid($pid, 0); }
    }
    for my $sig (keys %{ $self->{old_sig} // {} }) {
        $SIG{$sig} = $self->{old_sig}->{$sig} // 'DEFAULT';
    }
    my $priv = $self->{priv};
    eval {
        remove_tree($priv) if defined($priv) && $priv =~ m!\A/run/proxrest/cat-[0-9]+-[0-9]+\z!
            && !PVE::Storage::Custom::ResticPlugin::Restic::mountpoints()->{$mnt};
    };
    delete $self->{session};
}

package PVE::Storage::Custom::ResticPlugin::Restic;

# Returns ($valid_points, $rejected, $incomplete, $snapshots).
# opts: namespace, vmid, type, uuid (filters); use_cache => 1 lets a previous successful validation
# of exactly the same snapshots stand in for the read-back (browsing and the damage notice only - never restore,
# retention or deletion). A successful validation always refreshes the cache.
sub recovery_points {
    my ($scfg, $storeid, %opts) = @_;
    my $snaps = list_snapshots($scfg, $storeid, $opts{uuid}, $opts{complete});
    my ($points, $rejected, $incomplete) = group_points($snaps);

    my ($repo, $dir, %current, $store_failure);
    my $cache_ready = sub {
        return $dir if defined($dir);
        $repo = repo_identity($scfg, $storeid) // '';
        $dir = ($repo ne '' ? cache_dir($storeid, 1) : undef) // '';
        return $dir;
    };

    my (%result, @todo, @annotated);
    for my $p (@$points) {
        next if defined($opts{namespace}) && $p->{ns} ne $opts{namespace};
        next if defined($opts{vmid}) && $p->{vmid} != $opts{vmid};
        next if defined($opts{type}) && $p->{type} ne $opts{type};
        push @annotated, $p if $opts{with_metadata}
            && ($p->{metadata_snapshot} || $p->{metadata_error} || $p->{note_snapshot});
        if ($opts{use_cache} && length($cache_ready->()) && cache_lookup($dir, $repo, $p)) {
            $result{ $p->{uuid} } = [1];
            next;
        }
        push @todo, $p;
    }

    # A cold cache: serve all read-backs of this browse from ONE restic mount (see above).
    my $session;
    if ($opts{use_cache} && (@todo >= $BATCH_MIN || @annotated >= $BATCH_MIN)) {
        my $first = $todo[0] // $annotated[0];
        $session = eval { catalogue_mount_open($scfg, $storeid, $snaps, $first->{commit}->{id}) };
        warn "proxrest: batch validation unavailable for '$storeid' (" . ($@ =~ s/\s+\z//r)
            . "); validating one recovery point at a time\n" if !$session;
    }
    if ($session) {
        my @paths;
        for my $p (@todo) {
            my $cfg = $p->{type} eq 'qemu' ? 'qemu-server.conf' : 'pct.conf';
            push @paths, 'ids/' . substr($p->{commit}->{id}, 0, 8) . '/manifest.json',
                'ids/' . substr($p->{components}->{config}->{id}, 0, 8) . "/$cfg";
        }
        for my $p (@annotated) {
            if (my $snap = $p->{metadata_snapshot}) {
                push @paths, 'ids/' . substr($snap->{id}, 0, 8) . "/$METADATA_FILE";
            } elsif (my $note = $p->{note_snapshot}) {
                push @paths, 'ids/' . substr($note->{id}, 0, 8) . "/$NOTES_FILE";
            }
        }
        eval { $session->prefetch(\@paths) };
    }
    my $reader = $session ? sub {
        my ($snap, $path) = @_;
        return $session->read($snap, $path, sub { catalogue_file($scfg, $storeid, $snap, $path) });
    } : undef;
    my $metadata_error;
    my $failed = !eval {
        for my $p (@todo) {
            my ($manifest, $error) = validate_point($scfg, $storeid, $p, $reader);
            $result{ $p->{uuid} } = [0, $manifest, $error];
            if (!$error && length($cache_ready->())) {
                my $failure = cache_store($dir, $repo, $p);
                $store_failure //= $failure;
            }
        }
        for my $p (@annotated) {
            next if $result{$p->{uuid}}->[2];
            eval {
                my $data = read_metadata($scfg, $storeid, $p, $reader);
                @{$p}{qw(notes protected)} = @{$data}{qw(notes protected)};
                1;
            } or $metadata_error //= $p->{uuid};
        }
        recheck_local_session($session->{session}, "while reading the catalogue") if $session;
        1;
    };
    my $fatal = $@;
    my $fallbacks = $session ? ($session->{fallbacks} // 0) : 0;
    my $last_error = $session ? ($session->{last_error} // '') : '';
    $session->close() if $session;   # always, before any error is rethrown
    warn "proxrest: $fallbacks file read(s) from the batch mount fell back to restic dump for '$storeid' ($last_error)\n"
        if $fallbacks;
    die $fatal if $failed;
    warn "proxrest: could not read backup metadata for '$storeid' (including $metadata_error)\n"
        if defined($metadata_error);

    my @valid;
    for my $p (@$points) {
        my $r = $result{ $p->{uuid} } or next;
        if ($r->[0]) { push @valid, $p; }
        elsif ($r->[2]) { push @$rejected, { uuid => $p->{uuid}, reason => $r->[2] }; }
        else { $p->{manifest} = $r->[1]; push @valid, $p; }
    }
    # a cache that cannot be written only costs speed; say so once per listing, never fail
    warn "proxrest: validation cache not written for '$storeid' ($store_failure); listing is unaffected\n"
        if defined($store_failure);
    if (length($dir // '')) {
        $current{ cache_key($repo, $_) } = 1 for @$points;
        cache_sweep($dir, $repo, \%current, $opts{uuid});
    }
    return (\@valid, $rejected, $incomplete, $snaps);
}

sub find_point {
    my ($scfg, $storeid, $volname) = @_;
    my $a = parse_archive_name($volname);
    my ($points, $rejected) = recovery_points($scfg, $storeid, uuid => $a->{uuid});
    my @p = grep { $_->{uuid} eq $a->{uuid} } @$points;
    if (!@p) {
        my ($r) = grep { $_->{uuid} eq $a->{uuid} } @$rejected;
        die "recovery point $a->{uuid} is not usable: $r->{reason}\n" if $r;
        die "recovery point $a->{uuid} not found (or not committed)\n";
    }
    my $p = $p[0];
    die "volume name does not match recovery point\n"
        if $p->{type} ne $a->{type} || $p->{vmid} != $a->{vmid} || fmt_time($p->{ctime}) ne $a->{time};
    return $p;
}

sub dump_file {
    my ($scfg, $storeid, $snap, $path) = @_;
    my ($out, $err) = catalogue_file($scfg, $storeid, $snap, $path);
    die "$err\n" if defined($err);
    return $out;
}

# Keep transport failures visible to callers instead of reporting an empty catalogue.
sub catalogue_file {
    my ($scfg, $storeid, $snap, $path) = @_;
    return (undef, "invalid snapshot ID for $path") if ($snap->{id} // '') !~ /\A[0-9a-f]{64}\z/;
    return (undef, "$path is too large") if snapshot_size($snap) > 1024 * 1024;
    my $raw = '';
    my $limit = 1024 * 1024;
    my $too_large = 0;
    my ($code, $ignored_output, $err) = run($scfg, $storeid,
        ['dump', '--no-lock', $snap->{id}, $path], noerr => 1, timeout => 300,
        outfunc => sub {
            my $line = $_[0];
            my $remaining = $limit + 1 - length($raw);
            my $line_size = length($line) + 1;
            if ($line_size > $remaining) {
                $raw .= substr($line, 0, $remaining) if $remaining > 0;
                $too_large = 1;
            } elsif ($remaining > 0) {
                $raw .= "$line\n";
            }
        });
    if ($code) {
        return (undef, "$path missing from snapshot") if $err =~ /not found in snapshot/;
        die "unable to read $path: $err\n";
    }
    return (undef, "$path is too large") if $too_large || length($raw) > $limit + 1;
    return ($raw, undef);
}

# $reader->($snapshot, $path) returns ($content, $error) like catalogue_file; the default reads with
# `restic dump`. Batch browsing passes a reader that serves the same files from one restic mount.
sub validate_point {
    my ($scfg, $storeid, $point, $reader) = @_;
    $reader //= sub { catalogue_file($scfg, $storeid, @_) };
    my ($raw, $err) = $reader->($point->{commit}, '/manifest.json');
    return (undef, $err) if $err;
    my $m = eval { decode_json($raw) };
    return (undef, 'malformed manifest') if ref($m) ne 'HASH';

    my %expected = (
        application => $APP_TAG, schema => $SCHEMA, backup_uuid => $point->{uuid},
        type => $point->{type}, vmid => $point->{vmid}, namespace => $point->{ns},
        guest_id => $point->{guest}, backup_time => $point->{ctime},
        name => $point->{name}, source_node => $point->{node},
    );
    for my $k (sort keys %expected) {
        return (undef, "manifest '$k' does not match commit")
            if ref($m->{$k}) || ($m->{$k} // '') ne ($expected{$k} // '');
    }

    return (undef, 'malformed manifest component list') if ref($m->{components}) ne 'ARRAY';
    my (%seen, %devices);
    my $config_path = $point->{type} eq 'qemu' ? '/qemu-server.conf' : '/pct.conf';
    my %member_by_id = map { $point->{components}->{$_}->{id} => $_ } keys %{ $point->{components} };
    for my $c (@{ $m->{components} }) {
        return (undef, 'malformed manifest component') if ref($c) ne 'HASH' || !defined($c->{name}) || ref($c->{name});
        my $name = $c->{name};
        my $snap = $point->{components}->{$name};
        return (undef, "unexpected manifest component '$name'") if !$snap || $seen{$name}++;

        my ($role, $file) = ($name, undef);
        if ($name eq 'config') { $file = $config_path; }
        elsif ($name eq 'firewall') { $file = '/firewall.conf'; }
        elsif ($name eq 'rootfs' && $point->{type} eq 'lxc') {
            return (undef, 'invalid LXC payload format')
                if ($c->{format} // '') ne 'tar' || ($c->{'id-perspective'} // '') ne 'container';
            $file = '/rootfs.tar';
        } elsif ($name =~ /^disk-/ && $point->{type} eq 'qemu') {
            my $dev = $c->{device} // '';
            return (undef, "invalid disk device for '$name'")
                if $dev !~ /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
                || 'disk-' . (lc($dev) =~ tr/_/-/r) ne $name || $devices{$dev}++;
            ($role, $file) = ('disk', "/$dev.raw");
        }
        return (undef, "invalid role or path for '$name'")
            if !defined($file) || ($c->{role} // '') ne $role || ($c->{file} // '') ne $file
            || (@{ $snap->{paths} // [] } != 1 || $snap->{paths}->[0] ne $file);

        my $source_id = $c->{snapshot_id} // '';
        return (undef, "invalid snapshot reference for '$name'")
            if $source_id !~ /\A[0-9a-f]{64}\z/ || ($snap->{id} // '') !~ /\A[0-9a-f]{64}\z/
            || (exists($member_by_id{$source_id}) && $member_by_id{$source_id} ne $name);
        # Native copy and rewrites can change physical IDs.
        $c->{snapshot_id} = $snap->{id};
        my $size = $c->{size} // '';
        return (undef, "invalid size for '$name'")
            if $size !~ /\A[1-9][0-9]{0,15}\z/
            || (defined($snap->{summary}->{total_bytes_processed}) && snapshot_size($snap) != $size);
    }
    for my $part (sort keys %{ $point->{components} }) {
        return (undef, "component '$part' missing from manifest") if !$seen{$part};
    }

    my ($config, $config_err) = $reader->($point->{components}->{config}, $config_path);
    return (undef, $config_err) if $config_err;
    if (($m->{guest_id_source} // '') eq 'pve-uid') {
        my ($meta) = $config =~ /^meta:[ \t]*([^\n]*)/m;
        my @uid = map { /^uid=(.*)$/ ? $1 : () } split /,/, ($meta // '');
        return (undef, 'guest config native UID does not match manifest')
            if @uid != 1 || $uid[0] ne $point->{guest};
    }
    if ($point->{type} eq 'qemu') {
        my %mapped;
        for my $dev ($config =~ /^#qmdump#map:[^:\n]+:([^:\n]+):/mg) {
            return (undef, "unexpected or duplicate disk '$dev' in guest config")
                if !$devices{$dev} || $mapped{$dev}++;
        }
        return (undef, 'guest config and manifest disk inventories differ') if keys(%mapped) != keys(%devices);
    } else {
        return (undef, 'guest config lacks rootfs') if $config !~ /^rootfs:[ \t]*\S/m;
    }
    return ($m, undef);
}

1;
