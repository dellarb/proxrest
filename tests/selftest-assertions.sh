#!/bin/bash
# Offline self-test for the integration assertion helpers (tests/integration/lib.sh).
# It proves that a harmless deliberately failing fixture makes the assertion fail, and that a device
# or file error is never mistaken for "pattern not found" (the `! grep` trap under bash errexit).
# Usage: tests/selftest-assertions.sh    (no PVE host needed)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; checks=0
ok() { checks=$((checks + 1)); }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); echo "FAIL: $*"; }

# Load only the assertion helpers: lib.sh itself refuses to run outside a disposable test host.
eval "$(sed -n '/^assert_grep()/,/^}/p; /^assert_no_match()/,/^}/p; /^expect_failure()/,/^}/p; /^assert_not_called()/,/^}/p' "$HERE/integration/lib.sh")"
[ "$(type -t assert_grep)" = function ] || { echo "selftest: assertion helpers not found in lib.sh" >&2; exit 2; }

printf 'line one\nhello world\nline three\n' > "$T/log"

# --- the helpers behave when the fixture is correct
assert_grep 'hello' "$T/log" >/dev/null; [ $? -eq 0 ] && ok || bad "assert_grep found a present pattern"
assert_grep 'absent' "$T/log" >/dev/null; [ $? -eq 1 ] && ok || bad "assert_grep reports a real no-match as 1"
assert_no_match "$T/log" 'absent' >/dev/null; [ $? -eq 0 ] && ok || bad "assert_no_match accepts a real no-match"
assert_no_match "$T/log" 'hello' >/dev/null 2>&1; [ $? -eq 1 ] && ok || bad "assert_no_match refuses a present pattern"

# --- a deliberately failing fixture makes each assertion fail (proof the assertions can fail)
printf 'failure marker: boom\n' > "$T/bad"
if assert_no_match "$T/bad" 'failure marker|fatal' >/dev/null 2>&1; then bad "assert_no_match passed on a matching fixture"; else ok; fi
if assert_grep 'no-such-text' "$T/bad" >/dev/null; then bad "assert_grep passed on an absent pattern"; else ok; fi

# --- grep options may precede the pattern (-i, -x); they are not mistaken for the file name
printf 'ERROR: boom\n' > "$T/upper"
assert_no_match -i "$T/upper" 'error' >/dev/null 2>&1; [ $? -eq 1 ] && ok || bad "assert_no_match -i refuses an upper-case match"
printf 'exact line\n' > "$T/exact"
assert_grep -x 'exact line' "$T/exact" >/dev/null; [ $? -eq 0 ] && ok || bad "assert_grep -x matches an exact line"
assert_no_match -x "$T/exact" 'exact' >/dev/null 2>&1; [ $? -eq 0 ] && ok || bad "assert_no_match -x accepts a partial line"

# --- a missing file is an error (2), never a no-match
assert_no_match "$T/does-not-exist" 'anything' 2>/dev/null; rc=$?
[ "$rc" -eq 2 ] && ok || bad "assert_no_match on a missing file returned $rc, expected 2"
assert_grep 'anything' "$T/does-not-exist" 2>/dev/null; rc=$?
[ "$rc" -eq 2 ] && ok || bad "assert_grep on a missing file returned $rc, expected 2"

# --- the shell is set -e; the old idiom silently passes, the helper must not
set -e
( set -e; ! grep -q 'anything' "$T/does-not-exist" 2>/dev/null ) >/dev/null 2>&1 && old_pass=0 || old_pass=1
[ "$old_pass" -eq 0 ] && ok || bad "reference: '! grep' on a missing file unexpectedly failed"
if ( set -e; assert_no_match "$T/does-not-exist" 'anything' 2>/dev/null ); then bad "assert_no_match accepted a grep error"; else ok; fi
if ( set -e; assert_no_match "$T/bad" 'failure marker|fatal' 2>/dev/null ); then bad "assert_no_match accepted a matching file"; else ok; fi
set +e

# --- command guards
expect_failure false >/dev/null 2>&1; [ $? -eq 0 ] && ok || bad "expect_failure accepts a failing command"
if expect_failure true >/dev/null 2>&1; then bad "expect_failure accepted a succeeding command"; else ok; fi
assert_not_called "$T/not-a-command-$$" 2>/dev/null; [ $? -eq 0 ] && ok || bad "assert_not_called accepts an absent command"
if assert_not_called true >/dev/null 2>&1; then bad "assert_not_called accepted a command that ran"; else ok; fi

echo "assertion selftest: $((checks - fails))/$checks checks passed"
[ "$fails" -eq 0 ] || exit 1
