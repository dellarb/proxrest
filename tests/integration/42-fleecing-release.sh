#!/bin/bash
# Fleecing blocks are released after each disk, not only when the whole backup ends.
#
# Restic publishes a disk when its stream ends, so the export of that disk is no longer needed and its
# blocks are returned before the next disk starts, instead of at the end of the whole backup. The case
# asserts the release from the task log, per disk and in order, and that the fleecing volumes Proxmox created
# are gone again once the backup finishes.
. "$(dirname "$0")/lib.sh"
NAME=fleecing-release
S=restic-fleecing-$$
FLEX=local-lvm
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
ADDED=0
finish() {
  local rc=$?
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

# The fleecing volume of each disk is created by Proxmox up front and removed at teardown, so the release
# this provider performs is on the exported blocks (deallocate), not on the volume. What the storage can
# show is that nothing is left behind; the per-disk release itself is asserted from the task log below,
# where each release line follows its own disk's stream and precedes the next disk's. No wall-clock
# sampling of the thin pool is claimed.
vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage="$FLEX" \
  --bwlimit 65536 > "$ART/backup.log" 2>&1 \
  || { record "$NAME" FAIL "vzdump failed: $(tail -3 "$ART/backup.log")"; exit 1; }

# 1. Ordering: scsi0 streams, its blocks are released, then scsi1 streams and is released.
python3 - "$ART/backup.log" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
idx = {}
for i, line in enumerate(lines):
    m = re.search(r'streaming drive-(scsi0|scsi1) ', line)
    if m and m.group(1) not in idx:
        idx[m.group(1)] = i
    m = re.search(r'released fleecing blocks for drive-(scsi0|scsi1)', line)
    if m and ('r' + m.group(1)) not in idx:
        idx['r' + m.group(1)] = i
for key in ('scsi0', 'rscsi0', 'scsi1', 'rscsi1'):
    assert key in idx, f'no line for {key}: {list(idx)}'
assert idx['scsi0'] < idx['rscsi0'] < idx['scsi1'] < idx['rscsi1'], idx
PY
[ $? -eq 0 ] || { record "$NAME" FAIL "the fleecing release lines are not ordered per disk"; exit 1; }

# 2. Both disks were released exactly once each.
[ "$(grep -c 'released fleecing blocks for drive-scsi0' "$ART/backup.log")" = 1 ] \
  || { record "$NAME" FAIL "scsi0's fleecing blocks were not released exactly once"; exit 1; }
[ "$(grep -c 'released fleecing blocks for drive-scsi1' "$ART/backup.log")" = 1 ] \
  || { record "$NAME" FAIL "scsi1's fleecing blocks were not released exactly once"; exit 1; }

# 3. Nothing is left behind afterwards: the volumes Proxmox created for this backup are gone again.
lvs --noheadings -o lv_name pve > "$ART/volumes-after"
assert_no_match "$ART/volumes-after" "^[[:space:]]*vm-$VM_SRC-fleece-" \
  || { record "$NAME" FAIL "could not confirm fleecing volume cleanup"; exit 1; }

VOLID=$(newest_volid "$S" $VM_SRC)
record "$NAME" PASS "each disk's fleecing blocks are released exactly once, in order, after its own stream and before the next disk starts; nothing is left on the fleecing storage ($VOLID)"
