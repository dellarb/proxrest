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
    -I) [ "${FAKE_TEMPLATES:-0}" = 1 ] && exit 0 || exit 1 ;;
    -x)
        mkdir -p "$3/usr/lib/proxrest"
        if [ "${FAKE_OLD_PACKAGE:-0}" = 1 ]; then
            printf '%s\n' "my \$action = shift @ARGV;" > "$3/usr/lib/proxrest/fleecing"
        elif [ "${FAKE_UNVERIFIABLE_PACKAGE:-0}" = 1 ]; then
            # The picker is there, but the helper cannot report the registry.
            printf '%s\n' "die unless \$action eq 'setup';" > "$3/usr/lib/proxrest/fleecing"
        else
            printf '%s\n' "die unless \$action eq 'setup'; # storage-types" > "$3/usr/lib/proxrest/fleecing"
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
        # The stub mirrors the real helper's shapes: status reports the
        # fleecing line (rc 0 effective, 1 ineffective, 2 absent, or the
        # storage its setup picked), list shows the eligible storages, and
        # setup reads one answer from stdin (the installer puts it on the
        # terminal) and records the pick.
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
        if [ "${FAKE_FLEECE_SINGLE:-0}" = 1 ]; then
            printf 'local-lvm (10.0 GiB free)\n'
        else
            printf 'local-lvm (10.0 GiB free)\ntank (5.0 GiB free)\n'
        fi ;;
    setup)
        printf 'Fleecing is temporary local storage Proxmox requires for VM backups.\n' >&2
        [ "${FAKE_FLEECE_RC:-2}" = 1 ] && [ -n "${FAKE_FLEECE_LINE:-}" ] && printf 'The existing fleecing setting does not enable a storage (%s); choosing a storage below replaces it.\n' "$FAKE_FLEECE_LINE" >&2
        if [ "${FAKE_FLEECE_SINGLE:-0}" = 1 ]; then
            printf 'Only one local storage is eligible for fleecing: local-lvm (10.0 GiB free) - the recommended default.\n' >&2
            printf 'Use local-lvm as the node-wide fleecing default? [Y/n] ' >&2
            answer=-; read -r answer || answer=-
            case "$answer" in
                ''|y|Y|yes|YES) printf 'local-lvm\n' > "$FIXTURE_DIR/fleeced" ;;
                *) printf 'Skipped: manual VM backups will fail without a node-wide fleecing default.\nRun in a terminal to choose interactively: proxrest fleecing setup\n' >&2 ;;
            esac
        else
            printf 'Choose the storage Proxmox uses as the temporary fleecing area for VM backups:\n\n' >&2
            printf "   (1)  local-lvm (10.0 GiB free)\n   (2)  tank (5.0 GiB free)\n   (0)  skip for now\n" >&2
            printf 'Storage id (or - to skip): ' >&2
            answer=-; read -r answer || answer=-
            case "$answer" in
                ''|-) printf 'Skipped: manual VM backups will fail without a node-wide fleecing default.\nRun in a terminal to choose interactively: proxrest fleecing setup\n' >&2 ;;
                *) printf '%s\n' "$answer" > "$FIXTURE_DIR/fleeced" ;;
            esac
        fi ;;
    storage-types) printf '%s\n' "${FAKE_STORAGE_TYPES:-}"; exit 0 ;;
    configure) exit 0 ;;
    *) exit 1 ;;
esac
SH
    }
    # The helper is also what answers the installer's post-APT check on
    # Proxmox's storage registry; without the fleecing picker it still does
    # that one thing.
    if (!$o{helper}) {
        write_file("$dir/helper", <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$FIXTURE_DIR/helper-calls"
[ "$1" = storage-types ] && { printf '%s\n' "${FAKE_STORAGE_TYPES:-}"; exit 0; }
exit 2
SH
    }
    chmod 0755, map { "$dir/$_" } grep { -e "$dir/$_" } qw(curl id apt-get dpkg-deb helper);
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

    # A package predating the interactive picker carries the helper but no
    # setup action; installing it under this installer would strand the
    # operator at a picker the installed helper cannot run.
    ($status, $apt_called) = install_with({ old_package => 1 }, $beta);
    isnt($status, 0, 'installer exits with an error for a package whose fleecing helper has no interactive setup');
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
    like($output, qr/Run in a terminal to choose interactively: proxrest fleecing setup/,
        'the summary names the command that brings the interactive picker back in a terminal');
    like($output, qr/Next step: Datacenter.*Storage.*Add.*Restic/s, 'the summary gives the next step in the Proxmox UI');
};

