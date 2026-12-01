#!/bin/bash
# Phase 4 performance and deduplication matrix. Run ON the disposable PVE host as root:
#   97-performance-matrix.sh            (REPEATS=3 by default)
# Matrix: verification (basic, enhanced) x backend (local mount, plain HTTP REST) x workload
# (initial, unchanged, changed). Each run starts on a fresh repository; the guest disk is reset to the
# same baseline before every run, so the three steps of one run are the only deduplication source.
# Raw per-step logs and an index go to $RESULTS/perf/; summarise with 97-summarise.py.
. "$(dirname "$0")/lib.sh"
GUEST=9970
REPEATS=${REPEATS:-3}
PORT=18018
PERF=$RESULTS/perf
FIXD=$FIX/perf
DEV=
mkdir -p "$PERF" "$FIXD"
guard_id $GUEST
INDEX=$PERF/index.tsv
: > "$INDEX"

# deterministic inputs: 512 MiB baseline, 64 MiB replacement written at 128 MiB
[ -s "$FIXD/base.raw" ] || head -c 512M /dev/zero | openssl enc -aes-256-ctr -pass pass:perf-baseline -nosalt -out "$FIXD/base.raw"
[ -s "$FIXD/chg.raw" ] || head -c 64M /dev/zero | openssl enc -aes-256-ctr -pass pass:perf-changed -nosalt -out "$FIXD/chg.raw"
[ -s "$FIXD/pw" ] || cat /proc/sys/kernel/random/uuid > "$FIXD/pw"

if ! qm status $GUEST >/dev/null 2>&1; then
  qm create $GUEST --name perf-vm --memory 256 --smbios1 "uuid=$(cat /proc/sys/kernel/random/uuid)" \
    --scsi1 local-lvm:0.5 > /dev/null
fi
qm status $GUEST | grep -qx 'status: stopped' || { echo "guest $GUEST must be stopped" >&2; exit 1; }
# resolve the guest's data disk from its config (its volume name is not fixed by qm create)
VOL=$(qm config $GUEST | awk -F'[ ,]+' '$1=="scsi1:"{print $2}')
DEV=$(pvesm path "$VOL")
[ -b "$DEV" ] || { echo "guest disk $DEV is not a block device" >&2; exit 1; }
lvchange -ay "$(echo "$DEV" | sed 's#/dev/##')" >/dev/null 2>&1 || true

reset_disk() { dd if="$FIXD/base.raw" of="$DEV" bs=1M conv=notrunc status=none; sync; }
change_disk() { dd if="$FIXD/chg.raw" of="$DEV" bs=1M seek=128 conv=notrunc status=none; sync; }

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
      tag="$mode-$backend-r$rep"
      if [ "$backend" = local ]; then
        dir=/mnt/restic-local/perf/$tag
        mkdir -p "$dir"
        repo=$dir/repo
        opts=(--is_mountpoint /mnt/restic-local)
        server=
      else
        dir=/var/tmp/perf-rest/$tag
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
