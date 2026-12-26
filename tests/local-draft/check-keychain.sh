#!/bin/bash
# Exercise the production store and ACL inside a uniquely named, temporary keychain.
set -euo pipefail
cd "$(dirname "$0")/../.."
WORK="$(mktemp -d)"
OLD="$WORK/First/NotesCopilot.app"
MOVE="$WORK/Moved/NotesCopilot.app"
OTHER="$WORK/Other/NotesCopilot.app"
PROBE="$OLD/Contents/MacOS/NotesCopilot"
MOUNTED=0
cleanup() {
  if [ "$MOUNTED" = 1 ]; then
    if ! hdiutil detach "$WORK/mounted"; then
      echo 'Could not detach the isolated disk fixture.' >&2
      return 1
    fi
  fi
  if [ -x "$PROBE" ] && { [ -f "$WORK/isolated.keychain-db" ] || [ -f "$WORK/isolated.keychain" ]; }; then
    "$PROBE" "$WORK" cleanup
  fi
  python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$WORK"
}
trap cleanup EXIT
IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development:/ && !seen++ { print $2 }')"
if [ -z "$IDENTITY" ]; then
  echo "Apple Development signing identity is required."
  exit 1
fi
make_bundle() {
  local bundle="$1" identifier="$2" marker="$3"
  mkdir -p "$bundle/Contents/MacOS"
  cp Info.plist "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "$identifier" "$bundle/Contents/Info.plist"
  swiftc -O -suppress-warnings -D "$marker" -parse-as-library -module-cache-path "$WORK/modules" \
    -o "$bundle/Contents/MacOS/NotesCopilot" tests/local-draft/SignedKeychain.swift src/LocalMemoryStore.swift src/Localization.swift
  /usr/bin/codesign --force --sign "$IDENTITY" "$bundle"
  /usr/bin/codesign --verify --strict "$bundle"
}
make_bundle "$OLD" "local.notescopilot.app" FIRST
"$PROBE" "$WORK" protection-probe
"$PROBE" "$WORK" create
"$PROBE" "$WORK" read
make_bundle "$OLD" "local.notescopilot.app" REPLACEMENT
"$PROBE" "$WORK" read
mkdir -p "$(dirname "$MOVE")"
ditto "$OLD" "$MOVE"
"$MOVE/Contents/MacOS/NotesCopilot" "$WORK" read
"$MOVE/Contents/MacOS/NotesCopilot" "$WORK" lock
make_bundle "$OTHER" "local.notescopilot.local-draft-alternate" REPLACEMENT
"$OTHER/Contents/MacOS/NotesCopilot" "$WORK" denied
if [ "${NC_TEST_LOCAL_DRAFT_FULL_DISK:-0}" = 1 ]; then
  mkdir "$WORK/mounted"
  hdiutil create -quiet -size 12m -fs HFS+ -volname NC-Memory-Fixture "$WORK/full.dmg"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$WORK/mounted" "$WORK/full.dmg"
  MOUNTED=1
  ditto "$WORK/Memory" "$WORK/mounted/Memory"
  LC_ALL=C dd if=/dev/zero of="$WORK/mounted/fill" bs=4k count=8192 2>"$WORK/full.log" && exit 1
  rg -q 'No space left on device' "$WORK/full.log"
  "$PROBE" "$WORK" disk-full
fi
