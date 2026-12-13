#!/usr/bin/perl
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP;
use lib "$FindBin::Bin/../support";
use ProxTest;

my $ROOT = "$FindBin::Bin/../..";

sub write_file {
    my ($path, $content) = @_;
    open my $file, '>', $path or die "$path: $!";
    print {$file} $content;
    close $file or die "$path: $!";
}

sub slurp {
    my ($path) = @_;
    open my $file, '<', $path or return '';
    local $/;
    return <$file> // '';
}

sub release {
    my ($tag, $published_at, @assets) = @_;
    return {
        tag_name => $tag,
        published_at => $published_at,
        prerelease => ($tag =~ /-beta/ ? JSON::PP::true : JSON::PP::false),
        assets => [map { { name => $_, state => 'uploaded' } } @assets],
    };
}

my @assets = qw(pve-restic.deb SHA256SUMS);
my $beta = release('v1.2.4-beta1', '2026-12-02T01:00:00Z', @assets);

# A stub bin dir (curl/id/apt-get/dpkg-deb, optionally the fleecing helper)
# plus the downloadable package/checksum fixtures the stub curl serves.
sub stub_dir {
    my (%o) = @_;
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/releases.json", encode_json($o{releases} // [$beta]));
    write_file("$dir/pve-restic.deb", $o{tamper} ? 'damaged package' : 'test package');
    write_file("$dir/SHA256SUMS", sha256_hex('test package') . "  pve-restic.deb\n");
    write_file("$dir/id", "#!/bin/sh\necho 0\n");
    if ($o{apt_fail}) {
        write_file("$dir/apt-get", "#!/bin/sh\necho 'E: Could not get lock /var/lib/dpkg/lock-frontend' >&2\nexit 100\n");
    } else {
        write_file("$dir/apt-get", <<'SH');
#!/bin/sh
set -eu
# Every call must wait for a held lock instead of failing on it.
[ "$1" = -o ] && [ "$2" = DPkg::Lock::Timeout=120 ] || { echo "No lock wait: $*" >&2; exit 1; }
shift 2
case "$*" in
    update) touch "$FIXTURE_DIR/apt-called" ;;
    'install -y ./pve-restic.deb')
        [ -f "$FIXTURE_DIR/apt-called" ] && [ -f ./pve-restic.deb ] || exit 1
        { printf 'frontend=%s tty=' "${DEBIAN_FRONTEND:-}"; [ -t 0 ] && echo yes || echo no; } >> "$FIXTURE_DIR/apt-install" ;;
    *) exit 1 ;;
esac
SH
    }
    write_file("$dir/curl", <<'SH');
#!/bin/sh
set -eu
until [ "$#" -eq 1 ]; do
    if [ "$1" = -o ]; then
        output=$2
        shift
    fi
    shift
done
case "$1" in
    'https://api.github.com/repos/dellarb/proxrest/releases?per_page=100&page=1')
        cat "$FIXTURE_DIR/releases.json" ;;
    https://github.com/dellarb/proxrest/releases/download/v1.2.4-beta1/pve-restic.deb|\
    https://github.com/dellarb/proxrest/releases/download/v1.2.4-beta1/SHA256SUMS)
        cp "$FIXTURE_DIR/${1##*/}" "$output" ;;
    *) echo "Unexpected download: $1" >&2; exit 1 ;;
esac
SH
    # The matching-package check: by default no debconf template member and a
    # payload carrying the fleecing helper; FAKE_TEMPLATES=1 flips the first.
    # FAKE_LONG_LISTING=1: helper first, then >64KiB of filler (more than a pipe
    # buffer), so a consumer leaving early SIGPIPEs the producer, which then
    # reports it the way dpkg-deb reports its killed tar subprocess.
    write_file("$dir/dpkg-deb", <<'SH');
#!/bin/sh
case "$1" in
    -I) [ "${FAKE_TEMPLATES:-0}" = 1 ] && exit 0 || exit 1 ;;
    -c)
        if [ "${FAKE_LONG_LISTING:-0}" = 1 ]; then
            awk 'BEGIN { print "./usr/lib/pve-restic/fleecing"; for (i = 0; i < 5000; i++) print "./usr/share/doc/pve-restic/filler-" i }'
            rc=$?
            [ "$rc" -eq 0 ] || { printf '%s\n' 'dpkg-deb: error: tar subprocess was killed by signal (Broken pipe)' >&2; exit "$rc"; }
        else
            printf './usr/lib/pve-restic/fleecing\n'
        fi ;;
    *) exit 1 ;;
esac
SH
    if ($o{helper}) {
        write_file("$dir/helper", <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$FIXTURE_DIR/helper-calls"
exit 0
SH
    }
    chmod 0755, map { "$dir/$_" } grep { -e "$dir/$_" } qw(curl id apt-get dpkg-deb helper);
    return $dir;
}

sub install_with {
    my ($o, @releases) = @_;
    my $dir = stub_dir(%$o, releases => \@releases);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{FAKE_TEMPLATES} = $o->{templates} ? 1 : 0;
    my $status = system('sh', '-c', 'cat "$1" | sh', 'sh', "$ROOT/install.sh");
    return ($status, -e "$dir/apt-called" ? 1 : 0);
}

