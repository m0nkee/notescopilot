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
        for (action, range, expected, suffix) in [
            ("insert", NSRange(location: 4, length: 0), "左😀原新右", 5),
            ("replace", NSRange(location: 1, length: 3), "左新右", 2)
        ] {
            editor.textStorage?.setAttributedString(source)
            manager.removeAllActions()
            editor.setSelectedRange(range)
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
            let passed = accepted && stringOK && stylesOK && undoable && editor.string == source.string
            print("AppKit \(action) accepted=\(accepted) text=\(stringOK) styles=\(stylesOK) undo=\(undoable) passed=\(passed)")
            if !passed { exit(1) }
        }
        board.releaseGlobally()
        webView.navigationDelegate = self
        webView.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("window.writebackReport") { value, error in
            let report = value as? [String: Any]
            if let report, let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
               let text = String(data: bytes, encoding: .utf8) { print("WebKit \(text)") }
            if let error { print("WebKit \(error)") }
            // An unmounted WebKit view has no native window undo responder.
            exit(report?["writesOK"] as? Bool == true ? 0 : 1)
        }
    }
}

@main
struct FixtureMain {
    @MainActor
    static func main() {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let fixture = WritebackHostFixtures()
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            print("AppKit/WebKit fixture timed out")
            exit(2)
        }
        fixture.run(URL(fileURLWithPath: CommandLine.arguments[1]))
        withExtendedLifetime(fixture) { app.run() }
    }
}
