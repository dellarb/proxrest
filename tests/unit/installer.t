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

my @assets = qw(proxrest.deb SHA256SUMS);
my $beta = release('v1.2.4-beta1', '2026-12-02T01:00:00Z', @assets);

# A stub bin dir (curl/id/apt-get/dpkg-deb, optionally the fleecing helper)
# plus the downloadable package/checksum fixtures the stub curl serves.
sub stub_dir {
    my (%o) = @_;
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/releases.json", encode_json($o{releases} // [$beta]));
    write_file("$dir/proxrest.deb", $o{tamper} ? 'damaged package' : 'test package');
    write_file("$dir/SHA256SUMS", sha256_hex('test package') . "  proxrest.deb\n");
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
    'install -y ./proxrest.deb')
        [ -f "$FIXTURE_DIR/apt-called" ] && [ -f ./proxrest.deb ] || exit 1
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
    https://github.com/dellarb/proxrest/releases/download/v1.2.4-beta1/proxrest.deb|\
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
    -f) printf '%s\n' "${FAKE_CANDIDATE_VERSION:-0.1.0~beta16}" ;;
    -I) [ "${FAKE_TEMPLATES:-0}" = 1 ] && exit 0 || exit 1 ;; 
    -x)
        mkdir -p "$3/usr/lib/proxrest"
        if [ "${FAKE_OLD_PACKAGE:-0}" = 1 ]; then
            printf '%s\n' "my \$action = shift @ARGV;" > "$3/usr/lib/proxrest/fleecing"
        elif [ "${FAKE_UNVERIFIABLE_PACKAGE:-0}" = 1 ]; then
            # setup and jobs are there, but the helper cannot report the registry.
            printf '%s\n' "die unless \$action eq 'setup' || \$action eq 'jobs';" > "$3/usr/lib/proxrest/fleecing"
        else
            printf '%s\n' "die unless \$action eq 'setup';" "die unless \$action eq 'jobs'; # storage-types" > "$3/usr/lib/proxrest/fleecing"
        fi ;;
    -c)
        if [ "${FAKE_LONG_LISTING:-0}" = 1 ]; then
            awk 'BEGIN { print "./usr/lib/proxrest/fleecing"; for (i = 0; i < 5000; i++) print "./usr/share/doc/proxrest/filler-" i }'
            rc=$?
            [ "$rc" -eq 0 ] || { printf '%s\n' 'dpkg-deb: error: tar subprocess was killed by signal (Broken pipe)' >&2; exit "$rc"; }
        else
            printf './usr/lib/proxrest/fleecing\n'
        fi ;;
    *) exit 1 ;;
esac
SH
    if ($o{helper}) {
        # The stub mirrors the real helper's shapes: status reports the fleecing
        # line (rc 0 effective, 1 ineffective, 2 absent), list shows the eligible
        # storages, setup decides the default from those storages without reading
        # stdin (that is the point: unattended installs must end up configured),
        # and jobs reports or clears the per-job overrides Proxmox can only refuse.
        write_file("$dir/helper", <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$FIXTURE_DIR/helper-calls"
case "$1" in
    status)
        if [ -f "$FIXTURE_DIR/fleeced" ]; then
            printf 'fleecing: enabled=1,storage=%s\n' "$(cat "$FIXTURE_DIR/fleeced")"
            exit 0
        fi
        [ -n "${FAKE_FLEECE_LINE:-}" ] && printf '%s\n' "$FAKE_FLEECE_LINE"
        exit "${FAKE_FLEECE_RC:-2}" ;;
    list)
        printf 'local-lvm (10.0 GiB free)\n' ;;
    setup)
        if [ -f "$FIXTURE_DIR/fleeced" ]; then
            printf 'Node-wide fleecing is already configured: fleecing: enabled=1,storage=%s\n' "$(cat "$FIXTURE_DIR/fleeced")"
            exit 0
        fi
        if [ "${FAKE_NO_ELIGIBLE:-0}" = 1 ]; then
            printf 'No local storage is eligible for fleecing, so VM backups cannot run until one exists.\n' >&2
            printf 'Run in a terminal once one exists to list the choices: proxrest fleecing list\n' >&2
            exit 1
        fi
        if [ "${2:-}" = --auto ]; then
            printf 'Fleecing is temporary local storage Proxmox requires for VM backups; a node-wide default also applies to other VM backup destinations unless a job overrides it.\n'
            pick=local-lvm
        else
            printf 'Fleecing is temporary local storage Proxmox requires for VM backups.\n\n' >&2
            printf '  [X] 1  local-lvm (10.0 GiB free)\n  [ ] 2  tank (5.0 GiB free)\n' >&2
            printf 'Press Enter to use local-lvm, or type a number (1-2): ' >&2
            answer=; read -r answer || answer=
            case "$answer" in 2|tank) pick=tank ;; *) pick=local-lvm ;; esac
        fi
        printf 'VM backup fleecing is now configured node-wide: fleecing: enabled=1,storage=%s\n' "$pick"
        printf '%s\n' "$pick" > "$FIXTURE_DIR/fleeced" ;;
    jobs)
        [ "$2" = --fix ] || { printf 'backup-x (storage local-lvm): fleecing 0 - Proxmox refuses VM backups for this job\n'; exit 1; }
        printf '%s\n' "${FAKE_JOBS_REPORT:-No backup job disables fleecing.}" ;;
    storage-types) printf '%s\n' "${FAKE_STORAGE_TYPES:-}"; exit 0 ;;
    configure) exit 0 ;;
    *) exit 1 ;;
