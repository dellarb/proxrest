#!/bin/bash
# Fleecing blocks are released after each disk, not only when the whole backup ends.
#
# Restic publishes a disk when its stream ends, so the export of that disk is no longer needed and its
# blocks are returned to the fleecing storage before the next disk starts. A multi-disk VM therefore never
# holds more fleecing space than the largest single disk. The case proves it two ways: from the task log's
# ordering (each release line follows its own disk's stream and precedes the next disk's), and from the
# fleecing storage itself, sampled while the second disk is still streaming.
. "$(dirname "$0")/lib.sh"
NAME=fleecing-release
S=restic-fleecing-$$
FLEX=local-lvm
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
ADDED=0
finish() {
  local rc=$?
  if [ -n "${BACKUP_PID:-}" ]; then wait "$BACKUP_PID" || true; fi
  if (( ADDED )); then pvesm remove "$S" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

restic_env restic-rest
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/fleecing-$RUN"
restic init -q
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
  --namespace "fleecing-$RUN" --content backup > "$ART/add.log" 2>&1
ADDED=1
pve-restic set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
pve-restic set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null

qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"
# The fixture has two disks; the case only makes sense with both.
DISKS=$(qm config "$VM_SRC" | grep -cE '^scsi[01]:')
[ "$DISKS" = 2 ] || { echo "refusing: the fixture VM needs two disks, found $DISKS" >&2; exit 1; }

fleece_vols() { lvs --noheadings -o lv_name "$FLEX" 2>/dev/null | grep -c "vm-$VM_SRC-fleece" || true; }
# Samples the fleecing volume count while the backup runs, so "released after each disk" is observed on
# the storage and not only claimed in the log.
( while :; do
    printf '%s %s\n' "$(date -u +%s.%N)" "$(fleece_vols)"
    sleep 0.2
  done ) > "$ART/samples" &
SAMPLER=$!
trap 'kill $SAMPLER 2>/dev/null || true' EXIT

log=$(mktemp)
vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage="$FLEX" \
  --bwlimit 65536 > "$ART/backup.log" 2>&1 &
BACKUP_PID=$!
# Wait for the second disk to start streaming, then read the fleecing storage immediately.
for _ in $(seq 1 1200); do
  grep -q 'streaming scsi1 .* into restic' "$ART/backup.log" 2>/dev/null && break
  kill -0 "$BACKUP_PID" 2>/dev/null || break
  sleep 0.1
done
SECOND_STARTED=0
AT_SECOND=-1
grep -q 'streaming scsi1 .* into restic' "$ART/backup.log" && { SECOND_STARTED=1; AT_SECOND=$(fleece_vols); }
if wait "$BACKUP_PID"; then RC=0; else RC=$?; fi
BACKUP_PID=
kill $SAMPLER 2>/dev/null || true; wait $SAMPLER 2>/dev/null || true
trap - EXIT
rm -f "$log"
[ $RC -eq 0 ] || { record "$NAME" FAIL "vzdump failed: $(tail -3 "$ART/backup.log")"; exit 1; }

# 1. Ordering: scsi0 streams, its blocks are released, then scsi1 streams and is released.
python3 - "$ART/backup.log" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
idx = {}
for i, line in enumerate(lines):
    m = re.search(r'streaming (scsi0|scsi1) ', line)
    if m and m.group(1) not in idx:
        idx[m.group(1)] = i
    m = re.search(r'released fleecing blocks for (scsi0|scsi1)', line)
    if m and ('r' + m.group(1)) not in idx:
        idx['r' + m.group(1)] = i
for key in ('scsi0', 'rscsi0', 'scsi1', 'rscsi1'):
    assert key in idx, f'no line for {key}: {list(idx)}'
assert idx['scsi0'] < idx['rscsi0'] < idx['scsi1'] < idx['rscsi1'], idx
PY
[ $? -eq 0 ] || { record "$NAME" FAIL "the fleecing release lines are not ordered per disk"; exit 1; }

# 2. Both disks were released exactly once each.
[ "$(grep -c 'released fleecing blocks for scsi0' "$ART/backup.log")" = 1 ] \
  || { record "$NAME" FAIL "scsi0's fleecing blocks were not released exactly once"; exit 1; }
[ "$(grep -c 'released fleecing blocks for scsi1' "$ART/backup.log")" = 1 ] \
  || { record "$NAME" FAIL "scsi1's fleecing blocks were not released exactly once"; exit 1; }

# 3. On the storage: once scsi1 was streaming, the first disk's fleecing volume was already gone. With one
#    fleecing volume per disk this is visible as fewer volumes than disks while the backup is running.
[ "$SECOND_STARTED" = 1 ] \
  || { record "$NAME" FAIL "the second disk never started streaming, so the per-disk release could not be observed"; exit 1; }
[ "$AT_SECOND" -ge 0 ] \
  || { record "$NAME" FAIL "the fleecing storage could not be read while scsi1 was streaming"; exit 1; }
[ "$AT_SECOND" -lt "$DISKS" ] \
  || { record "$NAME" FAIL "both disks' fleecing volumes were still allocated while scsi1 was streaming ($AT_SECOND of $DISKS)"; exit 1; }

# 4. Nothing is left behind afterwards, and the sampler saw the volumes while they existed.
[ "$(fleece_vols)" = 0 ] || { record "$NAME" FAIL "fleecing volumes remain after the backup"; exit 1; }
awk '$2 > 0 { found = 1 } END { exit !found }' "$ART/samples" \
  || { record "$NAME" FAIL "the sampler never saw a fleecing volume, so the storage check proves nothing"; exit 1; }

VOLID=$(newest_volid "$S" $VM_SRC)
record "$NAME" PASS "each disk's fleecing blocks are released in order after its stream and before the next disk, the" \
  "first disk's volume is already gone while the second streams ($AT_SECOND of $DISKS allocated), and nothing remains ($VOLID)"
