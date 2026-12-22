#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$1"
mkdir -p "$out/Fixture.app/Contents/"{MacOS,Resources}
out="$(cd "$out" && pwd)"
app="$out/Fixture.app"
cp Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.notescopilot.safari.writing-fixture "$app/Contents/Info.plist"
cp -R resources/. "$app/Contents/Resources/"
awk '/^\/\/ MARK: - 入口/ { exit } { print }' src/main.swift > "$out/AppDelegate.swift"
sources=()
for source in src/*.swift; do
  if [[ "$source" != src/main.swift ]]; then sources+=("$source"); fi
done
swiftc -parse-as-library -D NC_APP -D NC_APP_TEST -sdk "$(xcrun --show-sdk-path)" \
  -module-cache-path "$out/modules" -o "$app/Contents/MacOS/NotesCopilot" \
  "$out/AppDelegate.swift" "${sources[@]}" tests/safari-field/WebKitFixture.swift tests/safari-field/WritingFixture.swift
# Unix socket paths need to fit in sockaddr_un. A short symlink points to the evidence directory.
short="$(mktemp -d /private/tmp/ncsafari.XXXXXX)"
trap 'unlink "$short/d"; rmdir "$short"' EXIT
ln -s "$out" "$short/d"
"$app/Contents/MacOS/NotesCopilot" "$short/d" --wire
echo "SAFARI WIRE OK: $out/wire-report.json"
