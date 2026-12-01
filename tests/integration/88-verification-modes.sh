#!/bin/bash
# Back up a stopped disposable VM or CT fixture in each verification mode.
. "$(dirname "$0")/lib.sh"
NAME=verification-modes
S=restic-verification-test
VM=${VM_SRC_OVERRIDE:-9901}
KIND=${GUEST_KIND:-qemu}
guard_id "$VM"
# The fixture is shared by earlier cases in run-all.sh, which may leave it running; stop it first.
case "$KIND" in
  qemu) qm stop "$VM" --skiplock 1 >/dev/null 2>&1 || true ;;
  lxc) pct stop "$VM" >/dev/null 2>&1 || true ;;
esac
case "$KIND" in
  qemu) [ "$(qm status "$VM")" = 'status: stopped' ]; FLEECE=(--fleecing enabled=1,storage=local-lvm) ;;
  lxc) [ "$(pct status "$VM")" = 'status: stopped' ]; FLEECE=() ;;
  *) echo 'unsupported guest kind' >&2; exit 1 ;;
esac
W=$(mktemp -d)
finish() {
  local status=$?
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  rm -rf -- "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
mkdir "$W/repo"
cat /proc/sys/kernel/random/uuid > "$W/password"
if ss -H -ltn 'sport = :18005' | grep -q .; then
  echo 'refusing: loopback test port 18005 is already in use' >&2
  exit 1
fi
/usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:18005 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do
  kill -0 "$SERVER"
  curl -s --max-time 1 -o /dev/null http://127.0.0.1:18005/ && break
  sleep 0.1
done
kill -0 "$SERVER"
pvesm add restic "$S" --restic-repo rest:http://127.0.0.1:18005/test --content backup
ADDED=1
pve-restic set-secret "$S" repo < "$W/password" >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
for mode in basic enhanced; do
  pvesm set "$S" --restic-verify "$mode" >/dev/null
  vzdump "$VM" --storage "$S" --mode stop "${FLEECE[@]}" > "$RESULTS/$NAME.$mode" 2>&1
  grep -q 'Backup job finished successfully' "$RESULTS/$NAME.$mode"
  grep -Eq "basic component summary and inventory checks: [0-9]+\\.[0-9]{3}s \\(mode $mode\\)" "$RESULTS/$NAME.$mode"
done
if grep -q 'enhanced verification of' "$RESULTS/$NAME.basic"; then exit 1; fi
grep -q 'enhanced verification of' "$RESULTS/$NAME.enhanced"
grep -q 'committed and discoverable' "$RESULTS/$NAME.enhanced"
pve-restic list "$S" --json > "$RESULTS/$NAME.points"
python3 - "$RESULTS/$NAME.points" "$VM" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert len(data['points']) == 2, data
assert all(p['vmid'] == int(sys.argv[2]) for p in data['points'])
assert not data['rejected'] and not data['incomplete'], data
PY
record "$NAME" PASS "Basic and Enhanced backups committed discoverable points; Enhanced readback ran"
