#!/bin/bash
# Exercise both published updater builds with signed background-only fixtures and real legacy weights.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" != 1 ] || [ ! -f "$1/manifest.json" ]; then
  echo "Usage: $0 verified-v2.16.3-ProofreadModel-folder" >&2
  exit 2
fi
MODEL="$(cd "$1" && pwd -P)"
IDENTITY="${NC_CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Developer ID Application:|"Apple Development:/ && !found { print $2; found=1 }')}"
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = '-' ]; then
  echo "An Apple-issued signing identity is required for the background updater fixture." >&2
  exit 2
fi
OUT="$(mktemp -d "${TMPDIR:-/private/tmp}/notescopilot-model-upgrade.XXXXXX")"
OUT="$(cd "$OUT" && pwd -P)"
cleanup() {
  for scenario in "$OUT"/test-*; do
    [ -d "$scenario" ] || continue
    touch "$scenario/stop"
    for marker in "$scenario/started" "$scenario/rolled-back"; do
      [ -s "$marker" ] || continue
      for ((attempt = 0; attempt < 30; attempt++)); do
        if ! kill -0 "$(cat "$marker")" 2>/dev/null; then break; fi
        sleep 0.1
      done
    done
  done
  rm -rf "$OUT"
}
trap cleanup EXIT
OLD_2=9d7fd519e0b9a9e7beeb55a988d098771d2f61ee
OLD_3=02c0799184cd197e3eeac56a72b92b407299c258
mkdir "$OUT/old-src"
for source in AppUpdater UpdateInstaller Localization; do
  git show "$OLD_3:src/$source.swift" > "$OUT/old-src/$source.swift"
  git show "$OLD_2:src/$source.swift" | cmp - "$OUT/old-src/$source.swift" >/dev/null || [ "$source" = Localization ]
done
xcrun swiftc -O -target arm64-apple-macos13 -o "$OUT/old" tests/model-upgrade-tests/main.swift "$OUT/old-src/"*.swift
xcrun swiftc -O -target arm64-apple-macos13 -D NC_NEW_MODEL_FIXTURE -o "$OUT/new" tests/model-upgrade-tests/main.swift \
  src/{AppUpdater,UpdateInstaller,Localization,ProofreadModelStore,ProofreadModelSources,ProofreadModelTransfer}.swift

make_app() {
  local app="$1" version="$2" scenario="$3" identifier="$4" exe="$OUT/old"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  if [ "$version" = 2.16.4 ]; then
    exe="$OUT/new"
    cp resources/proofread-model-index.json "$app/Contents/Resources/"
  else
    ditto "$MODEL" "$app/Contents/Resources/ProofreadModel"
  fi
  cp "$exe" "$app/Contents/MacOS/ModelUpgradeFixture"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleExecutable</key><string>ModelUpgradeFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSBackgroundOnly</key><true/>
<key>NCFixturePath</key><string>$scenario</string>
</dict></plist>
PLIST
  codesign --force --sign "$IDENTITY" "$app"
  codesign --verify --deep --strict "$app"
}

wait_for() {
  for ((attempt = 0; attempt < 300; attempt++)); do
    if [ -e "$1" ]; then return; fi
    sleep 0.1
  done
  echo "Timed out awaiting $1" >&2
  exit 1
}

upgrade() {
  local version="$1" mode="$2" scenario="$OUT/test-$1-$2" marker=started
  local id="local.notescopilot.model-upgrade-fixture.$(uuidgen | tr '[:upper:]' '[:lower:]')"
  local installed="$scenario/NotesCopilot.app" staged="$scenario/staged/NotesCopilot.app"
  mkdir -p "$scenario"
  make_app "$installed" "$version" "$scenario" "$id"
  make_app "$staged" 2.16.4 "$scenario" "$id"
  if [ "$mode" = rollback ]; then
    mkdir "$scenario/unsafe"
    ln -s "$scenario/unsafe" "$scenario/Models"
    marker=rolled-back
  fi
  "$installed/Contents/MacOS/ModelUpgradeFixture" --fixture-upgrade "$staged"
  wait_for "$scenario/$marker"
  local transaction="$(cat "$scenario/transaction")"
  for ((attempt = 0; attempt < 300; attempt++)); do
    if [ ! -e "$transaction" ]; then break; fi
    sleep 0.1
  done
  test ! -e "$transaction"
  if [ "$mode" = rollback ]; then
    test -s "$scenario/preserve-failed"
    test -f "$installed/Contents/Resources/ProofreadModel/manifest.json"
    test "$(plutil -extract CFBundleShortVersionString raw "$installed/Contents/Info.plist")" = "$version"
    echo "PASS  $version rolled back, original signed resources preserved when storage was unsafe"
  else
    test -s "$scenario/verified"
    test ! -e "$installed/Contents/Resources/ProofreadModel"
    test "$(plutil -extract CFBundleShortVersionString raw "$installed/Contents/Info.plist")" = 2.16.4
    local elapsed model_path
    IFS=' ' read -r elapsed model_path < <(cat "$scenario/verified"; printf '\n')
    cmp "$MODEL/manifest.json" "$model_path/manifest.json"
    echo "PASS  $version updater discarded its transaction after preserving the sole model copy in $elapsed"
  fi
  codesign --verify --deep --strict "$installed"
  touch "$scenario/stop"
}

upgrade 2.16.2 migrate
upgrade 2.16.3 migrate
upgrade 2.16.3 rollback
