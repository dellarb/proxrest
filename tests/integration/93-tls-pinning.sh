#!/bin/bash
# TLS trust lifecycle: untrusted refused with fingerprint hint, correct pin works, wrong pin refused,
# unrelated edits keep the pin, bad and valid rotations, missing material fails closed, export, reattachment.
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
assert_grep "set restic-fingerprint to $FP" "$RESULTS/$NAME.untrusted"
# the rejected storage must not be active (a storage-listing failure is an error, not a no-match)
pvesm status > "$RESULTS/$NAME.status-untrusted" 2>&1 \
  || { echo "pvesm status failed; cannot prove the rejected storage is absent" >&2; exit 1; }
assert_no_match "$RESULTS/$NAME.status-untrusted" "^$S "
# 2. wrong pin refused
BAD=$(printf '00:%.0s' $(seq 1 31))00
if pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint "$BAD" --content backup > "$RESULTS/$NAME.wrong" 2>&1; then ADDED=1; exit 1; fi
grep -q 'does not match' "$RESULTS/$NAME.wrong"
if pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint nonsense --content backup > "$RESULTS/$NAME.malformed" 2>&1; then ADDED=1; exit 1; fi
# 3. correct pin: add, init, status ok, pin file 0600
pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint "$FP" --content backup
ADDED=1
[ "$(stat -c %a /etc/pve/priv/storage/$S.ca.pem)" = 600 ]
cat /proc/sys/kernel/random/uuid > "$W/pw"
pve-restic set-secret "$S" repo < "$W/pw" >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
pve-restic status "$S" > "$RESULTS/$NAME.status" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status"
# Failures below must never be swallowed by the EXIT trap: report them and exit.
die() { record "$NAME" FAIL "$*"; exit 1; }

# 4. an unrelated option edit keeps the pin: the endpoint is never re-fetched for it
BEFORE=$(sha256sum /etc/pve/priv/storage/$S.ca.pem | cut -d' ' -f1)
pvesm set "$S" --namespace n1 > "$RESULTS/$NAME.edit" 2>&1 || die 'an unrelated edit was refused'
AFTER=$(sha256sum /etc/pve/priv/storage/$S.ca.pem | cut -d' ' -f1)
[ "$BEFORE" = "$AFTER" ] || die 'an unrelated edit rewrote the pin'
pve-restic status "$S" > "$RESULTS/$NAME.status-after-edit" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status-after-edit" || die 'the storage is not usable after an unrelated edit'

# 5. a fingerprint the server does not present is refused and the working pin is kept
if pvesm set "$S" --restic-fingerprint "$BAD" > "$RESULTS/$NAME.rotate-bad" 2>&1; then die 'a wrong rotation was accepted'; fi
assert_grep 'does not match restic-fingerprint' "$RESULTS/$NAME.rotate-bad" || die 'the rotation refusal does not name the mismatch'
[ "$(sha256sum /etc/pve/priv/storage/$S.ca.pem | cut -d' ' -f1)" = "$BEFORE" ] \
  || die 'a refused rotation overwrote the pin'
pve-restic status "$S" > "$RESULTS/$NAME.status-after-bad-rotation" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status-after-bad-rotation" || die 'a refused rotation broke the working configuration'

# 6. re-setting the same fingerprint is a no-op, and the pin still works
pvesm set "$S" --restic-fingerprint "$FP" > "$RESULTS/$NAME.rotate-same" 2>&1 || die 're-setting the same fingerprint was refused'
pve-restic status "$S" > "$RESULTS/$NAME.status-after-same" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status-after-same" || die 'the storage is not usable after re-setting its fingerprint'

# 7. missing certificate material fails closed: no silent fallback to system trust
mv /etc/pve/priv/storage/$S.ca.pem "$W/pin.saved"
if pve-restic status "$S" > "$RESULTS/$NAME.missing-pin" 2>&1; then
  die 'a pinned storage without its certificate reported success'
fi
assert_grep 'pinned certificate .* is missing' "$RESULTS/$NAME.missing-pin" || die 'the missing pin is not reported' 
mv "$W/pin.saved" /etc/pve/priv/storage/$S.ca.pem

