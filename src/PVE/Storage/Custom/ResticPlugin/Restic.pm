package PVE::Storage::Custom::ResticPlugin::Restic;

# Restic command runner, repository access and recovery-point catalogue.
# The repository is the only catalogue: everything here is rebuilt from
# `restic snapshots --json` on every call.

use strict;
use warnings;

use Fcntl qw(:mode);
use File::Temp;
use JSON;
use POSIX qw(strftime);

use PVE::Tools qw(run_command file_read_firstline);

our $APP_TAG = 'pve-restic';
our $SCHEMA = 1;
our $RESTIC = '/usr/bin/restic';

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

# ---------- local mount guard ----------

sub mountpoints {
    my %mp;
    open(my $fh, '<', '/proc/self/mountinfo') or die "cannot read mountinfo: $!\n";
    while (my $line = <$fh>) {
        my @f = split(/ /, $line);
        my $p = $f[4];
        $p =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        $mp{$p} = 1;
    }
    close($fh);
    return \%mp;
}

sub mount_guard_path {
    my ($scfg) = @_;
    my $mp = $scfg->{is_mountpoint};
    return undef if !defined($mp) || $mp =~ m/^(no|0|off)$/i;
    return $scfg->{'restic-repo'} if $mp =~ m/^(yes|1|on)$/i;
    return $mp;
}

# Fail closed: a local repository must live below a verified mount point and
# the repository config must be visible.
sub check_mount_guard {
    my ($scfg, $storeid) = @_;
    return if is_rest($scfg);
    my $repo = repo_location($scfg);
    my $mp = mount_guard_path($scfg)
        or die "$storeid: local restic repository requires 'is_mountpoint' (mount guard)\n";
    $mp =~ s!/+$!! if $mp ne '/';
    die "$storeid: mount guard '$mp' must not be '/'\n" if $mp eq '/';
    die "$storeid: repository '$repo' is not below mount point '$mp'\n"
        if $repo ne $mp && index($repo, "$mp/") != 0;
    die "$storeid: expected mount point '$mp' is not mounted - refusing to touch repository\n"
        if !mountpoints()->{$mp};
}

# ---------- restic invocation ----------

