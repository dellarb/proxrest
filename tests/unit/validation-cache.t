#!/usr/bin/perl
# Unit tests for the disposable catalogue validation cache (Restic.pm). The repository is faked at the
# restic command boundary, so every restic invocation is counted.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;
use JSON;
use File::Temp qw(tempdir);
use Fcntl qw(:mode);

use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';
my $recovery_points = $R->can('recovery_points');
my $find_point = $R->can('find_point');

my $root = tempdir(CLEANUP => 1);
{ no warnings 'once'; $PVE::Storage::Custom::ResticPlugin::Restic::CACHE_ROOT = $root; }
my $dir = "$root/test/catalogue";
our $REPO = 'a' x 64;

# ---- a fake repository -------------------------------------------------------------------------
my ($seq, %repo, %calls, $config_fails, $dump_fails, $reject_vmid);
sub uuid { sprintf('%08x-0000-4000-8000-%012x', $_[0], $_[0]) }
sub add_point {
    my ($i, %o) = @_;
    my $uuid = uuid($i);
    my %id = (ns => 'h1', type => 'qemu', vmid => 100 + ($i % 3), guest => "g$i");
    my $cfg = "name: vm$i\n#qmdump#map:scsi0:drive-scsi0:local-lvm:raw:\n";
    my @parts = ({ name => 'config', file => '/qemu-server.conf', role => 'config', size => length($cfg) },
                 { name => 'disk-drive-scsi0', file => '/drive-scsi0.raw', role => 'disk', device => 'drive-scsi0', size => 4096 });
    my $mk = sub {
        my ($comp, %extra) = @_;
        my @tags = ('proxrest', 'schema:1', (map { "$_:$id{$_}" } qw(ns type vmid guest)), "backup:$uuid", "component:$comp");
        push @tags, @{ $extra{tags} // [] };
        return { id => sprintf('%064x', ++$seq), time => "2026-01-01T00:00:00Z", hostname => 'n1', tags => \@tags,
            paths => $extra{paths}, summary => { total_bytes_processed => $extra{size} } };
    };
    my @comp = map { $mk->($_->{name}, paths => [$_->{file}], size => $_->{size}) } @parts;
    for my $k (0 .. $#parts) { $parts[$k]{snapshot_id} = $comp[$k]{id}; }
    my $commit = $mk->('commit', paths => ['/manifest.json'], size => 100,
        tags => ['time:1700000000', 'parts:' . join('+', map { $_->{name} } @parts)]);
    $commit->{hostname} = 'n1';
    my $manifest = { application => 'proxrest', schema => 1, backup_uuid => $uuid, type => 'qemu', vmid => $id{vmid},
        namespace => 'h1', guest_id => $id{guest}, backup_time => 1700000000, name => undef, source_node => 'n1',
        components => \@parts };
    $repo{$uuid} = { snaps => [@comp, $commit], commit => $commit, comp => \@comp, manifest => $manifest, config => $cfg };
    return $uuid;
}
sub remove_point { delete $repo{ $_[0] } }
sub fake_run {
    my (undef, undef, $args, %opts) = @_;
    my $cmd = $args->[0];
    $calls{$cmd}++;
    if ($cmd eq 'cat') {
        die "repository unavailable\n" if $config_fails;
        return encode_json({ version => 2, id => $REPO });
    }
    if ($cmd eq 'snapshots') {
        my ($want) = "@$args" =~ /backup:([0-9a-f-]{36})/;
        my @all = map { @{ $repo{$_}{snaps} } } grep { !$want || $_ eq $want } sort keys %repo;
        return encode_json(\@all);
    }
    if ($cmd eq 'dump') {
        die "restic dump failed (fatal error): connection reset\n" if $dump_fails;
        my ($id, $path) = @$args[-2, -1];
        my ($r) = grep { grep { $_->{id} eq $id } @{ $_->{snaps} } } values %repo;
        my $out = $path eq '/manifest.json' ? do { my %m = %{ $r->{manifest} }; $m{vmid} += 1 if $reject_vmid; encode_json(\%m) } : $r->{config};
        $opts{outfunc}->($out) if $opts{outfunc};
        return (0, $out, '');
    }
    die "unexpected restic command $cmd\n";
}
no warnings 'redefine';
*PVE::Storage::Custom::ResticPlugin::Restic::run = \&fake_run;

sub reset_repo { %repo = (); %calls = (); ($config_fails, $dump_fails, $reject_vmid) = (0, 0, 0); system('rm', '-rf', "$root/test"); }
sub dumps { $calls{dump} // 0 }
sub entries { opendir(my $d, $dir) or return (); sort grep { /\.json$/ } readdir($d) }
sub rp { my @r = $recovery_points->({}, 'test', @_); return @r }

case 'warm-listing-skips-validation-but-asks-restic-for-membership' => sub {
    reset_repo(); add_point($_) for 1 .. 5;
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 5, 'cold listing returns every point');
    is(dumps(), 10, 'cold listing reads manifest and config for each point');
    is(scalar(@{[entries()]}), 5, 'one cache entry per validated point');
    %calls = ();
    ($p) = rp(use_cache => 1);
    is(scalar(@$p), 5, 'warm listing returns every point');
    is(dumps(), 0, 'warm listing performs no read-back');
    is($calls{snapshots}, 1, 'membership still comes from restic');
    is($calls{cat}, 1, 'repository identity is read again');
};

case 'permissions-and-contents' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    rp(use_cache => 1);
    is(sprintf('%04o', (stat($dir))[2] & 07777), '0700', 'cache directory is root-only');
    is(sprintf('%04o', (stat("$root/test"))[2] & 07777), '0700', 'storage cache directory is root-only');
    for my $e (entries()) {
        is(sprintf('%04o', (stat("$dir/$e"))[2] & 07777), '0600', "$e is 0600");
        like($e, qr/\A[0-9a-f]{64}\.json\z/, 'deterministic hashed file name');
    }
    my @tmp = grep { /^\.tmp/ } do { opendir(my $d, $dir); readdir($d) };
    is(scalar(@tmp), 0, 'no temporary files remain');
    local $/;
    open(my $fh, '<', "$dir/" . (entries())[0]) or die $!;
    my $text = <$fh>;
    unlike($text, qr/qmdump|name: vm|password|secret/i, 'no guest configuration or credentials stored');
    my $e = decode_json($text);
    is_deeply([sort keys %$e], [qw(commit components repo uuid v)], 'only identity fields are stored');
};

case 'membership-change-invalidates' => sub {
    reset_repo(); add_point($_) for 1 .. 3;
    rp(use_cache => 1);
    my $uuid = uuid(2);
    my $old = $repo{$uuid}{comp}[1]{id};
    # the same recovery point re-published with different component snapshots
    remove_point($uuid); add_point(2);
    isnt($repo{$uuid}{comp}[1]{id}, $old, 'component snapshot ID changed');
    %calls = ();
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 3, 'all points still listed');
    is(dumps(), 2, 'only the changed point is validated again');
    is(scalar(@{[entries()]}), 3, 'the obsolete entry was removed');
    # a component disappears: the point is no longer valid, and the old entry cannot vouch for it
    splice(@{ $repo{$uuid}{snaps} }, 0, 1);
    %calls = ();
    ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'point with missing component not listed');
    is(scalar(@{[entries()]}), 2, 'its entry is swept');
};

