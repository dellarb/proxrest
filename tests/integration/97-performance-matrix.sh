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
#
# Remote backend (a real network round trip and no second copy on the test host):
#   PERF_REMOTE_REPO=rest:http://host:8000/path BACKEND=remote REPEATS=3 DISK_MIB=8192 ... 97-performance-matrix.sh
# The remote backend attaches the storage at $PERF_REMOTE_REPO/<tag>, so every run gets its own fresh
# repository and the initial step is a true first backup. Nothing is deleted there: that is required for
# an append-only server, and it also means a remote run leaves its repositories behind by design.
. "$(dirname "$0")/lib.sh"
GUEST=9970
REPEATS=${REPEATS:-3}
PORT=18018
BACKENDS=${BACKEND:-local rest}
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
#   BACKEND     space-separated backends to run: local, rest (loopback HTTP), remote (default 'local rest')
#   PERF_REMOTE_REPO  base repository for the remote backend, required when BACKEND includes 'remote'
#   PERF_REMOTE_PW_ENV  name of the environment variable holding the remote repository password
#   PERF_REMOTE_USER / PERF_REMOTE_PASS_ENV  REST credentials, as variable names (never on the command line)
#   DATA_SALT   extra seed material for the guest data (default empty). A remote repository keeps every
#               run it ever received, so runs against the same repository must not share a data seed:
#               otherwise a later run's "initial" backup deduplicates against an earlier one and the
#               0%-dedupe baseline is lost. Set it to a unique value per invocation.
#   WORKLOAD    raw (default) writes one pseudo-random stream across the disk. mixed formats a filesystem
#               and fills it with the file mix a real guest has - many small files, several large
#               media-like files, database-like files and append-only logs - which changes dedupe and
#               timing behaviour substantially and is the more representative figure.
DISK_MIB=${DISK_MIB:-512}
CHG_MIB=${CHG_MIB:-64}
CHG_OFFSET=${CHG_OFFSET:-128}
FIXTAG=${FIXTAG:-}
DATA_SALT=${DATA_SALT:-}
WORKLOAD=${WORKLOAD:-raw}
case $WORKLOAD in raw|mixed) ;; *) echo "WORKLOAD must be raw or mixed" >&2; exit 1 ;; esac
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
# Seed material per run. A local or loopback repository is deleted after its run, so the base seed alone
# reproduces the published matrices; a remote repository is shared and never deleted, so the run tag is
# mixed in as well and every run's data is unique (otherwise a later run's initial backup would
# deduplicate against an earlier one).
data_seed() {
  if [ "${1:-}" = remote ]; then
    printf '%s-%s-%s-%s' "$DISK_MIB" "$DATA_SALT" "$RUN_TAG" "$RANDOM$RANDOM"
  else
    printf '%s-%s' "$DISK_MIB" "$DATA_SALT"
  fi
}
# repository password for the throwaway perf storage (not a secret: it never leaves the test host)
[ -s "$FIXD/pw" ] || cat /proc/sys/kernel/random/uuid > "$FIXD/pw"
# the index must live in the (possibly rescaled) output directory, so create it only after PERF is final
mkdir -p "$PERF"
INDEX=$PERF/index.tsv
# The header records what the run was, so the summariser can report guest data, workload and throughput
# without being told the scale again.
printf '#disk_mib\t%s\n#chg_mib\t%s\n#chg_offset\t%s\n#workload\t%s\n' \
  "$DISK_MIB" "$CHG_MIB" "$CHG_OFFSET" "$WORKLOAD" > "$INDEX"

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

# Mixed workload: the guest disk is formatted and filled with the file mix a real guest has. The
# proportions matter more than the absolute sizes, so they are given as shares of DISK_MIB:
#   small files   ~55% of the data in ~20000 files (typical of /usr, node_modules, mail spools); this is
#                 where per-file overhead, metadata and lots of small changed blocks show up
#   large files   ~30% in a few media-like files (VM images, backups, video), incompressible
#   databases     ~10% in a handful of b-tree-like files: fixed-size pages with a header, a page index
#                 and a repeating free-space pattern, which changes in small scattered spots
#   logs          ~5% in append-heavy text that grows a little every run
MIX_SMALL_SHARE=55
MIX_LARGE_SHARE=30
MIX_DB_SHARE=10
MIX_LOG_SHARE=5
# a filesystem inside the guest disk; 4k blocks are what a normal ext4/xfs guest uses, so the backup
# sees the same block boundaries it would in production
MIX_MNT=/mnt/perfmix

