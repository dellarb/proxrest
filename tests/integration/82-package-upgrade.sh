#!/bin/bash
# Package upgrade, removal and reinstallation on the disposable host, against a local repository that
# already holds recovery points (storage restic-local):
#   proxrest (older version) -> proxrest (exact candidate) -> remove -> reinstall
# After each step the repository snapshot set and the native inventory must be unchanged, the storage
# definition must survive, and the PVE daemons must be running with the plugin loadable.
# Usage: [STORAGE=restic-local] 82-package-upgrade.sh /root/old-proxrest.deb /root/candidate-proxrest.deb
. "$(dirname "$0")/lib.sh"
OLD=${1:?old package}; NEW=${2:?candidate package}
S=${STORAGE:-restic-local}
NAME=package-upgrade
WORK=$RESULTS/$NAME; rm -rf "$WORK"; mkdir -p "$WORK"
export DEBIAN_FRONTEND=noninteractive
[ "$(dpkg-deb -f "$OLD" Package)" = proxrest ] && [ "$(dpkg-deb -f "$NEW" Package)" = proxrest ]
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
# Start from the older package alone, whatever version an earlier run left installed.
dpkg -r proxrest > "$WORK/remove-new-first.log" 2>&1 || true
dpkg -i "$OLD" > "$WORK/install-old.log" 2>&1
version_is proxrest "$OLDV" || { echo "old package not installed" >&2; exit 1; }
ids > "$WORK/before.ids"; inventory > "$WORK/before.native"
[ -s "$WORK/before.ids" ] && [ -s "$WORK/before.native" ] || { echo "no baseline recovery points in $S" >&2; exit 1; }
daemons_ok

apt-get install -y "$NEW" > "$WORK/upgrade.log" 2>&1
version_is proxrest "$NEWV" || { echo "upgrade did not install proxrest $NEWV" >&2; exit 1; }
assert_grep -E 'Unpacking proxrest|Setting up proxrest' "$WORK/upgrade.log" \
  || { echo "apt/dpkg did not report the upgrade from $OLDV to $NEWV" >&2; exit 1; }
proxrest status "$S" > "$WORK/cli-new.txt" 2>&1 || { echo "proxrest status failed after the upgrade" >&2; exit 1; }
daemons_ok
same_state upgraded
grep -qx "restic: $S" /etc/pve/storage.cfg || { echo "storage definition lost" >&2; exit 1; }
[ -s /usr/share/doc/proxrest/docs/recovery.md ] && [ -s /usr/share/doc/proxrest/docs/repository-format.md ] || { echo "operator documentation not installed" >&2; exit 1; }

dpkg -r proxrest > "$WORK/remove.log" 2>&1
[ ! -e /usr/sbin/proxrest ] || { echo "a binary survived removal" >&2; exit 1; }
ids > "$WORK/removed.ids"; cmp "$WORK/before.ids" "$WORK/removed.ids"
grep -qx "restic: $S" /etc/pve/storage.cfg || { echo "storage definition lost on removal" >&2; exit 1; }

apt-get install -y "$NEW" > "$WORK/reinstall.log" 2>&1
version_is proxrest "$NEWV"
daemons_ok
same_state reinstalled
record "$NAME" PASS "upgrade proxrest $OLDV -> $NEWV, and removal and reinstallation, preserved the exact repository snapshot set, native inventory and storage definition; daemons active; operator documentation installed"
