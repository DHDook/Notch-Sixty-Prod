#!/usr/bin/env bash
# Re-run a completed PR check run when one of its jobs was cancelled without ever getting a runner
# (conclusion cancelled, empty runner_name, no steps). Used by the retry-no-runner job in pr.yml.
# Env: RUN_ID, RUN_ATTEMPT, RUN_HEAD_SHA, PR_NUMBER (optional); GH_TOKEN and GH_REPO for gh.
set -euo pipefail
MAX_ATTEMPTS=3
: "${RUN_ID:?}" "${RUN_ATTEMPT:?}" "${RUN_HEAD_SHA:?}"

if [ "$RUN_ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
  echo "Run $RUN_ID is on attempt $RUN_ATTEMPT (limit $MAX_ATTEMPTS); not retrying."; exit 0
fi

n=$(gh api --paginate "repos/$GH_REPO/actions/runs/$RUN_ID/attempts/$RUN_ATTEMPT/jobs?per_page=100" \
  --jq '[.jobs[] | select(.conclusion == "cancelled" and ((.runner_name // "") == "") and ((.steps // []) | length) == 0)] | length' \
  | paste -sd+ - | bc)
if [ "${n:-0}" -eq 0 ]; then
  echo "No job was cancelled without a runner; nothing to retry."; exit 0
fi
echo "$n job(s) were cancelled with no runner."

# Superseded by a newer push, or PR closed: leave it.
if [ -n "${PR_NUMBER:-}" ]; then
  read -r state head < <(gh api "repos/$GH_REPO/pulls/$PR_NUMBER" --jq '[.state, .head.sha] | @tsv')
  if [ "$state" != "open" ] || [ "$head" != "$RUN_HEAD_SHA" ]; then
    echo "PR $PR_NUMBER is $state at $head, run was for $RUN_HEAD_SHA; not retrying."; exit 0
  fi
fi

echo "Re-running failed and cancelled jobs of run $RUN_ID (attempt $RUN_ATTEMPT of $MAX_ATTEMPTS)."
gh run rerun "$RUN_ID" --failed
