#!/bin/bash
# Verify the default trust policy against a fresh, self-signed loopback endpoint.
. "$(dirname "$0")/lib.sh"
NAME=tls-untrusted-endpoint
S=restic-untrusted-tls-test
W=$(mktemp -d)
finish() {
  local status=$?
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  rm -rf "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
mkdir "$W/repo"
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 -subj '/CN=127.0.0.1' \
  -addext 'subjectAltName=IP:127.0.0.1' -keyout "$W/key" -out "$W/cert" > "$RESULTS/$NAME.cert" 2>&1
/usr/bin/restic-rest-server --tls --tls-cert "$W/cert" --tls-key "$W/key" --no-auth \
  --listen 127.0.0.1:8004 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 20); do
  kill -0 "$SERVER"
  curl -ks --max-time 1 -o /dev/null https://127.0.0.1:8004/ && break
  sleep 0.1
done
kill -0 "$SERVER"
if pvesm add restic "$S" --restic-repo rest:https://127.0.0.1:8004/test --content backup > "$RESULTS/$NAME.add" 2>&1; then
  ADDED=1; exit 1
fi
grep -q 'not trusted by the system CAs' "$RESULTS/$NAME.add"
grep -qi 'remote error: tls: bad certificate' "$RESULTS/$NAME.server" || true
[ -z "$(find "$W/repo" -mindepth 1 -print -quit)" ]
record "$NAME" PASS "untrusted certificate refused at add time and the destination stayed empty"
