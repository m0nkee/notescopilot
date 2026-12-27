#!/bin/bash
# Exercise the production store and ACL inside explicitly scoped, temporary keychains.
set -euo pipefail
cd "$(dirname "$0")/../.."
WORK="$(mktemp -d "${TMPDIR:-/private/tmp}/notescopilot-keychain.XXXXXX")"
MOUNTED=0
cleanup() {
  if [ "$MOUNTED" = 1 ]; then
    if ! hdiutil detach "$WORK/fresh/mounted"; then
      echo 'Could not detach the isolated disk fixture.' >&2
      return 1
    fi
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
IDENTITY="${NC_CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development:/ && !seen++ { print $2 }')}"
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = - ]; then
  echo "Apple Development signing identity is required."
  exit 1
fi
make_bundle() {
  local bundle="$1" identifier="$2"
  shift 2
  mkdir -p "$bundle/Contents/MacOS"
  cp Info.plist "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "$identifier" "$bundle/Contents/Info.plist"
  swiftc -O -suppress-warnings -parse-as-library -module-cache-path "$WORK/modules" \
    -o "$bundle/Contents/MacOS/NotesCopilot" tests/local-draft/SignedKeychain.swift src/Localization.swift "$@"
  /usr/bin/codesign --force --sign "$IDENTITY" "$bundle"
  /usr/bin/codesign --verify --deep --strict "$bundle"
}
NEW="$WORK/Current/NotesCopilot.app"
MOVED="$WORK/Moved/NotesCopilot.app"
OTHER="$WORK/Other/NotesCopilot.app"
PROBE="$NEW/Contents/MacOS/NotesCopilot"
make_bundle "$NEW" local.notescopilot.app -D NC_LOCAL_MEMORY_TEST src/LocalMemory{Database,Store,Matching,Signals,Relations,Extraction}.swift
mkdir -p "$WORK/fresh"
"$PROBE" "$WORK/fresh" create
"$PROBE" "$WORK/fresh" read >/dev/null
for version in v2.19.1 v2.20.0; do
  directory="$WORK/$version"
  mkdir -p "$directory"
  git show "$version:src/LocalMemoryStore.swift" > "$directory/LegacyMemoryStore.swift"
  legacy="$directory/NotesCopilot.app"
  make_bundle "$legacy" local.notescopilot.app "$directory/LegacyMemoryStore.swift"
  binary="$legacy/Contents/MacOS/NotesCopilot"
  "$binary" "$directory" create
  before="$("$binary" "$directory" read)"
  mkdir -p "$directory/Upgraded"
  upgraded="$directory/Upgraded/NotesCopilot.app"
  ditto "$NEW" "$upgraded"
  after="$("$upgraded/Contents/MacOS/NotesCopilot" "$directory" read)"
  test "$before" = "$after"
  test "$after" = "$("$PROBE" "$directory" read)"
  "$binary" "$directory" legacy-fenced
  test "$(sqlite3 -readonly -init /dev/null "$directory/Memory/memory.sqlite3" \
    'PRAGMA integrity_check; SELECT count(*) FROM records;')" = $'ok\n1'
  echo "$version signed upgrade and reopen: full snapshot matches; integrity_check ok; one row"
  "$binary" "$WORK/fresh" legacy-fenced
  retry="$directory/FirstWriteRetry"
  mkdir "$retry"
  "$PROBE" "$retry" create-interrupted
  "$binary" "$retry" create-existing
  test "$("$binary" "$retry" read)" = "$("$PROBE" "$retry" read)"
  "$binary" "$retry" legacy-fenced
  echo "$version can make its first save after the new store rolls back its first transaction"
done
mkdir -p "$(dirname "$MOVED")"
ditto "$NEW" "$MOVED"
"$MOVED/Contents/MacOS/NotesCopilot" "$WORK/v2.20.0" read >/dev/null
"$MOVED/Contents/MacOS/NotesCopilot" "$WORK/v2.20.0" lock
make_bundle "$OTHER" local.notescopilot.local-draft-alternate src/LocalMemory{Database,Store,Matching,Signals,Relations,Extraction}.swift
"$OTHER/Contents/MacOS/NotesCopilot" "$WORK/v2.20.0" denied
if [ "${NC_TEST_LOCAL_DRAFT_FULL_DISK:-0}" = 1 ]; then
  mkdir "$WORK/fresh/mounted"
  hdiutil create -quiet -size 12m -fs HFS+ -volname NC-Memory-Fixture "$WORK/full.dmg"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$WORK/fresh/mounted" "$WORK/full.dmg"
  MOUNTED=1
  ditto "$WORK/fresh/Memory" "$WORK/fresh/mounted/Memory"
  if LC_ALL=C dd if=/dev/zero of="$WORK/fresh/mounted/fill" bs=4k count=8192 2>"$WORK/full.log"; then
    exit 1
  fi
  rg -q 'No space left on device' "$WORK/full.log"
  "$PROBE" "$WORK/fresh" disk-full
fi
