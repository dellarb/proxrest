#!/bin/bash
# Full single-host spike regression. Run ON the disposable PVE host as root:
#   RESULTS=/root/spike-results bash tests/integration/run-all.sh
# Prereqs: /etc/pve-restic-disposable marker, storages restic-local/-rest/-remote (see docs/test-runbook.md),
# fixtures from 01-fixtures.sh (VM 9901, CT 9902).
D=$(dirname "$0")
. "$D/lib.sh"
mv -f "$RESULTS/results.jsonl" "$RESULTS/results.$(date +%s).jsonl" 2>/dev/null || true
for s in restic-local restic-rest restic-remote; do
  bash "$D/10-vm-roundtrip.sh" $s 99$((RANDOM % 5 + 10)) || true
  bash "$D/20-ct-roundtrip.sh" $s 99$((RANDOM % 5 + 20)) || true
done
bash "$D/30-failures.sh" restic-rest || true
pve-restic unlock restic-rest >/dev/null 2>&1 || true   # stale locks left by deliberately killed restic
bash "$D/40-retention.sh" || true
bash "$D/50-restore-variants.sh" || true
bash "$D/60-staging.sh" || true
bash "$D/70-manual-extract.sh" restic-remote || true
for id in $(seq 9910 9949); do destroy_guest $id >/dev/null 2>&1 || true; done
python3 - "$RESULTS/results.jsonl" <<'PY'
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
for r in rows: print(f"{r['status']:5} {r['test']}")
print(f"PASS={sum(r['status']=='PASS' for r in rows)} FAIL={sum(r['status']=='FAIL' for r in rows)} INFO={sum(r['status']=='INFO' for r in rows)}")
PY
