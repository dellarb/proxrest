# shellcheck shell=bash
# Common helpers for pve-restic integration tests. Runs ON the disposable PVE host.
set -euo pipefail

MARKER=/etc/pve-restic-disposable
[ -f "$MARKER" ] || { echo "refusing: $MARKER missing (not a disposable test host)" >&2; exit 99; }

RESULTS=${RESULTS:-/root/spike-results}
FIX=$RESULTS/fixtures
mkdir -p "$RESULTS" "$FIX"

# Host-specific settings live in an untracked local.conf beside this file (see local.conf.example); the defaults
# below are the values this harness has always used, so a checkout without local.conf behaves exactly as before.
# Only deployment coordinates belong there. Credentials never do: repository passwords stay in
# /etc/pve/priv/storage/<storage>.*-pw on the host, where restic_env already reads them.
LOCALREST_REPO=${LOCALREST_REPO:-rest:http://127.0.0.1:8001/spike/repo}
REMOTE_REPO=${REMOTE_REPO:-rest:http://127.0.0.1:8001/spike/remote}
FRESH_REPO=${FRESH_REPO:-rest:http://backup.example.net:8000/backups/proxrest}
# Backends the round-trip cases and run-all.sh iterate over, in order: the deletable ones first.
MATRIX_BACKENDS=${MATRIX_BACKENDS:-"restic-local restic-rest restic-remote"}
# Storage the recovery drill attaches a repository to on the clean host, and the points it restores.
FRESH_STORAGE=${FRESH_STORAGE:-restic-dr}
FRESH_VM_UUID=${FRESH_VM_UUID:-}
FRESH_CT_UUID=${FRESH_CT_UUID:-}

_HARNESS_LOCAL_CONF="$(dirname "${BASH_SOURCE[0]}")/local.conf"
if [ -f "$_HARNESS_LOCAL_CONF" ]; then
  # shellcheck source=/dev/null
  . "$_HARNESS_LOCAL_CONF"
fi
unset _HARNESS_LOCAL_CONF

# A repository the harness must agree on before it writes: the case refuses to run against anything else, so a
# misdirected run fails instead of filling the wrong repository.
require_repo() { # expected-repo
  [ "$RESTIC_REPOSITORY" = "$1" ] || {
    echo "refusing: this case targets '$1' but the storage points at '$RESTIC_REPOSITORY'" >&2
    return 1
  }
}

VM_SRC=9901
CT_SRC=9902

guard_id() {
  local id=$1
  [[ $id =~ ^99[0-9][0-9]$ ]] || { echo "refusing: VMID $id outside reserved test range 9900-9999" >&2; exit 98; }
}

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# grep/pgrep/comparison assertions for use under `set -euo pipefail`.
# A bare negated command (`! grep ...`) is not an assertion under errexit: when grep exits 2 (file
# missing, unreadable) `!` turns that into success. These helpers keep the three outcomes apart:
#   assert_grep [args...] <pattern> <file>   0 = pattern found, 1 = not found, 2 = grep error
#   assert_no_match [args...] <file> <pattern>   passes only when grep exited 1 (a real no-match)
#   expect_failure <command...>               requires a non-zero exit (a guard must refuse)
#   assert_not_called <command...>            requires the command to be absent (127) or to fail
# grep options (e.g. -i, -x) may precede the pattern in both helpers.
assert_grep() {
  local args=() pattern file rc=0
  while [ "$#" -gt 2 ] && [ "${1#-}" != "$1" ]; do args+=("$1"); shift; done
  pattern=$1 file=$2
  grep -E "${args[@]}" -- "$pattern" "$file" || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "assert_grep: grep failed (rc=2) on '$file' for pattern '$pattern'" >&2
    return 2
  fi
  return "$rc"
}
assert_no_match() {
  local args=() file pattern rc=0
  while [ "$#" -gt 2 ] && [ "${1#-}" != "$1" ]; do args+=("$1"); shift; done
  file=$1 pattern=$2
  grep -E "${args[@]}" -- "$pattern" "$file" || rc=$?
  case "$rc" in
    0) echo "assert_no_match: '$pattern' unexpectedly found in '$file'" >&2; return 1 ;;
    1) return 0 ;;
    *) echo "assert_no_match: grep failed (rc=$rc) on '$file' for pattern '$pattern'" >&2; return 2 ;;
  esac
}
expect_failure() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "expect_failure: '$*' succeeded but should have failed" >&2
    return 1
  fi
  return 0
}
assert_not_called() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) echo "assert_not_called: '$*' ran and succeeded" >&2; return 1 ;;
    127) return 0 ;;
    *) return 0 ;;
  esac
}

# record a JSON result line: name status detail
record() {
  local name=$1 status=$2; shift 2
  local detail=${*:-}
  printf '{"time":"%s","test":"%s","status":"%s","detail":%s}\n' "$(date -u +%FT%TZ)" "$name" "$status" \
    "$(printf '%s' "$detail" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')" >> "$RESULTS/results.jsonl"
  log "RESULT $name: $status ${detail:0:200}"
}

