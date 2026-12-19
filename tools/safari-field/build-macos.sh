#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ $# != 1 || -e "$1" ]]; then
  echo "Usage: $0 NEW_OUTPUT_DIRECTORY" >&2
  exit 2
fi
mkdir -p "$1"
out="$(cd "$1" && pwd)"
stage="$out/extension-input"
project="$out/generated"
app="$out/NotesCopilot Safari.app"
bundle="${NC_SAFARI_BUNDLE_ID:-local.notescopilot.safari}"
identity="${NC_SAFARI_SIGNING_IDENTITY:--}"
group="${NC_SAFARI_APP_GROUP:-LOCALONLY.com.notescopilot.safari}"
if [[ "$identity" != - && "$group" == LOCALONLY.* ]]; then
  echo "Set NC_SAFARI_APP_GROUP to an App Group authorized for the signing team." >&2
  exit 2
fi
mkdir -p "$stage"
cp tools/safari-field/extension/{manifest.json,worker.js} "$stage"
cat tools/safari-field/extension/safari-environment.js tools/chrome-field/extension/field.js > "$stage/field.js"
sips -s format png -z 128 128 assets/AppIcon.icns --out "$stage/icon-128.png" >/dev/null
python3 - "$stage/manifest.json" <<'PY'
import json
import sys
from pathlib import Path
path = Path(sys.argv[1])
manifest = json.loads(path.read_text())
manifest["icons"] = {"128": "icon-128.png"}
path.write_text(json.dumps(manifest, indent=2) + "\n")
PY
xcrun safari-web-extension-converter "$stage" --project-location "$project" \
  --app-name "NotesCopilot Safari" --bundle-identifier "$bundle" --swift --macos-only --copy-resources --no-open --no-prompt
extension="$project/NotesCopilot Safari/NotesCopilot Safari Extension"
cat src/BrowserFieldMessages.swift src/SafariFieldWire.swift tools/safari-field/native/SafariWebExtensionHandler.swift > "$extension/SafariWebExtensionHandler.swift"
plutil -insert NCSafariFieldAppGroup -string "$group" "$extension/Info.plist"

xcodebuild -project "$project/NotesCopilot Safari/NotesCopilot Safari.xcodeproj" \
  -target "NotesCopilot Safari Extension" -configuration Release -sdk macosx \
  SYMROOT="$out/products" OBJROOT="$out/objects" CODE_SIGNING_ALLOWED=NO \
  MACOSX_DEPLOYMENT_TARGET=14.0 ARCHS=arm64 build

mkdir -p "$out/tmp"
TMPDIR="$out/tmp" NC_CODESIGN_IDENTITY=- NC_BUILD_OUTPUT="$app" ./build.sh
plutil -replace CFBundleIdentifier -string "$bundle" "$app/Contents/Info.plist"
plutil -insert NCSafariFieldAppGroup -string "$group" "$app/Contents/Info.plist"
mkdir -p "$app/Contents/PlugIns"
appex="$app/Contents/PlugIns/NotesCopilot Safari Extension.appex"
cp -R "$out/products/Release/NotesCopilot Safari Extension.appex" "$appex"
python3 - "$out" "$group" <<'PY'
import plistlib
import sys
from pathlib import Path
root, group = Path(sys.argv[1]), sys.argv[2]
common = {"com.apple.security.application-groups": [group]}
(root / "app.entitlements").write_bytes(plistlib.dumps(common))
(root / "extension.entitlements").write_bytes(plistlib.dumps({
    **common, "com.apple.security.app-sandbox": True,
}))
PY
sign_args=()
if [[ "$identity" != - ]]; then sign_args=(--options runtime --timestamp); fi
codesign --force --sign "$identity" "${sign_args[@]}" --entitlements "$out/extension.entitlements" "$appex"
codesign --force --sign "$identity" "${sign_args[@]}" --entitlements "$out/app.entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
python3 scripts/check-model-free-app.py "$app"
echo "SAFARI BUILD OK: $app"
