#!/usr/bin/perl
# Lock waiting, stale-lock ownership, retention + prune and saved-credential checks against REAL restic
# and rest-server, on throwaway repositories under a temporary directory. No PVE host needed.
#
#   unshare --user --map-root-user perl -I src -I tests/support -I tests/support/shim \
#       tests/lab/locks-prune-credentials.pl
# Env: RESTIC (default /usr/bin/restic), REST_SERVER (default: restic-rest-server on PATH)
#
# The namespace makes the script "root", so lock-taking commands get their private hostname as on PVE.
# PVE itself is stood in for: run_command below, the cluster lock and the retention marking.
use strict;
use warnings;
use Digest::SHA qw(sha1);
use File::Temp;
use IPC::Open3;
use IO::Select;
use MIME::Base64;
use POSIX qw(:sys_wait_h);
use Symbol qw(gensym);
use Time::HiRes qw(time sleep);
use ProxTest;

BEGIN {
    package PVE::BackupProvider::Plugin::Base; our $VERSION = 1;
    $INC{'PVE/BackupProvider/Plugin/Base.pm'} = __FILE__;
}
BEGIN {
    require PVE::Tools;
    no warnings 'redefine';
    # the subset of PVE::Tools::run_command that the plugin relies on
    *PVE::Tools::run_command = sub {
        my ($cmd, %o) = @_;
        local $SIG{PIPE} = 'IGNORE';
        my $err = gensym;
        my $input = $o{input};
        my ($in, $out);
        my $pid = defined($input) && $input =~ /^<&\d+$/
            ? open3($input, $out, $err, @$cmd) : open3($in, $out, $err, @$cmd);
        if ($in) { print $in $input if defined($input); close($in) }
        my $sel = IO::Select->new($out, $err);
        my %buf;
        my $end = $o{timeout} ? time() + $o{timeout} : undef;
        while ($sel->count) {
            if ($end && time() > $end) { kill(9, $pid); waitpid($pid, 0); die "got timeout\n" }
            for my $fh ($sel->can_read(0.2)) {
                my $key = fileno($fh);
                if (!sysread($fh, my $chunk, 65536)) { $sel->remove($fh) }
                else { $buf{$key} .= $chunk }
                my $cb = $fh == $out ? $o{outfunc} : $o{errfunc};
                while (defined($buf{$key}) && $buf{$key} =~ s/^([^\n]*)\n//) { $cb->($1) if $cb }
            }
        }
        for my $fh ($out, $err) {    # a last line without a newline
            my $rest = $buf{ fileno($fh) };
            my $cb = $fh == $out ? $o{outfunc} : $o{errfunc};
            $cb->($rest) if $cb && defined($rest) && length($rest);
        }
        waitpid($pid, 0);
        die "command failed: exit code " . ($? >> 8) . "\n" if $? && !$o{noerr};
        return $? >> 8;
    };
}
BEGIN { require PVE::Storage::Custom::ResticPlugin }

my $RS = 'PVE::Storage::Custom::ResticPlugin::Restic';
my $P = 'PVE::Storage::Custom::ResticPlugin';
my $T = File::Temp->newdir('/tmp/prx-lab-XXXXXX');
my $restic = $ENV{RESTIC} // '/usr/bin/restic';
$PVE::Storage::Custom::ResticPlugin::Restic::RESTIC = $restic;
$PVE::Storage::Custom::ResticPlugin::Restic::STATE_DIR = "$T/state";
$PVE::Storage::Custom::ResticPlugin::Restic::CACHE_ROOT = "$T/cache";
{
    no warnings qw(redefine once);
    *PVE::Storage::Custom::ResticPlugin::Restic::secret_path = sub { "$T/secrets/$_[0].$_[1]" };
    *PVE::Storage::Custom::ResticPlugin::Restic::pin_path = sub { "$T/secrets/$_[0].ca.pem" };
    # the real one keeps restic's cache under /var/cache/proxrest
    my $env = \&PVE::Storage::Custom::ResticPlugin::Restic::restic_env;
    *PVE::Storage::Custom::ResticPlugin::Restic::restic_env = sub {
        my @r = $env->(@_);
        $r[0]->{RESTIC_CACHE_DIR} = "$T/cache/$_[1]";
        return @r;
    };
    *PVE::Storage::Custom::ResticPlugin::cluster_lock_storage = sub { $_[4]->() };
    *PVE::Storage::prune_mark_backup_group = sub {    # keep-last only
        my ($list, $keep) = @_;
        my $left = $keep->{'keep-last'};
        for my $e (sort { $b->{ctime} <=> $a->{ctime} } @$list) {
            $e->{mark} //= $left-- > 0 ? 'keep' : 'remove';
        }
    };
}
mkdir "$T/secrets";

sub write_file { my ($f, $c) = @_; open(my $fh, '>', $f) or die "$f: $!"; print $fh $c; close($fh) }
write_file("$T/htpasswd", 'u:{SHA}' . encode_base64(sha1('rest-pw-1')));
my $server = $ENV{REST_SERVER} // 'restic-rest-server';
my $port = 20000 + $$ % 20000;
my $server_pid = fork() // die;
if (!$server_pid) {
    open(STDOUT, '>', "$T/server.log");
    open(STDERR, '>&', \*STDOUT);
    exec($server, '--path', "$T/rest", '--htpasswd-file', "$T/htpasswd", '--listen', "127.0.0.1:$port",
        '--append-only') or POSIX::_exit(127);
}
sleep 1;
my @children;
END { if ($server_pid) { local $?; kill('KILL', $_) for @children, $server_pid } }

# ---------- storages ----------
sub storage {
    my ($id, $scfg, $pw, $rest) = @_;
    write_file($RS->can('secret_path')->($id, 'restic-pw'), "$pw\n");
    write_file($RS->can('secret_path')->($id, 'rest-pw'), "$rest\n") if defined $rest;
    my $binding = $RS->can('setup_repository')->($scfg, $id, $pw, $rest);
    $scfg->{'restic-local-binding'} = $binding if defined $binding && !$RS->can('is_rest')->($scfg);
    return [$scfg, $id];
}
mkdir "$T/repo";
# an unmounted directory is protected by the mount recorded at setup, as on a PVE node
my $local = storage('loc', { 'restic-repo' => "$T/repo", namespace => 'n1' }, 'repo-pw-1');
my $rest = storage('rst', { 'restic-repo' => "rest:http://127.0.0.1:$port/r", username => 'u', namespace => 'n1' },
    'repo-pw-1', 'rest-pw-1');

sub rs { my ($st, @args) = @_; my %o = ref($args[-1]) eq 'HASH' ? %{ pop @args } : (); return $RS->can('run')->(@$st, [@args], %o) }
sub locks { return $RS->can('lock_holders')->(@{ $_[0] }) }

# A restic process holding a (non-exclusive) lock until it is killed or its stdin ends.
# $as: 'ours' (tagged as the plugin does), or a hostname to pretend to be.
sub holder {
    my ($st, $as) = @_;
    my ($env, $session) = $RS->can('restic_env')->(@$st);    # held until the holder is done
    my %have = map { $_->{id} => 1 } locks($st);
    pipe(my $r, my $w) or die;
    my $pid = fork() // die;
    if (!$pid) {
        close($w);
        open(STDIN, '<&', $r);
        open(STDOUT, '>', '/dev/null');
        $ENV{$_} = $env->{$_} for grep { defined $env->{$_} } keys %$env;
        my @cmd = ($restic, 'backup', '--stdin', '--quiet', '--host', 'holder');
        @cmd = $RS->can('lock_owner_command')->(@cmd) if $as eq 'ours';
        @cmd = ('unshare', '--uts', 'sh', '-c', 'hostname "$1"; shift; exec "$@"', 'x', $as, @cmd) if $as ne 'ours';
        exec(@cmd) or POSIX::_exit(127);
    }
    close($r);
    push @children, $pid;
    for (1 .. 200) {
        my ($new) = grep { !$have{ $_->{id} } } locks($st);
        return { pid => $pid, in => $w, id => $new->{id}, session => $session } if $new;
        sleep 0.05;
    }
    die "holder took no lock\n";
}
sub finish { my ($h) = @_; close($h->{in}); waitpid($h->{pid}, 0) }
sub murder { my ($h) = @_; kill('KILL', $h->{pid}); waitpid($h->{pid}, 0); close($h->{in}) }
sub later { my ($sec, $code) = @_; my $pid = fork() // die; if (!$pid) { sleep $sec; $code->(); POSIX::_exit(0) } return $pid }

# ---------- a recovery point through the provider's real upload and commit path ----------
my $n = 0;
sub make_point {
    my ($st, $ns, $guest, $job) = @_;    # $job: the provider of a running backup job
    my ($scfg, $id) = @$st;
    my $provider = $job // PVE::Storage::Custom::ResticPlugin::Provider->new($P, $scfg, $id, sub { });
    my $start = 1_700_000_000 + ++$n * 100;
    $provider->{backup} = { uuid => $RS->can('new_uuid')->(), vmid => 100, type => 'qemu', start => $start,
        ns => $ns, node => 'n1', guest => $guest, guest_source => 'smbios1-uuid', extra_tags => [],
        components => [], session => scalar($RS->can('check_mount_guard')->($scfg, $id)) };
    open(my $rnd, '<', '/dev/urandom') or die;
    read($rnd, my $bytes, 3_000_000);
    write_file("$T/disk", $bytes);
    open(my $disk, '<', "$T/disk") or die;
    $provider->backup_stream('disk-drive-scsi0', 'drive-scsi0.raw', '<&' . fileno($disk), length($bytes),
        { extra => { device => 'drive-scsi0' } });
    $provider->backup_config_components("name: g\n#qmdump#map:scsi0:drive-scsi0:local:raw:\n");
    $provider->commit();
    my $uuid = $provider->{backup}->{uuid};
    $provider->backup_cleanup(100, 'qemu', 1, {}) if $job;
    return $uuid;
}
sub points { my ($p) = $RS->can('recovery_points')->(@{ $_[0] }); return [sort map { $_->{uuid} } @$p] }
sub repo_bytes { my ($dir) = @_; my $sum = 0; require File::Find;
    File::Find::find(sub { $sum += -s _ if -f $_ }, "$dir/data"); return $sum }
sub retain {
    my ($st, $keep, %extra) = @_;
    my @log;
    my $list = $P->prune_backups({ %{ $st->[0] }, %extra }, $st->[1], { 'keep-last' => $keep }, 100, 'qemu', 0,
        sub { push @log, "$_[0]: $_[1]" });
    return ($list, join("\n", @log));
}

note_t((qx($restic version))[0]);

case 'tagging-is-active' => sub {
    ok($RS->can('can_tag_locks')->(), 'run under: unshare --user --map-root-user');
    my $h = holder($local, 'ours');
    my ($l) = locks($local);
    like($l->{hostname}, qr/\.prx-[0-9a-f]{32}$/, 'restic recorded the private hostname');
    is($l->{pid}, $h->{pid}, 'and its own process ID (unshare and sh exec)');
    is($l->{state}, 'active', 'a running holder is active');
    finish($h);
};

for my $pair (['local', $local], ['rest-append-only', $rest]) {
    my ($kind, $st) = @$pair;

    case "$kind-only-proven-stale-locks-are-removed" => sub {
        my $node = qx(hostname); chomp $node;
        my %h = (
            own => holder($st, 'ours'), live => holder($st, 'ours'),
            same_name => holder($st, $node), other_machine => holder($st, "$node.prx-" . ('f' x 32)),
            other_host => holder($st, 'pve2'),
        );
        murder($h{$_}) for qw(own same_name other_machine other_host);
        my @log;
        is($RS->can('clear_stale_locks')->(@$st, sub { push @log, "@_" }), 1, 'exactly one lock removed');
        my %left = map { $_->{id} => $_->{state} } locks($st);
        ok(!$left{ $h{own}{id} }, 'our dead lock is gone');
        is($left{ $h{live}{id} }, 'active', 'concurrent operation kept');
        is($left{ $h{same_name}{id} }, 'unverified', 'same hostname, dead pid, no proof: kept');
        is($left{ $h{other_machine}{id} }, 'remote', 'same hostname on another machine: kept');
        is($left{ $h{other_host}{id} }, 'remote', 'foreign host: kept');
        is(scalar(grep { /^warn .*proxrest unlock/ } @log), 3, 'each unproven lock gets a manual warning');
        finish($h{live});
        rs($st, 'unlock', '--remove-all');    # fixture reset only
    };

    case "$kind-waits-for-a-lock-then-succeeds" => sub {
        my $h = holder($st, 'pve2');    # shared lock: forget needs exclusive
        my $t0 = time();
        my $pid = later(3, sub { close($h->{in}) });
        close($h->{in});    # the parent's copy; the helper holds the last one
        $h->{in} = undef;
        my $ok = eval { rs($st, 'prune'); 1 };
        ok($ok, 'succeeded once the holder finished') or note_t($@);
        cmp_ok(time() - $t0, '>=', 2.5, 'after waiting for it');
        waitpid($_, 0) for $pid, $h->{pid};
    };

    case "$kind-wait-is-bounded-and-names-the-holder" => sub {
        my $h = holder($st, 'pve2');
        local $PVE::Storage::Custom::ResticPlugin::Restic::LOCK_WAIT = 3;
        my $t0 = time();
        ok(!eval { rs($st, 'prune'); 1 }, 'gives up');
        like($@, qr/failed to lock repository.*\n(.|\n)*remote.* on pve2 /, 'reason and holder');
        cmp_ok(time() - $t0, '>=', 2.5, 'waited');
        cmp_ok(time() - $t0, '<', 20, 'but not indefinitely');
        # under the delete-operation budget the wait is shortened to fit
        local $PVE::Storage::Custom::ResticPlugin::Restic::LOCK_WAIT = 300;
        local $PVE::Storage::Custom::ResticPlugin::Restic::BACKUP_LOCK_DEADLINE
            = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) + 19;
        $t0 = time();
        ok(!eval { rs($st, 'forget', '0' x 64); 1 }, 'forget gives up');
        like($@, qr/failed to lock/, 'as a lock conflict, not a killed command');
        cmp_ok(time() - $t0, '<', 19, 'inside the deadline');
        finish($h);
    };

    case "$kind-a-real-fault-is-not-retried" => sub {
        my $t0 = time();
        write_file("$T/bad", "nope\n");
        ok(!eval { rs($st, 'prune', { credentials => { file => "$T/bad", rest => 'rest-pw-1' } }); 1 }, 'fails');
        like($@, qr/wrong repository password/, 'named');
        cmp_ok(time() - $t0, '<', 30, 'at once');
    };
}

case 'retention-prunes-and-keeps-everything-else' => sub {
    write_file("$T/other", join('', map { chr(int(rand(256))) } 1 .. 200_000));
    rs($local, 'backup', "$T/other", '--host', 'other-client');
    my @p = map { make_point($local, 'n1', 'g1') } 1 .. 3;
    my $foreign = make_point($local, 'n2', 'g1');
    $P->update_volume_attribute(@$local, (grep { /$p[0]/ }
        map { $_->{volname} } @{ ($RS->can('recovery_points')->(@$local))[0] })[0], 'protected', 1);
    my $before = repo_bytes("$T/repo");
    my ($list, $log) = retain($local, 1);
    my %now = map { $_ => 1 } @{ points($local) };
    ok($now{ $p[0] }, 'protected point kept');
    ok(!$now{ $p[1] }, 'expired point removed');
    ok($now{ $p[2] }, 'newest point kept');
    ok($now{$foreign}, "another namespace's point kept");
    like(rs($local, 'snapshots', '--no-lock', '--json'), qr/other-client/, "another client's snapshot kept");
    cmp_ok($before - repo_bytes("$T/repo"), '>', 2_500_000, 'space was reclaimed');
    like($log, qr/info: total prune:/, 'prune summary logged');
    rs($local, 'check', '--read-data');
    pass('restic check --read-data is clean');
};

case 'append-only-server-without-the-flag' => sub {
    my @p = map { make_point($rest, 'n1', 'ao') } 1 .. 2;
    my ($list, $log) = retain($rest, 1);
    is(scalar(grep { ($_->{mark} // '') eq 'remove' } @$list), 0, 'nothing counted as pruned');
    like($log, qr/warn: retention could not remove .*not pruned/, 'visible warning, no die');
    unlike($log, qr/pruning unreferenced/, 'prune not attempted');
    ok((grep { $_ eq $p[0] } @{ points($rest) }), 'point still there');

    # leftovers of an interrupted upload give prune something the server will refuse to delete
    write_file("$T/junk", join('', map { chr(int(rand(256))) } 1 .. 500_000));
    rs($rest, 'backup', "$T/junk");
    my ($id) = rs($rest, 'snapshots', '--no-lock', '--json', '--path', "$T/junk") =~ /"id":"([0-9a-f]{64})"/;
    unlink("$T/rest/r/snapshots/$id") or die "fixture: $!";
    my @log;
    $P->begin_job($rest->[1]);    # a job keeps prune_now apart from the queue
    ok(!eval { $P->prune_now(@$rest, sub { }); 1 }, 'a refused prune is an error although restic may exit 0');
    push @log, "warn prune failed $@" if $@;
    $P->end_job(@$rest, 0, sub { });
    like(join("\n", @log), qr/warn prune failed/, 'a refused prune is reported although restic may exit 0')
        or note_t(join("\n", @log));
};

case 'unreadable-repository-data-fails-prune-not-the-backup' => sub {
    write_file("$T/victim", join('', map { chr(int(rand(256))) } 1 .. 300_000));
    my %before = map { $_ => 1 } glob("$T/repo/data/*/*");
    rs($local, 'backup', "$T/victim", '--host', 'other-client');
    unlink(grep { !$before{$_} } glob("$T/repo/data/*/*"));    # another client's data pack is lost
    make_point($local, 'n1', 'g1');
    my ($list, $log) = retain($local, 1);
    like($log, qr/warn: prune failed/, 'reported as a warning');
    ok((grep { ($_->{mark} // '') eq 'remove' } @$list), 'the verified removal is still reported');
};

# ---------- the job lifecycle, as vzdump drives the provider ----------
sub run_job {
    my ($st, $guests, %o) = @_;
    my @log;
    my $log = sub { push @log, "$_[0]: $_[1]" };
    my $job = PVE::Storage::Custom::ResticPlugin::Provider->new($P, @$st, $log);
    $job->job_init(time());
    for my $guest (@$guests) {
        make_point($st, 'job', $guest, $job);
        $P->prune_backups({ %{ $st->[0] }, namespace => 'job' }, $st->[1], { 'keep-last' => 1 }, 100, 'qemu', 0, $log);
    }
    my $during = grep { /pruning unreferenced/ } @log;
    $o{before_cleanup}->() if $o{before_cleanup};
    $job->job_cleanup();
    return ($during, scalar(grep { /pruning unreferenced/ } @log), join("\n", @log));
}
sub pending { return scalar grep { !/\.lock$/ } glob("$T/state/prune-pending/*") }

case 'one-prune-for-a-multi-guest-job' => sub {
    unlink glob("$T/state/prune-pending/*");
    mkdir "$T/repo2";
    my $st = storage('job', { 'restic-repo' => "$T/repo2", namespace => 'job' }, 'repo-pw-1');
    my ($during, $total) = run_job($st, [qw(a b c)]);
    is($total, 0, 'first backups expire nothing, so no prune');
    my $before = repo_bytes("$T/repo2");
    ($during, $total) = run_job($st, [qw(a b c)]);
    is($during, 0, 'no prune while guests run');
    is($total, 1, 'one prune at job end for three removals');
    cmp_ok(repo_bytes("$T/repo2"), '<', $before * 1.2, 'the replaced data was reclaimed');
    ok(!pending(), 'nothing left queued');

    # another node holds the repository when the job ends
    my $h;
    local $PVE::Storage::Custom::ResticPlugin::Restic::LOCK_WAIT = 20;
    ($during, $total, my $log) = run_job($st, [qw(a)], before_cleanup => sub {
        $h = holder($st, 'pve2');
        $PVE::Storage::Custom::ResticPlugin::Restic::LOCK_WAIT = 3;
    });
    like($log, qr/warn: prune failed.*stays pending.*failed to lock repository/s, 'bounded wait, then a warning');
    ok(pending(), 'still queued');
    is(scalar(locks($st)), 1, "the other node's lock is untouched");
    finish($h);
    $PVE::Storage::Custom::ResticPlugin::Restic::LOCK_WAIT = 20;
    my $job = PVE::Storage::Custom::ResticPlugin::Provider->new($P, @$st, sub { });
    $job->job_init(time());
    make_point($st, 'job', 'd', $job);
    $job->job_cleanup();
    ok(!pending(), 'the next job ran the queued prune');
    rs($st, 'check', '--read-data');
    pass('restic check --read-data is clean');
};

case 'saved-password-change' => sub {
    my ($scfg, $id) = @$rest;
    my $change = sub {
        my ($changed, $secrets, $effective) = @_;
        local $SIG{__WARN__} = sub { };
        my $ok = eval { $P->on_update_hook_full($id, { %$scfg, %{ $effective // {} } }, $changed, [], $secrets); 1 };
        return $ok ? 'saved' : $@;
    };
    my $stored = sub { PVE::Tools::file_read_firstline("$T/secrets/$id.$_[0]") };
    like($change->({}, { 'restic-password' => 'typo' }), qr/password is incorrect/, 'wrong repository password');
    is($stored->('restic-pw'), 'repo-pw-1', 'old password kept');
    like($change->({}, { password => 'typo' }), qr/REST server rejected/, 'wrong REST password');
    is($stored->('rest-pw'), 'rest-pw-1', 'old REST password kept');
    is($change->({}, { 'restic-password' => 'repo-pw-1', password => 'rest-pw-1' }), 'saved', 'valid credentials');
    is($change->({}, { 'restic-password' => 'later' }, { 'restic-repo' => 'rest:http://127.0.0.1:1/r' }),
        'saved', 'unreachable server does not block saving');
    is($stored->('restic-pw'), 'later', 'stored');
    write_file("$T/secrets/$id.restic-pw", "repo-pw-1\n");

    my ($lscfg, $lid) = @$local;
    ok(!eval { $P->on_update_hook_full($lid, {%$lscfg}, {}, [], { 'restic-password' => 'typo' }); 1 },
        'local repository: wrong password refused');
    is(PVE::Tools::file_read_firstline("$T/secrets/$lid.restic-pw"), 'repo-pw-1', 'old password kept');
};
