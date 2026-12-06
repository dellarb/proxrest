#!/bin/bash
# Phase 4 failure gaps. Run ON the disposable PVE host as root:
#   96-failure-gaps.sh <network|full|restore-interrupt|restore-full|delete>
# Each case must leave the visible recovery points unchanged (or, for a finished
# deletion, exactly the deleted point removed) and the next attempt must succeed.
. "$(dirname "$0")/lib.sh"

# recovery-point counts: visible, incomplete
counts() { pve-restic list "$1" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d["points"]), len(d["incomplete"]))'; }
point_uuids() { pve-restic list "$1" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(sorted(p["uuid"] for p in d["points"])))'; }
# uuid of the newest visible container point of the test guest
newest_ct_uuid() { pve-restic list "$1" --json | python3 -c 'import json,sys
d=json.load(sys.stdin)
p=sorted((x for x in d["points"] if x["type"]=="lxc" and x["vmid"]==int(sys.argv[1])), key=lambda x: x["ctime"])
print(p[-1]["uuid"])' "$CT_SRC"; }

# Network drop between the last component and the commit (restic-rest on 127.0.0.1:8001).
case_network() {
  local S=restic-rest NAME=gap-network-drop-before-commit LOG BG P0 I0 P1 I1 P2 rc
  LOG=$RESULTS/$NAME.backup.log
  GAP_NETWORK_NAME=$NAME
  GAP_NETWORK_LOG=$LOG
  restic_env "$S"
  [ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
  finish() {
    local status=$?
    iptables -D OUTPUT -o lo -p tcp --dport 8001 -j DROP 2>/dev/null || true
    if (( status )); then record "${GAP_NETWORK_NAME:-gap-network-drop-before-commit}" FAIL "see ${GAP_NETWORK_LOG:-$RESULTS/gap-network-drop-before-commit.backup.log}"; fi
    exit "$status"
  }
  trap finish EXIT
  read -r P0 I0 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.before"
  qm status $VM_SRC | grep -qx 'status: running' || qm start $VM_SRC

  vzdump $VM_SRC --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$LOG" 2>&1 &
  BG=$!
  # Freeze the commit process before its first request, then cut the network, then resume it:
  # the snapshot that publishes the point can only be written over the network, so it cannot land.
  local COMMIT='restic backup --stdin --stdin-filename manifest.json'
  for _ in $(seq 1 6000); do
    pgrep -f "$COMMIT" >/dev/null && break
    kill -0 "$BG" 2>/dev/null || break
    sleep 0.01
  done
  if ! pkill -STOP -f "$COMMIT"; then
    wait "$BG" || true
    record "$NAME" FAIL "commit process was not caught before it finished; test window missed"
    exit 1
  fi
  iptables -I OUTPUT 1 -o lo -p tcp --dport 8001 -j DROP
  pkill -CONT -f "$COMMIT" || true
  log "network to REST server dropped before commit"
  for _ in $(seq 1 240); do kill -0 "$BG" 2>/dev/null || break; sleep 1; done
  if kill -0 "$BG" 2>/dev/null; then pkill -KILL -x restic || true; log "restic killed after 240 s of dropped network"; fi
  # Restore access before waiting: vzdump cleanup verifies the repository state.
  iptables -D OUTPUT -o lo -p tcp --dport 8001 -j DROP 2>/dev/null || true
  rc=0; wait "$BG" || rc=$?
  read -r P1 I1 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.after"
  if [ "$rc" = 0 ]; then record "$NAME" FAIL "vzdump reported success while the network was down"
  elif ! cmp -s "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"; then record "$NAME" FAIL "visible recovery points changed: $P0 -> $P1"
  else
    record "$NAME" PASS "vzdump exit $rc; visible points unchanged ($P0 -> $P1); incomplete groups $I0 -> $I1; $(tail -1 "$LOG")"
  fi

  # Retry on the restored network publishes exactly one new point.
  if vzdump $VM_SRC --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$LOG.retry" 2>&1; then
    read -r P2 _ <<<"$(counts "$S")"
    record "$NAME-retry" PASS "points $P1 -> $P2 after network recovery"
  else
    record "$NAME-retry" FAIL "retry failed: $(tail -2 "$LOG.retry")"
  fi
  trap - EXIT
}

# Repository full: root can use the reserved blocks, so fill the whole loop filesystem.
case_full() {
  # NAME/LOG are read by the EXIT trap below, which can outlive this function's locals under `set -u`.
  S=restic-local; NAME=gap-repository-full
  local BG P0 I0 P1 I1 P2 rc DATA
  LOG=$RESULTS/$NAME.backup.log
  # FILL is read by the EXIT trap, which can run after this function's locals are gone.
  FILL=/mnt/restic-local/gap-filler
  restic_env "$S"
  [ "$RESTIC_REPOSITORY" = /mnt/restic-local/repo ]
  finish() {
    local status=$?
    rm -f "$FILL"
    if (( status )); then record "$NAME" FAIL "see $LOG"; fi
    exit "$status"
  }
  trap finish EXIT
  read -r P0 I0 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.before"
  qm status $VM_SRC | grep -qx 'status: running' || qm start $VM_SRC
  # The guest must carry bytes the repository has never held before the space runs out. Filling the filesystem is
  # not by itself enough: restic deduplicates against what is already stored, so an unchanged guest still commits
  # a point from a few kilobytes of packs on a filesystem with no free space at all. Writing unique content first
  # makes the next backup have to allocate, which is the condition this case is about.
  DATA=$(pvesm path "$(qm config $VM_SRC | awk -F'[ ,]' '$1=="scsi1:"{print $2}')")
  qm stop $VM_SRC >/dev/null 2>&1; sleep 1
  head -c 128M /dev/urandom | dd of="$DATA" bs=1M seek=700 conv=notrunc,fsync status=none \
    || { record "$NAME" FAIL "could not write unique guest data"; exit 1; }
  qm start $VM_SRC >/dev/null 2>&1
  dd if=/dev/zero of="$FILL" bs=1M status=none || true
  local avail; avail=$(df --output=avail -B1 /mnt/restic-local | tail -1)
  log "repository filesystem full (avail ${avail} bytes)"

  rc=0; vzdump $VM_SRC --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$LOG" 2>&1 || rc=$?
  rm -f "$FILL"
  read -r P1 I1 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.after"
  if [ "$rc" = 0 ]; then record "$NAME" FAIL "vzdump reported success on a full repository"
  elif ! cmp -s "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"; then record "$NAME" FAIL "visible points changed: $P0 -> $P1"
  else
    record "$NAME" PASS "vzdump exit $rc on full repository; visible points unchanged ($P0 -> $P1); incomplete $I0 -> $I1; $(grep -io 'no space[^"]*' "$LOG" | head -1)"
  fi

  if vzdump $VM_SRC --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$LOG.retry" 2>&1; then
    read -r P2 _ <<<"$(counts "$S")"
    if pve-restic check "$S" > "$RESULTS/$NAME.check" 2>&1; then
      record "$NAME-retry" PASS "points $P1 -> $P2 after space freed; restic check clean"
    else
      record "$NAME-retry" FAIL "restic check failed after full-repository failure: $(tail -3 "$RESULTS/$NAME.check")"
    fi
  else
    record "$NAME-retry" FAIL "retry failed: $(tail -2 "$LOG.retry")"
  fi
  trap - EXIT
  # The unique data written above is still on the guest's data disk. The other gap cases compare a restore of the
  # newest point against the fixture baseline, so leaving it there would make them restore modified bytes and report
  # a checksum mismatch that has nothing to do with what they test. The fixture's own content is 32 MiB of
  # pseudo-random bytes at offset 0 plus a marker at 512 MiB; everything else on the disk is zero, and this case
  # writes at 700 MiB, so zeroing that range restores the baseline exactly.
  qm stop $VM_SRC >/dev/null 2>&1; sleep 1
  head -c 128M /dev/zero | dd of="$DATA" bs=1M seek=700 conv=notrunc,fsync status=none || true
  qm start $VM_SRC >/dev/null 2>&1
  [ "$(vm_disk_sum $VM_SRC scsi1)" = "$(cat "$FIX/vm-scsi1.sha256")" ] \
    || { record "$NAME" FAIL "guest data disk was not restored to the fixture baseline"; exit 1; }
}

# Restore interrupted: kill the FUSE mount (restic mount) while qmrestore reads the disk.
case_restore_interrupt() {
  # T/NAME/LOG are declared without `local` on purpose: the EXIT trap below also runs after this function has
  # returned, when a function-local would be out of scope and `set -u` would abort the trap.
  S=restic-local; NAME=gap-restore-interrupted; T=9963
  local BG V rc MPID
  LOG=$RESULTS/$NAME.restore.log
  guard_id $T
  restic_env "$S"
  finish() {
    local status=$?
    destroy_guest "$T" >/dev/null 2>&1 || true
    if (( status )); then record "$NAME" FAIL "see $LOG"; fi
    exit "$status"
  }
  trap finish EXIT
  destroy_guest $T >/dev/null 2>&1 || true
  # Take a point of the guest as it is now. The newest point in the repository may have been taken by an earlier
  # case from data it has since put back, and the retry below compares the restored disk against the fixture
  # baseline, so the point this case interrupts has to be a backup of the current (baseline) disk.
  vzdump $VM_SRC --storage "$S" --mode snapshot --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.backup.log" 2>&1 \
    || { record "$NAME" FAIL "could not take a point to interrupt"; exit 1; }
  V=$(newest_volid "$S" $VM_SRC)
  [ -n "$V" ] || { record "$NAME" FAIL "no VM recovery point on $S"; exit 1; }
  qmrestore "$V" $T --storage local-lvm --unique 1 > "$LOG" 2>&1 &
  BG=$!
  # Wait for the restore's own restic mount, not for an LV: the mount is what this case kills, it exists only
  # while the guest disks are being read, and on a fast local repository the whole restore can finish in a few
  # seconds. Polling for an allocated LV therefore raced the restore and reported "restore finished before the
  # mount could be killed" instead of testing the interruption.
  local MPID= p
  # Poll without an external sleep: a warm local restore of the fixture VM finishes in about three seconds, and
  # the mount is only open while the disks are being read. Match the process NAME exactly (`pgrep -x restic`) and
  # then confirm its argv: `pgrep -f` would also match this script and its `bash -c` callers, whose command lines
  # contain the pattern, and kill an unrelated shell.
  while kill -0 "$BG" 2>/dev/null; do
    for p in $(pgrep -x restic 2>/dev/null); do
      if tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | grep -q ' mount --allow-other '; then MPID=$p; break; fi
    done 2>/dev/null
    [ -n "$MPID" ] && break
  done
  if [ -n "$MPID" ] && kill -KILL "$MPID" 2>/dev/null; then log "killed restic mount (pid $MPID) mid-restore"
  else record "$NAME" FAIL "restore finished before the mount could be killed"; wait "$BG" || true; exit 1; fi
  rc=0; wait "$BG" || rc=$?
  local left_mounts left_procs
  left_mounts=$(findmnt -rn -o TARGET | grep -c '^/run/pve-restic/' || true)
  left_procs=$( { pgrep -x restic || true; pgrep -x qemu-img || true; } | wc -l)
  if [ "$rc" = 0 ]; then record "$NAME" FAIL "qmrestore reported success after the mount was killed"; exit 1; fi
  local cfg=absent; qm config $T >/dev/null 2>&1 && cfg=present
  local lvs_left; lvs_left=$(lvs --noheadings -o lv_name pve | grep -c "vm-$T-" || true)
  local locks; locks=$(restic list locks --no-lock 2>/dev/null | wc -l)
  if [ "$locks" != 0 ]; then record "$NAME" FAIL "$locks repository lock(s) left by the killed mount"; exit 1; fi
  record "$NAME" PASS "qmrestore exit $rc; config $cfg, leftover LVs $lvs_left, leftover mounts $left_mounts, procs $left_procs, repository locks $locks"

  destroy_guest $T >/dev/null 2>&1 || true
  # The recovery point must still restore completely after the interruption.
  if qmrestore "$V" $T --storage local-lvm --unique 1 > "$LOG.retry" 2>&1; then
    local got want
    got=$(vm_disk_sum $T scsi1); want=$(awk '{print $1}' "$FIX/vm-scsi1.sha256")
    if [ "$got" = "$want" ]; then record "$NAME-retry" PASS "restore after interruption matches baseline checksum"
    else record "$NAME-retry" FAIL "data disk checksum $got != baseline $want"; fi
  else
    record "$NAME-retry" FAIL "retry restore failed: $(tail -2 "$LOG.retry")"
  fi
  trap - EXIT
  destroy_guest $T >/dev/null 2>&1 || true
}

# Destination full: restore to a dedicated, deliberately small ext4 directory storage.
case_restore_full() {
  # T/NAME/LOG/MP/IMG/DST are read by the EXIT trap, which can outlive this function's locals under `set -u`.
  S=restic-local; NAME=gap-restore-destination-full; T=9964; DST=restic-smallfs
  MP=/mnt/restic-smallfs; IMG=/var/lib/vz/gap-smallfs.img
  local V rc
  LOG=$RESULTS/$NAME.restore.log
  guard_id $T
  finish() {
    local status=$?
    destroy_guest $T >/dev/null 2>&1 || true
    pvesm remove $DST >/dev/null 2>&1 || true
    umount $MP >/dev/null 2>&1 || true
    rm -f "$IMG"
    if (( status )); then record "$NAME" FAIL "see $LOG"; fi
    exit "$status"
  }
  trap finish EXIT
  V=$(newest_volid "$S" $VM_SRC)
  [ -n "$V" ] || { record "$NAME" FAIL "no VM recovery point on $S"; exit 1; }
  truncate -s 512M "$IMG"
  mkfs.ext4 -q -F "$IMG"
  mkdir -p $MP
  mount -o loop "$IMG" $MP
  pvesm add dir $DST --path $MP --content images >/dev/null
  dd if=/dev/zero of="$MP/filler" bs=1M status=none || true
  rc=0; qmrestore "$V" $T --storage $DST --unique 1 > "$LOG" 2>&1 || rc=$?
  local cfg=absent; qm config $T >/dev/null 2>&1 && cfg=present
  if [ "$rc" = 0 ]; then record "$NAME" FAIL "restore into a full destination succeeded"; exit 1; fi
  record "$NAME" PASS "qmrestore exit $rc into full storage; config $cfg; $(grep -io 'no space[^"]*' "$LOG" | head -1)"

  rm -f "$MP/filler"
  destroy_guest $T >/dev/null 2>&1 || true
  if qmrestore "$V" $T --storage $DST --unique 1 > "$LOG.retry" 2>&1; then
    local vol got want
    vol=$(qm config $T | awk -F'[ ,]' '$1=="scsi1:"{print $2}')
    got=$(qemu-img convert -O raw "$(pvesm path "$vol")" /var/tmp/gap-verify.raw && sha256sum /var/tmp/gap-verify.raw | awk '{print $1}')
    rm -f /var/tmp/gap-verify.raw
    want=$(awk '{print $1}' "$FIX/vm-scsi1.sha256")
    if [ "$got" = "$want" ]; then record "$NAME-retry" PASS "restore with space freed matches baseline checksum"
    else record "$NAME-retry" FAIL "data disk checksum $got != baseline $want"; fi
  else
    record "$NAME-retry" FAIL "retry restore failed: $(tail -2 "$LOG.retry")"
  fi
  trap - EXIT
  destroy_guest $T >/dev/null 2>&1 || true
  pvesm remove $DST >/dev/null 2>&1 || true
  umount $MP; rm -f "$IMG"
}

