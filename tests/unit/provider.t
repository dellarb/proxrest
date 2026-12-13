#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use File::Temp ();
use lib "$FindBin::Bin/../support";
use ProxTest;

BEGIN {
    $PVE::BackupProvider::Plugin::Base::VERSION = 1;
    $INC{'PVE/BackupProvider/Plugin/Base.pm'} = 1;
    $INC{'PVE/INotify.pm'} = 1;
}
use PVE::Storage::Custom::ResticPlugin::Provider;

my $P = 'PVE::Storage::Custom::ResticPlugin::Provider';
sub provider {
    my ($mode) = @_;
    my $p = $P->new(undef, { 'restic-verify' => $mode, 'restic-compression' => 'max' }, 'test', sub {});
    $p->{backup} = { node => 'node', ns => 'test', type => 'qemu', vmid => 100,
        guest => 'guest', uuid => '11111111-1111-4111-8111-111111111111', components => [] };
    return $p;
}

case 'backup-options' => sub {
    my $p = provider('basic');
    is_deeply([$p->common_backup_args({ 'bandwidth-limit' => 1048576 })],
        ['--json', '--host', 'node', '--limit-upload', 1024, '--compression', 'max'],
        'PVE bytes per second become Restic KiB per second with native compression');
};

case 'partial-source-rejected-in-both-modes' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Provider::run_restic = sub { return (3, '', 'partial source read') };
    local *PVE::Storage::Custom::ResticPlugin::Provider::release_stale_locks = sub {};
    for my $mode (qw(basic enhanced)) {
        my $p = provider($mode);
        my $ok = eval { $p->backup_stream('config', 'config', 'data', 4, {}); 1 };
        ok(!$ok, "$mode rejects Restic partial source read");
        like($@, qr/partial source read/, "$mode reports the cause");
        is(scalar(@{ $p->{backup}->{components} }), 0, "$mode records no successful component");
    }
};

case 'truncated-stream-rejected-in-both-modes' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Provider::run_restic = sub {
        return (0, '{"message_type":"summary","snapshot_id":"abc12345","total_bytes_processed":3}', '');
    };
    for my $mode (qw(basic enhanced)) {
        my $p = provider($mode);
        ok(!eval { $p->backup_stream('config', 'config', 'data', 4, {}); 1 }, "$mode rejects truncated stream");
        like($@, qr/byte count mismatch/, "$mode reports the byte count mismatch");
        is(scalar(@{ $p->{backup}->{components} }), 0, "$mode records no successful component");
    }
};

case 'truncated-vm-disk-keeps-fleecing-blocks' => sub {
    no warnings 'redefine';
    my $discards = 0;
    local *PVE::Storage::Common::deallocate = sub { $discards++ };
    local *PVE::Storage::Custom::ResticPlugin::Provider::run_restic = sub {
        return (0, '{"message_type":"summary","snapshot_id":"abc12345","total_bytes_processed":3}', '');
    };
    open my $disk, '<', '/dev/null' or die "open /dev/null: $!";
    my $p = provider('basic');
    ok(!eval { $p->backup_vm(100, '', { scsi0 => { 'file-handle' => $disk, size => 4 } }, {}); 1 },
        'rejects an incomplete disk');
    like($@, qr/byte count mismatch/, 'failure comes from the stream check');
    is($discards, 0, 'incomplete disk blocks have not been discarded');
};

case 'incomplete-inventory-cannot-commit' => sub {
    no warnings 'redefine';
    my $published = 0;
    local *PVE::Storage::Custom::ResticPlugin::Provider::run_restic = sub { $published++; die 'unexpected publication' };
    for my $mode (qw(basic enhanced)) {
        for my $type (qw(qemu lxc)) {
            my $p = provider($mode);
            $p->{backup}->{type} = $type;
            $p->{backup}->{components} = [{ name => 'config' }];
            ok(!eval { $p->commit(); 1 }, "$mode rejects $type with missing data");
            like($@, qr/missing (?:disks|rootfs)/, 'missing data identified before publication');
            $p->{backup}->{components} = [{ name => $type eq 'qemu' ? 'disk-scsi0' : 'rootfs' }];
            ok(!eval { $p->commit(); 1 }, "$mode rejects $type with missing configuration");
            like($@, qr/missing guest configuration/, 'missing configuration identified before publication');
        }
    }
    is($published, 0, 'no commit was published');
};

