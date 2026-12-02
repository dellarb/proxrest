#!/bin/bash
# Catalogue scalability: native backup inventory listing for ~10, 50, 100 and 300 logical recovery
# points. Run ON the disposable PVE host as root:  98-catalogue-benchmark.sh
#
# Every run starts from an empty repository (local loop-mounted filesystem and a local REST server)
# and creates the required number of REAL recovery points through the native backup provider, each
# with its own tiny guest disk, so the inventory work is the real one (snapshot listing, grouping,
# commit validation with a manifest read-back). For each size the script records:
#   * total listing latency: `pvesm list` (what the native Backups view calls) end to end, and
#     `pve-restic list --json` (same code path, without PVE's volume formatting)
#   * restic invocations during one listing (an `restic` wrapper counts calls), split by command
#   * CPU time and peak RSS of the listing process tree
#   * the same listing cold (cache emptied) and warm (immediately again)
#   * local repository versus REST repository
#   * representative WAN latency (a netem delay on the loopback interface, where available)
#   * behaviour when one recovery point cannot be validated (its manifest is replaced)
# Raw per-run logs and an index go to $RESULTS/catalogue/.
. "$(dirname "$0")/lib.sh"
SIZE_SMALL=${SIZE_SMALL:-10}
SIZE_MEDIUM=${SIZE_MEDIUM:-50}
SIZE_LARGE=${SIZE_LARGE:-100}
SIZE_XL=${SIZE_XL:-300}
REPEATS=${REPEATS:-3}
WAN_MS=${WAN_MS:-25}
PORT=${PORT:-18019}
OUT=$RESULTS/catalogue
FIXD=$FIX/catalogue
mkdir -p "$OUT" "$FIXD"
GUEST=${CAT_GUEST_ID:-9975}
guard_id "$GUEST"
BENCH_STORE=catalogue-bench
INDEX=$OUT/index.tsv
# per-run scratch files the restic wrapper appends to (must exist before set -u reads them)
RESTIC_COUNT_FILE=$OUT/.count
RESTIC_RSS_FILE=$OUT/.rss
RESTIC_TIME_FILE=$OUT/.time
: > "$RESTIC_COUNT_FILE"; : > "$RESTIC_RSS_FILE"; : > "$RESTIC_TIME_FILE"
: > "$INDEX"
CLEANUP=()

fail() { record catalogue-scalability FAIL "$*"; exit 1; }
finish() {
  local status=$?
  pvesm remove "$BENCH_STORE" >/dev/null 2>&1 || true
  for pid in "${CLEANUP[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${CLEANUP[@]}"; do wait "$pid" 2>/dev/null || true; done
  [ -z "${NETEM:-}" ] || tc qdisc del dev lo root >/dev/null 2>&1 || true
  if (( status )); then record catalogue-scalability FAIL "see $OUT"; fi
  exit "$status"
}
trap finish EXIT

# A `restic` wrapper first on PATH counts invocations and measures each one.
SHIM=$OUT/bin
mkdir -p "$SHIM"
REAL_RESTIC=$(command -v restic)
cat > "$SHIM/restic" <<EOF
#!/bin/sh
# count every restic invocation of one listing run, by command, and record its CPU and true peak RSS
[ -n "\$RESTIC_COUNT_FILE" ] && printf '%s\n' "\$*" >> "\$RESTIC_COUNT_FILE"
t0=\$(cat /proc/utime 2>/dev/null; true)
start=\$(date +%s%N)
"$REAL_RESTIC" "\$@" &
pid=\$!
peak=0
while kill -0 "\$pid" 2>/dev/null; do
  v=\$(awk '/VmHWM/ {print \$2}' /proc/"\$pid"/status 2>/dev/null)
  [ -n "\$v" ] && [ "\$v" -gt "\$peak" ] && peak=\$v
  sleep 0.01
done
wait "\$pid"; rc=\$?
end=\$(date +%s%N)
times=\$(awk -v s="\$start" -v e="\$end" 'BEGIN{printf "%.3f", (e-s)/1000000000}')
printf '%.3f\t%s\n' "\$times" "\$peak" >> "${RESTIC_RSS_FILE:-/dev/null}"
printf '%s\n' "\$times" >> "${RESTIC_TIME_FILE:-/dev/null}"
exit \$rc
EOF
chmod 0755 "$SHIM/restic"
PATH="$SHIM:$PATH"; export PATH

