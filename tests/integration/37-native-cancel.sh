#!/bin/bash
# Cancel an in-flight backup through the native worker API.
. "$(dirname "$0")/lib.sh"
S=restic-local
NAME=native-backup-cancellation
NODE=$(hostname -s)
restic_env "$S"
[ "$RESTIC_REPOSITORY" = /mnt/restic-local/repo ]

finish() {
  local status=$?
  if [ -n "${TASK:-}" ]; then pvesh delete "$TASK" >/dev/null 2>&1 || true; fi
  if [ -n "${CLIENT_PID:-}" ]; then wait "$CLIENT_PID" || true; fi
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT

commit_ids() {
  restic snapshots --no-lock --json --tag pve-restic,component:commit |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}
commit_ids > "$RESULTS/$NAME.before"
qm status "$VM_SRC" | grep -qx 'status: running' || qm start "$VM_SRC"
START=$(date +%s)
timeout 180 vzdump "$VM_SRC" --storage "$S" --mode snapshot --bwlimit 32768 \
  --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.command" 2>&1 &
CLIENT_PID=$!
for _ in $(seq 1 240); do
  if pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null; then break; fi
  kill -0 "$CLIENT_PID"
  sleep 0.25
done
pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null
UPID=$(pvenode task list --source active --typefilter vzdump --since "$START" --output-format json |
  python3 -c 'import json,sys; task,=json.load(sys.stdin); print(task["upid"])')
[[ "$UPID" =~ ^UPID:.*:vzdump: ]]
TASK="/nodes/$NODE/tasks/$UPID"
pvesh delete "$TASK"
for _ in $(seq 1 60); do
  pvesh get "$TASK/status" --output-format json > "$RESULTS/$NAME.status"
  if python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)["status"] != "stopped")' < "$RESULTS/$NAME.status"; then break; fi
  sleep 1
done
python3 - "$RESULTS/$NAME.status" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
assert result['status'] == 'stopped' and result.get('exitstatus') != 'OK', result
PY
pvenode task log "$UPID" > "$RESULTS/$NAME.log"
grep -Ei 'signal|interrupted|abort|cancel' "$RESULTS/$NAME.log"
TASK=
wait "$CLIENT_PID" || true
CLIENT_PID=
commit_ids > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
qm status "$VM_SRC" | grep -qx 'status: running'
if lvs --noheadings -o lv_name pve | grep -q "vm-$VM_SRC-fleece"; then exit 1; fi
if pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null; then exit 1; fi
record "$NAME" PASS "native cancellation ended the task, preserved prior commits and cleaned up fleecing and the writer"
