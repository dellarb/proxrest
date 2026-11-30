#!/bin/bash
# Stop-mode backup, cross-storage restore (lvmthin -> dir/qcow2), overwrite needs explicit force.
. "$(dirname "$0")/lib.sh"
bash "$(dirname "$0")/10-vm-roundtrip.sh" restic-local 9913 stop local || true

# overwrite: restoring onto an existing VMID must be refused without --force
V=$(newest_volid restic-local $VM_SRC)
if qmrestore "$V" 9913 --storage local-lvm > "$RESULTS/overwrite-noforce.log" 2>&1; then
  record restore-overwrite-guard FAIL "restore over existing VMID succeeded without --force"
else
  qmrestore "$V" 9913 --storage local-lvm --force 1 > "$RESULTS/overwrite-force.log" 2>&1 \
    && record restore-overwrite-guard PASS "refused without --force ($(grep -m1 -oE 'already exists|exists' "$RESULTS/overwrite-noforce.log")); succeeded with --force 1; status $(qm status 9913)" \
    || record restore-overwrite-guard FAIL "forced restore failed: $(tail -2 "$RESULTS/overwrite-force.log")"
fi
qm status $VM_SRC | grep -q running || qm start $VM_SRC
