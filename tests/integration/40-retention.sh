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
  assert_no_match "$ART/$file.log" '(^|[[:space:]])(error|fatal|failed|refused)(:|[[:space:]]|$)|still present|left untouched' -i
}

qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"
native backup-other vzdump "$VM_SRC" --storage "$S2" --mode snapshot --fleecing enabled=1,storage=local-lvm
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
expected = {sid for sid, snap in old.items()
            if uuid and {'pve-restic', f'backup:{uuid}'}.issubset(snap.get('tags') or [])}
if uuid:
    assert len(expected) == 4, (uuid, expected)
assert old.keys() - new.keys() == expected, (old.keys() - new.keys(), expected)
assert not new.keys() - old.keys(), new.keys() - old.keys()
PY
}

# The native task summary PVE prints is the operator-visible pruning result: it counts every entry
# PVE received the 'remove' mark for as pruned. An unsuccessful deletion must never be counted.
CASE=native-prune-summary
native prune-with-summary pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu
assert_grep '^pruned 1 backup\(s\)' "$ART/prune-with-summary.log"
assert_no_match "$ART/prune-with-summary.log" 'not counted as pruned|NOT deleted|UNCERTAIN'

CASE=retention-scoped
inventory before
native dry-run pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu --dry-run 1
grep -E "^[^[:space:]]+/$REMOVE[[:space:]].*[[:space:]]remove$" "$ART/dry-run.log"
grep -E "^[^[:space:]]+/$KEEP[[:space:]].*[[:space:]]keep$" "$ART/dry-run.log"
awk -v storage="$S:" 'index($1, storage)==1 { n++ } END { exit n!=2 }' "$ART/dry-run.log"
inventory after-dry-run
assert_delta before after-dry-run
native prune pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu
inventory after-prune
assert_delta before after-prune "$REMOVE"
record "$CASE" PASS "exactly the expired commit and its three components removed"

CASE=delete-point
native free pvesm free "$S2:$DELETE_VOL"
inventory after-free
assert_delta after-prune after-free "$DELETE"
record "$CASE" PASS "exactly the selected commit and its three components removed"