destroy_guest() {
  local id=$1; guard_id "$id"
  if qm status "$id" >/dev/null 2>&1; then qm stop "$id" --skiplock 1 >/dev/null 2>&1 || true; qm destroy "$id" --purge 1 --skiplock 1 >/dev/null; fi
  if pct status "$id" >/dev/null 2>&1; then pct unmount "$id" >/dev/null 2>&1 || true; pct stop "$id" >/dev/null 2>&1 || true; pct destroy "$id" --purge 1 --force 1 >/dev/null; fi
}

vol_path() { pvesm path "$1"; }

# sha256 of a VM disk by config key (e.g. scsi1) - raw block content
vm_disk_sum() {
  local id=$1 key=$2 vol
  vol=$(qm config "$id" | awk -F'[ ,]' -v k="$key:" '$1==k{print $2}')
  pvesm path "$vol" >/dev/null
  local p; p=$(pvesm path "$vol")
  lvchange -ay "$(echo "$p" | sed 's#/dev/##')" >/dev/null 2>&1 || true
  sha256sum "$p" | cut -d' ' -f1
}

# wait for the guest serial console to show a login prompt
wait_boot() {
  local id=$1 timeout=${2:-300} prompt=${3:-'login:|Starting syslogd: OK'} sock=/var/run/qemu-server/$1.serial0 out pid
  out=$(mktemp)
  # One continuous capture: the QEMU serial socket discards output while no client is attached, so
  # reconnecting periodically can lose the prompt. Reconnect only if the socket is not yet there.
  ( while :; do socat -u "UNIX-CONNECT:$sock" - >>"$out" 2>/dev/null; sleep 1; done ) &
  pid=$!
  local end=$((SECONDS + timeout))
  while [ $SECONDS -lt $end ]; do
    if grep -aqE "$prompt" "$out"; then { kill "$pid" 2>/dev/null || true; }; pkill -P "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -f "$out"; return 0; fi
    sleep 2
  done
  { kill "$pid" 2>/dev/null || true; }; pkill -P "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  tail -c 2000 "$out" >&2; rm -f "$out"; return 1
}

newest_volid() {
  local storage=$1 id=$2
  pvesm list "$storage" --vmid "$id" | awk 'NR>1{print $1}' | tail -1
}

# metadata+content manifest of a container filesystem (container perspective)
ct_manifest() (
  local id=$1 out=$2
  export LC_ALL=C
  pct mount "$id" >/dev/null
  trap 'pct unmount "$id" >/dev/null' EXIT
  local root=/var/lib/lxc/$id/rootfs
  # shift host ids back to container perspective (unprivileged base 100000)
  ( cd "$root" && find ./fixture ./data/fixture -xdev -printf '%p|%y|%m|%U|%G|%s|%l\n' | sort | \
      awk -F'|' 'BEGIN{OFS="|"}{ if($4>=100000)$4-=100000; if($5>=100000)$5-=100000; print }' ) > "$out.meta"
  ( cd "$root" && find ./fixture ./data/fixture -xdev -type f -print0 | sort -z | xargs -0 sha256sum ) > "$out.sums"
  ( cd "$root" && find ./fixture ./data/fixture -xdev -print0 | sort -z | xargs -0 getfattr -h -d -m '^user\.' | awk 'NF' ) > "$out.xattr"
  ( cd "$root" && find ./fixture ./data/fixture -xdev ! -type l -print0 | sort -z | xargs -0 getfacl -n -p ) | grep -v '^# owner\|^# group' | \
      awk -F: 'BEGIN{OFS=":"} ($1=="user"||$1=="group") && $2 ~ /^[0-9]+$/ && $2>=100000 {$2-=100000} {print}' > "$out.acl"
  # inode identity for hardlink check
  ( cd "$root" && stat -c '%i' ./fixture/hardlink-a ./fixture/hardlink-b | uniq | wc -l ) > "$out.hardlinks"
  pct unmount "$id" >/dev/null
  trap - EXIT
)

# Plain-restic environment for a storage (mirrors the manual DR procedure; no plugin code).
restic_env() {
  local s=$1 repo user
  repo=$(awk -v s="restic: $s" '$0==s{f=1;next} /^[a-z]+: /{f=0} f&&$1=="restic-repo"{print $2}' /etc/pve/storage.cfg)
  user=$(awk -v s="restic: $s" '$0==s{f=1;next} /^[a-z]+: /{f=0} f&&$1=="username"{print $2}' /etc/pve/storage.cfg)
  export RESTIC_REPOSITORY=$repo RESTIC_PASSWORD_FILE=/etc/pve/priv/storage/$s.restic-pw RESTIC_CACHE_DIR=/var/cache/pve-restic/$s
  if [ -n "$user" ]; then export RESTIC_REST_USERNAME=$user; RESTIC_REST_PASSWORD=$(cat "/etc/pve/priv/storage/$s.rest-pw"); export RESTIC_REST_PASSWORD; fi
  # Pinned HTTPS endpoints (restic-fingerprint) need the stored certificate as the only trusted CA.
  if [ -f "/etc/pve/priv/storage/$s.ca.pem" ]; then export RESTIC_CACERT=/etc/pve/priv/storage/$s.ca.pem; fi
}
