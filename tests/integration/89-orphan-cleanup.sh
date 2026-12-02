#!/bin/bash
# Orphan cleanup: preview, age check, scope, append-only refusal, active-writer refusal.
. "$(dirname "$0")/lib.sh"
NAME=orphan-cleanup
S=restic-orphan-test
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
if ss -H -ltn 'sport = :18005' | grep -q .; then echo 'refusing: port 18005 in use' >&2; exit 1; fi
/usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:18005 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do curl -s --max-time 1 -o /dev/null http://127.0.0.1:18005/ && break; sleep 0.1; done
export RESTIC_REPOSITORY=rest:http://127.0.0.1:18005/test RESTIC_PASSWORD_FILE="$W/password"
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --content backup
ADDED=1
pve-restic set-secret "$S" repo < "$W/password" >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
printf 'orphan fixture\n' > "$W/f"
OLD=11111111-1111-4111-8111-111111111111
NEW=22222222-2222-4222-8222-222222222222
mk() { restic backup "$W/f" --host n1 --time "$1" --tag "pve-restic,schema:1,ns:n1,type:qemu,vmid:9901,guest:g,backup:$2,component:disk-a" >/dev/null 2>&1; }
mk "$(date -u -d '3 days ago' '+%F %T')" $OLD
mk "$(date -u '+%F %T')" $NEW
restic backup "$W/f" --tag foreign-unknown >/dev/null 2>&1
count() { restic snapshots --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))'; }
[ "$(count)" = 3 ]

pve-restic cleanup "$S" > "$RESULTS/$NAME.preview" 2>&1
grep -q "$OLD.*eligible" "$RESULTS/$NAME.preview"
grep -q "$NEW.*kept" "$RESULTS/$NAME.preview"
[ "$(count)" = 3 ]                                   # preview deletes nothing
if pve-restic cleanup "$S" --apply > "$RESULTS/$NAME.noconfirm" 2>&1; then exit 1; fi   # needs --yes
[ "$(count)" = 3 ]

# append-only definition refuses
pvesm set "$S" --restic-append-only 1
if pve-restic cleanup "$S" --apply --yes > "$RESULTS/$NAME.appendonly" 2>&1; then exit 1; fi
grep -q 'append-only' "$RESULTS/$NAME.appendonly"
if pve-restic prune "$S" --apply --yes > "$RESULTS/$NAME.appendonly-prune" 2>&1; then exit 1; fi
[ "$(count)" = 3 ]
pvesm set "$S" --delete restic-append-only

# an active writer (repository lock) blocks removal
(sleep 20 | restic backup --stdin --stdin-filename holder --tag lock-holder >/dev/null 2>&1) &
HOLDER=$!
for _ in $(seq 1 40); do [ -n "$(restic list locks 2>/dev/null)" ] && break; sleep 0.5; done
[ -n "$(restic list locks)" ]
if pve-restic cleanup "$S" --apply --yes > "$RESULTS/$NAME.active-writer" 2>&1; then exit 1; fi
grep -q 'lock holder' "$RESULTS/$NAME.active-writer"
[ "$(count)" = 3 ]
wait "$HOLDER" || true
[ "$(count)" = 4 ]

pve-restic cleanup "$S" --apply --yes > "$RESULTS/$NAME.apply" 2>&1
[ "$(count)" = 3 ]
restic snapshots --json | grep -q "backup:$NEW"      # young orphan kept
restic snapshots --json | grep -q foreign-unknown    # foreign snapshot untouched
restic snapshots --json > "$W/after.json" 2> "$W/after.err"
assert_no_match "$W/after.json" "backup:$OLD"   # the aged orphan is gone; a failed listing is an error
pve-restic prune "$S" > "$RESULTS/$NAME.prune-preview" 2>&1
pve-restic prune "$S" --apply --yes > "$RESULTS/$NAME.prune" 2>&1
record "$NAME" PASS "preview, age check, confirmation, append-only and active-writer refusal, scoped removal and prune"
