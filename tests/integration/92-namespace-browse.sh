#!/bin/bash
# Uses the small, isolated loopback repository created by tests/lab/shared-repository.sh.
. "$(dirname "$0")/lib.sh"
RUN=$1
[[ "$RUN" =~ ^[a-f0-9]{12}$ ]]
SID=restic-browse-$RUN
NAME=namespace-browse
restic_env restic-rest
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
finish() {
  local rc=$?
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$SID" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$rc"
}
trap finish EXIT

pvesm add restic "$SID" --restic-repo "rest:http://127.0.0.1:8001/spike/joint-$RUN" \
  --username "$RESTIC_REST_USERNAME" --namespace "peer-$RUN" --content backup
ADDED=1
pve-restic set-secret "$SID" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
pve-restic set-secret "$SID" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null
pve-restic list "$SID" --json > "$RESULTS/$NAME.catalogue"
pvesm list "$SID" --vmid 9901 > "$RESULTS/$NAME.full"
pvesm set "$SID" --restic-list-namespace "source-$RUN"
pvesm list "$SID" --vmid 9901 > "$RESULTS/$NAME.filtered"
python3 - "$RESULTS" "$SID" "$RUN" <<'PY'
import json, sys
from pathlib import Path
root, sid, run = sys.argv[1:]
base = Path(root)
points = json.loads((base / 'namespace-browse.catalogue').read_text())['points']
assert len(points) == 3
def native(name):
    return {line.split()[0] for line in (base / f'namespace-browse.{name}').read_text().splitlines()
            if line.startswith(sid + ':')}
full, filtered = native('full'), native('filtered')
assert full == {sid + ':' + p['volname'] for p in points}
assert len(filtered) == 2
assert filtered == {sid + ':' + p['volname'] for p in points if p['ns'] == 'source-' + run}
PY
pvesh get "/storage/$SID" --output-format json |
  python3 -c 'import json,sys; assert json.load(sys.stdin)["namespace"] == "peer-" + sys.argv[1]' "$RUN"
pvesm set "$SID" --delete restic-list-namespace
pvesm list "$SID" --vmid 9901 > "$RESULTS/$NAME.cleared"
cmp "$RESULTS/$NAME.full" "$RESULTS/$NAME.cleared"
record "$NAME" PASS "selecting and clearing the browse namespace preserved the repository and its write namespace"
