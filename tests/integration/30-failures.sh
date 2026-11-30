#!/bin/bash
# Failure injection on a single host. usage: 30-failures.sh [storage]
. "$(dirname "$0")/lib.sh"
STORAGE=${1:-restic-rest}

points() { pve-restic list "$1" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d["points"]), len(d["incomplete"]), len(d["rejected"]))'; }

# --- 1. restic killed while streaming the second VM disk ---
qm status $VM_SRC | grep -q running || qm start $VM_SRC
read -r P0 I0 _ <<<"$(points "$STORAGE")"
( vzdump $VM_SRC --storage "$STORAGE" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-vm-kill.log" 2>&1; echo "exit=$?" >> "$RESULTS/fail-vm-kill.log" ) &
BG=$!
for _ in $(seq 1 600); do grep -q 'streaming drive-scsi1' "$RESULTS/fail-vm-kill.log" 2>/dev/null && break; sleep 0.1; done
sleep 0.5
pkill -KILL -f 'restic backup --stdin --stdin-filename drive-scsi1.raw' && log "killed restic mid-stream"
wait $BG || true
read -r P1 I1 _ <<<"$(points "$STORAGE")"
LEFT=$( { pgrep -x restic || true; pgrep -x nbdfuse || true; } | wc -l)
FLEECE=$(lvs --noheadings -o lv_name pve | grep -c fleece || true)
if grep -q 'exit=0' "$RESULTS/fail-vm-kill.log"; then record fail-vm-restic-killed FAIL "vzdump reported success"
elif [ "$P1" != "$P0" ]; then record fail-vm-restic-killed FAIL "recovery point count changed $P0 -> $P1"
else record fail-vm-restic-killed PASS "task failed; points unchanged ($P0); incomplete groups $I0 -> $I1; leftover restic/nbdfuse procs: $LEFT; fleecing LVs: $FLEECE; qm status: $(qm status $VM_SRC)"; fi

# retry succeeds
if vzdump $VM_SRC --storage "$STORAGE" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-vm-retry.log" 2>&1; then
  read -r P2 _ _ <<<"$(points "$STORAGE")"; record fail-vm-retry PASS "points $P1 -> $P2"
else record fail-vm-retry FAIL "$(tail -2 "$RESULTS/fail-vm-retry.log")"; fi

# --- 2. CT tar producer killed ---
pct status $CT_SRC | grep -q running || pct start $CT_SRC
read -r P0 _ _ <<<"$(points "$STORAGE")"
# slow the producer down with a large file so it can be caught
pct exec $CT_SRC -- sh -c 'head -c 400000000 /dev/urandom > /fixture-big.bin'
( vzdump $CT_SRC --storage "$STORAGE" --mode snapshot --bwlimit 20000 > "$RESULTS/fail-ct-kill.log" 2>&1; echo "exit=$?" >> "$RESULTS/fail-ct-kill.log" ) &
BG=$!
KILLED=0
for _ in $(seq 1 600); do
  if pkill -KILL -f "tar cpf - .*--directory=/" ; then KILLED=1; break; fi; sleep 0.1
done
wait $BG || true
pct exec $CT_SRC -- rm -f /fixture-big.bin
read -r P1 I1 _ <<<"$(points "$STORAGE")"
if [ $KILLED = 0 ]; then record fail-ct-producer-killed FAIL "could not catch tar"
elif grep -q 'exit=0' "$RESULTS/fail-ct-kill.log"; then record fail-ct-producer-killed FAIL "vzdump reported success"
elif [ "$P1" != "$P0" ]; then record fail-ct-producer-killed FAIL "recovery point count changed $P0 -> $P1"
else record fail-ct-producer-killed PASS "task failed: $(grep -m1 'ERROR: Backup' "$RESULTS/fail-ct-kill.log" | cut -c1-160); points unchanged; leftover restic procs: $(pgrep -xc restic || true); /run/pve-restic: $(ls /run/pve-restic | wc -l) entries"; fi

# --- 3. local mount guard ---
umount /mnt/restic-local
if vzdump $VM_SRC --storage restic-local --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-mountguard.log" 2>&1; then
  record fail-mount-guard FAIL "backup succeeded with repository unmounted"
else
  STRAY=$(find /mnt/restic-local -mindepth 1 | wc -l)
  ST=$(pvesm status --storage restic-local 2>/dev/null | awk 'NR>1{print $3}')
  [ "$STRAY" = 0 ] && record fail-mount-guard PASS "refused: $(grep -m1 -oE 'not online|not mounted.*' "$RESULTS/fail-mountguard.log" | cut -c1-120); nothing written under unmounted path; pvesm status=$ST" \
    || record fail-mount-guard FAIL "$STRAY entries written to unmounted path"
fi
mount /mnt/restic-local

# --- 4. wrong repository password: classified, no init ---
cp /etc/pve/priv/storage/$STORAGE.restic-pw /root/pw.bak
trap 'cp /root/pw.bak /etc/pve/priv/storage/$STORAGE.restic-pw' EXIT
echo "definitely-wrong" > /etc/pve/priv/storage/$STORAGE.restic-pw
S=$(pve-restic status "$STORAGE" | awk '/^state/{print $2}' || true)
I=$(pve-restic init "$STORAGE" 2>&1 || true)
vzdump $VM_SRC --storage "$STORAGE" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-wrongpw.log" 2>&1 && WP=success || WP=failed
cp /root/pw.bak /etc/pve/priv/storage/$STORAGE.restic-pw; trap - EXIT; rm -f /root/pw.bak
LEAK=$(grep -c 'definitely-wrong' "$RESULTS/fail-wrongpw.log" || true)
[ "$S" = wrong-password ] && [ "$WP" = failed ] && [[ $I == *refusing* ]] && [ "$LEAK" = 0 ] \
  && record fail-wrong-password PASS "status=$S; init: $I; vzdump $WP: $(grep -m1 ERROR "$RESULTS/fail-wrongpw.log" | cut -c1-120); secret not in log" \
  || record fail-wrong-password FAIL "status=$S init=$I vzdump=$WP leak=$LEAK"

# --- 5. endpoint becomes unreachable (rest-server stopped) ---
systemctl stop rest-spike
trap 'systemctl start rest-spike' EXIT
S=$(timeout 120 pve-restic status restic-rest | awk '/^state/{print $2}' || true)
PS=$(pvesm status --storage restic-rest 2>/dev/null | awk 'NR>1{print $3}' || true)
vzdump $VM_SRC --storage restic-rest --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-unreach.log" 2>&1 && UR=success || UR=failed
systemctl start rest-spike; trap - EXIT; sleep 1
[ "$S" = unavailable ] && [ "$UR" = failed ] && record fail-unreachable PASS "status=$S; pvesm status=$PS; vzdump failed: $(grep -m1 -E 'ERROR|not online' "$RESULTS/fail-unreach.log" | cut -c1-140)" \
  || record fail-unreachable FAIL "status=$S vzdump=$UR"

# --- 6. append-only: plugin refuses deletion, server enforces independently ---
V=$(newest_volid restic-remote $VM_SRC)
BEFORE=$(pve-restic list restic-remote --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["points"]))')
pvesm free "$V" > "$RESULTS/fail-appendonly.log" 2>&1 || true
AFTER=$(pve-restic list restic-remote --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["points"]))')
if grep -q 'append-only - deletion disabled' "$RESULTS/fail-appendonly.log" && [ "$BEFORE" = "$AFTER" ]; then
  record append-only-plugin PASS "pvesm free refused by plugin (note: pvesm exits 0, error is in the worker output); points $BEFORE -> $AFTER"
