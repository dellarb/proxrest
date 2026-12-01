#!/bin/bash
# Workstation-side driver for bench-lxc.sh on the disposable PVE host.
#   run-remote.sh push                      copy scripts (and integration lib.sh) to the host
#   run-remote.sh start <storage> [scen..]  start the benchmark detached on the host
#   run-remote.sh status                    show the host log tail and whether it is still running
#   run-remote.sh matrix                    run the A/B matrix (baseline vs sorted) detached
#   run-remote.sh fetch <dest.jsonl>        copy the host's bench.jsonl locally
#   run-remote.sh fetch-matrix <dest.jsonl> combine all matrix runs and compat restores
# Access is by SSH key only (PVE_KEY, default ~/.ssh/pve-dev-bench). No password is read or passed
# to any command, and the script never enables shell tracing.
#   PVE_HOST (default 192.0.2.10), PVE_KEY (path to the private key).
set -euo pipefail
case $- in *x*) echo "refusing to run with shell tracing enabled" >&2; exit 5 ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
REPO_TESTS=$(cd "$HERE/../.." && pwd)
HOST=${PVE_HOST:-192.0.2.10}
KEY=${PVE_KEY:-$HOME/.ssh/pve-dev-bench}
RDIR=/root/pve-restic-bench
SSHOPTS=(-i "$KEY" -o BatchMode=yes -o ConnectTimeout=8)

rssh() { ssh "${SSHOPTS[@]}" "root@$HOST" "$@" </dev/null; }
rscp() { scp "${SSHOPTS[@]}" "$@"; }

case "${1:-}" in
  matrix)
    # full A/B matrix (baseline vs sorted, 3 repeats, cross-version restores), detached
    rssh "cd $RDIR && nohup setsid ./bench-matrix.sh > matrix.log 2>&1 < /dev/null &"
    ;;
  push)
    rssh "mkdir -p $RDIR"
    rscp "$REPO_TESTS/integration/lib.sh" "$HERE/bench-lxc.sh" "$HERE/bench-matrix.sh" "root@$HOST:$RDIR/" >/dev/null
    if [ -d "${VARIANTS:-}" ]; then # plugin variants for `matrix` (see make-variants.sh)
      rscp -r "$VARIANTS" "root@$HOST:$RDIR/variants" >/dev/null
    fi
    rssh "chmod +x $RDIR/bench-lxc.sh $RDIR/bench-matrix.sh"
    echo "pushed to $HOST:$RDIR" ;;
  start)
    shift; storage=${1:?storage}; shift
    rssh "cd $RDIR && SKIP_DESTROY=${SKIP_DESTROY:-0} nohup setsid bash ./bench-lxc.sh $storage $* > $RDIR/run.log 2>&1 < /dev/null &"
    ;;
  status)
    rssh "tail -5 $RDIR/run.log; pgrep -fa 'bench-lxc.sh|bench-matrix.sh' | grep -v pgrep || echo 'not running'" ;;
  fetch)
    dest=${2:?dest}
    rscp "root@$HOST:$RDIR/out/bench.jsonl" "$dest" >/dev/null
    echo "fetched to $dest ($(wc -l < "$dest") lines)" ;;
  fetch-matrix)
    # combine every per-run file and the cross-version restores into one JSONL, in run order
    dest=${2:?dest}
    rssh "cd $RDIR/out && cat \$(ls */bench.jsonl | sort -V) compat.jsonl 2>/dev/null" > "$dest"
    echo "fetched matrix to $dest ($(wc -l < "$dest") lines)" ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac
