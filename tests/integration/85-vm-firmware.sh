#!/bin/bash
# Exercise native VM backup and same-VMID restore with EFI, TPM and an excluded disk.
. "$(dirname "$0")/lib.sh"
ID=9906
NAME=vm-firmware-and-excluded-volume
S=restic-local
IMAGE=${PROXREST_EFI_IMAGE:-/mnt/restic-local/fixtures/debian-13-genericcloud-amd64.qcow2}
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

qm create "$ID" --name restic-efi-tpm --memory 512 --cores 1 --bios ovmf --scsihw virtio-scsi-pci \
  --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=0 --tpmstate0 local-lvm:1,version=v2.0 \
  --scsi0 "local-lvm:0,import-from=$IMAGE" --scsi1 local-lvm:1,backup=0 \
  --serial0 socket --vga std --net0 virtio,bridge=vmbr0 --boot order=scsi0
uid() { qm config "$ID" | sed -nE 's/^meta:.*[, ]uid=([[:alnum:]]+).*/\1/p'; }
UID_BEFORE=$(uid)
[ -n "$UID_BEFORE" ]
# Prove the fixture can boot from this firmware and console before taking its backup.
qm start "$ID"
wait_boot "$ID" 400 'login:'
qm shutdown "$ID" --timeout 90
qm status "$ID" | grep -qx 'status: stopped'

for dev in scsi0 efidisk0 tpmstate0; do vm_disk_sum "$ID" "$dev"; done > "$RESULTS/$NAME.before"
vzdump "$ID" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.backup" 2>&1
VOL=$(newest_volid "$S" "$ID")
[ -n "$VOL" ]
restic_env "$S"
RESTIC_JSON="$RESULTS/$NAME.snapshots"
restic snapshots --no-lock --tag "pve-restic,backup:${VOL##*/}" --json > "$RESTIC_JSON"
TPM_SNAPSHOT=$(python3 - "$RESTIC_JSON" "$UID_BEFORE" <<'PY'
import json, sys
items = json.load(open(sys.argv[1]))
parts = []
for item in items:
    assert f'guest:{sys.argv[2]}' in item['tags'], item['tags']
    parts += [t.partition(':')[2] for t in item['tags'] if t.startswith('component:')]
assert sorted(parts) == ['commit', 'config', 'disk-drive-efidisk0', 'disk-drive-scsi0', 'disk-drive-tpmstate0-backup'], parts
tpm, = [s["id"] for s in items if "component:disk-drive-tpmstate0-backup" in s["tags"]]
print(tpm)
PY
)
# PVE starts swtpm while making the backup snapshot of a stopped VM.
head -n 2 "$RESULTS/$NAME.before" > "$RESULTS/$NAME.expected"
restic dump --no-lock "$TPM_SNAPSHOT" /drive-tpmstate0-backup.raw |
  sha256sum | cut -d' ' -f1 >> "$RESULTS/$NAME.expected"

qmrestore "$VOL" "$ID" --storage local-lvm --force 1 > "$RESULTS/$NAME.restore" 2>&1
qm status "$ID" | grep -qx 'status: stopped'
[ "$(uid)" = "$UID_BEFORE" ]
for dev in scsi0 efidisk0 tpmstate0; do vm_disk_sum "$ID" "$dev"; done > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.expected" "$RESULTS/$NAME.after"
qm config "$ID" > "$RESULTS/$NAME.config"
if grep -q '^scsi1:' "$RESULTS/$NAME.config"; then exit 1; fi
qm start "$ID"
wait_boot "$ID" 400 'login:'
record "$NAME" PASS "original UID and all included disk bytes preserved, excluded disk absent, EFI guest boots"
