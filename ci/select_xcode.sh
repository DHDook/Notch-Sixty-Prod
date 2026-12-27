#!/usr/bin/env bash
# E40 S5: use the Xcode version recorded in ci/xcode_version.
# In GitHub Actions it selects /Applications/Xcode_<version>.app for the following steps (through DEVELOPER_DIR).
# Elsewhere it only checks the Xcode that xcodebuild already uses; it never changes or installs anything.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
read -r version build < <(grep -v '^#' "${N60_XCODE_VERSION_FILE:-$here/xcode_version}" | grep -m1 .)
if [ -n "${GITHUB_ENV:-}" ]; then
  dir="${N60_XCODE_APPS_DIR:-/Applications}/Xcode_$version.app/Contents/Developer"
  if [ ! -d "$dir" ]; then
    echo "error: Xcode $version is not on this runner ($dir is missing). Update ci/xcode_version." >&2
    exit 1
  fi
  export DEVELOPER_DIR="$dir"
  echo "DEVELOPER_DIR=$dir" >> "$GITHUB_ENV"
fi
found=$(xcodebuild -version)
if [ "$found" != "Xcode $version
Build version $build" ]; then
  echo "error: expected Xcode $version ($build), found:" >&2
  echo "$found" >&2
  exit 1
fi
echo "Xcode $version ($build)"
