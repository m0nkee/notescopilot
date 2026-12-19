#!/usr/bin/env python3
"""Compile the real key routes with an isolated, observable AX platform adapter."""

import argparse
import hashlib
import io
import json
from pathlib import Path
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


def stage(sources, dest, harness):
    adapter = {}
    for path in sorted(sources.glob("*.swift")):
        source = path.read_text()
        if path.name == "main.swift":
            source, marker, _ = source.partition("// MARK: - 入口")
            assert marker
            (dest / "AppDelegate.swift").write_text(source)
            continue
        if path.name not in {"LiveProofread.swift", "ProofreadHost.swift", "InputFieldSelection.swift", "Slash.swift",
                             "ExplainContext.swift", "NotesBridge.swift"}:
            (dest / path.name).write_text(source)
            continue
        swaps = {name + "(": "Fixture." + name + "(" for name in AX} | PLATFORM
        if path.name == "ProofreadHost.swift":
            swaps.update({
                "input: HostShortcutInputSource = .current": "input: HostShortcutInputSource = Fixture.inputSource",
                "AXText.chineseCandidateWindowIsAbsent(in:": "Fixture.candidateAbsent(in:",
                "        app.bundleIdentifier ?? app.localizedName ?? String(app.processIdentifier)": "        Fixture.scope",
            })
        if path.name == "InputFieldSelection.swift":
            swaps.update({
                "candidateWindowIsAbsent: chineseCandidateWindowIsAbsent(in:": "candidateWindowIsAbsent: Fixture.candidateAbsent(in:",
                "on: .general, isReady:": "on: Fixture.board, isReady:",
                'app.bundleIdentifier == "com.apple.TextEdit"': 'Fixture.scope == "com.apple.TextEdit"',
                "ProcessInfo.processInfo.operatingSystemVersion": "Fixture.osVersion",
                "static let hasHostBoundWriteTransaction = false":
                    "static var hasHostBoundWriteTransaction: Bool { Fixture.referenceTransportEnabled }",
            })
        if path.name == "LiveProofread.swift":
            panel = "private func panel(_ view: NSView, at anchor: CGRect, in window: ProofreadPanel) {"
            close = "private func closeCard() {"
            assert source.count(panel) == 1 and source.count(close) == 1
            swaps.update({
                panel: panel + "\n        if Fixture.capture(view, overlay: window === overlay, undo: window === undoPanel) { return }",
                close: close + "\n        Fixture.cardVisible = false",
                "overlay.isVisible": "Fixture.cardVisible",
                "NSEvent.mouseLocation": "Fixture.pointer",
                "KeywordListener.shared.isRunning": "Fixture.keyboardAvailable",
                "SelectionAIPanel.screenRect(for: rect)": "rect",
                "mark.orderFrontRegardless()": "Fixture.markOrders += 1",
                "NSPasteboard.general": "Fixture.board",
            })
        adapter[path.name] = {}
        for old, new in swaps.items():
            if count := source.count(old):
                adapter[path.name][old] = count
                source = source.replace(old, new)
        if path.name == "LiveProofread.swift":
            source += "\n" + (harness / "Seed.swift").read_text()
        (dest / path.name).write_text(source)
    return adapter


def run(output, commit):
    sandbox = output / "isolation.sb"
    isolated = output / "runtime"
    isolated.mkdir()
    home = isolated / "home"
    home.mkdir()
    sandbox.write_text("\n".join([
        "(version 1)", "(allow default)", "(deny network-outbound)", "(deny appleevent-send)",
        '(deny file-read* file-write* (subpath "/Applications") (subpath "/System/Applications"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))',
        f"(deny file-read-data (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(output))}))))",
        f"(deny file-write* (require-all (subpath {json.dumps(str(Path.home()))}) "
        f"(require-not (subpath {json.dumps(str(isolated))}))))",
    ]) + "\n")
    out = output / "probe"
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        staging = Path(temporary)
        sources = ROOT / "src"
        harness = HERE
        if commit:
            archived = subprocess.check_output(["/usr/bin/git", "archive", commit, "src", "tests/in-place-writeback"], cwd=ROOT)
            with tarfile.open(fileobj=io.BytesIO(archived)) as tar:
                tar.extractall(staging, filter="data")
            sources = staging / "src"
            harness = staging / "tests/in-place-writeback"
        overlay = staging / "overlay"
        overlay.mkdir()
        adapter = stage(sources, overlay, harness)
        expected = (harness / "cases.txt").read_text().splitlines()
        version = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(sources.glob("*.swift"))}
        (output / "source-adapter.json").write_text(json.dumps({"source": commit, "hashes": version, "adapter": adapter}, indent=2))
        with (output / "compile.log").open("w") as log:
            subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-D", "NC_APP", "-D", "NC_APP_TEST",
                            "-target", "arm64-apple-macos13", "-module-cache-path", staging / "module-cache",
                            "-o", out, *sorted(overlay.glob("*.swift")), harness / "Oracle.swift"],
                           stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, check=True, timeout=240)
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(isolated),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8",
           "NC_INLINE_PROOFREAD_TRACE": "1", "NC_INLINE_PROOFREAD_TRACE_FILE": str(isolated / "product.trace")}
    with (output / "oracle.log").open("w") as log:
        result = subprocess.run(["/usr/bin/sandbox-exec", "-f", sandbox, out], cwd=isolated,
                                env=env, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, timeout=50)
    cases = [json.loads(line.removeprefix("RESULT ")) for line in (output / "oracle.log").read_text().splitlines()
             if line.startswith("RESULT ")]
    actual = [case["case"] for case in cases]
    correct = actual == expected and all(case["passed"] for case in cases) and result.returncode == 0
    (output / "verdict.json").write_text(json.dumps({"cases": cases, "expected": expected, "raw_exit": result.returncode,
                                                     "passed": correct, "desktop_samples": 0}, ensure_ascii=False, indent=2) + "\n")
    behavior = [case for case in cases if not case.get("risk_control")]
    risk_controls = [case for case in cases if case.get("risk_control")]
    expected_behavior = sum(not name.startswith("negative-control-") for name in expected)
    for reference in (False, True):
        subset = [case for case in behavior if bool(case.get("reference_transport")) == reference]
        if subset:
            label = "Enabled-transport reference" if reference else "Default behavior"
            print(f"{label}: {sum(case['passed'] for case in subset)}/{len(subset)} passed.")
    print(f"Negative controls: {sum(case['passed'] for case in risk_controls)}/{len(expected) - expected_behavior} reproduced. "
          f"Results in {output}")
    return 0 if correct else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--source", help="Compile source from this Git commit instead of the working tree")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    raise SystemExit(run(args.output.resolve(), args.source))
