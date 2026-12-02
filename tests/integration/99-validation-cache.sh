#!/bin/bash
# Disposable catalogue validation cache, exercised with REAL native backups on a private local
# repository (nothing here touches a shared or append-only repository):
#   * a successful backup populates the cache (one root-only entry per recovery point)
#   * a warm `pvesm list` performs no manifest/config read-back, yet still asks restic for membership
#   * removing the cache (whole directory, entries, or just damaging them) changes no result
#   * malformed, truncated, wrongly-permitted and symlinked entries are cache misses
#   * repository changes made behind the plugin's back (a component snapshot forgotten with plain
#     restic) are visible immediately: the cache can neither hide nor resurrect them
#   * restore and deletion ignore the cache; restore works with no cached state at all
# Run ON the disposable PVE host as root with fixtures VM 9901 and CT 9902 (01-fixtures.sh).
. "$(dirname "$0")/lib.sh"
S=restic-valcache
NAME=validation-cache
REPO=/mnt/restic-local/valcache/repo
CACHE=/var/cache/pve-restic/$S/catalogue
VM_RESTORE=9930
CT_RESTORE=9931
guard_id "$VM_RESTORE"; guard_id "$CT_RESTORE"
WORK=$RESULTS/$NAME; rm -rf "$WORK"; mkdir -p "$WORK"
FAILS=0

pass() { log "ok: $*"; }
bad() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
check() { # check DESCRIPTION COMMAND...
  local d=$1; shift
  if "$@"; then pass "$d"; else bad "$d"; fi
}
TOKEN_ID=valcache-$$
cleanup() {
  pveum user token remove root@pam "$TOKEN_ID" >/dev/null 2>&1 || true
  destroy_guest "$VM_RESTORE" >/dev/null 2>&1 || true
  destroy_guest "$CT_RESTORE" >/dev/null 2>&1 || true
  pvesm remove "$S" >/dev/null 2>&1 || true
  rm -rf /mnt/restic-local/valcache "/var/cache/pve-restic/$S"
}
finish() {
  local status=$?
  cleanup
  if (( status || FAILS )); then record "$NAME" FAIL "$FAILS failed check(s), exit $status; see $WORK"; exit 1; fi
}
trap finish EXIT

entries() { find "$CACHE" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l; }
listing() { local out; out=$(pvesm list "$S" 2>/dev/null) || return 2; awk 'NR>1{print $1,$2,$4,$5}' <<<"$out" | sort; }
# kind_present qemu|lxc : succeeds when the inventory lists such a point; fails on both absence and error
kind_present() { local out; out=$(pvesm list "$S" 2>/dev/null) || return 2; grep -q "backup/$1/" <<<"$out"; }
kind_absent() { local out; out=$(pvesm list "$S" 2>/dev/null) || return 2; ! grep -q "backup/$1/" <<<"$out"; }
restore_refused() { local rc=0; qmrestore "$1" "$VM_RESTORE" >/dev/null 2>&1 || rc=$?; [ "$rc" -ne 0 ] && ! qm status "$VM_RESTORE" >/dev/null 2>&1; }
# count restic subcommands executed while running a command (strace on execve)
traced() { # traced OUTFILE COMMAND...   -> restic invocations by subcommand into OUTFILE.calls
  local out=$1; shift
  strace -f -qq -e trace=execve -s 200 -o "$out.strace" "$@" > "$out.out" 2> "$out.err" || return $?
  grep -a 'execve("/usr/bin/restic"' "$out.strace" | grep -v ENOENT | grep -oE '"(snapshots|cat|dump|backup|mount|forget|check)"' | sort | uniq -c > "$out.calls"
  return 0
}
calls_of() { awk -v c="\"$2\"" '$2==c{print $1}' "$1.calls" | head -1 | grep . || echo 0; }

# ---- setup: private local repository, real backups ----
cleanup
mkdir -p /mnt/restic-local/valcache
pvesm add restic "$S" --restic-repo "$REPO" --is_mountpoint /mnt/restic-local --content backup \
  --namespace pve-dev > "$WORK/add.log" 2>&1 || { cat "$WORK/add.log" >&2; exit 1; }
printf 'valcache-disposable-password' | pve-restic set-secret "$S" repo >/dev/null
pve-restic init "$S" > "$WORK/init.log" 2>&1 || { cat "$WORK/init.log" >&2; exit 1; }
qm status "$VM_SRC" | grep -qx 'status: stopped' || qm shutdown "$VM_SRC" --timeout 90 >/dev/null
vzdump "$VM_SRC" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$WORK/backup-vm.log" 2>&1 \
  || { echo "VM backup failed" >&2; exit 1; }