# A package that installed is not a plugin Proxmox took up: beta11 installed
# cleanly and Proxmox then refused the plugin, so every restic section of
# storage.cfg was skipped as an unsupported type. The installer therefore asks
# Proxmox's own storage registry (read-only, no storage defined or contacted)
# after APT and before it offers fleecing, and never reports success or prompts
# when the registry does not list the restic type.
case 'unregistered-plugin-fails-the-install-before-fleecing-is-offered' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(
        storage_types => "dir\nlvm\nlvmthin\nzfspool\n", input => "tank\n");
    isnt($status, 0, 'the installer exits nonzero when Proxmox did not register the restic storage type');
    is($calls, "storage-types\n", 'only the storage registry is read; no fleecing picker and no status call');
    unlike($out, qr/Choose the storage|Storage id|Use local-lvm as/, 'fleecing is never offered');
    unlike($out, qr/proxrest installed successfully/, 'no successful installation is claimed');
    like($out, qr/The package is installed, but its Proxmox storage plugin is not operational/,
        'the error says the package is installed while the plugin is not operational');
    like($out, qr/did not register a "restic" storage type/, 'the error names the missing registration');
    like($out, qr/Registered storage types: dir lvm lvmthin zfspool/,
        'the registry Proxmox did report is shown as the diagnostic');
};

case 'healthy-plugin-registry-installs-and-still-offers-fleecing' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    # A fresh node with no configured restic repository is the normal case: the
    # registry is asked, and nothing else about storage needs to exist.
    my ($status, $out, $calls) = install_in_terminal(input => "tank\n");
    is($status, 0, 'the install succeeds when Proxmox registers the restic storage type');
    like($calls, qr/\Astorage-types\n/, 'the storage registry is the first thing asked, right after APT');
    unlike($out, qr/Registered storage types:/, 'a registered plugin prints no diagnostic');
    like($out, qr/Choose the storage/, 'fleecing is still offered afterwards');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=tank/,
        'the chosen fleecing storage is confirmed');
    like($out, qr/proxrest installed successfully/, 'the completion summary still confirms the installation');
};

# The same refusal without a terminal, and without the picker: the check is
# unconditional, so an unattended install cannot report success either.
case 'unregistered-plugin-is-refused-unattended' => sub {
    my $dir = stub_dir();
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{DEBIAN_FRONTEND} = 'noninteractive';
    local $ENV{FAKE_STORAGE_TYPES} = "dir\nlvm\n";
    my $output = `sh "$ROOT/install.sh" 2>&1`;
    is($? >> 8, 1, 'the unattended install exits nonzero when the plugin is not registered');
    like($output, qr/The package is installed, but its Proxmox storage plugin is not operational/,
        'the unattended failure names the unoperational plugin too');
    unlike($output, qr/proxrest installed successfully/, 'no successful installation is claimed');
    is(slurp("$dir/helper-calls"), "storage-types\n", 'the picker never ran');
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

# Run the installer attached to a pseudo-terminal (script(1)), so /dev/tty
# exists, with stubbed downloads/APT/helper. The helper stub records every
# call, so a case can prove what the installer asked it (status/setup) and
# when. Returns what the run produced.
sub install_in_terminal {
    my (%o) = @_;
    my $dir = stub_dir(helper => 1);
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local $ENV{FIXTURE_DIR} = $dir;
    local $ENV{PROXREST_FLEECING_HELPER} = "$dir/helper";
    local $ENV{FAKE_FLEECE_RC} = $o{fleece_rc} // 2;
    local $ENV{FAKE_FLEECE_LINE} = $o{fleece_line} // '';
    local $ENV{FAKE_STORAGE_TYPES} = $o{storage_types}
        // "dir\nlvm\nlvmthin\nrestic\nzfspool\n";
    local $ENV{FAKE_FLEECE_SINGLE} = $o{single} ? 1 : 0;
    local $ENV{FAKE_OLD_PACKAGE} = 0;
    local $ENV{DEBIAN_FRONTEND} = $o{frontend} // '';
    delete $ENV{DEBIAN_FRONTEND} if !defined $o{frontend};
    write_file("$dir/input", $o{input} // '');
    my $status = system("script -qec '/bin/sh $ROOT/install.sh' /dev/null < '$dir/input' > '$dir/output' 2>&1");
    return ($status >> 8, slurp("$dir/output"), slurp("$dir/helper-calls"), slurp("$dir/apt-install"));
}

sub have_script {
    return system('/bin/sh', '-c', 'command -v script >/dev/null 2>&1') == 0;
}

# With a terminal the installer offers the fleecing choice only after the
# (noninteractive, lock-free) package install, through the helper's picker,
# and the completion summary confirms what was chosen.
case 'terminal-install-offers-fleecing-after-apt-and-summary-confirms-the-choice' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls, $apt) = install_in_terminal(input => "tank\n");
    is($status, 0, 'the install succeeds with a terminal attached');
    like($apt, qr/frontend=noninteractive tty=no/,
        'the package install itself runs noninteractively with stdin away from the terminal');
    is($calls, "storage-types\nstatus\nsetup\nstatus\n",
        "the registry is read after APT, then the helper's status, then the picker, then the summary");
    like($out, qr/Choose the storage/, 'the eligible storages are offered');
    like($out, qr/tank \(5.0 GiB free\)/, 'the choices include available capacity');
    like($out, qr/proxrest installed successfully/, 'the completion summary confirms the installation');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=tank/,
        'the summary confirms node-wide fleecing and the chosen storage');
    like($out, qr/temporary local storage required for VM backups; a node-wide default also affects other VM backup destinations unless a job overrides it/,
        'the summary explains fleecing and the reach of a node-wide default');
    like($out, qr/Next step: Datacenter.*Storage.*Add.*Restic/s,
        'the summary gives the next step: Datacenter → Storage → Add → Restic');
};