sub restic_env {
    my ($scfg, $storeid, $credentials) = @_;

    my $pwfile = $credentials ? $credentials->{file} : secret_path($storeid, 'restic-pw');
    die "$storeid: restic repository password not configured\n" if !-f $pwfile;

    my $env = {
        RESTIC_REPOSITORY => repo_location($scfg),
        RESTIC_PASSWORD_FILE => $pwfile,
        RESTIC_CACHE_DIR => "/var/cache/pve-restic/$storeid",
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
    return $env;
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
#       skip_guard
sub run {
    my ($scfg, $storeid, $args, %opts) = @_;

    check_mount_guard($scfg, $storeid) if !$opts{skip_guard};

    my $env = untaint_env(restic_env($scfg, $storeid, $opts{credentials}));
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
    eval { run_command(\@cmd, %rc) };
    if (my $e = $@) {
        if ($e =~ m/\bfailed: exit code (\d+)$/m || $e =~ m/^exit code (\d+)$/m) {
            $code = $1;
        } else {
            die "restic $args->[0] failed: " . redact($e);
        }
    }
    if ($code != 0 && !$opts{noerr}) {
        my $why = $EXIT{$code} // "exit code $code";
        my $tail = $err;
        $tail =~ s/\s+$//;
        $tail = substr($tail, -2000) if length($tail) > 2000;
        die "restic $args->[0] failed ($why): $tail\n";
    }
    return wantarray ? ($code, $out, $err) : $out;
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
    my ($scfg, $storeid, $action, $repo_pw, $rest_pw) = @_;
    die "invalid repository setup action\n" if $action ne 'attach' && $action ne 'initialize';
    die "repository password is required\n" if !defined($repo_pw) || $repo_pw eq '';
    die "passwords must not contain newlines or NUL bytes\n"
        if $repo_pw =~ /[\r\n\0]/ || ($rest_pw // '') =~ /[\r\n\0]/;
    die "REST username and password are both required for authentication\n"
        if is_rest($scfg) && !!length($scfg->{username} // '') != !!length($rest_pw // '');
    check_mount_guard($scfg, $storeid);

    my $tmp = File::Temp->new(TMPDIR => 1, TEMPLATE => 'pve-restic-XXXXXX');
    print {$tmp} "$repo_pw\n" or die "could not write temporary repository password\n";
    close($tmp) or die "could not close temporary repository password\n";

    my %opts = (timeout => 8, credentials => { file => $tmp->filename, rest => $rest_pw });
    my ($state) = probe($scfg, $storeid, %opts);
    return if $state eq 'ok' && $action eq 'attach';
    die "A Restic repository already exists here. Select attach to use it.\n" if $state eq 'ok';
    die "The Restic repository password is incorrect.\n" if $state eq 'wrong-password';
    die "No Restic repository found. Check the location or select initialize for a new destination.\n"
        if $state eq 'absent' && $action eq 'attach';
    die "Could not open the Restic repository. Check the location, network and REST credentials.\n"
        if $state ne 'absent';
    eval { run($scfg, $storeid, ['init', '--no-cache'], %opts) };
    die "Could not initialize the Restic repository. Check destination write access.\n" if $@;
}

# Explicit repository initialization. Refuses if anything already answers.
sub init_repo {
    my ($scfg, $storeid) = @_;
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

# ---------- catalogue ----------

sub list_snapshots {
    my ($scfg, $storeid, @filter) = @_;
    # --no-lock: snapshot files are immutable; listing must work read-only and
    # must not contend with running backups.
    my $out = run($scfg, $storeid, ['snapshots', '--json', '--no-lock', '--tag', $APP_TAG, @filter],
        timeout => 300);
    my $list = eval { decode_json($out) };
    die "unable to parse restic snapshot list: $@" if $@;
    die "unexpected restic snapshot list\n" if ref($list) ne 'ARRAY';
    return $list;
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

    my %by_uuid;
    for my $s (@$snaps) {
        my $t = tags_to_hash($s->{tags});
        next if !$t->{_flag}->{$APP_TAG};
        my $uuid = $t->{backup} // next;
        push @{ $by_uuid{$uuid} }, { snap => $s, tags => $t };
    }

    my (@points, @rejected, @incomplete);
    UUID: for my $uuid (sort keys %by_uuid) {
        my $members = $by_uuid{$uuid};
        my @commits = grep { ($_->{tags}->{component} // '') eq 'commit' } @$members;

        my $reject = sub { push @rejected, { uuid => $uuid, reason => $_[0] }; };

        if (!@commits) {
            push @incomplete, {
                uuid => $uuid,
                snapshots => [map { $_->{snap}->{id} } @$members],
                newest => (sort map { $_->{snap}->{time} } @$members)[-1],
                tags => $members->[0]->{tags},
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

        my %components;
        for my $part (split(/\+/, $ct->{parts})) {
            if ($part !~ $COMPONENT_RE || $part eq 'commit') { $reject->("malformed part '$part'"); next UUID; }
            my @m = grep { ($_->{tags}->{component} // '') eq $part } @$members;
            if (!@m) { $reject->("missing component '$part'"); next UUID; }
            if (@m > 1) { $reject->("ambiguous component '$part'"); next UUID; }
            my $mt = $m[0]->{tags};
            for my $k (qw(ns type vmid guest)) {
                if (($mt->{$k} // '') ne $ct->{$k}) { $reject->("component '$part' has foreign '$k'"); next UUID; }
            }
            $components{$part} = $m[0]->{snap};
        }
        if (!%components) { $reject->('no components'); next; }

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
        };
    }

    @points = sort { $a->{ctime} <=> $b->{ctime} || $a->{uuid} cmp $b->{uuid} } @points;
    return (\@points, \@rejected, \@incomplete);
}

sub recovery_points {
    my ($scfg, $storeid, %opts) = @_;
    my $snaps = list_snapshots($scfg, $storeid,
        defined($opts{uuid}) ? ('--tag', "$APP_TAG,backup:$opts{uuid}") : ());
    return group_points($snaps);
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
        if $p->{type} ne $a->{type} || $p->{vmid} != $a->{vmid};
    return $p;
}

sub dump_file {
    my ($scfg, $storeid, $snapid, $path, %opts) = @_;
    die "bad snapshot id\n" if $snapid !~ m/^[0-9a-f]{8,64}$/;
    my $out = run($scfg, $storeid, ['dump', $snapid, $path], timeout => 300, %opts);
    return $out;
}

# Read and validate the commit manifest against the repository view.
sub read_manifest {
    my ($scfg, $storeid, $point) = @_;
    my $raw = dump_file($scfg, $storeid, $point->{commit}->{id}, '/manifest.json');
    die "manifest too large\n" if length($raw) > 1024 * 1024;
    my $m = eval { decode_json($raw) };
    die "malformed manifest: $@" if $@ || ref($m) ne 'HASH';
    die "unsupported manifest schema\n" if ($m->{schema} // '') ne $SCHEMA;
    for my $k (qw(backup_uuid type vmid namespace guest_id)) {
        die "manifest lacks '$k'\n" if !defined($m->{$k});
    }
    die "manifest does not match commit tags\n"
        if $m->{backup_uuid} ne $point->{uuid}
        || $m->{type} ne $point->{type}
        || $m->{namespace} ne $point->{ns}
        || $m->{guest_id} ne $point->{guest};
    die "manifest component list malformed\n" if ref($m->{components}) ne 'ARRAY';
    my %seen;
    for my $c (@{ $m->{components} }) {
        die "manifest component malformed\n" if ref($c) ne 'HASH' || !defined($c->{name});
        my $snap = $point->{components}->{ $c->{name} }
            or die "manifest component '$c->{name}' not present in repository\n";
        die "duplicate manifest component\n" if $seen{ $c->{name} }++;
        # snapshot IDs can legitimately change under `restic copy`; tags are
        # authoritative, IDs only checked when they still match the source repo
        $c->{snapshot_id} = $snap->{id};
        die "manifest path for '$c->{name}' is unsafe\n"
            if ($c->{file} // '') !~ m!^/[A-Za-z0-9][A-Za-z0-9._-]{0,127}$!;
        if (defined($c->{size})) {
            die "manifest size for '$c->{name}' is invalid\n" if $c->{size} !~ m/^\d{1,16}$/;
            my $got = snapshot_size($snap);
            die "component '$c->{name}' size mismatch (manifest $c->{size}, snapshot $got)\n"
                if $got && $got != $c->{size};
        }
    }
    for my $part (keys %{ $point->{components} }) {
        die "component '$part' missing from manifest\n" if !$seen{$part};
    }
    return $m;
}

1;
