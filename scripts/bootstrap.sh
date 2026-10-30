#!/bin/bash
# Generates Recap.xcodeproj from project.yml.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null; then
  echo "XcodeGen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

# Remove the project from older versions of this script, which was generated
# in App/ and couldn't find its packages.
rm -rf App/Recap.xcodeproj

xcodegen generate --spec project.yml
echo "Done. Now run: open Recap.xcodeproj"
