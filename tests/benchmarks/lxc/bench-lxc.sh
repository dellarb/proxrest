#!/bin/bash
# LXC backup benchmark for the existing vzdump -> TAR stream -> restic path (approach A, the control).
# Runs ON the disposable PVE host as root. Needs /etc/pve-restic-disposable (checked by lib.sh).
#
# usage: bench-lxc.sh <storage> [scenario ...]
#   storage   empty dedicated restic storage (its repository must hold no snapshots when L01 runs)
#   scenario  any of L01 L02 L02w L03 L04 L05 L06 L07 L08 L09 L10 L11 L12 L13 L14 L15 L16 L17
#             (default: all in order). L15 adds 1 GiB of files, L16 adds 4 GiB, L17 removes both; the
#             container rootfs must be large enough for the 4 GiB case (see the README).
#
# Output: $RESULTS/bench.jsonl (one JSON object per measurement). Payload, sizes and manifests stay on the host.
# The guest is BCT (9950); clone CLONE (9952) and restore target RCT (9951) are reserved test VMIDs.
set -uo pipefail
# Shell tracing (bash -x / set -x) prints every command line, including secrets passed as arguments.
# This harness never needs credentials, but refuse to run traced so that cannot change silently.
case $- in *x*) echo "refusing to run with shell tracing enabled (bash -x / set -x)" >&2; exit 5 ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
export RESULTS=${RESULTS:-/root/pve-restic-bench/out}
. "$HERE/lib.sh"           # marker check, guard_id, destroy_guest, ct_manifest, newest_volid (sets -euo)
set +eu

STORE=$1; shift
SCEN=${*:-L01 L02 L02w L03 L04 L05 L06 L07 L08 L09 L10 L11 L12 L13 L14 L15 L16 L17}
BCT=9950; RCT=9951; CLONE=9952
OUT=$RESULTS; JSONL=$OUT/bench.jsonl; mkdir -p "$OUT"
REPO=$(awk -v s="$STORE" '$1=="restic:" && $2==s {f=1; next} /^[^ \t]/ {f=0} f && $1=="restic-repo" {print $2}' /etc/pve/storage.cfg)
PWF=/etc/pve/priv/storage/$STORE.restic-pw
[ -n "$REPO" ] && [ -f "$PWF" ] || { echo "storage $STORE: no repo or password file" >&2; exit 2; }
TEMPLATE=$(pveam list local | awk '/alpine-.*amd64/{print $1}' | tail -1)
B=100000
R=/var/lib/lxc/$BCT/rootfs

rs() { RESTIC_REPOSITORY=$REPO RESTIC_PASSWORD_FILE=$PWF restic --no-lock "$@"; }
rs_field() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
snap_count() { rs snapshots --json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }
snap_ids() { rs snapshots --json 2>/dev/null | python3 -c 'import json,sys; print("\n".join(s["id"] for s in json.load(sys.stdin)))'; }
raw_size() { rs stats --mode raw-data --json | rs_field total_size; }

# Manifest of the container payload (container-perspective IDs), same fields as lib.sh's ct_manifest but
# with the hardlink check pointed at this benchmark's fixture (lib.sh hardcodes ./fixture/hardlink-*).
bench_manifest() ( # <vmid> <outprefix>; the guest must be stopped
  local id=$1 out=$2
  export LC_ALL=C
  pct mount "$id" >/dev/null
  trap 'pct unmount "$id" >/dev/null' EXIT
  local root=/var/lib/lxc/$id/rootfs
  ( cd "$root" && find ./fixture -xdev -printf '%p|%y|%m|%U|%G|%s|%l\n' | sort | \
      awk -F'|' 'BEGIN{OFS="|"}{ if($4>=100000)$4-=100000; if($5>=100000)$5-=100000; print }' ) > "$out.meta"
  ( cd "$root" && find ./fixture -xdev -type f -print0 | sort -z | xargs -0 sha256sum ) > "$out.sums"
  ( cd "$root" && find ./fixture -xdev -print0 | sort -z | xargs -0 getfattr -h -d -m '^user\.' 2>/dev/null | awk 'NF' ) > "$out.xattr"
  ( cd "$root" && find ./fixture -xdev ! -type l -print0 | sort -z | xargs -0 getfacl -n -p 2>/dev/null ) | grep -v '^# owner\|^# group' | \
      awk -F: 'BEGIN{OFS=":"} ($1=="user"||$1=="group") && $2 ~ /^[0-9]+$/ && $2>=100000 {$2-=100000} {print}' > "$out.acl"
  ( cd "$root" && stat -c '%i' ./fixture/bench/meta/hardlink-a ./fixture/bench/meta/hardlink-b | uniq | wc -l ) > "$out.hardlinks"
)
disk_size() { du -sb "$REPO" | cut -f1; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }

# emit k=v ... -> one JSON object line; numeric values become numbers
emit() {
  python3 -c '
import json, sys
d = {}
for a in sys.argv[1:]:
    k, v = a.split("=", 1)
    for conv in (int, float):
        try: v = conv(v); break
        except ValueError: pass
    d[k] = v
print(json.dumps(d))' "$@" impl="${IMPL:-A-tar}" rep="${REP:-0}" >> "$JSONL"
}

mount_rootfs() { pct mount "$BCT" >/dev/null; }
umount_rootfs() {
  find "$R/fixture" -uid 0 -exec chown "$B:$B" {} + 2>/dev/null   # host-root-created files -> container root
  pct unmount "$BCT" >/dev/null 2>&1 || true
}

# deterministic pseudo-random bytes: det <MiB> <file> <key>
det() { head -c $(( $1 << 20 )) /dev/zero | openssl enc -aes-128-ctr -nosalt -pass "pass:$3" -pbkdf2 2>/dev/null > "$2"; }

# ---- fixture (L01): ~250 MiB, mixed compressible/incompressible, sparse, metadata edge cases ----
make_fixture() {
  local F=$R/fixture/bench
  rm -rf "$R/fixture/bench"; mkdir -p "$F"/{app,small,db,meta,moved}
  yes 'pve-restic bench compressible line: the quick brown fox jumps over the lazy dog 0123456789' \
    | head -c $((64 << 20)) > "$F/app/compressible.txt"
  det 64 "$F/app/incompressible.bin" app-base
  det 10 "$F/app/payload-10m.bin" payload-v0
  det 64 "$F/db/records.db" db-base
  # 5000 small (2 KiB) incompressible files in 50 directories
  det 10 /tmp/bench-small.stream smallstream
  ( cd "$F/small" && split -b 2048 -a 5 -d /tmp/bench-small.stream part- )
  local i=0 f
  for f in "$F"/small/part-*; do mkdir -p "$F/small/d$((i % 50))"; mv "$f" "$F/small/d$((i % 50))/"; i=$((i + 1)); done
  rm -f /tmp/bench-small.stream
  # metadata edge cases (mirrors tests/integration/01-fixtures.sh)
  echo "hardlink target" > "$F/meta/hardlink-a"; ln "$F/meta/hardlink-a" "$F/meta/hardlink-b"
  ln -s ../app/compressible.txt "$F/meta/symlink"
  mkfifo "$F/meta/fifo"
  truncate -s 50M "$F/meta/sparse.img"; echo tail | dd of="$F/meta/sparse.img" bs=1 seek=$((40 << 20)) conv=notrunc status=none
  echo "owned by 1000" > "$F/meta/user-file"; chown "$((B + 1000)):$((B + 1000))" "$F/meta/user-file"
  echo "secret" > "$F/meta/mode600"; chmod 600 "$F/meta/mode600"
  cp "$F/meta/user-file" "$F/meta/setuid-file"; chmod 4755 "$F/meta/setuid-file"
  setfattr -n user.pvebench -v fixture-xattr "$F/meta/user-file"
  setfacl -m "u:$((B + 1000)):rw" "$F/meta/user-file"
  chown -R "$B:$B" "$F"
  chown "$((B + 1000)):$((B + 1000))" "$F/meta/user-file"
}

