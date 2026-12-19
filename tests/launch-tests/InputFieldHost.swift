import AppKit
import WebKit

private final class FocusFixtureApplication: NSApplication {
    var focusInToolPanel = false
    @available(macOS, deprecated: 10.10)
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        if focusInToolPanel && attribute.rawValue == kAXFocusedUIElementAttribute { return nil }
        return super.accessibilityAttributeValue(attribute)
    }
}

/// Publishes the native text client's actual marked range across process boundaries.
private final class CompositionFixture: NSTextView {
    @available(macOS, deprecated: 10.10)
    override func accessibilityAttributeNames() -> [NSAccessibility.Attribute] {
        super.accessibilityAttributeNames() + [NSAccessibility.Attribute(rawValue: "AXMarkedTextRange")]
    }

    @available(macOS, deprecated: 10.10)
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        if attribute.rawValue == "AXMarkedTextRange" {
            let range = markedRange()
            return NSValue(range: range.location == NSNotFound ? NSRange(location: 0, length: 0) : range)
        }
        return super.accessibilityAttributeValue(attribute)
    }
}

/// Separate AppKit process used exclusively with synthetic input in check-startup.sh.
@main @MainActor
final class InputFieldHostApp {
    let sample = "开头🙂 目标 / 目标 结尾"
    let window = NSWindow(contentRect: NSRect(x: 160, y: 180, width: 480, height: 320),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let first = NSTextField()
    let second = NSTextField()
    let multiline = NSTextView()
    let readonly = NSTextView()
    let password = NSSecureTextField()
    private let composing = CompositionFixture()
    let webWindow = NSWindow(contentRect: NSRect(x: 180, y: 210, width: 480, height: 320),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let alternateTab: WKWebView
    let webView: WKWebView
    var webField: String?
    var shortcutKeys = ""
    private var shortcutMonitor: Any?
    let report: URL

    init(report: URL) {
        self.report = report
        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        applicationItem.submenu = NSMenu(title: "Fixture")
        mainMenu.addItem(applicationItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        alternateTab = WKWebView(frame: .zero, configuration: config)
        alternateTab.loadHTMLString("<textarea id='editor'>开头🙂 目标 / 目标 OTHER-TAB</textarea>", baseURL: nil)
        webView = WKWebView(frame: .zero, configuration: config)
        webWindow.title = "NotesCopilot 网页输入框测试"
        webWindow.contentView = webView
        webView.loadHTMLString("""
            <input id="webInput"><textarea id="webArea"></textarea>
            <input id="webPassword" type="password"><input id="webReadonly" readonly>
            <div id="webRich" contenteditable="true" role="textbox"></div>
            <style>.ProseMirror { white-space: pre-wrap; white-space: break-spaces; }</style>
            <p>Adjacent chat message before: fixture-secret-A.</p>
            <div id="webEditor" class="ProseMirror" data-native-chat-prompt-editor="true"
                 contenteditable="true" role="textbox" aria-multiline="true"></div>
            <p>Adjacent chat message after: fixture-secret-B.</p>
            <p id="webStatic"></p>
            <script>var edits = 0; document.addEventListener('input', () => edits++);</script>
            """, baseURL: nil)
        window.title = "NotesCopilot 测试输入框"
        for (index, view) in [first, second, multiline, readonly, password].enumerated() {
            view.frame = NSRect(x: 20, y: 265 - index * 54, width: 425, height: 35)
            window.contentView?.addSubview(view)
        }
        composing.frame = NSRect(x: 20, y: 10, width: 425, height: 33)
        window.contentView?.addSubview(composing)
        first.stringValue = sample
        second.stringValue = sample
        multiline.string = sample
        readonly.string = sample
        readonly.isEditable = false
        password.stringValue = "sample"
        window.makeKeyAndOrderFront(nil)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let key = event.charactersIgnoringModifiers { self?.shortcutKeys.append(key) }
            return event
        }
    }

    func select(in view: NSView, range: NSRange) {
        webField = nil
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        if let field = view as? NSTextField {
            field.selectText(nil)
            field.currentEditor()?.selectedRange = range
        } else {
            (view as? NSTextView)?.setSelectedRange(range)
        }
    }

    func handle(_ command: String) {
        let range = (sample as NSString).range(of: "目标", options: .backwards)
        switch command {
        case "suspendAXFocus", "restoreAXFocus":
            (NSApp as? FocusFixtureApplication)?.focusInToolPanel = command == "suspendAXFocus"
        case "shortcutDraft":
            if composing.hasMarkedText() { composing.unmarkText() }
            first.currentEditor()?.inputContext?.discardMarkedText()
            window.makeFirstResponder(nil)
            first.stringValue = "fixture "
            select(in: first, range: NSRange(location: (first.stringValue as NSString).length, length: 0))
            shortcutKeys = ""
        case "compositionDraft":
            composing.string = "fixture "
            select(in: composing, range: NSRange(location: 8, length: 0))
            composing.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0),
                                    replacementRange: composing.selectedRange())
            shortcutKeys = ""
        case "proofreadDraft":
            composing.unmarkText()
            composing.string = "准备安排。"
            select(in: composing, range: NSRange(location: composing.string.utf16.count, length: 0))
        case "proofreadMarked":
            composing.setMarkedText("以经", selectedRange: NSRange(location: 2, length: 0),
                                    replacementRange: composing.selectedRange())
        case "proofreadCommit":
            composing.unmarkText()
            let range = NSRange(location: composing.string.utf16.count, length: 0)
            composing.insertText("完成。\n请确认审批留成。", replacementRange: range)
        case "translateDraft":
            first.stringValue = "草稿：这是什么？"
            select(in: first, range: (first.stringValue as NSString).range(of: "这是什么？"))
        case "collapse":
            if let editor = first.currentEditor() {
                let end = NSMaxRange(editor.selectedRange)
                editor.selectedRange = NSRange(location: end, length: 0)
            }
        case "collapseWeb":
            webView.evaluateJavaScript("getSelection().removeAllRanges()") { _, _ in self.reportWebState(command) }
            return
        case "webInput", "webArea", "webPassword", "webReadonly", "webRich", "webEditor", "webStatic":
            webField = command
            NSApp.activate(ignoringOtherApps: true)
            webWindow.makeKeyAndOrderFront(nil)
            webWindow.makeFirstResponder(webView)
            webView.evaluateJavaScript("""
                {
                    const field = document.getElementById('\(command)');
                    if ('setSelectionRange' in field) {
                        field.value = '\(sample)';
                        field.focus();
                        const start = field.value.lastIndexOf('目标');
                        field.setSelectionRange(start, start + 2);
                    } else {
                        document.activeElement.blur();
                        field.innerHTML = field.id === 'webEditor' ? '<p>开头🙂 目标 / <b>目标</b> 结尾</p>' : '开头🙂 目标 / <b>目标</b> 结尾';
                        field.focus();
                        const selection = getSelection();
                        const range = document.createRange();
                        range.selectNodeContents(field.querySelector('b'));
                        selection.removeAllRanges();
                        selection.addRange(range);
                    }
                    edits = 0;
                }
                """) { _, error in
                self.writeState(command, webValue: error?.localizedDescription ?? "")
            }
            return
        case "switchExplainTab":
            webWindow.contentView = alternateTab
            NSApp.activate(ignoringOtherApps: true)
            webWindow.makeKeyAndOrderFront(nil)
            webWindow.makeFirstResponder(alternateTab)
            alternateTab.evaluateJavaScript("""
                const field = document.getElementById('editor');
                field.focus();
                field.setSelectionRange(\(range.location), \(NSMaxRange(range)));
                """) { _, error in self.writeState(command, webValue: error?.localizedDescription ?? "") }
            return
        case "undoWeb":
            webView.evaluateJavaScript("document.execCommand('undo')") { _, _ in self.reportWebState(command) }
            return
        case "first":
            first.currentEditor()?.inputContext?.discardMarkedText()
            window.makeFirstResponder(nil)
            first.stringValue = sample
            select(in: first, range: range)
            shortcutKeys = ""
        case "second": second.stringValue = sample; select(in: second, range: range)
        case "multiline": multiline.string = sample; select(in: multiline, range: range)
        case "readonly": select(in: readonly, range: range)
        case "republishReadonly":
            select(in: readonly, range: (sample as NSString).range(of: "目标"))
        case "password": select(in: password, range: NSRange(location: 0, length: 3))
        case "move": select(in: first, range: (sample as NSString).range(of: "目标"))
        case "editAround":
            first.stringValue = sample.replacingOccurrences(of: "开头", with: "另文")
            select(in: first, range: range)
        case "quit": NSApp.terminate(nil)
        default: break
        }
        if webField != nil { reportWebState(command) } else { writeState(command) }
    }

