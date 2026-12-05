#!/bin/bash
# Native web UI regression, driven in a real browser against the disposable host.
#
# Run from the WORKSTATION (not the host): the browser is headless Chromium here, the host is only the
# target. The three helpers in tests/gui/ are the ones an operator's clicks exercise.
#
#   PVE_URL=https://10.1.1.12:8006 PVE_PASS=... bash tests/gui/run-all.sh <storage> <vm-source> <ct-source>
#
# <storage> must be a Restic storage on the host holding at least one VM and one container recovery point,
# created through the native provider (the matrix's restic-local qualifies). The setup case creates and
# removes its own storage below the loopback mount at $TEST_MOUNT; every call to this script is a separate
# browser launch, so there is no state to share with the host's helper.
#
# Environment:
#   PVE_URL, PVE_PASS     credentials for the host's web UI (never committed, never echoed)
#   TEST_MOUNT            loop-mounted repository parent for the setup case (default /mnt/restic-local)
#   GUI_SETUP=0           skip the setup case (e.g. it was run in the same pass already)
#   CHROME, PW_CORE       browser binary and Playwright module, as the helpers expect
#   RESULTS               artifact directory (default: ./gui-results)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
RESULTS=${RESULTS:-$PWD/gui-results}
mkdir -p "$RESULTS"
STORAGE=${1:?storage with a VM and a CT recovery point}
VM_SRC=${2:-9901}
CT_SRC=${3:-9902}
VM_TARGET=${GUI_VM_TARGET:-9941}
CT_TARGET=${GUI_CT_TARGET:-9942}
TEST_MOUNT=${TEST_MOUNT:-/mnt/restic-local}
TEST_ID=restic-web-$(tr -d '-' </proc/sys/kernel/random/uuid | cut -c1-8)
RECORDS=$RESULTS/gui.jsonl
: > "$RECORDS"

die() { echo "gui/run-all.sh: $*" >&2; exit 64; }
[ -n "${PVE_URL:-}" ] || die "PVE_URL is not set"
[ -n "${PVE_PASS:-}" ] || die "PVE_PASS is not set"
for tool in node; do command -v "$tool" >/dev/null || die "$tool not found"; done

record() { # name status detail
  python3 - "$RECORDS" "$1" "$2" "${3:-}" <<'PY'
import json, sys
path, name, status, detail = sys.argv[1:5]
with open(path, 'a') as f:
    f.write(json.dumps({'test': 'gui/' + name, 'status': status, 'detail': detail}) + '\n')
PY
}

run_case() { # name logfile -- node args...
  local name=$1 log=$2; shift 3
  if node "$@" > "$RESULTS/$log" 2>&1; then
    record "$name" PASS "$(tail -1 "$RESULTS/$log")"
  else
    record "$name" FAIL "see $RESULTS/$log: $(tail -3 "$RESULTS/$log" | tr '\n' ' ')"
  fi
}

# The storage setup case is destructive only for its own storage: it initializes a repository below the
# loopback mount under a unique id and removes it again.
if [ "${GUI_SETUP:-1}" != 0 ]; then
  export TEST_ID TEST_MOUNT SCREENSHOTS=$RESULTS/screenshots
  mkdir -p "$SCREENSHOTS"
  if [ -n "${TEST_REST_URL:-}" ]; then
    export TEST_REST_URL TEST_REST_USER TEST_REST_PASSWORD TEST_REPO_PASSWORD
  fi
  run_case setup setup.log -- "$HERE/setup.js"
else
  record setup INFO "skipped (GUI_SETUP=0)"
fi

export SCREENSHOTS=$RESULTS/screenshots
mkdir -p "$SCREENSHOTS"

# Restore through the Restore button, for a VM and for a container, from the Backups view.
run_case restore-vm restore-vm.log -- "$HERE/restore.js" "$STORAGE" qemu "$VM_SRC" "$VM_TARGET"
run_case restore-ct restore-ct.log -- "$HERE/restore.js" "$STORAGE" lxc "$CT_SRC" "$CT_TARGET"

# The inventory grid with a large repository: rows populate, search and sort work, timings are recorded.
run_case inventory-timing inventory-timing.log -- "$HERE/inventory-timing.js" "$STORAGE"

python3 - "$RECORDS" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
for r in rows:
    print(f"{r['status']:5} {r['test']}: {r['detail'][:150]}")
fails = [r for r in rows if r['status'] == 'FAIL']
print(f"PASS={sum(r['status'] == 'PASS' for r in rows)} FAIL={len(fails)} INFO={sum(r['status'] == 'INFO' for r in rows)}")
sys.exit(1 if fails else 0)
PY