# source measurement at snapshot time (rootfs mounted): logical = apparent bytes, allocated = du
record_source() {
  local scn=$1
  emit scenario="$scn" kind=source \
    source_logical_bytes="$(find "$R/fixture" -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')" \
    source_allocated_bytes="$(du -sB1 "$R/fixture" | cut -f1)"
}

# measure one backup of VMID $1 (scenario $2, cache state $3)
measure_backup() {
  local vmid=$1 scn=$2 cache=$3 rc sid volid
  [ "$cache" = cold ] && { sync; echo 3 > /proc/sys/vm/drop_caches; }
  local raw0 disk0 raw1 disk1 ids0 ids1 new
  raw0=$(raw_size); disk0=$(disk_size); ids0=$(snap_ids)
  log "$scn: vzdump $vmid -> $STORE ($cache)"
  /usr/bin/time -f '%e %U %S %M' -o "$OUT/$scn.time" \
    vzdump "$vmid" --storage "$STORE" --mode snapshot > "$OUT/$scn.vzdump.log" 2>&1
  rc=$?
  read -r wall user sys rss < <(tail -1 "$OUT/$scn.time")
  raw1=$(raw_size); disk1=$(disk_size); ids1=$(snap_ids)
  # snapshots created by this run (one vzdump = config + components); submitted = their restore-size sum
  new=$(comm -13 <(echo "$ids0" | sort) <(echo "$ids1" | sort) | sed '/^$/d')
  local submitted=0 nsnap=0
  if [ $rc -eq 0 ] && [ -n "$new" ]; then
    nsnap=$(echo "$new" | wc -l)
    submitted=$(for s in $new; do rs stats --mode restore-size --json "$s" | rs_field total_size; done | awk '{t+=$1} END{print t+0}')
  fi
  volid=$(newest_volid "$STORE" "$vmid" 2>/dev/null || echo none)
  echo "$volid" > "$OUT/$scn.volid"
  emit scenario="$scn" kind=backup cache="$cache" vmid="$vmid" implementation=A-tar storage="$STORE" \
    vzdump_rc="$rc" volid="$volid" wall_s="$wall" user_s="$user" sys_s="$sys" peak_rss_kib="$rss" \
    submitted_bytes="$submitted" raw_before="$raw0" raw_after="$raw1" raw_growth=$((raw1 - raw0)) \
    disk_before="$disk0" disk_after="$disk1" disk_growth=$((disk1 - disk0)) \
    new_snapshots="$nsnap" network="n/a (local repository)"
  [ $rc -eq 0 ] || log "$scn: vzdump FAILED rc=$rc: $(tail -3 "$OUT/$scn.vzdump.log")"
}

# stop, mutate (host side, via pct mount), capture source size + manifest, start
mutate_step() {
  local scn=$1 fn=$2
  pct stop "$BCT" >/dev/null 2>&1 || true
  mount_rootfs
  [ -n "$fn" ] && $fn
  record_source "$scn"
  umount_rootfs
  bench_manifest "$BCT" "$OUT/$scn.manifest"
  pct start "$BCT" >/dev/null && sleep 3
}

mut_none() { :; }
mut_L01()  { make_fixture; }
mut_L04()  { det 10 "$R/fixture/bench/app/payload-10m.bin" payload-v1; }
mut_L05()  { det 256 "$R/fixture/bench/app/added-256m.bin" added-incompressible; }
mut_L06()  { rm -f "$R/fixture/bench/app/added-256m.bin"; }
# Large-change scenarios for the README's "1 GiB / 4 GiB of files changed" rows. They add files rather than
# rewrite the base fixture, so the guest rootfs must have room: L15 needs 1 GiB free, L16 needs 4 GiB.
mut_L15()  { det 1024 "$R/fixture/bench/app/added-1g.bin" added-1g; }
mut_L16()  { det 4096 "$R/fixture/bench/app/added-4g.bin" added-4g; }
mut_L17()  { rm -f "$R/fixture/bench/app/added-1g.bin" "$R/fixture/bench/app/added-4g.bin"; }
mut_L07()  { mkdir -p "$R/fixture/bench/moved/sub"
             mv "$R/fixture/bench/app/compressible.txt" "$R/fixture/bench/moved/sub/renamed.txt"
             mv "$R/fixture/bench/small/d0" "$R/fixture/bench/moved/d0-moved"; }
