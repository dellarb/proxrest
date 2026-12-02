#!/bin/bash
# Measure native bandwidth limit and compression pass-through on a disposable loopback repository.
. "$(dirname "$0")/lib.sh"
NAME=rate-compression
S=restic-rate-test
VM=9964
guard_id "$VM"
if qm status "$VM" >/dev/null 2>&1 || pct status "$VM" >/dev/null 2>&1; then
  echo "refusing to overwrite guest $VM" >&2; exit 1
fi
W=$(mktemp -d)
finish() {
  local status=$?
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  if [ "${CREATED:-0}" = 1 ]; then destroy_guest "$VM" || status=1; fi
  rm -rf -- "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
qm create "$VM" --name rate-fixture --memory 128 --scsihw virtio-scsi-pci >/dev/null
CREATED=1
qm set "$VM" --scsi1 local-lvm:1 >/dev/null
DISK=$(qm config "$VM" | awk -F'[ ,]' '$1=="scsi1:"{print $2}')
DEV=$(pvesm path "$DISK")
lvchange -ay "$(echo "$DEV" | sed 's#/dev/##')" >/dev/null 2>&1 || true
[ -b "$DEV" ] || { echo "guest disk $DEV is not a block device" >&2; exit 1; }
if ss -H -ltn 'sport = :18008' | grep -q .; then echo 'port 18008 in use' >&2; exit 1; fi
cat /proc/sys/kernel/random/uuid > "$W/password"

# fresh repository per run (no deduplication across runs); args: label, vzdump extra args..., compression
run() {
  local label=$1 comp=$2; shift 2
  rm -rf "$W/repo"; mkdir "$W/repo"
  /usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:18008 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
  SERVER=$!
  for _ in $(seq 1 30); do curl -s --max-time 1 -o /dev/null http://127.0.0.1:18008/ && break; sleep 0.1; done
  pvesm add restic "$S" --restic-repo rest:http://127.0.0.1:18008/test --content backup --restic-compression "$comp"
  ADDED=1
  pve-restic set-secret "$S" repo < "$W/password" >/dev/null
  pve-restic init "$S" > /dev/null 2>&1
  local t0=$SECONDS
  vzdump "$VM" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm "$@" > "$RESULTS/$NAME.$label" 2>&1
  local dt=$((SECONDS - t0))
  grep -q 'Backup job finished successfully' "$RESULTS/$NAME.$label"
  local bytes; bytes=$(du -sb "$W/repo/test/data" | cut -f1)
  echo "$label seconds=$dt repo_data_bytes=$bytes" | tee -a "$RESULTS/$NAME.summary"
  pvesm remove "$S"; ADDED=0
  kill "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=
}
: > "$RESULTS/$NAME.summary"
# A: incompressible 64 MiB -> upload limit governs elapsed time
dd if=/dev/urandom of="$DEV" bs=1M count=64 conv=fsync status=none
run unlimited auto
run limited-4MiBs auto --bwlimit 4096
# B: fully compressible guest disk -> stored size depends on compression mode
python3 - "$DEV" "$(blockdev --getsize64 "$DEV")" <<'PY'
import os, sys
pattern = b'pve-restic compressible fixture line 0123456789abcdef\n'
chunk = (pattern * (1024 * 1024 // len(pattern) + 1))[:1024 * 1024]
remaining = int(sys.argv[2])
with open(sys.argv[1], 'r+b', buffering=0) as f:
    while remaining:
        block = chunk[:min(len(chunk), remaining)]
        f.write(block)
        remaining -= len(block)
    os.fsync(f.fileno())
PY
run compress-off off
run compress-max max
python3 - "$RESULTS/$NAME.summary" <<'PY'
import re, sys
r = {m.group(1): (int(m.group(2)), int(m.group(3))) for m in re.finditer(r'^(\S+) seconds=(\d+) repo_data_bytes=(\d+)', open(sys.argv[1]).read(), re.M)}
assert r['limited-4MiBs'][0] >= r['unlimited'][0] + 8, r      # 64 MiB at 4 MiB/s needs >= ~16 s
assert r['compress-max'][1] * 2 < r['compress-off'][1], r     # the other guest disk also contributes data
PY
record "$NAME" PASS "$(tr '\n' ';' < "$RESULTS/$NAME.summary")"
