#!/usr/bin/perl
# Unit tests for repository lock classification (never removes anything):
#   tests/run.sh locks
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;
use Time::HiRes ();

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';

my $dead  = sub { 0 };
my $alive = sub { 1 };

case 'lock-other-host-is-remote' => sub {
    is($R->can('classify_lock')->({ hostname => 'other', pid => 1 }, 'pve-dev', $dead), 'remote',
        'holder on another host is reported, not judged');
};

my $OWN = 'pve-dev.prx-' . ('a' x 32);
my $classify = sub { $R->can('classify_lock')->($_[0], 'pve-dev', $_[1], $OWN, $_[2]) };

case 'lock-own-dead-pid-is-stale' => sub {
    is($classify->({ hostname => $OWN, pid => 4242 }, $dead), 'stale', 'tagged by this boot, pid gone');
    is($classify->({ hostname => $OWN, pid => 4242 }, $alive), 'active', 'a live (or reused) pid keeps the lock');
};

case 'lock-same-hostname-without-proof-is-unverified' => sub {
    is($classify->({ hostname => 'pve-dev', pid => 4242 }, $dead), 'unverified',
        'another standalone host may carry the same hostname');
    is($classify->({ hostname => 'pve-dev', pid => 4242 }, $alive), 'active', 'running here');
};

case 'lock-tag-of-another-machine-is-remote' => sub {
    is($classify->({ hostname => 'pve-dev.prx-' . ('b' x 32), pid => 4242 }, $dead, {}), 'remote',
        'same hostname, unknown boot id');
};

case 'lock-from-an-earlier-boot-of-this-machine-is-stale' => sub {
    my $boots = { 'c' x 32 => 1, 'a' x 32 => 1 };
    is($classify->({ hostname => 'pve-dev.prx-' . ('c' x 32), pid => 4242 }, $alive, $boots), 'stale',
        'a reused pid after reboot is not the holder');
};

case 'lock-without-pid-is-unknown' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev' }, 'pve-dev', $dead), 'unknown',
        'missing pid: unknown, reported only');
};

case 'lock-bad-pid-is-unknown' => sub {
    is($R->can('classify_lock')->({ hostname => 'pve-dev', pid => '1; rm -rf /' }, 'pve-dev', $dead), 'unknown',
        'non-numeric pid is never passed to kill');
};

case 'only-locks-proven-to-be-ours-are-removed' => sub {
    no warnings 'redefine';
    my @holders = map { { id => $_->[0] x 64, state => $_->[1] } }
        (['0', 'stale'], ['1', 'remote'], ['2', 'unverified'], ['3', 'active'], ['4', 'unknown']);
    my @removed;
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub { @holders };
    local *PVE::Storage::Custom::ResticPlugin::Restic::remove_lock = sub {
        push @removed, $_[2];
        @holders = grep { $_->{id} ne $removed[-1] } @holders;
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub { die "no restic command may remove locks\n" };
    my @log;
    is($R->can('clear_stale_locks')->({ 'restic-repo' => 'rest:https://x.invalid/r', shared => 1 }, 's',
        sub { push @log, "@_" }), 1, 'one proven stale lock');
    is_deeply(\@removed, ['0' x 64], 'exactly that lock object');
    is(scalar(grep { /^warn .*proxrest unlock s/ } @log), 3, 'remote, unverified and unknown get a manual warning');
    like($log[-1], qr/removed stale repository lock 00000000.*verified absent/, 'success after verification');
};

case 'removal-is-claimed-only-when-verified' => sub {
    no warnings 'redefine';
    my $calls = 0;
    my $fail_list;
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_holders = sub {
        die "listing failed\n" if $calls++ && $fail_list;
        return ({ id => '2' x 64, state => 'stale' });
    };
    local *PVE::Storage::Custom::ResticPlugin::Restic::remove_lock = sub { die "refused\n" };
    my @log;
    my $clear = sub { $R->can('clear_stale_locks')->({}, 's', sub { push @log, "@_" }) };
    is($clear->(), 0, 'lock still listed');
    like($log[-1], qr/^err .*was not removed \(refused\)/, 'failure is logged');
    ($calls, $fail_list) = (0, 1);
    is($clear->(), 0, 'unverifiable');
    like($log[-1], qr/^err stale lock removal could not be verified/, 'failure is logged');
};

case 'lock-wait-follows-the-operation-timeout' => sub {
    no warnings 'redefine';
    my @seen;
    local *PVE::Storage::Custom::ResticPlugin::Restic::restic_env = sub { return ({}) };
    local *PVE::Storage::Custom::ResticPlugin::Restic::lock_owner_command = sub { @_ };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run_command = sub { push @seen, join(' ', @{ $_[0] }) };
    my $run = $R->can('run');
    $run->({}, 's', ['backup', '--stdin']);
    like($seen[-1], qr/ --retry-lock 300s$/, 'a backup waits up to five minutes');
    {
        no warnings 'once';
        local $PVE::Storage::Custom::ResticPlugin::Restic::BACKUP_LOCK_DEADLINE
            = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) + 50;
        $run->({}, 's', ['forget', 'x']);
    }
    like($seen[-1], qr/ --retry-lock 3[45]s$/, 'within the 50 second delete budget');
    $run->({}, 's', ['snapshots', '--no-lock']);
    unlike($seen[-1], qr/retry-lock/, 'lock-free reads are unchanged');
};

case 'wrong-password-is-refused-unreachable-is-not' => sub {
    no warnings 'redefine';
    my @result;
    local *PVE::Storage::Custom::ResticPlugin::Restic::probe = sub { @result };
    my $verify = sub {
        my $warned = '';
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        my $ok = eval { $R->can('verify_credentials')->({}, 'none', { 'restic-password' => 'sekrit' }); 1 };
        return ($ok ? 'saved' : 'refused', $@ . $warned);
    };
    for my $case (['ok', '', 'saved'], ['wrong-password', '', 'refused'],
        ['unavailable', 'unexpected HTTP response (401): 401 Unauthorized', 'refused'],
        ['unavailable', 'connection refused', 'saved'], ['locked', '', 'saved'], ['absent', '', 'saved']) {
        @result = @{$case}[0, 1];
        my ($got, $text) = $verify->();
        is($got, $case->[2], "$case->[0] $case->[1]");
        unlike($text, qr/sekrit/, 'no credential in messages');
    }
};
