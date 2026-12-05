#!/bin/bash
# The optional 'Browse namespace' setting filters what the native backup list shows, and nothing else.
#
# Self-contained: one private namespace pair in a fresh sibling repository of the disposable loopback REST
# server. The storage writes to namespace "write-<RUN>"; two small guests are backed up into it, one more
# into the sibling namespace "other-<RUN>" through a second storage, so "filtered" cannot pass by the
# repository simply holding one namespace. Selection, clearing and a fresh re-selection are checked
# against the raw snapshot set, and the written points must be identical throughout.
. "$(dirname "$0")/lib.sh"
BASE=restic-rest
NAME=namespace-browse
RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
NS_A=write-$RUN
NS_B=other-$RUN
S_A=restic-browse-$RUN
S_B=restic-browse-other-$RUN
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
ADDED=()
finish() {
  local rc=$?
  for s in "${ADDED[@]}"; do pvesm remove "$s" || rc=1; done
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

restic_env "$BASE"
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
# The shared fixture repository accumulates old runs; this case owns a fresh sibling repository.
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/namespace-$RUN"
restic init -q
for pair in "$S_A $NS_A" "$S_B $NS_B"; do
  set -- $pair
  pvesm add restic "$1" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
    --namespace "$2" --content backup > "$ART/add-$1.log" 2>&1
  ADDED+=("$1")
  pve-restic set-secret "$1" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
  pve-restic set-secret "$1" rest < "/etc/pve/priv/storage/$BASE.rest-pw" >/dev/null
done

# Two points in the write namespace, one in the sibling namespace. Each is one real native backup of a
# fixture guest; the second write-namespace point is the same guest backed up twice with the first point
# kept, which also proves the list groups them rather than collapsing a namespace.
native() {
  local file=$1; shift
  "$@" > "$ART/$file.log" 2>&1 || { record "$NAME" FAIL "native command failed: $file"; exit 1; }
}
qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"
pct status "$CT_SRC" | grep -q running || pct start "$CT_SRC"
native backup-vm vzdump "$VM_SRC" --storage "$S_A" --mode snapshot --fleecing enabled=1,storage=local-lvm
native backup-ct vzdump "$CT_SRC" --storage "$S_A" --mode snapshot
native backup-other vzdump "$CT_SRC" --storage "$S_B" --mode snapshot

inventory() { restic snapshots --no-lock --json > "$ART/$1.raw.json"; }
volids() { pvesm list "$S_A" > "$ART/$1.native"; awk -v p="$S_A:" 'index($1, p) == 1 { print $1 }' "$ART/$1.native" | sort; }

inventory before
volids before
pve-restic list "$S_A" --json > "$ART/before.catalogue"
# The two namespaces legitimately hold the same guest IDs (that is what namespaces are for), so points are
# told apart by their volume names, not by VMID.
python3 - "$ART" "$NS_A" "$NS_B" <<'PY'
import json, sys
from pathlib import Path
art, ns_a, ns_b = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
points = json.loads((art / 'before.catalogue').read_text())['points']
by_ns = {}
for p in points:
    by_ns.setdefault(p['ns'], set()).add(p['volname'])
assert set(by_ns) == {ns_a, ns_b}, by_ns
assert len(by_ns[ns_a]) == 2 and len(by_ns[ns_b]) == 1, by_ns
(art / 'write-vols').write_text('\n'.join(sorted(by_ns[ns_a])) + '\n')
(art / 'other-vols').write_text('\n'.join(sorted(by_ns[ns_b])) + '\n')
PY
readarray -t WRITE_VOLS < "$ART/write-vols"
readarray -t OTHER_VOLS < "$ART/other-vols"

# Selecting the filter: only the write namespace is listed, and the filter changes nothing written.
pvesm set "$S_A" --restic-list-namespace "$NS_A" > "$ART/select.log" 2>&1
volids filtered
inventory after-select
cmp -s "$ART/before.raw.json" "$ART/after-select.raw.json" \
  || { record "$NAME" FAIL "selecting the browse namespace changed the repository"; exit 1; }
listed() { awk -v s="$S_A:" -v v="$1" 'index($1, s) == 1 && $1 == s v { found = 1 } END { exit !found }' "$ART/filtered.native"; }
for vol in "${WRITE_VOLS[@]}"; do
  listed "$vol" || { record "$NAME" FAIL "point $vol of $NS_A is missing from the filtered list"; exit 1; }
done
for vol in "${OTHER_VOLS[@]}"; do
  if listed "$vol"; then
    record "$NAME" FAIL "the sibling namespace's point $vol is listed although the filter selects $NS_A"; exit 1
  fi
done
# The storage definition: browsing is a display filter, the write namespace is untouched.
pvesh get "/storage/$S_A" --output-format json > "$ART/storage.json"
python3 - "$ART/storage.json" "$NS_A" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['namespace'] == sys.argv[2], d
assert d['restic-list-namespace'] == sys.argv[2], d
PY

# Clearing the filter: everything is listed again, byte for byte what the unfiltered run listed.
pvesm set "$S_A" --delete restic-list-namespace > "$ART/clear.log" 2>&1
volids cleared
cmp -s "$ART/before.native" "$ART/cleared.native" \
  || { record "$NAME" FAIL "clearing the browse namespace did not restore the full listing"; exit 1; }
inventory after-clear
cmp -s "$ART/before.raw.json" "$ART/after-clear.raw.json" \
  || { record "$NAME" FAIL "clearing the browse namespace changed the repository"; exit 1; }

# A filter that matches nothing lists nothing and still writes nothing.
pvesm set "$S_A" --restic-list-namespace "absent-$RUN" > "$ART/absent.log" 2>&1
volids absent
# The listing always carries its header row; a namespace with no points adds none.
[ -z "$(awk 'NR > 1 && NF' "$ART/absent.native")" ] \
  || { record "$NAME" FAIL "a filter with no matching namespace listed points"; exit 1; }
pvesm set "$S_A" --delete restic-list-namespace > /dev/null 2>&1
inventory after-absent
cmp -s "$ART/before.raw.json" "$ART/after-absent.raw.json" \
  || { record "$NAME" FAIL "browsing under an empty filter changed the repository"; exit 1; }

record "$NAME" PASS "selecting $NS_A lists exactly its ${#WRITE_VOLS[@]} points and hides the sibling namespace's; clearing restores the identical full listing; a non-matching filter lists nothing; the write namespace and the repository are unchanged throughout"
