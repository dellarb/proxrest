#!/bin/sh
set -eu

die() { printf '%s\n' "proxrest: $*" >&2; exit 1; }
download() { curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 "$@"; }

# Another APT may hold the lock: a Proxmox node runs apt-daily/unattended-upgrades,
# an admin session may be mid-install, and APT's own update can still be releasing
# the lock. Wait up to two minutes, then explain instead of echoing APT's raw error.
apt_get() {
    apt-get -o DPkg::Lock::Timeout=120 "$@" || die 'APT could not run (see its message above). The package was verified but not installed; re-running this installer is safe.'
}

main() {
    [ "$(id -u)" = 0 ] || die 'Run this installer as root on the Proxmox node.'

    repo=dellarb/proxrest
    package=proxrest.deb
    checksums=SHA256SUMS
    tag=$(perl -MJSON::PP - "$repo" "$package" "$checksums" <<'PERL'
my ($repo, $package, $checksums) = @ARGV;
my ($tag, $published_at) = ('', '');
my $page_size = 100;
for (my $page = 1; ; $page++) {
    my $url = "https://api.github.com/repos/$repo/releases?per_page=$page_size&page=$page";
    open my $response, '-|', 'curl', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
        '--retry', '3', $url or die "Could not start curl: $!\n";
    my $body = do { local $/; <$response> };
    close $response or die "Could not list GitHub releases for $repo.\n";
    my $releases = decode_json($body);
    for my $release (@$releases) {
        next if $release->{draft} || !$release->{published_at};
        next unless $release->{tag_name} =~ /\Av[0-9][0-9A-Za-z.-]*\z/;
        my %assets = map { $_->{name} => 1 } grep { $_->{state} eq 'uploaded' } @{$release->{assets}};
        next unless $assets{$package} && $assets{$checksums};
        if ($release->{published_at} gt $published_at) {
            ($tag, $published_at) = @{$release}{qw(tag_name published_at)};
        }
    }
    last if @$releases < $page_size;
}
print $tag;
PERL
    ) || die 'Could not find a release. Check connectivity to GitHub and try again.'
    [ -n "$tag" ] || die 'No published release has both the Debian package and checksum.'

    workdir=$(mktemp -d /tmp/proxrest.XXXXXXXX)
    trap 'rm -rf -- "$workdir"' EXIT
    cd "$workdir"

    release_url="https://github.com/$repo/releases/download/$tag"
    printf 'Downloading proxrest %s\n' "$tag"
    download -o "$package" "$release_url/$package"
    download -o "$checksums" "$release_url/$checksums"
    actual_checksum=$(sha256sum "$package")
    [ "$(cat "$checksums")" = "$actual_checksum" ] || die 'The package checksum did not match.'

    # An update must never silently become a downgrade: APT installs an older
    # local package over a newer one without complaint, so a node running a
    # newer source build would lose it to the latest published release. Compare
    # the candidate with what is installed (when anything is) and say plainly
    # which of the three shapes this run is.
    candidate_version=$(dpkg-deb -f "$package" Version) ||
        die 'Could not read the version of the downloaded package; nothing was installed.'
    [ -n "$candidate_version" ] ||
        die 'Could not read the version of the downloaded package; nothing was installed.'
    installed_version=
    installed_info=$(dpkg-query -W -f='${db:Status-Status} ${Version}' proxrest 2>/dev/null || true)
    case "$installed_info" in
        installed\ *) installed_version=${installed_info#installed } ;;
    esac
    if [ -n "$installed_version" ]; then
        if dpkg --compare-versions "$installed_version" gt "$candidate_version"; then
            die "proxrest $installed_version is already installed, which is newer than the latest published release ($tag, $candidate_version). Refusing to downgrade; install the specific newer package instead."
        elif dpkg --compare-versions "$installed_version" lt "$candidate_version"; then
            printf 'Updating proxrest %s to %s\n' "$installed_version" "$candidate_version"
        else
            printf 'proxrest %s is already installed; reinstalling the same version\n' "$candidate_version"
        fi
    fi

    # This installer and the package it installs change together: refuse a
    # published package that predates this installer (one that still ships a
    # debconf template, or lacks the fleecing helper the verification and the
    # fleecing setup below call) instead of installing a mismatched pair. The
    # matching release is not published yet in that case; re-running is safe.
    if dpkg-deb -I "$package" templates >/dev/null 2>&1; then
        die 'The latest published package does not match this installer (it still asks its fleecing question during installation). The matching release has not been published yet; try again later.'
    fi
    # No grep -q: it exits at the first match (line 5 of 34), closing the pipe
    # so dpkg-deb reports its tar subprocess killed by SIGPIPE. Plain grep
    # reads the whole listing.
    dpkg-deb -c "$package" | grep 'usr/lib/proxrest/fleecing' >/dev/null ||
        die 'The latest published package does not match this installer (it has no fleecing helper). The matching release has not been published yet; try again later.'
    # The fleecing setup action is part of the pair too: a package whose helper
    # cannot run it would leave the node with no node-wide default.
    dpkg-deb -x "$package" extracted
    grep "action eq 'setup'" extracted/usr/lib/proxrest/fleecing >/dev/null ||
        die 'The latest published package does not match this installer (its fleecing helper has no setup action). The matching release has not been published yet; try again later.'
    # The job repair is part of the pair too: a package whose helper cannot audit
    # backup jobs would leave every job saved in the Proxmox UI with fleecing
    # disabled, which Proxmox refuses for its VMs.
    grep "action eq 'jobs'" extracted/usr/lib/proxrest/fleecing >/dev/null ||
        die 'The latest published package does not match this installer (its fleecing helper cannot repair backup jobs). The matching release has not been published yet; try again later.'
    # The post-APT check on Proxmox's storage registry is part of the pair too: a
    # helper that cannot answer it would leave the install unverified.
    grep 'storage-types' extracted/usr/lib/proxrest/fleecing >/dev/null ||
        die 'The latest published package does not match this installer (its fleecing helper cannot report the Proxmox storage registry, so the installation could not be verified). The matching release has not been published yet; try again later.'

    # Let APT read the verified package as its unprivileged download user.
    chmod 0711 "$workdir"
    chmod 0644 "$package"
    apt_get update </dev/null
    # The package install itself never prompts: it always runs noninteractively
    # with stdin away from any terminal, so no dialog can hold the frontend
    # lock. Fleecing is configured only afterwards, in fleecing_setup below.
    DEBIAN_FRONTEND=noninteractive apt_get install -y "./$package" </dev/null

    verify_plugin
    fleecing_setup
}

