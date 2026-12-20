#!/usr/bin/env python3
"""Replay the production Notes binding and local check in an offscreen AppKit fixture."""

import argparse
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BASE = ROOT / "tests/in-place-writeback"


def replace_once(path, before, after):
    source = path.read_text()
    if source.count(before) != 1:
        raise ValueError(f"{path.name}: fixture seam changed: {before}")
    path.write_text(source.replace(before, after))


def run(source, profile, output, pack):
    module_path = BASE / "run.py"
    spec = importlib.util.spec_from_file_location("appkit_fixture", module_path)
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    output.mkdir(parents=True)
    overlay = output / "overlay"
    overlay.mkdir()
    adapter = fixture.stage(source / "src", overlay, BASE)

    notes = overlay / "NotesBridge.swift"
    replace_once(notes, "static let shared = NotesBridge()", """static let shared = NotesBridge(identityReader: {
        MainActor.assumeIsolated {
            NotesFixture.identityReads += 1
            return NotesFixture.listSelection
        }
    })""")
    old_host = overlay / "ProofreadHost.swift"
    if profile == "public":
        replace_once(old_host, "guard let id = app.bundleIdentifier, knownApps", "guard let id = Optional(Fixture.scope), knownApps")
    live = overlay / "LiveProofread.swift"
    if profile == "revised":
        delegate = overlay / "AppDelegate.swift"
        delegate.write_text(delegate.read_text()
                            .replace("LiveProofreadController.shared", "ManualEntryFixture.controller!")
                            .replace("FrontmostTracker.shared.menuTarget", "ManualEntryFixture.target")
                            .replace("statusItem.button?.toolTip = L10n.text(\"NotesCopilot ·", "statusItem?.button?.toolTip = L10n.text(\"NotesCopilot ·")
                            .replace("statusItem.menu = menu", "ManualEntryFixture.menu = menu")
                            .replace("menu === statusItem.menu", "menu === ManualEntryFixture.menu")
                            .replace("WritingToolsInspection.report(for: app, inspectText: false)", "\"\"")
                            .replace("if alert.runModal() == .alertSecondButtonReturn, let action {",
                                     "if ManualEntryFixture.diagnostic() == .alertSecondButtonReturn, let action {")
                            + "\n@MainActor extension AppDelegate { func buildManualFixtureMenu() { buildStatusMenu() } }\n")
        live.write_text(live.read_text() + "\n" + (HERE / "Driver.swift").read_text())
        local_prepare = "if localOnly { try await engine.prepareLocal() }"
        if local_prepare in live.read_text():
            replace_once(live, local_prepare,
                         "if localOnly { try await engine.prepareLocal(); await NotesFixture.localModelGate?() }")
        replace_once(live, "let raw = try await engine.candidates(sentence.text, usage: .live)",
                     "let raw = try await engine.candidates(sentence.text, usage: .live)\n                    NotesFixture.finishInference?()")
        layout_trace = 'ProofreadTrace.record("layout", "\\(host.scope) started")'
        replace_once(live, layout_trace, "NotesFixture.beforeLayoutRead?()\n        " + layout_trace)
        replace_once(live, "NSScreen.screens.contains(where: { $0.frame.intersects(frame) })", "true")
        replace_once(overlay / "ProofreadStatusPanel.swift", "display(badge, at: frame)", "NotesFixture.rendered = report")
        panel = overlay / "ProofreadStatusPanel.swift"
        replace_once(panel, "guard badge.isVisible else { return }", "guard NotesFixture.rendered != nil else { return }")
        replace_once(panel, "display(details, at: frame)", "ManualEntryFixture.details = details.contentView")
        adapter_path = overlay / "ProofreadNotesEditor.swift"
        for name in ("AXUIElementCopyAttributeValue", "AXUIElementCopyMultipleAttributeValues", "AXUIElementCopyParameterizedAttributeValue",
                     "AXUIElementIsAttributeSettable", "AXUIElementSetMessagingTimeout",
                     "AXUIElementCopyElementAtPosition"):
            adapter_path.write_text(adapter_path.read_text().replace(name + "(", "NotesFixture." + name + "("))
        live.write_text(live.read_text().replace("NSWorkspace.shared.frontmostApplication", "Fixture.frontmost"))
    else:
        # The shared stage appends a seed extension used by the writeback
        # tests. The comparison runs only the historic host binding.
        live.write_text(live.read_text().removesuffix("\n" + (BASE / "Seed.swift").read_text()))
    native = (BASE / "Oracle.swift").read_text().split("\n@MainActor\nfinal class Trial", 1)[0]
    native = native.replace("NSRunningApplication? { .current }",
                            "NSRunningApplication? { MainActor.assumeIsolated { NotesFixture.front ? .current : nil } }")
    native = native.replace('case "AXMarkedTextRange":', 'case "AXMarkedTextRange", "AXTextInputMarkedRange":')
    native = native.replace("case kAXWindowAttribute: return editor.window",
                            "case kAXWindowAttribute, kAXTopLevelUIElementAttribute: return editor.window")
    native = native.replace("case kAXMainAttribute: return kCFBooleanTrue",
                            "case kAXTitleAttribute: return \"Synthetic same title\" as CFString\n"
                            "            case kAXMainAttribute: return kCFBooleanTrue")
    if profile != "public":
        note_host_adapter = overlay / "ProofreadHost.swift"
        if profile == "revised":
            before = 'status = Fixture.AXUIElementCopyAttributeValue(field, "AXTextInputMarkedRange"'
            replace_once(note_host_adapter, before, before.replace("Fixture.", "NotesFixture."))
            bounded_ime = "AXText.chineseCandidateWindowIsAbsent(timeout: 0.04, in:"
            if bounded_ime in note_host_adapter.read_text():
                replace_once(note_host_adapter, bounded_ime, "NotesFixture.candidateAbsent(in:")
    (overlay / "NativeEditor.swift").write_text(native)
    (output / "adapter.json").write_text(json.dumps({"stage": adapter, "profile": profile}, indent=2))

    isolated = output / "runtime"
    isolated.mkdir()
    home = isolated / "home"
    home.mkdir()
    if pack:
        subprocess.run(["/bin/cp", "-cR", pack, isolated / "model"], check=True)
    sb = output / "isolation.sb"
    sb.write_text("\n".join([
        "(version 1)", "(allow default)", "(deny network-outbound)", "(deny appleevent-send)",
        '(deny file-read* file-write* (subpath "/Applications") (subpath "/System/Applications"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))',
        f"(deny file-read-data (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(output))}))))",
        f"(deny file-write* (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(isolated))}))))",
    ]) + "\n")
    binary = output / "replay"
    define = {"public": "NOTES_PUBLIC", "candidate": "NOTES_CANDIDATE", "revised": "NOTES_REVISED"}[profile]
    with (output / "compile.log").open("w") as log:
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-D", "NC_APP", "-D", "NC_APP_TEST",
                        "-D", define, "-target", "arm64-apple-macos13",
                        "-module-cache-path", output / "module-cache", "-o", binary,
                        *sorted(overlay.glob("*.swift")), HERE / "Replay.swift", HERE / "ManualEntry.swift"],
                       stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, check=True, timeout=240)
    shutil.rmtree(overlay)
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(isolated),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8",
           "NC_INLINE_PROOFREAD_TRACE": "1", "NC_INLINE_PROOFREAD_TRACE_FILE": str(isolated / "product.trace")}
    if pack:
        env["NC_PROOFREAD_PACK"] = str(isolated / "model")
    with (output / "results.log").open("w") as log:
        result = subprocess.run(["/usr/bin/sandbox-exec", "-f", sb, binary], cwd=isolated,
                                env=env, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, timeout=90)
    print((output / "results.log").read_text(), end="")
    return result.returncode


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=["public", "candidate", "revised"])
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--model", type=Path)
    args = parser.parse_args()
    if args.profile == "revised" and args.model is None:
        parser.error("revised replay needs the actual local model pack")
    raise SystemExit(run(args.source.resolve(), args.profile, args.output.resolve(), args.model))
