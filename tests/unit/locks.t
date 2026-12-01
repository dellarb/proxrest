#!/usr/bin/perl
# Unit tests for repository lock classification (never removes anything):
#   tests/run.sh locks
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my $dead  = sub { 0 };
my $alive = sub { 1 };

case 'lock-other-host-is-remote' => sub {
    is($R->can('classify_lock')->({ hostname => 'other', pid => 1 }, 'pve-dev', $dead), 'remote',
        'holder on another host is reported, not judged');
};

case 'lock-same-host-dead-pid-is-stale' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev', pid => 4242 }, 'pve-dev', $dead), 'stale',
        'same host, pid not running: stale');
};

case 'lock-same-host-live-pid-is-active' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev', pid => 4242 }, 'pve-dev', $alive), 'active',
        'same host, pid running: active, never removed');
};

case 'lock-without-pid-is-unknown' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev' }, 'pve-dev', $dead), 'unknown',
        'missing pid: unknown, reported only');
};

case 'lock-bad-pid-is-unknown' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev', pid => '1; rm -rf /' }, 'pve-dev', $dead), 'unknown',
        'non-numeric pid is never passed to kill');
};

case 'automatic-unlock-requires-private-local-stale-locks' => sub {
    no warnings 'redefine';
    my @holders = ({ id => '0' x 64, state => 'stale' });
    my @commands;
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub { @holders };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        push @commands, $_[2];
        return (0, '', '');
    };
    my $clear = $R->can('clear_stale_locks');
    for my $cfg (
        { 'restic-repo' => 'rest:https://example.invalid/backup' },
        { 'restic-repo' => '/mnt/backup', shared => 1 },
        { 'restic-repo' => '/mnt/backup', 'restic-append-only' => 1 },
    ) {
        is($clear->($cfg, 'test', sub {}), 0, 'operator retains control of unlock');
    }
    push @holders, { id => '1' x 64, state => 'remote' };
    is($clear->({ 'restic-repo' => '/mnt/backup' }, 'test', sub {}), 0, 'mixed local and remote locks stay in place');
    is_deeply(\@commands, [], 'no unlock attempted');
    pop @holders;
    # a successful native unlock really removes the lock
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        push @commands, $_[2];
        @holders = ();
        return (0, '', '');
    };
    my @log;
    is($clear->({ 'restic-repo' => '/mnt/backup' }, 'test', sub { push @log, "@_" }), 1, 'all holders are known stale and local');
    is_deeply(\@commands, [['unlock']], 'uses native stale-only unlock');
    like($log[-1], qr/removed 1 stale repository lock\(s\).*verified absent/, 'success is logged after verification');
};

case 'unlock-exit-zero-without-removal-is-not-success' => sub {
    no warnings 'redefine';
    my @holders = ({ id => '2' x 64, state => 'stale' });
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub { @holders };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub { return (0, '', '') }; # lock stays
    my @log;
    is($R->can('clear_stale_locks')->({ 'restic-repo' => '/mnt/backup' }, 'test', sub { push @log, "@_" }), 0,
        'lock still listed after unlock exit 0');
    ok(!(grep { /^warn removed|verified absent/ } @log), 'no success message');
    like($log[-1], qr/^err restic unlock exited 0 but 1 of 1 stale lock\(s\) remain/, 'failure is logged');
};

case 'unlock-verification-failure-is-not-success' => sub {
    no warnings 'redefine';
    my $calls = 0;
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub {
        die "listing failed\n" if $calls++;
        return ({ id => '3' x 64, state => 'stale' });
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub { return (0, '', '') };
    my @log;
    is($R->can('clear_stale_locks')->({ 'restic-repo' => '/mnt/backup' }, 'test', sub { push @log, "@_" }), 0,
        'unverifiable removal is not success');
    like($log[-1], qr/^err restic unlock exited 0 but removal could not be verified/, 'failure is logged');
};

case 'failed-unlock-is-reported' => sub {
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub { ({ id => '4' x 64, state => 'stale' }) };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub { return (1, '', "unlock failed\n") };
    my @log;
    is($R->can('clear_stale_locks')->({ 'restic-repo' => '/mnt/backup' }, 'test', sub { push @log, "@_" }), 0,
        'failed unlock returns 0');
    like($log[-1], qr/^err stale repository lock\(s\) not removed/, 'failure is logged');
};