# A package that installed is not a plugin Proxmox took up (beta11 installed
# and every restic storage was then skipped as an unsupported type), so the
# storage registry itself is asked, after APT and before fleecing is offered:
# a plugin that failed to load is absent from it. Read-only, and the same on an
# upgrade as on a fresh node with no restic storage yet - nothing here defines
# or changes a storage, and no repository is contacted.
verify_plugin() {
    # Test seam (unit tests stub the helper); installed path by default.
    verifier=${PROXREST_FLEECING_HELPER:-/usr/lib/proxrest/fleecing}
    [ -x "$verifier" ] ||
        die 'The package is installed, but the Proxmox storage plugin has not been verified: the package has no fleecing helper to ask, and until it is verified the storage plugin is unverified. Nothing was configured. Install the matching package and re-run this installer.'
    if ! types=$("$verifier" storage-types 2>&1); then
        printf '%s\n' "$types" | tail -n 20
        die 'The package is installed, but the Proxmox storage plugin is not operational: Proxmox refused to report its storage types. The diagnostic above is what Proxmox said; fleecing was not offered and nothing was configured.'
    fi
    printf '%s\n' "$types" | grep -qx restic && return 0
    printf 'Registered storage types: %s\n' "$(printf '%s\n' "$types" | sort | tr '\n' ' ' | sed 's/ *$//')"
    # Proxmox prints the reason for each plugin it refuses at start-up and in
    # each storage task; the newest one is the closest to the cause.
    for log in /var/log/pveproxy/access.log /var/log/syslog; do
        [ -r "$log" ] || continue
        printf 'Proxmox refused the plugin (%s):\n' "$log"
        grep 'Error loading storage plugin' "$log" | tail -n 5
    done
    die 'The package is installed, but its Proxmox storage plugin is not operational: Proxmox did not register a "restic" storage type, so no restic storage can be added. Fleecing was not offered and nothing was configured. Re-running this installer or reinstalling the package is safe. If it persists, report the diagnostic above.'
}

fleecing_setup() {
    # Test seam (unit tests stub the helper); installed path by default.
    helper=${PROXREST_FLEECING_HELPER:-/usr/lib/proxrest/fleecing}
    configured=
    jobs_report=
    if [ -x "$helper" ]; then
        # Never skipped: Proxmox's own backup-job dialog writes its own fleecing override
        # on every save, so the node-wide default is the only setting that reaches a manual
        # backup - and the one a job inherits once its own override is cleared below. On a
        # terminal the operator sees the eligible storages with the recommended one already
        # selected and Enter takes it; unattended, --auto takes that same recommendation.
        # An effective setting is kept unchanged either way.
        if [ "${DEBIAN_FRONTEND:-}" != noninteractive ] && ( : </dev/tty ) 2>/dev/null; then
            "$helper" setup </dev/tty || true
        else
            "$helper" setup --auto || true
        fi
        rc=0
        configured=$("$helper" status 2>/dev/null) || rc=$?
        [ "$rc" = 0 ] || configured=
        # A job saved in the Proxmox UI pins fleecing off ('fleecing: 0'), which Proxmox
        # refuses for every VM in it. Clear that override so the node-wide default applies.
        # A systemd timer in the package re-runs this same repair, so a later save heals
        # itself instead of silently breaking the job.
        jobs_report=$("$helper" jobs --fix 2>&1) || true
    fi

    printf '\nproxrest installed successfully.\n'
    if [ -n "$configured" ]; then
        printf 'Node-wide fleecing is configured: %s\n' "$configured"
    else
        printf 'Node-wide fleecing is not configured, so VM backups fail until it is.\n'
        printf 'List the eligible local storages with: proxrest fleecing list\n'
    fi
    [ -z "$jobs_report" ] || printf '%s\n' "$jobs_report"
    printf 'Fleecing is temporary local storage required for VM backups; a node-wide default also affects other VM backup destinations unless a job overrides it.\n'
    printf 'Next step: Datacenter → Storage → Add → Restic to add a repository.\n'
}

# Start only after the whole installer has arrived when piped to sh.
main
