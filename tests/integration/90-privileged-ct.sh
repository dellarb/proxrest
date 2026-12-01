#!/bin/bash
# Exercise a privileged LXC, including an extra mounted volume, through native PVE.
. "$(dirname "$0")/lib.sh"
NAME=privileged-ct-roundtrip
SOURCE=9907
TARGET=9938
TEMPLATE=local:vztmpl/alpine-3.24-default_20261105_amd64.tar.xz
for id in "$SOURCE" "$TARGET"; do
  guard_id "$id"
  if qm status "$id" >/dev/null 2>&1 || pct status "$id" >/dev/null 2>&1; then
    echo "fixture ID $id already exists" >&2
    exit 1
  fi
done
finish() {
  local status=$?
  for id in "$TARGET" "$SOURCE"; do destroy_guest "$id" || status=1; done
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
ct_manifest "$SOURCE" "$RESULTS/$NAME.baseline"
pct start "$SOURCE"
vzdump "$SOURCE" --storage restic-local --mode snapshot > "$RESULTS/$NAME.backup" 2>&1
VOL=$(newest_volid restic-local "$SOURCE")
[ -n "$VOL" ]
record privileged-ct-backup PASS "native snapshot backup committed a discoverable privileged CT"
if ! pct restore "$TARGET" "$VOL" --storage local-lvm --unprivileged 0 > "$RESULTS/$NAME.restore" 2>&1; then
  if grep -q 'refusing to restore privileged container backup from external source' "$RESULTS/$NAME.restore"; then
    echo "PVE refuses a native privileged restore from backup-provider storage" >&2
    record "$NAME-restore-policy" INFO "PVE refused privileged LXC restore from external backup-provider storage"
    exit 0
  fi
  exit 1
fi
pct config "$TARGET" > "$RESULTS/$NAME.target-config"
if grep -qx 'unprivileged: 1' "$RESULTS/$NAME.target-config"; then exit 1; fi
grep -q '^mp0:' "$RESULTS/$NAME.target-config"
ct_manifest "$TARGET" "$RESULTS/$NAME.restored"
for k in meta sums xattr acl hardlinks; do
  diff -u "$RESULTS/$NAME.baseline.$k" "$RESULTS/$NAME.restored.$k" > "$RESULTS/$NAME.diff.$k"
done
pct start "$TARGET"
pct exec "$TARGET" -- sh -c 'cat /fixture/hello.txt /data/fixture/mp-file' > "$RESULTS/$NAME.live"
printf 'hello from pve-restic\non mount point\n' | diff -u - "$RESULTS/$NAME.live"
record "$NAME" PASS "privileged snapshot backup restored root and extra mount metadata; guest started and both files matched"
