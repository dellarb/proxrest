#!/bin/bash
# Repository locks after interrupted backups (disposable loopback repository).
#   A  graceful interrupt: vzdump's process group gets SIGTERM while restic holds the lock;
#      restic must release it itself and nothing may be left behind.
#   B  killed restic (SIGKILL): the lock it leaves is stale; the plugin must report it and remove
#      it with `restic unlock`, and say so in the task log.
#   C  active lock: while a live restic holds the lock, `restic unlock` must leave it in place.
# A test that never sees its lock holder is INCONCLUSIVE (recorded as FAIL), never a pass.
. "$(dirname "$0")/lib.sh"
STORAGE=restic-local
NAME=stale-locks
restic_env "$STORAGE" >/dev/null
export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE
RS=(restic --no-lock)
BW=${STALE_LOCK_BWLIMIT:-256}

lock_count() { "${RS[@]}" list locks 2>/dev/null | wc -l; }
# pid of the restic process that streams the backup, if any (checked via its command line)
backup_pid() {
  local p
  for p in $(pgrep -f '^/usr/bin/restic .*backup --stdin'); do
    tr '\0' ' ' < "/proc/$p/cmdline" | grep -q ' backup --stdin' && { echo "$p"; return 0; }
  done
  return 1
}
# wait until the streaming restic holds a lock (the lock appears only once restic has started)
wait_for_lock() {
  local i
  for i in $(seq 1 300); do
    if backup_pid >/dev/null && [ "$(lock_count)" -ge 1 ]; then return 0; fi
    sleep 0.1
  done
  return 1
}
# Starts the backup in this shell (not a subshell) so that `wait` can reap it; sets VZPID.
start_backup() { # <label>
  while pgrep -x vzdump >/dev/null; do sleep 1; done # the global vzdump lock must be free
  setsid vzdump "$CT_SRC" --storage "$STORAGE" --mode snapshot --bwlimit "$BW" \
    > "$RESULTS/$NAME.$1.log" 2>&1 &
  VZPID=$!
}

pct status "$CT_SRC" | grep -q running || pct start "$CT_SRC" >/dev/null
[ "$(lock_count)" = 0 ] || "${RS[@]}" unlock >/dev/null 2>&1 || true   # start clean (no live holders)

# ---- A: graceful interrupt ----
start_backup A; P=$VZPID
if wait_for_lock; then
  kill -TERM -- -"$P" 2>/dev/null || true
  pkill -TERM -f '^/usr/bin/restic .*backup --stdin' 2>/dev/null || true
  wait "$P" 2>/dev/null || true
  sleep 2
  if [ "$(lock_count)" = 0 ]; then record "$NAME-A" PASS "no lock left after SIGTERM"
  else record "$NAME-A" FAIL "lock left after graceful interrupt: $("${RS[@]}" list locks 2>/dev/null | head -1)"; fi
else
  wait "$P" 2>/dev/null || true
  record "$NAME-A" FAIL "INCONCLUSIVE: lock holder never observed"
fi

# ---- B: killed restic leaves a stale lock; the plugin removes it ----
start_backup B; P=$VZPID
if wait_for_lock; then
  RP=$(backup_pid)
  kill -KILL "$RP" 2>/dev/null || true
  wait "$P" 2>/dev/null || true
  if grep -q 'removed [0-9]* stale repository lock' "$RESULTS/$NAME.B.log" && [ "$(lock_count)" = 0 ]; then
    record "$NAME-B" PASS "stale lock reported and removed by the plugin"
  else
    record "$NAME-B" FAIL "stale lock not handled: locks=$(lock_count) $("${RS[@]}" list locks 2>/dev/null | head -1); log: $(grep -i 'lock' "$RESULTS/$NAME.B.log" | tail -3 | tr '\n' ' ')"
  fi
else
  wait "$P" 2>/dev/null || true
  record "$NAME-B" FAIL "INCONCLUSIVE: lock holder never observed"
fi

# ---- C: an active lock survives `restic unlock` ----
start_backup C; P=$VZPID
if wait_for_lock; then
  "${RS[@]}" unlock >/dev/null 2>&1 || true
  if [ "$(lock_count)" -ge 1 ] && backup_pid >/dev/null; then
    record "$NAME-C" PASS "active lock kept by restic unlock"
  else
    record "$NAME-C" FAIL "active lock removed by restic unlock or holder gone"
  fi
  pkill -TERM -f '^/usr/bin/restic .*backup --stdin' 2>/dev/null || true
  kill -TERM -- -"$P" 2>/dev/null || true
  wait "$P" 2>/dev/null || true
else
  wait "$P" 2>/dev/null || true
  record "$NAME-C" FAIL "INCONCLUSIVE: lock holder never observed"
fi
sleep 2
"${RS[@]}" unlock >/dev/null 2>&1 || true
