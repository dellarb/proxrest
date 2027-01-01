#!/usr/bin/perl
# Unit tests for recovery-point grouping/validation. Run on a PVE host:
#   tests/run.sh   (cases are declared as case 'name' => sub {...}; names must be literal)
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;
use JSON;

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my $U1 = '11111111-1111-4111-8111-111111111111';
my $U2 = '22222222-2222-4222-8222-222222222222';
my $n = 0;
sub snap {
    my ($uuid, $component, %over) = @_;
    my %t = (ns => 'h1', type => 'qemu', vmid => 100, guest => 'g1', %over);
    my @tags = ('proxrest', 'schema:' . ($over{schema} // 1), map { "$_:$t{$_}" } grep { $_ ne 'schema' && $_ ne 'extra' } sort keys %t);
    push @tags, "backup:$uuid", "component:$component";
    push @tags, @{ $over{extra} } if $over{extra};
    @tags = grep { !/^(time|parts):/ || $component eq 'commit' } @tags;
    return { id => sprintf('%064x', ++$n), time => "2026-01-01T00:00:0${n}Z", hostname => 'n1',
        tags => \@tags, summary => { total_bytes_processed => 10 } };
}
sub commit { my ($uuid, $parts, %o) = @_; snap($uuid, 'commit', %o, extra => ["time:1700000000", "parts:$parts", @{ $o{extra} // [] }]) }

my $gp = $R->can('group_points');

case 'complete-point' => sub {
    my ($p) = $gp->([snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config')]);
    is(scalar(@$p), 1, 'complete point listed');
    is($p->[0]{volname}, "backup/qemu/100/2023-11-14T22:13:20Z/$U1", 'volname reconstructed from repository alone');
    is($p->[0]{size}, 20, 'size = sum of components');
};

case 'uncommitted-not-listed' => sub {
    my ($p, $rej, $inc) = $gp->([snap($U1, 'disk-a'), snap($U1, 'config')]);
    is(scalar(@$p), 0, 'uncommitted not listed');
    is(scalar(@$inc), 1, 'uncommitted reported as incomplete');
};

case 'missing-component' => sub {
    my ($p, $rej) = $gp->([snap($U1, 'disk-a'), commit($U1, 'disk-a+config')]);
    is(scalar(@$p), 0, 'missing component rejected');
    like($rej->[0]{reason}, qr/missing component 'config'/, 'reason');
};

case 'duplicate-component' => sub {
    my ($p, $rej) = $gp->([snap($U1, 'disk-a'), snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config')]);
    like($rej->[0]{reason}, qr/ambiguous/, 'duplicate component rejected');
};

case 'duplicate-commit' => sub {
    my ($p, $rej) = $gp->([snap($U1, 'config'), commit($U1, 'config'), commit($U1, 'config')]);
    like($rej->[0]{reason}, qr/duplicate commit/, 'duplicate commit rejected');
};

case 'foreign-component' => sub {
    # other guest lineage with same backup uuid
    my ($p, $rej) = $gp->([snap($U1, 'config', guest => 'g2'), commit($U1, 'config')]);
    like($rej->[0]{reason}, qr/foreign 'guest'/, 'foreign component rejected');
};

case 'unknown-schema' => sub {
    my ($p, $rej) = $gp->([snap($U1, 'config'), commit($U1, 'config', schema => 2)]);
    like($rej->[0]{reason}, qr/unsupported schema/, 'unknown schema rejected');
};

case 'malformed-part' => sub {
    # path-ish component names
    my ($p, $rej) = $gp->([snap($U1, 'config'), commit($U1, '../etc')]);
    like($rej->[0]{reason}, qr/malformed part/, 'malformed part rejected');
};

case 'malformed-vmid' => sub {
    my ($p, $rej) = $gp->([snap($U1, 'config', vmid => '1;rm'), commit($U1, 'config', vmid => '1;rm')]);
    is(scalar(@$p), 0, 'malformed vmid rejected');
};

case 'unrelated-ignored' => sub {
    my ($p, $rej, $inc) = $gp->([{ id => 'f' x 64, tags => ['other-app'], time => 'x' }]);
    is(scalar(@$p) + scalar(@$rej) + scalar(@$inc), 0, 'unrelated snapshots ignored');
};

case 'colliding-vmid-time' => sub {
    # same vmid/timestamp, different uuid -> distinct volnames
    my ($p) = $gp->([snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config'),
        snap($U2, 'disk-a', ns => 'h2'), snap($U2, 'config', ns => 'h2'), commit($U2, 'disk-a+config', ns => 'h2')]);
    is(scalar(@$p), 2, 'same vmid/time from two namespaces both listed');
    isnt($p->[0]{volname}, $p->[1]{volname}, 'volnames unique despite vmid/time collision');
};

case 'uuid-filter-is-an-intersection' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        is_deeply($args, ['snapshots', '--json', '--no-lock', '--tag', "proxrest,backup:$U1",
                '--tag', "proxrest,notes-for:$U1", '--tag', "proxrest,metadata-for:$U1"],
            'each filter requires the provider tag and the requested UUID');
        return encode_json([snap($U1, 'config')]);
    };
    my $s = $R->can('list_snapshots')->({}, 'test', $U1);
    is(scalar(@$s), 1, 'only the requested group is returned');
    ok(!eval { $R->can('list_snapshots')->({}, 'test', "$U1,proxrest"); 1 }, 'reject tag injection');
};

case 'mutations-refuse-an-incomplete-snapshot-listing' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, undef, %opts) = @_;
        $opts{errfunc}->('Ignoring "snapshot-id": failed to load snapshot: invalid data returned');
        return '[]';
    };
    local $PVE::Storage::Custom::ResticPlugin::Restic::BACKUP_LOCK_DEADLINE = 1;
    ok(!eval { $R->can('list_snapshots')->({}, 'test', $U1); 1 }, 'successful Restic exit can still be unsafe');
    like($@, qr/incomplete restic snapshot listing/, 'the operator can distinguish an incomplete listing');
};

# Without its commit a complete point looks like an orphan, so orphan cleanup must ask for a complete listing.
case 'incomplete-snapshot-listing-warns-or-is-refused-on-request' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, undef, %opts) = @_;
        $opts{errfunc}->('Ignoring "snapshot-id": failed to load snapshot: invalid data returned');
        return '[]';
    };
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    is_deeply($R->can('list_snapshots')->({}, 'test'), [], 'browsing still works');
    like("@warned", qr/backups may be missing/, 'but says the listing is incomplete');
    ok(!eval { $R->can('list_snapshots')->({}, 'test', undef, 1); 1 }, 'a complete listing can be required');
    like($@, qr/incomplete restic snapshot listing/, 'and the refusal is explained');
};

case 'rest-endpoint-parsing' => sub {
    my $endpoint = sub { return join('|', $R->can('rest_endpoint')->({ 'restic-repo' => $_[0] })) };
    is($endpoint->('rest:http://backup/r'), 'http|backup|80', 'HTTP default port');
    is($endpoint->('rest:https://backup:8443/r'), 'https|backup|8443', 'explicit port');
    is($endpoint->('rest:http://[fd00::1]:8000/r'), 'http|fd00::1|8000', 'IPv6 literal with a port');
    is($endpoint->('rest:https://[fd00::1]/r'), 'https|fd00::1|443', 'IPv6 literal without a port');
    is($endpoint->('/mnt/repo'), '', 'a local path has no endpoint');
};

case 'certificate-check-matches-addresses-as-addresses' => sub {
    no warnings 'redefine';
    my @cmd;
    local *PVE::Tools::run_command = sub {
        my ($cmd, %opts) = @_;
        @cmd = @$cmd;
        $opts{outfunc}->($_) for '-----BEGIN CERTIFICATE-----', 'x', '-----END CERTIFICATE-----', 'Verification: OK';
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::certificate_fingerprint = sub { 'fp' };
    my $args = sub { $R->can('fetch_server_cert')->(@_); return "@cmd" };
    like($args->('backup.lan', 443), qr/-connect backup\.lan:443 -servername backup\.lan -verify_hostname backup\.lan/, 'name');
    like($args->('10.0.0.1', 443), qr/-connect 10\.0\.0\.1:443 -verify_ip 10\.0\.0\.1/, 'IPv4 address');
    like($args->('fd00::1', 443), qr/-connect \[fd00::1\]:443 -verify_ip fd00::1/, 'IPv6 address');
};

case 'notes-revisions-stay-outside-backup-inventory' => sub {
    my @notes = map {
        my ($revision, $edit) = @$_;
        { id => sprintf('%064x', ++$n), time => '2026-01-01T00:00:00Z', tags => [
            'proxrest', "notes-for:$U1", "notes-revision:$revision", "notes-edit:$edit",
        ] }
    } ([2, $U2], [1, $U2], [2, $U1]);
    my ($points, $rejected) = $gp->([
        @notes, snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config'),
    ]);
    is(scalar(@$rejected), 0, 'notes do not invalidate the commit inventory');
    is($points->[0]->{note_snapshot}->{id}, $notes[0]->{id}, 'latest revision wins with a stable tie break');
    my $read = $R->can('read_notes');
    my $reader = sub {
        my ($snap, $path) = @_;
        is($path, '/notes.json', 'text is read from the encrypted snapshot payload');
        return (encode_json({ backup_uuid => $U1, notes => '' }), undef);
    };
    is($read->({}, 'test', $points->[0], $reader), '', 'an explicit clear stays empty');
    my (undef, undef, $orphans) = $gp->(\@notes);
    is(scalar(@{ $orphans->[0]->{snapshots} }), 3, 'notes left after deletion are eligible for orphan cleanup');
};

case 'metadata-edits-carry-forward-other-fields' => sub {
    no warnings 'redefine';
    my $text = "line one\nline two \x{2603}";
    my $point = { uuid => $U1, note_snapshot => {} };
    my $previous = encode_json({ backup_uuid => $U1, notes => $text });
    local *PVE::Storage::Custom::ResticPlugin::Restic::catalogue_file = sub { return ($previous, undef) };
    my @writes;
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args, %opts) = @_;
        unlike(join(' ', @$args), qr/line one/, 'note text is absent from argv');
        push @writes, $args->[-1];
        $previous = $opts{input};
    };
    my $write = $R->can('write_metadata');
    my $scfg = { 'restic-append-only' => 1 };
    $write->($scfg, 'test', $point, 'protected', 1);
    is_deeply(decode_json($previous), { schema => 1, backup_uuid => $U1, revision => 1, protected => 1, notes => $text },
        'first protection edit carries forward the legacy notes');
    $point->{metadata_snapshot} = {};
    $point->{metadata_revision} = 1;
    $write->($scfg, 'test', $point, 'notes', '');
    is_deeply(decode_json($previous), { schema => 1, backup_uuid => $U1, revision => 2, protected => 1, notes => '' },
        'clearing notes preserves protection');
    is_deeply(\@writes, [map { "proxrest,metadata-for:$U1,metadata-revision:$_" } (1, 2)],
        'writes append consecutive metadata revisions');
};

case 'metadata-head-is-current-or-fails-closed' => sub {
    my @metadata = map {
        { id => sprintf('%064x', ++$n), time => '2026-01-01T00:00:00Z',
            tags => ['proxrest', "metadata-for:$U1", "metadata-revision:$_"] }
    } (1, 2, 2);
    my @backup = (snap($U1, 'disk-a'), snap($U1, 'config'), commit($U1, 'disk-a+config'));
    my ($points) = $gp->([$metadata[1], @backup, $metadata[0]]);
    is($points->[0]{metadata_snapshot}{id}, $metadata[1]{id}, 'highest revision wins regardless of listing order');
    my $read = $R->can('read_metadata');
    my $reader = sub {
        is($_[1], '/metadata.json', 'reads the metadata object');
        return (encode_json({ schema => 2, backup_uuid => $U1, revision => 2, protected => 0, notes => '' }), undef);
    };
    ok(!eval { $read->({}, 'test', $points->[0], $reader); 1 }, 'unsupported metadata cannot be read as unprotected');
    ($points) = $gp->([@backup, @metadata]);
    ok(!eval { $read->({}, 'test', $points->[0]); 1 }, 'conflicting latest records cannot be read as unprotected');
    my (undef, undef, $orphans) = $gp->(\@metadata);
    is(scalar(@{ $orphans->[0]{snapshots} }), 3, 'all metadata revisions become orphans when the commit is gone');
};

case 'mandatory-guest-components' => sub {
    my (undef, $rejected) = $gp->([
        snap($U1, 'disk-a'), commit($U1, 'disk-a'),
        snap($U2, 'config', type => 'lxc'), commit($U2, 'config', type => 'lxc'),
    ]);
    is_deeply([map { $_->{reason} } @$rejected],
        ['missing mandatory config component', 'missing mandatory guest payload'],
        'QEMU requires config and LXC requires its payload');
    (undef, $rejected) = $gp->([snap($U1, 'config'), commit($U1, 'config')]);
    like($rejected->[0]{reason}, qr/missing mandatory guest payload/, 'QEMU requires at least one disk');
};

case 'inconsistent-component-metadata' => sub {
    my @parts = (snap($U1, 'disk-a'), snap($U1, 'config'));
    my (undef, $rejected) = $gp->([@parts, commit($U1, 'disk-a+config+config')]);
    like($rejected->[0]{reason}, qr/duplicate part/, 'commit inventory cannot repeat a component');
    (undef, $rejected) = $gp->([@parts, snap($U1, 'firewall'), commit($U1, 'disk-a+config')]);
    like($rejected->[0]{reason}, qr/undeclared/, 'unlisted member cannot be ignored');
    (undef, $rejected) = $gp->([$parts[0], snap($U1, 'config', schema => 9), commit($U1, 'disk-a+config')]);
    like($rejected->[0]{reason}, qr/foreign 'schema'/, 'component schema must match');
    $parts[1]{hostname} = 'other';
    (undef, $rejected) = $gp->([@parts, commit($U1, 'disk-a+config')]);
    like($rejected->[0]{reason}, qr/foreign hostname/, 'component provenance must match');
};

case 'catalogue-validates-manifest-and-config' => sub {
    local $/;
    open my $sample, '<', "$FindBin::Bin/../fixtures/sample-manifest-qemu.json" or die $!;
    my $m = decode_json(<$sample>);
    my @components = @{ $m->{components} };
    my %identity = (ns => $m->{namespace}, guest => $m->{guest_id}, name => $m->{name}, vmid => $m->{vmid});
    my @snaps = map {
        my $s = snap($m->{backup_uuid}, $_->{name}, %identity);
        $s->{paths} = [$_->{file}];
        $s->{summary}{total_bytes_processed} = $_->{size};
        $s;
    } @components;
    my $commit = snap($m->{backup_uuid}, 'commit', %identity,
        time => $m->{backup_time}, parts => join('+', map { $_->{name} } @components));
    $_->{hostname} = $m->{source_node} for @snaps, $commit;
    # Fixture manifest IDs are deliberately different from the copied snapshot IDs.
    my $config = "#qmdump#map:scsi0:drive-scsi0:local-lvm:raw:\n#qmdump#map:scsi1:drive-scsi1:local-lvm:raw:\n";
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args, %opts) = @_;
        return encode_json([@snaps, $commit]) if $args->[0] eq 'snapshots';
        my $out = $args->[-1] eq '/manifest.json' ? encode_json($m) : $config;
        $opts{outfunc}->($out) if $opts{outfunc};
        return (0, $out, '');
    };
    my $catalogue = $R->can('recovery_points');
    my ($points, $rejected) = $catalogue->({}, 'test');
    is(scalar(@$points), 1, 'copied recovery point still discoverable');
    my ($hidden) = $catalogue->({}, 'test', namespace => 'other-host');
    is(scalar(@$hidden), 0, 'optional browse filter hides other namespaces');
    is($points->[0]{manifest}{components}[0]{snapshot_id}, $snaps[0]{id}, 'restore uses current snapshot ID');
    $m->{guest_id_source} = 'pve-uid';
    ($points, $rejected) = $catalogue->({}, 'test');
    like($rejected->[0]{reason}, qr/native UID/, 'native UID must be in the archived config');
    $config = "meta: uid=$m->{guest_id},rtime=123\n" . $config;
    ($points, $rejected) = $catalogue->({}, 'test');
    is(scalar(@$points), 1, 'matching native UID is accepted');
    $m->{vmid}++;
    ($points, $rejected) = $catalogue->({}, 'test');
    is(scalar(@$points), 0, 'manifest identity mismatch hidden from discovery');
    like($rejected->[0]{reason}, qr/manifest 'vmid'/, 'reason identifies VMID mismatch');
    $m->{vmid}--;
    $config =~ s/^#qmdump#map:scsi1:.*\n//m;
    ($points, $rejected) = $catalogue->({}, 'test');
    is(scalar(@$points), 0, 'config and disk manifest must agree');
    like($rejected->[0]{reason}, qr/inventories differ/, 'reason identifies disk mismatch');
    $m->{components}[0]{file} = '/other.raw';
    ($points, $rejected) = $catalogue->({}, 'test');
    like($rejected->[0]{reason}, qr/invalid role or path/, 'incorrect component filename rejected');
};

