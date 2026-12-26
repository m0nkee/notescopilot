#!/bin/bash
# Integration check for the signed updater. All apps, images and state are temporary.
set -euo pipefail
cd "$(dirname "$0")/.."

for file in src/AppUpdater.swift src/UpdateInstaller.swift src/Localization.swift; do
  test -f "$file"
done
IDENTITY="${NC_CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Developer ID Application:|"Apple Development:/ && !found { print $2; found=1 }')}"
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
  echo "Set NC_CODESIGN_IDENTITY to an Apple-issued code signing identity." >&2
  exit 2
fi

OUT="$(mktemp -d "${TMPDIR:-/private/tmp}/notescopilot-update.XXXXXX")"
# Resolve macOS's /var and /tmp aliases so same-path assertions use canonical paths.
OUT="$(cd "$OUT" && pwd -P)"
mkdir -p "$OUT/positive" "$OUT/recovery" "$OUT/unsupported" "$OUT/packages" "$OUT/src"
mkdir -p "$OUT/receipt-failure"
APPLICATIONS_FIXTURE=""
cleanup() {
  touch "$OUT/positive/stop" "$OUT/recovery/stop" "$OUT/receipt-failure/stop"
  if [ -n "$APPLICATIONS_FIXTURE" ]; then touch "$OUT/installed/stop"; fi
  # Let the test-owned background processes observe their stop files before
  # deleting their app bundles. No other process is signaled.
  local marker pid attempt
  for marker in "$OUT"/{positive,recovery,receipt-failure,installed}/started; do
    [ -s "$marker" ] || continue
    pid="$(awk '{ print $3 }' "$marker")"
    for ((attempt = 0; attempt < 20; attempt++)); do
      if ! kill -0 "$pid" 2>/dev/null; then break; fi
      sleep 0.1
    done
  done
  if [ -n "$APPLICATIONS_FIXTURE" ]; then rm -rf -- "$APPLICATIONS_FIXTURE"; fi
  rm -rf -- "$OUT"
}
trap cleanup EXIT

cp src/AppUpdater.swift src/UpdateInstaller.swift src/Localization.swift "$OUT/src/"
cp tests/update-install-tests/main.swift "$OUT/src/"
SDK="$(xcrun --show-sdk-path)"
swiftc -O -sdk "$SDK" -target arm64-apple-macos13 \
  -o "$OUT/old-executable" "$OUT/src/"*.swift
swiftc -O -sdk "$SDK" -target arm64-apple-macos13 -D NC_UPDATE_FIXTURE_NEW \
  -o "$OUT/new-executable" "$OUT/src/"*.swift

