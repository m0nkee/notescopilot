#!/bin/bash
# 逻辑与异步回归；可传入套件名称仅执行指定测试。
# 用法：scripts/run-tests.sh [writeback-tests chat-tests template-runner-tests]
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --show-sdk-path)"
TARGET="arm64-apple-macos13"
OUT="$(mktemp -d)"
MODULE_CACHE="${TMPDIR:-/private/tmp}/notescopilot-swift-module-cache"
mkdir -p "$MODULE_CACHE"
trap 'rm -rf "$OUT"' EXIT

COMMON_SOURCES=(src/ExplainContext.swift src/WritingInstruction.swift src/InputFieldSelection.swift src/NotesBridge.swift src/Slash.swift src/SlashSuggest.swift src/UrlTitle.swift
  src/TemplateEngine.swift src/FormatBridge.swift src/Topotext.swift src/FrontmostTracker.swift
  src/LiberatorLite.swift src/Chat.swift src/Markdown.swift src/NotesTemplateImporter.swift)

# Test a single source snapshot, even when an editor is saving files during a run.
cp -R src tests "$OUT/"
cp -R resources/. "$OUT/"
cd "$OUT"

run_suite() {
  local name="$1"; shift
  echo "==> $name"
  swiftc -O -sdk "$SDK" -target "$TARGET" -module-cache-path "$MODULE_CACHE" -o "$OUT/$name" src/Localization.swift "$@" 2>&1 | tee "$OUT/$name-compile.log"
  "$OUT/$name" -nc.interface.language zh-Hans | tee "$OUT/$name-test.log"
}

MODEL_SOURCES=(src/ProofreadModel{Store,Sources,Transfer,Delivery}.swift)
SUITES=(proofread-status-tests proofread-inline-tests proofread-tests selai-tests slashgroup-tests template-tests urltitle-tests writeback-tests in-place-writeback template-runner-tests chat-tests library-tests product-tests update-tests)
if [ "$#" -gt 0 ]; then SUITES=("$@"); fi
for suite in "${SUITES[@]}"; do
  case "$suite" in
    proofread-status-tests)
      run_suite "$suite" tests/proofread-status-tests/main.swift src/ProofreadCheckStatus.swift src/ProofreadInputPolicy.swift "${MODEL_SOURCES[@]}" ;;
    proofread-inline-tests)
      run_suite "$suite" tests/proofread-inline-tests/main.swift tests/legacy/pre-in-place-writeback/SelectionTransactions.swift src/ProofreadInline.swift src/ProofreadInputPolicy.swift src/ProofreadSentence.swift src/ProofreadEngine.swift src/ProofreadContext.swift src/ProofreadRanking.swift "${MODEL_SOURCES[@]}" ;;
    proofread-tests)
      run_suite "$suite" tests/proofread-tests/main.swift src/ProofreadEngine.swift src/ProofreadContext.swift src/ProofreadRanking.swift src/ProofreadFeedback.swift src/ProofreadCheckStatus.swift src/ProofreadInputPolicy.swift "${MODEL_SOURCES[@]}" ;;
    update-tests)
      run_suite "$suite" tests/update-tests/main.swift src/AppUpdater.swift src/UpdateInstaller.swift ;;
    selai-tests|writeback-tests)
      run_suite "$suite" "tests/$suite/main.swift" src/SelectionAI.swift src/SelectionToolsView.swift src/ResultDraftProofreading.swift src/Proofread*.swift src/LiveProofread.swift "${COMMON_SOURCES[@]}" ;;
    writeback-host-fixtures)
      run_suite "$suite" -parse-as-library tests/writeback-host-fixtures.swift "${COMMON_SOURCES[@]}" ;;
    in-place-writeback)
      echo "==> $suite"
      python3 -B tests/in-place-writeback/run.py "$OUT/in-place-writeback" ;;
    slashgroup-tests|template-tests|urltitle-tests|template-runner-tests|chat-tests)
      run_suite "$suite" "tests/$suite/main.swift" "${COMMON_SOURCES[@]}" ;;
    library-tests)
      run_suite "$suite" tests/src/main.swift src/LiberatorLite.swift src/Topotext.swift ;;
    product-tests)
      run_suite "$suite" tests/product-tests/main.swift "${COMMON_SOURCES[@]}" ;;
    *) printf '未知测试套件：%s\n' "$suite" >&2; exit 1 ;;
  esac
done

echo "✅ 全部测试套件通过"
