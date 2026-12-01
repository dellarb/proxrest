#!/bin/bash
# Stop-mode backup, cross-storage restore and native overwrite/identity guards.
. "$(dirname "$0")/lib.sh"
trap 'qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"' EXIT
bash "$(dirname "$0")/10-vm-roundtrip.sh" restic-local 9913 stop local

V=$(newest_volid restic-local "$VM_SRC")
if qmrestore "$V" 9913 --storage local-lvm > "$RESULTS/overwrite-noforce.log" 2>&1 \
  || ! grep -q 'already exists' "$RESULTS/overwrite-noforce.log"; then
  record restore-overwrite-guard FAIL "missing existing-VMID refusal; see overwrite-noforce.log"
  exit 1
fi
if qmrestore "$V" 9913 --storage local-lvm --force 1 > "$RESULTS/overwrite-identity.log" 2>&1 \
  || ! grep -q 'backup belongs to another guest' "$RESULTS/overwrite-identity.log"; then
  record restore-overwrite-guard FAIL "missing guest identity refusal; see overwrite-identity.log"
  exit 1
fi
if ! qmrestore "$V" 9913 --storage local-lvm --force 1 --allow-identity-mismatch 1 > "$RESULTS/overwrite-force.log" 2>&1 \
  || ! qm status 9913 | grep -qx 'status: stopped' \
  || [ "$(vm_disk_sum 9913 scsi1)" != "$(cat "$FIX/vm-scsi1.sha256")" ]; then
  record restore-overwrite-guard FAIL "explicit override failed, guest started or data disk changed"
  exit 1
fi
record restore-overwrite-guard PASS "existing-VMID and identity guards enforced; explicit override restored a stopped VM with matching data"
