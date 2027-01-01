#!/usr/bin/perl
# Unit tests for truthful retention outcomes (commit first, verify every deletion).
#
# The plugin lives in PVE::Storage::Custom::ResticPlugin, which can only be compiled on a PVE host
# (PVE::Storage::Plugin). Offline, the subs under test are lifted out of the source and
# compiled with a stub prune_mark_backup_group; on a PVE host (LOAD_RETENTION_PLUGIN=1) the
# installed module is used as-is.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;

use PVE::Storage::Custom::ResticPlugin::Restic;
my $PLUGIN = 'PVE::Storage::Custom::ResticPlugin';

BEGIN {
    if (($ENV{LOAD_RETENTION_PLUGIN} // '') eq 'load') {
        require PVE::Storage::Custom::ResticPlugin;
    }
}

# Snapshot fixtures: a commit plus components per recovery point.
my ($COMMIT_A, $COMMIT_B) = ('a' x 64, 'b' x 64);
my (%PRESENT, @POINTS);   # snapshot ids currently in the fake repository
our $LIST_ERROR;    # set to make the repository unreadable
our $FORGET_ERROR;  # set to make the delete command die
our @FORGET_CALLS;

sub make_point {
    my ($uuid, $commit, $ctime) = @_;
    my $components = {
        config => { id => substr($commit, 0, 63) . '1' },
        'disk-drive-scsi0' => { id => substr($commit, 0, 63) . '2' },
    };
    return { uuid => $uuid, type => 'qemu', vmid => 100, ns => 'h1', guest => 'g1', ctime => $ctime,
        node => 'n1', commit => { id => $commit }, components => $components, size => 3,
        volname => "backup/qemu/100/2026-01-01T00:00:00Z/$uuid" };
}

sub reset_fixture {
    @POINTS = (
        make_point('11111111-1111-4111-8111-111111111111', $COMMIT_A, 100),
        make_point('22222222-2222-4222-8222-222222222222', $COMMIT_B, 200),
    );
    %PRESENT = map { $_ => 1 }
        map { ($_->{commit}->{id}, map { $_->{id} } values %{ $_->{components} }) } @POINTS;
    ($LIST_ERROR, $FORGET_ERROR) = (undef, undef);
    @FORGET_CALLS = ();
}

# Plugin subs, with restic replaced by the in-memory repository above.
sub plugin_fns {
    my ($src) = @_;
    my $body = '';
    for my $name (qw(with_backup_lock forget_point forget_unprotected_point prune_backups free_image
        cleanup_orphans apply_retention task_warning
        prune_after_retention)) {
        my ($sub) = $src =~ /^(sub \Q$name\E \{.*?^\}\n)/ms or die "cannot extract sub $name";
        $body .= $sub;
    }
    my $code = "package $PLUGIN;\nuse strict;\nuse warnings;\nuse PVE::INotify;\nuse PVE::Storage::Custom::ResticPlugin::Restic;\n"
        . "BEGIN { *RS:: = \\*PVE::Storage::Custom::ResticPlugin::Restic:: }\n"
        . "use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);\n"
        . "sub cluster_lock_storage { return \$_[4]->(); }\n"
        . "sub PVE::Storage::prune_mark_backup_group { my (\$entries) = \@_; \$entries->[-1]{mark} //= 'keep'; \$entries->[0]{mark} //= 'remove'; return; }\n"
        . "$body\n1;\n";
    my $ok = do { no strict 'refs'; eval $code };
    die "cannot load the plugin retention subs: $@" if !$ok;
}

my $PLUGIN_SRC = do { local (@ARGV, $/) = ("$FindBin::Bin/../../src/PVE/Storage/Custom/ResticPlugin.pm"); <> };
if (($ENV{LOAD_RETENTION_PLUGIN} // '') ne 'load') {
    plugin_fns($PLUGIN_SRC);
}

{
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::find_point = sub {
        my (undef, undef, $volname) = @_;
        my ($point) = grep { $_->{volname} eq $volname } @POINTS;
        return $point // die "missing point\n";
    };
    # default: the repository and the delete command behave
    *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub {
        my (undef, undef, %opts) = @_;
        return [[], []] if defined($opts{uuid});
        return ([@POINTS], []);
    };
    *PVE::Storage::Custom::ResticPlugin::Restic::list_snapshots = sub {
        my (undef, undef, $uuid) = @_;
        die "repository unavailable\n" if $LIST_ERROR;
        my ($point) = grep { $_->{uuid} eq $uuid } @POINTS;
        return [] if !$point || !defined($uuid);
        my @ids;
        push @ids, $point->{commit}->{id};
        # a component id is a distinct snapshot: never confuse a component hash with an id
        push @ids, map { $_->{id} } @{ [ values %{ $point->{components} } ] };
        @ids = grep { $PRESENT{$_} } @ids;
        return [map { { id => $_, tags => ['proxrest', "backup:$uuid"] } } @ids];
    };
    *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        push @FORGET_CALLS, [@$args];
        die "restic forbidden\n" if $FORGET_ERROR;
        # a well-behaved backend removes exactly the snapshots it was asked to forget
        delete $PRESENT{$_} for grep { $PRESENT{$_} } @{ $args }[ 1 .. $#$args ];
        return (0, '', '');
    };
}

case 'complete-deletion' => sub {
    reset_fixture();
    my ($point) = @POINTS;
    my @log;
    my $outcome = $PLUGIN->forget_point({}, 's', $point->{volname}, sub { push @log, "$_[0]: $_[1]" });
    is($outcome, 'deleted', 'complete removal is reported as deleted');
    ok(!$PRESENT{ $point->{commit}->{id} }, 'commit snapshot removed');
    ok(scalar(grep { $PRESENT{ $_->{id} } } values %{ $point->{components} }) == 0, 'component snapshots removed');
    like(join("\n", @log), qr/removed commit/, 'commit removal logged');
};

case 'delete-command-reports-success-but-commit-remains' => sub {
    reset_fixture();
    my ($point) = @POINTS;
    # restic forget exits 0 although the backend refused it: nothing disappears from the listing
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        push @FORGET_CALLS, [@$args];
        return (0, '', '');
    };
    # the repository still lists everything, including the commit: %PRESENT is untouched here
    my @log;
    my $outcome = $PLUGIN->forget_point({}, 's', $point->{volname}, sub { push @log, "$_[0]: $_[1]" });
    is($outcome, 'preserved', 'a refused deletion is reported as preserved, never deleted');
    like(join("\n", @log), qr/NOT deleted/, 'the operator sees that nothing was deleted');
};

case 'commit-deletion-with-incomplete-cleanup' => sub {
    reset_fixture();
    my ($point) = @POINTS;
    # the commit goes away but the backend refuses some component removals
    # the listing comes from %PRESENT, which only loses the commit below
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        push @FORGET_CALLS, [@$args];
        my $commit = $point->{commit}->{id};
        # the first forget (commit first) is honoured; component removals are silently refused
        delete $PRESENT{$commit} if $args->[0] eq 'forget' && grep { $_ eq $commit } @$args;
        return (0, '', '');
    };
    my @log;
    my $outcome = $PLUGIN->forget_point({}, 's', $point->{volname}, sub { push @log, "$_[0]: $_[1]" });
    is($outcome, 'partial', 'lingering components are reported as a partial deletion');
    like(join("\n", @log), qr/component cleanup was incomplete/, 'the incomplete cleanup is explained');
    ok(!$PRESENT{ $point->{commit}->{id} }, 'the commit itself is gone');
};

