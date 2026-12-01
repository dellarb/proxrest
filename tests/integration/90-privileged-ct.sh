#!/bin/bash
# A privileged LXC must be refused at backup time (native restore is impossible); nothing may be published.
. "$(dirname "$0")/lib.sh"
NAME=privileged-ct-roundtrip
SOURCE=9907
TEMPLATE=local:vztmpl/alpine-3.24-default_20261105_amd64.tar.xz
for id in "$SOURCE"; do
  guard_id "$id"
  if qm status "$id" >/dev/null 2>&1 || pct status "$id" >/dev/null 2>&1; then
    echo "fixture ID $id already exists" >&2
    exit 1
  fi
done
finish() {
  local status=$?
  for id in "$SOURCE"; do destroy_guest "$id" || status=1; done
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT

pct create "$SOURCE" "$TEMPLATE" --hostname restic-privileged-fixture --unprivileged 0 \
  --rootfs local-lvm:1 --mp0 local-lvm:1,mp=/data,backup=1 --memory 128 > "$RESULTS/$NAME.source" 2>&1
(
  pct mount "$SOURCE" >/dev/null
  trap 'pct unmount "$SOURCE" >/dev/null' EXIT
  root=/var/lib/lxc/$SOURCE/rootfs
  mkdir -p "$root"/{fixture,data/fixture}
  printf 'hello from pve-restic\n' > "$root/fixture/hello.txt"
  printf 'on mount point\n' > "$root/data/fixture/mp-file"
  ln "$root/fixture/hello.txt" "$root/fixture/hardlink-a"
  ln "$root/fixture/hello.txt" "$root/fixture/hardlink-b"
  ln -s hello.txt "$root/fixture/symlink"
  mkfifo "$root/fixture/fifo"
  chown 1000:1000 "$root/data/fixture/mp-file"
  setfattr -n user.restic-fixture -v baseline "$root/fixture/hello.txt"
  setfacl -m u:1000:r-- "$root/fixture/hello.txt"
)
pct start "$SOURCE"
# Fail closed: PVE cannot natively restore a privileged container from provider storage, so the
# backup must be refused up front and publish nothing.
restic_env restic-local
snapshot_ids() {
  restic snapshots --no-lock --tag "pve-restic,vmid:$SOURCE" --json |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}
snapshot_ids > "$RESULTS/$NAME.snapshots-before"
before=$(pvesm list restic-local --vmid "$SOURCE" | awk 'NR>1' | wc -l)
if vzdump "$SOURCE" --storage restic-local --mode snapshot > "$RESULTS/$NAME.backup" 2>&1; then
  echo "privileged container backup unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'is privileged' "$RESULTS/$NAME.backup"
after=$(pvesm list restic-local --vmid "$SOURCE" | awk 'NR>1' | wc -l)
[ "$before" = "$after" ]
snapshot_ids > "$RESULTS/$NAME.snapshots-after"
cmp "$RESULTS/$NAME.snapshots-before" "$RESULTS/$NAME.snapshots-after"
record "$NAME" PASS "privileged container backup refused with explanation; no recovery point or component snapshot published"
