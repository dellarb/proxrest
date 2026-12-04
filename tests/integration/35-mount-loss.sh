#!/bin/bash
# Exercise mount loss during a running Restic process on the disposable loopback mount.
. "$(dirname "$0")/lib.sh"
STORAGE=restic-mount-loss-$$
MOUNT=/mnt/restic-local
NAME=mount-loss-mid-backup
restic_env restic-local
[ "$RESTIC_REPOSITORY" = "$MOUNT/repo" ]
mountpoint -q "$MOUNT"
DEVICE=$(findmnt -n -o SOURCE --mountpoint "$MOUNT")
[[ "$DEVICE" =~ ^/dev/loop[0-9]+$ ]]
BACKING=$(losetup -ln -O BACK-FILE "$DEVICE")
[ -f "$BACKING" ]

remount() { mount -o loop "$BACKING" "$MOUNT"; }

finish() {
  local status=$?
  if [ -n "${BACKUP_PID:-}" ]; then wait "$BACKUP_PID" || true; fi
  if [ -n "${OVERMOUNT:-}" ]; then umount "$MOUNT" || status=1; fi
  mountpoint -q "$MOUNT" || remount || status=1
  if [ -n "${ADDED:-}" ]; then pvesm remove "$STORAGE" || status=1; fi
  if [ -n "${VM_STARTED:-}" ]; then qm stop "$VM_SRC" || status=1; fi
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.log"; fi
  exit "$status"
}
trap finish EXIT
pvesm add restic "$STORAGE" --restic-repo "$RESTIC_REPOSITORY" --content backup \
  --restic-password "$(cat "$RESTIC_PASSWORD_FILE")"
ADDED=1

commit_ids() {
  restic snapshots --no-lock --json --tag pve-restic,component:commit |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}

commit_ids > "$RESULTS/$NAME.before"
VOL=$(pvesm list "$STORAGE" | awk 'NR == 2 { print $1 }')
if ! qm status "$VM_SRC" | grep -qx 'status: running'; then
  qm start "$VM_SRC"
  VM_STARTED=1
fi
timeout 180 vzdump "$VM_SRC" --storage "$STORAGE" --mode snapshot --bwlimit 32768 \
  --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.log" 2>&1 &
BACKUP_PID=$!
for _ in $(seq 1 240); do
  if pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null; then break; fi
  kill -0 "$BACKUP_PID"
  sleep 0.25
done
pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null
umount -l "$MOUNT"
if wait "$BACKUP_PID"; then
  echo 'backup succeeded after mount loss' >&2
  exit 1
fi
BACKUP_PID=
grep -q 'repository mount changed while running restic' "$RESULTS/$NAME.log"
[ -z "$(find "$MOUNT" -mindepth 1 -print -quit)" ]
expect_failure pve-restic status "$STORAGE"
expect_failure pve-restic init "$STORAGE"
expect_failure timeout 30 vzdump "$VM_SRC" --storage "$STORAGE" --mode snapshot \
  --fleecing enabled=1,storage=local-lvm
[ -z "$(find "$MOUNT" -mindepth 1 -print -quit)" ]

# The same mount path and password are insufficient if the repository changed.
mount -t tmpfs -o size=32m tmpfs "$MOUNT"
OVERMOUNT=1
restic init -q
if pve-restic status "$STORAGE" > "$RESULTS/$NAME.swap" 2>&1; then exit 1; fi
assert_grep 'does not match the expected repository' "$RESULTS/$NAME.swap"
expect_failure pve-restic prune "$STORAGE" --apply --yes
expect_failure pvesm list "$STORAGE"
if [ -n "$VOL" ]; then expect_failure pvesm extractconfig "$VOL"; fi
[ "$(restic snapshots --no-lock --json)" = '[]' ]
umount "$MOUNT"
OVERMOUNT=

remount
pve-restic status "$STORAGE" > "$RESULTS/$NAME.remounted"
commit_ids > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
record "$NAME" PASS "mount loss failed the backup without a new commit or stray writes; rejected the replacement and resumed after remount"
