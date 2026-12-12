#!/bin/bash
set -euo pipefail

src="$(cd "$(dirname "$0")" && pwd)"
out="${1:-"$src/build.noindex"}"
app="$out/Сканер HP M1132.app"
mkdir -p "$app/Contents/MacOS" "$out/module-cache"
cp "$src/Info.plist" "$app/Contents/Info.plist"
xcrun swiftc -O -swift-version 6 -target arm64-apple-macos14.0 -parse-as-library \
    -module-cache-path "$out/module-cache" \
    "$src/App.swift" "$src/ScanClient.swift" -o "$app/Contents/MacOS/M1132Scan"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
