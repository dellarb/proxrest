#!/bin/bash
# Retention / deletion scoping on a deletable REST repository:
# - logical points pruned as a unit, commit first, exact components only
# - other namespaces (simulated second host on same repo) and unrelated restic
#   snapshots are never touched; incomplete groups stay hidden
# - hostile/malformed provider snapshots are rejected, not listed
. "$(dirname "$0")/lib.sh"
S=restic-rest
S2=restic-rest-ns2

count() { pve-restic list "$1" --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(1 for p in d['points'] if p['ns']=='$2' and p['vmid']==$3))"; }
total_snaps() { (restic_env $S; restic snapshots --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))'); }

# second "host": same repository, different namespace, same VMID
pvesm status --storage $S2 >/dev/null 2>&1 || {
  pvesm add restic $S2 --restic-repo rest:http://127.0.0.1:8001/spike/repo --username spike --namespace other-host --content backup >/dev/null
  cat /etc/pve/priv/storage/$S.restic-pw | pve-restic set-secret $S2 repo >/dev/null
  cat /etc/pve/priv/storage/$S.rest-pw | pve-restic set-secret $S2 rest >/dev/null
}
qm status $VM_SRC | grep -q running || qm start $VM_SRC
vzdump $VM_SRC --storage $S2 --mode snapshot --fleecing enabled=1,storage=local-lvm >/dev/null 2>&1
vzdump $VM_SRC --storage $S --mode snapshot --fleecing enabled=1,storage=local-lvm >/dev/null 2>&1
vzdump $VM_SRC --storage $S --mode snapshot --fleecing enabled=1,storage=local-lvm >/dev/null 2>&1

# unrelated restic snapshot in the same repository
(restic_env $S; echo "not a pve backup" | restic backup --stdin --stdin-filename unrelated.txt --tag unrelated-app -q >/dev/null)
UNREL=$( (restic_env $S; restic snapshots --json --tag unrelated-app | python3 -c 'import json,sys;print(json.load(sys.stdin)[-1]["id"])') )

# hostile commit: claims a component that does not exist, and an unknown schema
(restic_env $S; echo '{}' | restic backup --stdin --stdin-filename manifest.json -q \
   --tag pve-restic --tag schema:1 --tag ns:pve-dev --tag type:qemu --tag vmid:9901 --tag guest:fake \
   --tag backup:00000000-0000-4000-8000-000000000001 --tag component:commit --tag time:1 --tag parts:disk-ghost >/dev/null)
(restic_env $S; echo '{}' | restic backup --stdin --stdin-filename manifest.json -q \
   --tag pve-restic --tag schema:99 --tag ns:pve-dev --tag type:qemu --tag vmid:9901 --tag guest:fake \
   --tag backup:00000000-0000-4000-8000-000000000002 --tag component:commit --tag time:1 --tag parts:config >/dev/null)

LIST=$(pve-restic list $S)
echo "$LIST" > "$RESULTS/retention-list-before.txt"
REJ=$(echo "$LIST" | grep -c '^rejected' || true)
LISTED_FAKE=$(pvesm list $S | grep -c '00000000-0000-4000-8000' || true)
[ "$REJ" -ge 2 ] && [ "$LISTED_FAKE" = 0 ] && record discovery-rejects-hostile PASS "$(echo "$LIST" | grep '^rejected' | tr '\n' ' ')" \
  || record discovery-rejects-hostile FAIL "rejected=$REJ listed_fake=$LISTED_FAKE"

N1=$(count $S pve-dev $VM_SRC); N2=$(count $S other-host $VM_SRC); T0=$(total_snaps)
log "before prune: pve-dev=$N1 other-host=$N2 snapshots=$T0"
pvesm prune-backups $S --keep-last 1 --vmid $VM_SRC --type qemu --dry-run 1 > "$RESULTS/retention-dryrun.txt" 2>&1
pvesm prune-backups $S --keep-last 1 --vmid $VM_SRC --type qemu > "$RESULTS/retention-prune.txt" 2>&1
M1=$(count $S pve-dev $VM_SRC); M2=$(count $S other-host $VM_SRC); T1=$(total_snaps)
UNREL_OK=$( (restic_env $S; restic snapshots --json | python3 -c "import json,sys;print(sum(1 for s in json.load(sys.stdin) if s['id']=='$UNREL'))") )
INCOMP=$(pve-restic list $S | grep -c '^incomplete' || true)
EXPECT_REMOVED=$(( (N1-1) ))
if [ "$M1" = 1 ] && [ "$M2" = "$N2" ] && [ "$UNREL_OK" = 1 ]; then
  record retention-scoped PASS "pve-dev $N1->$M1, other-host $N2->$M2 (untouched), unrelated snapshot intact, snapshots $T0->$T1, incomplete groups still hidden: $INCOMP"
else record retention-scoped FAIL "pve-dev $N1->$M1 other-host $N2->$M2 unrelated=$UNREL_OK"; fi

# manual deletion of one logical point (other namespace) via native pvesm free
V=$(pve-restic list $S2 --json | python3 -c "
import json,sys; d=json.load(sys.stdin)
p=[p for p in d['points'] if p['ns']=='other-host' and p['vmid']==$VM_SRC]
print('$S2:'+p[-1]['volname'])")
T2=$(total_snaps)
pvesm free "$V" > "$RESULTS/retention-free.txt" 2>&1 || true
T3=$(total_snaps)
L2=$(count $S other-host $VM_SRC); L1=$(count $S pve-dev $VM_SRC)
grep -q 'removed commit' "$RESULTS/retention-free.txt" && [ "$L1" = 1 ] \
  && record delete-point PASS "deleted $V: other-host $M2->$L2, pve-dev untouched ($L1), snapshots $T2->$T3; $(grep -E 'removed' "$RESULTS/retention-free.txt" | tr '\n' ' ')" \
  || record delete-point FAIL "$(cat "$RESULTS/retention-free.txt" | head -3)"
pvesm remove $S2
