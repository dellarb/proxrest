#!/bin/bash
# Exact snapshot-set assertions on the disposable, deletable loopback REST repo.
. "$(dirname "$0")/lib.sh"
BASE=restic-rest
S=restic-retention-test
S2=restic-delete-test
RUN=$(cat /proc/sys/kernel/random/uuid)
NS=retention-$RUN
NS2=delete-$RUN
ART=$RESULTS/retention
mkdir -p "$ART"
CASE=retention-setup
ADDED=()
finish() {
  local status=$?
  for s in "${ADDED[@]}"; do pvesm remove "$s" || status=1; done
  if (( status )); then record "$CASE" FAIL "see $ART"; fi
  exit "$status"
}
trap finish EXIT

restic_env "$BASE"
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
# The shared fixture repo accumulates old runs. Keep the exact-set checks in a fresh sibling repo.
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/retention-$RUN"
restic init -q
for s in "$S" "$S2"; do
  ns=$NS
  if [ "$s" = "$S2" ]; then ns=$NS2; fi
  pvesm add restic "$s" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
    --namespace "$ns" --content backup > "$ART/add-$s.log" 2>&1
  ADDED+=("$s")
  pve-restic set-secret "$s" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
  pve-restic set-secret "$s" rest < "/etc/pve/priv/storage/$BASE.rest-pw" >/dev/null
done

inventory() { restic snapshots --json > "$ART/$1.raw.json"; }
# Run a native command and require (a) success and (b) no failure marker in its log. assert_no_match
# separates "the marker is absent" from "grep could not read the log", so a broken log file fails.
native() {
  local file=$1; shift
  "$@" > "$ART/$file.log" 2>&1 || return
  assert_no_match -i "$ART/$file.log" '(^|[[:space:]])(error|fatal|failed|refused)(:|[[:space:]]|$)|still present|left untouched'
}

qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"
native backup-other vzdump "$VM_SRC" --storage "$S2" --mode snapshot --fleecing enabled=1,storage=local-lvm \
  --protected 1 --notes-template 'original notes'
native backup-first vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm
native backup-last vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm

pve-restic list "$S" --json > "$ART/points.json"
read -r REMOVE KEEP DELETE DELETE_VOL < <(python3 - "$ART/points.json" "$NS" "$NS2" "$VM_SRC" <<'PY'
import json, sys
path, ns, ns2, vmid = sys.argv[1:]
points = json.load(open(path))['points']
def select(namespace, count):
    chosen = [p for p in points if p['ns'] == namespace]
    assert len(chosen) == count and all(p['vmid'] == int(vmid) and p['type'] == 'qemu' for p in chosen), chosen
    assert len({p['guest'] for p in chosen}) == 1, chosen
    assert all(set(p['components']) == {'config', 'disk-drive-scsi0', 'disk-drive-scsi1'} for p in chosen)
    return chosen
first, last = select(ns, 2)
other, = select(ns2, 1)
assert first['ctime'] < last['ctime']
print(first['uuid'], last['uuid'], other['uuid'], other['volname'])
PY
)

# Shares the victim's backup tag but belongs to a different application.
printf 'unrelated content\n' | restic backup --stdin --stdin-filename unrelated.txt \
  --tag unrelated-app --tag "backup:$REMOVE" -q
# Uncommitted data and invalid commits must remain hidden and physically intact.
printf 'abandoned content\n' | restic backup --stdin --stdin-filename qemu-server.conf -q \
  --tag pve-restic --tag schema:1 --tag "ns:$NS" --tag type:qemu --tag "vmid:$VM_SRC" \
  --tag guest:fixture --tag "backup:$RUN" --tag component:config
BAD=$(cat /proc/sys/kernel/random/uuid)
printf '{}\n' | restic backup --stdin --stdin-filename manifest.json -q \
  --tag pve-restic --tag schema:1 --tag "ns:$NS" --tag type:qemu --tag "vmid:$VM_SRC" \
  --tag guest:fixture --tag "backup:$BAD" --tag component:commit --tag time:1 --tag parts:disk-ghost+config

CASE=discovery-rejects-hostile
pve-restic list "$S" --json > "$ART/discovery.json"
pvesm list "$S" --vmid "$VM_SRC" > "$ART/discovery-native.txt"
python3 - "$ART/discovery.json" "$BAD" "$RUN" <<'PY'
import json, sys
path, bad, incomplete = sys.argv[1:]
data = json.load(open(path))
assert any(p['uuid'] == bad and 'missing component' in p['reason'] for p in data['rejected']), data['rejected']
assert any(p['uuid'] == incomplete for p in data['incomplete']), data['incomplete']
PY
if grep -F -e "$BAD" -e "$RUN" "$ART/discovery-native.txt"; then exit 1; fi
record "$CASE" PASS "malformed commit rejected and partial backup hidden"

