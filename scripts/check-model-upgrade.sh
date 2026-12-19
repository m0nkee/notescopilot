#!/bin/bash
# Exercise both published updater builds with signed background-only fixtures and real legacy weights.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" != 2 ] || [ ! -f "$1/manifest.json" ] || [ ! -f "$2/manifest.json" ]; then
  echo "Usage: $0 verified-v2.16.2-ProofreadModel-folder verified-v2.16.3-ProofreadModel-folder" >&2
  exit 2
fi
MODEL_2="$(cd "$1" && pwd -P)"
MODEL_3="$(cd "$2" && pwd -P)"
NEW_VERSION="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
NEW_BUILD="$(plutil -extract CFBundleVersion raw Info.plist)"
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
test "$(git rev-parse 'v2.16.2^{commit}')" = "$OLD_2"
test "$(git rev-parse 'v2.16.3^{commit}')" = "$OLD_3"
for version in 2.16.2 2.16.3; do
  revision="$OLD_2"
  if [ "$version" = 2.16.3 ]; then revision="$OLD_3"; fi
  sources="$OUT/src-$version"
  mkdir "$sources"
  for source in AppUpdater UpdateInstaller Localization; do
    git show "$revision:src/$source.swift" > "$sources/$source.swift"
  done
  echo "Fixture v$version uses release commit $revision"
  shasum -a 256 "$sources/"*.swift
  xcrun swiftc -O -target arm64-apple-macos13 -o "$OUT/$version" tests/model-upgrade-tests/main.swift "$sources/"*.swift
done
xcrun swiftc -O -target arm64-apple-macos13 -D NC_NEW_MODEL_FIXTURE -o "$OUT/new" tests/model-upgrade-tests/main.swift \
  src/{AppUpdater,UpdateInstaller,Localization,ProofreadModelStore,ProofreadModelSources,ProofreadModelTransfer}.swift

make_app() {
  local app="$1" version="$2" build="$3" scenario="$4" identifier="$5" model="$6" exe="$OUT/$2"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  if [ "$version" = "$NEW_VERSION" ]; then
    exe="$OUT/new"
    cp resources/proofread-model-index.json "$app/Contents/Resources/"
  else
    ditto "$model" "$app/Contents/Resources/ProofreadModel"
  fi
  cp "$exe" "$app/Contents/MacOS/ModelUpgradeFixture"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleExecutable</key><string>ModelUpgradeFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>LSBackgroundOnly</key><true/>
<key>NCFixturePath</key><string>$scenario</string>
<key>NCFixtureExpectedVersion</key><string>$NEW_VERSION</string>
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
  local version="$1" build="$2" model="$3" mode="$4" scenario="$OUT/test-$1-$4" marker=started
  local id="local.notescopilot.model-upgrade-fixture.$(uuidgen | tr '[:upper:]' '[:lower:]')"
  local installed="$scenario/NotesCopilot.app" staged="$scenario/staged/NotesCopilot.app"
  mkdir -p "$scenario/profile"
  make_app "$installed" "$version" "$build" "$scenario" "$id" "$model"
  make_app "$staged" "$NEW_VERSION" "$NEW_BUILD" "$scenario" "$id" ""
  local executable=Contents/MacOS/ModelUpgradeFixture old_hash new_hash
  old_hash="$(shasum -a 256 "$installed/$executable" | awk '{print $1}')"
  new_hash="$(shasum -a 256 "$staged/$executable" | awk '{print $1}')"
  if [ "$mode" = rollback ]; then
    mkdir "$scenario/unsafe"
    ln -s "$scenario/unsafe" "$scenario/Models"
    marker=rolled-back
  fi
  # Sandbox-restricted callers of NSWorkspace cannot pass launch arguments.
  # Keep the fixture data in its sealed scenario path and exercise the ordinary
  # nonactivating LaunchServices path with a temporary profile for the parent.
  HOME="$scenario/profile" CFFIXED_USER_HOME="$scenario/profile" \
    "$installed/$executable" --fixture-upgrade "$staged" </dev/null
  wait_for "$scenario/$marker"
  local transaction pid
  transaction="$(cat "$scenario/transaction")"
  case "$transaction" in "$scenario"/.notescopilot-update-*) ;; *) return 1 ;; esac
  for ((attempt = 0; attempt < 300; attempt++)); do
    if [ ! -e "$transaction" ]; then break; fi
    sleep 0.1
  done
  test ! -e "$transaction"
  pid="$(cat "$scenario/$marker")"
  kill -0 "$pid"
  codesign --verify --deep --strict "$installed"
  if [ "$mode" = rollback ]; then
    test -s "$scenario/preserve-failed"
    test ! -e "$scenario/verified"
    test ! -e "$scenario/started"
    test -L "$scenario/Models"
    test -z "$(ls -A "$scenario/unsafe")"
    diff -qr "$model" "$installed/Contents/Resources/ProofreadModel"
    test "$(shasum -a 256 "$installed/$executable" | awk '{print $1}')" = "$old_hash"
    test "$(plutil -extract CFBundleShortVersionString raw "$installed/Contents/Info.plist")" = "$version"
    echo "PASS  $version rolled back, original signed resources preserved when storage was unsafe"
  else
    test -s "$scenario/verified"
    test ! -e "$scenario/rolled-back"
    test ! -e "$installed/Contents/Resources/ProofreadModel"
    test "$(shasum -a 256 "$installed/$executable" | awk '{print $1}')" = "$new_hash"
    test "$(plutil -extract CFBundleShortVersionString raw "$installed/Contents/Info.plist")" = "$NEW_VERSION"
    local elapsed model_path
    IFS=' ' read -r elapsed model_path < <(cat "$scenario/verified"; printf '\n')
    case "$model_path" in "$scenario/Models/"*) ;; *) return 1 ;; esac
    diff -qr "$model" "$model_path"
    echo "PASS  $version updater discarded its transaction after preserving the sole model copy in $elapsed"
  fi
  touch "$scenario/stop"
}

upgrade 2.16.2 29 "$MODEL_2" migrate
upgrade 2.16.3 30 "$MODEL_3" migrate
upgrade 2.16.2 29 "$MODEL_2" rollback
upgrade 2.16.3 30 "$MODEL_3" rollback
