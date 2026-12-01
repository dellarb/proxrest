#!/bin/bash
# Failure injection on a single host. usage: 30-failures.sh [storage]
. "$(dirname "$0")/lib.sh"
STORAGE=${1:-restic-rest}
[ "$STORAGE" = restic-rest ]
(restic_env "$STORAGE"; [ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ])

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
trap 'mountpoint -q /mnt/restic-local || mount /mnt/restic-local' EXIT
if vzdump $VM_SRC --storage restic-local --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/fail-mountguard.log" 2>&1; then
  record fail-mount-guard FAIL "backup succeeded with repository unmounted"
else
  STRAY=$(find /mnt/restic-local -mindepth 1 | wc -l)
  ST=$(pvesm status --storage restic-local 2>/dev/null | awk 'NR>1{print $3}')
  [ "$STRAY" = 0 ] && record fail-mount-guard PASS "refused: $(grep -m1 -oE 'not online|not mounted.*' "$RESULTS/fail-mountguard.log" | cut -c1-120); nothing written under unmounted path; pvesm status=$ST" \
    || record fail-mount-guard FAIL "$STRAY entries written to unmounted path"
fi
mount /mnt/restic-local
trap - EXIT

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

# --- 6. Plugin refuses deletion even when the loopback server accepts it ---
(
  restic_env restic-rest
  [ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
  S=restic-rest-append-test
  pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
    --namespace pve-dev --content backup --restic-append-only 1
  trap 'pvesm remove "$S"' EXIT
  pve-restic set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
  pve-restic set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null
  V=$(newest_volid "$S" "$VM_SRC")
  [ -n "$V" ]
  snapshot_ids() {
    restic snapshots --json | python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
  }
  BEFORE=$(snapshot_ids)
  pvesm free "$V" > "$RESULTS/fail-appendonly.log" 2>&1 || true
  AFTER=$(snapshot_ids)
  if grep -q 'append-only - deletion disabled' "$RESULTS/fail-appendonly.log" && [ "$BEFORE" = "$AFTER" ]; then
    record append-only-plugin PASS "explicit deletion refused and all snapshots preserved"
  else
    record append-only-plugin FAIL "missing refusal or snapshot inventory changed"
  fi
  pvesm prune-backups "$S" --keep-last 1 --vmid "$VM_SRC" --type qemu > "$RESULTS/fail-appendonly-prune.log" 2>&1
  NOW=$(snapshot_ids)
  if grep -q 'append-only: not removing' "$RESULTS/fail-appendonly-prune.log" && [ "$NOW" = "$AFTER" ]; then
    record append-only-prune PASS "retention refused and all snapshots preserved"
  else
    record append-only-prune FAIL "missing refusal or snapshot inventory changed"
  fi
)
# Exercise server enforcement only on an isolated, disposable loopback repository.
(
  umask 077
  W=$(mktemp -d)
  cleanup_append_only() {
    if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
    rm -rf "$W"
  }
  trap cleanup_append_only EXIT
  mkdir "$W/repo"
  export RESTIC_REPOSITORY=rest:http://127.0.0.1:8002/test RESTIC_PASSWORD_FILE="$W/password"
  cat /proc/sys/kernel/random/uuid > "$RESTIC_PASSWORD_FILE"
  unset RESTIC_REST_USERNAME RESTIC_REST_PASSWORD
  /usr/bin/restic-rest-server --append-only --no-auth --listen 127.0.0.1:8002 --path "$W/repo" \
    > "$RESULTS/append-only-local-server.log" 2>&1 &
  SERVER=$!
  for _ in $(seq 1 20); do
    kill -0 "$SERVER"
    curl -s --max-time 1 -o /dev/null http://127.0.0.1:8002/ && break
    sleep 0.1
  done
  kill -0 "$SERVER"
  restic init > "$RESULTS/append-only-local-init.log" 2>&1
  printf 'append-only test\n' | restic backup --stdin --stdin-filename fixture.txt -q
  SNAP=$(restic snapshots --json | python3 -c 'import json,sys; s,=json.load(sys.stdin); print(s["id"])')
  restic forget "$SNAP" > "$RESULTS/fail-appendonly-server.log" 2>&1 || true
  STILL=$(restic snapshots --json | python3 -c 'import json,sys; s,=json.load(sys.stdin); print(s["id"])')
  if [ "$STILL" = "$SNAP" ] && grep -q 403 "$RESULTS/fail-appendonly-server.log"; then
    record append-only-server PASS "local append-only server returned HTTP 403 and kept the exact snapshot"
  else
    record append-only-server FAIL "see fail-appendonly-server.log"
    exit 1
  fi
)
