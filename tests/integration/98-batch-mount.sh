#!/bin/bash
# Batch catalogue validation through one restic mount, on the real thing (private local REST server on
# 127.0.0.1:18091, scripted-but-format-exact recovery points from tests/benchmarks/catalogue/seed-points.py):
#   * a cold listing uses ONE `restic mount` and no `restic dump`, and leaves nothing behind
#   * its result is identical to serial validation (malformed manifests and missing components included)
#   * cancellation (SIGTERM, timeout), a killed worker (SIGKILL, swept by the next listing), a killed mount and a
#     backend that disappears mid-listing never leave a mount, directory or restic process behind
#   * a transient backend failure is an error, never a rejection, and is never cached
# Run ON the disposable PVE host as root.
. "$(dirname "$0")/lib.sh"
NAME=batch-mount
S=restic-batchmount
PORT=18091
HERE=$(cd "$(dirname "$0")/../benchmarks/catalogue" && pwd)
W=$RESULTS/$NAME; rm -rf "$W"; mkdir -p "$W"
FAILS=0
bad() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
check() { local d=$1; shift; if "$@"; then log "ok: $d"; else bad "$d"; fi; }
SRV=
start_server() {
  /usr/bin/restic-rest-server --no-auth --listen 127.0.0.1:$PORT --path /var/tmp/batchmount-rest > "$W/server.log" 2>&1 &
  SRV=$!
  for _ in $(seq 1 50); do curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$PORT/" && return 0; sleep 0.1; done; return 1
}
stop_server() { [ -z "$SRV" ] || { kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true; SRV=; }; }
cleanup() {
  stop_server
  tc qdisc del dev lo root >/dev/null 2>&1 || true
  pvesm remove "$S" >/dev/null 2>&1 || true
  rm -rf /var/tmp/batchmount-rest "/var/cache/pve-restic/$S" /etc/pve/priv/storage/$S.restic-pw
}
finish() {
  local status=$?
  if [ -n "${HELD:-}" ]; then kill -CONT "$HELD" 2>/dev/null || true; kill -TERM "$HELD" 2>/dev/null || true; wait "$HELD" 2>/dev/null || true; fi
  cleanup
  if (( status || FAILS )); then record "$NAME" FAIL "$FAILS failed check(s), exit $status; see $W"; exit 1; fi
}
trap finish EXIT

mount_procs() { local n=0 p; for p in $(pgrep -x restic); do tr '\0' ' ' < /proc/$p/cmdline | grep -q ' mount ' && n=$((n + 1)); done; echo $n; }
leftovers() { # processes, run directories and fuse mounts of this feature
  local dirs mnts
  dirs=$(find /run/pve-restic -maxdepth 1 -name 'cat-*' 2>/dev/null | wc -l)
  mnts=$(grep -c ' /run/pve-restic/cat-' /proc/self/mountinfo || true)
  echo "$(mount_procs) $dirs $mnts"
}
clean_now() { local i; for i in $(seq 1 30); do [ "$(leftovers)" = "0 0 0" ] && return 0; sleep 0.5; done; echo "leftovers: $(leftovers)" >&2; return 1; }
cache_entries() { find "/var/cache/pve-restic/$S/catalogue" -name '*.json' 2>/dev/null | wc -l; }
drop_cache() { rm -rf "/var/cache/pve-restic/$S"; }
traced() { local out=$1; shift; strace -f -qq -e trace=execve -s 200 -o "$out.strace" "$@" > "$out.out" 2> "$out.err" || return $?
  grep -a 'execve("/usr/bin/restic"' "$out.strace" | grep -v ENOENT | grep -oE '"(snapshots|cat|dump|mount)"' | sort | uniq -c > "$out.calls"; }
calls_of() { awk -v c="\"$2\"" '$2==c{print $1}' "$1.calls" | head -1 | grep . || echo 0; }
norm() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(json.dumps({"points":sorted(p["uuid"] for p in d["points"]),"rejected":sorted((r["uuid"],r["reason"]) for r in d["rejected"])},indent=1))' "$1"; }
# wait for the batch mount to show up (it exists for well under a second on a LAN)
wait_mount() { local i; for i in $(seq 1 600); do [ "$(mount_procs)" -ge 1 ] && return 0; sleep 0.02; done; return 1; }

cleanup
mkdir -p /var/tmp/batchmount-rest
start_server || { echo "cannot start the REST server" >&2; exit 1; }
export RESTIC_REPOSITORY=rest:http://127.0.0.1:$PORT/r RESTIC_PASSWORD_FILE=$W/pw RESTIC_CACHE_DIR=$W/restic-cache
printf 'batchmount-pw' > "$W/pw"
restic init -q > "$W/init.log" 2>&1
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --content backup --namespace pve-dev > "$W/add.log" 2>&1 || { cat "$W/add.log" >&2; exit 1; }
pve-restic set-secret "$S" repo < "$W/pw" >/dev/null
python3 "$HERE/seed-points.py" 30 --jobs 3 --bad 7 > "$W/seed.log" 2>&1 || { cat "$W/seed.log" >&2; exit 1; }
# one more point whose config component is later removed (a missing component)
python3 "$HERE/seed-points.py" 1 --first 31 --jobs 1 >> "$W/seed.log" 2>&1
V=$(restic snapshots --json --no-lock --tag 'pve-restic' | python3 -c 'import json,sys
for s in json.load(sys.stdin):
    t=dict(x.split(":",1) for x in s["tags"] if ":" in x)
    if t.get("component")=="config": last=(s["id"],t["backup"])
import sys; print(last[0])')
restic forget "$V" > "$W/forget-config.log" 2>&1

# ---- 1. equivalence: serial (authoritative, no cache, no mount) vs batch ----
pve-restic list "$S" --json > "$W/serial.json" 2>"$W/serial.err" || bad "serial listing failed"
check "serial run reports rejected points (malformed manifests, missing component)" \
  python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if len(d["rejected"])>=5 and len(d["points"])>=20 else 1)' "$W/serial.json"