assert_delta() {
  python3 - "$ART" "$1" "$2" "${3:-}" <<'PY'
import json, sys
from pathlib import Path
root, before, after, uuid = sys.argv[1:]
def inventory(name):
    return {s['id']: s for s in json.loads((Path(root) / (name + '.raw.json')).read_text())}
old, new = inventory(before), inventory(after)
expected = {sid for sid, snap in old.items() if uuid and 'pve-restic' in (snap.get('tags') or [])
            and any(f'{key}:{uuid}' in snap['tags'] for key in ('backup', 'metadata-for', 'notes-for'))}
if uuid:
    assert sum(f'backup:{uuid}' in old[sid]['tags'] for sid in expected) == 4, (uuid, expected)
assert old.keys() - new.keys() == expected, (old.keys() - new.keys(), expected)
assert not new.keys() - old.keys(), new.keys() - old.keys()
PY
}

# The native task summary PVE prints is the operator-visible pruning result: it counts every entry
# PVE received the 'remove' mark for as pruned. An unsuccessful deletion must never be counted.
#
# The native task summary PVE prints is what an operator sees: vzdump counts every entry PVE got the
# 'remove' mark for as a pruned backup. Taking keep-last=1 after this new backup leaves the two
# older points of THIS namespace expired; the newest point of the other namespace (same guest id,
# different group) must be untouched. "pruned 2" is exactly those two and nothing else.
CASE=native-prune-summary
inventory before-summary
native prune-with-summary vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm \
  --prune-backups keep-last=1
assert_grep '^INFO: pruned 2 backup' "$ART/prune-with-summary.log" \
  || { record "$CASE" FAIL "the native task did not report exactly two pruned backups"; exit 1; }
assert_no_match "$ART/prune-with-summary.log" 'not counted as pruned|NOT deleted|UNCERTAIN'
inventory after-summary
python3 - "$ART" "$REMOVE" "$KEEP" "$DELETE" <<'PY'
import json, sys
from pathlib import Path
root, remove, keep, other = sys.argv[1:]
def snaps(name):
    return {s['id']: s for s in json.loads((Path(root) / (name + '.raw.json')).read_text())}
def ids_of(store, uuid):
    return {sid for sid, snap in store.items()
            if {'pve-restic', f'backup:{uuid}'}.issubset(snap.get('tags') or [])}
before, after = snaps('before-summary'), snaps('after-summary')
gone = before.keys() - after.keys()
# keep-last=1 leaves both older points of this namespace expired; the other namespace is untouched
expired = ids_of(before, remove) | ids_of(before, keep)
assert gone == expired, (gone, expired)
assert ids_of(before, other) <= after.keys(), ids_of(before, other) - after.keys()
PY
record "$CASE" PASS "native task summary counts exactly the two expired recovery points; the other namespace survives"

# An unsuccessful deletion must be reported as such and counted as zero pruned backups.
CASE=failed-deletion-not-counted
inventory before-failure
pvesm set "$S" --restic-append-only 1 > "$ART/failure-set.log" 2>&1
native append-only-prune vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm \
  --prune-backups keep-last=1
assert_grep 'append-only: not removing' "$ART/append-only-prune.log" \
  || { record "$CASE" FAIL "append-only storage was not protected"; exit 1; }
assert_grep '^INFO: pruned 0 backup' "$ART/append-only-prune.log" \
  || { record "$CASE" FAIL "an unsuccessful deletion was counted as pruned"; exit 1; }
assert_no_match "$ART/append-only-prune.log" '^INFO: pruned [1-9]' \
  || { record "$CASE" FAIL "an unsuccessful deletion was counted as pruned"; exit 1; }
inventory after-failure
# Every recovery point that existed before the refused prune is still there (the prune run itself
# publishes one new point before retention runs, which is expected and not a deletion).
python3 - "$ART" <<'PY'
import json, sys
from pathlib import Path
root = sys.argv[1]
def snaps(name):
    return {s['id']: s for s in json.loads((Path(root) / (name + '.raw.json')).read_text())}
before, after = snaps('before-failure'), snaps('after-failure')
lost = before.keys() - after.keys()
assert not lost, sorted(lost)
PY
[ $? -eq 0 ] || { record "$CASE" FAIL "a refused deletion removed snapshots"; exit 1; }
pvesm set "$S" --restic-append-only 0 > "$ART/failure-unset.log" 2>&1
record "$CASE" PASS "append-only prune reports zero pruned backups and leaves every snapshot in place"

