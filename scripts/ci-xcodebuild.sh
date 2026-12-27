#!/bin/bash
# Runs xcodebuild unsigned and prints only what matters: errors, warnings in
# Recap's own code, test results and measurements.
set -uo pipefail
cd "$(dirname "$0")/.."
xcodebuild -project Recap.xcodeproj -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO "$@" > build.log 2>&1
status=$?
{ grep -E '\.swift:[0-9]+:([0-9]+:)? error: ' build.log; grep -E '^(xcodebuild: )?error: ' build.log; } | sort -u | head -60
grep -E "^$PWD/(App|Sources|Tests)/.*warning: " build.log | sort -u | head -40
grep -E '^RESULT |^FRAME |Test Case .*(passed|failed|skipped)|Executed [0-9]+ test|crashed|Fatal error' build.log
[ $status -eq 0 ] || tail -25 build.log
echo "exit $status"
exit $status
