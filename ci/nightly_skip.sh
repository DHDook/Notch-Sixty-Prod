#!/usr/bin/env bash
# Says whether the scheduled macOS full run can be skipped (owner, 28 Dec 2026): only when the last scheduled run passed
# on this same commit. Anything else runs: a failed, cancelled, unfinished or missing last run, a re-run by hand, or an
# error in this check. Prints skip=true or skip=false to $GITHUB_OUTPUT (or stdout). Used by nightly-gate in
# macos-full.yml. Env: RUN_ID, RUN_ATTEMPT, HEAD_SHA; GH_TOKEN and GH_REPO for gh.
set -uo pipefail

finish() { # skip reason
  echo "$2"
  echo "skip=$1" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  exit 0
}

[ -n "${GH_REPO:-}" ] && [ -n "${RUN_ID:-}" ] && [ -n "${HEAD_SHA:-}" ] || finish false "Missing input; running."
[ "${RUN_ATTEMPT:-1}" -le 1 ] || finish false "This is a re-run; running."

# The newest scheduled run on main other than this one.
last=$(gh api "repos/$GH_REPO/actions/workflows/macos-full.yml/runs?event=schedule&branch=main&per_page=10" \
  --jq "[.workflow_runs[] | select(.id != $RUN_ID)][0] // empty | [.head_sha, (.conclusion // \"unfinished\")] | @tsv") \
  || finish false "Could not read the last scheduled run; running."
[ -n "$last" ] || finish false "No earlier scheduled run; running."

read -r sha conclusion <<<"$last"
[ "$conclusion" = success ] || finish false "The last scheduled run ended $conclusion; running."
[ "$sha" = "$HEAD_SHA" ] || finish false "main moved from $sha to $HEAD_SHA; running."
finish true "The last scheduled run passed on $HEAD_SHA; skipping."
