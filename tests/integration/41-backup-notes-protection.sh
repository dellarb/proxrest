#!/bin/bash
# Backup notes and the protected flag are metadata of a recovery point: they must survive a restore, stay
# editable from the native inventory afterwards, and keep the point out of a destructive path.
#
# The archive is restored through the native path (pvesm restore / qmrestore) to a second VMID, so the
# point is read back the way an operator reads it, not through the code that wrote it.
. "$(dirname "$0")/lib.sh"
NAME=notes-protection
S=restic-notes-$$
TARGET=${NOTES_TARGET:-9911}
guard_id "$TARGET"
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
ADDED=0
finish() {
  local rc=$?
  destroy_guest "$TARGET" >/dev/null 2>&1 || true
  if (( ADDED )); then pvesm remove "$S" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

# A deletable private repository: notes and protection are edited in place, so this cannot be append-only.
restic_env restic-rest
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/notes-$RUN"
restic init -q
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
  --namespace "notes-$RUN" --content backup > "$ART/add.log" 2>&1
ADDED=1
pve-restic set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
pve-restic set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null

native() {
  local file=$1; shift
  "$@" > "$ART/$file.log" 2>&1 || { record "$NAME" FAIL "native command failed: $file ($(tail -2 "$ART/$file.log"))"; exit 1; }
}
qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"

# 1. A point created with a note template and the protected flag.
native backup-annotated vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm \
  --protected 1 --notes-template 'created by {{guestname}} during the notes test'
# Native inventory address: the storage lists the point under its archive name, which is what the
# Backups view sends when a note is edited.
VOLID=$(newest_volid "$S" "$VM_SRC")
VOLNAME=${VOLID#*:}
[ -n "$VOLNAME" ] || { record "$NAME" FAIL "the point is not in the native inventory"; exit 1; }
UUID=${VOLNAME##*/}
ATTR="/nodes/$(hostname)/storage/$S/content/$S:$VOLNAME"
pvesh get "$ATTR" --output-format json > "$ART/created.json"
python3 - "$ART/created.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
# PVE returns these as strings from the extjs endpoint and as numbers from the JSON API.
assert str(d['protected']) == '1', d
assert 'created by' in d['notes'], d
PY

# 2. The note and the flag are editable from the native inventory after the fact.
pvesh set "$ATTR" --notes 'restored later from the Backups view' > "$ART/edit-notes.log" 2>&1
pvesh get "$ATTR" --output-format json > "$ART/edited.json"
python3 - "$ART/edited.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['notes'] == 'restored later from the Backups view', d
assert str(d['protected']) == '1', d
PY

# 3. A protected point refuses native removal, so the restore below reads a point that provably cannot
#    be in flight to a deletion.
if pvesh delete "$ATTR" --delay 30 > "$ART/free-while-protected.log" 2>&1; then
  record "$NAME" FAIL "a protected point was removed from the native inventory"; exit 1
fi
assert_grep 'cannot remove protected backup' "$ART/free-while-protected.log" \
  || { record "$NAME" FAIL "removal was refused for a reason other than protection"; exit 1; }
# The point is still listed and still carries the edit, read the way the Backups view reads it.
pvesm list "$S" --vmid $VM_SRC > "$ART/catalogue.txt"
grep -q "$UUID" "$ART/catalogue.txt" \
  || { record "$NAME" FAIL "the point disappeared from the native inventory after the refused removal"; exit 1; }
pvesh get "$ATTR" --output-format json > "$ART/relisted.json"
python3 - "$ART/relisted.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert str(d['protected']) == '1', d
assert d['notes'] == 'restored later from the Backups view', d
PY

# 4. Restore the annotated point through the native path: the archive's metadata must not leak into the
#    guest configuration or the restore, and the point must still be annotated afterwards.
destroy_guest "$TARGET"
native restore qmrestore "$VOLID" "$TARGET" --storage local-lvm --unique 1
qm status "$TARGET" | grep -q stopped || { record "$NAME" FAIL "restored guest not stopped"; exit 1; }
S1=$(vm_disk_sum "$TARGET" scsi1)
[ "$S1" = "$(cat "$FIX/vm-scsi1.sha256")" ] \
  || { record "$NAME" FAIL "the restored data disk differs from the fixture baseline"; exit 1; }
qm config "$TARGET" > "$ART/restored.cfg"
grep -q 'restored later from the Backups view' "$ART/restored.cfg" \
  && { record "$NAME" FAIL "the backup note was written into the restored guest configuration"; exit 1; }
grep -q '^protection:' "$ART/restored.cfg" \
  && { record "$NAME" FAIL "the protected flag was written into the restored guest configuration"; exit 1; }
pvesh get "$ATTR" --output-format json > "$ART/after-restore.json"
python3 - "$ART/after-restore.json" "$ART/restored.cfg" "$TARGET" "$VM_SRC" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['notes'] == 'restored later from the Backups view', d
assert str(d['protected']) == '1', d
cfg = open(sys.argv[2]).read()
target = sys.argv[3]
assert f'vm-{target}-disk-' in cfg, cfg
assert f'vm-{sys.argv[4]}-' not in cfg, cfg
PY

# 5. Native retention keeps both the protected point and the newest point.
native backup-newer vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm --remove 0
restic snapshots --no-lock --json > "$ART/before-prune.json"
# The preview is where retention states its decision; the apply itself prints nothing.
native prune-preview pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu --dry-run 1
assert_grep "^[^[:space:]]+/$UUID[[:space:]].*[[:space:]]protected$" "$ART/prune-preview.log" \
  || { record "$NAME" FAIL "the protected point was not marked as kept by the retention preview"; exit 1; }
native prune pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu
restic snapshots --no-lock --json > "$ART/after-prune.json"
python3 - "$ART/before-prune.json" "$ART/after-prune.json" "$UUID" <<'PY'
import json, sys
def snaps(path):
    return {s['id']: s for s in json.load(open(path))}
before, after = snaps(sys.argv[1]), snaps(sys.argv[2])
uuid = sys.argv[3]
def ids(store):
    return {sid for sid, s in store.items() if f'backup:{uuid}' in (s.get('tags') or [])}
# The protected point keeps its whole snapshot set; only the unprotected one is eligible, and it is kept
# here anyway because it is the newest of the two.
protected = ids(before)
assert protected, 'no snapshots of the protected point before pruning'
assert before.keys() == after.keys(), sorted(before.keys() - after.keys())
PY

# 6. Clearing the flag makes the point removable again, which proves the flag is the only thing holding it.
pvesh set "$ATTR" --protected 0 > "$ART/unprotect.log" 2>&1
pvesh get "$ATTR" --output-format json > "$ART/unprotected.json"
python3 - "$ART/unprotected.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert str(d['protected']) == '0', d
assert d['notes'] == 'restored later from the Backups view', d
PY
restic snapshots --no-lock --json > "$ART/before-free.json"
native free pvesm free "$S:$VOLNAME"
restic snapshots --no-lock --json > "$ART/after-free.json"
python3 - "$ART/before-free.json" "$ART/after-free.json" "$UUID" <<'PY'
import json, sys
def snaps(path):
    return {s['id']: s for s in json.load(open(path))}
before, after = snaps(sys.argv[1]), snaps(sys.argv[2])
uuid = sys.argv[3]
gone = before.keys() - after.keys()
assert gone, 'nothing was removed'
# Only snapshots of the freed point go; everything else keeps its tags, and the newest point (which the
# backup run itself republished) is still there.
def owns(tags):
    # A point's snapshots are its components ('backup:') and its metadata revisions ('metadata-for:').
    return f'backup:{uuid}' in tags or f'metadata-for:{uuid}' in tags
owned = {s for s, snap in before.items() if owns(snap.get('tags') or [])}
assert gone == owned, (sorted(gone), sorted(owned))
kept = [s for s in before if s in after]
assert kept, 'the removal took every snapshot'
for s in kept:
    assert after[s].get('tags') == before[s].get('tags'), (s, after[s]['tags'], before[s]['tags'])
PY

record "$NAME" PASS "notes and the protected flag survive a native restore and stay editable from the inventory," \
  "are never written into the restored guest configuration, hold the point out of retention and removal until cleared"
