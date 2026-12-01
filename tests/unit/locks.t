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