    func reportWebState(_ command: String) {
        guard let webField else { return }
        webView.evaluateJavaScript("(() => { const el = document.getElementById('\(webField)'); return {value: el.value ?? el.textContent, bold: el.querySelector('b')?.textContent, edits} })()") { value, _ in
            let field = value as? [String: Any]
            self.writeState(command, webValue: field?["value"] as? String ?? "", edits: field?["edits"] as? Int ?? 0, bold: field?["bold"] as? String)
        }
    }

    func writeState(_ command: String, webValue: String = "", edits: Int = 0, bold: String? = nil) {
        var state = ["command": command, "first": first.currentEditor()?.string ?? first.stringValue, "second": second.stringValue,
                     "multiline": multiline.string, "readonly": readonly.string, "edits": String(edits),
                     "shortcutKeys": shortcutKeys, "hasMarkedText": String(composing.hasMarkedText()),
                     "proofreadDraft": composing.string]
        state["bold"] = bold
        if let webField { state[webField] = webValue }
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: report, options: .atomic) }
    }

    static func main() {
        let app = FocusFixtureApplication.shared
        app.setActivationPolicy(.regular)
        let host = InputFieldHostApp(report: URL(fileURLWithPath: CommandLine.arguments[1]))
        host.handle("ready")
        DispatchQueue.global().async {
            while let command = readLine() {
                DispatchQueue.main.async { host.handle(command) }
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        app.run()
    }
}
