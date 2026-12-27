#!/usr/bin/env bash
# Behaviour test for ci/select_xcode.sh with a stand-in xcodebuild (E40 S5).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/apps/Xcode_27.3.app/Contents/Developer"
printf '#!/bin/sh\nprintf "Xcode %%s\\nBuild version %%s\\n" "$FAKE_VERSION" "$FAKE_BUILD"\n' > "$tmp/bin/xcodebuild"
chmod +x "$tmp/bin/xcodebuild"
printf '# comment\n27.3 27C47\n' > "$tmp/version"
run() { # want-exit name version build github-env
  local got=0
  PATH="$tmp/bin:$PATH" FAKE_VERSION="$3" FAKE_BUILD="$4" GITHUB_ENV="$5" \
    N60_XCODE_VERSION_FILE="$tmp/version" N60_XCODE_APPS_DIR="$tmp/apps" "$here/select_xcode.sh" >"$tmp/out" 2>&1 || got=$?
  [ "$got" = "$1" ] || { echo "FAIL $2: exit $got want $1"; cat "$tmp/out"; exit 1; }
  echo "ok $2"
}
run 0 "local match" 27.3 27C47 ""
run 1 "local other version" 27.1 27A9275 ""
run 1 "local other build of the same version" 27.3 27C1 ""
run 0 "runner selects" 27.3 27C47 "$tmp/env"
grep -qx "DEVELOPER_DIR=$tmp/apps/Xcode_27.3.app/Contents/Developer" "$tmp/env" || { echo "FAIL DEVELOPER_DIR not exported"; exit 1; }
rm -rf "$tmp/apps/Xcode_27.3.app"
run 1 "runner lacks the version" 27.3 27C47 "$tmp/env"
