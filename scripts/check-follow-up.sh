#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUTPUT="${1:-$PWD/build/follow-up-validation}"
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
SERVER="$(mktemp -d "${TMPDIR:-/private/tmp}/notescopilot-follow-up.XXXXXX")"
python3 tests/launch-tests/follow-up-server.py "$SERVER/port" "$OUTPUT/requests.jsonl" >"$OUTPUT/server.log" 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; rm -rf "$SERVER"' EXIT
: > "$OUTPUT/requests.jsonl"
for ((attempt=0; attempt<100; attempt++)); do
  if [ -s "$SERVER/port" ]; then break; fi
  kill -0 "$SERVER_PID"
  sleep 0.05
done
NC_TEST_FOLLOW_UP="$OUTPUT" NC_TEST_FOLLOW_UP_PORT="$(cat "$SERVER/port")" scripts/check-startup.sh
