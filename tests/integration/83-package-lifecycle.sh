#!/bin/bash
# Run on the disposable recovery target after the fresh-host drill.
# Usage: 83-package-lifecycle.sh /absolute/path/to/the-installed-pve-restic.deb
. "$(dirname "$0")/lib.sh"
DEB=$1
S=restic-dr
NAME=package-lifecycle
export DEBIAN_FRONTEND=noninteractive
[ -f "$RESULTS/fresh-host-preflight" ]
[ "$(dpkg-deb -f "$DEB" Package)" = pve-restic ]
[ "$(dpkg-query -W -f='${Version}' pve-restic)" = "$(dpkg-deb -f "$DEB" Version)" ]

finish() {
  local status=$?
  if [ ! -x /usr/sbin/pve-restic ]; then apt-get install -y "$DEB" >> "$RESULTS/$NAME.reinstall" 2>&1 || status=1; fi
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT

restic_env "$S"
[ "$RESTIC_REPOSITORY" = rest:http://backup.example.net:8000/backups/proxrest ]
ids() {
  restic snapshots --no-lock --json | python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}
ids > "$RESULTS/$NAME.before"
pvesm list "$S" > "$RESULTS/$NAME.native-before"
apt-get remove -y pve-restic > "$RESULTS/$NAME.remove" 2>&1
[ ! -e /usr/sbin/pve-restic ] || { echo 'the binary survived package removal' >&2; exit 1; }
grep -qx "restic: $S" /etc/pve/storage.cfg
ids > "$RESULTS/$NAME.removed"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.removed"
apt-get install -y "$DEB" > "$RESULTS/$NAME.reinstall" 2>&1
ids > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
pvesm list "$S" > "$RESULTS/$NAME.native-after"
cmp "$RESULTS/$NAME.native-before" "$RESULTS/$NAME.native-after"
record "$NAME" PASS "removal and reinstall preserved the exact repository inventory and native discovery"
