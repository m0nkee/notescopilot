#!/bin/bash
# Build and verify the connection in fresh, background-only macOS and Chrome profiles.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" -ne 3 ]; then
  echo "Usage: $0 CHROME_BINARY INSTALLED_MODEL_DIR NEW_EVIDENCE_DIR" >&2
  exit 2
fi
CHROME="$1"
MODEL="$2"
OUT="$3"
mkdir "$OUT"
OUT="$(cd "$OUT" && pwd -P)"
mkdir "$OUT/standard"
APP="$OUT/standard/NotesCopilot.app"
NC_CHROME_FIELD_DEVELOPMENT=0 NC_CODESIGN_IDENTITY=- NC_BUILD_OUTPUT="$APP" ./build.sh 2>&1 | tee "$OUT/build.log"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tee "$OUT/codesign.log"
python3 scripts/package-chrome-field.py "$OUT/extension.zip" | tee "$OUT/zip-files.sha256"
python3 scripts/package-chrome-field.py --verify "$OUT/extension.zip" >/dev/null
swiftc -parse-as-library -o "$OUT/settings-fixture" \
  src/ChromeFieldRegistration.swift src/ChromeFieldSettingsView.swift src/Localization.swift \
  tests/chrome-field/ReleaseSettingsFixture.swift
node tests/chrome-field/release.mjs "$CHROME" "$MODEL" "$OUT" 2>&1 | tee "$OUT/checks.jsonl"
