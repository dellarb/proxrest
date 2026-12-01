#!/bin/bash
# Run from the workstation with SSH access to the disposable source and nested peer.
# Usage: shared-repository.sh <source-ssh-config> <peer-ssh-config> [artifact-dir]
set -euo pipefail
SRC_CFG=$1
PEER_CFG=$2
ART=${3:-./shared-repository-results}
mkdir -p "$ART"
src() { ssh -F "$SRC_CFG" -o BatchMode=yes pve-dev "$@"; }
peer() { ssh -F "$PEER_CFG" -o BatchMode=yes proxrest-dr "$@"; }

src 'test "$(hostname -s)" = pve-dev && test -f /etc/pve-restic-disposable'
peer 'test "$(hostname -s)" = pve-dr && test -f /etc/pve-restic-disposable'
USER_NAME=$(src 'pvesh get /storage/restic-rest --output-format json' |
  python3 -c 'import json,sys; c=json.load(sys.stdin); assert c["restic-repo"] == "rest:http://127.0.0.1:8001/spike/repo"; print(c["username"])')
[[ "$USER_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]
peer '! qm status 9901 >/dev/null 2>&1 && ! pct status 9901 >/dev/null 2>&1 && ! qm status 9939 >/dev/null 2>&1 && ! qm status 9940 >/dev/null 2>&1'

RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
SID=restic-joint-$RUN
NS1=source-$RUN
NS2=peer-$RUN
PATH_PART=/spike/joint-$RUN
READ_MOUNT=/run/proxrest-test-mount-$RUN
SRC_ADDED=0
PEER_ADDED=0
PEER_CLONED=0
TARGETS=()
finish() {
  local rc=$?
  if [ -n "${SRC_WRITER:-}" ]; then wait "$SRC_WRITER" || rc=1; fi
  if [ -n "${PEER_WRITER:-}" ]; then wait "$PEER_WRITER" || rc=1; fi
  if [ -n "${READER:-}" ]; then
    src "if mountpoint -q '$READ_MOUNT'; then fusermount3 -u '$READ_MOUNT'; fi; rmdir '$READ_MOUNT'" || rc=1
    wait "$READER" 2>/dev/null || true
  fi
  for id in "${TARGETS[@]}"; do peer "qm destroy '$id' --purge 1" || rc=1; done
  if (( PEER_CLONED )); then peer 'qm destroy 9901 --purge 1' || rc=1; fi
  if (( PEER_ADDED )); then peer "pvesm remove '$SID'" || rc=1; fi
  if (( SRC_ADDED )); then src "pvesm remove '$SID'" || rc=1; fi
  exit "$rc"
}
trap finish EXIT

src "pvesm add restic '$SID' --restic-repo 'rest:http://127.0.0.1:8001$PATH_PART' --username '$USER_NAME' --namespace '$NS1' --shared 1 --content backup"
SRC_ADDED=1
peer "pvesm add restic '$SID' --restic-repo 'rest:http://10.0.2.2:8001$PATH_PART' --username '$USER_NAME' --namespace '$NS2' --shared 1 --content backup"
PEER_ADDED=1
for part in repo rest; do
  FILE=restic-pw
  if [ "$part" = rest ]; then FILE=rest-pw; fi
  src "pve-restic set-secret '$SID' '$part' < '/etc/pve/priv/storage/restic-rest.$FILE'" >/dev/null
  src "cat '/etc/pve/priv/storage/$SID.$FILE'" | peer "pve-restic set-secret '$SID' '$part'" >/dev/null
done
src "pve-restic init '$SID'" > "$ART/init.log"
peer 'qm clone 9961 9901 --full 1 --name pve-dr-shared-test' > "$ART/clone.log"
PEER_CLONED=1

src "vzdump 9901 --storage '$SID' --mode snapshot --fleecing enabled=1,storage=local-lvm" > "$ART/source-backup.log" 2>&1 &
SRC_WRITER=$!
peer "vzdump 9901 --storage '$SID' --mode stop --fleecing enabled=1,storage=local-lvm" > "$ART/peer-backup.log" 2>&1 &
PEER_WRITER=$!
writer_status=0
wait "$SRC_WRITER" || writer_status=1
wait "$PEER_WRITER" || writer_status=1
SRC_WRITER=
PEER_WRITER=
[ "$writer_status" = 0 ]

peer "pvesm set '$SID' --namespace '$NS1' && qm set 9901 --name pve-dr-renamed && vzdump 9901 --storage '$SID' --mode stop --fleecing enabled=1,storage=local-lvm" > "$ART/peer-shared-namespace.log" 2>&1
src "pve-restic list '$SID' --json" > "$ART/source.json"
peer "pve-restic list '$SID' --json" > "$ART/peer.json"
peer "pvesm list '$SID' --vmid 9901" > "$ART/peer-native.txt"
python3 - "$ART" "$SID" "$NS1" "$NS2" <<'PY' > "$ART/selected"
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
sid, src_ns, peer_ns = sys.argv[2:]
source = json.loads((path / 'source.json').read_text())['points']
peer = json.loads((path / 'peer.json').read_text())['points']
assert source == peer and len(source) == 3, (source, peer)
assert all(p['vmid'] == 9901 and p['type'] == 'qemu' for p in source)
assert len({p['volname'] for p in source}) == 3
src, = [p for p in source if p['ns'] == src_ns and p['node'] == 'pve-dev']
remote, = [p for p in source if p['ns'] == peer_ns and p['node'] == 'pve-dr']
renamed, = [p for p in source if p['ns'] == src_ns and p['node'] == 'pve-dr']
assert src['guest'] != remote['guest'] == renamed['guest']
assert remote['name'] != renamed['name']
native = {l.split()[0] for l in (path / 'peer-native.txt').read_text().splitlines() if l.strip()}
assert {sid + ':' + p['volname'] for p in source}.issubset(native)
print(sid + ':' + src['volname'], sid + ':' + remote['volname'])
PY
read -r SRC_VOL PEER_VOL < "$ART/selected"

src "mkdir '$READ_MOUNT'; . /root/proxrest-review/integration/lib.sh; restic_env '$SID'; exec timeout 120 restic mount '$READ_MOUNT'" > "$ART/read-lock.log" 2>&1 &
READER=$!
for _ in $(seq 1 30); do
  if src "mountpoint -q '$READ_MOUNT'"; then break; fi
  kill -0 "$READER"
  sleep 1
done
src "mountpoint -q '$READ_MOUNT'"
raw_snapshot_ids() {
  src ". /root/proxrest-review/integration/lib.sh; restic_env '$SID'; restic snapshots --no-lock --json" |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}
raw_snapshot_ids > "$ART/before-snapshots.txt"
peer "pvesm free '$SRC_VOL'" > "$ART/blocked-delete.log" 2>&1 || true
grep -Ei 'unable to create lock|failed to lock|already locked' "$ART/blocked-delete.log"
peer "pve-restic list '$SID' --json" > "$ART/after-blocked-delete.json"
cmp "$ART/peer.json" "$ART/after-blocked-delete.json"
raw_snapshot_ids > "$ART/after-snapshots.txt"
cmp "$ART/before-snapshots.txt" "$ART/after-snapshots.txt"
src "fusermount3 -u '$READ_MOUNT' && rmdir '$READ_MOUNT'"
wait "$READER" || true
READER=

EXPECTED=$(src 'cat /root/proxrest-review/results/fixtures/vm-scsi1.sha256')
for id in 9939 9940; do
  vol=$SRC_VOL
  if [ "$id" = 9940 ]; then vol=$PEER_VOL; fi
  TARGETS+=("$id")
  peer "qmrestore '$vol' '$id' --storage local-lvm" > "$ART/restore-$id.log" 2>&1
  ACTUAL=$(peer ". /root/validation/integration/lib.sh; vm_disk_sum '$id' scsi1")
  [ "$EXPECTED" = "$ACTUAL" ]
done
printf '%s\n' 'PASS distinct host and guest identities, namespace handling, native cross-host restores, and active reader protection'