# One eligible storage: offered as the recommended default, but only on
# explicit confirmation. Declining (or skipping with several choices) leaves
# fleecing unset, warns that manual VM backups will fail, and names the
# interactive command that brings the picker back in a terminal.
case 'single-eligible-storage-is-recommended-but-needs-confirmation' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(single => 1, input => "\n");
    is($status, 0, 'the install succeeds');
    like($out, qr/Only one local storage is eligible for fleecing: local-lvm \(10.0 GiB free\)/,
        'the single eligible storage is named with its free space');
    like($out, qr/Use local-lvm as the node-wide fleecing default\? \[Y\/n\]/,
        'it is offered as the recommended default for confirmation');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'confirming configures the single storage');

    ($status, $out, $calls) = install_in_terminal(single => 1, input => "n\n");
    is($status, 0, 'the install succeeds when the single storage is declined');
    unlike($out, qr/Node-wide fleecing is configured:/, 'declining leaves fleecing unconfigured');
    like($out, qr/manual VM backups will fail without a node-wide fleecing default/,
        'declining explains that manual VM backups will fail without a node-wide default');
    like($out, qr/Run in a terminal to choose interactively: proxrest fleecing setup/,
        'declining names the command that brings the interactive picker back in a terminal');
    like($out, qr/proxrest fleecing configure <storage>/,
        'the summary also gives the exact configure command');
};

case 'skipping-with-several-eligible-storages-warns-and-names-the-picker' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(input => "-\n");
    is($status, 0, 'the install succeeds when fleecing is skipped');
    is($calls, "storage-types\nstatus\nsetup\nstatus\n", 'the picker ran and reported back');
    like($out, qr/manual VM backups will fail without a node-wide fleecing default|manual VM backups will fail without it/,
        'skipping explains that manual VM backups will fail without a node-wide default');
    like($out, qr/proxrest fleecing setup/, 'skipping names the interactive command for a terminal');
    like($out, qr/proxrest fleecing configure <storage>/, 'the summary gives the exact configure command');
    unlike($out, qr/Node-wide fleecing is configured:/, 'nothing was configured');
};

# An existing effective setting is reported and preserved: no prompt, and the
# picker never runs.
case 'already-configured-fleecing-is-preserved-without-prompting' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(
        fleece_rc => 0, fleece_line => 'fleecing: enabled=1,storage=local-lvm', input => "tank\n");
    is($status, 0, 'the install succeeds');
    is($calls, "storage-types\nstatus\n",
        'only the read-only registry and status are asked; no storage is offered and nothing is reconfigured');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=local-lvm/,
        'the existing effective setting is reported as configured');
    unlike($out, qr/Choose the storage|Storage id|Use local-lvm as/, 'no fleecing prompt is shown');
};

# An ineffective existing setting is named by the picker and replaced only
# when the operator actually picks a storage there.
case 'ineffective-fleecing-replaced-only-after-choosing' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls) = install_in_terminal(
        fleece_rc => 1, fleece_line => 'fleecing: enabled=0,storage=local-lvm', input => "tank\n");
    is($status, 0, 'the install succeeds');
    like($out, qr/does not enable a storage/, 'the ineffective setting is named before choosing');
    like($out, qr/Node-wide fleecing is configured: fleecing: enabled=1,storage=tank/,
        'choosing at the prompt replaces it');
};

# DEBIAN_FRONTEND=noninteractive is honoured even with a terminal: no prompt,
# but the summary still tells the operator how to get the picker back.
case 'noninteractive-frontend-never-prompts-but-names-the-interactive-command' => sub {
    have_script() or do { pass('skipped: script(1) unavailable, no pseudo-terminal'); return };
    my ($status, $out, $calls, $apt) = install_in_terminal(
        frontend => 'noninteractive', input => "tank\n");
    is($status, 0, 'the unattended install succeeds');
    like($apt, qr/frontend=noninteractive tty=no/,
        'the package install runs noninteractively with stdin away from the terminal');
    is($calls, "storage-types\nstatus\n", 'only the read-only registry and status are asked; the picker never runs unattended');
    unlike($out, qr/Choose the storage|Storage id|Use local-lvm as/, 'no fleecing prompt is shown');
    like($out, qr/Node-wide fleecing is not configured/, 'the summary states fleecing is not configured');
    like($out, qr/manual VM backups will fail without it/, 'the summary warns manual VM backups will fail');
    like($out, qr/Run in a terminal to choose interactively: proxrest fleecing setup/,
        'the summary names the command that brings the picker back in a terminal (SSH)');
    like($out, qr/proxrest fleecing configure <storage>/, 'the summary also gives the exact configure command');
    like($out, qr/Datacenter.*Storage.*Add.*Restic/s, 'the summary still directs users to the Proxmox UI');
};
