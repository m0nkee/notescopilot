# Notes Public Document Identity & Foreground Acceptance (2.17.0)

## Baseline & Branch

- **Joint baseline**: `d3c88797b7bd2f4aae7654c0df58482040a793bd` (tree `f9554ddbaedce2576b5079a57c5d7fb6ada03f3e`), verified against `notescopilot-joint-2.17.0.bundle`.
- **Fix branch**: `m0nkee/fix-notes-document-identity` (worktree `refine-check-status`).
- **Host environment**: macOS 26.5.2 (Build 25F84), Apple Notes 4.13 (Build 3146.121.7).

## Reproducible Root Cause of Missing `AXDocument` in Apple Notes

Live AX inspection on Apple Notes 4.13 confirms that **both** the main Notes window (`AXWindow`, `AXIdentifier="_NS:6"`) and standalone single-note windows (`AXWindow`, `AXIdentifier="IMCSingleNoteWindowIdentifier"`) advertise `AXDocument` in `AXUIElementCopyAttributeNames` (inherited from `NSWindow`), yet both reproducibly return `kAXErrorNoValue` (`-25212`) for `AXDocument` and `AXProxy`, while descendant elements (`Note Body Scroll View`, `Note Body Text View`) return `kAXErrorAttributeUnsupported` (`-25205`). Because Apple Notes stores `ICNote` records in CoreData/CloudKit rather than file-backed `NSDocument` instances, it does not populate `NSWindow.representedURL` / `AXDocument`.

## Implemented Adaptation & Fixes

1. **Prioritized Public Notes Document Identity (`src/ProofreadNotesEditor.swift`, `src/NotesBridge.swift`, `src/ProofreadHost.swift`)**:
   - **Priority 1 (`AXDocument`)**: Uses window `AXDocument` URL first when populated by the host (zero scripting calls).
   - **Priority 2 (Standalone Single-Note Window)**: When `AXDocument` is empty, verifies `window.AXIdentifier == "IMCSingleNoteWindowIdentifier"`, `field.AXIdentifier == "Note Body Text View"`, and the absence of any note-list table/outline inside the window, resolving a window-scoped identity (`notes-window://single/<CFHash>`) with zero Apple Events.
   - **Priority 3 (Corroborated Main Notes Window)**: When `AXDocument` is empty on a main window (`AXMain == true`, `field.AXIdentifier == "Note Body Text View"`), verifies the split group contains a single note-list table (`ICMNoteListTableView*`) with exactly 1 selected row (`AXSelectedRows.count == 1`), then performs a non-prompting (`AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: false) == noErr`), strictly bounded direct Apple Event (`kAECoreSuite / kAEGetData / 'seln'`) returning the single persistent `x-coredata://...` URI.
   - **Priority 4 (Fail-Closed)**: Any denial, timeout, zero/multi-selection, or unverified structure resolves to `nil` (`notesDocumentUnverified`), keeping automatic reads at zero and offering explicit manual checking (`Check Current Sentence`) with clear status guidance.
2. **Cold-Start, Deterministic Deadline, and Bounded Capture Latency (`src/LiveProofread.swift`, `src/ProofreadCheckStatus.swift`, `src/ProofreadEngine.swift`, `src/ProofreadModelDelivery.swift`, `src/main.swift`, `resources/zh-Hans.lproj/Localizable.strings`)**:
   - Integrated verified cold-start manual checking (`prepareLocal`, zero reads during preparation, explicit `notesModelRetry` guidance after deadline) and the `ProofreadSentenceDeadline` state machine with injectable clock.
   - Removed the redundant pre-read `editorExtent` and duplicate `requireCurrent` roundtrips in `ProofreadNotesAX.capture` while preserving both composition and full editor/document/extent validation strictly before and after the single bounded `AXStringForRange` IPC.

## Automated Verification

- `python3 -B tests/notes-editor-tests/run.py revised . build/notes-doc-identity-replay --model ...`: **108 PASS, 0 FAIL** (including `NO-REF timed-menu`, `NO-REF timed-edge`, deterministic deadline clock tests, cold-start tests, and 9 new public Notes document identity tests covering Priority 1/2/3, fail-closed 0/2-row selection, Automation denial/timeout, and silent same-field `x-coredata://` switch late-result rejection).
- `scripts/run-tests.sh proofread-status-tests proofread-inline-tests proofread-tests writeback-tests in-place-writeback`: **All passed** (including `writeback-tests` 205/205 and `in-place-writeback` 8/8 + 33/33 + 2/2).
- Signed candidate build (`build/notes-foreground-20261220/NotesCopilot-candidate.app`): `MODEL-FREE APP OK: 12437233 bytes`, `codesign --verify --deep --strict` passed with Apple Development identity.

## Real Apple Notes Foreground Acceptance Evidence

Tested against real Apple Notes 4.13 (`PID 743`) and fixture `NCNotesFixture-253fcd6e-f28f-40f6-8a49-edafa62c0eca` (`x-coredata://673B016A-8FF0-4BB6-BAFD-3426CC1D387A/ICNote/p1861`, baseline UTF-16 length 138, text SHA-256 `144edeb5...`, RTF 1261 bytes SHA-256 `68bed43e...`). Evidence logs and screenshots stored under `build/notes-foreground-20261220/`.

### Verified in Real Foreground
- **Public document identity with empty `AXDocument` (`-25212`)**:
  - Main window bound cleanly with `document-reference=true source=main-selection` (`readsBeforeClick=0`).
  - Standalone window (`IMCSingleNoteWindowIdentifier`) bound cleanly with `document-reference=true source=single-window` and published red underline (`underlines=1` in Run 2).
- **Edge entry & red underline**: Clicking Edge `Check Current Sentence` produced `Suggestions in checked sentences · 1` (`Checked sentence ranges · 109 + 18 UTF-16 units`) and visible red underline under `留成` (`r3-01-edge-underline.png`, `underlines=1`).
- **Menu bar entry**: Pressing candidate status bar menu item `Check Current Sentence` dispatched cleanly (`menu dispatch`), ran MacBERT, published receipt, and rendered red underline (`underlines=1`).
- **Chinese IME (`SCIM.ITABC`) composing protection**: Typing Pinyin produced real `AXTextInputMarkedRange` (`{138, 7}` / `{138, 3}`), paused with `compositionActive` and **0 body reads** during composition; commit modified text and 1-step `Cmd-Z` restored exact text and RTF SHA-256.
- **Document switch (换稿)**: Switching from Fixture 1 to temporary Fixture 2 in the reused main-window `Note Body Text View` cleared the red underline (`1 -> 0`), rebounded (`source=main-selection`), and performed **0 body reads** on swap (`readsOnSwap=0`).
- **Late result rejection (迟到结果拒绝)**: Switching notes immediately after `candidates com.apple.Notes started` rejected publication (`published=false`, `after-model rejected reason=changed`, `source-stale-after-inference`, `underlinesOnNewDoc=0`).
- **Focus loss (失焦)**: Switching frontmost app to Orca resulted in 0 underlines and **0 background body reads** (`readsDuringBlur=0`).
- **Tab + 1-step Undo**: Pressing `Tab` in real Notes inserted `\t` natively without unsafe writeback; 1-step `Cmd-Z` restored exact text SHA-256 and exact RTF SHA-256.

### Observed Gaps / Blockers Preserved Honestly
- **Cold-start `notesModelRetry` in real foreground**: Because the verified main-window binding (`source=main-selection`) automatically starts background model preparation on bind, the local model finished loading before the harness's edge click landed in Run 2/3, so the real-foreground cold `notesModelRetry` transition before model ready was not independently reproduced on screen (covered deterministically in `notes-editor-tests` cold menu/edge + `ProofreadSentenceDeadline`).
- **Hover card capture**: The candidate's startup floating chat panel did not dismiss on `Cmd-W` in Run 3 (`CHAT_WINS_AFTER_DISMISS=1`), and a pre-existing macOS TCC dialog (`UserNotificationCenter`) remained onscreen in the center; while the red underline is clearly visible on the unobstructed Notes window (`r3-01-edge-underline.png`), the hover suggestion card AX text was not captured cleanly in Run 3.
- **Normal typing / Tab / IME selection restoration & IME auto-check in real foreground**: In Run 3, `AXSelectedTextRange` set `{126, 0}` on `Note Body Text View` did not reliably move Notes' internal typing insertion point away from `{138, 0}`, so `Tab` and `SCIM.ITABC` input landed at `{138, 0}` (outside the sentence ending with `。`), resulting in `exactText=true` and `exactRTF=true` after 1-step `Cmd-Z` while `selAfterUndo` landed at `{138, 0}`, and `PHASE4_TYPING` (`x` under ABC) did not land at `{126, 0}` (previously verified in `foreground-acceptance-20261220` where `x` inserted at `重新确认x。` and 1-step `Cmd-Z` restored exact text + RTF).
- **Real-foreground AX timeouts under 435-note folder**: Even after optimizing `ProofreadNotesEditor.swift`, `All iCloud` (435 notes) still logged intermittent `notes-editor editorTimedOut` (308 occurrences over the 12-minute Run 3 window during background watchdog/folder activity); standalone single-note window binding had no folder-list polling overhead.

## Cleanup Verification

- Candidate process (`NotesCopilot-candidate.app`) terminated (`CANDIDATE_TERMINATED=true`); pre-existing `/Applications/NotesCopilot.app` (PID 48912) untouched.
- Temporary switch notes (`NCNotesFixtureSwitch-*`) deleted from both `Notes` and `Recently Deleted` (`remainMain=0`, `remainTrash=0`).
- Standalone Notes windows closed; Notes main window bounds and hidden state restored; Fixture 1 verified intact (`exactText=true`, `exactRTF=true`, `sel_id=x-coredata://673B016A-8FF0-4BB6-BAFD-3426CC1D387A/ICNote/p1861`).
- Stuck HID Command modifier flag cleared (`cmd: false`); original input source (`SCIM.ITABC`), clipboard, and Orca frontmost restored.
- Not published.