case 'vanished-points-and-filtered-sweep' => sub {
    reset_repo(); add_point($_) for 1 .. 3;
    rp(use_cache => 1);
    remove_point(uuid(1));
    rp(use_cache => 1, uuid => uuid(2));
    is(scalar(@{[entries()]}), 3, 'a listing filtered to one backup leaves other entries alone');
    rp(use_cache => 1);
    is(scalar(@{[entries()]}), 2, 'a full listing removes the vanished point');
    rp(use_cache => 1, vmid => 999);
    is(scalar(@{[entries()]}), 2, 'a vmid-filtered browse does not drop other points');
};

case 'repository-identity-is-part-of-the-key' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    rp(use_cache => 1);
    local $REPO = 'b' x 64;
    %calls = ();
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'points listed');
    is(dumps(), 4, 'a different repository ID never reuses entries');
    is(scalar(@{[entries()]}), 2, 'entries of the old repository were removed');
};

case 'malformed-entries-are-misses' => sub {
    reset_repo(); add_point($_) for 1 .. 6;
    rp(use_cache => 1);
    my @e = entries();
    my $path = sub { "$dir/$_[0]" };
    open(my $w, '>', $path->($e[0])) or die; print $w "{not json"; close $w;
    open($w, '>', $path->($e[1])) or die; close $w;
    open($w, '>', $path->($e[2])) or die; print $w '{"v":1,"repo":"x"}'; close $w;
    open($w, '>', $path->($e[3])) or die; print $w '[1,2,3]'; close $w;
    chmod(0644, $path->($e[4]));
    unlink($path->($e[5])); symlink('/etc/hostname', $path->($e[5]));
    %calls = ();
    my ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 6, 'every point is still listed');
    is(scalar(@$rej), 0, 'nothing is rejected because of the cache');
    is(dumps(), 12, 'all six damaged entries were revalidated');
    is(scalar(@{[entries()]}), 6, 'entries rewritten');
    ok(!-l $path->($e[5]), 'symlink replaced by a regular file');
    is(sprintf('%04o', (stat($path->($e[4])))[2] & 07777), '0600', 'permissions restored');
    %calls = ();
    rp(use_cache => 1);
    is(dumps(), 0, 'repaired cache is warm again');
};

