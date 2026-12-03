#!/usr/bin/env bash
# E1 speed-mode trial (owner, 3 Dec 2026). Prints "on" while the trial runs, else "off".
# The end time has one home: N60_SPEED_MODE_UNTIL in .github/workflows/pr.yml. /next,
# slice-builder and the overnight scheduled task ask this script; nothing else holds the time.
set -uo pipefail
cd "$(dirname "$0")/.."
until=$(sed -nE "s/^  N60_SPEED_MODE_UNTIL: '([^']+)'.*/\1/p" .github/workflows/pr.yml)
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if [ -n "$until" ] && [[ "$now" < "$until" ]]; then echo "on (until $until UTC)"; else echo off; fi