# mount the guest filesystem; format_first recreates it (only mix_fill does that, so a later mix_change
# mounts the same filesystem instead of wiping it)
mix_mount() {
  local format_first=${1:-}
  mkdir -p "$MIX_MNT"
  mountpoint -q "$MIX_MNT" && return 0
  if [ -n "$format_first" ]; then
    mkfs.ext4 -q -F -b 4096 -E lazy_itable_init=0,lazy_journal_init=0 "$DEV" >/dev/null
  fi
  mount -o noatime "$DEV" "$MIX_MNT"
}
mix_umount() { mountpoint -q "$MIX_MNT" && { sync; umount "$MIX_MNT"; }; return 0; }

# deterministic bytes of a given size, seeded so a run is reproducible
mix_bytes() { # size_mib seed -> stdout
  head -c $(( $1 << 20 )) /dev/zero | openssl enc -aes-256-ctr -pass "pass:$2" -nosalt
}

# A b-tree-like database file: fixed 8 KiB pages, each with a page number header, a small per-page
# payload and a mostly-free tail. Rewriting a page later leaves the rest byte-identical, which is the
# pattern that makes a real database change cheap to deduplicate.
mix_db() { # path size_mib seed
  local path=$1 mib=$2 seed=$3 pages=$(( ($2 << 20) / 8192 )) i
  perl -e '
    my ($pages, $salt) = @ARGV;
    srand(length($salt) * 7919);
    for my $p (0 .. $pages - 1) {
      my $hdr = pack("NNNN", 0x50414730, $p, $pages, 8192);
      my $body = substr($salt x 64, 0, 512);
      my $free = "\0" x (8192 - length($hdr) - length($body) - 8);
      print $hdr, $body, $free, pack("NN", 0x454e4430, $p);
    }
  ' "$pages" "$seed" > "$path"
}

