#!/bin/bash
# Host-config backup (exclusions, separation from guest catalogue) and recovery export (permissions, secrets).
. "$(dirname "$0")/lib.sh"
NAME=host-config-export
S=restic-hostcfg-test
W=$(mktemp -d)
finish() {
  local status=$?
  rm -f /etc/pve/firewall/zz-test.key /etc/pve/firewall/zz-test.fw
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  if [ -n "${SERVER:-}" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  rm -rf -- "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
mkdir "$W/repo"
PW=$(cat /proc/sys/kernel/random/uuid); echo "$PW" > "$W/password"
if ss -H -ltn 'sport = :18006' | grep -q .; then echo 'refusing: port 18006 in use' >&2; exit 1; fi
/usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:18006 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do curl -s --max-time 1 -o /dev/null http://127.0.0.1:18006/ && break; sleep 0.1; done
export RESTIC_REPOSITORY=rest:http://127.0.0.1:18006/test RESTIC_PASSWORD_FILE="$W/password"
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --content backup
ADDED=1
pve-restic set-secret "$S" repo < "$W/password" >/dev/null
pve-restic init "$S" > "$RESULTS/$NAME.init" 2>&1
mkdir -p /etc/pve/firewall
echo 'PRIVATE KEY MATERIAL' > /etc/pve/firewall/zz-test.key
echo '[OPTIONS]' > /etc/pve/firewall/zz-test.fw

pve-restic host-config "$S" > "$RESULTS/$NAME.backup" 2>&1
restic snapshots --json > "$W/snaps.json"
python3 - "$W/snaps.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1])); assert len(s)==1, s
t=s[0]['tags']; assert 'pve-restic-host' in t and 'type:host-config' in t and 'pve-restic' not in t, t
PY
restic ls latest > "$RESULTS/$NAME.ls"
grep -q '/etc/pve/storage.cfg' "$RESULTS/$NAME.ls"
grep -q 'zz-test.fw' "$RESULTS/$NAME.ls"
grep -q 'pve-restic-inventory.txt' "$RESULTS/$NAME.ls"
! grep -E '/priv|\.key$|\.pem$|authkey|shadow|tfa' "$RESULTS/$NAME.ls"
# not exposed as a guest backup
pve-restic list "$S" > "$RESULTS/$NAME.list" 2>&1
! grep -qE 'qemu|lxc' "$RESULTS/$NAME.list" || ! grep -q host-config "$RESULTS/$NAME.list"
pve-restic cleanup "$S" > "$RESULTS/$NAME.cleanup" 2>&1
grep -q 'eligible groups: 0' "$RESULTS/$NAME.cleanup"
[ "$(restic snapshots --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))')" = 1 ]

# export
E="$W/export-plain"; X="$W/export-secret"
pve-restic export "$S" "$E" > "$RESULTS/$NAME.export1" 2>&1
[ "$(stat -c %a "$E")" = 600 ]
! grep -q "$PW" "$E"
grep -q "$RESTIC_REPOSITORY" "$E"
if pve-restic export "$S" "$W/nope" --include-secrets > "$RESULTS/$NAME.export-noconfirm" 2>&1; then exit 1; fi
[ ! -e "$W/nope" ]
pve-restic export "$S" "$X" --include-secrets --yes > "$RESULTS/$NAME.export2" 2>&1
[ "$(stat -c %a "$X")" = 600 ]
grep -q "$PW" "$X"
! grep -rq "$PW" "$RESULTS/$NAME".* || { echo 'secret leaked into artifacts' >&2; exit 1; }
if pve-restic export "$S" "$X" > /dev/null 2>&1; then exit 1; fi   # never overwrites
record "$NAME" PASS "host-config snapshot separate from guests, key material excluded; export 0600, secrets only with --yes"