else record append-only-plugin FAIL "points $BEFORE -> $AFTER: $(head -2 "$RESULTS/fail-appendonly.log")"; fi
P=$(pvesm prune-backups restic-remote --keep-last 1 --vmid $VM_SRC --type qemu 2>&1 | tail -3)
NOW=$(pve-restic list restic-remote --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["points"]))')
[ "$NOW" = "$AFTER" ] && record append-only-prune PASS "prune-backups on append-only storage removed nothing; output: $P" \
  || record append-only-prune FAIL "points $AFTER -> $NOW"
SNAP=$( (restic_env restic-remote; restic snapshots --json --tag component:config | python3 -c 'import json,sys;print(json.load(sys.stdin)[0]["id"])') )
(restic_env restic-remote; restic forget "$SNAP") > "$RESULTS/fail-appendonly-server.log" 2>&1 || true
STILL=$( (restic_env restic-remote; restic snapshots --json | python3 -c "import json,sys;print(sum(1 for s in json.load(sys.stdin) if s['id']=='$SNAP'))") )
if [ "$STILL" = 1 ] && grep -q 403 "$RESULTS/fail-appendonly-server.log"; then
  record append-only-server PASS "server rejected raw restic forget with 403; snapshot intact (note: restic forget still exited 0)"
else record append-only-server FAIL "snapshot present=$STILL: $(head -2 "$RESULTS/fail-appendonly-server.log")"; fi
