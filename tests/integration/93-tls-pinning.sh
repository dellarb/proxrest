#!/bin/bash
# TLS trust: untrusted refused with fingerprint hint, correct pin works, wrong pin refused.
. "$(dirname "$0")/lib.sh"
NAME=tls-pinning
S=restic-pin-test
W=$(mktemp -d)
finish() {
  local status=$?
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  [ ! -e /etc/pve/priv/storage/$S.ca.pem ] || { echo 'pin file left behind' >&2; status=1; }
  if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  rm -rf -- "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
mkdir "$W/repo"
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 -subj '/CN=127.0.0.1' \
  -addext 'subjectAltName=IP:127.0.0.1' -keyout "$W/key" -out "$W/cert" > "$RESULTS/$NAME.cert" 2>&1
FP=$(openssl x509 -in "$W/cert" -noout -fingerprint -sha256 | sed 's/^.*=//')
if ss -H -ltn 'sport = :18007' | grep -q .; then echo 'port 18007 in use' >&2; exit 1; fi
/usr/bin/restic-rest-server --tls --tls-cert "$W/cert" --tls-key "$W/key" --no-auth --listen 127.0.0.1:18007 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do curl -ks --max-time 1 -o /dev/null https://127.0.0.1:18007/ && break; sleep 0.1; done
URL=rest:https://127.0.0.1:18007/test
# 1. untrusted: refused, message carries the fingerprint, nothing stored
if pvesm add restic "$S" --restic-repo "$URL" --content backup > "$RESULTS/$NAME.untrusted" 2>&1; then ADDED=1; exit 1; fi
grep -q "set restic-fingerprint to $FP" "$RESULTS/$NAME.untrusted"
! pvesm status 2>/dev/null | grep -q "^$S "
# 2. wrong pin refused
BAD=$(printf '00:%.0s' $(seq 1 31))00
if pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint "$BAD" --content backup > "$RESULTS/$NAME.wrong" 2>&1; then ADDED=1; exit 1; fi
grep -q 'does not match' "$RESULTS/$NAME.wrong"
if pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint nonsense --content backup > "$RESULTS/$NAME.malformed" 2>&1; then ADDED=1; exit 1; fi
# 3. correct pin: add, init, status ok, pin file 0600
pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint "$FP" --content backup
ADDED=1
[ "$(stat -c %a /etc/pve/priv/storage/$S.ca.pem)" = 600 ]
cat /proc/sys/kernel/random/uuid | pve-restic set-secret "$S" repo >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
pve-restic status "$S" > "$RESULTS/$NAME.status" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status"
record "$NAME" PASS "untrusted refused with fingerprint hint; wrong and malformed pins refused; correct pin initialises and works"