mut_L08()  { local i; det 1 /tmp/bench-ins.stream ins-stream
             # insert 200 new 2 KiB files spread over the tree, then remove every 25th original file (~200)
             for i in $(seq 1 200); do
               dd if=/tmp/bench-ins.stream of="$R/fixture/bench/small/d$((i % 50))/ins-$i" bs=2048 count=1 skip=$((i % 500)) status=none
             done
             find "$R/fixture/bench/small" -type f ! -name 'ins-*' | sort | sed -n '1~25p' | head -200 | xargs -r rm -f
             rm -f /tmp/bench-ins.stream; }
mut_L09()  { local f; for f in $(find "$R/fixture/bench/small/d1" "$R/fixture/bench/small/d2" -type f | sort | head -800); do chmod 640 "$f"; done
             setfattr -n user.pvebench -v metadata-v2 "$R/fixture/bench/meta/user-file"; }
mut_L10()  { local i; for i in $(seq 0 15); do
               dd if=/dev/urandom of="$R/fixture/bench/db/records.db" bs=4096 count=1 seek=$((i * 7919 % 16000)) conv=notrunc status=none
             done; }

run_scn() {
  local scn=$1
  case "$scn" in
    L01)  mutate_step L01 mut_L01; measure_backup $BCT L01 cold ;;
    L02)  measure_backup $BCT L02 cold ;;
    L02w) measure_backup $BCT L02w warm ;;
    L03)  pct stop $BCT >/dev/null 2>&1; pct start $BCT >/dev/null && sleep 3; measure_backup $BCT L03 cold ;;
    L04)  mutate_step L04 mut_L04; measure_backup $BCT L04 cold ;;
    L05)  mutate_step L05 mut_L05; measure_backup $BCT L05 cold ;;
    L15)  mutate_step L15 mut_L15; measure_backup $BCT L15 cold ;;
    L16)  mutate_step L16 mut_L16; measure_backup $BCT L16 cold ;;
    L17)  mutate_step L17 mut_L17; measure_backup $BCT L17 cold ;;
    L06)  mutate_step L06 mut_L06; measure_backup $BCT L06 cold ;;
    L07)  mutate_step L07 mut_L07; measure_backup $BCT L07 cold ;;
    L08)  mutate_step L08 mut_L08; measure_backup $BCT L08 cold ;;
    L09)  mutate_step L09 mut_L09; measure_backup $BCT L09 cold ;;
    L10)  mutate_step L10 mut_L10; measure_backup $BCT L10 cold ;;
    L11)  pct stop $BCT >/dev/null 2>&1; destroy_guest $CLONE
          pct clone $BCT $CLONE --full 1 --storage local-lvm >/dev/null && pct start $CLONE >/dev/null && sleep 3
          measure_backup $CLONE L11 cold
          pct stop $CLONE >/dev/null 2>&1; destroy_guest $CLONE; pct start $BCT >/dev/null ;;
    L12)  # running container: a background writer touches the database file during the backup
          pct start $BCT >/dev/null 2>&1; sleep 2
          pct exec "$BCT" -- rm -f /tmp/bench-stop
          pct exec "$BCT" -- sh -c 'i=0; while [ ! -f /tmp/bench-stop ]; do dd if=/dev/urandom of=/fixture/bench/db/records.db bs=4096 count=1 seek=$((i*7919%16000)) conv=notrunc 2>/dev/null; i=$((i+1)); sleep 0.1; done' &
          measure_backup $BCT L12 cold
          pct exec "$BCT" -- touch /tmp/bench-stop; sleep 2 ;;
    L13)  restore_check L01; restore_check L10 ;;
    L14)  # interrupt the producer: SIGTERM vzdump's process group mid-stream
          pct start $BCT >/dev/null 2>&1; local before after
          before=$(snap_count)
          setsid vzdump "$BCT" --storage "$STORE" --mode snapshot > "$OUT/L14.vzdump.log" 2>&1 & local P=$!
          # wait until restic is running (data flowing), then interrupt producer and restic
          for _ in $(seq 1 300); do pgrep -f "restic --no-lock backup|restic.*backup" >/dev/null && break; sleep 0.1; done
          sleep 2
          kill -TERM -- -$P 2>/dev/null; pkill -TERM -f "restic.*backup" 2>/dev/null || true
          wait $P 2>/dev/null; sleep 2
          after=$(snap_count)
          emit scenario=L14 kind=interrupt implementation=A-tar storage="$STORE" snapshots_before="$before" snapshots_after="$after" \
            committed_after_interrupt=$([ "$after" -gt "$before" ] && echo true || echo false) ;;
    *) log "unknown scenario $scn"; return 1 ;;
  esac
}

# restore recovery point of scenario $1 onto RCT and compare with its source manifest
restore_check() {
  local scn=$1 volid rs0 rs1 ok=1 diffs=""
  volid=$(cat "$OUT/$scn.volid" 2>/dev/null)
  [ -n "$volid" ] && [ "$volid" != none ] || { emit scenario="$scn" kind=restore status=skipped reason=no-volid; return; }
  destroy_guest "$RCT"
  rs0=$(date +%s)
  pct restore "$RCT" "$volid" --storage local-lvm --unprivileged 1 >"$OUT/$scn.restore.log" 2>&1 || { emit scenario="$scn" kind=restore status=failed; return; }
  rs1=$(( $(date +%s) - rs0 ))
  bench_manifest "$RCT" "$OUT/$scn.restored" 2>/dev/null
  # directory st_size is filesystem metadata, not payload: blank it before comparing
  for f in "$OUT/$scn.manifest" "$OUT/$scn.restored"; do
    awk -F'|' 'BEGIN{OFS="|"} $2=="d"{$6=""} {print}' "$f.meta" > "$f.meta.cmp"
  done
  for k in meta sums xattr acl hardlinks; do
    a="$OUT/$scn.manifest.$k"; b="$OUT/$scn.restored.$k"
    [ $k = meta ] && { a="$OUT/$scn.manifest.meta.cmp"; b="$OUT/$scn.restored.meta.cmp"; }
    if diff -q "$a" "$b" >/dev/null; then :; else ok=0; diffs="$diffs $k"; fi
  done
  local starts=no
  pct start "$RCT" >/dev/null 2>&1 && sleep 3 && pct exec "$RCT" -- cat /fixture/bench/meta/mode600 >/dev/null 2>&1 && starts=yes
  pct stop "$RCT" >/dev/null 2>&1 || true
  emit scenario="$scn" kind=restore status=$([ $ok = 1 ] && echo pass || echo fail) restore_s="$rs1" \
    fidelity_differs="${diffs:-none}" starts="$starts" volid="$volid"
  destroy_guest "$RCT"
}

# ---- compatibility mode ----
# COMPAT_DIR=<run dir>: restore that run's L01/L10 points with the currently installed plugin and
# compare them with the manifests recorded by that run. Writes compat.jsonl, changes nothing else.
if [ -n "${COMPAT_DIR:-}" ]; then
  OUT=$COMPAT_DIR; JSONL=$RESULTS/compat.jsonl; mkdir -p "$RESULTS"
  for scn in L01 L10; do restore_check "$scn"; done
  exit 0
fi

# ---- main ----
if [ "${SKIP_DESTROY:-0}" != 1 ] || ! pct status "$BCT" >/dev/null 2>&1; then
  destroy_guest "$BCT"
  log "creating guest $BCT from $TEMPLATE (rootfs on local-lvm)"
  pct create "$BCT" "$TEMPLATE" --hostname bench-ct --unprivileged 1 --memory 256 --swap 0 \
    --rootfs local-lvm:3 --net0 name=eth0,bridge=vmbr0,ip=manual >/dev/null || { echo "pct create failed" >&2; exit 3; }
fi
for scn in $SCEN; do
  if [ "$scn" = L01 ] && [ "$(snap_count)" != 0 ]; then echo "L01 needs an empty repository" >&2; exit 4; fi
  run_scn "$scn"
done
log "done: $JSONL"
