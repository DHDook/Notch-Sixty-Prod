#!/usr/bin/env bash
# Behaviour test for ci/nightly_skip.sh with a stub gh: skips only after a passing scheduled run on the same commit.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
[ "${STUB_FAIL:-}" = 1 ] && { echo "gh: HTTP 502" >&2; exit 1; }
filter=""; prev=""
for a in "$@"; do [ "$prev" = --jq ] && filter="$a"; prev="$a"; done
jq -r "$filter" <<<"$STUB_RUNS"
S
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_REPO=o/r RUN_ID=9 HEAD_SHA=abc GITHUB_OUTPUT="$tmp/out"
run() { # id sha conclusion
  printf '{"id":%s,"head_sha":"%s","conclusion":%s}' "$1" "$2" "$3"
}
runs() { local IFS=,; printf '{"workflow_runs":[%s]}' "$*"; }
THIS=$(run 9 abc null)
check() { # name expect attempt runs [fail]
  : > "$tmp/out"
  RUN_ATTEMPT=$3 STUB_RUNS=$4 STUB_FAIL=${5:-} "$here/nightly_skip.sh" >/dev/null 2>&1
  got=$(cat "$tmp/out")
  [ "$got" = "skip=$2" ] || { echo "FAIL $1: got '$got' want skip=$2"; exit 1; }
  echo "ok $1"
}
check "passed on this commit" true 1 "$(runs "$THIS" "$(run 8 abc '"success"')")"
check "passed on an older commit" false 1 "$(runs "$THIS" "$(run 8 def '"success"')")"
check "failed on this commit" false 1 "$(runs "$THIS" "$(run 8 abc '"failure"')")"
check "cancelled on this commit" false 1 "$(runs "$THIS" "$(run 8 abc '"cancelled"')")"
check "still running" false 1 "$(runs "$THIS" "$(run 8 abc null)")"
check "only the newest counts" false 1 "$(runs "$THIS" "$(run 8 abc '"failure"')" "$(run 7 abc '"success"')")"
check "no earlier run" false 1 "$(runs "$THIS")"
check "gh errors" false 1 "$(runs "$THIS")" 1
check "unreadable answer" false 1 "not json"
check "re-run by hand" false 2 "$(runs "$THIS" "$(run 8 abc '"success"')")"
HEAD_SHA= check "missing input" false 1 "$(runs "$THIS" "$(run 8 abc '"success"')")"