esac
SH
    }
    # The helper is also what answers the installer's post-APT check on
    # Proxmox's storage registry; without a working fleecing setup it still
    # does that one thing.
    if (!$o{helper}) {
        write_file("$dir/helper", <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$FIXTURE_DIR/helper-calls"
[ "$1" = storage-types ] && { printf '%s\n' "${FAKE_STORAGE_TYPES:-}"; exit 0; }
exit 2
SH
    }
    # dpkg-query reports proxrest already installed only when a fixture says so.
    write_file("$dir/dpkg-query", <<'SH');
#!/bin/sh
[ -n "${FAKE_INSTALLED_VERSION:-}" ] || exit 1
printf 'installed %s\n' "$FAKE_INSTALLED_VERSION"
SH
    chmod 0755, map { "$dir/$_" } grep { -e "$dir/$_" } qw(curl id apt-get dpkg-deb dpkg-query helper);
    $ENV{FAKE_STORAGE_TYPES} = "dir\nlvm\nlvmthin\nrestic\nzfspool\n";
    return $dir;
}

sub install_with {
    my ($o, @releases) = @_;
    my $dir = stub_dir(%$o, releases => \@releases);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{FAKE_TEMPLATES} = $o->{templates} ? 1 : 0;
    local $ENV{FAKE_OLD_PACKAGE} = $o->{old_package} ? 1 : 0;
    local $ENV{FAKE_UNVERIFIABLE_PACKAGE} = $o->{unverifiable_package} ? 1 : 0;
    # The installed package provides the helper; every stub run gets one, so
    # the post-APT check on Proxmox's storage registry (which the helper
    # answers) runs here too.
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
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

    # A package predating the automatic fleecing setup carries the helper but no
    # setup action; installing it under this installer would leave the node with
    # no node-wide default and no job repair.
    ($status, $apt_called) = install_with({ old_package => 1 }, $beta);
    isnt($status, 0, 'installer exits with an error for a package whose fleecing helper has no setup action');
    is($apt_called, 0, 'APT was never called for the mismatched package either');
};

# The same rule for the post-install verification: a helper that cannot report
# Proxmox's storage registry leaves the install unverifiable.
case 'rejects-package-whose-helper-cannot-report-the-storage-registry' => sub {
    my ($status, $apt_called) = install_with({ unverifiable_package => 1 }, $beta);
    isnt($status, 0, 'installer exits with an error for a package it could not verify');
    is($apt_called, 0, 'APT was never called for that package');
};

# grep -q on the package listing used to close the pipe at the first match
# (line 5 of 34), printing a SIGPIPE error on a successful install.
case 'long-package-listing-consumed-without-broken-pipe' => sub {
    my $dir = stub_dir();
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{FAKE_LONG_LISTING} = 1;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";

    my $output = `sh "$ROOT/install.sh" 2>&1`;
    my $status = $? >> 8;
    is($status, 0, 'installer succeeds when the fleecing helper is an early line of a long listing');
    unlike($output, qr/Broken pipe/, 'consuming the listing prints no SIGPIPE error');
    is(-e "$dir/apt-called" ? 1 : 0, 1, 'APT was called');
    like($output, qr/proxrest installed successfully/, 'without a terminal the completion summary still confirms the install');
    like($output, qr/Node-wide fleecing is not configured/, 'the summary states fleecing is not configured');
    like($output, qr/proxrest fleecing list/, 'the summary names the command that lists the choices');
    like($output, qr/Next step: Datacenter.*Storage.*Add.*Restic/s, 'the summary gives the next step in the Proxmox UI');
};