case 'commit-response-loss-reconciled-without-republication' => sub {
    no warnings 'redefine';
    my ($calls, $result, $lookup_error);
    local *PVE::Storage::Custom::ResticPlugin::Provider::run_restic = sub {
        $calls++;
        return (1, '', 'connection lost');
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub {
        die "lookup unavailable\n" if $lookup_error;
        return $result;
    };
    for my $scenario (qw(accepted absent unavailable)) {
        my $p = provider('basic');
        $p->{backup}->{start} = 1;
        $p->{backup}->{components} = [ { name => 'config', size => 4 },
            { name => 'disk-scsi0', size => 8 } ];
        $calls = 0;
        $lookup_error = $scenario eq 'unavailable';
        $result = $scenario eq 'accepted' ? [{ uuid => $p->{backup}->{uuid} }] : [];
        my $ok = eval { $p->commit(); 1 };
        is(!!$ok, $scenario eq 'accepted' ? 1 : '', "$scenario outcome is reconciled safely");
        is($calls, 1, "$scenario does not publish a second commit");
        ok(!$p->{backup}->{committed} || $scenario eq 'accepted', "$scenario does not claim an unknown commit");
    }
};

case 'failed-backup-reports-commit-state' => sub {
    no warnings 'redefine';
    my ($points, $error, @logs);
    local *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub {
        die "unavailable\n" if $error;
        return $points;
    };
    local *PVE::Storage::Custom::ResticPlugin::Provider::log = sub { push @logs, $_[2] };
    for my $scenario (qw(published absent unknown)) {
        my $p = provider('basic');
        @logs = ();
        $error = $scenario eq 'unknown';
        $points = $scenario eq 'published' ? [{ uuid => $p->{backup}->{uuid} }] : [];
        $p->backup_cleanup(100, 'qemu', 0, {});
        my %expected = (published => qr/has a published commit snapshot/,
            absent => qr/not committed/, unknown => qr/commit state could not be verified/);
        like(join(' ', @logs), $expected{$scenario}, "$scenario commit state is reported");
    }
};

case 'enhanced-reads-guest-configuration' => sub {
    no warnings 'redefine';
    my $snapshot = { id => 'a' x 64, tags => ['component:config',
        'backup:11111111-1111-4111-8111-111111111111'], summary => { total_bytes_processed => 4 } };
    my $readback = "test\n";
    local *PVE::Storage::Custom::ResticPlugin::Restic::list_snapshots = sub { return [$snapshot] };
    local *PVE::Storage::Custom::ResticPlugin::Restic::catalogue_file = sub { return ($readback, undef) };
    my $p = provider('enhanced');
    $p->{backup}->{expected_config} = 'test';
    $p->{backup}->{components} = [{ name => 'config', file => '/qemu-server.conf',
        snapshot_id => $snapshot->{id}, size => 4 }];
    ok(eval { $p->verify_components(); 1 }, 'matching guest configuration is read before commit');
    $p->{backup}->{expected_config} = 'test';
    $readback = "changed\n";
    ok(!eval { $p->verify_components(); 1 }, 'different guest configuration blocks commit');
    like($@, qr/guest configuration mismatch/, 'mismatch is reported');
};

case 'backup-state-is-complete-for-every-storage-type' => sub {
    no warnings qw(once redefine);
    local $INC{'PVE/QemuConfig.pm'} = 1;
    local *PVE::INotify::nodename = sub { 'node' };
    local *PVE::QemuConfig::load_config = sub {
        return { name => 'guest', smbios1 => 'uuid=11111111-1111-4111-8111-111111111111' };
    };
    my $session = { mount => '/' };
    local *PVE::Storage::Custom::ResticPlugin::Restic::local_session = sub { $session };
    # The node default enables fleecing here, so backup_init stays silent (the
    # ineffective/missing cases are checked separately below).
    my $conftmp = File::Temp->new;
    print {$conftmp} "fleecing: enabled=1,storage=local-lvm\n";
    close $conftmp;
    local $PVE::Storage::Custom::ResticPlugin::Provider::VZDUMP_CONF = "$conftmp";
    for my $case ([rest => 'rest:http://example.invalid:8000/repo', undef],
                  [local => '/srv/restic', $session]) {
        my ($kind, $repo, $expected) = @$case;
        my @warnings;
        local $SIG{__WARN__} = sub { push @warnings, $_[0] };
        my $p = $P->new(undef, { 'restic-repo' => $repo }, 'test', sub {});
        $p->backup_init(100, 'qemu', 1);
        is_deeply(\@warnings, [], "$kind: backup initialization emits no warnings");
        ok(exists $p->{backup}->{session}, "$kind: backup state carries a session key");
        is($p->{backup}->{session}, $expected, "$kind: backup state has the expected session");
    }
};

case 'privileged-container-backup-refused' => sub {
    ok(!eval { 'PVE::Storage::Custom::ResticPlugin::Restic'->can('require_unprivileged_ct')->(9902, {}); 1 }, 'config without unprivileged flag is refused');
    like($@, qr/privileged.*refused/s, 'refusal says why');
    ok(!eval { 'PVE::Storage::Custom::ResticPlugin::Restic'->can('require_unprivileged_ct')->(9902, { unprivileged => 0 }); 1 }, 'explicit privileged is refused');
    ok('PVE::Storage::Custom::ResticPlugin::Restic'->can('require_unprivileged_ct')->(9902, { unprivileged => 1 }), 'unprivileged container is accepted');
};

case 'restore-rejects-hostile-manifest-paths-and-roles' => sub {
    my $p = bless { mount => { dir => '/tmp/not-the-private-mount' }, restore_cache => {} }, $P;
    my $snap = 'a' x 64;
    for my $file ('/../../etc/shadow', '/a/b', '/.hidden', '../x', '', "/x\nrm", '/' . ('a' x 200)) {
        ok(!eval { $p->component_path({ name => 'x', file => $file, snapshot_id => $snap, size => 1 }); 1 },
            'component path ' . (length($file) > 20 ? 'overlong' : "'" . ($file =~ s/\n/\\n/r) . "'") . ' rejected');
        like($@, qr/bad component path/, 'unsafe path rejected for the expected reason');
    }
    ok(!eval { $p->component_path({ name => 'x', file => '/ok.raw', snapshot_id => '../..', size => 1 }); 1 }, 'bad snapshot id rejected');
    like($@, qr/bad snapshot id/, 'snapshot id rejection reason');
    ok(!eval { $p->component_path({ name => 'x', file => '/ok.raw', snapshot_id => $snap, size => 1 }); 1 }, 'mount outside the private run directory rejected');
    like($@, qr/bad mount dir/, 'mount directory rejection reason');
    # a config component must never be served as a disk, even with a matching device name
    my $m = { components => [{ name => 'config', role => 'config', device => 'scsi0', file => '/qemu-server.conf', snapshot_id => $snap }] };
    $p->{restore_cache}{vol} = [{ type => 'qemu' }, $m];
    ok(!eval { $p->restore_vm_volume_init('vol', 'scsi0', {}); 1 }, 'non-disk component cannot supply a disk');
    like($@, qr/no disk component/, 'refusal reason');
};

# PVE allocates the target volume of every restored VM disk from the '#qmdump#map' lines of the
# configuration it is handed, and those name the storage the disk came from - so a map for a disk on
# 'local' made PVE use 'local' instead of the requested target and refuse the restore with
# "Content type 'images' is not available on storage 'local'". A VM restore must not see a map.
# PVE builds the allocation list of a restore from the '#qmdump#map' lines only, so the map for a
# VM must stay - without it no volume is allocated and the archived "scsi0:" line is copied
# verbatim, which pointed the restored guest at the source guest's disks. The storage named in the
# map is what must not survive: it made an unqualified restore use the source storage and refuse
# with "Content type 'images' is not available on storage 'local'".
case 'restore-config-blanks-vm-archive-disk-map-storage' => sub {
    my $p = provider('enhanced');
    $p->{restore_cache} = { 'backup/qemu/100/2026-01-01T00:00:00Z/u' => [{ type => 'qemu' }, {}] };
    my $cfg = "name: vm\nscsi0: local:100/vm-100-disk-0.raw,size=1G\n"
        . "#qmdump#map:scsi0:drive-scsi0:local:raw:\n#qmdump#map:scsi1:drive-scsi1:local-lvm:raw:\n";
    my $got = $p->restore_config('backup/qemu/100/2026-01-01T00:00:00Z/u', $cfg);
    is(
        $got,
        "name: vm\nscsi0: local:100/vm-100-disk-0.raw,size=1G\n"
            . "#qmdump#map:scsi0:drive-scsi0::raw:\n#qmdump#map:scsi1:drive-scsi1::raw:\n",
        'every VM map line keeps its device and format but names no storage'
    );
    is(scalar(() = $got =~ /^#qmdump#map:/mg), 2, 'both disk maps reach PVE, so both volumes are allocated');
    unlike($got, qr/qmdump#map:scsi[01]:drive-scsi[01]:[^:\n]/, 'no map line names the source storage');
    is(
        join("\n", grep { m/^scsi/ } split(/\n/, $got)),
        'scsi0: local:100/vm-100-disk-0.raw,size=1G',
        'the disk inventory lines are unchanged'
    );
};

# A map line without a storage field must still be blanked without losing the format field.
case 'restore-config-normalises-map-lines-without-storage' => sub {
    my $p = provider('enhanced');
    $p->{restore_cache} = { 'backup/qemu/100/2026-01-01T00:00:00Z/u' => [{ type => 'qemu' }, {}] };
    my $got = $p->restore_config('backup/qemu/100/2026-01-01T00:00:00Z/u',
        "#qmdump#map:virtio0:drive-virtio0::qcow2:\n");
    is($got, "#qmdump#map:virtio0:drive-virtio0::qcow2:\n", 'an already blank storage field is left as-is');
};

# Containers are the opposite case: PVE reads the rootfs of a restore from the map, including the
# storage it names, so a container archive keeps its map untouched.
case 'restore-config-keeps-container-rootfs-map' => sub {
    my $p = provider('enhanced');
    $p->{restore_cache} = { 'backup/lxc/100/2026-01-01T00:00:00Z/u' => [{ type => 'lxc' }, {}] };
    my $cfg = "hostname: ct\nrootfs: local-lvm:vm-100-disk-0,size=1G\n#qmdump#map:rootfs:rootfs:local-lvm:\n";
    is($p->restore_config('backup/lxc/100/2026-01-01T00:00:00Z/u', $cfg), $cfg,
        'a container archive keeps its rootfs map');
};

# Fleecing is required for VM backups and is configured after installation, never
# during it, so the guard turns a missing configuration into an actionable error
# instead of a wedged install.
sub with_vzdump_conf {
    my ($content, $body) = @_;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $path = "$dir/vzdump.conf";
    if (defined $content) {
        open my $fh, '>', $path or die "$path: $!";
        print {$fh} $content;
        close $fh;
    }
    no warnings 'redefine';
    local $PVE::Storage::Custom::ResticPlugin::Provider::VZDUMP_CONF = $path;
    return $body->();
}

# A fleecing line only counts when it effectively enables a named storage:
# enabled=0, a missing storage, or a missing enabled flag (PVE defaults it to
# 0) all leave VM backups without fleecing, however the line got there.
case 'fleecing-configured-follows-the-effective-settings' => sub {
    my %cases = (
        'no file' => [undef, 0],
        'empty file' => ['', 0],
        'other vzdump keys only' => ["bwlimit: 10240\nscript: /usr/local/bin/hook\n", 0],
        'enabled with storage' => ["fleecing: enabled=1,storage=local-lvm\n", 1],
        'enabled true' => ["fleecing: enabled=true,storage=local-lvm\n", 1],
        'bare enabled flag' => ["fleecing: 1,storage=local-lvm\n", 1],
        'storage before enabled' => ["fleecing: storage=local-lvm,enabled=1\n", 1],
        'indented' => ["\tfleecing: enabled=1,storage=local-lvm\n", 1],
        'spaces around separator' => ["fleecing: enabled = 1, storage = local-lvm\n", 1],
        'after other keys' => ["bwlimit: 10240\nfleecing: enabled=1,storage=local-lvm\n", 1],
        'disabled' => ["fleecing: enabled=0,storage=local-lvm\n", 0],
        'disabled false' => ["fleecing: enabled=false,storage=local-lvm\n", 0],
        'enabled without storage' => ["fleecing: enabled=1\n", 0],
        'enabled with empty storage' => ["fleecing: enabled=1,storage=\n", 0],
        'storage without enabled' => ["bwlimit: 10240\nfleecing: storage=local\n", 0],
        'commented out' => ["#fleecing: enabled=1,storage=local-lvm\n", 0],
        'wrong key' => ["fleecingx: enabled=1,storage=local-lvm\n", 0],
        'last line disabled wins' => ["fleecing: enabled=1,storage=local-lvm\nfleecing: enabled=0,storage=local-lvm\n", 0],
        'last line enabled wins' => ["fleecing: enabled=0,storage=local-lvm\nfleecing: enabled=1,storage=local-lvm\n", 1],
    );
    for my $name (sort keys %cases) {
        my ($content, $want) = @{ $cases{$name} };
        my $got = with_vzdump_conf($content, sub { $P->fleecing_configured() });
        is($got, $want, "fleecing_configured: $name");
    }
};

case 'vm-backup-refuses-without-effective-fleecing' => sub {
    with_vzdump_conf(undef, sub {
        my $ok = eval { $P->require_fleecing(); 1 };
        ok(!$ok, 'a VM backup refuses when fleecing is not configured');
        like($@, qr/fleecing is not effectively configured/, 'the refusal names the problem');
        like($@, qr/pve-restic fleecing list/, 'the refusal shows the discovery command');
        like($@, qr/pve-restic fleecing configure <storage>/, 'the refusal shows the configure command');
        like($@, qr/--fleecing enabled=1,storage=<storage>/, 'the refusal shows the per-job option');
    });
    with_vzdump_conf("fleecing: enabled=0,storage=local-lvm\n", sub {
        ok(!eval { $P->require_fleecing(); 1 }, 'a disabled node default does not satisfy the guard');
    });
    with_vzdump_conf("fleecing: enabled=1,storage=local-lvm\n", sub {
        ok(eval { $P->require_fleecing(); 1 }, 'a VM backup proceeds when fleecing is effectively enabled');
    });
};

# A per-job/CLI fleecing override replaces the node default wholesale (as PVE
# merges vzdump defaults), so a valid job setting satisfies the guard with no
# node default at all, and a disabled job setting overrides an enabled default.
case 'job-fleecing-override-replaces-node-default' => sub {
    with_vzdump_conf(undef, sub {
        is($P->fleecing_configured({ enabled => 1, storage => 'jobstore' }), 1,
            'a parsed job override with a storage is configured');
        is($P->fleecing_configured('enabled=1,storage=jobstore'), 1,
            'a job override string with a storage is configured');
        is($P->fleecing_configured({ enabled => 1 }), 0,
            'a job override without a storage is not configured');
        ok(eval { $P->require_fleecing('enabled=1,storage=jobstore'); 1 },
            'the guard accepts a valid job override with no node default');
        ok(!eval { $P->require_fleecing('enabled=0,storage=jobstore'); 1 },
            'the guard refuses a disabled job override');
    });
    with_vzdump_conf("fleecing: enabled=1,storage=local-lvm\n", sub {
        is($P->fleecing_configured({ enabled => 0, storage => 'local-lvm' }), 0,
            'a disabled job override replaces an enabled node default');
    });
};

# backup_init sees no job options from current PVE, so with no node default it
# must warn (naming the fix) rather than reject a backup whose job may enable
# fleecing itself; Proxmox refuses later, before streaming, if it does not. A
# supplied override is enforced strictly.
case 'backup-init-warns-about-node-default-but-honours-job-override' => sub {
    no warnings qw(once redefine);
    local $INC{'PVE/QemuConfig.pm'} = 1;
    local *PVE::INotify::nodename = sub { 'node' };
    local *PVE::QemuConfig::load_config = sub {
        return { name => 'guest', smbios1 => 'uuid=11111111-1111-4111-8111-111111111111' };
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::local_session = sub { { mount => '/' } };
    with_vzdump_conf(undef, sub {
        my @logs;
        my $p = $P->new(undef, { 'restic-repo' => '/srv/restic' }, 'test',
            sub { push @logs, $_[1] });
        ok(eval { $p->backup_init(100, 'qemu', 1); 1 },
            'backup_init does not reject a VM that may carry a job fleecing override');
        like(join(' ', @logs), qr/not effectively configured/,
            'the warning names the missing effective fleecing');
        like(join(' ', @logs), qr/pve-restic fleecing configure <storage>/,
            'the warning shows the configure command');
        like(join(' ', @logs), qr/--fleecing enabled=1,storage=<storage>/,
            'the warning shows the per-job option');

        @logs = ();
        $p = $P->new(undef, { 'restic-repo' => '/srv/restic' }, 'test',
            sub { push @logs, $_[1] });
        ok(eval { $p->backup_init(100, 'qemu', 1, { fleecing => 'enabled=1,storage=jobstore' }); 1 },
            'backup_init accepts a supplied effective job override');
        unlike(join(' ', @logs), qr/not effectively configured/,
            'no warning when the job override enables fleecing');

        $p = $P->new(undef, { 'restic-repo' => '/srv/restic' }, 'test', sub {});
        ok(!eval { $p->backup_init(100, 'qemu', 1, { fleecing => 'enabled=0,storage=jobstore' }); 1 },
            'backup_init refuses a supplied disabled job override');
    });
};