# 8. the recovery export carries the fingerprint (never the pin file)
pve-restic export "$S" "$W/export" > "$RESULTS/$NAME.export" 2>&1
assert_grep "^restic-fingerprint: $FP$" "$W/export" || die 'the export lacks the fingerprint'
assert_no_match "$W/export" 'BEGIN CERTIFICATE' || die 'the export contains certificate material'
# 9. a genuine certificate change: the old pin now fails closed, a verified rotation replaces it
kill "$SERVER"; wait "$SERVER" 2>/dev/null || true
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 -subj '/CN=127.0.0.1' \
  -addext 'subjectAltName=IP:127.0.0.1' -keyout "$W/key2" -out "$W/cert2" > "$RESULTS/$NAME.cert2" 2>&1
FP2=$(openssl x509 -in "$W/cert2" -noout -fingerprint -sha256 | sed 's/^.*=//')
[ "$FP" != "$FP2" ] || die 'test setup: the replacement certificate has the same fingerprint'
/usr/bin/restic-rest-server --tls --tls-cert "$W/cert2" --tls-key "$W/key2" --no-auth --listen 127.0.0.1:18007 --path "$W/repo" > "$RESULTS/$NAME.server2" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do curl -ks --max-time 1 -o /dev/null https://127.0.0.1:18007/ && break; sleep 0.1; done
if pve-restic status "$S" > "$RESULTS/$NAME.status-new-cert-old-pin" 2>&1; then
  die 'the old pin accepted a different certificate (no fail-closed)'
fi
assert_no_match "$RESULTS/$NAME.status-new-cert-old-pin" '^state: ok$' || die 'status reported ok for a mismatching certificate'
[ "$(sha256sum /etc/pve/priv/storage/$S.ca.pem | cut -d' ' -f1)" = "$BEFORE" ] || die 'the old pin was altered by a failed connection'
pvesm set "$S" --restic-fingerprint "$FP2" > "$RESULTS/$NAME.rotate-valid" 2>&1 || die 'a valid rotation to the presented certificate was refused'
AFTER2=$(sha256sum /etc/pve/priv/storage/$S.ca.pem | cut -d' ' -f1)
[ "$AFTER2" != "$BEFORE" ] || die 'the pin file was not replaced by the rotation'
[ "$(openssl x509 -in /etc/pve/priv/storage/$S.ca.pem -noout -fingerprint -sha256 | sed 's/^.*=//')" = "$FP2" ] || die 'the stored pin is not the new certificate'
[ "$(stat -c %a /etc/pve/priv/storage/$S.ca.pem)" = 600 ] || die 'the rotated pin file is not 0600'
pve-restic status "$S" > "$RESULTS/$NAME.status-after-rotation" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status-after-rotation" || die 'the storage is not usable after a valid rotation'

# 10. export carries the NEW fingerprint, and a clean reattachment from it works
pve-restic export "$S" "$W/export2" > "$RESULTS/$NAME.export2" 2>&1
assert_grep "^restic-fingerprint: $FP2$" "$W/export2" || die 'the export lacks the rotated fingerprint'
EXPORTED=$(sed -n 's/^restic-fingerprint: //p' "$W/export2")
pvesm remove "$S" > "$RESULTS/$NAME.remove" 2>&1 || die 'removal failed'
ADDED=0
[ ! -e /etc/pve/priv/storage/$S.ca.pem ] || die 'removal left the pin file behind'
pvesm add restic "$S" --restic-repo "$URL" --restic-fingerprint "$EXPORTED" --content backup > "$RESULTS/$NAME.reattach" 2>&1 || die 'reattachment with the exported fingerprint failed'
ADDED=1
pve-restic set-secret "$S" repo < "$W/pw" >/dev/null
pve-restic status "$S" > "$RESULTS/$NAME.status-reattached" 2>&1
grep -qx 'state: ok' "$RESULTS/$NAME.status-reattached" || die 'the reattached storage is not usable'
record "$NAME" PASS "untrusted refused with fingerprint hint; wrong and malformed pins refused; unrelated edits keep the pin; bad rotations preserved it; re-setting the same pin is a no-op; a missing pin fails closed; a replaced server certificate fails closed under the old pin; a verified rotation replaces the pin (0600); the export carries each fingerprint; removal and clean reattachment from the export work"
