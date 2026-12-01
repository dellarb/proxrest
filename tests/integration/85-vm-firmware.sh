#!/bin/bash
# Exercise native VM backup and same-VMID restore with EFI, TPM and an excluded disk.
. "$(dirname "$0")/lib.sh"
ID=9906
NAME=vm-firmware-and-excluded-volume
S=restic-local
IMAGE=/var/lib/vz/fixtures/cirros.img
guard_id "$ID"
[ -s "$IMAGE" ]
if qm status "$ID" >/dev/null 2>&1 || pct status "$ID" >/dev/null 2>&1; then
  echo "fixture ID $ID already exists" >&2
  exit 1
fi

finish() {
  local status=$?
  destroy_guest "$ID" || status=1
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT

qm create "$ID" --name restic-efi-tpm --memory 256 --cores 1 --bios ovmf --scsihw virtio-scsi-pci \
  --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=0 --tpmstate0 local-lvm:1,version=v2.0 \
  --scsi0 "local-lvm:0,import-from=$IMAGE" --scsi1 local-lvm:1,backup=0 \
  --serial0 socket --vga serial0 --net0 virtio,bridge=vmbr0 --boot order=scsi0
uid() { qm config "$ID" | sed -nE 's/^meta:.*[, ]uid=([[:alnum:]]+).*/\1/p'; }
UID_BEFORE=$(uid)
[ -n "$UID_BEFORE" ]

for dev in scsi0 efidisk0 tpmstate0; do vm_disk_sum "$ID" "$dev"; done > "$RESULTS/$NAME.before"
vzdump "$ID" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.backup" 2>&1
VOL=$(newest_volid "$S" "$ID")
[ -n "$VOL" ]
restic_env "$S"
RESTIC_JSON="$RESULTS/$NAME.snapshots"
restic snapshots --no-lock --tag "pve-restic,backup:${VOL##*/}" --json > "$RESTIC_JSON"
python3 - "$RESTIC_JSON" "$UID_BEFORE" <<'PY'
import json, sys
items = json.load(open(sys.argv[1]))
parts = []
for item in items:
    assert f'guest:{sys.argv[2]}' in item['tags'], item['tags']
    parts += [t.partition(':')[2] for t in item['tags'] if t.startswith('component:')]
assert sorted(parts) == ['commit', 'config', 'disk-drive-efidisk0', 'disk-drive-scsi0', 'disk-drive-tpmstate0'], parts
PY

qmrestore "$VOL" "$ID" --storage local-lvm --force 1 > "$RESULTS/$NAME.restore" 2>&1
qm status "$ID" | grep -qx 'status: stopped'
[ "$(uid)" = "$UID_BEFORE" ]
for dev in scsi0 efidisk0 tpmstate0; do vm_disk_sum "$ID" "$dev"; done > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
qm config "$ID" > "$RESULTS/$NAME.config"
if grep -q '^scsi1:' "$RESULTS/$NAME.config"; then exit 1; fi
qm start "$ID"
wait_boot "$ID" 400 'login:'
record "$NAME" PASS "original UID and all included disk bytes preserved, excluded disk absent, EFI guest boots"
