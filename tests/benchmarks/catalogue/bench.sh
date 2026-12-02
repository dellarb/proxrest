#!/bin/bash
# Catalogue inventory benchmark. Run ON the disposable PVE host as root.
#   bench.sh BACKEND OUTFILE        BACKEND: local | rest | rest-wan
# For ascending sizes (10, 50, 100, 300 recovery points, seeded incrementally into ONE repository per
# backend) it records:   backend  points  mode  seconds  [detail]
#   native-cold      `pvesm list` with the validation cache removed (restic's own cache kept)
#   native-warm      `pvesm list` again, three repeats (validation cache populated)
#   native-cold-all  same, validation cache AND restic's metadata cache removed (first-ever listing)
#   proto-*          prototype cold read-back strategies (batch-read.py), outside the plugin
# Cold serial listings take ~1 s per point; set SKIP_COLD_AT=300 to skip it at that size.
set -u
KIND=${1:?backend}; OUT=${2:?outfile}
SIZES=${SIZES:-"10 50 100 300"}
HERE=$(cd "$(dirname "$0")" && pwd)
STORE=catbench
W=/root/cat-$KIND
PORT=18019
WAN_MS=${WAN_MS:-25}
mkdir -p "$W"; cd "$W" || exit 1
printf 'benchpw' > pw
cleanup() {
  pvesm remove $STORE >/dev/null 2>&1
  [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null
  tc qdisc del dev lo root >/dev/null 2>&1
  rm -rf /var/cache/pve-restic/$STORE
}
trap cleanup EXIT
cleanup
rm -rf "$W/repo" /mnt/restic-local/cbrepo /var/tmp/cbrest
case $KIND in
  local) mkdir -p /mnt/restic-local/cbrepo; REPO=/mnt/restic-local/cbrepo/r
         ARGS=(--is_mountpoint /mnt/restic-local) ;;
  rest|rest-wan) mkdir -p /var/tmp/cbrest
         restic-rest-server --no-auth --listen 127.0.0.1:$PORT --path /var/tmp/cbrest >"$W/server.log" 2>&1 &
         SRV=$!; sleep 1; REPO=rest:http://127.0.0.1:$PORT/r; ARGS=() ;;
esac
export RESTIC_REPOSITORY=$REPO RESTIC_PASSWORD_FILE=$W/pw
restic init -q || exit 1
pvesm add restic $STORE --restic-repo "$REPO" --content backup --namespace pve-dev "${ARGS[@]}" 2>&1 | grep -v 'older storage API'
pve-restic set-secret $STORE repo < pw >/dev/null
[ "$KIND" = rest-wan ] || true
t() { # t CMD...: wall seconds
  local a b; a=$(date +%s.%N); "$@" >/dev/null 2>&1; local rc=$?; b=$(date +%s.%N)
  awk -v a=$a -v b=$b 'BEGIN{printf "%.2f", b-a}'; return $rc
}
rec() { printf '%s\t%s\t%s\t%s\t%s\n' "$KIND" "$have" "$1" "$2" "${3:-}" | tee -a "$OUT"; }
have=0
for n in $SIZES; do
  # seeding is done without simulated latency
  tc qdisc del dev lo root >/dev/null 2>&1
  python3 "$HERE/seed-points.py" $((n - have)) --first $((have + 1)) --jobs 3 || exit 1
  have=$n
  [ "$KIND" = rest-wan ] && tc qdisc add dev lo root netem delay ${WAN_MS}ms
  got=$(pvesm list $STORE 2>/dev/null | grep -c "$STORE:backup/")   # also populates nothing: see below
  rm -rf /var/cache/pve-restic/$STORE/catalogue
  if [ "$n" != "${SKIP_COLD_AT:-}" ]; then
    s=$(t pvesm list $STORE); rec native-cold "$s" "points listed on this run"
  else
    # still populate the validation cache for the warm series
    pvesm list $STORE >/dev/null 2>&1
  fi
  for r in 1 2 3; do s=$(t pvesm list $STORE); rec native-warm "$s" "repeat $r"; done
  c=$(ls /var/cache/pve-restic/$STORE/catalogue | wc -l)
  rec cache-entries "$c" ""
  # first-ever listing on a host: the validation cache and restic's own metadata cache are both empty
  if [ "$n" -le 100 ]; then
    rm -rf /var/cache/pve-restic/$STORE; mkdir -p /var/cache/pve-restic
    s=$(t pvesm list $STORE); rec native-cold-all "$s" ""
  fi
  # prototypes of batch read-back (they only read; nothing is cached)
  for m in serial parallel:3 mount; do
    [ "$m" = serial ] && [ "$n" -gt 100 ] && continue
    r=$(python3 "$HERE/batch-read.py" $m | awk -F'\t' '{print $3}'); rec "proto-$m" "$r" ""
  done
  tc qdisc del dev lo root >/dev/null 2>&1
done
