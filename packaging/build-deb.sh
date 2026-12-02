#!/bin/sh
# Build the pve-restic .deb (arch: all). Usage: packaging/build-deb.sh [version]
set -eu
cd "$(dirname "$0")/.."
VERSION="${1:-0.1.0~beta2}"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-946684800}"
export SOURCE_DATE_EPOCH
OUT="${OUT:-build}"
ROOT="$OUT/pkgroot"
rm -rf "$ROOT"; mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin" \
  "$ROOT/usr/sbin" "$ROOT/usr/share/doc/pve-restic" "$ROOT/var/cache/pve-restic"
install -m 0644 src/PVE/Storage/Custom/ResticPlugin.pm "$ROOT/usr/share/perl5/PVE/Storage/Custom/"
install -m 0644 src/PVE/Storage/Custom/ResticPlugin/*.pm "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/"
install -m 0755 src/bin/pve-restic "$ROOT/usr/sbin/pve-restic"
install -m 0644 LICENSE "$ROOT/usr/share/doc/pve-restic/copyright"
# operator documentation travels with the package
install -m 0644 README.md CHANGELOG.md "$ROOT/usr/share/doc/pve-restic/"
install -m 0644 docs/recovery.md docs/repository-format.md docs/security.md docs/compatibility.md \
  docs/benchmarks.md docs/release-notes.md "$ROOT/usr/share/doc/pve-restic/"
sed -i "s/^our \$VERSION_STRING = .*/our \$VERSION_STRING = '$VERSION';/" \
  "$ROOT/usr/share/perl5/PVE/Storage/Custom/ResticPlugin/Provider.pm"
cat > "$ROOT/DEBIAN/control" <<CTL
Package: pve-restic
Version: $VERSION
Architecture: all
Maintainer: pve-restic maintainers <root@localhost>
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
if [ "$1" = configure ]; then
  for s in pvedaemon pveproxy pvestatd pvescheduler; do
    systemctl try-reload-or-restart "$s.service" >/dev/null 2>&1 || true
  done
fi
PI
cat > "$ROOT/DEBIAN/postrm" <<'PR'
#!/bin/sh
set -e
# Repository data and /etc/pve storage definitions/secrets are never touched.
for s in pvedaemon pveproxy pvestatd pvescheduler; do
  systemctl try-reload-or-restart "$s.service" >/dev/null 2>&1 || true
done
PR
chmod 0755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/postrm"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$OUT/pve-restic_${VERSION}_all.deb" >/dev/null
sha256sum "$OUT/pve-restic_${VERSION}_all.deb"