vzdump "$CT_SRC" --storage "$S" --mode snapshot > "$WORK/backup-ct.log" 2>&1 \
  || { echo "CT backup failed" >&2; exit 1; }

# ---- 1: publication populated the cache, privately ----
check "backup publication populated one entry per recovery point (2)" [ "$(entries)" = 2 ]
check "cache directory is 0700 root" [ "$(stat -c '%a %U' "$CACHE")" = '700 root' ]
bad_perm=$(find "$CACHE" -maxdepth 1 -name '*.json' \( ! -perm 0600 -o ! -user root \) | wc -l)
check "every entry is 0600 root" [ "$bad_perm" = 0 ]
stray=$(find "$CACHE" -maxdepth 1 -name '.tmp.*' | wc -l)
check "no temporary files remain" [ "$stray" = 0 ]
check "entries hold no guest configuration or credentials" \
  assert_no_match -r -a "$CACHE" 'qmdump|memory:|rootfs:|password|name:' 

BASE=$WORK/baseline.txt
listing > "$BASE"
check "native inventory lists both recovery points" [ "$(wc -l < "$BASE")" = 2 ]

# ---- 2: warm listing reads no manifests, still asks restic for membership ----
traced "$WORK/warm" pvesm list "$S"
check "warm listing performs no restic dump" [ "$(calls_of "$WORK/warm" dump)" = 0 ]
check "warm listing still lists snapshots from restic" [ "$(calls_of "$WORK/warm" snapshots)" -ge 1 ]
check "warm listing gives the same inventory" diff -q "$BASE" <(listing)

# ---- 2b: the web UI path (pvedaemon runs under Perl taint mode, `pvesm` does not) ----
# Listing through the real API must populate the cache too: tainted restic output once made every
# cache write fail silently inside the daemon while the CLI looked fine.
SECRET=$(pveum user token add root@pam "$TOKEN_ID" --privsep 0 --output-format json | python3 -c 'import json,sys;print(json.load(sys.stdin)["value"])')
api_list() {
  curl -sk --max-time 180 -H "Authorization: PVEAPIToken=root@pam!$TOKEN_ID=$SECRET" \
    "https://127.0.0.1:8006/api2/json/nodes/$(hostname)/storage/$S/content?content=backup"
}
rm -rf "/var/cache/pve-restic/$S"
api_list > "$WORK/api-cold.json"
check "API listing returns both recovery points" \
  python3 -c 'import json,sys;sys.exit(0 if len(json.load(open(sys.argv[1]))["data"])==2 else 1)' "$WORK/api-cold.json"
