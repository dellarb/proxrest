#!/bin/bash
# Workstation-side driver for bench-lxc.sh on the disposable PVE host.
#   run-remote.sh push                      copy scripts (and integration lib.sh) to the host
#   run-remote.sh start <storage> [scen..]  start the benchmark detached on the host
#   run-remote.sh status                    show the host log tail and whether it is still running
#   run-remote.sh fetch <dest.jsonl>        copy the host's bench.jsonl locally
# Host credentials come from the environment, never from this file:
#   PVE_HOST (default 192.0.2.10), PVE_ASKPASS (path to a helper that prints the root password).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO_TESTS=$(cd "$HERE/../.." && pwd)
HOST=${PVE_HOST:-192.0.2.10}
ASKPASS=${PVE_ASKPASS:?set PVE_ASKPASS to the password helper}
RDIR=/root/pve-restic-bench
SSHOPTS=(-o PubkeyAuthentication=no -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8)

export SSH_ASKPASS=$ASKPASS SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0}
rssh() { setsid ssh "${SSHOPTS[@]}" "root@$HOST" "$@" </dev/null; }
rscp() { setsid scp "${SSHOPTS[@]}" "$@"; }

case "${1:-}" in
  push)
    rssh "mkdir -p $RDIR"
    rscp "$REPO_TESTS/integration/lib.sh" "$HERE/bench-lxc.sh" "root@$HOST:$RDIR/" >/dev/null
    rssh "chmod +x $RDIR/bench-lxc.sh"
    echo "pushed to $HOST:$RDIR" ;;
  start)
    shift; storage=${1:?storage}; shift
    rssh "cd $RDIR && SKIP_DESTROY=${SKIP_DESTROY:-0} nohup setsid bash ./bench-lxc.sh $storage $* > $RDIR/run.log 2>&1 < /dev/null & echo started"
    ;;
  status)
    rssh "tail -5 $RDIR/run.log; pgrep -fa bench-lxc.sh | grep -v pgrep || echo 'not running'" ;;
  fetch)
    dest=${2:?dest}
    rscp "root@$HOST:$RDIR/out/bench.jsonl" "$dest" >/dev/null
    echo "fetched to $dest ($(wc -l < "$dest") lines)" ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac
