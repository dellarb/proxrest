#!/bin/bash
# Offline verification of tests/run.sh: a copy of the runner whose execution step just copies a fixture to raw.log.
# Usage: tests/selftest-runner.sh   (needs no PVE host, no perl modules)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
FIX=$HERE/support/fixtures
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; checks=0
chk() { checks=$((checks+1)); if ! grep -qF -- "$2" "$1"; then fails=$((fails+1)); echo "FAIL: '$2' not in $1"; sed 's/^/    | /' "$1" | head -20; fi; }
chkn() { checks=$((checks+1)); if grep -qF -- "$2" "$1"; then fails=$((fails+1)); echo "FAIL: '$2' unexpectedly in $1"; fi; }
chkeq() { checks=$((checks+1)); [ "$1" = "$2" ] || { fails=$((fails+1)); echo "FAIL: got '$1' want '$2' ($3)"; }; }

mk() {  # mk <fixture> -> prepares $T/<fixture>/{tests/run.sh,tests/unit/*.t}; run dir in $T/<fixture>/logs
  local d=$T/$1; mkdir -p "$d/tests/unit"
  cp "$FIX/$1"/unit/*.t "$d/tests/unit/"
  awk -v fx="$FIX/$1" '
    /^# >>> EXECUTION STEP/ { print; print "run_engine() { cp \"" fx "/raw.log\" \"$RUN/raw.log\"; cp \"" fx "/engine.rc\" \"$RUN/engine.rc\"; }"; skip=1; next }
    /^# <<< EXECUTION STEP/ { skip=0 }
    !skip { print }' "$HERE/run.sh" > "$d/tests/run.sh"
  chmod +x "$d/tests/run.sh"
  grep -q 'cp ".*raw.log"' "$d/tests/run.sh" || { echo "selftest: could not patch execution step"; exit 2; }
}
run() { local d=$T/$1; shift; PROXTEST_LOGS=$d/logs "$d/tests/run.sh" "$@" > "$d/out.txt" 2>&1; echo $? > "$d/rc"; L=$d/logs/latest; O=$d/out.txt; }

# --- genuine captured log
mk genuine-clean; run genuine-clean
chkeq "$(cat $T/genuine-clean/rc)" 0 "genuine exit"
chk $O "PASS=15 FAIL=0 ERROR=0 CRASH=0"; chk $O "tests=15/15 asserts=32"; chk $O "OK"
for f in summary.txt failures.txt tests.txt meta.txt history.tsv raw.log; do chkeq "$([ -f $L/$f ] && echo y)" y "file $f"; done
chk $L/tests.txt "PASS	catalogue/redaction"; chk $L/detail/catalogue/redaction.log "RESULT PASS"
chk $L/detail/catalogue/archive-name-parsing.log "reject archive name"     # intervening TAP output attributed
cmp -s $FIX/genuine-clean/raw.log $L/raw.log; chkeq $? 0 "raw.log verbatim"
chkeq "$(wc -c < $L/failures.txt)" 0 "failures empty"
chkeq "$(readlink $T/genuine-clean/logs/latest)" "$(basename $(readlink -f $L))" "latest link"
chk $T/genuine-clean/logs/history.tsv "elapsed_s"; chk $L/meta.txt "git_sha="

# --- synthetic clean, notes
mk synthetic-clean; run synthetic-clean
chkeq "$(cat $T/synthetic-clean/rc)" 0 "clean exit"; chk $O "PASS=2 FAIL=0 ERROR=0 CRASH=0  tests=2/2 asserts=3"
chk $L/detail/alpha/two.log "NOTE a diagnostic"
chkeq "$(grep -c '' $T/synthetic-clean/logs/history.tsv)" 2 "ledger header+1"
run synthetic-clean; chkeq "$(grep -c '' $T/synthetic-clean/logs/history.tsv)" 3 "ledger append-only"
run synthetic-clean beta; chk $O "no tests match"

# --- synthetic mid-run crash + failure
mk mid-run-crash; run mid-run-crash
chkeq "$(cat $T/mid-run-crash/rc)" 1 "crash exit"
chk $O "PASS=2 FAIL=1 ERROR=1 CRASH=0"
chk $L/failures.txt "ERROR beta/y"
chk $L/failures.txt "tests/unit/beta.t:12"; chk $L/failures.txt "engine exit=255"
chkn $L/failures.txt "Other.pm"                     # foreign-file frame is not the attributed frame
chk $L/failures.txt "FAIL beta/z"; chk $L/failures.txt "tests/unit/beta.t:30: z compares | expected '1' got '2'"
chk $L/detail/beta/y.log "partial output from y"; chk $L/detail/beta/z.log "NOTE z note text"
chk $L/tests.txt "ERROR	beta/y"; chk $L/tests.txt "PASS	beta/w"; chk $L/tests.txt "FAIL	beta/z"
chk $O "tests=4/4"; chkn $O "COUNT MISMATCH"

# --- runner death
mk runner-death; run runner-death
chkeq "$(cat $T/runner-death/rc)" 1 "death exit"
chk $O "ERROR=1 CRASH=1"; chk $O "COUNT MISMATCH expected=3 (declared) records=2"
chk $L/failures.txt "ERROR delta/q"; chk $L/failures.txt "engine exit=137"; chk $L/failures.txt "half a line of output"
chk $L/failures.txt "died without SUMMARY"; chk $L/failures.txt "never began: delta/r"
chk $L/tests.txt "MISSING	delta/r"

# --- whole-file load failure
mk load-failure; run load-failure
chkeq "$(cat $T/load-failure/rc)" 1 "load exit"
chk $O "CRASH=1"; chk $L/failures.txt "CRASH tests/unit/gamma.t"; chk $L/failures.txt "BEGIN failed--compilation aborted at tests/unit/gamma.t line 9."
chk $L/failures.txt "COUNT MISMATCH"; chk $L/tests.txt "CRASH	tests/unit/gamma.t"
chk $L/detail/_crash/gamma.t.log "Can't locate JSON.pm"

# --- genuine captured failure + abort (real engine output from probe tests)
mk genuine-failure; run genuine-failure
chkeq "$(cat $T/genuine-failure/rc)" 1 "probe exit"
chk $O "PASS=15 FAIL=1 ERROR=1 CRASH=1"; chk $O "COUNT MISMATCH expected=18"; chk $L/failures.txt "tests/unit/zz-probe.t:10: sum is three | expected '3' got '2'"
chk $L/failures.txt "tests/unit/zz-probe.t:14"; chk $L/failures.txt "engine exit=7"; chk $L/detail/zz-probe/assert-fail.log "NOTE probe note"

# --- flags
run mid-run-crash
PROXTEST_LOGS=$T/mid-run-crash/logs "$T/mid-run-crash/tests/run.sh" --last > $T/last.txt; cmp -s $T/last.txt $L/summary.txt; chkeq $? 0 "--last reprints"
PROXTEST_LOGS=$T/mid-run-crash/logs "$T/mid-run-crash/tests/run.sh" --full beta/y > $T/full.txt; chk $T/full.txt "partial output from y"
PROXTEST_LOGS=$T/mid-run-crash/logs "$T/mid-run-crash/tests/run.sh" --exact beta/x > $T/ex.txt; chk $T/ex.txt "expected=1 (declared)"   # fixture replays all records, so a mismatch proves the filter selected exactly 1
PROXTEST_LOGS=$T/mid-run-crash/logs "$T/mid-run-crash/tests/run.sh" --exact beta > $T/ex2.txt 2>&1; chk $T/ex2.txt "no tests match"   # exact is not substring
n=$(ls -d $T/mid-run-crash/logs/20* | wc -l)
PROXTEST_LOGS=$T/mid-run-crash/logs "$T/mid-run-crash/tests/run.sh" --prune --keep 2 > /dev/null
chkeq "$(ls -d $T/mid-run-crash/logs/20* | wc -l)" 2 "prune keeps 2 (of $n)"
chk $T/mid-run-crash/logs/history.tsv "elapsed_s"; chkeq "$([ -f $T/mid-run-crash/logs/latest/summary.txt ] && echo y)" y "latest survives prune"

echo "runner selftest: $((checks-fails))/$checks checks passed"
[ $fails -eq 0 ]