case 'unreadable-repository-is-uncertain' => sub {
    reset_fixture();
    my ($point) = @POINTS;
    base_defaults();
    $LIST_ERROR = 'repository offline';
    my @log;
    my $outcome = $PLUGIN->forget_point({}, 's', $point->{volname}, sub { push @log, "$_[0]: $_[1]" });
    is($outcome, 'uncertain', 'a repository that cannot be read back gives an uncertain outcome');
    like(join("\n", @log), qr/UNCERTAIN/, 'uncertainty is stated, not success');
    reset_fixture_labels();
};

case 'delete-command-failure-keeps-the-point' => sub {
    reset_fixture();
    my ($point) = @POINTS;
    base_defaults();
    $FORGET_ERROR = 'network unreachable';
    my @log;
    my $outcome = $PLUGIN->forget_point({}, 's', $point->{volname}, sub { push @log, "$_[0]: $_[1]" });
    is($outcome, 'preserved', 'a failed delete command preserves the recovery point');
    ok($PRESENT{ $point->{commit}->{id} }, 'the commit is still present');
    like(join("\n", @log), qr/NOT deleted \(restic forbidden\)/, 'the failure is reported with its reason');
};

# PVE ends the Remove task with OK unless free_image dies.
case 'native-removal-fails-when-the-backup-was-not-removed' => sub {
    no warnings 'redefine';
    my $outcome;
    local *PVE::Storage::Custom::ResticPlugin::forget_point = sub { return $outcome };
    for my $case (['deleted', 1], ['partial', 1], ['preserved', 0, qr/was not removed/], ['uncertain', 0, qr/could not be verified/]) {
        ($outcome, my ($ok, $why)) = @$case;
        is(eval { $PLUGIN->free_image('s', {}, 'vol'); 1 } // 0, $ok, "$outcome is reported truthfully");
        like($@, $why, "$outcome is explained") if $why;
    }
};

case 'orphan-cleanup-requires-a-complete-listing' => sub {
    no warnings 'redefine';
    my @complete;
    local *PVE::Storage::Custom::ResticPlugin::Restic::list_snapshots = sub {
        push @complete, $_[3] ? 1 : 0;
        die "incomplete restic snapshot listing\n" if $_[3];
        return [];
    };
    reset_fixture();
    ok(!eval { $PLUGIN->cleanup_orphans({}, 's', apply => 1, log => sub { }); 1 }, 'an incomplete listing stops the cleanup');
    is_deeply(\@complete, [1], 'the first listing already has to be complete');
    is(scalar(@FORGET_CALLS), 0, 'nothing is deleted');
};

case 'retention-marks-reflect-outcomes' => sub {
    reset_fixture();
    base_defaults();
    # a backend that honours exactly the snapshots it is asked to forget
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        push @FORGET_CALLS, [@$args];
        delete $PRESENT{$_} for grep { $PRESENT{$_} } @{ $args }[ 1 .. $#$args ];
        return (0, '', '');
    };
    my $list = $PLUGIN->prune_backups({ namespace => 'h1' }, 's', { 'keep-last' => 1 }, undef, undef, 0, sub { });
    is(scalar(@$list), 2, 'both recovery points are reported');
    is($list->[0]{mark}, 'remove', 'a deleted recovery point is marked remove');
    is($list->[0]{removed}, 1, 'and is marked as actually removed for PVE');
    is($list->[1]{mark}, 'keep', 'the retained recovery point is kept');
};

case 'retention-never-counts-a-preserved-point' => sub {
    reset_fixture();
    base_defaults();
    # deletion is refused: the repository still lists everything
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub { push @FORGET_CALLS, [@$_[2]]; return (0, '', '') };
    local *PVE::Storage::Custom::ResticPlugin::Restic::list_snapshots = sub {
        my (undef, undef, $uuid) = @_;
        my ($p) = grep { $_->{uuid} eq $uuid } @POINTS;
        return [map { { id => $_, tags => ['proxrest'] } } ($p->{commit}->{id}, values %{ $p->{components} })];
    };
    my $list = $PLUGIN->prune_backups({ namespace => 'h1' }, 's', { 'keep-last' => 1 }, undef, undef, 0, sub { });
    is(scalar(grep { ($_->{mark} // '') eq 'remove' } @$list), 0,
        'a recovery point that is still present is never marked remove (PVE counts those as pruned)');
    is(scalar(grep { !$_->{removed} } @$list), 2, 'no point claims a removal');
};

case 'retention-preview-keeps-its-marks' => sub {
    reset_fixture();
    base_defaults();
    my $list = $PLUGIN->prune_backups({ namespace => 'h1' }, 's', { 'keep-last' => 1 }, undef, undef, 1, sub { });
    is(scalar(@FORGET_CALLS), 0, 'a dry run never deletes');
    is($list->[0]{mark}, 'remove', 'a preview still shows what would be removed');
    ok(!$list->[0]{removed}, 'nothing is reported as removed in a preview');
};

case 'append-only-never-deletes' => sub {
    reset_fixture();
    base_defaults();
    my @log;
    my $list = $PLUGIN->prune_backups({ namespace => 'h1', 'restic-append-only' => 1 }, 's',
        { 'keep-last' => 1 }, undef, undef, 0, sub { push @log, "$_[0]: $_[1]" });
    is(scalar(@FORGET_CALLS), 0, 'append-only storage is never written to');
    is($list->[0]{mark}, 'keep', 'nothing is reported as removed');
    like(join("\n", @log), qr/append-only/, 'the refusal is logged');
    ok(!eval { $PLUGIN->forget_point({ 'restic-append-only' => 1 }, 's', $POINTS[0]{volname}) }, 'direct deletion is refused too');
};

case 'retention-rechecks-protection-under-backup-lock' => sub {
    no warnings 'redefine';
    reset_fixture();
    my $point = $POINTS[0];
    my $locked;
    local *PVE::Storage::Custom::ResticPlugin::cluster_lock_storage = sub {
        my (undef, $id, $shared, undef, $code) = @_;
        is($id, "proxrest-$point->{uuid}", 'the lock uses the backup UUID');
        ok($shared, 'the lock is shared across the cluster');
        local $point->{metadata_error} = 1;
        $locked++;
        return $code->();
    };
    my $list = $PLUGIN->prune_backups({ namespace => 'h1' }, 's', { 'keep-last' => 1 }, undef, undef, 0, sub { });
    is($locked, 1, 'retention rechecks even when the initial catalogue could be read');
    is($list->[0]{mark}, 'keep', 'an unreadable current state keeps the backup');
    is(scalar(grep { $_->[0] eq 'forget' } @FORGET_CALLS), 0, 'no delete was attempted');
};


sub base_defaults {
    no warnings 'redefine';
    *PVE::Storage::Custom::ResticPlugin::Restic::clear_stale_locks = sub { 0 };
    *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub {
        my (undef, undef, %opts) = @_;
        return [[], []] if defined($opts{uuid});
        return ([@POINTS], []);
    };
    *PVE::Storage::Custom::ResticPlugin::Restic::list_snapshots = sub {
        my (undef, undef, $uuid) = @_;
        die "repository unavailable\n" if $LIST_ERROR;
        my ($point) = grep { $_->{uuid} eq $uuid } @POINTS;
        return [] if !$point || !defined($uuid);
        my @ids;
        push @ids, $point->{commit}->{id};
        # a component id is a distinct snapshot: never confuse a component hash with an id
        push @ids, map { $_->{id} } @{ [ values %{ $point->{components} } ] };
        @ids = grep { $PRESENT{$_} } @ids;
        return [map { { id => $_, tags => ['proxrest', "backup:$uuid"] } } @ids];
    };
    *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args) = @_;
        push @FORGET_CALLS, [@$args];
        die "restic forbidden\n" if $FORGET_ERROR;
        return (0, '', '');
    };
}

sub reset_fixture_labels {
    ($LIST_ERROR, $FORGET_ERROR) = (undef, undef);
}


# Real retention run over the fake repository; returns ($list, \@commands, $log).
sub retention_run {
    my ($scfg, %o) = @_;
    my (@commands, @log);
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::clear_stale_locks = sub { 0 };
    local *PVE::Storage::Custom::ResticPlugin::Restic::run = sub {
        my (undef, undef, $args, %opts) = @_;
        push @commands, $args->[0];
        if ($args->[0] eq 'prune') {
            die "$o{prune_dies}\n" if $o{prune_dies};
            $opts{errfunc}->($o{prune_stderr}) if $o{prune_stderr};
        } elsif (!$o{refuse}) {
            delete $PRESENT{$_} for @{ $args }[ 1 .. $#$args ];
        }
        return (0, '', '');
    };
    my $list = $PLUGIN->prune_backups({ namespace => 'h1', %$scfg }, 's', { 'keep-last' => 1 }, undef, undef, 0,
        sub { push @log, "$_[0]: $_[1]" });
    return ($list, \@commands, join("\n", @log));
}

case 'prune-follows-a-verified-retention-run' => sub {
    reset_fixture();
    base_defaults();
    my (undef, $commands) = retention_run({});
    is($commands->[-1], 'prune', 'prune runs last');
};

case 'no-prune-after-an-unverified-removal' => sub {
    reset_fixture();
    base_defaults();
    my (undef, $commands, $log) = retention_run({}, refuse => 1);
    ok(!(grep { $_ eq 'prune' } @$commands), 'no prune');
    like($log, qr/warn: retention could not remove 1 backup/, 'visible warning');
};

case 'unreadable-listing-warns-and-neither-deletes-nor-prunes' => sub {
    reset_fixture();
    base_defaults();
    no warnings 'redefine';
    local *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub {
        my (undef, undef, %opts) = @_;
        ok($opts{complete}, 'retention demands a complete listing');
        die "incomplete restic snapshot listing\n";
    };
    my ($list, $commands, $log) = retention_run({});
    is_deeply([$list, $commands], [[], []], 'nothing happens and the backup task does not die');
    like($log, qr/warn: retention failed, nothing was pruned/, 'visible warning');
};

case 'failed-prune-is-a-warning' => sub {
    for my $how ([prune_dies => 'repository is already locked'], [prune_stderr => 'unable to remove <data/ab> from the repository']) {
        reset_fixture();
        base_defaults();
        my ($list, undef, $log) = retention_run({}, @$how);
        is($list->[0]{mark}, 'remove', 'the removal still counts');
        like($log, qr/warn: prune failed, repository space was not/, "$how->[0] is reported");
    }
};

case 'append-only-is-never-pruned' => sub {
    reset_fixture();
    base_defaults();
    my (undef, $commands, $log) = retention_run({ 'restic-append-only' => 1 });
    is_deeply($commands, [], 'no write at all');
    like($log, qr/warn: append-only storage: expired backups were kept/, 'visible warning');
};

case 'cancellation-is-not-downgraded' => sub {
    reset_fixture();
    base_defaults();
    ok(!eval { retention_run({}, prune_dies => 'restic prune failed (interrupted): x'); 1 }, 'the task still fails');
};