case 'unsafe-directory-disables-the-cache-without-failing' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    mkdir("$root/test"); mkdir("$root/elsewhere");
    symlink("$root/elsewhere", "$root/test/catalogue");
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'listing works');
    is(scalar(@{ [glob("$root/elsewhere/*")] }), 0, 'nothing written through a symlinked cache directory');
    unlink("$root/test/catalogue");
    mkdir("$root/test/catalogue", 0755);
    %calls = ();
    ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'listing works with a world-readable cache directory');
    is(scalar(@{[entries()]}), 0, 'untrusted directory is not used');
};

case 'cache-loss-has-no-functional-consequence' => sub {
    reset_repo(); add_point($_) for 1 .. 4;
    my ($before) = rp(use_cache => 1);
    system('rm', '-rf', "$root/test");
    my ($after) = rp(use_cache => 1);
    is_deeply([map { $_->{volname} } @$after], [map { $_->{volname} } @$before], 'identical inventory without the cache');
    ok(defined($find_point->({}, 'test', $after->[0]{volname})), 'restore lookup works without cache');
    system('rm', '-rf', "$root/test");
    ok(!-e "$root/test", 'cache directory removed');
    my $p = $find_point->({}, 'test', $after->[0]{volname});
    is($p->{uuid}, $after->[0]{uuid}, 'find_point recovers without cached state');
};

case 'rejections-and-transient-failures-are-never-cached' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    $reject_vmid = 1;
    my ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 0, 'mismatching manifests are rejected');
    is(scalar(@$rej), 2, 'both reported');
    is(scalar(@{[entries()]}), 0, 'rejections are not cached');
    $reject_vmid = 0;
    ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'the points become valid as soon as the repository does');
    system('rm', '-rf', "$root/test");
    $dump_fails = 1;
    ok(!eval { rp(use_cache => 1); 1 }, 'transient read failure aborts the listing');
    like($@, qr/connection reset/, 'with the real cause');
    is(scalar(@{[entries()]}), 0, 'nothing cached for a transient failure');
    $dump_fails = 0;
    ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'recovers once the repository answers');
};

case 'restore-and-retention-never-trust-the-cache' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    my ($p) = rp(use_cache => 1);
    %calls = ();
    my ($again) = rp();           # retention and deletion call without use_cache
    is(dumps(), 4, 'a call without use_cache validates every point');
    %calls = ();
    my $found = $find_point->({}, 'test', $p->[0]{volname});
    is(dumps(), 2, 'find_point (restore, deletion) validates the point afresh');
    ok($found->{manifest}, 'and returns the manifest');
    # a poisoned entry must not make a bad point acceptable for restore
    $reject_vmid = 1;
    ok(!eval { $find_point->({}, 'test', $p->[0]{volname}); 1 }, 'restore refuses a point that no longer validates');
    my ($listed) = rp(use_cache => 1);
    is(scalar(@$listed), 2, 'browsing may still show it from cache: the listing is advisory only');
};

case 'repository-identity-failure-disables-the-cache' => sub {
    reset_repo(); add_point($_) for 1 .. 2;
    $config_fails = 1;
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 2, 'listing works');
    ok(!-d "$root/test", 'no cache without a repository identity');
};

