#!/usr/bin/env python3
"""Replay result commands against production Swift with isolated platform boundaries."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tarfile
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
AX = (
    "AXIsProcessTrusted", "IsSecureEventInputEnabled", "AXUIElementCopyAttributeValue",
    "AXUIElementCopyMultipleAttributeValues", "AXUIElementCopyParameterizedAttributeValue",
    "AXUIElementIsAttributeSettable", "AXUIElementSetAttributeValue", "AXUIElementSetMessagingTimeout",
    "AXUIElementPerformAction", "AXUIElementCopyParameterizedAttributeNames",
)
PLATFORM = {
    "NSWorkspace.shared.frontmostApplication": "Fixture.frontmost",
    "FrontmostTracker.isHost(": "Fixture.isHost(",
    "HostShortcutInputSource.currentID": "Fixture.inputID",
    "HostShortcutInputSource.current": "Fixture.inputSource",
    "HostShortcutInputSource.characterInCurrentLayout(": "Fixture.character(",
    "app.processIdentifier != ProcessInfo.processInfo.processIdentifier": "Fixture.isHost(app)",
    "app.isActive": "Fixture.appIsActive",
}


def stage(sources, overlay):
    changes = {}
    for path in sorted(sources.glob("*.swift")):
        source = path.read_text()
        if path.name == "main.swift":
            source, marker, _ = source.partition("// MARK: - 入口")
            assert marker
            (overlay / "AppDelegate.swift").write_text(source)
            continue
        if path.name not in {"InputFieldSelection.swift", "Slash.swift", "ExplainContext.swift", "NotesBridge.swift"}:
            (overlay / path.name).write_text(source)
            continue
        swaps = {name + "(": "Fixture." + name + "(" for name in AX} | PLATFORM
        if path.name == "InputFieldSelection.swift":
            swaps.update({
                "candidateWindowIsAbsent: chineseCandidateWindowIsAbsent(in:": "candidateWindowIsAbsent: Fixture.candidateAbsent(in:",
                "on: .general, isReady:": "on: Fixture.board, isReady:",
                'app.bundleIdentifier == "com.apple.TextEdit"': 'Fixture.scope == "com.apple.TextEdit"',
                "ProcessInfo.processInfo.operatingSystemVersion": "Fixture.osVersion",
            })
        changes[path.name] = {}
        for old, new in swaps.items():
            if count := source.count(old):
                changes[path.name][old] = count
                source = source.replace(old, new)
        (overlay / path.name).write_text(source)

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
    shutil.copy2(HERE / "Fixture.swift", overlay / "Fixture.swift")
    return changes


def run(output, commit):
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
        changes = stage(sources, overlay)
        hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(sources.glob("*.swift"))}
        (output / "source-adapter.json").write_text(json.dumps({"source": commit, "hashes": hashes, "adapter": changes}, indent=2))
        with (output / "compile.log").open("w") as log:
            subprocess.run(["xcrun", "swiftc", "-whole-module-optimization", "-parse-as-library", "-D", "NC_APP", "-D", "NC_APP_TEST", "-target",
                            "arm64-apple-macos13", "-module-cache-path", staging / "cache", "-o", executable,
                            *sorted(overlay.glob("*.swift")), HERE / "Oracle.swift"], check=True, timeout=240,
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
    args = parser.parse_args()
    raise SystemExit(run(args.output.resolve(), args.source))
