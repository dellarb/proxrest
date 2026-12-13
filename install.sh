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
    # debconf template, or lacks the fleecing helper the pve-restic fleecing
    # commands call) instead of installing a mismatched pair. The matching
    # release is not published yet in that case; re-running later is safe.
    if dpkg-deb -I "$package" templates >/dev/null 2>&1; then
        die 'The latest published package does not match this installer (it still asks its fleecing question during installation). The matching release has not been published yet; try again later.'
    fi
    # No grep -q: it exits at the first match (line 5 of 34), closing the pipe
    # so dpkg-deb reports its tar subprocess killed by SIGPIPE. Plain grep
    # reads the whole listing.
    dpkg-deb -c "$package" | grep 'usr/lib/pve-restic/fleecing' >/dev/null ||
        die 'The latest published package does not match this installer (it has no fleecing helper). The matching release has not been published yet; try again later.'

    # Let APT read the verified package as its unprivileged download user.
    chmod 0711 "$workdir"
    chmod 0644 "$package"
    apt_get update </dev/null
    # Installation is noninteractive by default, terminal or not, and never
    # prompts — so no dialog can hold the frontend lock, and no fleecing
    # setting is changed here; fleecing is configured in the Proxmox UI (or
    # optionally with the pve-restic fleecing commands) instead.
    DEBIAN_FRONTEND=noninteractive apt_get install -y "./$package" </dev/null

    printf '\npve-restic installed successfully.\n'
    printf 'In the Proxmox web interface, go to Datacenter → Storage → Add → Restic to add a repository.\n'
    printf 'VM backup jobs require fleecing to be enabled under Advanced.\n'
}

# Start only after the whole installer has arrived when piped to sh.
main
