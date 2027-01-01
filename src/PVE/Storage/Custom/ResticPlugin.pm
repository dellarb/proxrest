package PVE::Storage::Custom::ResticPlugin;

# proxrest storage plugin: exposes logical recovery points stored in an
# ordinary restic repository (local or REST) as PVE backup volumes.

use strict;
use warnings;

use File::Path qw(remove_tree);
use IO::Socket::IP;

use PVE::INotify;
use PVE::Storage::Plugin;
use PVE::Tools;

use PVE::Storage::Custom::ResticPlugin::Restic;
use PVE::Storage::Custom::ResticPlugin::Provider;

use Digest::SHA qw(sha256_hex);
use Fcntl qw(:flock O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use File::Temp;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use base qw(PVE::Storage::Plugin);

BEGIN { *RS:: = \*PVE::Storage::Custom::ResticPlugin::Restic:: }

# storeid => { dirty => 0|1 } while a backup job runs in this process (see 'pending prune')
my %job;

sub api { return 17 }

sub type { return 'restic' }

sub plugindata {
    return {
        content => [{ backup => 1, none => 1 }, { backup => 1 }],
        features => { 'backup-provider' => 1 },
        meta => { 'display-name' => 'ProxRest- Backup to Restic' },
        'sensitive-properties' => { password => 1, 'restic-password' => 1 },
        'hidden-properties' => { 'restic-local-binding' => 1 },
        'advanced-properties' => {
            'restic-verify' => 1, 'restic-compression' => 1, 'restic-fingerprint' => 1, 'restic-extra-tags' => 1,
            'restic-list-namespace' => 1,
            is_mountpoint => 1, shared => 1,
        },
    };
}

sub properties {
    return {
        'restic-repo' => {
            title => "Repository URL or path",
            description => "HTTP(S) repository URL or an absolute local path."
                . " If no repository exists at this location, ProxRest will create one."
                . " A local repository on the root filesystem shares space with the host system.",
            type => 'string',
        },
        'restic-local-binding' => {
            description => "Automatically recorded local repository mount and identity.",
            type => 'string',
            optional => 1,
        },
        'restic-password' => {
            title => "Repository password",
            description => "Restic repository password (stored in /etc/pve/priv/storage).",
            type => 'string',
        },
        'restic-append-only' => {
            title => "Append-only server",
            description => "Repository is append-only: disable deletion, retention pruning and"
                . " destructive maintenance through this storage.",
            type => 'boolean',
            default => 0,
        },
        'restic-verify' => {
            description => "Verification before/after commit.",
            type => 'string',
            enum => ['basic', 'enhanced'],
            default => 'enhanced',
        },
        'restic-compression' => {
            description => "Native restic compression mode.",
            type => 'string',
            enum => ['auto', 'off', 'max'],
            default => 'auto',
        },
        'restic-list-namespace' => {
            title => "Browse namespace",
            description => "Show only this namespace in the native backup list. Leave empty to show all.",
            type => 'string',
        },
        'restic-fingerprint' => {
            title => "Server certificate fingerprint",
            description => "SHA-256 fingerprint of the REST server's HTTPS certificate. Empty: trust system CAs."
                . " Set: trust only this certificate (check the fingerprint out of band).",
            type => 'string',
            optional => 1,
        },
        'restic-extra-tags' => {
            description => "Additional restic tags for every snapshot (separated by ';').",
            type => 'string',
            optional => 1,
        },
        # 'shared' is deliberately absent: it is a PVE base property, and a plugin that
        # redeclares one makes PVE refuse to load the plugin at all ("duplicate property
        # 'shared' - already defined in '<base>'"). Its dialog text therefore stays PVE's
        # own; what the flag does to lock cleanup is documented in docs/recovery.md.
    };
}

sub options {
    return {
        'restic-repo' => { fixed => 1 },
        'restic-local-binding' => { optional => 1, fixed => 1 },
        'restic-password' => { optional => 1 },
        'restic-append-only' => { optional => 1 },
        'restic-verify' => { optional => 1 },
        'restic-compression' => { optional => 1 },
        'restic-extra-tags' => { optional => 1 },
        'restic-fingerprint' => { optional => 1 },
        'restic-list-namespace' => { optional => 1 },
        namespace => { optional => 1, default => PVE::INotify::nodename() },
        username => { optional => 1, title => 'HTTP username' },
        password => { optional => 1, title => 'HTTP password' },
        is_mountpoint => { optional => 1 },
        nodes => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
        'prune-backups' => { optional => 1 },
        shared => { optional => 1 },
    };
}

# ---------- hooks ----------

# Values that end up in restic tags must be valid when saved, not at backup time.
sub check_settings {
    my ($scfg) = @_;
    RS::check_value('namespace', $scfg->{namespace}) if defined($scfg->{namespace});
    RS::check_value('browse namespace', $scfg->{'restic-list-namespace'})
        if defined($scfg->{'restic-list-namespace'});
    RS::check_value('extra tag', $_) for @{ RS::extra_tags($scfg) };
}

# Pin or validate the HTTPS server certificate when the storage is saved.
#
# PVE hands these hooks the effective, merged storage configuration: on update the unmodified
# options (including 'restic-fingerprint') are already present in $scfg, so a storage is never left
# with a fingerprint but no trust material. The pin is only rewritten when it is missing, invalid
# or the endpoint now presents a certificate that matches the configured fingerprint; anything else
# keeps the previous pin or fails closed.
sub apply_tls_trust {
    my ($storeid, $scfg, $check_trust) = @_;
    my $want = RS::configured_fingerprint($scfg);
    my ($host, $port) = RS::https_endpoint($scfg);
    if (!defined($host)) {
        die "restic-fingerprint applies only to rest:https:// repositories\n" if defined($want);
        return;
    }
    my $pin = RS::pin_path($storeid);
    if (!defined($want)) {
        # Offline edits must stay possible (e.g. temporarily disabling a storage whose endpoint is
        # down). Deactivation is enforced at activation time (activate_storage, check_tls_trust).
        return if !$check_trust;
        # System trust. Prove the endpoint's certificate is trusted by the system CAs and name the
        # fingerprint an operator has to verify out of band; a rejected storage keeps its old pin.
        my ($pem, $fp, $trusted) = RS::fetch_server_cert($host, $port);
        die "server certificate is not trusted by the system CAs; if you trust it, set"
            . " restic-fingerprint to $fp\n" if !$trusted;
        # no pin may stay behind, or restic would keep trusting a rotated certificate
        unlink $pin if -e $pin;
        return;
    }
    if (-f $pin) {
        my $have_fp = eval { RS::certificate_fingerprint(PVE::Tools::file_get_contents($pin)) };
        # the existing pin already satisfies the configuration: keep it untouched
        return if defined($have_fp) && $have_fp eq $want;
    }

    my ($pem, $fp) = RS::fetch_server_cert($host, $port);
    die "server certificate fingerprint $fp does not match restic-fingerprint $want\n" if $fp ne $want;
    mkdir "/etc/pve/priv/storage";
    PVE::Tools::file_set_contents($pin, $pem, 0600, 1);
    return;
}

# Refuse storages that would silently fall back to system trust at backup/restore time.
sub check_tls_trust {
    my ($storeid, $scfg) = @_;
    RS::pinned_ca($scfg, $storeid);
    return;
}

sub on_add_hook {
    my ($class, $storeid, $scfg, %param) = @_;

    $scfg->{'restic-repo'} = "rest:$scfg->{'restic-repo'}"
        if ($scfg->{'restic-repo'} // '') =~ m!^https?://!;
    RS::repo_location($scfg); # validates, rejects embedded credentials
    die "restic-local-binding is managed automatically\n" if exists($scfg->{'restic-local-binding'});
    die "repository password is required for automatic local mount protection\n"
        if !RS::is_rest($scfg) && !length($param{'restic-password'} // '') && !RS::mount_guard_path($scfg);
    if (!defined($scfg->{namespace})) {
        $scfg->{namespace} = PVE::INotify::nodename();
    }
    check_settings($scfg);
    apply_tls_trust($storeid, $scfg, 1);
    check_tls_trust($storeid, $scfg);
    if (length($param{'restic-password'} // '')) {
        my $binding = RS::setup_repository($scfg, $storeid, $param{'restic-password'}, $param{password});
        $scfg->{'restic-local-binding'} = $binding if !RS::is_rest($scfg);
    }

    RS::set_secret($storeid, 'restic-pw', $param{'restic-password'})
        if defined($param{'restic-password'});
    RS::set_secret($storeid, 'rest-pw', $param{password}) if defined($param{password});
    return;
}

# The native API calls this hook under the storage configuration lock, then writes the
# same storage section after applying the updates and deletions.
sub on_update_hook_full {
    my ($class, $storeid, $stored, $changed, $delete, $secrets) = @_;
    die "restic-local-binding is managed automatically\n"
        if exists($changed->{'restic-local-binding'}) || grep { $_ eq 'restic-local-binding' } @{ $delete // [] };
    my $effective = { %$stored, %$changed };
    delete $effective->{$_} for @{ $delete // [] };
    check_settings($effective);
    if (!RS::is_rest($effective)) {
        my ($mount) = RS::local_binding($stored, $storeid);
        my $guard = RS::mount_guard_path($effective);
        die "explicit mount guard must contain the recorded repository mount\n"
            if defined($mount) && defined($guard) && $mount ne $guard && !RS::below_path($mount, $guard);
        if (!defined($mount) && length($secrets->{'restic-password'} // '')) {
            die "an explicit mount guard is required to enroll an existing local repository\n" if !defined($guard);
            my $binding = RS::setup_repository($effective, $storeid, $secrets->{'restic-password'}, undef, 1);
            $stored->{'restic-local-binding'} = $binding;
        }
    }
    # Trust material first: a fingerprint change is verified against the endpoint and refused
    # (never silently accepted) when the presented certificate does not match, which keeps the
    # previous pin. If this fails for a network reason, the edit still succeeds (an unreachable
    # server must not block an unrelated edit); activation re-verifies the pin (check_tls_trust).
    my $pin = RS::pin_path($storeid);
    my $old_pin = -f $pin ? PVE::Tools::file_get_contents($pin) : undef;
    my $refused;
    eval { apply_tls_trust($storeid, $effective, 1); 1 } or $refused = $@;
    if ($refused) {
        # A configuration error or a mismatching certificate is always fatal: the storage keeps its
        # previous configuration and trust material. Only an unreachable endpoint may be saved.
        die $refused if $refused =~ /must be a SHA-256 fingerprint|only to rest:https|does not match/;
        eval { apply_tls_trust($storeid, $effective, 0); 1 }
            or die $refused;
        warn "proxrest: $storeid: " . ($refused =~ s/\s+\z//r)
            . " (saved; the certificate is re-verified on activation)\n";
    }
    if (exists($changed->{username}) || (grep { $_ eq 'username' } @{ $delete // [] }) || grep { length($secrets->{$_} // '') } qw(restic-password password)) {
        if (!eval { RS::verify_credentials($effective, $storeid, $secrets); 1 }) {
            my $error = $@;
            # the refused edit must not leave new trust material behind either
            if (defined($old_pin)) { PVE::Tools::file_set_contents($pin, $old_pin, 0600, 1) }
            else { unlink $pin }
            die $error;
        }
    }
    RS::set_secret($storeid, 'restic-pw', $secrets->{'restic-password'})
        if exists($secrets->{'restic-password'});
    RS::set_secret($storeid, 'rest-pw', $secrets->{password}) if exists($secrets->{password});
    return;
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;
    # Only local secrets are removed; repository data is never touched.
    unlink RS::secret_path($storeid, $_) for qw(restic-pw rest-pw);
    unlink RS::pin_path($storeid);
    remove_tree("/var/cache/proxrest/$storeid");
    return;
}

# ---------- volumes ----------

sub parse_volname {
    my ($class, $volname) = @_;
    my $a = RS::parse_archive_name($volname);
    return ('backup', "$a->{type}/$a->{vmid}/$a->{time}/$a->{uuid}", $a->{vmid},
        undef, undef, undef, 'restic');
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;
    die "volume snapshots are not possible on restic storage\n" if defined($snapname);
    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    return ("restic://$storeid/$name", $vmid, $vtype);
}

sub filesystem_path { my ($class, @a) = @_; return $class->path(@a) }

sub create_base { die "not supported on restic storage\n" }
sub clone_image { die "not supported on restic storage\n" }
sub alloc_image { die "not supported on restic storage\n" }
sub list_images { return [] }

sub point_info {
    my ($storeid, $p) = @_;
    my $notes = "ns=$p->{ns}";
    $notes .= " name=$p->{name}" if $p->{name};
    $notes .= " node=$p->{node}" if $p->{node};
    ($notes) = split(/\n/, $p->{notes}, 2) if defined($p->{notes});
    return {
        volid => "$storeid:$p->{volname}",
        format => 'restic',
        size => $p->{size},
        content => 'backup',
        vmid => $p->{vmid},
        ctime => $p->{ctime},
        subtype => $p->{type},
        notes => $notes // '',
        ($p->{protected} ? (protected => 1) : ()),
    };
}

sub list_volumes {
    my ($class, $storeid, $scfg, $vmid, $content_types) = @_;
    return [] if !grep { $_ eq 'backup' } @$content_types;

    # The write namespace must never filter discovery on a fresh host. Browsing may reuse an earlier
    # successful validation of exactly the same snapshots; restore and retention never do.
    my ($points) = RS::recovery_points($scfg, $storeid,
        vmid => $vmid, namespace => $scfg->{'restic-list-namespace'}, use_cache => 1, with_metadata => 1);
    return [map { point_info($storeid, $_) } @$points];
}

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    my $p = RS::find_point($scfg, $storeid, $volname);
    return wantarray ? ($p->{size}, 'restic', $p->{size}, undef) : $p->{size};
}

sub get_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute) = @_;
    if ($attribute eq 'protected') {
        my $p = RS::find_point($scfg, $storeid, $volname);
        return RS::read_protected($scfg, $storeid, $p);
    }
    if ($attribute eq 'notes') {
        my $p = eval { RS::find_point($scfg, $storeid, $volname) } or return undef;
        return RS::read_metadata($scfg, $storeid, $p)->{notes} // point_info($storeid, $p)->{notes};
    }
    return undef;
}

sub with_backup_lock {
    my ($class, $volname, $code) = @_;
    my $uuid = RS::parse_archive_name($volname)->{uuid};
    # Use a separate cluster lock even when the storage is not marked shared. PVE can
    # already hold the storage lock during deletion, and aliases must use the same lock.
    return $class->cluster_lock_storage("proxrest-$uuid", 1, undef, sub {
        # PVE gives the callback 60 seconds. Bound Restic's own command timeouts within that budget.
        local $RS::BACKUP_LOCK_DEADLINE = clock_gettime(CLOCK_MONOTONIC) + 50;
        return $code->();
    });
}

sub update_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute, $value) = @_;
    die "attribute '$attribute' is not supported on restic storage\n"
        if $attribute ne 'notes' && $attribute ne 'protected';
    $value = $attribute eq 'protected' ? ($value ? 1 : 0) : ($value // '');
    return $class->with_backup_lock($volname, sub {
        my $p = RS::find_point($scfg, $storeid, $volname);
        return RS::write_metadata($scfg, $storeid, $p, $attribute, $value);
    });
}

sub forget_point {
    my ($class, $scfg, $storeid, $volname, $logfunc) = @_;
    die "storage '$storeid' is append-only - deletion disabled\n" if $scfg->{'restic-append-only'};
    # read before deleting, so that nothing restic does stands between a removal and its marker
    my ($marker) = prune_marker_paths($scfg, $storeid);
    my $outcome = $class->with_backup_lock($volname, sub {
        my $p = RS::find_point($scfg, $storeid, $volname);
        die "cannot remove protected backup '$storeid:$volname'\n"
            if RS::read_protected($scfg, $storeid, $p);
        return $class->forget_unprotected_point($scfg, $storeid, $p, $logfunc);
    });
    if ($outcome eq 'deleted' && !eval { write_prune_marker($marker); 1 }) {
        ($logfunc // sub { warn "$_[1]\n" })->('warn', "could not queue a prune ($@); the space is reclaimed"
            . " by a later one or by 'proxrest prune'");
    }
    return $outcome;
}

# Delete one logical recovery point, commit first.
#
# Outcome (never 'success' unless the whole point is gone):
#   deleted    commit and every component snapshot are gone
#   partial    commit gone, some component snapshots remain (orphaned, invisible - not a point)
#   preserved  the commit is still present: the recovery point is unchanged and still usable
#   uncertain  the repository could not be read back: state unknown
#
# restic forget exits 0 although the backend may refuse the removal (an append-only server
# answering 403, a network loss), so every deletion is verified against a fresh listing.
sub forget_unprotected_point {
    my ($class, $scfg, $storeid, $p, $logfunc) = @_;
    $logfunc //= sub { print "$_[1]\n" };
    my $uuid = $p->{uuid};
    my $commit_id = $p->{commit}->{id};
    my @ids = sort map { $_->{id} } values %{ $p->{components} };
    my %target = map { $_ => 1 } ($commit_id, @ids);

    # undef: the repository could not be listed (outcome unknown)
    my $present = sub {
        my $left = eval { RS::list_snapshots($scfg, $storeid, $uuid) };
        return undef if !$left;
        return [sort map { $_->{id} } grep {
            $target{$_->{id}} || ((RS::note_identity($_))[0] // '') eq $uuid
                || grep { $_ eq $uuid } RS::metadata_uuids($_)
        } @$left];
    };

    my $attempt = eval { RS::run($scfg, $storeid, ['forget', $commit_id]); 1 };
    my $failure = $@;   # the listing below clears $@
    die $failure if !$attempt && RS::interrupted($failure);
    my $left = $present->();
    if (!$left) {
        $logfunc->('err', "recovery point $uuid: the repository could not be read back after the"
            . " delete command - outcome UNCERTAIN, check the repository before retrying");
        return 'uncertain';
    }
    if (grep { $_ eq $commit_id } @$left) {
        my $why = $attempt ? 'the backend refused the removal' : ($failure =~ s/\s+\z//r);
        $logfunc->('err', "recovery point $uuid was NOT deleted ($why); the commit is still present,"
            . " the recovery point remains usable and its components were left untouched");
        return 'preserved';
    }
    $logfunc->('info', "removed commit $commit_id of recovery point $uuid");

    if (@$left) {
        eval { RS::run($scfg, $storeid, ['forget', @$left]) };
        die $@ if RS::interrupted($@);
        $logfunc->('warn', "component or metadata removal command failed: " . ($@ =~ s/\s+\z//r)) if $@;
    }
    $left = $present->();
    if (!$left) {
        $logfunc->('err', "recovery point $uuid: commit removed, but the component state could not be"
            . " verified - outcome UNCERTAIN (the point is no longer listable)");
        return 'uncertain';
    }
    my @remaining = grep { $_ ne $commit_id } @$left;
    if (@remaining) {
        $logfunc->('warn', "recovery point $uuid: commit removed, but " . scalar(@remaining)
            . " component or metadata snapshot(s) remain (orphaned, hidden): component cleanup was incomplete."
            . " The point itself is gone");
        return 'partial';
    }
    $logfunc->('info', "removed component and any metadata snapshots");
    return 'deleted';
}

# Remove uncommitted (orphan) groups older than $min_age seconds. Preview unless $apply.
# Only proxrest tagged snapshots without a commit are considered; refuses append-only storages and
# any repository with a lock holder (an active writer may own a young or old group).
sub cleanup_orphans {
    my ($class, $scfg, $storeid, %o) = @_;
    my $log = $o{log} // sub { print "$_[1]\n" };
    my $min_age = $o{min_age} // 86400;
    die "storage '$storeid' is append-only - cleanup disabled\n" if $o{apply} && $scfg->{'restic-append-only'};
    die "minimum age must be at least 3600 seconds\n" if $min_age < 3600;
    my $snaps = RS::list_snapshots($scfg, $storeid, undef, 1);
    my (undef, undef, $incomplete) = RS::group_points($snaps);
    my ($old, $young) = RS::select_orphans($incomplete, $snaps, $o{now} // time(), $min_age);
    $log->('info', "orphan group $_->{uuid}: " . scalar(@{ $_->{snapshots} }) . " snapshot(s), newest $_->{newest} - eligible") for @$old;
    $log->('info', "orphan group $_->{uuid}: newest $_->{newest} - too recent or undated, kept") for @$young;
    return { eligible => $old, kept => $young, removed => 0 } if !$o{apply};
    return { eligible => $old, kept => $young, removed => 0 } if !@$old;

    my @holders = RS::lock_holders($scfg, $storeid);
    die "repository has " . scalar(@holders) . " lock holder(s); an active writer may own an incomplete group - not cleaning\n"
        if @holders;
    # re-list: a group that gained a commit meanwhile must never be touched
    my $again = RS::list_snapshots($scfg, $storeid, undef, 1);
    my (undef, undef, $inc2) = RS::group_points($again);
    my %still = map { $_->{uuid} => 1 } @$inc2;
    my ($old2) = RS::select_orphans($inc2, $again, $o{now} // time(), $min_age);
    my %ok = map { $_->{uuid} => 1 } @$old2;
    my @ids;
    for my $g (@$old) {
        next if !$ok{ $g->{uuid} };
        push @ids, @{ $g->{snapshots} };
    }
    return { eligible => $old, kept => $young, removed => 0 } if !@ids;
    RS::run($scfg, $storeid, ['forget', sort @ids]);
    my %gone = map { $_ => 1 } @ids;
    my @left = grep { $gone{ $_->{id} } } @{ RS::list_snapshots($scfg, $storeid) };
    die scalar(@left) . " orphan snapshot(s) could not be removed (backend refused deletion?)\n" if @left;
    $log->('info', "removed " . scalar(@ids) . " orphan snapshot(s); run prune to reclaim space");
    return { eligible => $old, kept => $young, removed => scalar(@ids) };
}

# Repository-wide 'restic prune'. Dry-run unless $apply; refuses append-only storages.
sub prune_repository {
    my ($class, $scfg, $storeid, %o) = @_;
    die "storage '$storeid' is append-only - prune disabled\n" if $scfg->{'restic-append-only'};
    my $out = sub { print "$_[0]\n" };
    my %pending = map { my $token = read_prune_marker($_); defined($token) ? ($_ => $token) : () }
        prune_marker_paths($scfg, $storeid);
    RS::run($scfg, $storeid, ['prune', $o{apply} ? () : '--dry-run'], outfunc => $out, errfunc => sub { print STDERR "$_[0]\n" });
    return if !$o{apply};
    for my $path (keys %pending) {
        unlink $path if (read_prune_marker($path) // '') eq $pending{$path};
    }
}

# ---------- optional host configuration backup and recovery export ----------

# Explicit inclusion list; never the whole root filesystem or /etc/pve/priv.
our @HOST_CONFIG_PATHS = qw(
    /etc/pve/storage.cfg /etc/pve/datacenter.cfg /etc/pve/user.cfg /etc/pve/domains.cfg /etc/pve/jobs.cfg
    /etc/pve/vzdump.cron /etc/pve/corosync.conf /etc/pve/firewall /etc/pve/nodes
    /etc/network/interfaces /etc/hosts /etc/hostname /etc/resolv.conf /etc/fstab
);
# Key material and secrets are excluded even inside included directories.
our @HOST_CONFIG_EXCLUDES = ('/etc/pve/priv', '/etc/pve/nodes/*/priv', '/etc/pve/nodes/*/pve-ssl.key',
    '/etc/pve/nodes/*/pve-ssl.pem', '/etc/pve/nodes/*/pveproxy-ssl.*', '/etc/pve/nodes/*/lrm_status*',
    '*.key', '*.pem', '*.crt', 'authkey*', 'shadow.cfg', 'tfa.cfg', 'token.cfg', '*.pw', '*.pwd');

sub host_config_args {
    my ($class, $scfg, $inventory) = @_;
    my $ns = $scfg->{namespace} // PVE::INotify::nodename();
    my @paths = ((grep { -e $_ } @HOST_CONFIG_PATHS), $inventory);
    return ('backup', '--host', PVE::INotify::nodename(), '--tag', join(',', 'proxrest-host', 'type:host-config', "ns:$ns"),
        (map { ('--exclude', $_) } @HOST_CONFIG_EXCLUDES), @paths);
}

# Back up selected host configuration as a separate, non-guest restic snapshot.
sub host_config_backup {
    my ($class, $scfg, $storeid, %o) = @_;
    my $dir = File::Temp->newdir('/tmp/proxrest-host-XXXXXX', CLEANUP => 1);
    chmod 0700, "$dir";
    my $inv = "$dir/proxrest-inventory.txt";
    my $text = '';
    eval { PVE::Tools::run_command(['/usr/bin/pveversion', '-v'], outfunc => sub { $text .= "$_[0]\n" }) };
    PVE::Tools::file_set_contents($inv, $text, 0600);
    my @args = $class->host_config_args($scfg, $inv);
    if ($o{preview}) { print join("\n", @args[ 0 .. $#args ]), "\n"; return }
    RS::run($scfg, $storeid, \@args, outfunc => sub { print "$_[0]\n" }, errfunc => sub { print STDERR "$_[0]\n" });
}

# Write connection details to a new 0600 file. Secrets only with explicit confirmation.
sub export_recovery {
    my ($class, $scfg, $storeid, $path, $secrets) = @_;
    die "output path must be absolute\n" if !defined($path) || $path !~ m!^/!;
    my @lines = ("# proxrest recovery export for storage '$storeid'",
        "# Enter these values in Datacenter > Storage > Add > Restic on the replacement host.",
        "repository: " . RS::repo_display($scfg));
    # Trust material: the pinned certificate fingerprint is required to reattach a pinned HTTPS
    # storage. The local pin file itself is not exported; the new host fetches and verifies it.
    my $fp = eval { RS::configured_fingerprint($scfg) };
    push @lines, "restic-fingerprint: $fp" if defined($fp);
    for my $k (qw(namespace username restic-verify restic-compression restic-append-only restic-list-namespace
        is_mountpoint)) {
        push @lines, "$k: $scfg->{$k}" if defined($scfg->{$k}) && $scfg->{$k} ne '';
    }
    if ($secrets) {
        push @lines, '', 'WARNING: SENSITIVE - the repository password below decrypts every backup.';
        my $pw = PVE::Tools::file_read_firstline(RS::secret_path($storeid, 'restic-pw'));
        push @lines, "restic-password: $pw" if defined($pw);
        my $rpw = PVE::Tools::file_read_firstline(RS::secret_path($storeid, 'rest-pw'));
        push @lines, "rest-password: $rpw" if defined($rpw);
    } else {
        push @lines, '', 'Secrets (repository password, REST password) are NOT included.';
    }
    sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
        or die "cannot create '$path' (must not exist): $!\n";
    print $fh join("\n", @lines), "\n";
    close($fh) or die "write failed: $!\n";
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $format) = @_;
    # PVE reports the removal as successful unless this dies.
    my $outcome = $class->forget_point($scfg, $storeid, $volname);
    die "backup '$storeid:$volname' was not removed\n" if $outcome eq 'preserved';
    die "backup '$storeid:$volname': removal could not be verified, check the repository before retrying\n"
        if $outcome eq 'uncertain';
    return undef;
}

# PVE retention driver. PVE (and vzdump) report the number of entries marked 'remove' in the
# returned list as 'pruned N backup(s)', so a mark must reflect the verified outcome only:
#   remove  the recovery point was deleted in this run
#   keep    the recovery point is still present (retention kept it, the deletion failed and it was
#           preserved, the outcome is uncertain, or the storage is append-only)
# Components left behind by an incomplete deletion are not recovery points: they stay hidden and are
# never counted.
#
# vzdump runs retention inside the guest's backup task, so dying here would report a good backup as
# failed: a real run ends in a task warning instead (cancellation excepted). Pruning waits for the
# end of the backup job.
sub prune_backups {
    my ($class, $scfg, $storeid, $keep, $vmid, $type, $dryrun, $logfunc) = @_;
    $logfunc //= sub { print "$_[1]\n" };
    my @args = ($scfg, $storeid, $keep, $vmid, $type);
    return ($class->apply_retention(@args, 1, $logfunc))[0] if $dryrun;

    eval { RS::clear_stale_locks($scfg, $storeid, $logfunc) };
    die $@ if RS::interrupted($@);
    $logfunc->('warn', "lock check skipped: " . ($@ =~ s/\s+\z//r)) if $@;

    my ($res, $failed);
    if (!eval { ($res, $failed) = $class->apply_retention(@args, 0, $logfunc); 1 }) {
        die $@ if RS::interrupted($@);
        $job{$storeid}{dirty} = 1 if $job{$storeid};
        task_warning($logfunc, "retention failed, nothing was pruned (existing backups are unaffected): "
            . ($@ =~ s/\s+\z//r));
        return [];
    }
    if ($failed) {
        $job{$storeid}{dirty} = 1 if $job{$storeid};
        task_warning($logfunc, "retention could not remove $failed backup(s) (see above);"
            . " repository not pruned");
    } elsif ($scfg->{'restic-append-only'}) {
        if (grep { $_->{expired} } @$res) {
            task_warning($logfunc, "append-only storage: expired backups were kept and nothing was pruned");
        }
    } elsif (!$job{$storeid}) {
        $class->run_pending_prune($scfg, $storeid, $logfunc);
    }
    delete $_->{expired} for @$res;
    return $res;
}

# A warning that also marks the PVE task (TASK WARNINGS) where that is available.
sub task_warning {
    my ($logfunc, $message) = @_;
    $logfunc->('warn', $message);
    eval { require PVE::RESTEnvironment; PVE::RESTEnvironment::log_warn("proxrest: $message") };
}

# ---------- pending prune ----------
# A verified removal queues one prune per repository: a file under the state directory, so that it
# survives a failed, skipped or killed prune. A backup job runs it once, from job_cleanup; any other
# retention call is a whole operation of its own and runs it before returning.

sub begin_job {
    my ($class, $storeid) = @_;
    $job{$storeid} = { dirty => 0 };
}

# $run: the job backed something up and was not cancelled. A job whose retention could not be
# verified leaves the prune pending.
sub end_job {
    my ($class, $scfg, $storeid, $run, $logfunc) = @_;
    my $state = delete $job{$storeid} or return;
    $class->run_pending_prune($scfg, $storeid, $logfunc) if $run && !$state->{dirty};
}

# The repository ID lets storage aliases of one repository share a marker; the location is the
# fallback while the ID cannot be read.
sub prune_marker_paths {
    my ($scfg, $storeid) = @_;
    my $dir = "$RS::STATE_DIR/prune-pending";
    my $id = RS::repo_identity($scfg, $storeid);
    return ((defined($id) ? "$dir/$id" : ()), "$dir/location-" . sha256_hex($scfg->{'restic-repo'} // ''));
}

sub write_prune_marker {
    my ($path) = @_;
    mkdir $RS::STATE_DIR, 0700;
    mkdir "$RS::STATE_DIR/prune-pending", 0700;
    # a fresh token each time: a removal made while a prune runs must outlive that prune
    PVE::Tools::file_set_contents($path, RS::new_uuid() . "\n", 0600);
}

sub read_prune_marker {
    return -f $_[0] ? PVE::Tools::file_get_contents($_[0]) : undef;
}

sub run_pending_prune {
    my ($class, $scfg, $storeid, $logfunc) = @_;
    return if $scfg->{'restic-append-only'};
    eval {
        my @paths = prune_marker_paths($scfg, $storeid);
        my %seen = map { my $token = read_prune_marker($_); defined($token) ? ($_ => $token) : () } @paths;
        return if !%seen;
        # two jobs on this node ending together: one prune is enough
        open(my $lock, '>>', "$paths[0].lock") or die "cannot lock the pending prune: $!\n";
        if (!flock($lock, LOCK_EX | LOCK_NB)) {
            $logfunc->('info', "another task on this node is pruning the repository");
            return;
        }
        return if !grep { -f $_ } keys %seen;    # it finished while we got here
        # never prune a repository that cannot be read completely
        RS::list_snapshots($scfg, $storeid, undef, 1);
        $class->prune_now($scfg, $storeid, $logfunc);
        for my $path (keys %seen) {
            unlink $path if (read_prune_marker($path) // '') eq $seen{$path};
        }
    };
    if (my $err = $@) {
        die $err if RS::interrupted($err);
        task_warning($logfunc, "prune failed, repository space was not (fully) reclaimed and the prune stays"
            . " pending; the backups are unaffected: " . ($err =~ s/\s+\z//r));
    }
}

# Repository-wide, but removes only data that no remaining snapshot (of any client) refers to; restic's
# exclusive lock, waited for a bounded time, keeps it apart from backups on every node.
sub prune_now {
    my ($class, $scfg, $storeid, $logfunc) = @_;
    $logfunc->('info', "pruning unreferenced data from the repository");
    my ($errors, @summary) = ('');
    RS::run($scfg, $storeid, ['prune'],
        # copy each line first: $_[0] may alias a capture that the match below would clear
        outfunc => sub { my $line = $_[0]; push @summary, $line if $line =~ /^(?:total prune|remaining):/ },
        # restic carries on, and exits 0, when the backend refuses to delete a file
        errfunc => sub { my $line = $_[0]; $errors ||= $line if $line =~ /(?:unable|failed) to (?:remove|delete)/i });
    die "$errors\n" if length($errors);
    $logfunc->('info', $_) for @summary;
}

# ($entries, $number_of_removals_that_did_not_fully_succeed)
sub apply_retention {
    my ($class, $scfg, $storeid, $keep, $vmid, $type, $dryrun, $logfunc) = @_;
    my $failed = 0;

    my $ns = $scfg->{namespace} // PVE::INotify::nodename();
    # deleting (and then pruning) requires every snapshot to have been readable
    my ($points) = RS::recovery_points($scfg, $storeid, namespace => $ns, vmid => $vmid, type => $type,
        complete => !$dryrun);

    # A guest can retain its identity when restored to a different VMID.
    my %groups;
    for my $p (@$points) {
        my $protected = eval { RS::read_protected($scfg, $storeid, $p) };
        if (my $err = $@) {
            $logfunc->('warn', "$p->{volname}: keeping backup because protection state could not be read: "
                . ($err =~ s/\s+\z//r));
            $protected = 1;
        }
        push @{ $groups{"$p->{type}/$p->{guest}"} }, {
            volid => "$storeid:$p->{volname}",
            ctime => $p->{ctime},
            vmid => $p->{vmid},
            type => $p->{type},
            ($protected ? (mark => 'protected') : ()),
        };
    }

    my %why = (
        preserved => 'the recovery point is preserved',
        partial => 'the recovery point was deleted but its component cleanup was incomplete',
        uncertain => 'the outcome is uncertain (repository could not be read back)',
        deleted => 'deleted',
    );

    my $res = [];
    for my $g (sort keys %groups) {
        my $list = $groups{$g};
        PVE::Storage::prune_mark_backup_group($list, $keep);
        for my $e (@$list) {
            my $mark = $e->{mark};
            if (defined($mark) && $mark eq 'remove') {
                if ($dryrun) {
                    # preview only: nothing is deleted, the computed mark is reported unchanged
                } elsif ($scfg->{'restic-append-only'}) {
                    $logfunc->('warn', "append-only: not removing $e->{volid}");
                    $mark = 'keep';
                    $e->{expired} = 1;
                } else {
                    my (undef, $volname) = split(/:/, $e->{volid}, 2);
                    my $outcome = eval { $class->forget_point($scfg, $storeid, $volname, $logfunc) };
                    if (my $err = $@) {
                        die $err if RS::interrupted($err);
                        $outcome = 'uncertain';
                        $logfunc->('err', "removing $e->{volid} failed: " . ($err =~ s/\s+\z//r));
                    }
                    $outcome = 'uncertain' if !defined($outcome);
                    if ($outcome eq 'deleted') {
                        $e->{removed} = 1;
                    } else {
                        $logfunc->('warn', "$e->{volid}: not counted as pruned - $why{$outcome}");
                        $mark = 'keep';
                        $failed++;
                    }
                }
            }
            $e->{mark} = $mark if defined($mark);
            push @$res, $e;
        }
    }
    return ($res, $failed);
}

# ---------- storage state ----------

sub check_connection {
    my ($class, $storeid, $scfg) = @_;
    if (RS::is_rest($scfg)) {
        my (undef, $host, $port) = RS::rest_endpoint($scfg);
        my $sock = IO::Socket::IP->new(PeerAddr => $host, PeerPort => $port, Timeout => 3);
        return 0 if !$sock;
        close($sock);
        return 1;
    }
    eval { RS::check_mount_guard($scfg, $storeid) };
    return $@ ? 0 : 1;
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    # mount guard and TLS trust material only; the password is checked by every restic invocation
    RS::check_mount_guard($scfg, $storeid);
    check_tls_trust($storeid, $scfg);
    return 1;
}

sub deactivate_storage { return 1 }
sub activate_volume { return 1 }
sub deactivate_volume { return 1 }

# Count stored object bytes, not the logical guest sizes or referenced blobs.
# REST v2 returns object sizes without downloading packs. Never follow redirects
# (credentials belong to the configured endpoint) or bypass the existing TLS trust.
sub rest_usage {
    my ($storeid, $scfg) = @_;
    require JSON;
    my ($http, $base) = RS::rest_client($scfg, $storeid, timeout => 3, max_size => 64 * 1024 * 1024);
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    my $get = sub {
        my ($path) = @_;
        my $remaining = $deadline - clock_gettime(CLOCK_MONOTONIC);
        die "repository usage query timed out\n" if $remaining <= 0;
        $http->timeout($remaining < 3 ? $remaining : 3);
        my $response = $http->get(RS::untaint($base . $path));
        die "repository usage query failed\n" if !$response->{success};
        return $response;
    };
    # Config is a tiny encrypted object; GET also works on servers that do not
    # provide Content-Length on HEAD /config.
    my $total = length($get->('config')->{content});
    for my $type (qw(data index snapshots keys locks)) {
        my $response = $get->("$type/");
        $total += rest_listing_bytes($response);
    }
    return $total;
}

sub rest_listing_bytes {
    my ($response) = @_;
    require JSON;
    die "repository does not support REST v2 size listings\n"
        if ($response->{headers}->{'content-type'} // '') !~ m!^application/vnd\.x\.restic\.rest\.v2(?:\s*;|$)!i;
    my $objects = JSON::decode_json($response->{content});
    die "invalid REST size listing\n" if ref($objects) ne 'ARRAY';
    my ($sum, %seen) = (0);
    for my $object (@$objects) {
        die "invalid REST size entry\n"
            if ref($object) ne 'HASH' || ref($object->{name}) || ref($object->{size})
            || ($object->{name} // '') !~ /\A[0-9a-f]{64}\z/
            || ($object->{size} // '') !~ /\A[0-9]{1,18}\z/
            || $seen{$object->{name}}++;
        $sum += $object->{size};
        die "repository usage too large\n" if $sum > 9_000_000_000_000_000_000;
    }
    return $sum;
}

sub local_usage {
    my ($session) = @_;
    require File::Find;
    my $root = RS::fd_path($session->{anchor}) . '/.';
    my $dev = (stat($session->{anchor}))[0];
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    my $sum = 0;
    local $SIG{__WARN__} = sub { die $_[0] };
    File::Find::find({ no_chdir => 1, wanted => sub {
        die "repository usage scan timed out\n" if clock_gettime(CLOCK_MONOTONIC) > $deadline;
        my @st = lstat($File::Find::name);
        die "repository changed during usage scan\n" if !@st;
        if ($st[0] != $dev) {
            $File::Find::prune = 1;
            return;
        }
        $sum += $st[7] if -f _;
    } }, $root);
    RS::recheck_local_session($session, 'while measuring repository usage');
    return $sum;
}

# Shared best-effort cache for pvestatd and API workers. Usage is informational:
# a failed/unsupported scan must not disable an otherwise reachable storage.
my %usage_cache;
sub repository_usage {
    my ($storeid, $scfg, $session) = @_;
    require Digest::SHA;
    require JSON;
    my $key = Digest::SHA::sha256_hex(join("\0", 'usage-v1', $storeid,
        map { $scfg->{$_} // '' } qw(restic-repo restic-local-binding is_mountpoint username restic-fingerprint)));
    my $dir = eval { RS::cache_dir($storeid, 1) };
    my $path = defined($dir) ? "$dir/usage.json" : undef;
    my $disk = defined($path) ? eval { RS::cache_read_file($path) } : undef;
    for my $entry ($disk, $usage_cache{$storeid}) {
        next if ref($entry) ne 'HASH' || ($entry->{key} // '') ne $key
            || ref($entry->{at}) || ($entry->{at} // '') !~ /\A[0-9]+\z/
            || time() < $entry->{at} || time() - $entry->{at} >= 300;
        return $entry->{used} if !defined($entry->{used})
            || (!ref($entry->{used}) && $entry->{used} =~ /\A[0-9]{1,19}\z/);
    }
    my $used = eval { $session ? local_usage($session) : rest_usage($storeid, $scfg) };
    my $entry = { key => $key, at => time(), used => $used };
    $usage_cache{$storeid} = $entry;
    eval { PVE::Tools::file_set_contents($path, JSON::encode_json($entry), 0600) } if defined($path);
    return $used;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    if (!RS::is_rest($scfg)) {
        my $session = eval { RS::check_mount_guard($scfg, $storeid) };
        return (0, 0, 0, 0) if !$session;
        my $res = PVE::Tools::df(RS::fd_path($session->{anchor}), 2);
        my $used = repository_usage($storeid, $scfg, $session);
        return (0, 0, 0, 1) if !defined($used);
        # Only this repository's bytes count as used; unrelated filesystem
        # allocations are not charged to it. Available space is real df space.
        return ($used + $res->{avail}, $res->{avail}, $used, 1);
    }
    my $up = $class->check_connection($storeid, $scfg);
    return (0, 0, 0, 0) if !$up;
    # REST does not expose a portable capacity or free-space query. PVE
    # accepts used independently of total and records it in storage RRD.
    my $used = repository_usage($storeid, $scfg, undef);
    return (0, 0, $used // 0, 1);
}

sub volume_resize { die "not supported on restic storage\n" }
sub volume_snapshot { die "not supported on restic storage\n" }
sub volume_snapshot_rollback { die "not supported on restic storage\n" }
sub volume_snapshot_delete { die "not supported on restic storage\n" }
sub volume_has_feature { return undef }

sub new_backup_provider {
    my ($class, $scfg, $storeid, $log_function) = @_;
    return PVE::Storage::Custom::ResticPlugin::Provider->new($class, $scfg, $storeid,
        $log_function);
}

1;