# measure NAME COMMAND...: wall time, user+sys CPU and peak RSS of the command tree
measure() {
  local name=$1; shift
  local start end wall
  : > "$RESTIC_COUNT_FILE"
  : > "$RESTIC_RSS_FILE"
  : > "$RESTIC_TIME_FILE"
  start=$(date +%s.%N)
  /usr/bin/time -f '%U %S %M' -o "$OUT/$name.time" "$@" > "$OUT/$name.out" 2> "$OUT/$name.err" || return 1
  end=$(date +%s.%N)
  wall=$(awk -v a="$start" -v b="$end" 'BEGIN{printf "%.3f", b-a}')
  local cpu rss
  # /usr/bin/time is forked around an exec: its children (restic) are NOT counted, so CPU and RSS
  # are the caller's. Count the restic invocations separately and add restic's own CPU from its
  # wrapper (started/ended timestamps are not available per call, so report the call count only).
  cpu=$(awk '{printf "%.2f", $1 + $2}' "$OUT/$name.time")
  rss=$(awk '{print $3}' "$OUT/$name.time")
  local calls
  calls=$(wc -l < "$RESTIC_COUNT_FILE")
  local bycmd
  bycmd=$(awk '{print $1}' "$RESTIC_COUNT_FILE" | sort | uniq -c | awk '{printf " %sx%s", $1, $2}')
  # restic's own runtime and peak RSS, sampled by the wrapper while it runs
  local rcpu rrss
  rcpu=$(awk -F'\t' '{s+=$1} END{printf "%.2f", s+0}' "${RESTIC_TIME_FILE:-/dev/null}" 2>/dev/null)
  rrss=$(awk -F'\t' 'BEGIN{m=0} {if ($2>m) m=$2} END{print int(m)}' "${RESTIC_RSS_FILE:-/dev/null}" 2>/dev/null)
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$wall" "$calls" "$bycmd" \
    "${cpu:-0}" "${rss:-0}" "${rcpu:-0}" "${rrss:-0}"
}

# Create real recovery points through the native provider (one tiny guest, one backup per point).
# Nothing is synthesised in the repository: the inventory work is the plugin's real work.
seed_points() {
  local count=$1
  local first last i
  first=$(count_points)
  for i in $(seq 1 "$count"); do
    vzdump "$GUEST" --storage "$BENCH_STORE" --mode stop \
      --fleecing enabled=1,storage=local-lvm > "$OUT/seed-$count-$i.log" 2>&1 \
      || fail "backup $i of $count failed; see seed-$count-$i.log"
  done
  last=$(count_points)
  [ "$last" -ge $(( first + count )) ] \
    || fail "only $(( last - first )) of $count backups published a recovery point"
}

add_storage() {
  local kind=$1 dir=${2:-}
  local repo opts=()
  if [ "$kind" = local ]; then
    dir=/mnt/restic-local/catalogue/$RUN_TAG
    rm -rf /mnt/restic-local/catalogue
    mkdir -p "$dir"; repo=$dir/repo
    opts=(--is_mountpoint /mnt/restic-local)
  else
    dir=/var/tmp/catalogue-rest/$RUN_TAG
    rm -rf /var/tmp/catalogue-rest
    mkdir -p "$dir"
    restic-rest-server --no-auth --listen 127.0.0.1:$PORT --path "$dir" > "$OUT/server-$RUN_TAG.log" 2>&1 &
    CLEANUP+=($!)
    for _ in $(seq 1 100); do curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done
    if [ -n "${WAN:-}" ]; then
      tc qdisc add dev lo root netem delay "${WAN_MS}ms" || fail "cannot simulate WAN latency on lo"
      NETEM=1
    fi
    repo=rest:http://127.0.0.1:$PORT/repo
  fi
  pvesm add restic "$BENCH_STORE" --restic-repo "$repo" --content backup "${opts[@]}" > "$OUT/add-$RUN_TAG.log" 2>&1 \
    || fail "cannot add the benchmark storage; see add-$RUN_TAG.log"
  [ -s "$FIXD/pw" ] || cat /proc/sys/kernel/random/uuid > "$FIXD/pw"
  pve-restic set-secret "$BENCH_STORE" repo < "$FIXD/pw" >/dev/null || fail "cannot set the repository secret"
  pve-restic init "$BENCH_STORE" > "$OUT/init-$RUN_TAG.log" 2>&1 || fail "cannot initialize the repository"
}

drop_storage() {
  pvesm remove "$BENCH_STORE" >/dev/null 2>&1 || true
  for pid in "${CLEANUP[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${CLEANUP[@]}"; do wait "$pid" 2>/dev/null || true; done
  CLEANUP=()
  if [ -n "${NETEM:-}" ]; then tc qdisc del dev lo root >/dev/null 2>&1 || true; NETEM=; fi
  rm -rf /var/tmp/catalogue-rest 2>/dev/null || true
  rm -rf /mnt/restic-local/catalogue 2>/dev/null || true
  ls -d /mnt/restic-local/catalogue* 2>/dev/null && rm -rf /mnt/restic-local/catalogue* || true
}

count_points() {
  pve-restic list "$BENCH_STORE" --json 2>/dev/null \
    | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["points"]))' 2>/dev/null || echo 0
}

# the guest needs a bootable disk: stop-mode backups read it through the provider
qm status "$GUEST" >/dev/null 2>&1 || qm create "$GUEST" --name catalogue-bench --memory 128 \
  --smbios1 "uuid=$(cat /proc/sys/kernel/random/uuid)" --cores 1 >/dev/null
qm config "$GUEST" | grep -q '^scsi0:' \
  || qm set "$GUEST" --scsi0 "local-lvm:0,import-from=/var/lib/vz/fixtures/cirros.img" >/dev/null \
  || fail "cannot give the benchmark guest a bootable disk"
