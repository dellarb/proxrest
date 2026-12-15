package PVE::Storage::Custom::ResticPlugin::Provider;

# PVE backup provider: streams guest data into native restic snapshots and
# publishes one commit (manifest) snapshot per logical recovery point.

use strict;
use warnings;

use base qw(PVE::BackupProvider::Plugin::Base);

use File::Path qw(make_path remove_tree);
use JSON;
use POSIX qw(:sys_wait_h mkfifo);
use Time::HiRes qw(usleep);

use PVE::INotify;
use PVE::Storage::Common ();
use PVE::Tools qw(run_command);

use PVE::Storage::Custom::ResticPlugin::Restic;

BEGIN { *RS:: = \*PVE::Storage::Custom::ResticPlugin::Restic:: }

our $VERSION_STRING = '0.1.0~beta17';
my $RUNDIR = '/run/proxrest';
my $ID_MARKER = 'proxrest-guest-id';

# Fleecing enforcement is Proxmox's, not this provider's. PVE merges the
# node-wide default in /etc/vzdump.conf with any per-job override (the job's
# Fleecing Storage, or --fleecing), then refuses an external VM backup in
# archive_external ("cannot setup backup access without fleecing") before
# backup_vm streams anything when the effective settings do not enable a
# fleecing storage. backup_init is not told the job options, so it cannot see
# a per-job override and must not reject for lacking a node-wide default.
#
# Both readings below come from PVE's own parsers - the node-wide default from
# PVE::VZDump::read_vzdump_defaults, the job overrides from PVE::VZDump::JobBase,
# which encodes a property string back to the text Proxmox stores - rather than
# from a second parser here, so a value PVE considers effective is effective
# here too. Nothing dies: if a native parse is unavailable the hint is simply
# withheld.
sub native_fleecing { return eval { require PVE::VZDump; PVE::VZDump::read_vzdump_defaults()->{fleecing} } }

sub fleecing_enables_storage {
    my ($fleecing) = @_;
    return ref($fleecing) eq 'HASH'
        && $fleecing->{enabled}
        && defined $fleecing->{storage}
        && length $fleecing->{storage};
}