check "the daemon populated the cache (taint mode)" [ "$(entries)" = 2 ]
api_list > "$WORK/api-warm.json"
same_json() { python3 -c 'import json,sys
a,b=(json.load(open(f))["data"] for f in sys.argv[1:3])
sys.exit(0 if json.dumps(a,sort_keys=True)==json.dumps(b,sort_keys=True) else 1)' "$1" "$2"; }
check "API listing from the cache is identical (key order aside)" same_json "$WORK/api-cold.json" "$WORK/api-warm.json"
journal_errors=$(journalctl -u pvedaemon -u pveproxy --since "-5min" --no-pager 2>/dev/null | grep -c 'validation cache not written' || true)
check "the daemon logged no cache write failures" [ "$journal_errors" = 0 ]

# ---- 3: loss of the cache has no functional consequence ----
rm -rf "/var/cache/pve-restic/$S"
traced "$WORK/cold" pvesm list "$S"
check "cold listing validates every point (4 dumps)" [ "$(calls_of "$WORK/cold" dump)" = 4 ]
check "cold listing equals the baseline" diff -q "$BASE" <(listing)
check "listing rebuilt the cache" [ "$(entries)" = 2 ]
rm -f "$CACHE"/*.json
check "removing only the entries is harmless" diff -q "$BASE" <(listing)
check "entries rebuilt" [ "$(entries)" = 2 ]

# ---- 4: malformed entries are misses ----
mapfile -t E < <(find "$CACHE" -maxdepth 1 -name '*.json' | sort)
printf '{truncated' > "${E[0]}"
printf '{"v":1,"repo":"nope","uuid":"x","commit":"y","components":{}}\n' > "${E[1]}"
traced "$WORK/malformed" pvesm list "$S"
check "damaged entries are revalidated (4 dumps)" [ "$(calls_of "$WORK/malformed" dump)" = 4 ]
check "listing with damaged entries equals the baseline" diff -q "$BASE" <(listing)
for e in "${E[@]}"; do cp "$e" "$e.bak"; done
chmod 0644 "${E[0]}"
rm -f "${E[1]}"; ln -s /etc/hostname "${E[1]}"
traced "$WORK/perm-symlink" pvesm list "$S"
check "world-readable and symlinked entries are revalidated" [ "$(calls_of "$WORK/perm-symlink" dump)" = 4 ]
check "symlink was replaced by a regular file" [ ! -L "${E[1]}" ]
check "permissions were repaired" [ "$(stat -c %a "${E[0]}")" = 600 ]
check "listing equals the baseline" diff -q "$BASE" <(listing)
: > "${E[0]}"
check "empty entry is a miss" diff -q "$BASE" <(listing)
find "$CACHE" -name '*.bak' -delete

# ---- 5: repository changes behind the plugin's back are visible at once ----
restic_env "$S"
export RESTIC_CACHE_DIR=$WORK/restic-cache
VMUUID=$(pve-restic list "$S" --json | python3 -c 'import json,sys
d=json.load(sys.stdin)
print([p["uuid"] for p in d["points"] if p["type"]=="qemu"][0])')
CFGSNAP=$(restic snapshots --json --no-lock --tag "pve-restic,backup:$VMUUID,component:config" | python3 -c 'import json,sys;print(json.load(sys.stdin)[0]["id"])')
before=$(entries)
OLDVM=$(listing | awk '$1 ~ /backup\/qemu\//{print $1}' | tail -1)
[ -n "$OLDVM" ] || bad "test setup: no VM volume ID"
restic forget "$CFGSNAP" > "$WORK/forget-config.log" 2>&1
[ "$(restic snapshots --json --no-lock --tag "pve-restic,backup:$VMUUID,component:config" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))')" = 0 ] || bad "test setup: component snapshot still present"
check "the entry still exists when the repository changes" [ "$(entries)" = "$before" ]
check "a point whose component vanished is no longer listed (cache cannot resurrect it)" kind_absent qemu
check "its obsolete cache entry was swept" [ "$(entries)" = 1 ]
check "restore refuses the damaged point" restore_refused "$OLDVM"
# a fresh backup of the same guest is listed immediately and is cached
vzdump "$VM_SRC" --storage "$S" --mode stop --fleecing enabled=1,storage=local-lvm > "$WORK/backup-vm2.log" 2>&1 \
  || bad "second VM backup failed"
check "the new recovery point is cached on publication" [ "$(entries)" = 2 ]
check "inventory shows the new point and the container" [ "$(listing | wc -l)" = 2 ]

# ---- 6: restore ignores the cache and works without one ----
VMVOL=$(listing | awk '$1 ~ /backup\/qemu\//{print $1}' | tail -1)
CTVOL=$(listing | awk '$1 ~ /backup\/lxc\//{print $1}' | tail -1)
[ -n "$VMVOL" ] && [ -n "$CTVOL" ] || bad "cannot find volume IDs"
traced "$WORK/restore-warm" qmrestore "$VMVOL" "$VM_RESTORE" --storage local-lvm
check "restore with a warm cache still validates the point (dump >= 2)" [ "$(calls_of "$WORK/restore-warm" dump)" -ge 2 ]
check "VM restored" qm config "$VM_RESTORE"
destroy_guest "$VM_RESTORE"
rm -rf "/var/cache/pve-restic/$S"
qmrestore "$VMVOL" "$VM_RESTORE" --storage local-lvm > "$WORK/restore-vm-nocache.log" 2>&1
check "VM restore succeeds with no cached state" qm config "$VM_RESTORE"
rm -rf "/var/cache/pve-restic/$S"
pct restore "$CT_RESTORE" "$CTVOL" --storage local-lvm --unprivileged 1 > "$WORK/restore-ct-nocache.log" 2>&1
check "unprivileged CT restore succeeds with no cached state" pct config "$CT_RESTORE"
destroy_guest "$VM_RESTORE"; destroy_guest "$CT_RESTORE"

# ---- 7: deletion ignores the cache and forgets the entry ----
listing > /dev/null
before=$(entries)
traced "$WORK/delete" pvesm free "$CTVOL"
check "deletion validated the point afresh (dump >= 2)" [ "$(calls_of "$WORK/delete" dump)" -ge 2 ]
check "deleted point is gone from the inventory" kind_absent lxc
check "its cache entry was swept" [ "$(entries)" -lt "$before" ]

if (( FAILS )); then exit 1; fi
trap - EXIT
cleanup
record "$NAME" PASS "cache populated at publication, warm listing without read-back, cache loss and malformed entries harmless, repository changes visible, restore and deletion independent of the cache"
