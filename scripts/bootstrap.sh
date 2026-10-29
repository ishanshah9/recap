#!/bin/bash
# Generates App/Recap.xcodeproj from project.yml.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null; then
  echo "XcodeGen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

# The project goes in App/ so it doesn't sit in the same folder as Package.swift,
# which Xcode would otherwise also open as a package.
xcodegen generate --spec project.yml --project App
echo "Open App/Recap.xcodeproj"