case 'archive-name-parsing' => sub {
    my $a = $R->can('parse_archive_name')->("backup/lxc/101/2026-01-01T00:00:00Z/$U2");
    is_deeply([$a->{type}, $a->{vmid}, $a->{uuid}], ['lxc', 101, $U2], 'parse archive name');
    for my $bad ("qemu/100/x/$U1", "qemu/12/2026-01-01T00:00:00Z/$U1", "qemu/100/2026-01-01T00:00:00Z/../../x",
                 "vm/100/2026-01-01T00:00:00Z/$U1") {
        ok(!eval { $R->can('parse_archive_name')->($bad); 1 }, "reject archive name '$bad'");
    }
};

case 'tag-value-validation' => sub {
    # no separators / injection
    ok($R->can('safe_value')->('pve-dev'), 'plain namespace ok');
    ok(!$R->can('safe_value')->($_), "reject tag value '$_'") for ('a,b', 'a b', '', 'x:y', "a\nb", '-lead');
};

case 'repo-location' => sub {
    # no embedded credentials, local must be absolute
    ok(!eval { $R->can('repo_location')->({ 'restic-repo' => 'rest:http://u:p@h:8000/r' }); 1 }, 'reject credentials in URL');
    ok(!eval { $R->can('repo_location')->({ 'restic-repo' => 'relative/path' }); 1 }, 'reject relative path');
    ok(eval { $R->can('repo_location')->({ 'restic-repo' => 'rest:https://h:8000/r' }); 1 }, 'accept https REST');
};