case 'highest-published-installable-release' => sub {
    my $stable = release('v1.2.3', '2026-12-01T01:00:00Z', @assets);
    my $incomplete = release('v1.2.4-beta2', '2026-12-03T01:00:00Z', $assets[0]);
    my $draft = release('v1.2.4-beta3', '2026-12-04T01:00:00Z', @assets);
    $draft->{draft} = JSON::PP::true;
    is_deeply([install_with({}, $stable, $incomplete, $draft, $beta)], [0, 1],
        'selects the newest complete published release, refreshes APT and installs its package');
};

case 'rejects-bad-checksum-and-missing-release' => sub {
    for my $releases ([$beta], []) {
        my ($status, $apt_called) = install_with({ tamper => 1 }, @$releases);
        isnt($status, 0, 'installer exits with an error');
        is($apt_called, 0, 'APT was never called');
    }
};

# The installer on main and the latest published package can differ during the
# window before a matching release is published; the installer must refuse the
# mismatched (pre-dating) package instead of installing it.
case 'rejects-package-that-predates-the-installer' => sub {
    my ($status, $apt_called) = install_with({ templates => 1 }, $beta);
    isnt($status, 0, 'installer exits with an error for a package still shipping a debconf template');
    is($apt_called, 0, 'APT was never called');
};

# grep -q on the package listing used to close the pipe at the first match
# (line 5 of 34), printing a SIGPIPE error on a successful install.
case 'long-package-listing-consumed-without-broken-pipe' => sub {
    my $dir = stub_dir();
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{FAKE_LONG_LISTING} = 1;

    my $output = `sh "$ROOT/install.sh" 2>&1`;
    my $status = $? >> 8;
    is($status, 0, 'installer succeeds when the fleecing helper is an early line of a long listing');
    unlike($output, qr/Broken pipe/, 'consuming the listing prints no SIGPIPE error');
    is(-e "$dir/apt-called" ? 1 : 0, 1, 'APT was called');
};

case 'held-apt-lock-explains-rerun-is-safe' => sub {
    my $dir = stub_dir(apt_fail => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;

    my $output = `sh "$ROOT/install.sh" 2>&1`;
    my $status = $? >> 8;
    isnt($status, 0, 'installer exits with an error when APT cannot run');
    like($output, qr/re-running this installer is safe/i,
        'the failure tells the operator that re-running is safe');
};

# Run the installer attached to a pseudo-terminal (script(1)), so /dev/tty
# exists, with stubbed downloads/APT/helper. The helper stub records every
# call, so a case can prove installation never touches it (and so never
# modifies /etc/vzdump.conf). Returns what the run produced.
sub install_in_terminal {
    my (%o) = @_;
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PVE_RESTIC_FLEECING_HELPER} = "$dir/helper";
    local $ENV{DEBIAN_FRONTEND} = $o{frontend} // '';
    delete $ENV{DEBIAN_FRONTEND} if !defined $o{frontend};
    write_file("$dir/input", $o{input} // '');
    my $status = system("script -qec '/bin/sh $ROOT/install.sh' /dev/null < '$dir/input' > '$dir/output' 2>&1");
    return ($status >> 8, slurp("$dir/output"), slurp("$dir/helper-calls"), slurp("$dir/apt-install"));
}

sub have_script {
    return system('/bin/sh', '-c', 'command -v script >/dev/null 2>&1') == 0;
}

# Installation asks zero questions by default, even with a terminal and no
# DEBIAN_FRONTEND set: the package install runs noninteractively away from
# the terminal, the fleecing helper is never called, and the success message
# points at the Proxmox UI instead of prompting.
case 'terminal-install-is-noninteractive-and-never-configures-fleecing' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls, $apt) = install_in_terminal(input => "tank\n");
    is($status, 0, 'the install succeeds with a terminal attached');
    like($apt, qr/frontend=noninteractive tty=no/,
        'the package install runs noninteractively with stdin away from the terminal by default');
    is($calls, '', 'the fleecing helper is never called, so installation cannot modify /etc/vzdump.conf');
    like($out, qr/installed successfully/, 'a successful installation message is printed');
    like($out, qr/Datacenter.*Storage.*Add.*Restic/s,
        'the success message directs users to Datacenter → Storage → Add → Restic');
    like($out, qr/VM backup jobs require fleecing to be enabled under Advanced/,
        'the success message explains that VM backup jobs require fleecing under Advanced');
    unlike($out, qr/Choose the storage|Storage id/, 'no fleecing prompt is shown');
};

# An explicitly noninteractive install behaves the same way.
case 'noninteractive-frontend-still-never-prompts' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls, $apt) = install_in_terminal(
        frontend => 'noninteractive', input => "tank\n");
    is($status, 0, 'the unattended install succeeds');
    like($apt, qr/frontend=noninteractive tty=no/,
        'the package install runs noninteractively with stdin away from the terminal');
    is($calls, '', 'the fleecing helper is never called');
    like($out, qr/Datacenter.*Storage.*Add.*Restic/s, 'the success message still directs users to the Proxmox UI');
};
