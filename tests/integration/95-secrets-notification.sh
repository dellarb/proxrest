#!/bin/bash
# Secrets must not appear in task logs, journal or test artifacts (success and failure paths); a native PVE
# notification (webhook endpoint) is delivered for a backup job and carries no secrets.
. "$(dirname "$0")/lib.sh"
NAME=secrets-notification
S=restic-secrets-test
VM=${VM_SRC_OVERRIDE:-$VM_SRC}
guard_id "$VM"
if [ "$(qm status "$VM")" = 'status: running' ]; then qm stop "$VM"; fi
[ "$(qm status "$VM")" = 'status: stopped' ]
W=$(mktemp -d)
finish() {
  local status=$?
  pvesh delete /cluster/notifications/matchers/pr-test-matcher >/dev/null 2>&1 || true
  pvesh delete /cluster/notifications/endpoints/webhook/pr-test-hook >/dev/null 2>&1 || true
  if [ "${ADDED:-0}" = 1 ]; then pvesm remove "$S" || status=1; fi
  for p in "${SERVER:-}" "${HOOK:-}"; do [ -z "$p" ] || { kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; }; done
  rm -rf -- "$W"
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.*"; fi
  exit "$status"
}
trap finish EXIT
for port in 18009 18010; do ss -H -ltn "sport = :$port" | grep -q . && { echo "port $port in use" >&2; exit 1; }; done
RESTPW=$(cat /proc/sys/kernel/random/uuid)-rest; REPOPW=$(cat /proc/sys/kernel/random/uuid)-repo
mkdir "$W/repo"; htpasswd -nbB tester "$RESTPW" > "$W/repo/.htpasswd"
/usr/bin/restic-rest-server --listen 127.0.0.1:18009 --path "$W/repo" > "$RESULTS/$NAME.server" 2>&1 &
SERVER=$!
for _ in $(seq 1 30); do curl -s --max-time 1 -o /dev/null http://127.0.0.1:18009/ && break; sleep 0.1; done
# webhook receiver
python3 - "$W/hook.out" > /dev/null 2>&1 <<'PY' &
import http.server, sys
out = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('content-length', 0))
        open(out, 'ab').write(self.rfile.read(n) + b'\n')
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', 18010), H).serve_forever()
PY
HOOK=$!
SINCE=$(date '+%F %T')
pvesh create /cluster/notifications/endpoints/webhook --name pr-test-hook --url http://127.0.0.1:18010/ --method post \
  \
  --body "$(printf '{"title":"{{ escape title }}","message":"{{ escape message }}"}' | base64 -w0)" > /dev/null
pvesh create /cluster/notifications/matchers --name pr-test-matcher --target pr-test-hook --match-field exact:type=vzdump > /dev/null

if pvesm add restic "$S" --restic-repo rest:http://127.0.0.1:18009/test --username tester --password wrong-rest-pw \
  --restic-password "$REPOPW" --content backup > "$RESULTS/$NAME.refused" 2>&1; then ADDED=1; exit 1; fi
grep -q 'Could not open the Restic repository' "$RESULTS/$NAME.refused"
[ ! -e "$W/repo/test" ]
pvesm add restic "$S" --restic-repo rest:http://127.0.0.1:18009/test --username tester --password "$RESTPW" \
  --restic-password "$REPOPW" --content backup
ADDED=1
vzdump "$VM" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.backup" 2>&1
grep -q 'Backup job finished successfully' "$RESULTS/$NAME.backup"
pve-restic status "$S" > "$RESULTS/$NAME.status" 2>&1
pve-restic list "$S" > "$RESULTS/$NAME.list" 2>&1
# failure paths: wrong REST password and wrong repository password
printf 'wrong-rest-pw\n' | pve-restic set-secret "$S" rest > /dev/null
pve-restic status "$S" > "$RESULTS/$NAME.wrong-rest" 2>&1 || true
vzdump "$VM" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.failed-backup" 2>&1 || true
printf '%s\n' "$RESTPW" | pve-restic set-secret "$S" rest > /dev/null
printf 'wrong-repo-pw\n' | pve-restic set-secret "$S" repo > /dev/null
pve-restic status "$S" > "$RESULTS/$NAME.wrong-repo" 2>&1 || true
grep -qx 'state: wrong-password' "$RESULTS/$NAME.wrong-repo"
printf '%s\n' "$REPOPW" | pve-restic set-secret "$S" repo > /dev/null
sleep 3
# notification delivered, with no secrets
[ -s "$W/hook.out" ]
cp "$W/hook.out" "$RESULTS/$NAME.webhook"
grep -qi 'vzdump\|backup' "$RESULTS/$NAME.webhook"
# scan: task logs, journal, artifacts of this test
journalctl --since "$SINCE" --no-pager > "$W/journal" 2>&1 || true
HITS=0
for secret in "$RESTPW" "$REPOPW"; do
  grep -rlF -- "$secret" /var/log/pve/tasks "$W/journal" "$W/hook.out" "$RESULTS/$NAME".* 2>/dev/null \
    | grep -v '\.server$' && HITS=1 || true
done
[ "$HITS" = 0 ] || { echo 'secret found in logs or artifacts' >&2; exit 1; }
record "$NAME" PASS "webhook notification delivered for a backup job; repository and REST passwords absent from task logs, journal, notification body and artifacts on success and failure paths"
