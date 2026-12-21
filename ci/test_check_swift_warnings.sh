#!/usr/bin/env bash
# Behaviour test for ci/check_swift_warnings.py on recorded logs (E40 S1).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
chk() { python3 -I "$here/check_swift_warnings.py" "$@"; }
W='/Users/x/work/NotchSixty/Audio/A.swift'
W2='/Users/x/work/NotchSixty/UI/B.swift'
T='/Users/x/work/NotchSixtyTests/CTests.swift'
log() { # name lines...
  local f="$tmp/$1.log"; shift
  { printf '%s\n' "$@"; echo '** TEST BUILD SUCCEEDED **'; } > "$f"
}
BASE=("$W:10:5: warning: capture of 'x' with non-Sendable type 'X' in a '@Sendable' closure"
      "$W:20:5: warning: capture of 'x' with non-Sendable type 'X' in a '@Sendable' closure"
      "$W2:7:3: warning: main actor-isolated property 'p' can not be referenced from a nonisolated context"
      "$T:3:9: warning: call to main actor-isolated instance method 'go()' in a synchronous nonisolated context")
log base "${BASE[@]}"
chk update "$tmp/base.log" "$tmp/baseline.txt"
[ "$(grep -vc '^#' "$tmp/baseline.txt")" = 3 ] || { echo "FAIL update: expected 3 keys"; exit 1; }
expect() { # name want-exit log
  local got=0; chk check "$tmp/$3.log" "$tmp/baseline.txt" >"$tmp/out" 2>&1 || got=$?
  [ "$got" = "$2" ] || { echo "FAIL $1: exit $got want $2"; cat "$tmp/out"; exit 1; }
  echo "ok $1"
}
expect "same" 0 base
# the same build with line numbers moved by unrelated edits
log moved "${BASE[0]/:10:/:40:}" "${BASE[1]/:20:/:55:}" "${BASE[2]}" "${BASE[3]}"
expect "line numbers moved" 0 moved
# each diagnostic printed twice (two architectures, summary)
log dup "${BASE[@]}" "${BASE[@]}"
expect "duplicated" 0 dup
# more of an existing warning
log higher "${BASE[@]}" "$W:30:5: warning: capture of 'x' with non-Sendable type 'X' in a '@Sendable' closure"
expect "higher" 1 higher
# new file
log newfile "${BASE[@]}" "/Users/x/work/NotchSixty/State/N.swift:1:1: warning: something concurrency"
expect "new file" 1 newfile
# non-concurrency warning
log nonconc "${BASE[@]}" "$W:99:1: warning: variable 'z' was never used; consider replacing with '_' or removing it"
expect "non-concurrency warning" 1 nonconc
# fileless warning
log bare "${BASE[@]}" "ld: warning: something about linking"
expect "fileless warning" 1 bare
# lower (a fix not yet written into the baseline)
log lower "${BASE[0]}" "${BASE[2]}" "${BASE[3]}"
expect "lower" 1 lower
# truncated log without a success line
printf '%s\n' "${BASE[@]}" > "$tmp/trunc.log"
expect "no BUILD SUCCEEDED" 2 trunc
# missing log
got=0; chk check "$tmp/none.log" "$tmp/baseline.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 2 ] || { echo "FAIL missing log: exit $got"; exit 1; }; echo "ok missing log"
# update after a fix, then the lower log passes
chk update "$tmp/lower.log" "$tmp/baseline2.txt"
got=0; chk check "$tmp/lower.log" "$tmp/baseline2.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 0 ] || { echo "FAIL lowered baseline"; exit 1; }; echo "ok lowered baseline passes"
# no-raise: lowering is fine, raising fails, label override passes
got=0; chk no-raise "$tmp/baseline.txt" "$tmp/baseline2.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 0 ] || { echo "FAIL no-raise lower"; exit 1; }; echo "ok no-raise lower"
got=0; chk no-raise "$tmp/baseline2.txt" "$tmp/baseline.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 1 ] || { echo "FAIL no-raise raise"; exit 1; }; echo "ok no-raise raise fails"
got=0; N60_BASELINE_RAISE_OK=1 chk no-raise "$tmp/baseline2.txt" "$tmp/baseline.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 0 ] || { echo "FAIL no-raise label"; exit 1; }; echo "ok no-raise label"
got=0; chk no-raise "$tmp/absent.txt" "$tmp/baseline.txt" >/dev/null 2>&1 || got=$?
[ "$got" = 0 ] || { echo "FAIL no-raise absent base"; exit 1; }; echo "ok no-raise absent base"
