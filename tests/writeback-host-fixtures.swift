import AppKit
import WebKit

@MainActor
final class FixtureEditor: NSTextView {
    private let localUndo = UndoManager()
    override var undoManager: UndoManager? { localUndo }
}

@MainActor
final class WritebackHostFixtures: NSObject, WKNavigationDelegate {
    private let webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
    }()
    private var window: NSWindow?

    func run(_ html: URL) {
        let editor = FixtureEditor(frame: CGRect(x: 0, y: 0, width: 480, height: 96))
        editor.isRichText = true
        editor.allowsUndo = true
        let manager = editor.undoManager!
        manager.groupsByEvent = false
        let board = NSPasteboard(name: .init("local.notescopilot.appkit-fixture." + UUID().uuidString))
        board.setString("新", forType: .string)
        let source = NSMutableAttributedString(string: "左😀原右")
        source.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 1))
        source.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: NSRange(location: 4, length: 1))
        source.addAttribute(.link, value: URL(string: "https://fixture.invalid/source")!, range: NSRange(location: 1, length: 3))
        for (action, range, expected, suffix) in [
            ("insert", NSRange(location: 4, length: 0), "左😀原新右", 5),
            ("replace", NSRange(location: 1, length: 3), "左新右", 2)
        ] {
            editor.textStorage?.setAttributedString(source)
            manager.removeAllActions()
            editor.setSelectedRange(range)
            let original = NSAttributedString(attributedString: editor.attributedString())
            manager.beginUndoGrouping()
            let accepted = editor.readSelection(from: board, type: .string)
            manager.endUndoGrouping()
            let stringOK = editor.string == expected
            let storage = editor.textStorage!
            let stylesOK = storage.length > suffix &&
                storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed &&
                storage.attribute(.foregroundColor, at: suffix, effectiveRange: nil) as? NSColor == .systemBlue
            let undoable = manager.canUndo
            if undoable { manager.undo() }
            let restored = editor.attributedString().isEqual(to: original)
            let passed = accepted && stringOK && stylesOK && undoable && restored
            print("AppKit \(action) accepted=\(accepted) text=\(stringOK) styles=\(stylesOK) restored=\(restored) passed=\(passed)")
            if !passed { exit(1) }
        }
        let selection = NSRange(location: 1, length: 3)
        editor.textStorage?.setAttributedString(source)
        editor.setSelectedRange(selection)
        manager.removeAllActions()
        manager.beginUndoGrouping()
        // Host-local API control. The external AX client does not hold this NSTextView.
        let inserted = editor.performValidatedReplacement(in: NSRange(location: NSMaxRange(selection), length: 0),
                                                         with: NSAttributedString(string: "新"))
        manager.endUndoGrouping()
        let after = NSAttributedString(attributedString: editor.attributedString())
        let originalRuns = after.length == 6 && after.attributedSubstring(from: NSRange(location: 0, length: 4)) ==
            source.attributedSubstring(from: NSRange(location: 0, length: 4)) &&
            after.attributedSubstring(from: NSRange(location: 5, length: 1)) ==
            source.attributedSubstring(from: NSRange(location: 4, length: 1))
        let undoes = manager.canUndo
        if undoes { manager.undo() }
        let originalRestored = editor.attributedString() == source
        let rangePassed = inserted && after.string == "左😀原新右" && originalRuns && undoes && originalRestored
        print("AppKit host-local zero-length selected insert writes=\(inserted) styles=\(originalRuns) undo=\(originalRestored) passed=\(rangePassed)")
        if !rangePassed { exit(1) }
        board.releaseGlobally()
        webView.navigationDelegate = self
        webView.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            do {
                let script = try await state("window.writebackReport")
                let bytes = try JSONSerialization.data(withJSONObject: script, options: [.sortedKeys])
                print("WebKit DOM \(String(decoding: bytes, as: UTF8.self))")
                guard script["writesOK"] as? Bool == true, let plainReplay = script["plainReplay"] as? [String: Any],
                      plainReplay["exact"] as? Bool == false else { exit(1) }
                let detached = try await compare(mounted: false)
                let mounted = try await compare(mounted: true)
                exit(detached && mounted ? 0 : 1)
            } catch {
                print("WebKit fixture error: \(error)")
                exit(1)
            }
        }
    }

    private func state(_ js: String) async throws -> [String: Any] {
        guard let result = try await webView.evaluateJavaScript(js) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        return result
    }

    private func compare(mounted: Bool) async throws -> Bool {
        if mounted {
            let window = NSWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = webView
            guard window.makeFirstResponder(webView), !window.isVisible else { return false }
            self.window = window
        }
        let manager = webView.undoManager
        print("WebKit \(mounted ? "hidden-window" : "detached") undoManager=\(manager != nil)")
        if mounted && manager == nil { return false }
        let board = NSPasteboard(name: .init("local.notescopilot.webkit-fixture." + UUID().uuidString))
        defer { board.releaseGlobally() }
        // WebKit implements the AppKit Services recipient method on macOS.
        let selector = NSSelectorFromString("readSelectionFromPasteboard:")
        guard webView.responds(to: selector), let implementation = webView.method(for: selector) else { return false }
        typealias PasteSelection = @convention(c) (AnyObject, Selector, NSPasteboard) -> ObjCBool
        let pasteSelection = unsafeBitCast(implementation, to: PasteSelection.self)
        var allPassed = true
        for field in ["address", "multiline", "rich", "editor"] {
            for action in ["insert", "replace", "user-end"] {
                let original = CFRange(location: action == "replace" ? 1 : 4, length: action == "replace" ? 3 : 0)
                let before = "左😀原右"
                let snapshot = InputFieldBridge.InstructionFieldSnapshot(value: before, range: original, editorIsEmpty: nil)
                let expected = snapshot.expectedValue(inserting: "新")
                var nativeUndo = false
                for applicationPath in [false, true] {
                    manager?.removeAllActions()
                    let start: [String: Any]
                    if action == "user-end" {
                        start = try await state("resetFixture('\(field)', 1, 4); moveToSelectionEnd('\(field)')")
                    } else {
                        start = try await state("resetFixture('\(field)', \(original.location), \(original.location + original.length))")
                    }
                    let bound = start["focused"] as? Bool == true && start["text"] as? String == before
                    board.clearContents()
                    board.setString(applicationPath ? "fixture clipboard" : "新", forType: .string)
                    var dispatches = 0
                    func paste() -> Bool {
                        dispatches += 1
                        return pasteSelection(webView, selector, board).boolValue
                    }
                    if applicationPath {
                        let error = await InputFieldBridge.pasteText("新", on: board, isReady: { bound },
                            willDispatch: {}, canDispatch: { true }, dispatch: { paste() ? .accepted : .rejected }) {
                            guard let observed = try? await self.state("fixtureState('\(field)')"),
                                  let value = observed["text"] as? String,
                                  snapshot.verifiesInsertion(value, expected: expected, pasted: true, editorIsEmpty: nil) else {
                                return "WebKit readback failed"
                            }
                            return nil
                        }
                        if let error { print("WebKit \(field) \(action) application error: \(error)"); return false }
                        guard board.string(forType: .string) == "fixture clipboard" else { return false }
                    } else if !paste() {
                        print("WebKit \(field) \(action) native paste declined")
                        return false
                    }
                    let written = try await state("fixtureState('\(field)')")
                    let writeOK = bound && written["text"] as? String == expected && written["edits"] as? Int == 1 &&
                        written["stylePreserved"] as? Bool == true && (action == "replace" || written["selectedStyle"] as? Bool == true) &&
                        written["submits"] as? Int == 0 && dispatches == 1
                    let undo = manager?.canUndo == true
                    if undo { manager?.undo() }
                    let restored = try await state("fixtureState('\(field)')")
                    let undoOK = undo && restored["text"] as? String == before && restored["originalStyle"] as? Bool == true
                    if !applicationPath { nativeUndo = undoOK }
                    let passed = writeOK && (!(mounted || undo) || undoOK) && nativeUndo == undoOK
                    allPassed = allPassed && passed
                    print("WebKit \(mounted ? "hidden-window" : "detached") \(field) \(action) " +
                          "\(applicationPath ? "application-dispatch" : "native-paste") writes=\(dispatches) " +
                          "writeOK=\(writeOK) canUndo=\(undo) undoOK=\(undoOK) passed=\(passed)")
                }
            }
        }
        return allPassed
    }
}

@main
struct FixtureMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let fixture = WritebackHostFixtures()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            print("AppKit/WebKit fixture timed out")
            exit(2)
        }
        fixture.run(URL(fileURLWithPath: "tests/fixtures/writeback-hosts.html"))
        withExtendedLifetime(fixture) { app.run() }
    }
}