# A package that installed is not a plugin Proxmox took up: beta11 installed
# cleanly and Proxmox then refused the plugin, so every restic section of
# storage.cfg was skipped as an unsupported type. The installer therefore asks
# Proxmox's own storage registry (read-only, no storage defined or contacted)
# after APT and before it configures fleecing, and never reports success, repairs
# jobs or claims a default when the registry does not list the restic type.
case 'unregistered-plugin-fails-the-install-before-fleecing-is-configured' => sub {
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{FAKE_STORAGE_TYPES} = "dir\nlvm\nlvmthin\nzfspool\n";
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    isnt($? >> 8, 0, 'the installer exits nonzero when Proxmox did not register the restic storage type');
    is(slurp("$dir/helper-calls"), "storage-types\n",
        'only the storage registry is read: no fleecing default is decided and no job is touched');
    unlike($output, qr/fleecing is now configured|No backup job disables fleecing/,
        'the fleecing step never runs');
    unlike($output, qr/proxrest installed successfully/, 'no successful installation is claimed');
    like($output, qr/The package is installed, but its Proxmox storage plugin is not operational/,
        'the error says the package is installed while the plugin is not operational');
    like($output, qr/did not register a "restic" storage type/, 'the error names the missing registration');
    like($output, qr/Registered storage types: dir lvm lvmthin zfspool/,
        'the registry Proxmox did report is shown as the diagnostic');
};

# The healthy shape, with no terminal at all: the installer ends with a node-wide
# default and repaired jobs, without asking anything. That is the requirement -
# Proxmox's own backup-job dialog writes a per-job fleecing override on every save,
# so a prompted default would leave unattended installs (and anyone who pressed
# Enter) with no default and every scheduled VM backup refused.
case 'healthy-plugin-registry-configures-fleecing-without-a-terminal' => sub {
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 0, 'the install succeeds when Proxmox registers the restic storage type');
    is(slurp("$dir/helper-calls"), "storage-types\nsetup --auto\nstatus\njobs --fix\n",
        "the registry is verified, the default decided, then the backup jobs repaired, in that order");
    unlike($output, qr/Registered storage types:/, 'a registered plugin prints no diagnostic');
    like($output, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'the summary confirms the node-wide default that was decided');
    like($output, qr/No backup job disables fleecing/, 'the summary reports the job audit');
    like($output, qr/Next step: Datacenter.*Storage.*Add.*Restic/s,
        'the summary gives the next step in the Proxmox UI');
};

# On a terminal the fleecing storage is offered again, with the recommended one
# already selected: Enter accepts it and the install moves on, without a second
# confirmation and without the operator having to know what fleecing is.
sub install_in_terminal {
    my (%o) = @_;
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{DEBIAN_FRONTEND} = $o{frontend} // '';
    delete $ENV{DEBIAN_FRONTEND} if !defined $o{frontend};
    write_file("$dir/input", $o{input} // '');
    my $status = system("script -qec '/bin/sh $ROOT/install.sh' /dev/null < '$dir/input' > '$dir/output' 2>&1");
    return ($status >> 8, slurp("$dir/output"), slurp("$dir/helper-calls"), slurp("$dir/apt-install"));
}

sub have_script {
    return system('/bin/sh', '-c', 'command -v script >/dev/null 2>&1') == 0;
}

case 'terminal-install-preselects-fleecing-and-enter-accepts-it' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls, $apt) = install_in_terminal(input => "\n");
    is($status, 0, 'the install succeeds with a terminal attached');
    like($apt, qr/frontend=noninteractive tty=no/,
        'the package install itself runs noninteractively with stdin away from the terminal');
    is($calls, "storage-types\nsetup\nstatus\njobs --fix\n",
        'the menu is offered on the terminal instead of the unattended shortcut');
    like($out, qr{\[X\] 1  local-lvm \(10\.0 GiB free\)}, 'the recommended storage is shown pre-selected');
    like($out, qr/Press Enter to use local-lvm/, 'Enter is offered as taking it');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'Enter configures the pre-selected storage without a second confirmation');
};

case 'terminal-install-lets-another-storage-be-chosen' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(input => "2\n");
    is($status, 0, 'the install succeeds');
    is($calls, "storage-types\nsetup\nstatus\njobs --fix\n", 'the menu was offered');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=tank/, 'the chosen storage is configured');
};

case 'noninteractive-frontend-takes-the-recommendation-without-a-menu' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(frontend => 'noninteractive', input => "2\n");
    is($status, 0, 'the unattended install succeeds with a terminal present');
    is($calls, "storage-types\nsetup --auto\nstatus\njobs --fix\n",
        'DEBIAN_FRONTEND=noninteractive skips the menu and takes the recommendation');
    unlike($out, qr/Press Enter/, 'no menu is shown');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'the recommendation is configured');
};

