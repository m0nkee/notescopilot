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


def stage(sources, overlay, draft=False):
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
        adapt("ResultDraftProofreading.swift", {
            "window.isKeyWindow": "DraftFixture.keyWindow === window",
            "ProcessInfo.processInfo.systemUptime": "DraftFixture.now",
            'ProofreadManual.edits(sentence.text, scope: Bundle.main.bundleIdentifier ?? "local.notescopilot.app")':
                "DraftFixture.edits(sentence.text)",
        })
        adapt("SelectionToolsView.swift", {
            "event.type == .keyDown, isKeyWindow, acceptsKeyboard": "event.type == .keyDown, DraftFixture.keyWindow === self, acceptsKeyboard",
            "super.sendEvent(event)": "DraftFixture.deliverNative(event, to: self)",
        })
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


def run(output, commit, draft):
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
            archive = subprocess.check_output(["git", "archive", commit, "src", "resources/zh-Hans.lproj"], cwd=ROOT)
            with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
                tar.extractall(staging, filter="data")
            sources = staging / "src"
            resources = staging / "resources"
        shutil.copytree(resources / "zh-Hans.lproj", bundle / "Resources" / "zh-Hans.lproj")
        overlay = staging / "overlay"
        overlay.mkdir()
        changes = stage(sources, overlay, draft)
        hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(sources.glob("*.swift"))}
        (output / "source-adapter.json").write_text(json.dumps({"source": commit, "hashes": hashes, "adapter": changes}, indent=2))
        with (output / "compile.log").open("w") as log:
            subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-D", "NC_APP", "-D", "NC_APP_TEST", "-target",
                            "arm64-apple-macos13", "-module-cache-path", staging / "cache", "-o", executable,
                            *sorted(overlay.glob("*.swift")), HERE / "Oracle.swift",
                            *([HERE / "DraftOracle.swift", "-D", "DRAFT_ORACLE"] if draft else [])], check=True, timeout=240,
                           stdout=log, stderr=subprocess.STDOUT)
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(runtime),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8"}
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
    args = parser.parse_args()
    raise SystemExit(run(args.output.resolve(), args.source, args.draft))
