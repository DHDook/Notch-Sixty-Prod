#!/usr/bin/env bash
# Behaviour test for ci/retry_no_runner.sh with a stub gh: retries only no-runner cancels.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
if [ "$1" = run ] && [ "$2" = rerun ]; then echo rerun >> "$STUB_LOG"; exit 0; fi
if [ "$1" = api ]; then
  filter=""; prev=""
  for a in "$@"; do [ "$prev" = --jq ] && filter="$a"; prev="$a"; done
  case "$2$3" in
    *"/jobs"*) jq -r "$filter" <<<"$STUB_JOBS";;
    *) jq -r "$filter" <<<"$STUB_PR";;
  esac
fi
S
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_REPO=o/r RUN_ID=1 RUN_HEAD_SHA=abc PR_NUMBER=7 STUB_LOG="$tmp/log"
NORUNNER='{"jobs":[{"conclusion":"cancelled","runner_name":"","steps":[]},{"conclusion":"success","runner_name":"r","steps":[{}]}]}'
SUPERSEDED='{"jobs":[{"conclusion":"cancelled","runner_name":"r1","steps":[{}]}]}'
OPEN='{"state":"open","head":{"sha":"abc"}}'
check() { # name expect attempt jobs pr
  : > "$tmp/log"
  RUN_ATTEMPT=$3 STUB_JOBS=$4 STUB_PR=$5 "$here/retry_no_runner.sh" >/dev/null
  got=$(wc -l < "$tmp/log" | tr -d ' ')
  [ "$got" = "$2" ] || { echo "FAIL $1: reruns=$got want $2"; exit 1; }
  echo "ok $1"
}
check "no-runner cancel is retried" 1 1 "$NORUNNER" "$OPEN"
check "supersede cancel is not retried" 0 1 "$SUPERSEDED" "$OPEN"
check "attempt limit" 0 3 "$NORUNNER" "$OPEN"
check "new head pushed" 0 1 "$NORUNNER" '{"state":"open","head":{"sha":"def"}}'
check "closed PR" 0 1 "$NORUNNER" '{"state":"closed","head":{"sha":"abc"}}'