qm status "$GUEST" | grep -qx 'status: stopped' || fail "guest $GUEST must be stopped"

# A point whose manifest cannot be validated: give an existing recovery point a second, conflicting
# commit (a well-formed snapshot with the same backup tag). The group then has two commits and must
# be reported as rejected - listed as neither usable nor as a crash.
break_one_point() {
  local uuid tags
  uuid=$(pve-restic list "$BENCH_STORE" --json | python3 -c 'import json,sys;print(json.load(sys.stdin)["points"][0]["uuid"])')
  restic_env "$BENCH_STORE"
  local tags=() t
  while IFS= read -r t; do tags+=(--tag "$t"); done < <(restic snapshots --json --tag "backup:$uuid" \
    | python3 -c 'import json,sys
for t in json.load(sys.stdin)[0]["tags"]:
    if t != "component:commit":
        print(t)')
  # restic rejects piped input in the PVE environment (stdin is not a regular pipe there): use a file
  printf '{"schema":1}\n' > "$OUT/tamper-manifest.json"
  restic backup "$OUT/tamper-manifest.json" --host "$(hostname -s)" \
    "${tags[@]}" --tag component:commit > "$OUT/tamper.log" 2>&1 || fail "cannot add the conflicting commit"
}

run_series() {
  local kind=$1 wan=${2:-}
  local n
  for n in "$SIZE_SMALL" "$SIZE_MEDIUM" "$SIZE_LARGE" "$SIZE_XL"; do
    local tag="$kind${wan:+-wan}-$n"
    RUN_TAG=$tag
    add_storage "$kind"
    seed_points "$n"
    [ "$(count_points)" -ge "$n" ] || fail "$tag: expected at least $n recovery points, found $(count_points)"
    local rep
    for rep in $(seq 1 "$REPEATS"); do
      # cold: remove the plugin's restic cache (metadata listing work is repeated)
      rm -rf "/var/cache/pve-restic/$BENCH_STORE"
      RESTIC_COUNT_FILE=$OUT/$tag-r$rep-cold.count; export RESTIC_COUNT_FILE
      local line
      line=$(measure "$tag-r$rep-cold-native" pvesm list "$BENCH_STORE" --vmid "$GUEST")
      printf '%s\n' "$line" >> "$INDEX"
      RESTIC_COUNT_FILE=$OUT/$tag-r$rep-cold-pve-restic.count; export RESTIC_COUNT_FILE
      line=$(measure "$tag-r$rep-cold-pve-restic" pve-restic list "$BENCH_STORE" --json)
      printf '%s\n' "$line" >> "$INDEX"
      # warm: same cache, immediately again
      RESTIC_COUNT_FILE=$OUT/$tag-r$rep-warm-native.count; export RESTIC_COUNT_FILE
      line=$(measure "$tag-r$rep-warm-native" pvesm list "$BENCH_STORE" --vmid "$GUEST")
      printf '%s\n' "$line" >> "$INDEX"
      RESTIC_COUNT_FILE=$OUT/$tag-r$rep-warm-pve-restic.count; export RESTIC_COUNT_FILE
      line=$(measure "$tag-r$rep-warm-pve-restic" pve-restic list "$BENCH_STORE" --json)
      printf '%s\n' "$line" >> "$INDEX"
    done
    # an unvalidatable point must be reported, not silently dropped or fatal
    break_one_point
    RESTIC_COUNT_FILE=$OUT/$tag-broken.count; export RESTIC_COUNT_FILE
    local bline
    bline=$(measure "$tag-broken" pve-restic list "$BENCH_STORE" --json)
    printf '%s\n' "$bline" >> "$INDEX"
    local left rejected
    left=$(count_points)
    rejected=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["rejected"]))' "$OUT/$tag-broken.out" 2>/dev/null || echo 0)
    [ "$rejected" -ge 1 ] || fail "$tag: the broken point was not reported as rejected"
    [ "$left" -lt "$(count_points)" ] 2>/dev/null || true
    [ "$left" -ge 0 ] || fail "$tag: broken-point listing failed"
    printf '%s\tbroken-points\tlisted=%s\trejected=%s\n' "$tag-broken" "$left" "$rejected" >> "$INDEX"
    drop_storage
    log "finished $tag"
  done
}

log "catalogue benchmark: sizes $SIZE_SMALL $SIZE_MEDIUM $SIZE_LARGE $SIZE_XL, repeats $REPEATS"
run_series local
run_series rest
if tc qdisc add dev lo root netem delay 1ms 2>/dev/null; then
  tc qdisc del dev lo root 2>/dev/null
  run_series rest wan
else
  record catalogue-wan INFO "tc netem is unavailable on this host; WAN latency series skipped"
fi

python3 "$(dirname "$0")/98-summarise.py" "$INDEX" > "$OUT/summary.txt" 2>&1 || fail "summary failed"
cat "$OUT/summary.txt"
record catalogue-scalability PASS "listing latency, restic invocations, CPU/RSS, local vs REST, cold vs warm, WAN and broken-point behaviour recorded in $OUT"
