#!/bin/bash
# Full single-host regression matrix. Run ON the disposable PVE host as root:
#   RESULTS=/root/results PROXREST_DEB=/root/pve-restic_<version>_all.deb bash tests/integration/run-all.sh
# Prereqs: /etc/pve-restic-disposable marker, the storages named in MATRIX_BACKENDS (default
# restic-local/-rest/-remote), and fixtures from 01-fixtures.sh (VM 9901, CT 9902). Host-specific paths and
# endpoints come from the untracked local.conf; see local.conf.example.
D=$(dirname "$0")
. "$D/lib.sh"
mv -f "$RESULTS/results.jsonl" "$RESULTS/results.$(date +%s).jsonl" 2>/dev/null || true
run_case() {
  local script=$1; shift
  bash "$D/$script" "$@" || record "script-${script%.sh}" FAIL "nonzero exit ($*)"
}
targets=(9913 9915)
vm_target=9910
ct_target=9920
for s in $MATRIX_BACKENDS; do
  targets+=("$vm_target" "$ct_target")
  run_case 10-vm-roundtrip.sh "$s" "$vm_target"
  run_case 20-ct-roundtrip.sh "$s" "$ct_target"
  vm_target=$((vm_target + 1))
  ct_target=$((ct_target + 1))
done
run_case 30-failures.sh restic-rest
pve-restic unlock restic-rest >/dev/null 2>&1 || record stale-lock-cleanup FAIL "could not unlock restic-rest"
run_case 35-mount-loss.sh
run_case 36-stale-locks.sh
run_case 37-native-cancel.sh
run_case 40-retention.sh
run_case 41-backup-notes-protection.sh
run_case 42-fleecing-release.sh
run_case 45-hostile-restore-paths.sh
run_case 46-namespace-browse.sh
# The installer case reinstalls the exact package the host runs, so it only makes sense with the
# candidate's own .deb (PROXREST_DEB=/path/to/pve-restic_<version>_all.deb). Without it the case is recorded
# as not run, which is not a pass.
if [ -n "${PROXREST_DEB:-}" ]; then run_case 43-installer-fleecing.sh "$PROXREST_DEB"; else
  record installer-fleecing INFO "not run: PROXREST_DEB is unset, so the installed package could not be reinstalled"
fi
run_case 50-restore-variants.sh
run_case 60-staging.sh
run_case 70-manual-extract.sh restic-remote
run_case 84-tls-rejection.sh
run_case 85-vm-firmware.sh
run_case 86-repository-copy.sh
run_case 87-check-modes.sh
run_case 88-verification-modes.sh
run_case 89-orphan-cleanup.sh
run_case 90-privileged-ct.sh
run_case 91-host-config-export.sh
run_case 93-tls-pinning.sh
run_case 94-rate-compression.sh
run_case 95-secrets-notification.sh
run_case 98-batch-mount.sh
run_case 99-validation-cache.sh
for gap in network full restore-interrupt restore-full delete; do
  run_case 96-failure-gaps.sh "$gap"
done
for id in "${targets[@]}"; do
  destroy_guest "$id" >/dev/null 2>&1 || record "cleanup-$id" FAIL "could not remove test guest"
done
python3 - "$RESULTS/results.jsonl" <<'PY'
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
for r in rows: print(f"{r['status']:5} {r['test']}")
print(f"PASS={sum(r['status']=='PASS' for r in rows)} FAIL={sum(r['status']=='FAIL' for r in rows)} INFO={sum(r['status']=='INFO' for r in rows)}")
sys.exit(any(r['status'] == 'FAIL' for r in rows))
PY