NAMESPACE="local.notescopilot.update-fixture.$(uuidgen | tr '[:upper:]' '[:lower:]')"
make_app() {
  local app="$1" version="$2" identifier="$3" minimum_os="${4:-13.0}" markers="${5:-}"
  local executable="$OUT/old-executable"
  if [ "$version" = 2.13.1 ]; then executable="$OUT/new-executable"; fi
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$executable" "$app/Contents/MacOS/UpdateFixture"
  printf '%s\n' "$version" > "$app/Contents/Resources/release.txt"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$identifier</string>
  <key>CFBundleName</key><string>NotesCopilotUpdateFixture</string>
  <key>CFBundleExecutable</key><string>UpdateFixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>${version##*.}</string>
  <key>LSBackgroundOnly</key><true/>
  <key>LSMinimumSystemVersion</key><string>$minimum_os</string>
</dict>
</plist>
PLIST
  if [ -n "$markers" ]; then
    /usr/bin/plutil -insert NCUpdateFixtureDirectory -string "$markers" "$app/Contents/Info.plist"
  fi
  /usr/bin/codesign --force --sign "$IDENTITY" "$app"
  /usr/bin/codesign --verify --deep --strict "$app"
}

make_dmg() {
  local app="$1" dmg="$2" stage
  stage="$(mktemp -d "$OUT/packages/image.XXXXXX")"
  /usr/bin/ditto "$app" "$stage/NotesCopilot.app"
  /usr/bin/hdiutil create -quiet -volname "NotesCopilot Update Fixture" -srcfolder "$stage" \
    -fs HFS+ -format UDZO "$dmg"
}

hash_dmg() { /usr/bin/shasum -a 256 "$1" | awk '{ print $1 }'; }
version_of() { /usr/bin/plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }
verify_version() {
  local app="$1" version="$2"
  test "$(version_of "$app")" = "$version"
  test "$(cat "$app/Contents/Resources/release.txt")" = "$version"
  /usr/bin/codesign --verify --deep --strict "$app"
}
bundle_hash() { /usr/bin/shasum -a 256 "$1/Contents/MacOS/UpdateFixture" | awk '{ print $1 }'; }

POSITIVE="$OUT/positive/NotesCopilot.app"
RECOVERY="$OUT/recovery/NotesCopilot.app"
NEW="$OUT/packages/NotesCopilot.app"
ROLLBACK_NEW="$OUT/packages/rollback/NotesCopilot.app"
make_app "$POSITIVE" 2.13.0 "$NAMESPACE.positive"
make_app "$NEW" 2.13.1 "$NAMESPACE.positive"
make_app "$RECOVERY" 2.13.0 "$NAMESPACE.recovery"
make_app "$ROLLBACK_NEW" 2.13.1 "$NAMESPACE.recovery"
OLD_EXECUTABLE_HASH="$(bundle_hash "$RECOVERY")"
make_dmg "$NEW" "$OUT/packages/success.dmg"
make_dmg "$ROLLBACK_NEW" "$OUT/packages/rollback.dmg"

expect_refused() {
  local label="$1" dmg="$2" checksum="$3" version="$4" app="${5:-$POSITIVE}" markers
  markers="$(dirname "$app")"
  if "$app/Contents/MacOS/UpdateFixture" --fixture-update "$dmg" "$checksum" "$version" > "$OUT/refusal.log" 2>&1; then
    echo "FAIL  Accepted $label" >&2
    exit 1
  fi
  grep -q '^Update refused:' "$OUT/refusal.log"
  test ! -e "$markers/exiting"
  test ! -e "$markers/started"
  verify_version "$app" 2.13.0
  echo "PASS  $label keeps the original signed app in place"
}

SUCCESS="$OUT/packages/success.dmg"
SUCCESS_HASH="$(hash_dmg "$SUCCESS")"
/usr/bin/ditto "$POSITIVE" "$OUT/unsupported/NotesCopilot.app"
chmod 0770 "$OUT/unsupported"
expect_refused "group-writable custom installation folder" "$SUCCESS" "$SUCCESS_HASH" 2.13.1 "$OUT/unsupported/NotesCopilot.app"
grep -Fxq 'Update refused: unsupported location' "$OUT/refusal.log"
expect_refused "mismatched version" "$SUCCESS" "$SUCCESS_HASH" 2.13.2
expect_refused "mismatched image checksum" "$SUCCESS" "$(printf '%064d' 0)" 2.13.1
expect_refused "different bundle identifier" "$OUT/packages/rollback.dmg" "$(hash_dmg "$OUT/packages/rollback.dmg")" 2.13.1
make_app "$OUT/packages/future/NotesCopilot.app" 2.13.1 "$NAMESPACE.positive" 99.0
make_dmg "$OUT/packages/future/NotesCopilot.app" "$OUT/packages/future.dmg"
expect_refused "unsupported minimum macOS version" "$OUT/packages/future.dmg" "$(hash_dmg "$OUT/packages/future.dmg")" 2.13.1

/usr/bin/ditto "$NEW" "$OUT/packages/unsigned.app"
/usr/bin/codesign --force --sign - "$OUT/packages/unsigned.app"
make_dmg "$OUT/packages/unsigned.app" "$OUT/packages/unsigned.dmg"
expect_refused "ad-hoc signature" "$OUT/packages/unsigned.dmg" "$(hash_dmg "$OUT/packages/unsigned.dmg")" 2.13.1
/usr/bin/ditto "$NEW" "$OUT/packages/tampered.app"
printf '%s\n' 'modified after signing' > "$OUT/packages/tampered.app/Contents/Resources/release.txt"
make_dmg "$OUT/packages/tampered.app" "$OUT/packages/tampered.dmg"
expect_refused "tampered sealed resource" "$OUT/packages/tampered.dmg" "$(hash_dmg "$OUT/packages/tampered.dmg")" 2.13.1

wait_for() {
  local marker="$1" attempt
  for ((attempt = 0; attempt < 300; attempt++)); do
    if [ -s "$marker" ]; then return 0; fi
    sleep 0.1
  done
  echo "FAIL  Timed out waiting for $marker" >&2
  find "$OUT" -maxdepth 5 -name '*.log' -type f -print -exec tail -30 {} \; >&2
  return 1
}

check_restart() {
  local app="$1" dmg="$2" wanted_version="$3" markers="${4:-}" old_pid new_pid install_dir transaction_dir attempt
  install_dir="$(dirname "$app")"
  markers="${markers:-$install_dir}"
  mkdir -p "$markers/profile"
  # NSWorkspace drops launch arguments when the caller is sandboxed. The
  # background fixture uses only its scratch directory and a temporary profile.
  HOME="$markers/profile" CFFIXED_USER_HOME="$markers/profile" \
    "$app/Contents/MacOS/UpdateFixture" --fixture-update "$dmg" "$(hash_dmg "$dmg")" 2.13.1 </dev/null &
  old_pid=$!
  wait "$old_pid"
  grep -Fx "exiting 2.13.0 $old_pid $app" "$markers/exiting"
  transaction_dir="$(cat "$markers/transaction-directory")"
  case "$transaction_dir" in
    "$install_dir"/.notescopilot-update-*) ;;
    *) echo "FAIL  Found an unexpected staging location" >&2; return 1 ;;
  esac
  if kill -0 "$old_pid" 2>/dev/null; then
    echo "FAIL  Old process remained alive" >&2
    exit 1
  fi
  wait_for "$markers/started"
  new_pid="$(awk '{ print $3 }' "$markers/started")"
  test "$new_pid" != "$old_pid"
  grep -Fx "started $wanted_version $new_pid $app" "$markers/started"
  kill -0 "$new_pid"
  for ((attempt = 0; attempt < 300; attempt++)); do
    if [ ! -e "$transaction_dir" ]; then break; fi
    sleep 0.1
  done
  if [ -e "$transaction_dir" ]; then
    echo "FAIL  The signed update helper did not finish its transaction" >&2
    return 1
  fi
  kill -0 "$new_pid"
  verify_version "$app" "$wanted_version"
}

