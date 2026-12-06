#!/bin/bash
# Native VM backup (vzdump) + native restore (qmrestore) round trip.
# usage: 10-vm-roundtrip.sh <storage> <target-vmid> [mode] [restore-storage]
. "$(dirname "$0")/lib.sh"
STORAGE=$1; TARGET=$2; MODE=${3:-snapshot}; RSTORE=${4:-local-lvm}
guard_id "$TARGET"
NAME="vm-roundtrip-$STORAGE-$MODE-$RSTORE"

if [ "$MODE" = stop ]; then qm stop $VM_SRC >/dev/null 2>&1 || true; else qm status $VM_SRC | grep -q running || qm start $VM_SRC; fi
log "vzdump $VM_SRC -> $STORAGE ($MODE)"
START=$(date +%s)
if ! vzdump $VM_SRC --storage "$STORAGE" --mode "$MODE" --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.backup.log" 2>&1; then
  record "$NAME" FAIL "vzdump failed: $(tail -3 "$RESULTS/$NAME.backup.log")"; exit 1
fi
BDUR=$(( $(date +%s) - START ))
VOLID=$(newest_volid "$STORAGE" $VM_SRC)
log "backup volid $VOLID (${BDUR}s)"

# Stop the source fixture after the backup so its own writes cannot change the restore comparison.
RESTART_SOURCE=0
if qm status "$VM_SRC" | grep -qx 'status: running'; then
  trap 'if (( RESTART_SOURCE )); then qm start "$VM_SRC"; fi' EXIT
  qm stop "$VM_SRC"
  RESTART_SOURCE=1
fi
SRC0=$(vm_disk_sum "$VM_SRC" scsi0)
SRC1=$(vm_disk_sum "$VM_SRC" scsi1)
destroy_guest "$TARGET"
START=$(date +%s)
if ! qmrestore "$VOLID" "$TARGET" --storage "$RSTORE" --unique 1 > "$RESULTS/$NAME.restore.log" 2>&1; then
  record "$NAME" FAIL "qmrestore failed: $(tail -3 "$RESULTS/$NAME.restore.log")"; exit 1
fi
RDUR=$(( $(date +%s) - START ))
qm status "$TARGET" | grep -q stopped || { record "$NAME" FAIL "restored guest not stopped"; exit 1; }

# Restore placement: the restored guest must own freshly allocated volumes named after the target. The
# provider hands PVE a disk map whose storage field is blank, and PVE allocates from it; an archived
# "vm-<source>-disk-N" line copied verbatim makes the restored guest share the source guest's disks, and
# qmrestore still reports success. Assert the config, the allocation, and that the source is untouched.
qm config "$TARGET" > "$RESULTS/$NAME.restored.cfg"
PLACE=1; PDETAIL=""
if grep -E '^(scsi|virtio|sata|ide)[0-9]+:' "$RESULTS/$NAME.restored.cfg" | grep -vq "\(^\|[:/]\)vm-$TARGET-disk-"; then
  PLACE=0; PDETAIL="$PDETAIL; a restored disk line does not name vm-$TARGET-disk-*"
fi
if grep -q "vm-$VM_SRC-" "$RESULTS/$NAME.restored.cfg"; then
  PLACE=0; PDETAIL="$PDETAIL; the restored config names the source guest's volumes"
fi
pvesm list "$RSTORE" > "$RESULTS/$NAME.target.volumes"
for dev in $(grep -Eo "vm-$TARGET-disk-[0-9]+(\.[a-z]+)?" "$RESULTS/$NAME.restored.cfg" | sort -u); do
  grep -q "$dev" "$RESULTS/$NAME.target.volumes" || { PLACE=0; PDETAIL="$PDETAIL; $dev was named but not allocated"; }
done
[ "$(vm_disk_sum "$VM_SRC" scsi0)" = "$SRC0" ] \
  || { PLACE=0; PDETAIL="$PDETAIL; the source boot disk changed during the restore"; }
[ "$(vm_disk_sum "$VM_SRC" scsi1)" = "$SRC1" ] \
  || { PLACE=0; PDETAIL="$PDETAIL; the source data disk changed during the restore"; }
[ $PLACE = 1 ] || { record "$NAME" FAIL "restore placement:$PDETAIL"; exit 1; }
if (( RESTART_SOURCE )); then qm start "$VM_SRC"; RESTART_SOURCE=0; fi

S1=$(vm_disk_sum "$TARGET" scsi1)
S0=$(vm_disk_sum "$TARGET" scsi0)
# expected scsi0 = bytes captured in the backup (boot disk changes while running)
P0=$(pve-restic list "$STORAGE" --json | python3 -c "
import json,sys; d=json.load(sys.stdin); u='${VOLID##*/}'
p=[x for x in d['points'] if x['uuid']==u][0]; print(p['components']['disk-drive-scsi0'])")
E0=$( (restic_env "$STORAGE"; restic dump "$P0" /drive-scsi0.raw) | sha256sum | cut -d" " -f1)
OK=1; DETAIL="backup ${BDUR}s restore ${RDUR}s; own disks vm-$TARGET-disk-*, source untouched"
[ "$S1" = "$(cat "$FIX/vm-scsi1.sha256")" ] && DETAIL="$DETAIL; scsi1 fixture match" || { OK=0; DETAIL="$DETAIL; scsi1 MISMATCH"; }
[ "$S0" = "$E0" ] && DETAIL="$DETAIL; scsi0 == backed-up stream" || { OK=0; DETAIL="$DETAIL; scsi0 MISMATCH"; }
if [ "$MODE" = stop ]; then
  [ "$S0" = "$(cat "$FIX/vm-scsi0.sha256")" ] && DETAIL="$DETAIL; scsi0 fixture match" || DETAIL="$DETAIL; scsi0 differs from pristine image (guest booted before)"
fi
qm start "$TARGET"
if wait_boot "$TARGET" 400; then DETAIL="$DETAIL; boots"; else OK=0; DETAIL="$DETAIL; BOOT FAILED"; fi
qm stop "$TARGET" >/dev/null
[ $OK = 1 ] && record "$NAME" PASS "$DETAIL ($VOLID)" || { record "$NAME" FAIL "$DETAIL ($VOLID)"; exit 1; }
