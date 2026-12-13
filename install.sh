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

    # Let APT read the verified package as its unprivileged download user.
    chmod 0711 "$workdir"
    chmod 0644 "$package"
    apt_get update </dev/null
    # The package never prompts: a dialog inside the dpkg transaction would hold the
    # frontend lock and could wedge every later apt run if this terminal went away.
    # APT's own progress still wants the terminal, so keep stdin on it when there is one.
    if ( : </dev/tty ) 2>/dev/null; then
        apt_get install -y "./$package" </dev/tty
    else
        DEBIAN_FRONTEND=noninteractive apt_get install -y "./$package" </dev/null
    fi

    # Fleecing is chosen now, outside the transaction and with no lock held, so an
    # unanswered question can waste time but never block the node's package manager.
    fleecing_setup
}

fleecing_setup() {
    helper=/usr/lib/pve-restic/fleecing
    [ -x "$helper" ] || return 0
    ( : </dev/tty ) 2>/dev/null || {
        printf 'pve-restic: VM backup fleecing is not configured.\n' >&2
        printf '  Run in a terminal: pve-restic fleecing list; pve-restic fleecing configure <storage>\n' >&2
        return 0
    }
    choices=$($helper list 2>/dev/null) || return 0
    [ -n "$choices" ] || {
        printf 'pve-restic: no local storage is eligible for fleecing; VM backups will refuse to run.\n' >&2
        return 0
    }
    printf '\nChoose the storage Proxmox uses as the temporary fleecing area for VM backups:\n\n' >&2
    printf '   -   (unset for now)\n' >&2
    printf '   %s\n' "$choices" >&2
    printf '\nStorage id (or - to skip): ' >&2
    read -r answer </dev/tty || return 0
    case "$answer" in
        ''|-) printf 'pve-restic: fleecing left unset; set it later with: pve-restic fleecing configure <storage>\n' >&2 ;;
        *) "$helper" configure "$answer" || printf 'pve-restic: fleecing was not configured; run: pve-restic fleecing configure <storage>\n' >&2 ;;
    esac
}

# Start only after the whole installer has arrived when piped to sh.
main