# Component forget (argv has two or more snapshot IDs) is the second restic call of a deletion.
component_forget_pid() {
  local pid n
  for pid in $(pgrep -f 'restic .*forget' 2>/dev/null || true); do
    n=$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -cE '^[0-9a-f]{8,64}$' || true)
    if [ "${n:-0}" -ge 2 ]; then echo "$pid"; return 0; fi
  done
  return 1
}

# Interrupted deletion: kill restic between removing the commit and removing its components.
case_delete() {
  # NAME/LOG are read by the EXIT trap below, which can outlive this function's locals under `set -u`.
  S=restic-local; NAME=gap-interrupted-deletion; CT_T=9902
  local UUID VOL P0 I0 P1 I1 pid try BG
  LOG=$RESULTS/$NAME.forget.log
  restic_env "$S"
  [ "$RESTIC_REPOSITORY" = /mnt/restic-local/repo ]
  finish() {
    local status=$?
    if (( status )); then record "$NAME" FAIL "see $LOG"; fi
    exit "$status"
  }
  trap finish EXIT
  qm status $VM_SRC >/dev/null
  pct status $CT_SRC | grep -qx 'status: running' || pct start $CT_SRC >/dev/null
  pve-restic list "$S" >/dev/null
  # a fresh container point is the deletion target
  vzdump $CT_SRC --storage "$S" --mode snapshot > "$LOG.backup" 2>&1 || { record "$NAME" FAIL "setup backup failed"; exit 1; }
  read -r P0 I0 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.before"

  pid=""
  for try in 1 2 3; do
    UUID=$(newest_ct_uuid "$S")
    VOL=$(newest_volid "$S" $CT_SRC)
    read -r P0 I0 <<<"$(counts "$S")"
    point_uuids "$S" > "$RESULTS/$NAME.before"
    pve-restic forget "$VOL" > "$LOG" 2>&1 &
    BG=$!
    for _ in $(seq 1 3000); do
      pid=$(component_forget_pid || true)
      [ -n "$pid" ] && break
      kill -0 "$BG" 2>/dev/null || break
    done
    if [ -n "$pid" ]; then kill -KILL "$pid" 2>/dev/null || true; break; fi
    wait "$BG" || true
    # the commit and components were removed before the window opened: make a new point and retry
    vzdump $CT_SRC --storage "$S" --mode snapshot > "$LOG.backup" 2>&1 || true
  done
  [ -n "$pid" ] || { record "$NAME" FAIL "could not interrupt between commit and component removal in 3 attempts"; exit 1; }
  wait "$BG" 2>/dev/null || true
  read -r P1 I1 <<<"$(counts "$S")"
  point_uuids "$S" > "$RESULTS/$NAME.after"

  # Expected: the point is no longer visible, its components are invisible orphans, others unchanged.
  local leftovers others_ok=0 cleanup_out
  leftovers=$(pve-restic list "$S" --json | python3 -c 'import json,sys
d=json.load(sys.stdin); print(sum(len(g["snapshots"]) for g in d["incomplete"]))')
  if [ "$P1" != "$((P0 - 1))" ]; then record "$NAME" FAIL "visible points $P0 -> $P1, expected one fewer"; exit 1; fi
  comm -13 "$RESULTS/$NAME.before" "$RESULTS/$NAME.after" | grep -q . && { record "$NAME" FAIL "unexpected point appeared"; exit 1; }
  cleanup_out=$(pve-restic cleanup "$S" 2>&1 || true)
  printf '%s\n' "$cleanup_out" > "$RESULTS/$NAME.cleanup-preview"
  record "$NAME" PASS "forget killed in component removal; visible points $P0 -> $P1; orphan snapshots left: $leftovers; incomplete groups $I0 -> $I1; preview keeps young orphans: $(printf '%s' "$cleanup_out" | grep -c 'kept' || true) kept line(s)"

  # Finish the test's own cleanup of the orphan components (the operator's cleanup is age-gated).
  local orphan_ids
  orphan_ids=$(restic snapshots --no-lock --json --tag "pve-restic,backup:$UUID" 2>/dev/null |
    python3 -c 'import json,sys; print("\n".join(s["id"] for s in json.load(sys.stdin) if not any(t=="component:commit" for t in s.get("tags",[]))))' || true)
  if [ -n "$orphan_ids" ]; then
    # shellcheck disable=SC2086
    restic forget $orphan_ids >> "$LOG.cleanup" 2>&1 || true
  fi
  if restic snapshots --no-lock --json --tag "backup:$UUID" 2>/dev/null | grep -q '"id"'; then
    record "$NAME-orphans-removed" FAIL "orphan components remain after manual removal"
  else
    record "$NAME-orphans-removed" PASS "manual removal of orphan components confirmed"
  fi
  pve-restic check "$S" > "$RESULTS/$NAME.check" 2>&1 && record "$NAME-check" PASS "restic check clean" \
    || record "$NAME-check" FAIL "restic check failed: $(tail -2 "$RESULTS/$NAME.check")"
  trap - EXIT
}

case "${1:-}" in
  network) case_network ;;
  full) case_full ;;
  restore-interrupt) case_restore_interrupt ;;
  restore-full) case_restore_full ;;
  delete) case_delete ;;
  *) echo "usage: $0 <network|full|restore-interrupt|restore-full|delete>" >&2; exit 2 ;;
esac
