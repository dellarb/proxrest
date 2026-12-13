#!/bin/sh
set -eu

die() { printf '%s\n' "pve-restic: $*" >&2; exit 1; }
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
    package=pve-restic.deb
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

    workdir=$(mktemp -d /tmp/pve-restic.XXXXXXXX)
    trap 'rm -rf -- "$workdir"' EXIT
    cd "$workdir"

    release_url="https://github.com/$repo/releases/download/$tag"
    printf 'Downloading pve-restic %s\n' "$tag"
    download -o "$package" "$release_url/$package"
    download -o "$checksums" "$release_url/$checksums"
    actual_checksum=$(sha256sum "$package")
    [ "$(cat "$checksums")" = "$actual_checksum" ] || die 'The package checksum did not match.'

    # This installer and the package it installs change together: refuse a
    # published package that predates this installer (one that still ships a
    # debconf template, or lacks the fleecing helper the setup below calls)
    # instead of installing a mismatched pair. The matching release is not
    # published yet in that case; re-running later is safe.
    if dpkg-deb -I "$package" templates >/dev/null 2>&1; then
        die 'The latest published package does not match this installer (it still asks its fleecing question during installation). The matching release has not been published yet; try again later.'
    fi
    # No grep -q: it exits at the first match (line 5 of 34), closing the pipe
    # so dpkg-deb reports its tar subprocess killed by SIGPIPE. Plain grep
    # reads the whole listing.
    dpkg-deb -c "$package" | grep 'usr/lib/pve-restic/fleecing' >/dev/null ||
        die 'The latest published package does not match this installer (it has no fleecing helper). The matching release has not been published yet; try again later.'

    # Unattended mode is honoured throughout, terminal or not: a caller that set
    # DEBIAN_FRONTEND=noninteractive asked for no questions anywhere below.
    unattended=0
    if [ "${DEBIAN_FRONTEND:-}" = noninteractive ]; then
        unattended=1
        export DEBIAN_FRONTEND
    fi

    # Let APT read the verified package as its unprivileged download user.
    chmod 0711 "$workdir"
    chmod 0644 "$package"
    apt_get update </dev/null
    # The package never prompts: a dialog inside the dpkg transaction would hold the
    # frontend lock and could wedge every later apt run if this terminal went away.
    # APT's own progress still wants the terminal, so keep stdin on it when there is one.
    if [ "$unattended" = 1 ]; then
        DEBIAN_FRONTEND=noninteractive apt_get install -y "./$package" </dev/null
    elif ( : </dev/tty ) 2>/dev/null; then
        apt_get install -y "./$package" </dev/tty
    else
        DEBIAN_FRONTEND=noninteractive apt_get install -y "./$package" </dev/null
    fi

    # Fleecing is chosen now, outside the transaction and with no lock held, so an
    # unanswered question can waste time but never block the node's package manager.
    fleecing_setup
}

fleecing_setup() {
    # Test seam (unit tests stub the helper); installed path by default.
    helper=${PVE_RESTIC_FLEECING_HELPER:-/usr/lib/pve-restic/fleecing}
    [ -x "$helper" ] || return 0
    # `status` distinguishes the states an empty `list` cannot: exit 0 and the
    # existing line when effectively configured, 1 when a fleecing line exists
    # but does not enable a storage, 2 when there is none.
    rc=0
    existing=$("$helper" status 2>/dev/null) || rc=$?
    if [ "$rc" = 0 ]; then
        printf 'pve-restic: VM backup fleecing is already configured: %s\n' "$existing" >&2
        return 0
    fi
    # Never prompt unattended installs, however they were invoked: explicitly
    # noninteractive, or no terminal to answer on.
    unattended=0
    if [ "${DEBIAN_FRONTEND:-}" = noninteractive ]; then
        unattended=1
    elif ! ( : </dev/tty ) 2>/dev/null; then
        unattended=1
    fi
    if [ "$unattended" = 1 ]; then
        # The node-wide default is a convenience, not a requirement: a per-job
        # fleecing override makes a backup effective on its own, and Proxmox
        # refuses only backups whose effective settings enable no storage.
        if [ "$rc" = 1 ]; then
            printf 'pve-restic: the fleecing setting in /etc/vzdump.conf is not effective (%s); a VM backup with no per-job fleecing override will be refused by Proxmox.\n' "$existing" >&2
        else
            printf 'pve-restic: VM backup fleecing is not configured node-wide.\n' >&2
        fi
        printf '  Run in a terminal: pve-restic fleecing list; pve-restic fleecing configure <storage>\n' >&2
        printf '  or enable fleecing per job instead: --fleecing enabled=1,storage=<storage>\n' >&2
        return 0
    fi
    choices=$("$helper" list 2>/dev/null) || return 0
    [ -n "$choices" ] || {
        printf 'pve-restic: no local storage is eligible for fleecing, so no fleecing setting (node-wide or per-job) can be made effective until one is.\n' >&2
        return 0
    }
    if [ "$rc" = 1 ]; then
        printf '\nThe existing fleecing setting (%s) does not enable a storage. Choose a storage to replace it:\n\n' "$existing" >&2
    else
        printf '\nChoose the storage Proxmox uses as the temporary fleecing area for VM backups:\n\n' >&2
    fi
    printf '   -   (unset for now)\n' >&2
    printf '   %s\n' "$choices" >&2
    printf '\nStorage id (or - to skip): ' >&2
    read -r answer </dev/tty || return 0
    case "$answer" in
        ''|-) printf 'pve-restic: fleecing left unset node-wide (per-job fleecing overrides still work); set the node-wide default later with: pve-restic fleecing configure <storage>\n' >&2 ;;
        # Answering this prompt is the confirmation to replace an existing
        # (but ineffective) setting, which the helper otherwise requires --yes for.
        *) if [ "$rc" = 1 ]; then
               "$helper" configure "$answer" --yes || printf 'pve-restic: fleecing was not configured; run: pve-restic fleecing configure <storage>\n' >&2
           else
               "$helper" configure "$answer" || printf 'pve-restic: fleecing was not configured; run: pve-restic fleecing configure <storage>\n' >&2
           fi ;;
    esac
}

# Start only after the whole installer has arrived when piped to sh.
main
