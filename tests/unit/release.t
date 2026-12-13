#!/usr/bin/perl
# Unit tests for the release tooling: tag -> Debian version, changelog gate, release notes, and the package build.
#
# Runs off a PVE host: the release scripts only need a POSIX shell, plus dpkg-deb for the packaging case.
use strict;
use warnings;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../support";
use ProxTest;

my $ROOT = "$FindBin::Bin/../..";

sub write_file {
    my ($path, $content) = @_;
    open my $file, '>', $path or die "$path: $!";
    print {$file} $content;
    close $file or die "$path: $!";
}

# run <script> [args...] -> (exit status, stdout and stderr merged); the output explains any failure
sub run {
    my (@cmd) = @_;
    return run_umask(undef, @cmd);
}

# run_umask <umask> <script> [args...] -> as run(), with the child's umask set first
sub run_umask {
    my ($umask, @cmd) = @_;
    my $dir = tempdir(CLEANUP => 1);
    my ($out, $err) = ("$dir/out", "$dir/err");
    my $pid = fork // die "fork: $!";
    if (!$pid) {
        umask $umask if defined $umask;
        open STDOUT, '>', $out or die "$out: $!";
        open STDERR, '>', $err or die "$err: $!";
        exec @cmd;
        exit 127;
    }
    waitpid $pid, 0;
    my $status = $? >> 8;
    return ($status, slurp($out) . slurp($err));
}

sub slurp {
    my $path = shift;
    open my $fh, '<', $path or return '';
    return do { local $/; <$fh> } // '';
}

sub has_dpkg_deb {
    return $ENV{PROXTEST_NO_DPKG} ? 0 : scalar grep { -x "$_/dpkg-deb" } split /:/, $ENV{PATH} // '';
}

my @valid = (
    ['v0.1.0', '0.1.0'],
    ['v1.2.3', '1.2.3'],
    ['v0.1.0-beta1', '0.1.0~beta1'],
    ['v1.2.3-beta12', '1.2.3~beta12'],
    ['v10.20.30-beta2', '10.20.30~beta2'],
);
my @invalid = qw(v0.1 v1.2.3-rc1 v1.2.3-beta0 v1.2.3-beta01 v1.2.3-beta1x 0.1.0 v vX.Y.Z v1.2.3-);

case 'tag-to-debian-version' => sub {
    for my $pair (@valid) {
        my ($status, $out) = run("$ROOT/packaging/release-version.sh", $pair->[0]);
        is($status, 0, "$pair->[0] is accepted");
        is($out, "$pair->[1]\n", "$pair->[0] maps to $pair->[1]");
    }
    for my $tag (@invalid) {
        my ($status, $out) = run("$ROOT/packaging/release-version.sh", $tag);
        isnt($status, 0, "'$tag' is rejected");
        like($out, qr/expected a tag like v1\.2\.3/, "'$tag' error names the accepted forms");
    }
    my ($status) = run("$ROOT/packaging/release-version.sh");
    isnt($status, 0, 'a missing tag is rejected');
};

case 'prerelease-sorts-before-final' => sub {
    my ($s1, $beta) = run("$ROOT/packaging/release-version.sh", 'v1.2.3-beta2');
    my ($s2, $final) = run("$ROOT/packaging/release-version.sh", 'v1.2.3');
    chomp($beta, $final);
    is(dpkg_compare($beta, $final), -1, "$beta sorts before $final for APT");
    my ($s3, $beta1) = run("$ROOT/packaging/release-version.sh", 'v1.2.3-beta1');
    chomp $beta1;
    is(dpkg_compare($beta1, $beta), -1, "$beta1 sorts before $beta");
    is(dpkg_compare('1.2.3~beta2', '1.2.2'), 1, 'a beta of the next version upgrades past the previous release');
};

case 'changelog-gates-the-release' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $log = "$dir/CHANGELOG.md";
    write_file($log, <<'MD');
# Changelog

## Unreleased

- Not released yet.

## 1.2.3~beta1

- Beta change one.
- Beta change two.

## 1.2.2

- Older change.
MD
    local $ENV{CHANGELOG} = $log;

    my ($status, $out) = run("$ROOT/packaging/release-notes.sh", '--check', 'v1.2.3-beta1');
    is($status, 0, 'a documented tag passes the gate');
    like($out, qr/documents 1\.2\.3~beta1 \(2 bullet/, 'the gate reports the bullet count');

    for my $tag (qw(v1.2.3 v1.2.4)) {
        my ($bad, $why) = run("$ROOT/packaging/release-notes.sh", '--check', $tag);
        isnt($bad, 0, "$tag without its own section fails the gate");
        like($why, qr/no release notes/, "$tag failure explains what is missing");
    }

    my ($unreleased) = run("$ROOT/packaging/release-notes.sh", '--check', 'v0.0.1');
    isnt($unreleased, 0, 'the Unreleased section never satisfies a tag');
};

case 'release-notes-are-the-changelog-section' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $log = "$dir/CHANGELOG.md";
    write_file($log, <<'MD');
# Changelog

## Unreleased

- Not released yet.

## 1.2.3~beta1

- Beta change one.
- Beta change two.

## 1.2.2

