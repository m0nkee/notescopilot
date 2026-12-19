#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
model="$(cd "$1" && pwd)"
out="$2"
mkdir -p "$out/Fixture.app/Contents/"{MacOS,Resources}
out="$(cd "$out" && pwd)"
app="$out/Fixture.app"
cp Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.notescopilot.safari.writing-fixture "$app/Contents/Info.plist"
cp resources/proofread-model-index.json "$app/Contents/Resources/"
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
set +e
NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE="$out/wire-model.trace" \
  "$app/Contents/MacOS/NotesCopilot" "$model" "$short/d" --wire fixture
wire_status=$?
NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE="$out/webkit-model.trace" \
  "$app/Contents/MacOS/NotesCopilot" "$model" "$short/d" tests/safari-field/fixture.html \
  tests/safari-field/fixture-driver.js tools/safari-field/extension/safari-environment.js tools/chrome-field/extension/field.js
webkit_status=$?
mkdir -p "$out/fixed"
ln -s "$out/fixed" "$short/f"
"$app/Contents/MacOS/NotesCopilot" "$model" "$short/f" tests/safari-field/fixture.html \
  tests/safari-field/fixed-model.js tests/safari-field/fixture-driver.js \
  tools/safari-field/extension/safari-environment.js tools/chrome-field/extension/field.js
fixed_status=$?
unlink "$short/f"
echo "Native wire exit: $wire_status, WebKit model exit: $webkit_status, WebKit fixed exit: $fixed_status"
if [[ "$wire_status" != 0 || "$webkit_status" != 0 || "$fixed_status" != 0 ]]; then exit 1; fi