# The vzdump backup jobs Proxmox would start for this guest, with the fleecing
# override each one carries (undef: none, so the job inherits the node-wide default).
# A job saved in Proxmox's own dialog carries 'fleecing 0' - the unticked Fleecing
# checkbox is submitted on every save - and that replaces the node-wide default for
# the job. Unreadable jobs are not guessed about and never make a backup fail.
sub fleecing_jobs_for_guest {
    my ($self, $vmid) = @_;
    my $jobs = eval {
        require PVE::VZDump::JobBase;
        my $fn = '/etc/pve/jobs.cfg';
        my $cfg = PVE::VZDump::JobBase->parse_config($fn, PVE::Tools::file_get_contents($fn), 1);
        my @jobs;
        for my $id (sort keys %{ $cfg->{ids} // {} }) {
            my $job = $cfg->{ids}->{$id};
            next if ($job->{type} // '') ne 'vzdump';
            next if !job_matches_vmid($job->{vmid}, $vmid);
            my $text = eval {
                PVE::VZDump::JobBase->encode_value('vzdump', 'fleecing', $job->{fleecing});
            };
            # A missing override stays undef; a value PVE cannot parse is treated as
            # enabling nothing, which is how Proxmox refuses for it as well.
            push @jobs, { id => $id, fleecing => $text // $job->{fleecing} };
        }
        \@jobs;
    };
    return $jobs || [];
}

# A job's 'vmid' is all jobs when empty, a comma-separated guest list, or a list
# prefixed with '!' that names the guests to exclude.
sub job_matches_vmid {
    my ($spec, $vmid) = @_;
    return 1 if !defined $spec || !length $spec || !defined $vmid;
    return 1 if $spec eq "$vmid";
    my $exclude = $spec =~ s/^!// ? 1 : 0;
    my %ids = map { $_ => 1 } grep { m/^\d+$/ } split(m/[\s,;]+/, $spec);
    my $in = $ids{$vmid} ? 1 : 0;
    return $exclude ? !$in : $in;
}

# Non-blocking guidance for a VM backup Proxmox is about to refuse: name the setting
# responsible - a job that pins fleecing off, or a node-wide default that does not
# enable a fleecing storage - and the command that fixes it. Never rejects: a
# per-job effective override or an unrecognised setting may still make it valid.
sub warn_if_no_effective_fleecing {
    my ($self, $vmid) = @_;
    my @pinned = map { $_->{id} }
        grep { defined $_->{fleecing} && !fleecing_enables_storage(native_fleecing_text($_->{fleecing})) }
        @{ $self->fleecing_jobs_for_guest($vmid) };
    if (@pinned) {
        $self->log('warn', 'backup job(s) ' . join(', ', @pinned)
            . ' pin fleecing off, which replaces the node-wide default for that job,'
            . ' so Proxmox will refuse its VM backups before any data is streamed;'
            . ' clear the override so the node-wide default applies: proxrest fleecing jobs --fix'
            . ' (a timer in the package re-runs that repair every five minutes)');
    }
    my $fleecing = native_fleecing();
    return if !defined $fleecing;
    return if fleecing_enables_storage($fleecing);
    $self->log('warn', 'the node-wide fleecing default does not enable a fleecing storage'
        . (@pinned ? ', so clearing those jobs\' overrides would leave nothing to inherit' : '',)
        . ' (a per-job fleecing override is supported and may still apply to this backup);'
        . ' to set the node-wide default run: proxrest fleecing list;'
        . ' proxrest fleecing configure <storage>.'
        . ' If the effective settings do not enable fleecing, Proxmox will refuse this backup'
        . ' before any data is streamed.');
    return;
}

# The override Proxmox stores ('0', 'enabled=1,storage=local-lvm', ...) parsed with
# PVE's own parser. The job object already holds that value in parsed form here; a
# value that is neither a hash nor text PVE accepts enables nothing, which is how
# Proxmox refuses for it as well.
sub native_fleecing_text {
    my ($value) = @_;
    return $value if ref($value) eq 'HASH';
    return eval { PVE::VZDump::parse_fleecing({ fleecing => $value }) } // '';
}

sub new {
    my ($class, $storage_plugin, $scfg, $storeid, $log_function) = @_;
    my $self = bless {
        scfg => $scfg,
        storeid => $storeid,
        storage_plugin => $storage_plugin,
        log_function => $log_function,
    }, $class;
    return $self;
}

sub provider_name { return 'proxrest' }

sub log {
    my ($self, $level, $msg) = @_;
    chomp $msg;
    $self->{log_function}->($level, RS::redact($msg));
}

sub run_restic {
    my ($self, $args, %opts) = @_;
    my $backup = $self->{backup};
    return RS::run($self->{scfg}, $self->{storeid}, $args, %opts, session => $backup && $backup->{session});
}

sub namespace {
    my ($self) = @_;
    return $self->{scfg}->{namespace} // PVE::INotify::nodename();
}

sub verify_mode { return $_[0]->{scfg}->{'restic-verify'} // 'enhanced' }

sub extra_tags {
    my ($self) = @_;
    return RS::extra_tags($self->{scfg});
}

# ---------------- job ----------------

sub job_init {
    my ($self, $start_time) = @_;
    my ($state, $detail) = RS::probe($self->{scfg}, $self->{storeid});
    die "restic repository not found - check the configured repository location\n"
        if $state eq 'absent';
    die "restic repository: wrong password\n" if $state eq 'wrong-password';
    die "restic repository unavailable: " . ($detail // $state) . "\n" if $state ne 'ok';
    $self->log('info', "repository " . RS::repo_display($self->{scfg}) . " reachable");
    return;
}

sub job_cleanup { return }

# ---------------- per guest ----------------

sub ensure_ct_identity {
    my ($self, $vmid) = @_;
    require PVE::LXC::Config;
    my $id;
    PVE::LXC::Config->lock_config($vmid, sub {
        my $conf = PVE::LXC::Config->load_config($vmid);
        my $desc = $conf->{description} // '';
        if ($desc =~ m/\Q$ID_MARKER\E ([0-9a-f-]{36})/) {
            $id = $1;
            return;
        }
        $id = RS::new_uuid();
        $desc .= "\n" if length($desc) && $desc !~ m/\n$/;
        $conf->{description} = $desc . "$ID_MARKER $id\n";
        PVE::LXC::Config->write_config($vmid, $conf);
    });
    return $id;
}

sub backup_init {
    my ($self, $vmid, $vmtype, $start_time) = @_; # native signature: PVE passes no job options

    my $uuid = RS::new_uuid();
    my $node = PVE::INotify::nodename();
    my $b = {
        uuid => $uuid,
        vmid => $vmid,
        type => $vmtype,
        start => $start_time,
        ns => $self->namespace(),
        node => $node,
        extra_tags => $self->extra_tags(),
        components => [],
        # The REST guard returns an empty list, which would leave the session key unpaired.
        session => scalar(RS::check_mount_guard($self->{scfg}, $self->{storeid})),
    };

    my $config_class;
    if ($vmtype eq 'qemu') {
        require PVE::QemuConfig;
        $config_class = 'PVE::QemuConfig';
    } else {
        require PVE::LXC::Config;
        $config_class = 'PVE::LXC::Config';
    }
    my $conf = $config_class->load_config($vmid);
    RS::require_unprivileged_ct($vmid, $conf) if $vmtype eq 'lxc';
    # Fleecing guidance for QEMU only, and never blocking: PVE enforces the
    # effective settings itself (see warn_if_no_effective_fleecing).
    $self->warn_if_no_effective_fleecing($vmid) if $vmtype eq 'qemu';
    $b->{name} = $conf->{ $vmtype eq 'qemu' ? 'name' : 'hostname' };
    my $identity = $config_class->can('get_identity') && $config_class->get_identity($conf);
    if ($identity) {
        ($b->{guest}, $b->{guest_source}) = ($identity->{uid}, 'pve-uid');
    } elsif ($vmtype eq 'qemu') {
        if (($conf->{smbios1} // '') =~ m/\buuid=([0-9a-fA-F-]{36})\b/) {
            ($b->{guest}, $b->{guest_source}) = (lc($1), 'smbios1-uuid');
        } else {
            die "VM $vmid has no guest identity or smbios1 uuid\n";
        }
    } else {
        ($b->{guest}, $b->{guest_source}) = ($self->ensure_ct_identity($vmid), 'description-marker');
    }
    $b->{name} = undef if !RS::safe_value($b->{name});

    $self->{backup} = $b;
    $self->log('info', "proxrest $VERSION_STRING: backup $uuid, namespace '$b->{ns}',"
        . " guest identity $b->{guest} ($b->{guest_source})");

    return { 'archive-name' => RS::volname_for($vmtype, $vmid, $start_time, $uuid) };
}

sub backup_get_mechanism {
    my ($self, $vmid, $vmtype) = @_;
    return 'file-handle' if $vmtype eq 'qemu';
    return 'directory' if $vmtype eq 'lxc';
    die "unsupported guest type '$vmtype'\n";
}

sub backup_handle_log_file { return }

sub backup_vm_query_incremental { return } # V1: full reads, dedup by restic

sub component_tags {
    my ($self, $component) = @_;
    my $b = $self->{backup};
    return map { ('--tag', $_) } (RS::base_tags($b), "component:$component");
}

sub common_backup_args {
    my ($self, $info) = @_;
    my @a = ('--json', '--host', $self->{backup}->{node});
    if (my $bw = $info->{'bandwidth-limit'}) {
        my $kib = int($bw / 1024) || 1;
        push @a, '--limit-upload', $kib;
    }
    if (my $c = $self->{scfg}->{'restic-compression'}) {
        push @a, '--compression', $c;
    }
    return @a;
}

sub parse_summary {
    my ($out) = @_;
    my $summary;
    for my $line (split(/\n/, $out)) {
        next if $line !~ m/^\{/;
        my $j = eval { decode_json($line) } or next;
        $summary = $j if ($j->{message_type} // '') eq 'summary';
    }
    return $summary;
}

# Clear a lock left by a restic process that was killed or failed. Never fatal: the
# original backup error is what the operator needs to see.
sub release_stale_locks {
    my ($self) = @_;
    eval {
        RS::clear_stale_locks($self->{scfg}, $self->{storeid}, sub { $self->log(@_) });
        1;
    } or $self->log('warn', "lock cleanup skipped: " . ($@ =~ s/\s+$//r));
    return;
}

# Pass an interrupt on to restic (our children) so it can release its repository lock, and
# wait for it to exit. Zombies count as exited.
sub child_pids {
    my ($ppid) = @_;
    my @pids;
    opendir(my $dh, '/proc') or return ();
    # PIDs from /proc are tainted (PVE runs with -T): untaint by matching the digits
    for my $raw (readdir($dh)) {
        next if $raw !~ /^(\d+)$/;
        my $e = $1;
        open(my $fh, '<', "/proc/$e/stat") or next;
        my $stat = <$fh> // '';
        close($fh);
        my ($state, $pp) = $stat =~ m/\)\s+(\S)\s+(\d+)/;
        push @pids, $e if defined($pp) && $pp == $ppid && ($state // '') ne 'Z';
    }
    closedir($dh);
    return @pids;
}

sub interrupt_children {
    my @kids = child_pids($$);
    kill('INT', @kids) if @kids;
    for (1 .. 200) { # up to 20 s for restic to unlock and exit
        last if !grep { my $st = child_state($_); $st ne 'gone' && $st ne 'Z' } @kids;
        usleep(100_000);
    }
    return;
}

sub child_state {
    my ($pid) = @_;
    ($pid) = $pid =~ /^(\d+)$/ or return 'gone';
    open(my $fh, '<', "/proc/$pid/stat") or return 'gone';
    my $stat = <$fh> // '';
    close($fh);
    my ($state) = $stat =~ m/\)\s+(\S)/;
    return $state // 'gone';
}

# Back up one stream from stdin (string or '<&FD') as a component snapshot.
sub backup_stream {
    my ($self, $component, $filename, $input, $expected_size, $info) = @_;

    my @args = ('backup', '--stdin', '--stdin-filename', $filename,
        $self->common_backup_args($info), $self->component_tags($component));

    my $t0 = time();
    my ($code, $out, $err);
    eval { ($code, $out, $err) = $self->run_restic(\@args, input => $input, noerr => 1); 1 } or do {
        my $e = $@;
        $self->log('info', "a component snapshot of this backup was published, but the backup is not"
            . " committed: it stays hidden and only its data is reused (deduplication)");
        $self->release_stale_locks();
        die $e;
    };
    if ($code != 0) {
        $self->release_stale_locks();
    }
    my $verify_start = Time::HiRes::time();
    die "component '$component': restic reported partial source read (exit 3) - failing\n"
        if $code == 3;
    die "component '$component': restic backup failed (exit $code): $err\n" if $code != 0;

    my $s = parse_summary($out) or die "component '$component': no restic summary\n";
    my $snap = $s->{snapshot_id} or die "component '$component': no snapshot id\n";
    my $bytes = $s->{total_bytes_processed} // -1;
    if (defined($expected_size) && $bytes != $expected_size) {
        die "component '$component': byte count mismatch (expected $expected_size, restic read"
            . " $bytes) - stream truncated?\n";
    }
    $self->{backup}->{basic_verify_seconds} += Time::HiRes::time() - $verify_start;
    my $dt = time() - $t0 || 1;
    $self->log('info', sprintf("component %s: %s bytes, %s new data added, snapshot %s (%ds)",
        $component, $bytes, $s->{data_added} // '?', substr($snap, 0, 8), $dt));

    push @{ $self->{backup}->{components} }, {
        name => $component,
        file => "/$filename",
        snapshot_id => $snap,
        size => $bytes + 0,
        role => ($component =~ m/^disk-/ ? 'disk' : $component),
        %{ $info->{extra} // {} },
    };
    return $snap;
}

sub backup_config_components {
    my ($self, $guest_config, $firewall_config) = @_;
    my $b = $self->{backup};
    my $cfgname = $b->{type} eq 'qemu' ? 'qemu-server.conf' : 'pct.conf';
    $self->backup_stream('config', $cfgname, $guest_config, length($guest_config), {});
    $b->{expected_config} = $guest_config if $self->verify_mode() eq 'enhanced';
    if (defined($firewall_config) && length($firewall_config)) {
        $self->backup_stream('firewall', 'firewall.conf', $firewall_config,
            length($firewall_config), {});
    }
}

# Enhanced verification: read back component metadata before commit.
sub verify_components {
    my ($self) = @_;
    my $b = $self->{backup};
    return if $self->verify_mode() ne 'enhanced';
    my $t0 = time();
    my $snaps = RS::list_snapshots($self->{scfg}, $self->{storeid},
        $b->{uuid});
    my %by_id = map { $_->{id} => $_ } @$snaps;
    my $verified_config = 0;
    for my $c (@{ $b->{components} }) {
        my $s = $by_id{ $c->{snapshot_id} }
            or die "verification: component '$c->{name}' snapshot not found in repository\n";
        my $t = RS::tags_to_hash($s->{tags});
        die "verification: component '$c->{name}' tags mismatch\n"
            if ($t->{component} // '') ne $c->{name} || ($t->{backup} // '') ne $b->{uuid};
        my $sz = RS::snapshot_size($s);
        die "verification: component '$c->{name}' size mismatch ($sz vs $c->{size})\n"
            if $sz && $sz != $c->{size};
        if ($c->{name} eq 'config') {
            my ($config, $error) = RS::catalogue_file($self->{scfg}, $self->{storeid}, $s, $c->{file});
            die "verification: cannot read guest configuration: $error\n" if defined($error);
            my $expected = $b->{expected_config};
            die "verification: guest configuration mismatch\n"
                if !defined($expected) || ($config ne $expected && $config ne "$expected\n");
            delete $b->{expected_config};
            $verified_config = 1;
        }
    }
    die "verification: missing guest configuration\n" if !$verified_config;
    $self->log('info', sprintf("enhanced verification of %d components ok (%ds)",
        scalar(@{ $b->{components} }), time() - $t0));
}

sub commit {
    my ($self) = @_;
    my $b = $self->{backup};
    my $verify_start = Time::HiRes::time();
    my @parts = map { $_->{name} } @{ $b->{components} };
    my %seen;
    die "duplicate component names\n" if grep { $seen{$_}++ } @parts;
    die "backup missing guest configuration\n" if !$seen{config};
    die "VM backup missing disks\n" if $b->{type} eq 'qemu' && !grep { /^disk-/ } @parts;
    die "container backup missing rootfs\n" if $b->{type} eq 'lxc' && !$seen{rootfs};

    $b->{basic_verify_seconds} += Time::HiRes::time() - $verify_start;
    $self->log('info', sprintf('basic component summary and inventory checks: %.3fs (mode %s)',
        $b->{basic_verify_seconds}, $self->verify_mode()));

    $self->verify_components();

    my $manifest = {
        schema => $RS::SCHEMA + 0,
        application => 'proxrest',
        provider_version => $VERSION_STRING,
        backup_uuid => $b->{uuid},
        type => $b->{type},
        vmid => $b->{vmid} + 0,
        name => $b->{name},
        source_node => $b->{node},
        namespace => $b->{ns},
        guest_id => $b->{guest},
        guest_id_source => $b->{guest_source},
        backup_time => $b->{start} + 0,
        consistency => $b->{consistency} // 'pve-snapshot-access',
        components => $b->{components},
        exclusions => $b->{exclusions} // [],
    };
    my $json = JSON->new->canonical->pretty->encode($manifest);

    my @tags = map { ('--tag', $_) } (
        RS::base_tags($b),
        'component:commit',
        "time:$b->{start}",
        'parts:' . join('+', @parts),
    );

    my @args = ('backup', '--stdin', '--stdin-filename', 'manifest.json', '--json',
        '--host', $b->{node}, @tags);
    my ($code, $out, $err) = $self->run_restic(\@args, input => $json, noerr => 1);
    if ($code != 0) {
        # The commit may still have been accepted (e.g. response lost). Re-check
        # rather than blindly publishing a second commit.
        my ($points) = eval { RS::recovery_points($self->{scfg}, $self->{storeid}, uuid => $b->{uuid}) };
        if ($points && grep { $_->{uuid} eq $b->{uuid} } @$points) {
            $self->log('warn', "commit command failed but commit is present in repository - accepting");
        } else {
            die "commit failed (exit $code): $err\n";
        }
    } else {
        my $s = parse_summary($out);
        $b->{commit_id} = $s->{snapshot_id} if $s;
    }
    # The commit snapshot exists, although subsequent validation can still fail.
    $b->{commit_published} = 1;

    if ($self->verify_mode() eq 'enhanced') {
        my $t0 = time();
        my ($points) = RS::recovery_points($self->{scfg}, $self->{storeid}, uuid => $b->{uuid});
        die "post-commit discovery failed: recovery point $b->{uuid} not discoverable"
            . " (commit may exist; not re-publishing)\n"
            if !grep { $_->{uuid} eq $b->{uuid} } @$points;
        $self->log('info', sprintf("recovery point %s committed and discoverable (%ds)",
            $b->{uuid}, time() - $t0));
    } else {
        $self->log('info', "recovery point $b->{uuid} committed");
    }
    RS::recheck_local_session($b->{session}, "while committing the backup");
    $b->{committed} = 1;
    my $total = 0;
    $total += $_->{size} for @{ $b->{components} };
    $b->{total} = $total;
}

# ---------------- VM backup ----------------

sub backup_vm {
    my ($self, $vmid, $guest_config, $volumes, $info) = @_;
    my $b = $self->{backup} or die "backup_init not called\n";

    die "VM backup has no eligible disks\n" if !keys %$volumes;
    for my $device (sort keys %$volumes) {
        my $v = $volumes->{$device};
        die "unsafe device name '$device'\n" if $device !~ m/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
        my $fh = $v->{'file-handle'} or die "no file handle for '$device'\n";
        my $component = 'disk-' . lc($device);
        $component =~ s/_/-/g;
        $self->log('info', "streaming $device ($v->{size} bytes) into restic");
        $self->backup_stream($component, "$device.raw", '<&' . fileno($fh), $v->{size},
            { %$info, extra => { device => $device } });
        # Restic has published the complete disk, so the export no longer needs its blocks.
        PVE::Storage::Common::deallocate($fh, 0, $v->{size});
        $self->log('info', "released fleecing blocks for $device");
    }
    $self->backup_config_components($guest_config, $info->{'firewall-config'});
    $self->commit();
    return;
}

# ---------------- container backup ----------------
#
# backup_container() runs as the (unprivileged) container root, which cannot
# write to a root-owned local repository. So: backup_container_prepare() starts
# a privileged worker running restic on a FIFO; backup_container() produces a
# vzdump-compatible tar stream (container-perspective IDs) into the FIFO and
# reports its exit status and byte count; the worker commits only if both
# ends agree.

sub workdir {
    my ($self) = @_;
    my ($u) = ($self->{backup}->{uuid} // '') =~ m/^([0-9a-f-]{36})$/ or die "no backup uuid\n";
    return "$RUNDIR/$u";
}

sub backup_container_prepare {
    my ($self, $vmid, $info) = @_;
    my $b = $self->{backup} or die "backup_init not called\n";
    my $uid = $info->{'backup-user-id'} // 0;
    ($uid) = $uid =~ m/^(\d+)$/ or die "bad backup user id\n";

    my $wd = $self->workdir();
    make_path($RUNDIR, { mode => 0711 });
    remove_tree($wd);
    mkdir($wd, 0711) or die "mkdir $wd: $!\n";
    chmod 0711, $wd;
    my $fifo = "$wd/stream";
    mkfifo($fifo, 0600) or die "mkfifo: $!\n";
    chown($uid, $uid, $fifo) or die "chown fifo: $!\n";
    mkdir("$wd/st", 0700) or die "mkdir st: $!\n";
    chown($uid, $uid, "$wd/st") or die "chown st: $!\n";

    my $pid = fork() // die "fork failed: $!\n";
    if (!$pid) {
        my $rc = 1;
        eval {
            $SIG{TERM} = $SIG{INT} = sub { interrupt_children(); die "worker interrupted\n" };
            $self->ct_worker($info);
            $rc = 0;
        };
        my $err = $@;
        eval {
            PVE::Tools::file_set_contents("$wd/result.json.tmp",
                encode_json({ ok => $rc == 0 ? JSON::true : JSON::false, error => $err // '',
                    published => ($self->{backup} && $self->{backup}->{commit_published})
                        ? JSON::true : JSON::false }), 0644);
            rename("$wd/result.json.tmp", "$wd/result.json");
        };
        POSIX::_exit($rc);
    }
    $self->{ct_worker} = $pid;
    return;
}

sub wait_for_file {
    my ($path, $timeout, $alive) = @_;
    my $end = time() + $timeout;
    while (time() < $end) {
        return 1 if -f $path;
        return (-f $path ? 1 : 0) if $alive && !$alive->();
        usleep(200_000);
    }
    return -f $path ? 1 : 0;
}

# Works across users (the producer runs as the container root): no signal
# permission needed, and a zombie counts as dead.
sub pid_alive {
    my ($pid) = @_;
    open(my $fh, '<', "/proc/$pid/stat") or return 0;
    my ($state) = (<$fh> // '') =~ m/\) (\S)/;
    return defined($state) && $state ne 'Z';
}

sub ct_worker {
    my ($self, $info) = @_;
    my $wd = $self->workdir();
    my $b = $self->{backup};

    open(my $in, '<', "$wd/stream") or die "open stream: $!\n"; # blocks for producer
    my ($snap);
    eval {
        $snap = $self->backup_stream('rootfs', 'rootfs.tar', '<&' . fileno($in), undef,
            { %$info, extra => { format => 'tar', 'id-perspective' => 'container' } });
    };
    my $err = $@;
    close($in);
    # restic's own error is the root cause; the producer only sees a broken pipe
    die $err if $err;

    # producer report (written after the producer closed its end)
    wait_for_file("$wd/st/producer.json", 120)
        or die "producer did not report completion - treating as failed\n";
    my $p = eval { decode_json(PVE::Tools::file_get_contents("$wd/st/producer.json", 65536)) }
        or die "malformed producer report\n";
    die "tar producer failed: exit $p->{exit}" . ($p->{error} ? " ($p->{error})" : '') . "\n"
        if $p->{exit} != 0;
    my $c = $b->{components}->[-1];
    die "byte count mismatch: producer wrote $p->{bytes}, restic read $c->{size}\n"
        if $p->{bytes} != $c->{size};

    my $guest_config = PVE::Tools::file_get_contents("$wd/st/guest.conf", 1024 * 1024);
    $b->{exclusions} = $p->{exclusions} // [];
    $self->backup_config_components($guest_config, $info->{'firewall-config'});
    $self->commit();
    PVE::Tools::file_set_contents("$wd/summary.json", encode_json({
        size => $b->{total}, uuid => $b->{uuid} }), 0644);
}

sub backup_container {
    my ($self, $vmid, $guest_config, $exclude_patterns, $info) = @_;
    my $wd = $self->workdir();
    my $report = { exit => 255, bytes => 0 };

    PVE::Tools::file_set_contents("$wd/st/guest.conf", $guest_config, 0600);

    my @flags = @PVE::Storage::Plugin::COMMON_TAR_FLAGS;
    my @tar = ('tar', 'cpf', '-', @flags, '--one-file-system', '--warning=no-file-ignored',
        "--directory=$info->{directory}");
    my (@excl_noanchor, @excl_anchor);
    for my $pat (@{ $exclude_patterns // [] }) {
        if ($pat =~ m|^/|) { push @excl_anchor, $pat } else { push @excl_noanchor, $pat }
    }
    push @tar, '--no-anchored', '--exclude=lost+found';
    push @tar, map { "--exclude=$_" } @excl_noanchor;
    push @tar, '--anchored';
    push @tar, map { "--exclude=.$_" } @excl_anchor;
    push @tar, @{ $info->{sources} };
    $report->{exclusions} = [@{ $exclude_patterns // [] }];

    eval {
        open(my $out, '>', "$wd/stream") or die "open stream for writing: $!\n";
        binmode($out);
        my $tpid = open(my $tarfh, '-|') // die "fork tar: $!\n";
        if (!$tpid) {
            open(STDERR, '>', "$wd/st/tar.err");
            $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
            exec(map { RS::untaint($_) } @tar) or POSIX::_exit(255);
        }
        binmode($tarfh);
        my $buf;
        my $tail = '';
        while (1) {
            my $n = sysread($tarfh, $buf, 1024 * 1024);
            die "read from tar: $!\n" if !defined($n);
            last if $n == 0;
            my $off = 0;
            while ($off < $n) {
                my $w = syswrite($out, $buf, $n - $off, $off);
                die "write to restic: $!\n" if !defined($w);
                $off += $w;
            }
            $report->{bytes} += $n;
            $tail = substr($tail . substr($buf, 0, $n), -1024);
        }
        close($tarfh);
        my $status = $?;
        # a signal-killed producer must never look like success
        $report->{exit} = $status == 0 ? 0 : (($status & 127) ? 128 + ($status & 127) : ($status >> 8) || 255);
        $report->{error} = "tar killed by signal " . ($status & 127) if $status & 127;
        # independent end-of-archive check: complete tar streams are 512-byte
        # aligned and end with (at least) two zero blocks
        if ($report->{exit} == 0
            && ($report->{bytes} % 512 != 0 || length($tail) != 1024 || $tail ne ("\0" x 1024))) {
            $report->{exit} = 254;
            $report->{error} = "tar stream lacks end-of-archive marker (truncated)";
        }
        close($out) or die "close stream: $!\n";
    };
    if (my $err = $@) {
        $report->{error} = "$err";
    }
    if ($report->{exit} != 0) {
        my $tail = eval { PVE::Tools::file_get_contents("$wd/st/tar.err", 8192) } // '';
        $report->{error} = ($report->{error} // '') . $tail;
    }
    PVE::Tools::file_set_contents("$wd/st/producer.json.tmp", encode_json($report), 0600);
    rename("$wd/st/producer.json.tmp", "$wd/st/producer.json");

    die "tar producer failed: " . ($report->{error} // "exit $report->{exit}") . "\n"
        if $report->{exit} != 0;

    # wait for the privileged worker to finish restic + commit
    my $worker = $self->{ct_worker};
    wait_for_file("$wd/result.json", 24 * 3600, $worker ? sub { pid_alive($worker) } : undef)
        or die "restic worker ended without a result (killed?)\n";
    my $res = decode_json(PVE::Tools::file_get_contents("$wd/result.json", 65536));
    die "restic worker failed: $res->{error}\n" if !$res->{ok};
    return;
}

sub backup_cleanup {
    my ($self, $vmid, $vmtype, $success, $info) = @_;
    my $b = $self->{backup};
    my $res = {};

    if (my $pid = delete $self->{ct_worker}) {
        if (waitpid($pid, WNOHANG) == 0) {
            kill('TERM', $pid);
            for (1 .. 300) { last if waitpid($pid, WNOHANG) != 0; usleep(100_000) } # worker waits up to 20 s for restic
            if (waitpid($pid, WNOHANG) == 0) { kill('KILL', $pid); waitpid($pid, 0); }
        }
        my $wd = $self->workdir();
        if ($success) {
            my $r = eval { decode_json(PVE::Tools::file_get_contents("$wd/result.json", 65536)) };
            die "container backup was not committed\n" if !$r || !$r->{ok};
            my $s = eval { decode_json(PVE::Tools::file_get_contents("$wd/summary.json", 65536)) };
            $b->{committed} = 1;
            $b->{total} = $s->{size} if $s;
        } else {
            my $r = eval { decode_json(PVE::Tools::file_get_contents("$wd/result.json", 65536)) };
            $self->log('err', "restic worker: $r->{error}") if $r && !$r->{ok} && $r->{error};
            $b->{commit_published} = 1 if $b && $r && $r->{published};
        }
        remove_tree($wd);
    }

    if ($success) {
        die "backup reported success but no recovery point was committed\n"
            if !$b || !$b->{committed};
        RS::recheck_local_session($b->{session}, "while finishing the backup");
        $res->{stats} = { 'archive-size' => $b->{total} // 0 };
    } elsif ($b) {
        if (!$b->{commit_published}) {
            # the commit may have landed while its command was interrupted: ask the repository
            my ($points) = eval { RS::recovery_points($self->{scfg}, $self->{storeid}, uuid => $b->{uuid}) };
            if (!$points) {
                $b->{commit_state_unknown} = 1;
            } elsif (grep { $_->{uuid} eq $b->{uuid} } @$points) {
                $b->{commit_published} = 1;
            }
        }
        if ($b->{commit_published}) {
            $self->log('warn', "backup $b->{uuid} has a published commit snapshot; check the catalogue to confirm"
                . " the recovery point is usable before retrying");
        } elsif ($b->{commit_state_unknown}) {
            $self->log('warn', "backup $b->{uuid}: commit state could not be verified (repository"
                . " unreadable); check the repository before retrying");
        } else {
            $self->log('warn', "backup $b->{uuid} not committed; uncommitted components stay"
                . " invisible (available for deduplication / manual cleanup)");
        }
    }
    delete $self->{backup};
    return $res;
}

# ---------------- restore ----------------

sub restore_get_mechanism {
    my ($self, $volname) = @_;
    my $a = RS::parse_archive_name($volname);
    return ('qemu-img', 'qemu') if $a->{type} eq 'qemu';
    return ('tar', 'lxc');
}

sub point_and_manifest {
    my ($self, $volname) = @_;
    my $cache = $self->{restore_cache} //= {};
    return @{ $cache->{$volname} } if $cache->{$volname};
    my $p = RS::find_point($self->{scfg}, $self->{storeid}, $volname);
    my $m = $p->{manifest};
    $cache->{$volname} = [$p, $m];
    return ($p, $m);
}

sub component_by_name {
    my ($m, $name) = @_;
    my ($c) = grep { $_->{name} eq $name } @{ $m->{components} };
    return $c;
}

# The configuration PVE restores a guest from.
#
# PVE builds the list of volumes a restore allocates from the '#qmdump#map' lines of the archived
# configuration only: PVE::QemuServer::parse_backup_hints reads disk allocation from the map and
# ignores the plain "scsi0:"-style lines for anything but cloud-init drives. The map must therefore
# stay - a restore without it allocates no volume and copies the archived "scsi0:" line verbatim, so
# the restored guest would point at the source guest's disks.
#
# What must not stay is the storage a map line names. PVE uses the requested target storage when one
# is given ('--storage'), but an unqualified restore otherwise takes the map's storage - and for a
# VM that lived on a storage such as 'local' that failed with "Content type 'images' is not available
# on storage 'local'". Blanking the storage field of each VM map line leaves the allocation to PVE:
# the target storage when one is requested, otherwise PVE's own default. The device and format fields
# are kept, so the disk inventory and the restored disk format are unchanged.
#
# Containers are left alone: PVE reads their rootfs from the same map, and an empty storage field
# would send that lookup through the same fallback rather than the storage the container lived on.
sub restore_config {
    my ($self, $volname, $raw) = @_;
    my ($p) = $self->point_and_manifest($volname);
    return $raw if $p->{type} eq 'lxc';
    $raw =~ s/^#qmdump#map:([^:\n]+):([^:\n]+):[^:\n]*:/#qmdump#map:$1:$2::/mg;
    return $raw;
}

sub archive_get_guest_config {
    my ($self, $volname) = @_;
    my ($p, $m) = $self->point_and_manifest($volname);
    my $c = component_by_name($m, 'config') or die "recovery point has no config component\n";
    my $raw = RS::dump_file($self->{scfg}, $self->{storeid}, $p->{components}->{config}, $c->{file});
    # Replacement restore keeps the lineage: make sure the CT identity marker
    # travels with the restored config (first backup predates the marker).
    if ($p->{type} eq 'lxc' && ($m->{guest_id_source} // '') eq 'description-marker'
        && $raw !~ m/\Q$ID_MARKER\E/) {
        $raw = "#$ID_MARKER $p->{guest}\n" . $raw;
    }
    return $self->restore_config($volname, $raw);
}

sub archive_get_firewall_config {
    my ($self, $volname) = @_;
    my ($p, $m) = $self->point_and_manifest($volname);
    my $c = component_by_name($m, 'firewall') or return undef;
    return RS::dump_file($self->{scfg}, $self->{storeid}, $p->{components}->{firewall}, $c->{file});
}

# restic mount (FUSE) gives PVE a seekable, sized path without staging.
sub start_mount {
    my ($self, $p) = @_;
    return $self->{mount} if $self->{mount};

    my ($raw_env, $session) = RS::restic_env($self->{scfg}, $self->{storeid});
    make_path($RUNDIR, { mode => 0711 });
    # private parent (0700, root): with allow_other the FUSE mount must not be
    # reachable by other local users; PVE's userns tar only reads via an
    # inherited file descriptor.
    my ($short) = $p->{uuid} =~ m/^([0-9a-f]{8})/ or die "bad uuid\n";
    my $priv = "$RUNDIR/mnt-$$-$short";
    my $mnt = "$priv/m";
    if (-d $priv) {
        die "stale mount at $mnt\n" if RS::mountpoints()->{$mnt};
        remove_tree($priv);
    }
    mkdir($priv, 0700) or die "mkdir $priv: $!\n";
    chmod(0700, $priv);
    mkdir($mnt, 0700) or die "mkdir $mnt: $!\n";

    my $env = RS::untaint_env($raw_env);
    my @snapids = map { $_->{id} } values %{ $p->{components} };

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
            exec(map { RS::untaint($_) } ($RS::RESTIC, 'mount', '--allow-other', '--tag', "$RS::APP_TAG,backup:$p->{uuid}", $mnt))
                or die "exec failed: $!\n";
        };
        POSIX::_exit(255);
    }
    $self->{mount} = { pid => $pid, dir => $mnt, priv => $priv, session => $session };

    my $end = time() + 120;
    while (time() < $end) {
        last if !grep { !-d "$mnt/ids/" . substr($_, 0, 8) } @snapids;
        if (waitpid($pid, WNOHANG) != 0) {
            my $log = eval { PVE::Tools::file_get_contents("$priv/mount.log", 8192) } // '';
            delete $self->{mount};
            remove_tree($priv);
            die "restic mount exited early: " . RS::redact($log) . "\n";
        }
        usleep(250_000);
    }
    if (grep { !-d "$mnt/ids/" . substr($_, 0, 8) } @snapids) {
        $self->stop_mount();
        die "restic mount did not expose the recovery point in time\n";
    }
    eval { RS::recheck_local_session($session, "while opening the restore"); 1 } or do {
        my $error = $@;
        $self->stop_mount();
        die $error;
    };
    return $self->{mount};
}

sub stop_mount {
    my ($self) = @_;
    my $m = delete $self->{mount} or return;
    eval { run_command(['fusermount3', '-u', '-z', RS::untaint($m->{dir})], noerr => 1, quiet => 1) };
    kill('TERM', $m->{pid});
    for (1 .. 100) { last if waitpid($m->{pid}, WNOHANG) != 0; usleep(100_000) }
    if (waitpid($m->{pid}, WNOHANG) == 0) { kill('KILL', $m->{pid}); waitpid($m->{pid}, 0); }
    remove_tree($m->{priv}) if !RS::mountpoints()->{ $m->{dir} };
}

sub component_path {
    my ($self, $c) = @_;
    my $m = $self->{mount} or die "not mounted\n";
    RS::recheck_local_session($m->{session}, "during restore");
    my ($short) = ($c->{snapshot_id} // '') =~ m/^([0-9a-f]{8})/ or die "bad snapshot id\n";
    my ($file) = ($c->{file} // '') =~ m!^(/[A-Za-z0-9][A-Za-z0-9._-]{0,127})$! or die "bad component path\n";
    my ($dir) = $m->{dir} =~ m!^(/run/proxrest/mnt-[0-9]+-[0-9a-f]{8}/m)$! or die "bad mount dir\n";
    my $path = "$dir/ids/$short$file";
    die "component file '$c->{file}' not found in mounted snapshot\n" if -l $path || !-f $path;
    if (defined($c->{size})) {
        my $got = -s $path;
        die "component '$c->{name}' size mismatch in mount ($got vs $c->{size})\n"
            if $got != $c->{size};
    }
    return $path;
}

sub restore_vm_init {
    my ($self, $volname) = @_;
    my ($p, $m) = $self->point_and_manifest($volname);
    die "recovery point is not a VM backup\n" if $p->{type} ne 'qemu';
    $self->start_mount($p);
    my $res = {};
    for my $c (grep { ($_->{role} // '') eq 'disk' } @{ $m->{components} }) {
        my $dev = $c->{device} // die "disk component without device\n";
        die "unsafe device name\n" if $dev !~ m/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
        $res->{$dev} = { size => $c->{size} + 0 };
    }
    $self->log('info', "restoring recovery point $p->{uuid} (namespace '$p->{ns}',"
        . " source node '" . ($p->{node} // '?') . "'): "
        . join(', ', map { "$_->{device} ($_->{size} bytes)" }
            grep { ($_->{role} // '') eq 'disk' } @{ $m->{components} }));
    return $res;
}

sub restore_vm_volume_init {
    my ($self, $volname, $device_name, $info) = @_;
    my ($p, $m) = $self->point_and_manifest($volname);
    # only disk components may supply a disk: a config or firewall component must never shadow one
    my ($c) = grep { ($_->{role} // '') eq 'disk' && ($_->{device} // '') eq $device_name } @{ $m->{components} };
    die "no disk component for device '$device_name'\n" if !$c;
    return { 'qemu-img-path' => $self->component_path($c) };
}

sub restore_vm_volume_cleanup { return }

sub restore_vm_cleanup {
    my ($self, $volname) = @_;
    $self->stop_mount();
    # a killed mount leaves its read lock behind; clear it now, not at the next backup
    $self->release_stale_locks();
    return;
}

sub restore_container_init {
    my ($self, $volname, $storeid_or_info, $info) = @_;
    my ($p, $m) = $self->point_and_manifest($volname);
    die "recovery point is not a container backup\n" if $p->{type} ne 'lxc';
    $self->start_mount($p);
    my $c = component_by_name($m, 'rootfs') or die "no rootfs component\n";
    $self->log('info', "restoring recovery point $p->{uuid} (namespace '$p->{ns}')");
    return { 'tar-path' => $self->component_path($c) };
}

sub restore_container_cleanup {
    my ($self, $volname, @rest) = @_;
    $self->stop_mount();
    $self->release_stale_locks();
    return;
}

sub DESTROY {
    my ($self) = @_;
    eval { $self->stop_mount() } if $self->{mount};
}

1;
