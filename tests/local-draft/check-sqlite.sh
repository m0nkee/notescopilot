#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
WORK="$(mktemp -d "${TMPDIR:-/private/tmp}/notescopilot-memory.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
swiftc -O -suppress-warnings -parse-as-library -D NC_LOCAL_MEMORY_TEST \
  -module-cache-path "$WORK/modules" -o "$WORK/fixture" \
  tests/local-draft/SQLiteMemory.swift tests/local-draft/LegacyMemoryFixture.swift \
  src/LocalMemory{Database,Store,Matching,Signals,Relations,Extraction,Recall}.swift src/Localization.swift
"$WORK/fixture" "$WORK" "$@"
