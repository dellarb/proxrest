#!/bin/bash
# Exercise native Restic verification modes against a disposable loopback repository.
. "$(dirname "$0")/lib.sh"
NAME=check-modes
S=restic-check-modes-test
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
if ss -H -ltn 'sport = :18004' | grep -q .; then
  echo 'refusing: loopback test port 18004 is already in use' >&2
  exit 1
fi
/usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:18004 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do
  kill -0 "$SERVER"
  curl -s --max-time 1 -o /dev/null http://127.0.0.1:18004/ && break
  sleep 0.1
done
kill -0 "$SERVER"
pvesm add restic "$S" --restic-repo rest:http://127.0.0.1:18004/test --content backup
ADDED=1
pve-restic set-secret "$S" repo < "$W/password" >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
printf 'verification fixture\n' > "$W/fixture"
RESTIC_REPOSITORY=rest:http://127.0.0.1:18004/test RESTIC_PASSWORD_FILE="$W/password" \
  restic backup "$W/fixture" > "$RESULTS/$NAME.backup" 2>&1
for mode in structural sample full; do
  args=()
  [ "$mode" != sample ] || args=(--read-data-subset=1/2)
  [ "$mode" != full ] || args=(--read-data)
  pve-restic check "$S" "${args[@]}" > "$RESULTS/$NAME.$mode" 2>&1
  grep -q 'no errors were found' "$RESULTS/$NAME.$mode"
done
if pve-restic check "$S" --no-lock > "$RESULTS/$NAME.rejected" 2>&1; then exit 1; fi
grep -q 'unsupported check option' "$RESULTS/$NAME.rejected"
PACK=$(find "$W/repo/test/data" -type f -print -quit)
[ -n "$PACK" ]
python3 - "$PACK" <<'PY'
import sys
with open(sys.argv[1], 'r+b') as pack:
    byte = pack.read(1)
    assert byte
    pack.seek(0)
    pack.write(bytes([byte[0] ^ 1]))
PY
if pve-restic check "$S" --read-data > "$RESULTS/$NAME.corrupt" 2>&1; then exit 1; fi
grep -qiE 'error|invalid|corrupt' "$RESULTS/$NAME.corrupt"
record "$NAME" PASS "structural, sample and full checks succeeded; unsupported option and corrupt pack rejected"