drop_cache
traced "$W/batch" pve-restic list "$S" --json --cached
cp "$W/batch.out" "$W/batch.json"
check "batch listing is identical to serial validation (points and rejection reasons)" diff <(norm "$W/serial.json") <(norm "$W/batch.json")
check "exactly one restic mount" [ "$(calls_of "$W/batch" mount)" = 1 ]
check "no restic dump in the batch path" [ "$(calls_of "$W/batch" dump)" = 0 ]
check "nothing left behind after a normal listing" clean_now
check "valid points were cached, rejected ones were not" \
  python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if int(sys.argv[2])==len(d["points"]) else 1)' "$W/batch.json" "$(cache_entries)"

# ---- 2. cancellation: SIGTERM while the mount is up ----
drop_cache
pve-restic list "$S" --cached > "$W/term.out" 2>&1 &
LP=$!
if wait_mount; then kill -TERM "$LP"; else bad "the mount never appeared"; fi
wait "$LP" 2>/dev/null || true
check "SIGTERM leaves no mount, directory or process" clean_now

# A second worker's stale sweep must leave a live worker's mount alone.
drop_cache
pve-restic list "$S" --json --cached > "$W/held.json" 2> "$W/held.err" &
HELD=$!
ACTIVE=
for _ in $(seq 1 600); do
  ACTIVE=$(find /run/pve-restic -maxdepth 1 -type d -name "cat-$HELD-*" -print -quit)
  [ -n "$ACTIVE" ] && mountpoint -q "$ACTIVE/m" && break
  sleep 0.02
done
if [ -n "$ACTIVE" ] && mountpoint -q "$ACTIVE/m"; then
  kill -STOP "$HELD"
  check "live worker has a mounted catalogue" mountpoint -q "$ACTIVE/m"
  pve-restic list "$S" --json --cached > "$W/concurrent.json" 2> "$W/concurrent.err" || bad "concurrent listing failed"
  check "another worker preserved the active mount" mountpoint -q "$ACTIVE/m"
  kill -CONT "$HELD"
  wait "$HELD" || bad "held listing failed"
  HELD=
  check "held listing remains correct" diff <(norm "$W/serial.json") <(norm "$W/held.json")
  check "concurrent listing remains correct" diff <(norm "$W/serial.json") <(norm "$W/concurrent.json")
  check "concurrent workers clean up" clean_now
else
  bad "the mount never appeared (concurrent case)"
fi

# ---- 3. SIGKILL of the worker: the leftovers are swept by the next listing ----
drop_cache
pve-restic list "$S" --cached > "$W/kill9.out" 2>&1 &
LP=$!
if wait_mount; then kill -KILL "$LP"; else bad "the mount never appeared (SIGKILL case)"; fi
wait "$LP" 2>/dev/null || true
sleep 0.3
log "after SIGKILL leftovers (procs dirs mounts): $(leftovers)"
traced "$W/sweep" pve-restic list "$S" --json --cached
check "the next listing completes" diff <(norm "$W/serial.json") <(norm "$W/sweep.out")
check "and the stale mount, directory and process were swept" clean_now

# ---- 4. the mount itself is killed mid-listing: files fall back to dump, result unchanged ----
drop_cache
pve-restic list "$S" --json --cached > "$W/mountkill.json" 2> "$W/mountkill.err" &
LP=$!
if wait_mount; then pkill -KILL -f '^/usr/bin/restic mount' || true; else bad "the mount never appeared (mount-kill case)"; fi
wait "$LP" 2>/dev/null && RC=0 || RC=$?
check "listing survives a killed mount" [ "$RC" = 0 ]
check "with an identical result" diff <(norm "$W/serial.json") <(norm "$W/mountkill.json")
check "and no leftovers" clean_now

# ---- 5. backend disappears mid-listing: an error, never a rejection, never cached ----
drop_cache
# restic retries a vanished backend for many minutes; the timeout (SIGTERM) is the worker being cancelled
timeout 45 pve-restic list "$S" --json --cached > "$W/backend.json" 2> "$W/backend.err" &
LP=$!
if wait_mount; then stop_server; else bad "the mount never appeared (backend case)"; fi
wait "$LP" 2>/dev/null && RC=0 || RC=$?
if [ "$RC" = 0 ]; then
  # the listing may legitimately finish from the already-loaded mount before the server went away;
  # then it must still equal the serial result
  check "(finished before the outage) result identical" diff <(norm "$W/serial.json") <(norm "$W/backend.json")
else
  check "the failure is an error or a cancellation, never a (partial) result" [ ! -s "$W/backend.json" ]
  check "nothing was cached for the failed listing" [ "$(cache_entries)" = 0 ]
fi
check "no leftovers after a backend outage" clean_now
start_server || bad "cannot restart the REST server"
drop_cache
pve-restic list "$S" --json --cached > "$W/recovered.json" 2>"$W/recovered.err" || bad "listing after the outage failed"
check "listing recovers once the backend returns, identical to serial" diff <(norm "$W/serial.json") <(norm "$W/recovered.json")

if (( FAILS )); then exit 1; fi
trap - EXIT
cleanup
record "$NAME" PASS "cold listing through one mount equals serial validation (malformed manifests, missing component); one mount, no dump; SIGTERM, SIGKILL (swept), killed mount and backend outage leave nothing behind and never cache a transient failure"