- Older change.
MD
    local $ENV{CHANGELOG} = $log;

    my ($status, $out) = run("$ROOT/packaging/release-notes.sh", '--notes', 'v1.2.3-beta1');
    is($status, 0, 'notes are produced');
    is($out, "## 1.2.3~beta1\n\n- Beta change one.\n- Beta change two.\n", 'only that release, under its heading');

    my ($stable, $older) = run("$ROOT/packaging/release-notes.sh", '--notes', 'v1.2.2');
    is($older, "## 1.2.2\n\n- Older change.\n", 'a stable section has no beta bullets');

    my ($missing, $empty) = run("$ROOT/packaging/release-notes.sh", '--notes', 'v1.2.3');
    is($missing, 0, 'an undocumented version yields empty notes rather than failing');
    is($empty, '', 'nothing is invented for an undocumented version');
    my ($bad) = run("$ROOT/packaging/release-notes.sh", '--notes', 'nonsense');
    isnt($bad, 0, 'a malformed tag is rejected');
};

case 'build-deb-stamps-the-release-version' => sub {
    skip_unless_ok(has_dpkg_deb(), 'build-deb needs dpkg-deb (Debian/Ubuntu), absent here') or return;

    my $dir = tempdir(CLEANUP => 1);
    local $ENV{OUT} = "$dir/out";

    my ($status, $out) = run("$ROOT/packaging/build-deb.sh", '1.2.3~beta1');
    is($status, 0, 'the package builds') or note_t("build output: $out");
    my $deb = "$dir/out/proxrest_1.2.3~beta1_all.deb";
    ok(-s $deb, 'the package is named after the release version');
    like($out, qr/^[0-9a-f]{64}  .*proxrest_1\.2\.3~beta1_all\.deb$/m, 'its checksum is printed');

    my $root = "$dir/out/pkgroot";
    my $control = slurp("$root/DEBIAN/control");
    like($control, qr/^Package: proxrest$/m, 'control carries the renamed package');
    like($control, qr/^Version: 1\.2\.3~beta1$/m, 'control carries the version');
    like($control, qr/^Replaces: pve-restic$/m, 'control replaces the pre-rename package');
    like($control, qr/^Breaks: pve-restic \(<< 1\.2\.3~beta1\)$/m,
        'control breaks the pre-rename package up to this version, so an upgrade removes it');
    like(slurp("$root/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/Provider.pm"),
        qr/^our \$VERSION_STRING = '1\.2\.3~beta1';$/m, 'the provider reports the same version');
    ok(-f "$root/usr/share/doc/proxrest/CHANGELOG.md", 'the changelog travels with the package');
    ok(-x "$root/usr/sbin/proxrest" && !-l "$root/usr/sbin/proxrest", 'the CLI is /usr/sbin/proxrest');
    is(readlink("$root/usr/sbin/pve-restic"), 'proxrest',
        'the former CLI name remains as a symlink alias for existing automation');
    ok(-x "$root/usr/lib/proxrest/fleecing", 'the fleecing helper ships under the new name');
    ok(!-e "$root/usr/lib/pve-restic/fleecing", 'the helper no longer ships under the former name');
    ok(-d "$root/var/cache/pve-restic", 'the runtime cache path keeps its pre-rename name');

    # build-deb accepts any Debian-legal version (maintenance builds use suffixes); it only refuses those.
    for my $bad (qw(v1.2.3 abc 1.2.3~beta1:2)) {
        my ($rejected, $why) = run("$ROOT/packaging/build-deb.sh", $bad);
        isnt($rejected, 0, "'$bad' is refused as a version");
        like($why, qr/version/, "'$bad' failure names the version");
    }
};

case 'build-is-independent-of-the-builders-umask' => sub {
    skip_unless_ok(has_dpkg_deb(), 'build-deb needs dpkg-deb (Debian/Ubuntu), absent here') or return;

    # A looser umask used to leak group-writable modes into the package, so two builders of the same source
    # produced different bytes (and therefore different release checksums).
    my $dir = tempdir(CLEANUP => 1);
    my @sums;
    for my $umask (0022, 0002) {
        local $ENV{OUT} = "$dir/out$umask";
        my ($status, $out) = run_umask($umask, "$ROOT/packaging/build-deb.sh", '1.2.3~beta1');
        is($status, 0, "the package builds under umask $umask") or note_t("build output: $out");
        my ($sum) = $out =~ /^([0-9a-f]{64})  /m;
        ok($sum, 'its checksum is printed') and push @sums, $sum;
    }
    is(scalar @sums, 2, 'both builds produced a package');
    is($sums[0], $sums[1], 'the same source produces identical bytes whatever the umask')
        if @sums == 2;
};

# Debian version order as APT applies it: -1 before, 0 equal, 1 after.
sub dpkg_compare {
    my ($a, $b) = @_;
    return 1 if system('dpkg', '--compare-versions', $a, 'gt', $b) == 0;
    return -1 if system('dpkg', '--compare-versions', $a, 'lt', $b) == 0;
    return 0;
}

sub skip_unless_ok {
    my ($have, $why) = @_;
    note_t("skipped: $why") unless $have;
    return $have;
}

