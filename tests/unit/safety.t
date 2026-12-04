#!/usr/bin/perl
# Unit tests for the fail-closed checks: local mount guard and restore manifest validation.
use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../support";
use ProxTest;
use JSON;
use Digest::SHA qw(sha256_hex);

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my $manifest;
my $run = $R->can('run');
{
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args, %opts) = @_;
        my $out = $args->[-1] eq '/manifest.json' ? encode_json($manifest) : "rootfs: local:vol\n";
        $opts{outfunc}->($out) if $opts{outfunc};
        return (0, $out, '');
    };
}

sub write_file {
    my ($path, $data) = @_;
    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $data;
    close $fh or die "$path: $!";
}

case 'mount-guard' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/repo" or die $!;
    write_file("$dir/repo/config", 'config bytes');
    my $scfg = { 'restic-repo' => "$dir/repo" };
    my $session = $R->can('local_session')->($scfg, 's', setup => 1);
    ok(!eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'no runtime enrollment');
    $scfg->{is_mountpoint} = "$session->{mount}/";
    ok(eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'legacy explicit mount with trailing slash');
    $scfg->{is_mountpoint} = "$dir/replaced";
    ok(!eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'missing expected mount refused');
    delete $scfg->{is_mountpoint};
    $scfg->{'restic-local-binding'} = encode_json([$session->{mount}, 'a' x 64, sha256_hex('config bytes')]);
    ok(eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'remembered mount and matching config');
    write_file("$dir/repo/config", 'replacement bytes');
    ok(!eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'different config on the same mount refused');
    like($@, qr/does not match/, 'reports identity mismatch');
    unlink "$dir/repo/config" or die $!;
    ok(!eval { $R->can('check_mount_guard')->($scfg, 's'); 1 }, 'missing config refused');
    ok(eval { $R->can('check_mount_guard')->({ 'restic-repo' => 'rest:http://h:8000/r' }, 's'); 1 },
        'REST repository needs no mount guard');
};

case 'mount-guard-pins-repository-directory' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/repo" or die $!;
    write_file("$dir/repo/config", 'original');
    write_file("$dir/password", 'unused');
    my $scfg = { 'restic-repo' => "$dir/repo" };
    my $initial = $R->can('local_session')->($scfg, 's', setup => 1);
    $scfg->{is_mountpoint} = $initial->{mount};
    my ($env, $session) = $R->can('restic_env')->($scfg, 's', { file => "$dir/password" });
    is($env->{RESTIC_REPOSITORY}, "/proc/$$/fd/" . fileno($session->{anchor}), 'Restic opens the repository handle directly');
    rename "$dir/repo", "$dir/original" or die $!;
    mkdir "$dir/repo" or die $!;
    write_file("$dir/repo/config", 'different');
    is($R->can('config_fingerprint')->($session), sha256_hex('original'), 'directory replacement does not redirect the handle');
    ok(!eval { $R->can('recheck_local_session')->($session, 'during test'); 1 }, 'same-filesystem directory replacement detected');
    symlink("$dir/repo", "$dir/link") or die $!;
    $scfg->{'restic-repo'} = "$dir/link";
    ok(!eval { $R->can('restic_env')->($scfg, 's', { file => "$dir/password" }); 1 }, 'symbolic link refused');
};

case 'setup-refuses-replacement-between-probe-and-init' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/repo" or die $!;
    my $scfg = { 'restic-repo' => "$dir/repo" };
    my @commands;
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = $run;
    local *PVE::Storage::Custom::ResticPlugin::Restic::run_command = sub {
        my ($args) = @_;
        push @commands, $args->[1];
        rename "$dir/repo", "$dir/original" or die $!;
        mkdir "$dir/repo" or die $!;
        die "exit code 10\n";
    };
    ok(!eval { $R->can('setup_repository')->($scfg, 's', 'password'); 1 }, 'setup aborted after destination changed');
    like($@, qr/repository mount changed/, 'mount error survives setup');
    is(join(' ', @commands), 'cat', 'no init attempted');
    ok(!-e "$dir/repo/config" && !-e "$dir/original/config", 'neither directory was initialized');
};

case 'completed-restic-command-fails-after-repository-path-changes' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/repo" or die $!;
    write_file("$dir/repo/config", 'repository config');
    write_file("$dir/password", 'password');
    my $scfg = { 'restic-repo' => "$dir/repo" };
    my $initial = $R->can('local_session')->($scfg, 's', setup => 1);
    $scfg->{'restic-local-binding'} = encode_json([
        $initial->{mount}, 'a' x 64, sha256_hex('repository config'),
    ]);
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::run_command = sub {
        rename "$dir/repo", "$dir/original" or die $!;
        mkdir "$dir/repo" or die $!;
        write_file("$dir/repo/config", 'repository config');
        write_file("$ENV{RESTIC_REPOSITORY}/manifest", 'commit');
        return 0;
    };
    ok(!eval {
        $run->($scfg, 's', ['backup', '--stdin-filename', 'manifest.json'],
            credentials => { file => "$dir/password" }, noerr => 1);
        1;
    }, 'a successful Restic exit cannot turn a repository change into a successful backup');
    like($@, qr/repository mount changed while running restic/, 'reported the in-flight change');
    ok(-f "$dir/original/manifest" && !-e "$dir/repo/manifest", 'the commit could only land in the pinned repository');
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
