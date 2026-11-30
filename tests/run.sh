#!/bin/bash
# Suite runner. Writes everything to a per-run folder and prints only a short summary.
# RULE: never re-run to see more; read the run folder (build/test-runs/latest/failures.txt first).
#
#   tests/run.sh [filter]          run cases whose id (suite/name) contains <filter>
#   tests/run.sh --exact <id>      run exactly one case id
#   tests/run.sh --last            reprint newest summary, run nothing
#   tests/run.sh --full <test>     print that test's detail log from the newest run
#   tests/run.sh --prune --keep N  delete all but the newest N runs (runs are otherwise kept)
# Env: PROXTEST_LOGS (run root), PROXTEST_TIMEOUT (seconds per test file, default 120)
#
# Protocol: test files (tests/support/ProxTest.pm) emit "@@PT <RECORD>" lines; this script only formats them.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
LOGS=${PROXTEST_LOGS:-$ROOT/build/test-runs}
TMO=${PROXTEST_TIMEOUT:-120}
SUITE_GLOB=("$HERE"/unit/*.t)

die() { echo "run.sh: $*" >&2; exit 64; }

# ---- read-only / housekeeping modes -------------------------------------------------------------
mode=run filter="" exact="" full="" keep=""
while [ $# -gt 0 ]; do
  case $1 in
    --last) mode=last ;;
    --full) mode=full; full=${2:-}; [ -n "$full" ] || die "--full needs a test id"; shift ;;
    --prune) mode=prune ;;
    --keep) keep=${2:-}; shift ;;
    --exact) exact=${2:-}; [ -n "$exact" ] || die "--exact needs a test id"; shift ;;
    -h|--help) sed -n 2,12p "$0"; exit 0 ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$filter" ] || die "one filter only"; filter=$1 ;;
  esac
  shift
done

if [ "$mode" = last ]; then
  [ -f "$LOGS/latest/summary.txt" ] || die "no previous run in $LOGS"
  cat "$LOGS/latest/summary.txt"; exit 0
fi
if [ "$mode" = full ]; then
  [ -d "$LOGS/latest/detail" ] || die "no previous run in $LOGS"
  mapfile -t hits < <(cd "$LOGS/latest/detail" && find . -name '*.log' | sed 's#^\./##; s#\.log$##' | grep -F -- "$full")
  for h in "${hits[@]}"; do [ "$h" = "$full" ] && hits=("$h") && break; done
  [ "${#hits[@]}" -eq 1 ] || die "--full '$full' matches ${#hits[@]} tests: ${hits[*]:-none}"
  cat "$LOGS/latest/detail/${hits[0]}.log"; exit 0
fi
if [ "$mode" = prune ]; then
  [[ $keep =~ ^[0-9]+$ ]] || die "--prune needs --keep N"
  [ -d "$LOGS" ] || exit 0
  mapfile -t runs < <(find "$LOGS" -maxdepth 1 -mindepth 1 -type d -name '20??????T??????Z-*' | sort -r)
  for ((i = keep; i < ${#runs[@]}; i++)); do rm -rf -- "${runs[$i]}"; done
  last=$(ls -1d "$LOGS"/20??????T??????Z-* 2>/dev/null | tail -1)
  [ -n "$last" ] && ln -sfn "$(basename "$last")" "$LOGS/latest"
  echo "pruned to newest $keep run(s); $(find "$LOGS" -maxdepth 1 -mindepth 1 -type d | wc -l) kept"; exit 0
fi

# ---- select tests (declared statically as: case 'name' => sub) ----------------------------------------
declared=$(for f in "${SUITE_GLOB[@]}"; do
  s=$(basename "$f" .t)
  grep -oE "^case '[A-Za-z0-9_.-]+'" "$f" | awk -v s="$s" -v f="${f#"$ROOT"/}" '{n=substr($0,7,length($0)-7); print s "/" n "\t" f}'
done)
if [ -n "$exact" ]; then selected=$(printf '%s\n' "$declared" | awk -F'\t' -v e="$exact" '$1==e')
elif [ -n "$filter" ]; then selected=$(printf '%s\n' "$declared" | awk -F'\t' -v f="$filter" 'index($1,f)')
else selected=$declared; fi
[ -n "$selected" ] || die "no tests match ${exact:-$filter}"
expected=$(printf '%s\n' "$selected" | wc -l)
files=$(printf '%s\n' "$selected" | cut -f2 | sort -u)

# ---- run folder ---------------------------------------------------------------------------------------
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)-$$
RUN=$LOGS/$RUN_ID
mkdir -p "$RUN/detail"
: > "$RUN/raw.log"; : > "$RUN/engine.rc"
printf '%s\n' "$selected" | cut -f1 > "$RUN/expected.txt"
start=$(date +%s.%N)

# >>> EXECUTION STEP (offline verification replaces only this function) >>>
run_engine() {
  local f
  for f in $files; do
    ( cd "$ROOT" && PROXTEST_IDS=$(printf '%s\n' "$selected" | awk -F'\t' -v f="$f" '$2==f{print $1}') \
        timeout -k 5 "$TMO" perl -I src -I tests/support/shim "$f" ) >>"$RUN/raw.log" 2>&1
    echo "$f $?" >> "$RUN/engine.rc"
  done
}
# <<< EXECUTION STEP <<<
run_engine
end=$(date +%s.%N)
elapsed=$(awk -v a="$start" -v b="$end" 'BEGIN{printf "%.2f", b-a}')

# ---- format: one pass over the protocol records ------------------------------------------------------------
# stdout of awk: COUNTS line + FIRST lines; files written: tests.txt failures.txt detail/**
counts=$(awk -v run="$RUN" -v maxfirst=5 '
function base(p) { sub(/.*\//, "", p); return p }
function slug(s) { gsub(/[^A-Za-z0-9_.\/-]/, "_", s); return s }
function logpath(id,   p, d) { p = run "/detail/" slug(id) ".log"; d = p; sub(/\/[^\/]*$/, "", d); if (!(d in mk)) { system("mkdir -p \"" d "\""); mk[d] = 1 } return p }
function emit(kind, id, where, msg) {   # failures.txt entry + first-failures list
  printf "%s %s\n  %s\n", kind, id, where >> (run "/failures.txt")
  nfirst++; if (nfirst <= maxfirst) first[nfirst] = sprintf("%-5s %s  %s", kind, id, where)
}
function close_error(why,   fr, rc, w) {
  fr = lastframe != "" ? lastframe : (lastline != "" ? lastline : "(no output)")
  rc = (curfile in frc) ? " engine exit=" frc[curfile] (frc[curfile] == 124 ? " (TIMEOUT)" : "") : ""
  w = "no TEST record (" why ")" rc "; last frame: " fr
  print "ERROR\t" cur "\t0\t" curfile >> (run "/tests.txt")
  print "ERROR: " w >> curlog; close(curlog)
  emit("ERROR", cur, curfile ": " w)
  nerror++; cur = ""
}
function crash(file, why,   i, n, ctx) {
  n = norph; ctx = ""; for (i = (n > 5 ? n - 4 : 1); i <= n; i++) ctx = ctx "\n    | " orph[i]
  print "CRASH\t" file "\t0\t" file >> (run "/tests.txt")
  emit("CRASH", file, file ": " why ctx)
  lg = logpath("_crash/" base(file)); for (i = 1; i <= n; i++) print orph[i] >> lg; close(lg)
  ncrash++; norph = 0
}
BEGIN { system("rm -f \"" run "/tests.txt\" \"" run "/failures.txt\"") }
FNR == NR { frc[$1] = $2; order[++nf] = $1; next }                       # engine.rc: "<file> <rc>"
/^@@PT / {
  line = substr($0, 6); split(line, w, " "); rec = w[1]
  if (rec == "BEGIN") {
    if (cur != "") close_error("next test began")
    cur = w[2]; curfile = w[3]; curlog = logpath(cur); nbegin++; seen[curfile] = 1
    lastframe = ""; lastline = ""; nas = 0; norph = 0
    print "BEGIN " cur " (" curfile ")" > curlog; close(curlog)
  } else if (rec == "ASSERT") {
    msg = substr(line, 8); nas++; asrt[nas] = msg
    print "ASSERT " msg >> curlog; close(curlog)
  } else if (rec == "NOTE") {
    msg = substr(line, 6 + length(w[2]) + 1)
    print "NOTE " msg >> curlog; close(curlog)
  } else if (rec == "TEST") {
    st = w[2]; id = w[3]; ms = w[4]
    if (cur == "" || id != cur) { print "TEST record for " id " outside its bracket" >> (run "/failures.txt"); nstray++; next }
    print st "\t" id "\t" ms "\t" curfile >> (run "/tests.txt")
    print "RESULT " st " " ms "ms" >> curlog; close(curlog)
    if (st == "PASS") npass++
    else { nfail++; body = ""; for (i = 1; i <= nas; i++) body = body (i > 1 ? "\n  " : "") asrt[i]
           emit("FAIL", id, (nas ? body : curfile ": FAIL without ASSERT record")) }
    cur = ""
  } else if (rec == "SUMMARY") {
    if (cur != "") close_error("engine summary before TEST")
    sfile = w[2]; seen[sfile] = 1; done[sfile] = 1
    for (i = 3; i <= 7; i++) if (w[i] ~ /^asserts=/) { split(w[i], kv, "="); nassert += kv[2] }
    norph = 0
  } else if (rec == "CRASH") {
    if (cur != "") close_error("engine crash record")
    cfile = w[2]; seen[cfile] = 1; done[cfile] = 1
    crash(cfile, "TEST CRASH: " substr(line, 6 + length(cfile) + 2))
  }
  next
}
{                                                                       # engine output between records
  if (cur != "") {
    print $0 >> curlog; close(curlog); lastline = $0
    if (match($0, /at [^ ]+ line [0-9]+/)) {
      fr = substr($0, RSTART + 3, RLENGTH - 3); split(fr, p, " line "); if (base(p[1]) == base(curfile)) lastframe = p[1] ":" p[2] " " $0
    }
  } else { orph[++norph] = $0 }
}
END {
  if (cur != "") close_error("engine output ended")
  for (i = 1; i <= nf; i++) { f = order[i]
    if (!(f in done) && (f in seen) ) { emit("CRASH", f, f ": engine died without SUMMARY (exit=" frc[f] ")"); ncrash++ }
    else if (!(f in seen)) { crash(f, "TEST CRASH: no records at all from engine (exit=" frc[f] ")") }
  }
  printf "COUNTS %d %d %d %d %d %d\n", npass, nfail, nerror, ncrash, nbegin, nassert
  for (i = 1; i <= maxfirst && i <= nfirst; i++) print "FIRST " first[i]
}' "$RUN/engine.rc" "$RUN/raw.log")
read -r _ npass nfail nerror ncrash nbegin nassert < <(printf '%s\n' "$counts" | grep '^COUNTS')
: "${npass:=0}" "${nfail:=0}" "${nerror:=0}" "${ncrash:=0}" "${nbegin:=0}" "${nassert:=0}"
touch "$RUN/failures.txt" "$RUN/tests.txt"

# ---- count cross-check (shell count of declared tests vs protocol records) ---------------------------------------
mismatch=""
if [ "$nbegin" -ne "$expected" ]; then
  mismatch="COUNT MISMATCH expected=$expected (declared) records=$nbegin"
  missing=$(cut -f2 "$RUN/tests.txt" | sort | comm -23 <(sort "$RUN/expected.txt") - | head -5 | tr '\n' ' ')
  { echo "$mismatch"; echo "  never began: ${missing:-none}"; } >> "$RUN/failures.txt"
  for m in $missing; do printf 'MISSING\t%s\t0\t-\n' "$m" >> "$RUN/tests.txt"; done
fi

# ---- meta, ledger, summary ---------------------------------------------------------------------------------------
sha=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo none)
branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo none)
dirty=$([ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ] && echo dirty || echo clean)
bad=$((nfail + nerror + ncrash)); [ -z "$mismatch" ] || bad=$((bad + 1))
rc=0; [ "$bad" -eq 0 ] || rc=1
{ echo "run_id=$RUN_ID"; echo "started_utc=$(date -u -d "@${start%.*}" +%FT%TZ)"; echo "elapsed_s=$elapsed"
  echo "git_sha=$sha"; echo "git_branch=$branch"; echo "git_tree=$dirty"; echo "filter=${exact:+exact:$exact}${filter}"
  echo "timeout_s=$TMO"; echo "exit=$rc"; echo "host_cpus=$(nproc 2>/dev/null || echo ?)"; } > "$RUN/meta.txt"
ledger="$RUN_ID	$sha	$branch	$dirty	${exact:+exact:$exact}$filter	$npass	$nfail	$nerror	$ncrash	$nbegin	$nassert	$elapsed	$rc"
[ -f "$LOGS/history.tsv" ] || printf 'run_id\tsha\tbranch\ttree\tfilter\tpass\tfail\terror\tcrash\ttests\tasserts\telapsed_s\texit\n' > "$LOGS/history.tsv"
printf '%s\n' "$ledger" >> "$LOGS/history.tsv"
{ head -1 "$LOGS/history.tsv"; echo "$ledger"; } > "$RUN/history.tsv"
{
  echo "proxrest tests: PASS=$npass FAIL=$nfail ERROR=$nerror CRASH=$ncrash  tests=$nbegin/$expected asserts=$nassert  ${elapsed}s  [$sha $dirty]"
  [ -z "$mismatch" ] || echo "$mismatch"
  printf '%s\n' "$counts" | grep '^FIRST' | sed 's/^FIRST /  /'
  [ "$bad" -eq 0 ] && echo "OK" || echo "FAILED -> read $RUN/failures.txt (do not re-run)"
  echo "run: $RUN"
} > "$RUN/summary.txt"
ln -sfn "$RUN_ID" "$LOGS/latest"
cat "$RUN/summary.txt"
exit $rc
