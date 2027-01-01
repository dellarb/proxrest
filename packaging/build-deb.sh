#!/bin/sh
# Build the proxrest .deb (arch: all). Usage: packaging/build-deb.sh [version]
# No version (or an empty one) packages the working tree as the version its source already declares: the single
# source of the version is $VERSION_STRING in Provider.pm, so a plain `packaging/build-deb.sh` can never stamp a
# stale default. A release build passes one, e.g. packaging/build-deb.sh "$(packaging/release-version.sh v1.2.3-beta1)"
# -> 1.2.3~beta1.
set -eu
cd "$(dirname "$0")/.."
source_version() {
  sed -n "s/^our \$VERSION_STRING = '\([^']*\)';$/\\1/p" \
    src/PVE/Storage/Custom/ResticPlugin/Provider.pm | head -n 1
}
if [ -z "${1:-}" ]; then
  VERSION=$(source_version)
  [ -n "$VERSION" ] || { echo 'build-deb.sh: cannot read the version from Provider.pm' >&2; exit 64; }
else
  VERSION=$1
fi
# Debian version: numeric upstream, optional ~pre-release suffix (v1.2.3 -> 1.2.3, v1.2.3-beta1 -> 1.2.3~beta1).
case "$VERSION" in
  ''|*[!0-9A-Za-z.+~-]*) echo "build-deb.sh: unusable version '$VERSION'" >&2; exit 64 ;;
esac
printf '%s\n' "$VERSION" | grep -qE '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.+-]+)?(~[0-9A-Za-z.+~-]+)?$' \
  || { echo "build-deb.sh: version '$VERSION' does not start with a number" >&2; exit 64; }
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-946684800}"
export SOURCE_DATE_EPOCH
# The caller's umask would otherwise leak into every directory and file mode in the package, so the same
# source would produce different bytes depending on who builds it. Pin it to the Debian default.
umask 022
OUT="${OUT:-build}"
ROOT="$OUT/pkgroot"
rm -rf "$ROOT"; mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin" \
  "$ROOT/usr/sbin" "$ROOT/usr/lib/proxrest" "$ROOT/usr/share/doc/proxrest/docs" "$ROOT/var/cache/proxrest" \
  "$ROOT/lib/systemd/system"
install -m 0644 src/PVE/Storage/Custom/ResticPlugin.pm "$ROOT/usr/share/perl5/PVE/Storage/Custom/"
install -m 0644 src/PVE/Storage/Custom/ResticPlugin/*.pm "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/"
install -m 0755 src/bin/proxrest "$ROOT/usr/sbin/proxrest"
install -m 0755 packaging/fleecing "$ROOT/usr/lib/proxrest/fleecing"
# Proxmox renders notifications only from its own template directory
install -d "$ROOT/usr/share/pve-manager/templates/default"
install -m 0644 packaging/templates/*.hbs "$ROOT/usr/share/pve-manager/templates/default/"
# The periodic job repair: Proxmox's own backup-job dialog writes a per-job
# fleecing override on every save, and a restic job with fleecing disabled can
# never back up a VM, so the setting is repaired after the fact instead of
# asking the operator to tick a checkbox they are never told about.
install -m 0644 packaging/proxrest-jobs-repair.service packaging/proxrest-jobs-repair.timer \
  "$ROOT/lib/systemd/system/"
# DEP-5 copyright: our licence plus a pointer to the runtime dependencies, which are not bundled here.
COPYRIGHT="$ROOT/usr/share/doc/proxrest/copyright"
cat > "$COPYRIGHT" <<'COPY'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: proxrest
Source: https://github.com/dellarb/proxrest

Files: *
Copyright: ProxRest maintainers
License: AGPL-3.0-or-later
COPY
sed 's/^/ /; s/^ *$/ ./' LICENSE >> "$COPYRIGHT"
cat >> "$COPYRIGHT" <<'COPY'

# This package contains no third-party source code. Proxmox VE, restic, FUSE,
# libnbd and the Debian tooling are runtime dependencies installed separately
# by APT, each under its own licence: Proxmox VE and libpve-storage-perl are
# AGPL-3.0, restic is BSD-2-Clause, FUSE and libnbd are LGPL-2.1-or-later.
# See /usr/share/doc/<package>/copyright for each of them.
COPY
ln -s copyright "$ROOT/usr/share/doc/proxrest/LICENSE"
# operator documentation travels with the package
install -m 0644 README.md CHANGELOG.md "$ROOT/usr/share/doc/proxrest/"
install -m 0644 docs/recovery.md docs/repository-format.md docs/testing.md docs/benchmarks.md docs/security.md docs/thirdparties.md "$ROOT/usr/share/doc/proxrest/docs/"
# the README illustration is linked relatively from the packaged README too
install -D -m 0644 docs/assets/the-deal.png "$ROOT/usr/share/doc/proxrest/docs/assets/the-deal.png"
sed -i "s/^our \$VERSION_STRING = .*/our \$VERSION_STRING = '$VERSION';/" \
  "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/Provider.pm"
# the release version is the only place the package reports it; refuse to ship a mismatched build
grep -qx "our \$VERSION_STRING = '$VERSION';" \
  "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/Provider.pm" \
  || { echo "build-deb.sh: could not stamp version $VERSION into Provider.pm" >&2; exit 1; }
cat > "$ROOT/DEBIAN/control" <<CTL
Package: proxrest
Version: $VERSION
Architecture: all
Maintainer: ProxRest maintainers <root@localhost>
Depends: restic (>= 0.18.0), fuse3, libnbd-bin, tar, pve-manager (>= 9.3.1), libpve-storage-perl (>= 9.1.24)
Section: admin
Priority: optional
License: AGPL-3.0-or-later
Description: Proxmox VE backup provider storing guests in ordinary restic repositories
 Native PVE storage plugin and backup provider for QEMU VMs and LXC containers,
 targeting local or REST restic repositories. Not affiliated with Proxmox or restic.
CTL
cat > "$ROOT/DEBIAN/postinst" <<'PI'
#!/bin/sh
set -e
# Never prompt here: a dialog inside the dpkg transaction holds lock-frontend and
# can wedge every later apt run on the node if its terminal disappears. Fleecing is
# decided afterwards, by install.sh or `proxrest fleecing setup`, neither of which
# asks a question; Proxmox itself refuses a VM backup whose effective fleecing
# settings enable no storage.
if [ "$1" = configure ]; then
  for s in pvedaemon pveproxy pvestatd pvescheduler; do
    systemctl try-reload-or-restart "$s.service" >/dev/null 2>&1 || true
  done
  # A backup job saved in the Proxmox UI pins fleecing off, which Proxmox refuses for
  # its VMs; this timer re-runs the repair, so such a job heals itself instead of
  # failing its next schedule. Best effort: no systemd is not an install failure.
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable proxrest-jobs-repair.timer >/dev/null 2>&1 || true
  systemctl start proxrest-jobs-repair.timer >/dev/null 2>&1 || true
  # Run the repair once now as well: an apt/dpkg upgrade (unlike the installer) has had
  # no other chance to clear a pinned-off override, and the timer's first tick is minutes
  # away - long enough for a scheduled backup to fail first. Non-blocking, best effort.
  systemctl start --no-block proxrest-jobs-repair.service >/dev/null 2>&1 || true
fi
PI
cat > "$ROOT/DEBIAN/prerm" <<'PR'
#!/bin/sh
set -e
if [ "$1" = remove ]; then
  systemctl stop proxrest-jobs-repair.timer >/dev/null 2>&1 || true
  systemctl disable proxrest-jobs-repair.timer >/dev/null 2>&1 || true
fi
PR
cat > "$ROOT/DEBIAN/postrm" <<'PR'
#!/bin/sh
set -e
# Repository data and /etc/pve storage definitions/secrets are never touched.
if [ "$1" = purge ]; then
  systemctl daemon-reload >/dev/null 2>&1 || true
fi
for s in pvedaemon pveproxy pvestatd pvescheduler; do
  systemctl try-reload-or-restart "$s.service" >/dev/null 2>&1 || true
done
PR
chmod 0755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm" "$ROOT/DEBIAN/postrm"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$OUT/proxrest_${VERSION}_all.deb" >/dev/null
sha256sum "$OUT/proxrest_${VERSION}_all.deb"
