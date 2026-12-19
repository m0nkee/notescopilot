#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
APP="$1"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.notescopilot.chrome-field-fixture "$APP/Contents/Info.plist"
plutil -remove NSServices "$APP/Contents/Info.plist"
cp -R resources/. "$APP/Contents/Resources/"
# Swift still parses the production entry point in inactive conditional blocks.
TEMP="$(mktemp -d "$(dirname "$APP")/chrome-desktop-fixture.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
awk '/^\/\/ MARK: - 入口/ { exit } { print }' src/main.swift > "$TEMP/AppDelegate.swift"
SOURCES=()
for source in src/*.swift; do
  if [ "$source" != src/main.swift ]; then SOURCES+=("$source"); fi
done
swiftc -parse-as-library -D NC_APP -D NC_APP_TEST -sdk "$(xcrun --show-sdk-path)" \
  -module-cache-path "${TMPDIR:-/private/tmp}/notescopilot-swift-module-cache" \
  -o "$APP/Contents/MacOS/NotesCopilot" "$TEMP/AppDelegate.swift" "${SOURCES[@]}" tests/chrome-field/DesktopFixture.swift
codesign --force --sign "${NC_CHROME_TEST_SIGN_IDENTITY:--}" "$APP"
