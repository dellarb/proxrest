#!/bin/bash
# Build the two plugin variants compared by bench-matrix.sh from a git ref (default: HEAD).
#   baseline  the plugin exactly as in <ref>
#   sorted    the same plus `--sort=name` on the container TAR command (experiment only; not adopted)
# usage: make-variants.sh [<git-ref>] [<outdir>]    (default outdir: ./variants)
set -euo pipefail
case $- in *x*) echo "refusing to run with shell tracing enabled" >&2; exit 5 ;; esac
REF=${1:-HEAD}
OUT=${2:-variants}
SRC=src/PVE/Storage/Custom/ResticPlugin
cd "$(git rev-parse --show-toplevel)"
rm -rf "$OUT"; mkdir -p "$OUT/baseline" "$OUT/sorted"
for v in baseline sorted; do
  for f in Provider.pm Restic.pm; do git show "$REF:$SRC/$f" > "$OUT/$v/$f"; done
done
OLD="my @tar = ('tar', 'cpf', '-', @flags,"
grep -qF "$OLD" "$OUT/sorted/Provider.pm" || { echo "tar command line not found in $REF; update this script" >&2; exit 1; }
python3 - "$OUT/sorted/Provider.pm" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "my @tar = ('tar', 'cpf', '-', @flags,"
assert s.count(old) == 1
open(p, 'w').write(s.replace(old, "my @tar = ('tar', 'cpf', '-', '--sort=name', @flags,", 1))
PY
echo "variants written to $OUT (baseline, sorted) from $REF"
