#!/usr/bin/env python3
"""Replay result commands against production Swift with isolated platform boundaries."""

import argparse
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PREVIOUS = HERE.parent / "in-place-writeback"
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("previous_oracle", PREVIOUS / "run.py")
previous = importlib.util.module_from_spec(spec)
spec.loader.exec_module(previous)


def stage(sources, overlay, draft=False, gestures=False, real_model=False):
    changes = previous.stage(sources, overlay, PREVIOUS)

    def adapt(name, swaps, optional=()):
        path = overlay / name
        source = path.read_text()
        for old, new in swaps.items():
            count = source.count(old)
            assert count or old in optional, (name, old)
            if count:
                changes.setdefault(name, {})[old] = count
                source = source.replace(old, new)
        path.write_text(source)

    app = "NSWorkspace.shared.frontmostApplication"
    adapt("NotesBridge.swift", {
        "front.bundleIdentifier": "Fixture.scope",
        "app.bundleIdentifier == Self.notesBundleID": "Fixture.scope == Self.notesBundleID",
        "Fixture.frontmost?.bundleIdentifier == notesBundleID": "Fixture.scope == notesBundleID",
        "notes.bundleIdentifier": "Fixture.scope",
        "let result = identityReader?() ?? Self.readSelectedNoteIdentity()": "let result = (id: Fixture.noteID(), errorNumber: Optional<Int>.none)",
        "        if snapshotReader != nil || identityReader != nil { return true }": "        if Fixture.identityAvailable { return true }; return false",
        "pasteboard pb: NSPasteboard = .general": "pasteboard pb: NSPasteboard = Fixture.board",
        "down.postToPid(notes.processIdentifier); up.postToPid(notes.processIdentifier)": "Fixture.dispatchNotesPaste()",
        "func runScript(_ source: String) -> String? {": "func runScript(_ source: String) -> String? { return Fixture.script(source)\n",
    })
    adapt("InputFieldSelection.swift", {
        "static var hasHostBoundWriteTransaction: Bool { Fixture.referenceTransportEnabled }":
            "static let hasHostBoundWriteTransaction = false",
        "app.bundleIdentifier == NotesBridge.notesBundleID": "Fixture.scope == NotesBridge.notesBundleID",
    })
    adapt("SlashSuggest.swift", {
        "NSWorkspace.shared.runningApplications.first(where: {\n            $0.bundleIdentifier == \"com.apple.Notes\"\n        })": "Fixture.frontmost",
        "func showFailure(_ message: String, at bounds: CGRect) {":
            "func showFailure(_ message: String, at bounds: CGRect) {\n        Fixture.notices.append(message)",
        "        notice.orderFront(nil)": "        Fixture.registerNotice(notice)",
        "        place(cursorRect: bounds, width: width, height: height, in: notice)": "        _ = bounds",
    }, optional=("func showFailure(_ message: String, at bounds: CGRect) {", "        notice.orderFront(nil)",
                 "        place(cursorRect: bounds, width: width, height: height, in: notice)"))
    adapt("WritingToolsInspection.swift", {
        app: "Fixture.frontmost", "AXUIElementSetMessagingTimeout(": "Fixture.AXUIElementSetMessagingTimeout(",
        "AXIsProcessTrusted()": "Fixture.AXIsProcessTrusted()", "IsSecureEventInputEnabled()": "Fixture.IsSecureEventInputEnabled()",
        "FrontmostTracker.isHost(": "Fixture.isHost(",
        "app?.bundleIdentifier == NotesBridge.notesBundleID": "Fixture.scope == NotesBridge.notesBundleID",
        "app.bundleIdentifier == NotesBridge.notesBundleID": "Fixture.scope == NotesBridge.notesBundleID",
    })
    adapt("FormatBridge.swift", {
        "static func trigger(_ style: FormatStyle) -> Bool {":
            "static func trigger(_ style: FormatStyle) -> Bool {\n        if Fixture.runFormat(style) { return true }",
    })
    chat = overlay / "Chat.swift"
    chat.write_text(chat.read_text() + """
@MainActor extension ChatEngine {
    func seedResult(_ text: String, target: InstructionInsertionTarget? = nil) {
        output = text
        responseState = .completed
        outputWriteTarget = target
    }
}
""")
    selection = overlay / "SelectionAI.swift"
    selection.write_text(selection.read_text() + """
@MainActor extension SelectionAIPanel {
    func seedReview(_ text: String, target: InstructionInsertionTarget?) {
        request.select(.instruction)
        request.editResult(text)
        insertionTarget = target
        phase = .review
    }
    func oracleKey(_ key: String) -> Bool { performToolKey(key) }
}
""")
    if draft:
        selection.write_text(selection.read_text() + """
@MainActor extension SelectionAIPanel {
    func openDraftOracle(_ text: String) {
        request.select(.instruction)
        request.editResult(text)
        present(.review)
        _ = selectReviewMode(.edit)
    }
}
""")
        draft_swaps = {
            "window.isKeyWindow": "DraftFixture.keyWindow === window",
            "ProcessInfo.processInfo.systemUptime": "DraftFixture.now",
        }
        if not real_model:
            draft_swaps['ProofreadManual.edits(sentence.text, scope: Bundle.main.bundleIdentifier ?? "local.notescopilot.app")'] = \
                "DraftFixture.edits(sentence.text)"
        adapt("ResultDraftProofreading.swift", draft_swaps)
        native_hover = "func pointerMoved(" in (overlay / "ResultDraftProofreading.swift").read_text()
        adapt("SelectionToolsView.swift", {
            "    override var canBecomeKey: Bool { acceptsKeyboard }":
                "    override var canBecomeKey: Bool { acceptsKeyboard }\n"
                "    override var mouseLocationOutsideOfEventStream: NSPoint { DraftFixture.mouseLocation }",
            'Text(verbatim: suggestion.edit.old + " → " + suggestion.edit.new)':
                'Text(verbatim: suggestion.edit.old + " → " + suggestion.edit.new)'
                '.background(DraftFixture.Bounds(id: "suggestion"))',
        })
        hover = ("""trial.move(to: "suggestion")""" if native_hover else "trial.draft.hover(edit.id, entered: true)")
        (overlay / "DraftHoverFixture.swift").write_text("""
@MainActor extension DraftTrial {
    func enterSuggestion(_ edit: ResultDraftProofreading.Suggestion) {
        let trial = self
        """ + hover + """
    }
}
""")
        adapt("SelectionToolsView.swift", {
            "event.type == .keyDown, isKeyWindow, acceptsKeyboard": "event.type == .keyDown, DraftFixture.keyWindow === self, acceptsKeyboard",
            "super.sendEvent(event)": ("if event.type == .keyDown { DraftFixture.deliverNative(event, to: self) } "
                                       "else { super.sendEvent(event) }" if gestures else "DraftFixture.deliverNative(event, to: self)"),
        })
        if gestures:
            adapt("SelectionAI.swift", {
                "func checkResultDraft() {": "func checkResultDraft() {\n        print(\"TRACE draft check clicked\")",
                "func updateResult(_ text: String) {": "func updateResult(_ text: String) {\n        print(\"TRACE model binding \\(text)\")",
            })
            adapt("SelectionToolsView.swift", {
                "    override var canBecomeKey: Bool { acceptsKeyboard }":
                    "    override var canBecomeKey: Bool { acceptsKeyboard }\n"
                    "    override var isKeyWindow: Bool { DraftFixture.keyWindow === self }\n"
                    "    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }",
                'Button(L10n.text("Proofread Draft Text"), action: check).focusable(false)':
                    'Button(L10n.text("Proofread Draft Text"), action: check).focusable(false)'
                    '.background(DraftFixture.Bounds(id: "check"))',
                ".help(action.shortcut)": ".help(action.shortcut).background(DraftFixture.Bounds(id: action.rawValue))",
                '.background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))':
                    '.background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))'
                    '.background(DraftFixture.Bounds(id: "row"))',
                'Text(verbatim: "Tab").font(.caption.monospaced())':
                    'Text(verbatim: "Tab").font(.caption.monospaced()).background(DraftFixture.Bounds(id: "tab"))',
                "override func sendEvent(_ event: NSEvent) {":
                    "override func sendEvent(_ event: NSEvent) {\n"
                    '        print("TRACE window event \\(event.type.rawValue) \\(event.locationInWindow)")',
            })
            adapt("ResultDraftProofreading.swift", {
                "#selector(draftChanged)": "#selector(tracedDraftChanged(_:))",
                "\n        editor.setSelectedRange(selection)":
                    '\n        print("TRACE native commit \\(editor.string) undo=\\(undo.canUndo)")\n'
                    "        editor.setSelectedRange(selection)",
            })
            trace = overlay / "ResultDraftProofreading.swift"
            trace.write_text(trace.read_text() + """
extension ResultDraftProofreading {
    @objc private func tracedDraftChanged(_ note: Notification) {
        let view = editor
        let edited = (note.object as? NSTextStorage)?.editedMask.rawValue ?? 0
        print("TRACE draft observer \\(note.name.rawValue) \\(view?.string ?? "nil") mask=\\(edited)"
              + " selection=\\(String(describing: view?.selectedRange())) same=\\(source?.text.isEqual(to: view?.attributedString() ?? NSAttributedString()) ?? false)")
        draftChanged()
    }
}
""")
    fixture = (PREVIOUS / "Oracle.swift").read_text().partition("@main @MainActor")[0]
    old = '''requests.append("\\(key) \\(String(describing: range(value)))")
                return .cannotComplete'''
    new = '''requests.append("\\(key) \\(String(describing: range(value)))")
                if key as String == kAXSelectedTextRangeAttribute, let span = range(value),
                   let editor = editors.first(where: { CFEqual($0.field, object) }) {
                    editor.view.setSelectedRange(span)
                    return .success
                }
                return .cannotComplete'''
    assert fixture.count(old) == 1
    (overlay / "Fixture.swift").write_text(fixture.replace(old, new))
    return changes


def run(output, commit, draft, gestures, model_pack):
    output.mkdir(parents=True, exist_ok=False)
    runtime = output / "runtime"
    home = runtime / "home"
    home.mkdir(parents=True)
    sandbox = output / "isolation.sb"
    sandbox.write_text("\n".join([
        "(version 1)", "(allow default)", "(deny network*)", "(deny appleevent-send)",
        '(deny file-read* file-write* (subpath "/Applications") (subpath "/System/Applications"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))',
        f"(deny file-read-data (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(output))}))))",
        f"(deny file-write* (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(runtime))}))))",
    ]) + "\n")
    bundle = output / "ResultWriteOracle.app" / "Contents"
    executable = bundle / "MacOS" / "probe"
    executable.parent.mkdir(parents=True)
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.notescopilot.result-write-oracle",
        "CFBundleExecutable": "probe",
        "CFBundlePackageType": "APPL",
        "LSBackgroundOnly": True,
    }))
    with tempfile.TemporaryDirectory(dir=output) as directory:
        staging = Path(directory)
        sources = ROOT / "src"
        resources = ROOT / "resources"
        if commit:
            archive = subprocess.check_output(["git", "archive", commit, "src", "resources/zh-Hans.lproj",
                                               "resources/proofread-model-index.json"], cwd=ROOT)
            with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
                tar.extractall(staging, filter="data")
            sources = staging / "src"
            resources = staging / "resources"
        shutil.copytree(resources / "zh-Hans.lproj", bundle / "Resources" / "zh-Hans.lproj")
        if model_pack:
            shutil.copy2(resources / "proofread-model-index.json", bundle / "Resources")
            model_root = home / "Library/Application Support/NotesCopilot/ProofreadingModels"
            model_root.mkdir(mode=0o700, parents=True)
            shutil.copytree(model_pack, model_root / model_pack.name)
        overlay = staging / "overlay"
        overlay.mkdir()
        changes = stage(sources, overlay, draft, gestures, model_pack is not None)
        hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(sources.glob("*.swift"))}
        (output / "source-adapter.json").write_text(json.dumps({"source": commit, "hashes": hashes, "adapter": changes}, indent=2))
        with (output / "compile.log").open("w") as log:
            subprocess.run(["xcrun", "swiftc", "-whole-module-optimization", "-parse-as-library", "-D", "NC_APP", "-D", "NC_APP_TEST", "-target",
                            "arm64-apple-macos13", "-module-cache-path", staging / "cache", "-o", executable,
                            *sorted(overlay.glob("*.swift")), HERE / "Oracle.swift",
                            *([HERE / "DraftOracle.swift", "-D", "DRAFT_ORACLE"] if draft else []),
                            *(["-D", "DRAFT_GESTURES"] if gestures else [])], check=True, timeout=240,
                           stdout=log, stderr=subprocess.STDOUT)
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(runtime),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8",
           "NC_DRAFT_TEST_REAL_MODEL": "1" if model_pack else "0"}
    with (output / "oracle.log").open("w") as log:
        result = subprocess.run(["/usr/bin/sandbox-exec", "-f", sandbox, executable], cwd=runtime, env=env,
                                stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, timeout=35)
    records = [json.loads(line[7:]) for line in (output / "oracle.log").read_text().splitlines() if line.startswith("RESULT ")]
    success = result.returncode == 0 and bool(records) and all(row["passed"] for row in records)
    (output / "verdict.json").write_text(json.dumps({"passed": success, "exit": result.returncode, "cases": records},
                                                    ensure_ascii=False, indent=2) + "\n")
    print(f"{sum(row['passed'] for row in records)}/{len(records)} passed. Results in {output}")
    return int(not success)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--source", help="Read src from this Git object")
    parser.add_argument("--draft", action="store_true", help="Exercise the mounted draft editor")
    parser.add_argument("--gestures", action="store_true", help="Send mouse events to a hidden draft panel")
    parser.add_argument("--model-pack", type=Path, help="Use this verified installed model directory in the gesture test")
    args = parser.parse_args()
    if args.model_pack and not args.gestures:
        parser.error("--model-pack requires --gestures")
    raise SystemExit(run(args.output.resolve(), args.source, args.draft or args.gestures, args.gestures,
                         args.model_pack.resolve() if args.model_pack else None))