case 'redaction' => sub {
    unlike($R->can('redact')->('rest:http://user:secret@host/repo'), qr/secret/, 'redact URL credentials');
};

case 'orphan-age-selection' => sub {
    my $a = snap($U1, 'disk-a');
    $a->{time} = '2026-01-01T00:00:00.123456789Z';
    my $b = snap($U2, 'disk-a');
    $b->{time} = '2026-01-02T11:00:00+02:00';  # 09:00Z
    my $snaps = [$a, $b];
    my (undef, undef, $inc) = $gp->($snaps);
    my $now = $R->can('snapshot_epoch')->('2026-01-02T10:00:00Z');
    my ($old, $young) = $R->can('select_orphans')->($inc, $snaps, $now, 86400);
    is(scalar(@$old), 1, 'only the day-old group is eligible');
    is($old->[0]{uuid}, $U1, 'old group chosen');
    is($young->[0]{uuid}, $U2, 'offset time converted; recent group kept');
    my ($o2) = $R->can('select_orphans')->([{ uuid => $U1, snapshots => ['x'] }], [{ id => 'x', time => 'junk' }], $now, 1);
    is(scalar(@$o2), 0, 'unparsable time is never eligible');
};

case 'fingerprint-normalisation' => sub {
    my $n = $R->can('normalize_fingerprint');
    my $hex = join('', map { sprintf '%02x', $_ } 0 .. 31);
    my $want = join(':', map { sprintf '%02X', $_ } 0 .. 31);
    is($n->($hex), $want, 'plain hex normalised');
    is($n->("sha256:$want"), $want, 'prefixed colon form accepted');
    is($n->(lc($want)), $want, 'case-insensitive');
    ok(!defined($n->('abcd')), 'short value rejected');
    ok(!defined($n->(substr($hex, 0, 63) . 'g')), 'non-hex rejected');
};
