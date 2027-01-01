#!/usr/bin/perl
# Damaged-backup notification: what is reported, how often, and that it never breaks a job.
# Grouping and age selection are real; restic, validation and PVE::Notify are faked.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;
use File::Temp qw(tempdir);

use PVE::Storage::Custom::ResticPlugin::Provider;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';
my $P = 'PVE::Storage::Custom::ResticPlugin::Provider';
my $D = 'PVE::Storage::Custom::ResticPlugin::Damage';

{ no warnings 'once'; $PVE::Storage::Custom::ResticPlugin::Restic::CACHE_ROOT = tempdir(CLEANUP => 1); }

my ($seq, @snaps, @locks, @sent, $list_error, $send_error, @logs, $scans);
sub uuid { sprintf('%08x-0000-4000-8000-%012x', $_[0], $_[0]) }
sub snap {
    my ($i, $component, %o) = @_;
    return { id => sprintf('%064x', ++$seq), time => $o{time} // '2026-01-01T00:00:00Z', hostname => 'n1',
        tags => ['proxrest', 'schema:1', 'ns:h1', 'type:qemu', 'vmid:100', "guest:g$i", "backup:" . uuid($i),
            "component:$component", @{ $o{tags} // [] }] };
}
# a structurally complete point, or (damaged) a commit naming a component that is gone
sub good { (snap($_[0], 'config'), snap($_[0], 'disk-a'), snap($_[0], 'commit', tags => ['time:1', 'parts:config+disk-a'])) }
sub damaged { grep({ !grep { $_ eq 'component:disk-a' } @{ $_->{tags} } } good($_[0])) }
sub unfinished { my ($i, %o) = @_; return (snap($i, 'config', %o), snap($i, 'disk-a', %o)) }

{
    no warnings 'redefine';
    no strict 'refs';
    *{"${R}::list_snapshots"} = sub { $scans++; die $list_error if $list_error; return [@snaps] };
    *{"${R}::lock_holders"} = sub { @locks };
    *{"${R}::validate_point"} = sub { ({}, undef) };
    *{"${R}::repo_identity"} = sub { '' };
    *{"${D}::send_notification"} = sub { die $send_error if $send_error; push @sent, $_[0] };
}

my @ended;    # the run flag of every end_job call
{ package StubPlugin; sub begin_job { } sub end_job { push @ended, $_[3] ? 1 : 0 } }
my $provider = $P->new('StubPlugin', {}, 'store', sub { push @logs, "@_" });
sub job { $provider->{job_ready} = 1; @logs = (); $provider->job_cleanup() }
sub reset_repo {
    (@snaps, @locks, @sent, @logs) = ();
    ($list_error, $send_error) = ();
    delete @$provider{qw(job_ready interrupted)};
    unlink $D->can('state_file')->('store');
}

case 'healthy repository is silent' => sub {
    reset_repo(); @snaps = good(1);
    job();
    is(scalar(@sent), 0, 'no notification');
    is(scalar(@logs), 0, 'no log line');
};

case 'damaged and old incomplete are aggregated into one notification, once' => sub {
    reset_repo(); @snaps = (good(1), damaged(2), unfinished(3));
    job();
    is(scalar(@sent), 1, 'one notification');
    is($sent[0]{count}, 2, 'both counted');
    is_deeply([map { "$_->{status} $_->{id}" } @{ $sent[0]{backups} }],
        ['damaged 00000002', 'incomplete 00000003'], 'short ids and status');
    job(); job();
    is(scalar(@sent), 1, 'unchanged set is not repeated');
    push @snaps, damaged(4);
    job();
    is(scalar(@sent), 2, 'a newly affected backup notifies again');
    is($sent[1]{count}, 3, 'with the whole current set');
};

case 'a recurrence after recovery is reported again' => sub {
    reset_repo(); @snaps = damaged(2);
    job(); @snaps = good(1); job(); @snaps = damaged(2); job();
    is(scalar(@sent), 2, 'reported twice');
};

case 'recent, locked or note-only groups are not alarms' => sub {
    reset_repo();
    my @t = gmtime(time() - 3600);
    @snaps = unfinished(3, time => sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]));
    job();
    @snaps = unfinished(3); @locks = ({ state => 'active' });
    job();
    @locks = ();
    @snaps = ({ id => 'f' x 64, time => '2026-01-01T00:00:00Z',
        tags => ['proxrest', 'notes-for:' . uuid(5), 'notes-revision:1', 'notes-edit:' . uuid(6)] });
    job();
    is(scalar(@sent), 0, 'no notification');
};

case 'a removal caught half way is not reported' => sub {
    reset_repo(); @snaps = unfinished(3);
    my $n = 0;
    no warnings 'redefine'; no strict 'refs';
    local *{"${R}::list_snapshots"} = sub { return $n++ ? [] : [@snaps] };
    job();
    is(scalar(@sent), 0, 'second look wins');
};

case 'failures only warn, and the notification is retried' => sub {
    reset_repo(); @snaps = damaged(2); $send_error = "target exploded\n";
    ok(eval { job(); 1 }, 'job survives');
    like($logs[0], qr/^warn damaged backup check skipped: target exploded/, 'warned');
    $send_error = undef; job();
    is(scalar(@sent), 1, 'sent on the next job');
    $list_error = "unreachable\n";
    ok(eval { job(); 1 }, 'listing failure survives');
    $list_error = "interrupted by signal\n";
    ok(!eval { job(); 1 }, 'cancellation still propagates');
};

case 'no scan for a job that never started or was cancelled' => sub {
    reset_repo(); @snaps = damaged(2); $scans = 0;
    $provider->job_cleanup();
    $provider->{job_ready} = 1;
    $provider->backup_cleanup(100, 'qemu', 0, { error => "interrupted by signal\n" });
    $provider->job_cleanup();
    is($scans, 0, 'repository not read');
};

case 'the queued prune runs only for a job that backed something up and was not cancelled' => sub {
    reset_repo();
    my $run = sub {
        my (@outcomes) = @_;    # one per guest: undef is success, otherwise the task error
        my $p = $P->new('StubPlugin', {}, 'store', sub { });
        @ended = ();
        $p->{job_ready} = 1;
        for my $error (@outcomes) {
            $p->{backup} = { committed => 1 };
            no warnings 'redefine';
            local *PVE::Storage::Custom::ResticPlugin::Restic::recheck_local_session = sub { };
            local *PVE::Storage::Custom::ResticPlugin::Restic::recovery_points = sub { ([], [], [], []) };
            $p->backup_cleanup(100, 'qemu', defined($error) ? 0 : 1, { error => $error });
        }
        $p->job_cleanup();
        $p->job_cleanup();    # PVE calls it again when something after it failed
        return [@ended];
    };
    is_deeply($run->(undef, undef, undef), [1], 'several guests, one end of job');
    is_deeply($run->("disk full\n", undef), [1], 'a failed guest does not block the others');
    is_deeply($run->("disk full\n"), [0], 'nothing succeeded');
    is_deeply($run->(undef, "interrupted by signal\n"), [0], 'cancelled');
    is_deeply($run->(undef, "component 'disk-x': restic backup failed (exit 130): x\n"), [0], 'cancelled inside restic');
};

1;