check_restart "$POSITIVE" "$SUCCESS" 2.13.1
test "$(bundle_hash "$POSITIVE")" = "$(bundle_hash "$NEW")"
echo "PASS  Old process exited and the signed update started at the original path"
touch "$OUT/positive/stop"

touch "$OUT/recovery/withhold-receipt"
check_restart "$RECOVERY" "$OUT/packages/rollback.dmg" 2.13.0
grep -Eq '^refused-startup 2\.13\.1 [0-9]+ ' "$OUT/recovery/refused-startup"
test "$(bundle_hash "$RECOVERY")" = "$OLD_EXECUTABLE_HASH"
echo "PASS  Unacknowledged update rolled back and relaunched the original signed app"
touch "$OUT/recovery/stop"

RECEIPT_FAILURE="$OUT/receipt-failure/NotesCopilot.app"
RECEIPT_NEW="$OUT/packages/receipt-failure/NotesCopilot.app"
make_app "$RECEIPT_FAILURE" 2.13.0 "$NAMESPACE.receipt"
RECEIPT_ORIGINAL_HASH="$(bundle_hash "$RECEIPT_FAILURE")"
make_app "$RECEIPT_NEW" 2.13.1 "$NAMESPACE.receipt"
make_dmg "$RECEIPT_NEW" "$OUT/packages/receipt-failure.dmg"
touch "$OUT/receipt-failure/block-receipt"
check_restart "$RECEIPT_FAILURE" "$OUT/packages/receipt-failure.dmg" 2.13.0
grep -Eq '^startup-denied 2\.13\.1 [0-9]+ ' "$OUT/receipt-failure/startup-denied"
test "$(bundle_hash "$RECEIPT_FAILURE")" = "$RECEIPT_ORIGINAL_HASH"
echo "PASS  Failed startup receipt prevents startup and rolls back to the original signed app"

if [ "${NC_TEST_APPLICATIONS_INSTALL:-0}" = 1 ]; then
  printf 'Testing a unique top-level fixture under /Applications (uid=%s, mode=%s)\n' \
    "$(/usr/bin/stat -f '%u' /Applications)" "$(/usr/bin/stat -f '%Sp' /Applications)"
  mkdir "$OUT/installed"
  fixture_path="/Applications/NotesCopilotUpdateFixture-${NAMESPACE##*.}.app"
  # Reserve a unique name. Cleanup is armed only after we create this directory.
  mkdir -- "$fixture_path"
  APPLICATIONS_FIXTURE="$fixture_path"
  make_app "$APPLICATIONS_FIXTURE" 2.13.0 "$NAMESPACE.installed" 13.0 "$OUT/installed"
  make_app "$OUT/packages/installed/NotesCopilot.app" 2.13.1 "$NAMESPACE.installed" 13.0 "$OUT/installed"
  make_dmg "$OUT/packages/installed/NotesCopilot.app" "$OUT/packages/installed.dmg"
  check_restart "$APPLICATIONS_FIXTURE" "$OUT/packages/installed.dmg" 2.13.1 "$OUT/installed"
  test "$(bundle_hash "$APPLICATIONS_FIXTURE")" = "$(bundle_hash "$OUT/packages/installed/NotesCopilot.app")"
  echo "PASS  A separate signed app updated and restarted in /Applications"
fi
