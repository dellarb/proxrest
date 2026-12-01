#!/bin/bash
# Host-side A/B matrix. Per repeat: baseline run and sorted run, each on a freshly initialised
# repository; then cross-version restores of both runs' recovery points; then the repeat's
# repositories are deleted to keep the scratch mount within capacity (results are kept).
# Installed plugin files are restored on exit.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PLUG=/usr/share/perl5/PVE/Storage/Custom/ResticPlugin
BK=$HERE/orig
mkdir -p "$BK" && cp -n "$PLUG/Provider.pm" "$PLUG/Restic.pm" "$BK/"
install_variant() {
  cp "$HERE/variants/$1/Provider.pm" "$HERE/variants/$1/Restic.pm" "$PLUG/" || return 1
  echo "[$(date -u +%T)] installed plugin variant: $1 (Provider.pm sha256 $(sha256sum "$PLUG/Provider.pm" | cut -c1-12))"
}
restore_plugin() { cp "$BK/Provider.pm" "$BK/Restic.pm" "$PLUG/"; echo "[$(date -u +%T)] restored original plugin"; }
trap restore_plugin EXIT

for rep in 1 2 3; do
  for impl in baseline sorted; do
    install_variant "$impl" || exit 1
    IMPL=$impl REP=$rep RESULTS=$HERE/out/$impl-r$rep "$HERE/bench-lxc.sh" "rb-$impl-$rep"
  done
  for src in baseline sorted; do
    other=$([ "$src" = baseline ] && echo sorted || echo baseline)
    install_variant "$other" || exit 1
    COMPAT_DIR=$HERE/out/$src-r$rep IMPL=$other-plugin REP=$rep RESULTS=$HERE/out \
      "$HERE/bench-lxc.sh" "rb-$src-$rep"
  done
  for impl in baseline sorted; do rm -rf "/mnt/restic-local/rb-$impl-$rep"; done
  echo "[$(date -u +%T)] repeat $rep complete; repositories removed"
done
echo "[$(date -u +%T)] matrix finished"
