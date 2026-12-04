#!/bin/bash
# Phase 4 performance and deduplication matrix. Run ON the disposable PVE host as root:
#   97-performance-matrix.sh            (REPEATS=3 by default)
# Matrix: verification (basic, enhanced) x backend (local mount, plain HTTP REST) x workload
# (initial, unchanged, changed). Each run starts on a fresh repository; the guest disk is reset to the
# same baseline before every run, so the three steps of one run are the only deduplication source.
# Raw per-step logs and an index go to $RESULTS/perf/; summarise with 97-summarise.py.
#
# Scale knobs (defaults reproduce the published 512 MiB / 64 MiB matrix):
#   DISK_MIB=4096 CHG_MIB=1024 CHG_OFFSET=2048 SCALE=1g REPEATS=3 97-performance-matrix.sh
#   DISK_MIB=8192 CHG_MIB=4096 CHG_OFFSET=2048 SCALE=4g REPEATS=3 97-performance-matrix.sh
# SCALE also moves the output directory (perf-<SCALE>) so several scales do not overwrite each other.
# A guest created by an earlier, smaller scale is rejected rather than silently reused.
. "$(dirname "$0")/lib.sh"
GUEST=9970
REPEATS=${REPEATS:-3}
PORT=18018
PERF=$RESULTS/perf
FIXD=${FIXDIR:-$FIX/perf}
DEV=
mkdir -p "$FIXD"
guard_id $GUEST

# Scale knobs (defaults reproduce the original 512 MiB baseline / 64 MiB change matrix):
#   DISK_MIB    guest disk size in MiB (default 512)
#   CHG_MIB     bytes of the baseline rewritten between backups (default 64)
#   CHG_OFFSET  MiB offset the rewrite starts at (default 128)
#   FIXTAG      fixture file prefix, so several scales can share the host (default empty)
#   FIXDIR      directory for the small helper files (default $FIX/perf). The bulk of the test data is
#               streamed straight onto the guest disk, so nothing here grows with the guest size.
DISK_MIB=${DISK_MIB:-512}
CHG_MIB=${CHG_MIB:-64}
CHG_OFFSET=${CHG_OFFSET:-128}
FIXTAG=${FIXTAG:-}
SCALE=${SCALE:-}
if [ -n "$SCALE" ]; then
  PERF=$RESULTS/perf-$SCALE
  mkdir -p "$PERF"
fi
# the rewrite must fit inside the disk
[ $((CHG_OFFSET + CHG_MIB)) -le "$DISK_MIB" ] || { echo "CHG_OFFSET+CHG_MIB ($((CHG_OFFSET + CHG_MIB)) MiB) exceeds DISK_MIB ($DISK_MIB MiB)" >&2; exit 1; }

# deterministic inputs, generated as streams onto the guest disk instead of full-size files:
# a DISK_MIB pseudo-random baseline and a CHG_MIB replacement. Keeping no baseline file matters on a
# small root filesystem, where a file as large as the guest disk does not fit next to the repo loop.
# The same openssl parameters are used every run, so the baseline is reproducible.
# Repositories live on a separate mount by default: the loop filesystem is formatted for this test and a
# 4 GiB guest needs several GiB of unique packs, which must not compete with the PVE install for /. REPO_ROOT
# is one directory per run; the local backend uses it directly and the REST backend serves it over HTTP.
REPO_ROOT=${REPO_ROOT:-/mnt/restic-local/perf}
BASE_PASS="perf-baseline-$DISK_MIB"
CHG_PASS="perf-changed-$DISK_MIB-$CHG_MIB"
# repository password for the throwaway perf storage (not a secret: it never leaves the test host)
[ -s "$FIXD/pw" ] || cat /proc/sys/kernel/random/uuid > "$FIXD/pw"
# the index must live in the (possibly rescaled) output directory, so create it only after PERF is final
mkdir -p "$PERF"
INDEX=$PERF/index.tsv
: > "$INDEX"

# LVM metadata archives and vzdump temp files land on the root filesystem even though the guest disk is
# thin, and a full root fails mid-matrix with rc=28, which reads like a real failure in the logs. Keep a
# few hundred MiB free wherever the fixtures and repository live.
NEED_FIX_MIB=512
FIX_AVAIL_MIB=$(df -Pm "$(dirname "$FIXD")" | awk 'NR==2{print $4}')
[ "$FIX_AVAIL_MIB" -ge "$NEED_FIX_MIB" ] \
  || { echo "fixtures need ${NEED_FIX_MIB} MiB free under $(dirname "$FIXD"), have ${FIX_AVAIL_MIB} MiB" >&2; exit 1; }

if ! qm status $GUEST >/dev/null 2>&1; then
  # qm create takes the disk size in GiB; DISK_MIB is the real requirement, so round up
  qm create $GUEST --name perf-vm --memory 256 --smbios1 "uuid=$(cat /proc/sys/kernel/random/uuid)" \
    --scsi1 "local-lvm:$(( (DISK_MIB + 1023) / 1024 ))" > /dev/null
fi
# an existing guest must be at least as large as the requested disk; read the size PVE recorded
CUR_MIB=$(qm config $GUEST | awk -F'[ ,]+' '$1=="scsi1:"{print $3}' | sed 's/^size=//' \
            | awk '{u=substr($0,length($0),1); n=substr($0,1,length($0)-1)+0;
                    if (u=="T") n*=1024*1024; else if (u=="G") n*=1024; else if (u=="K") n/=1024;
                    printf "%d", n}')
[ "${CUR_MIB:-0}" -ge "$DISK_MIB" ] || { echo "guest $GUEST disk is ${CUR_MIB:-unknown} MiB, need $DISK_MIB MiB (destroy it and rerun)" >&2; exit 1; }
qm status $GUEST | grep -qx 'status: stopped' || { echo "guest $GUEST must be stopped" >&2; exit 1; }
# resolve the guest's data disk from its config (its volume name is not fixed by qm create)
VOL=$(qm config $GUEST | awk -F'[ ,]+' '$1=="scsi1:"{print $2}')
DEV=$(pvesm path "$VOL")
[ -b "$DEV" ] || { echo "guest disk $DEV is not a block device" >&2; exit 1; }
lvchange -ay "$(echo "$DEV" | sed 's#/dev/##')" >/dev/null 2>&1 || true

reset_disk() {
  head -c $(( DISK_MIB << 20 )) /dev/zero | openssl enc -aes-256-ctr -pass "pass:$BASE_PASS" -nosalt \
    | dd of="$DEV" bs=1M conv=notrunc status=none
  sync
}
change_disk() {
  head -c $(( CHG_MIB << 20 )) /dev/zero | openssl enc -aes-256-ctr -pass "pass:$CHG_PASS" -nosalt \
    | dd of="$DEV" bs=1M seek=$CHG_OFFSET conv=notrunc status=none
  sync
}

# one step: index line = tag mode backend rep step repo_before repo_after vzdump_exit log
step() {
  local tag=$1 mode=$2 backend=$3 rep=$4 name=$5 dir=$6 before after rc=0 log
  log="$PERF/$tag-$name.log"
  before=$(du -sb "$dir" 2>/dev/null | cut -f1)
  vzdump $GUEST --storage perf-store --mode stop --fleecing enabled=1,storage=local-lvm > "$log" 2>&1 || rc=$?
  after=$(du -sb "$dir" 2>/dev/null | cut -f1)
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$tag" "$mode" "$backend" "$rep" "$name" "$before" "$after" "$rc" "$log" >> "$INDEX"
}

for rep in $(seq 1 "$REPEATS"); do
  for mode in basic enhanced; do
    for backend in local rest; do
      tag="${SCALE:+$SCALE-}$mode-$backend-r$rep"
      if [ "$backend" = local ]; then
        dir=$REPO_ROOT/$tag
        mkdir -p "$dir"
        repo=$dir/repo
        opts=(--is_mountpoint /mnt/restic-local)
        server=
      else
        dir=$REPO_ROOT/$tag
        mkdir -p "$dir"
        restic-rest-server --no-auth --listen 127.0.0.1:$PORT --path "$dir" > "$PERF/$tag.server" 2>&1 &
        server=$!
        for _ in $(seq 1 50); do curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done
        repo=rest:http://127.0.0.1:$PORT/perf
        opts=()
      fi
      pvesm add restic perf-store --restic-repo "$repo" --content backup --restic-verify "$mode" "${opts[@]}" >/dev/null
      pve-restic set-secret perf-store repo < "$FIXD/pw" >/dev/null
      pve-restic init perf-store >/dev/null 2>&1
      reset_disk
      step "$tag" "$mode" "$backend" "$rep" initial "$dir"
      step "$tag" "$mode" "$backend" "$rep" unchanged "$dir"
      change_disk
      step "$tag" "$mode" "$backend" "$rep" changed "$dir"
      pvesm remove perf-store >/dev/null 2>&1 || true
      if [ -n "$server" ]; then kill "$server"; wait "$server" 2>/dev/null || true; fi
      rm -rf "$dir" 2>/dev/null || true
      log "finished $tag"
    done
  done
done
reset_disk
log "matrix complete: $(wc -l < "$INDEX") steps"
