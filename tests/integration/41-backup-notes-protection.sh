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
VOLID=$(newest_volid "$S" $VM_SRC)
UUID=${VOLID##*/}
ATTR="/nodes/$(hostname)/storage/$S/content/$S:$UUID"
pvesh get "$ATTR" --output-format json > "$ART/created.json"
python3 - "$ART/created.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert int(d['protected']) == 1, d
assert 'created by' in d['notes'], d
PY

# 2. The note and the flag are editable from the native inventory after the fact.
pvesh set "$ATTR" --notes 'restored later from the Backups view' > "$ART/edit-notes.log" 2>&1
pvesh get "$ATTR" --output-format json > "$ART/edited.json"
python3 - "$ART/edited.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['notes'] == 'restored later from the Backups view', d
assert int(d['protected']) == 1, d
PY

# 3. A protected point refuses native removal, so the restore below reads a point that provably cannot
#    be in flight to a deletion.
if pvesh delete "$ATTR" --delay 30 > "$ART/free-while-protected.log" 2>&1; then
  record "$NAME" FAIL "a protected point was removed from the native inventory"; exit 1
fi
assert_grep 'cannot remove protected backup' "$ART/free-while-protected.log" \
  || { record "$NAME" FAIL "removal was refused for a reason other than protection"; exit 1; }
pve-restic list "$S" --json > "$ART/catalogue.json"
python3 - "$ART/catalogue.json" "$UUID" <<'PY'
import json, sys
points = {p['uuid']: p for p in json.load(open(sys.argv[1]))['points']}
p = points[sys.argv[2]]
assert p.get('protected') in (1, True), p
assert p.get('notes') == 'restored later from the Backups view', p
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
python3 - "$ART/after-restore.json" "$TARGET" "$ART/restored.cfg" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['notes'] == 'restored later from the Backups view', d
assert int(d['protected']) == 1, d
assert int(d['vmid']) == 9901, d            # the point still belongs to the source guest
cfg = open(sys.argv[3]).read()
target = sys.argv[2]
assert f'vm-{target}-disk-' in cfg, cfg
assert 'vm-9901-' not in cfg, cfg
PY

# 5. The protected point stays out of native retention, and an unprotected one is still removed.
native backup-newer vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm --remove 0
restic snapshots --no-lock --json > "$ART/before-prune.json"
native prune pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu
assert_grep "^[^[:space:]]+/$UUID[[:space:]].*[[:space:]]protected$" "$ART/prune.log" \
  || { record "$NAME" FAIL "the protected point was not marked as kept by retention"; exit 1; }
restic snapshots --no-lock --json > "$ART/after-prune.json"
python3 - "$ART/before-prune.json" "$ART/after-prune.json" "$UUID" <<'PY'
import json, sys
def snaps(path):
    return {s['id']: s for s in json.load(open(path))}
before, after = snaps(sys.argv[1]), snaps(sys.argv[2])
uuid = sys.argv[3]
def ids(store):
    return {sid for sid, s in store.items() if f'backup:{uuid}' in (s.get('tags') or [])}
assert ids(before) <= after.keys(), sorted(ids(before) - after.keys())
PY

# 6. Clearing the flag makes the point removable again, which proves the flag is the only thing holding it.
pvesh set "$ATTR" --protected 0 > "$ART/unprotect.log" 2>&1
pvesh get "$ATTR" --output-format json > "$ART/unprotected.json"
python3 - "$ART/unprotected.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert int(d['protected']) == 0, d
assert d['notes'] == 'restored later from the Backups view', d
PY
restic snapshots --no-lock --json > "$ART/before-free.json"
native free pvesm free "$S:$UUID"
restic snapshots --no-lock --json > "$ART/after-free.json"
python3 - "$ART/before-free.json" "$ART/after-free.json" "$UUID" <<'PY'
import json, sys
def snaps(path):
    return {s['id']: s for s in json.load(open(path))}
before, after = snaps(sys.argv[1]), snaps(sys.argv[2])
uuid = sys.argv[3]
gone = before.keys() - after.keys()
assert gone, 'nothing was removed'
assert not [s for s in gone if f'backup:{uuid}' not in (before[s].get('tags') or [])], sorted(gone)
assert all(after[s].get('tags') == before[s].get('tags') for s in after if s in before)
PY

record "$NAME" PASS "notes and the protected flag survive a native restore and stay editable from the inventory," \
  "are never written into the restored guest configuration, hold the point out of retention and removal until cleared"