case 'temporary-file-sweep' => sub {
    reset_repo(); add_point(1);
    rp(use_cache => 1);
    my $old = "$dir/.tmp.1.2"; my $young = "$dir/.tmp.3.4";
    for ($old, $young) { open(my $f, '>', $_) or die; close $f; }
    utime(time() - 7200, time() - 7200, $old);
    rp(use_cache => 1);
    ok(!-e $old, 'abandoned temporary file removed');
    ok(-e $young, 'recent temporary file (a concurrent writer) kept');
};

# The repository usage cache was once written into this directory by mistake; an upgrade must clear it.
case 'old-usage-cache-file-is-swept' => sub {
    reset_repo(); add_point(1);
    rp(use_cache => 1);
    open(my $f, '>', "$dir/usage.json") or die; print {$f} '{"key":"x"}'; close $f;
    rp(use_cache => 1);
    ok(!-e "$dir/usage.json", 'leftover usage cache removed from the catalogue directory');
    is(scalar(@{[entries()]}), 1, 'the recovery point entry is untouched');
};

# pvedaemon and vzdump run under `perl -T`; restic output is tainted there. Entries written from tainted
# snapshot IDs once failed with "Insecure dependency in rename" - which only appeared in the real daemon.
case 'writes-under-taint-mode' => sub {
    my $tdir = tempdir(CLEANUP => 1);
    mkdir("$tdir/cache", 0700) or die $!;
    my $script = <<'PERL';
use strict; use warnings;
use Scalar::Util qw(tainted);
use PVE::Storage::Custom::ResticPlugin::Restic;
my $R = 'PVE::Storage::Custom::ResticPlugin::Restic';
my ($dir) = $ARGV[0] =~ m!^(/[\w/.-]+)$! or die "bad dir";
my $t = substr($ENV{PATH}, 0, 0);             # tainted empty string under -T
my $id = sub { ($_[0] x 64) . $t };
my $point = { uuid => 'u' . $t, commit => { id => $id->('a') }, components => { config => { id => $id->('b') } } };
my $repo = $id->('c');
die "test setup: input is not tainted\n" if !tainted($repo) || !tainted($point->{commit}{id});
{ no warnings 'once'; $PVE::Storage::Custom::ResticPlugin::Restic::CACHE_ROOT = $dir; }
my $made = $R->can('cache_dir')->('store' . $t, 1);
print "created=", (defined($made) && -d $made ? 1 : 0), "\n";
my $failure = $R->can('cache_store')->($dir, $repo, $point);
die "store failed: $failure\n" if defined($failure);
print "key-tainted=", (tainted($R->can('cache_key')->($repo, $point)) ? 1 : 0), "\n";
print "hit=", $R->can('cache_lookup')->($dir, $repo, $point), "\n";
$R->can('cache_sweep')->($dir, $repo, {}, 'other' . $t);   # other backup, tainted filter: entry is kept
print "kept=", scalar(@{[glob("$dir/*.json")]}), "\n";
$R->can('cache_sweep')->($dir, $repo, {}, undef);      # full sweep: obsolete entry removed
print "left=", scalar(@{[glob("$dir/*.json")]}), "\n";
PERL
    my @inc = map { ('-I', $_) } grep { !ref($_) && m!^/! } map { m!^/! ? $_ : "$FindBin::Bin/../../$_" } @INC;
    open(my $fh, '-|', $^X, '-T', @inc, '-e', $script, "$tdir/cache") or die "cannot run perl -T: $!";
    my $out = do { local $/; <$fh> };
    close($fh);
    is($?, 0, 'cache store and lookup succeed under taint mode');
    like($out, qr/key-tainted=0/, 'the file name derived from tainted input is explicitly untainted');
    like($out, qr/hit=1/, 'and the entry is found again');
    like($out, qr/kept=1/, 'a sweep filtered to another backup keeps the entry');
    like($out, qr/created=1/, 'the cache directory is created from a tainted storage ID');
    like($out, qr/left=0/, 'a full sweep under taint mode removes the obsolete entry');
};

