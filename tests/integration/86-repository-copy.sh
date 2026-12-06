#!/bin/bash
# Copy two historical points with stock Restic to a repository with a new key.
. "$(dirname "$0")/lib.sh"
NAME=repository-copy
S=restic-portable-test
MOUNT=/mnt/restic-local
TARGET=9937
mountpoint -q "$MOUNT"
guard_id "$TARGET"
if qm status "$TARGET" >/dev/null 2>&1 || pct status "$TARGET" >/dev/null 2>&1; then
  echo "fixture ID $TARGET already exists" >&2
  exit 1
fi
restic_env restic-remote
# The two source points are chosen from whatever this host's REST repository actually holds, so the case runs
# against any topology instead of one host's historical snapshot ids and endpoint URL.
pick_uuid() { # qemu|lxc — the backup UUID of the newest point of that guest type
  restic snapshots --json 2>/dev/null | python3 -c '
import json,sys
kind=sys.argv[1]
for s in json.load(sys.stdin):
    tags=s.get("tags") or []
    if "type:" + kind not in tags: continue
    for t in tags:
        if t.startswith("backup:"):
            print(t.split(":",1)[1]); raise SystemExit
' "$1"
}
VM_UUID=$(pick_uuid qemu)
CT_UUID=$(pick_uuid lxc)
[ -n "$VM_UUID" ] && [ -n "$CT_UUID" ] || { record "$NAME" FAIL "restic-remote holds no VM and CT point pair to copy"; exit 1; }
SOURCE_REPO=$RESTIC_REPOSITORY
SOURCE_PASSWORD_FILE=$RESTIC_PASSWORD_FILE
DEST=$(mktemp -d "$MOUNT/copy.XXXXXX")
PW=$(mktemp)
finish() {
  local status=$?
  destroy_guest "$TARGET" || status=1
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  if mountpoint -q "$MOUNT"; then rm -rf -- "$DEST"; else status=1; fi
  rm -f "$PW"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT

export RESTIC_REPOSITORY="$DEST" RESTIC_PASSWORD_FILE="$PW"
cat /proc/sys/kernel/random/uuid > "$PW"
restic init > "$RESULTS/$NAME.init" 2>&1
RESTIC_FROM_REPOSITORY="$SOURCE_REPO" RESTIC_FROM_PASSWORD_FILE="$SOURCE_PASSWORD_FILE" \
  restic copy --tag "pve-restic,backup:$VM_UUID" --tag "pve-restic,backup:$CT_UUID" > "$RESULTS/$NAME.copy" 2>&1
pvesm add restic "$S" --restic-repo "$DEST" --content backup --restic-password "$(cat "$PW")"
ADDED=1
pvesm list "$S" > "$RESULTS/$NAME.native"
read -r VM_VOL CT_VOL < <(python3 - "$RESULTS/$NAME.native" "$VM_UUID" "$CT_UUID" <<'PY'
import sys
path, vm, ct = sys.argv[1:]
volumes = [line.split()[0] for line in open(path) if line.startswith('restic-portable-test:backup/')]
assert len(volumes) == 2, volumes
for uuid in (vm, ct):
    volume, = [v for v in volumes if v.endswith('/' + uuid)]
    print(volume, end=' ')
print()
PY
)
[ -n "$VM_VOL" ] && [ -n "$CT_VOL" ]
qmrestore "$VM_VOL" "$TARGET" --storage local-lvm > "$RESULTS/$NAME.restore" 2>&1
[ "$(vm_disk_sum "$TARGET" scsi1)" = "$(cat "$FIX/vm-scsi1.sha256")" ]
record "$NAME" PASS "native inventory discovered both copied points and the VM data disk restored byte-for-byte"