# The points created by the prune runs above now belong to the same guest and namespace, so the
# dry run is checked against the CURRENT inventory: exactly two listed points, one remove, one keep,
# and the same set the real prune then removes. Read the two newest points from the live repository.
CASE=retention-scoped
# The plugin's own catalogue is the authoritative list of complete points (commits validated).
pve-restic list "$S" --json > "$ART/live.json" \
  || { record "$CASE" FAIL "cannot read the current point catalogue"; exit 1; }
read -r REMOVE KEEP < <(python3 -c '
import json, sys
points = [p for p in json.load(open(sys.argv[1]))["points"] if p["ns"] == sys.argv[2] and p["vmid"] == int(sys.argv[3])]
assert points, "no recovery points in the namespace"
points.sort(key=lambda p: p["ctime"])
print(points[-2]["uuid"] if len(points) > 1 else "", points[-1]["uuid"])
' "$ART/live.json" "$NS" "$VM_SRC")
[ -n "$REMOVE" ] && [ -n "$KEEP" ] || { record "$CASE" FAIL "could not determine the current point set"; exit 1; }
inventory before
native dry-run pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu --dry-run 1
assert_grep "^[^[:space:]]+/$REMOVE[[:space:]].*[[:space:]]remove$" "$ART/dry-run.log" \
  || { record "$CASE" FAIL "the preview does not mark the expired point for removal"; exit 1; }
assert_grep "^[^[:space:]]+/$KEEP[[:space:]].*[[:space:]]keep$" "$ART/dry-run.log" \
  || { record "$CASE" FAIL "the preview does not keep the newest point"; exit 1; }
awk -v storage="$S:" 'index($1, storage)==1 { n++ } END { exit n!=2 }' "$ART/dry-run.log" \
  || { record "$CASE" FAIL "the dry run did not list exactly the two current points"; exit 1; }
inventory after-dry-run
assert_delta before after-dry-run \
  || { record "$CASE" FAIL "the preview changed the repository"; exit 1; }
native prune pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu
inventory after-prune
assert_delta before after-prune "$REMOVE" \
  || { record "$CASE" FAIL "the prune did not remove exactly the expired point"; exit 1; }
record "$CASE" PASS "preview marks exactly one point and changes nothing; the prune removes exactly that point and its three components"

CASE=protected-backup
ATTR="/nodes/$(hostname)/storage/$S2/content/$S2:$DELETE_VOL"
pvesh get "$ATTR" --output-format json > "$ART/protected-created.json"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert int(d["protected"]) == 1 and d["notes"] == "original notes", d' \
  < "$ART/protected-created.json"
pvesm set "$S2" --restic-append-only 1
pvesh set "$ATTR" --notes 'edited notes' > "$ART/protected-edit.log"
pvesm set "$S2" --restic-append-only 0
pvesh get "$ATTR" --output-format json > "$ART/protected-edited.json"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert int(d["protected"]) == 1 and d["notes"] == "edited notes", d' \
  < "$ART/protected-edited.json"
inventory before-protected-free
if pvesh delete "$ATTR" --delay 30 > "$ART/protected-free.log" 2>&1; then exit 1; fi
assert_grep 'cannot remove protected backup' "$ART/protected-free.log"
inventory after-protected-free
assert_delta before-protected-free after-protected-free
native backup-newer vzdump "$VM_SRC" --storage "$S2" --mode snapshot --fleecing enabled=1,storage=local-lvm --remove 0
inventory before-protected-prune
native keep-protected pvesm prune-backups "$S2" --keep-last 1 --vmid "$VM_SRC" --type qemu --dry-run 1
assert_grep "^[^[:space:]]+/$DELETE[[:space:]].*[[:space:]]protected$" "$ART/keep-protected.log"
native apply-keep-protected pvesm prune-backups "$S2" --keep-last 1 --vmid "$VM_SRC" --type qemu
inventory after-protected-prune
assert_delta before-protected-prune after-protected-prune
pvesh set "$ATTR" --protected 0 > "$ART/protected-clear.log"
pvesh get "$ATTR" --output-format json > "$ART/protected-cleared.json"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert int(d["protected"]) == 0 and d["notes"] == "edited notes", d' \
  < "$ART/protected-cleared.json"
record "$CASE" PASS "native protection survives an append-only notes edit and blocks deletion and retention until cleared"

CASE=delete-point
inventory before-free
native free pvesm free "$S2:$DELETE_VOL"
inventory after-free
assert_delta before-free after-free "$DELETE" \
  || { record "$CASE" FAIL "native delete did not remove exactly the selected point"; exit 1; }
record "$CASE" PASS "exactly the selected commit, components and metadata revisions removed"
