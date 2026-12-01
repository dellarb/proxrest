#!/bin/bash
# Exercise mount loss during a running Restic process on the disposable loopback mount.
. "$(dirname "$0")/lib.sh"
STORAGE=restic-local
MOUNT=/mnt/restic-local
NAME=mount-loss-mid-backup
restic_env "$STORAGE"
[ "$RESTIC_REPOSITORY" = "$MOUNT/repo" ]
mountpoint -q "$MOUNT"
findmnt -n -o SOURCE --mountpoint "$MOUNT" | grep -q '^/dev/loop'

finish() {
  local status=$?
  if [ -n "${BACKUP_PID:-}" ]; then wait "$BACKUP_PID" || true; fi
  mountpoint -q "$MOUNT" || mount "$MOUNT" || status=1
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.log"; fi
  exit "$status"
}
trap finish EXIT

commit_ids() {
  restic snapshots --no-lock --json --tag pve-restic,component:commit |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}

commit_ids > "$RESULTS/$NAME.before"
qm status "$VM_SRC" | grep -qx 'status: running' || qm start "$VM_SRC"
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
mount "$MOUNT"
commit_ids > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
record "$NAME" PASS "in-flight operation failed, no new commit, and the underlying directory stayed empty"
