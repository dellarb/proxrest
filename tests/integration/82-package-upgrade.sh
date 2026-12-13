#!/bin/bash
# Package rename upgrade, removal and reinstallation on the disposable host, against a local repository that
# already holds recovery points (storage restic-local):
#   pve-restic (old) -> proxrest (exact candidate, a real Debian rename upgrade) -> remove -> reinstall
# After each step the repository snapshot set and the native inventory must be unchanged, the storage
# definition must survive, and the PVE daemons must be running with the plugin loadable. The rename also
# proves the old package is fully gone, its documentation with it, and that both CLI names work.
# Usage: [STORAGE=restic-local] 82-package-upgrade.sh /root/old-pve-restic.deb /root/candidate-proxrest.deb
. "$(dirname "$0")/lib.sh"
OLD=${1:?old package}; NEW=${2:?candidate package}
S=${STORAGE:-restic-local}
NAME=package-upgrade
WORK=$RESULTS/$NAME; rm -rf "$WORK"; mkdir -p "$WORK"
export DEBIAN_FRONTEND=noninteractive
[ "$(dpkg-deb -f "$OLD" Package)" = pve-restic ] && [ "$(dpkg-deb -f "$NEW" Package)" = proxrest ]
OLDV=$(dpkg-deb -f "$OLD" Version); NEWV=$(dpkg-deb -f "$NEW" Version)
dpkg --compare-versions "$OLDV" lt "$NEWV" || { echo "$OLDV is not older than $NEWV: not an upgrade" >&2; exit 1; }
restic_env "$S"
export RESTIC_CACHE_DIR=$WORK/restic-cache

finish() {
  local status=$?
  if [ ! -x /usr/sbin/proxrest ]; then dpkg -i "$NEW" >> "$WORK/emergency-reinstall.log" 2>&1 || status=1; fi
  if (( status )); then record "$NAME" FAIL "see $WORK"; fi
  exit "$status"
}
trap finish EXIT

ids() { restic snapshots --no-lock --json | python3 -c 'import json,sys; print("\n".join(sorted(x["id"] for x in json.load(sys.stdin))))'; }
inventory() { pvesm list "$S" 2>/dev/null | sort; }
daemons_ok() {
  local d
  for d in pvedaemon pveproxy pvestatd pvescheduler; do systemctl is-active --quiet "$d" || { echo "$d is not active" >&2; return 1; }; done
  pvesm status > "$WORK/status.txt" 2>&1 || { echo "pvesm status failed" >&2; return 1; }
  grep -q "^$S " "$WORK/status.txt" || { echo "$S missing from pvesm status" >&2; return 1; }
}
same_state() { # step
  ids > "$WORK/$1.ids"; inventory > "$WORK/$1.native"
  cmp "$WORK/before.ids" "$WORK/$1.ids" || { echo "snapshot set changed at $1" >&2; return 1; }
  cmp "$WORK/before.native" "$WORK/$1.native" || { echo "native inventory changed at $1" >&2; return 1; }
}
version_is() { [ "$(dpkg-query -W -f='${Version}' "$1")" = "$2" ]; }
installed() { [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" = 'install ok installed' ]; }

# Start from the old package alone: a proxrest left by an earlier run would make
# installing the old package collide on the shared plugin files.
dpkg -r proxrest > "$WORK/remove-new-first.log" 2>&1 || true
dpkg -i "$OLD" > "$WORK/install-old.log" 2>&1
version_is pve-restic "$OLDV" || { echo "old package not installed" >&2; exit 1; }
ids > "$WORK/before.ids"; inventory > "$WORK/before.native"
[ -s "$WORK/before.ids" ] && [ -s "$WORK/before.native" ] || { echo "no baseline recovery points in $S" >&2; exit 1; }
daemons_ok

apt-get install -y "$NEW" > "$WORK/upgrade.log" 2>&1
version_is proxrest "$NEWV" || { echo "upgrade did not install proxrest $NEWV" >&2; exit 1; }
installed pve-restic && { echo "the old pve-restic package survived the rename upgrade" >&2; exit 1; }
assert_grep -E 'Removing pve-restic|Unpacking proxrest' "$WORK/upgrade.log" \
  || { echo "apt/dpkg did not report the rename upgrade from $OLDV" >&2; exit 1; }
[ ! -e /usr/share/doc/pve-restic/docs/recovery.md ] || { echo "the old package documentation survived" >&2; exit 1; }
[ "$(readlink /usr/sbin/pve-restic)" = proxrest ] || { echo "pve-restic is not the compatibility symlink" >&2; exit 1; }
proxrest status "$S" > "$WORK/cli-new.txt" 2>&1 || { echo "proxrest status failed after the upgrade" >&2; exit 1; }
pve-restic status "$S" > "$WORK/cli-alias.txt" 2>&1 || { echo "the pve-restic alias failed after the upgrade" >&2; exit 1; }
cmp "$WORK/cli-new.txt" "$WORK/cli-alias.txt" || { echo "the alias disagrees with proxrest" >&2; exit 1; }
daemons_ok
same_state upgraded
grep -qx "restic: $S" /etc/pve/storage.cfg || { echo "storage definition lost" >&2; exit 1; }
[ -s /usr/share/doc/proxrest/docs/recovery.md ] && [ -s /usr/share/doc/proxrest/docs/repository-format.md ] || { echo "operator documentation not installed" >&2; exit 1; }

dpkg -r proxrest > "$WORK/remove.log" 2>&1
[ ! -e /usr/sbin/proxrest ] && [ ! -L /usr/sbin/pve-restic ] || { echo "a binary survived removal" >&2; exit 1; }
ids > "$WORK/removed.ids"; cmp "$WORK/before.ids" "$WORK/removed.ids"
grep -qx "restic: $S" /etc/pve/storage.cfg || { echo "storage definition lost on removal" >&2; exit 1; }

apt-get install -y "$NEW" > "$WORK/reinstall.log" 2>&1
version_is proxrest "$NEWV"
daemons_ok
same_state reinstalled
record "$NAME" PASS "rename upgrade pve-restic $OLDV -> proxrest $NEWV removed the old package and its documentation, kept the pve-restic CLI alias working, and removal and reinstallation preserved the exact repository snapshot set, native inventory and storage definition; daemons active; operator documentation installed"
