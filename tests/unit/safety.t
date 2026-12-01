#!/usr/bin/perl
# Unit tests for the fail-closed checks: local mount guard and restore manifest validation.
use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../support";
use ProxTest;
use JSON;

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my %mounted;
my $manifest;
{
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::mountpoints = sub { return {%mounted} };
    *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args, %opts) = @_;
        my $out = $args->[-1] eq '/manifest.json' ? encode_json($manifest) : "rootfs: local:vol\n";
        $opts{outfunc}->($out) if $opts{outfunc};
        return (0, $out, '');
    };
}

sub guard_ok {
    my ($repo, $mp) = @_;
    return eval { $R->can('check_mount_guard')->({ 'restic-repo' => $repo, is_mountpoint => $mp }, 's'); 1 };
}

case 'mount-guard' => sub {
    %mounted = ('/mnt/usb' => 1, '/' => 1);
    ok(guard_ok('/mnt/usb/repo', '/mnt/usb'), 'repo below mounted mount point');
    ok(guard_ok('/mnt/usb/repo', '/mnt/usb/'), 'trailing slash on mount point');
    ok(!guard_ok('/mnt/usb2/repo', '/mnt/usb'), 'sibling prefix is not below the mount point');
    ok(!guard_ok('/srv/repo', '/'), 'root as mount point refused');
    ok(!guard_ok('/srv/repo', 'no'), 'local repo without mount guard refused');
    %mounted = ('/' => 1);
    ok(!guard_ok('/mnt/usb/repo', '/mnt/usb'), 'mount point not mounted');
    ok(eval { $R->can('check_mount_guard')->({ 'restic-repo' => 'rest:http://h:8000/r' }, 's'); 1 },
        'REST repository needs no mount guard');
};

case 'mount-guard-pins-filesystem' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/repo" or die $!;
    open(my $password, '>', "$dir/password") or die $!;
    close($password);
    open(my $mount, '<', $dir) or die $!;
    my $fd = fileno($mount);
    open(my $info, '<', "/proc/self/fdinfo/$fd") or die $!;
    my ($id) = map { /^mnt_id:\s+(\d+)$/ ? $1 : () } <$info>;
    close($info);
    %mounted = ($dir => $id);
    my $scfg = { 'restic-repo' => "$dir/repo", is_mountpoint => $dir };
    my ($env, $anchor) = $R->can('restic_env')->($scfg, 'test', { file => "$dir/password" });
    is($env->{RESTIC_REPOSITORY}, "/proc/$$/fd/" . fileno($anchor) . "/repo", 'backend uses the pinned mount path');
    ok(-d $env->{RESTIC_REPOSITORY}, 'anchored path opens the original repository directory');
    symlink("$dir/repo", "$dir/link") or die $!;
    $scfg->{'restic-repo'} = "$dir/link";
    ok(!eval { $R->can('restic_env')->($scfg, 'test', { file => "$dir/password" }); 1 },
        'symlink cannot redirect the anchored path');
    $scfg->{'restic-repo'} = "$dir/repo";
    $mounted{$dir}++;
    ok(!eval { $R->can('restic_env')->($scfg, 'test', { file => "$dir/password" }); 1 },
        'different mounted filesystem detected when opening the anchor');
};

my $UUID = '11111111-1111-4111-8111-111111111111';
sub point {
    return { uuid => $UUID, type => 'lxc', vmid => 100, ns => 'h1', guest => 'g1', ctime => 1700000000,
        node => 'n1', commit => { id => 'a' x 64 },
        components => {
            config => { id => 'b' x 64, paths => ['/pct.conf'], summary => { total_bytes_processed => 10 } },
            rootfs => { id => 'c' x 64, paths => ['/rootfs.tar'], summary => { total_bytes_processed => 512 } },
        } };
}
sub good_manifest {
    return { application => 'pve-restic', schema => 1, backup_uuid => $UUID, type => 'lxc', vmid => 100,
        namespace => 'h1', guest_id => 'g1', backup_time => 1700000000, source_node => 'n1',
        components => [
            { name => 'config', role => 'config', snapshot_id => 'b' x 64, file => '/pct.conf', size => 10 },
            { name => 'rootfs', role => 'rootfs', snapshot_id => 'c' x 64, file => '/rootfs.tar', size => 512,
                format => 'tar', 'id-perspective' => 'container' },
        ] };
}
sub manifest_err {
    $manifest = shift;
    my (undef, $error) = $R->can('validate_point')->({}, 's', point());
    return $error // '';
}

case 'manifest-validation' => sub {
    is(manifest_err(good_manifest()), '', 'valid manifest accepted');
    my $m = good_manifest(); $m->{components}[0]{file} = '/../../etc/shadow';
    like(manifest_err($m), qr/invalid role or path/, 'path traversal in component file rejected');
    $m = good_manifest(); $m->{components}[0]{size} = 11;
    like(manifest_err($m), qr/invalid size/, 'size mismatch rejected');
    $m = good_manifest(); $m->{components} = [];
    like(manifest_err($m), qr/missing from manifest/, 'component missing from manifest rejected');
    $m = good_manifest(); push @{ $m->{components} }, { name => 'disk-x', file => '/x.raw' };
    like(manifest_err($m), qr/unexpected manifest component/, 'component unknown to repository rejected');
    $m = good_manifest(); $m->{components}[0]{snapshot_id} = 'c' x 64;
    like(manifest_err($m), qr/invalid snapshot reference/, 'physical ID belonging to another component rejected');
    $m = good_manifest(); $m->{guest_id} = 'g2';
    like(manifest_err($m), qr/does not match/, 'foreign guest rejected');
};

case 'dump-file-size-limit' => sub {
    no warnings 'redefine';
    my $content = 'a' x (1024 * 1024 - 1);
    my $snapshot = { id => 'a' x 64, summary => { total_bytes_processed => 1024 * 1024 } };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my %opts = @_[3 .. $#_];
        $opts{outfunc}->($content);
        return (0, '', '');
    };
    is(length($R->can('dump_file')->({}, 's', $snapshot, '/config')), 1024 * 1024,
        'configuration at the limit is accepted');
    $content .= 'aa';
    $snapshot->{summary}->{total_bytes_processed} = 1024 * 1024;
    ok(!eval { $R->can('dump_file')->({}, 's', $snapshot, '/config'); 1 }, 'oversized configuration rejected');
    like($@, qr/too large/, 'size failure is reported');
};

case 'extra-tags' => sub {
    is_deeply($R->can('extra_tags')->({ 'restic-extra-tags' => 'a; b c;;' }), ['a', 'b', 'c'], 'split on ; and space');
    ok(!eval { $R->can('check_value')->('extra tag', 'env:prod'); 1 }, 'tag with colon rejected');
};