# DEBIAN_FRONTEND=noninteractive changes nothing about the outcome: the package
# install itself runs noninteractively with stdin away from the terminal, and the
# fleecing step afterwards never reads an answer either way.
case 'unattended-install-ends-up-configured-too' => sub {
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{DEBIAN_FRONTEND} = 'noninteractive';
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 0, 'the unattended install succeeds');
    like(slurp("$dir/apt-install"), qr/frontend=noninteractive tty=no/,
        'the package install runs noninteractively with stdin away from the terminal');
    like($output, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'an unattended install ends with the node-wide default set');
};

# An existing effective setting is reported and preserved: the helper decides, the
# installer never overrides a working configuration.
case 'an-existing-effective-setting-is-preserved' => sub {
    my $dir = stub_dir(helper => 1);
    write_file("$dir/fleeced", "tank\n");
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 0, 'the install succeeds');
    like($output, qr/already configured: fleecing: enabled=1,storage=tank/, 'setup reported the existing setting');
    like($output, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=tank/,
        'the summary reports that same setting');
    unlike($output, qr/now configured node-wide/, 'nothing was rewritten');
};

# The repair is part of the install, so a job that the Proxmox UI pinned to
# 'fleecing: 0' is fixed without the operator being told to edit the job.
case 'a-blocked-backup-job-is-repaired-by-the-install' => sub {
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{FAKE_JOBS_REPORT} = 'Cleared the fleecing override on 1 backup job(s): backup-abc';
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 0, 'the install succeeds');
    is(slurp("$dir/helper-calls"), "storage-types\nsetup --auto\nstatus\njobs --fix\n", 'the repair ran as part of the install');
    like($output, qr/Cleared the fleecing override on 1 backup job\(s\): backup-abc/,
        'the summary names the repaired job');
};

# Without an eligible local storage there is nothing to decide, and the install
# says so instead of pretending: VM backups cannot run on such a node.
case 'no-eligible-storage-is-stated-instead-of-claiming-a-default' => sub {
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{FAKE_NO_ELIGIBLE} = 1;
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 0, 'the install itself succeeds');
    unlike($output, qr/Node-wide fleecing is configured:/, 'no default is claimed');
    like($output, qr/Node-wide fleecing is not configured, so VM backups fail until it is/,
        'the summary states the consequence');
    like($output, qr/proxrest fleecing list/, 'the summary names the command that lists the choices');
};

# An update must never silently become a downgrade: APT installs an older local
# package over a newer one without complaint, so re-running the installer on a
# node with a newer (source-built) proxrest would lose it to the latest published
# release. The installer compares versions before APT, refuses that shape, and
# reports an update or a same-version reinstall for the other two.
case 'update-never-downgrades-and-reports-its-shape' => sub {
    my $run = sub {
        my ($installed) = @_;
        my $dir = stub_dir(helper => 1);
        local $ENV{PATH} = "$dir:$ENV{PATH}";
        local $ENV{FIXTURE_DIR} = $dir;
        local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
        local $ENV{FAKE_INSTALLED_VERSION} = $installed;
        my $output = `sh "$ROOT/install.sh" 2>&1`;
        return ($? >> 8, $output, -e "$dir/apt-called" ? 1 : 0);
    };
    my ($status, $output, $apt) = $run->('0.1.0~beta99');
    isnt($status, 0, 'a newer installed package refuses the older published one');
    is($apt, 0, 'APT was never called for the downgrade');
    like($output, qr/0\.1\.0~beta99 is already installed, which is newer than the latest published release \(v1\.2\.4-beta1, 0\.1\.0~beta16\)\. Refusing to downgrade/,
        'the refusal names the installed and candidate versions');

    ($status, $output, $apt) = $run->('0.1.0~beta14');
    is($status, 0, 'an older installed package updates to the published one');
    is($apt, 1, 'APT installs the update');
    like($output, qr/Updating proxrest 0\.1\.0~beta14 to 0\.1\.0~beta16/,
        'the update is reported as an update');

    ($status, $output, $apt) = $run->('0.1.0~beta16');
    is($status, 0, 'the same version reinstalls');
    is($apt, 1, 'APT reinstalls the same version (which reruns the postinst)');
    like($output, qr/proxrest 0\.1\.0~beta16 is already installed; reinstalling the same version/,
        'a same-version rerun says so instead of claiming an update');
};

case 'held-apt-lock-explains-rerun-is-safe' => sub {
    my $dir = stub_dir(apt_fail => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";

    my $output = `sh "$ROOT/install.sh" 2>&1`;
    my $status = $? >> 8;
    isnt($status, 0, 'installer exits with an error when APT cannot run');
    like($output, qr/re-running this installer is safe/i,
        'the failure tells the operator that re-running is safe');
};