# ---- batch validation through one mount (the mount itself is faked; real mounts: 98-batch-mount.sh) ----
{
    package FakeMount; use JSON;
    our ($opened, $closed, $reads, %fallback_path, $fail_open);
    sub reset { ($opened, $closed, $reads, %fallback_path, $fail_open) = (0, 0, 0); }
    sub opener {
        die "no FUSE here\n" if $fail_open;
        $opened++;
        return bless {}, 'FakeMount';
    }
    sub read {
        my ($self, $snap, $path, $fallback) = @_;
        $reads++;
        return $fallback->() if $fallback_path{$path};
        my ($r) = grep { grep { $_->{id} eq $snap->{id} } @{ $_->{snaps} } } values %repo;
        my $out = $path eq '/manifest.json' ? do { my %m = %{ $r->{manifest} }; $m{vmid} += 1 if $reject_vmid; encode_json(\%m) } : $r->{config};
        return ($out, undef);
    }
    sub close { $closed++ }
}
*PVE::Storage::Custom::ResticPlugin::Restic::catalogue_mount_open = \&FakeMount::opener;

case 'cold-listing-uses-one-mount-and-no-dumps' => sub {
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 6;
    my ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 6, 'all points listed');
    is(scalar(@$rej), 0, 'none rejected');
    is($FakeMount::opened, 1, 'one mount for the whole listing');
    is($FakeMount::closed, 1, 'and it was closed');
    is(dumps(), 0, 'no per-file restic dump');
    is($FakeMount::reads, 12, 'manifest and config of every point read from the mount');
    is(scalar(@{[entries()]}), 6, 'results are cached as usual');
    FakeMount::reset();
    ($p) = rp(use_cache => 1);
    is($FakeMount::opened, 0, 'a warm listing opens no mount');
};

case 'batch-threshold-and-authoritative-paths' => sub {
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 2;
    rp(use_cache => 1);
    is($FakeMount::opened, 0, 'two uncached points are validated one by one');
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 6;
    my ($p) = rp();
    is(scalar(@$p), 6, 'retention-style listing works');
    is($FakeMount::opened, 0, 'listing without use_cache never mounts');
    is(dumps(), 12, 'and validates with restic dump');
    FakeMount::reset(); %calls = ();
    $find_point->({}, 'test', $p->[0]{volname});
    is($FakeMount::opened, 0, 'restore lookup never mounts');
};

case 'batch-rejects-like-serial-validation' => sub {
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 5;
    $reject_vmid = 1;   # every manifest now disagrees with its commit
    my ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 0, 'malformed manifests are not listed');
    is(scalar(@$rej), 5, 'each is rejected with a reason');
    like($rej->[0]{reason}, qr/manifest 'vmid'/, 'same reason as serial validation');
    is(scalar(@{[entries()]}), 0, 'rejections are not cached');
    is($FakeMount::closed, 1, 'mount closed');
    $reject_vmid = 0;
    # a component that vanished is a membership fact decided before any mount is needed
    add_point(9); splice(@{ $repo{ uuid(9) }{snaps} }, 0, 1);
    ($p, $rej) = rp(use_cache => 1);
    is(scalar(@$p), 5, 'valid points listed');
    ok((grep { $_->{reason} =~ /missing component 'config'/ } @$rej), 'missing component reported');
};

case 'mount-problems-fall-back-to-dump' => sub {
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 4;
    %FakeMount::fallback_path = ('/qemu-server.conf' => 1);
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 4, 'unreadable-from-mount files are read with dump');
    is(dumps(), 4, 'one dump per fallback file');
    system('rm', '-rf', "$root/test"); FakeMount::reset(); %calls = ();
    $FakeMount::fail_open = 1;
    my @warn; local $SIG{__WARN__} = sub { push @warn, @_ };
    ($p) = rp(use_cache => 1);
    is(scalar(@$p), 4, 'listing works when no mount can be made');
    is(dumps(), 8, 'by validating one at a time');
    like("@warn", qr/batch validation unavailable.*no FUSE/s, 'and says so');
};

case 'transient-failure-during-batch-closes-the-mount' => sub {
    reset_repo(); FakeMount::reset(); add_point($_) for 1 .. 4;
    %FakeMount::fallback_path = ('/manifest.json' => 1);
    $dump_fails = 1;
    ok(!eval { rp(use_cache => 1); 1 }, 'listing aborts on a transient read failure');
    like($@, qr/connection reset/, 'with the real cause');
    is($FakeMount::closed, 1, 'the mount was closed before the error propagated');
    is(scalar(@{[entries()]}), 0, 'nothing cached');
    $dump_fails = 0; %FakeMount::fallback_path = (); FakeMount::reset();
    my ($p) = rp(use_cache => 1);
    is(scalar(@$p), 4, 'recovers once the repository answers');
};