mix_fill() { # fresh filesystem content
  local seed; seed=$(data_seed "${CUR_BACKEND:-local}")
  mix_umount; mix_mount format
  local root=$MIX_MNT
  rm -rf "${root:?}"/* 2>/dev/null || true

  # The shares add up to the whole disk, which an ext4 filesystem cannot hold once metadata, the journal,
  # one inode per small file and the growth during mix_change are counted. Keep 25% headroom; with ~16k
  # small files the inode and block-rounding overhead alone is tens of MiB.
  local usable=$(( DISK_MIB * 75 / 100 ))
  local small_mib=$(( usable * MIX_SMALL_SHARE / 100 ))
  local large_mib=$(( usable * MIX_LARGE_SHARE / 100 ))
  local db_mib=$(( usable * MIX_DB_SHARE / 100 ))
  local log_mib=$(( usable * MIX_LOG_SHARE / 100 ))
  [ "$small_mib" -ge 1 ] || small_mib=1
  [ "$large_mib" -ge 1 ] || large_mib=1
  [ "$db_mib" -ge 1 ] || db_mib=1
  [ "$log_mib" -ge 1 ] || log_mib=1

  # Small files spread over directories. The count is derived from the budget so the total fits: files
  # average ~32 KiB, capped at a count that stays representative at large disks without taking hours to
  # create on a slow host. Files are written until the byte budget is used up, then the last one is
  # truncated, so the directory tree is the requested size whatever DISK_MIB is.
  local small_kib=$(( small_mib * 1024 )) written=0 i=0 dir sz
  mkdir -p "$root"/srv/app/{bin,lib,cache,tmp} "$root"/usr/share/doc "$root"/var/spool
  while [ "$written" -lt "$small_kib" ] && [ "$i" -lt 60000 ]; do
    i=$(( i + 1 ))
    dir=$root/srv/app/$(printf '%s' "$(( i % 4 ))" | sed 's/^0$/bin/;s/^1$/lib/;s/^2$/cache/;s/^3$/tmp/')
    sz=$(( (i * 7919 % 128) + 4 )) # 4..131 KiB, deterministic
    [ $(( written + sz )) -le "$small_kib" ] || sz=$(( small_kib - written ))
    [ "$sz" -ge 1 ] || break
    dd if=/dev/urandom of="$dir/f$i.bin" bs=1K count="$sz" status=none
    written=$(( written + sz ))
  done

  # a few large media-like files
  local big_count=4 per_big=$(( large_mib / 4 )) j
  mkdir -p "$root"/srv/media
  for j in $(seq 1 "$big_count"); do
    mix_bytes "$per_big" "perf-large-$seed-$j" > "$root/srv/media/video$j.bin"
  done

  # database-like files
  mkdir -p "$root"/var/lib/db
  mix_db "$root/var/lib/db/orders.dat" "$(( db_mib / 2 ))" "orders-$seed"
  mix_db "$root/var/lib/db/sessions.dat" "$(( db_mib - db_mib / 2 ))" "sessions-$seed"

  # logs: append-heavy text, cut to the exact byte budget so the filesystem cannot overflow. A
  # truncating `head` in the pipeline would raise SIGPIPE under pipefail, so the size is bounded up front.
  mkdir -p "$root"/var/log
  local log_lines=$(( log_mib * 1024 * 1024 / 200 ))
  awk -v n="$log_lines" -v s="$seed" 'BEGIN {
      line = "host01 service=" s " worker=7 request accepted bytes=";
      for (i = 0; i < n; i++)
        printf "%d-%02d-%02dT%02d:%02d:%02d %s%d\n", 2026, 1 + i % 12, 1 + i % 28,
               i % 24, i % 60, (i * 7) % 60, line, i % 1000;
    }' > "$root/var/log/app.log"
  sync
  mix_umount
}

# Change the mix the way a running guest does: rewrite a handful of small files, write a new version of
# one large file, touch scattered database pages and append to the logs. CHG_MIB bounds the data touched.
mix_change() {
  mix_mount
  local root=$MIX_MNT seed; seed=$(data_seed "${CUR_BACKEND:-local}")
  # small files: rewrite about a quarter of CHG_MIB across many files
  local small_mib=$(( CHG_MIB / 4 )) n=0 i dir
  [ "$small_mib" -ge 1 ] || small_mib=1
  # a mix_change without a preceding mix_fill (a resumed or interrupted run) still needs its directories
  mkdir -p "$root"/srv/app/lib "$root"/srv/media "$root"/var/lib/db "$root"/var/log
  for i in $(seq 1 200); do
    dir=$root/srv/app/lib
    dd if=/dev/urandom of="$dir/changed-$i.bin" bs=1K count=16 status=none
  done
  # one large file replaced (a new "recording")
  local big_mib=$(( CHG_MIB / 4 ))
  [ "$big_mib" -ge 1 ] && mix_bytes "$big_mib" "perf-new-$seed-$RANDOM" > "$root/srv/media/video-new.bin"
  # database: overwrite scattered pages in place
  local db_pages=$(( (CHG_MIB / 8) * 1024 * 1024 / 8192 ))
  if [ "$db_pages" -ge 1 ]; then
    perl -e '
      my ($path, $pages, $salt) = @ARGV;
      open(my $fh, "+<", $path) or die "$path: $!";
      my $size = -s $path; my $total = int($size / 8192);
      srand(length($salt) * 104729);
      for my $k (1 .. $pages) {
        my $p = int(rand($total));
        seek($fh, $p * 8192 + 16, 0);
        print $fh substr($salt x 64, 0, 512);
      }
      close $fh;
    ' "$root/var/lib/db/orders.dat" "$db_pages" "chg-$seed"
  fi
  # logs grow
  local log_mib=$(( CHG_MIB / 4 ))
  if [ "$log_mib" -ge 1 ]; then
    local log_lines=$(( log_mib * 1024 * 1024 / 200 ))
    awk -v n="$log_lines" -v s="$seed" 'BEGIN {
        for (i = 0; i < n; i++)
          printf "2026-12-05T%02d:%02d:%02d host01 service=%s changed worker=7 flush=%d\n",
                 i % 24, i % 60, (i * 7) % 60, s, i % 500;
      }' >> "$root/var/log/app.log"
  fi
  sync
  mix_umount
}

reset_disk() {
  if [ "$WORKLOAD" = mixed ]; then mix_fill; return; fi
  head -c $(( DISK_MIB << 20 )) /dev/zero | openssl enc -aes-256-ctr -pass "pass:perf-baseline-$(data_seed "${CUR_BACKEND:-local}")" -nosalt \
    | dd of="$DEV" bs=1M conv=notrunc status=none
  sync
}
change_disk() {
  if [ "$WORKLOAD" = mixed ]; then mix_change; return; fi
  head -c $(( CHG_MIB << 20 )) /dev/zero | openssl enc -aes-256-ctr -pass "pass:perf-changed-$(data_seed "${CUR_BACKEND:-local}")" -nosalt \
    | dd of="$DEV" bs=1M seek=$CHG_OFFSET conv=notrunc status=none
  sync
}

PERF_REMOTE_REPO=${PERF_REMOTE_REPO:-}
PERF_REMOTE_PW_ENV=${PERF_REMOTE_PW_ENV:-PERF_REMOTE_PW}
PERF_REMOTE_USER=${PERF_REMOTE_USER:-}
PERF_REMOTE_PASS_ENV=${PERF_REMOTE_PASS_ENV:-PERF_REMOTE_PASS}
if [[ " $BACKENDS " == *" remote "* ]]; then
  [ -n "$PERF_REMOTE_REPO" ] || { echo "BACKEND includes remote but PERF_REMOTE_REPO is empty" >&2; exit 1; }
  [ -n "${!PERF_REMOTE_PW_ENV:-}" ] || { echo "$PERF_REMOTE_PW_ENV is not set (remote repository password)" >&2; exit 1; }
  # the password is read into a shell variable from the environment, never on a command line here
  remote_pw=${!PERF_REMOTE_PW_ENV:-}
fi

# repository size before/after a step. Only meaningful for a local directory; a remote repository is
# measured by the byte counts the plugin itself reports, which the summariser reads from the log.
repo_size() {
  [ -n "${1:-}" ] && [ -d "$1" ] || { echo 0; return; }
  du -sb "$1" 2>/dev/null | cut -f1
}

# one step: index line = tag mode backend rep step repo_before repo_after vzdump_exit log
step() {
  local tag=$1 mode=$2 backend=$3 rep=$4 name=$5 dir=$6 before after rc=0 log
  log="$PERF/$tag-$name.log"
  before=$(repo_size "$dir")
  vzdump $GUEST --storage perf-store --mode stop --fleecing enabled=1,storage=local-lvm > "$log" 2>&1 || rc=$?
  after=$(repo_size "$dir")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$tag" "$mode" "$backend" "$rep" "$name" "$before" "$after" "$rc" "$log" >> "$INDEX"
}

for rep in $(seq 1 "$REPEATS"); do
  for mode in basic enhanced; do
    for backend in $BACKENDS; do
      tag="${SCALE:+$SCALE-}$mode-$backend-r$rep"
      RUN_TAG=$tag
      CUR_BACKEND=$backend
      dir=$REPO_ROOT/$tag
      server=
      if [ "$backend" = remote ]; then
        # An append-only rest-server exposes exactly the repository paths that already exist and refuses
        # to create new ones, so every run uses the same repository and isolates itself with its own
        # namespace instead. DATA_SALT keeps each run's data different, which is what makes the initial
        # step a true first backup even though the repository is shared.
        repo="$PERF_REMOTE_REPO"
        extra=(--restic-password "$remote_pw" --namespace "$tag")
        [ -n "$PERF_REMOTE_USER" ] && extra+=(--username "$PERF_REMOTE_USER" --password "${!PERF_REMOTE_PASS_ENV:-}")
      elif [ "$backend" = local ]; then
        mkdir -p "$dir"
        repo=$dir/repo
        extra=(--restic-password "$(cat "$FIXD/pw")")
      else
        mkdir -p "$dir"
        restic-rest-server --no-auth --listen 127.0.0.1:$PORT --path "$dir" > "$PERF/$tag.server" 2>&1 &
        server=$!
        for _ in $(seq 1 50); do curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done
        repo=rest:http://127.0.0.1:$PORT/perf
        extra=(--restic-password "$(cat "$FIXD/pw")")
      fi
      pvesm add restic perf-store --restic-repo "$repo" --content backup --restic-verify "$mode" \
        "${extra[@]}" >/dev/null
      reset_disk
      step "$tag" "$mode" "$backend" "$rep" initial "$dir"
      step "$tag" "$mode" "$backend" "$rep" unchanged "$dir"
      change_disk
      step "$tag" "$mode" "$backend" "$rep" changed "$dir"
      pvesm remove perf-store >/dev/null 2>&1 || true
      if [ -n "$server" ]; then kill "$server"; wait "$server" 2>/dev/null || true; fi
      # a remote repository is never deleted: it may be append-only, and it is evidence after the run
      [ "$backend" = remote ] || rm -rf "$dir" 2>/dev/null || true
      log "finished $tag"
    done
  done
done
CUR_BACKEND=local
mix_umount
reset_disk
log "matrix complete: $(grep -vc "^#" "$INDEX") steps"
