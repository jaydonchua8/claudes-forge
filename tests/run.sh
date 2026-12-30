#!/bin/sh
# Builds and runs the ClaudeWatch checks. Quit the app first: both use port 47615.
set -e
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -swift-version 5 -o "$OUT/check" tests/main.swift Sources/ClaudeWatch.swift
"$OUT/check" "$@"
swiftc -swift-version 5 -o "$OUT/voice" tests/voice/main.swift Sources/Voice.swift
"$OUT/voice"
swiftc -swift-version 5 -o "$OUT/office" tests/office/main.swift Sources/Office.swift Sources/Ideas.swift
"$OUT/office"
