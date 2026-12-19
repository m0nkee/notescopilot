import AppKit

private let stockService = "Convert Text to Full Width"
private let stringType = NSPasteboard.PasteboardType("NSStringPboardType")
private let richType = NSPasteboard.PasteboardType("NeXT Rich Text Format v1.0 pasteboard type")
private let originalWord = "abc"
private let resultWord = "ａｂｃ"

@MainActor
private func installServicesMenu() -> NSMenu {
    let main = NSMenu()
    let app = NSMenu()
    let services = NSMenu(title: "Services")
    main.addItem(withTitle: "AppKit Services Probe", action: nil, keyEquivalent: "").submenu = app
    app.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = services
    let edit = NSMenu(title: "Edit")
    main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
    edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
    NSApp.mainMenu = main
    NSApp.servicesMenu = services
    NSApp.registerServicesMenuSendTypes([stringType, richType], returnTypes: [stringType, richType])
    return services
}

@MainActor
private func trace(_ step: String) {
    print(String(format: "%.6f %@", ProcessInfo.processInfo.systemUptime, step))
    fflush(stdout)
}

private final class Editor: NSTextView {
    let history = UndoManager()
    var exports = 0
    var imports = 0
    var changes = 0

    override var undoManager: UndoManager? { history }

    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        exports += 1
        trace("send \(selectedRange()) types \(types.map(\.rawValue))")
        return super.writeSelection(to: board, types: types)
    }

    override func readSelection(from board: NSPasteboard) -> Bool {
        imports += 1
        trace("receive \(selectedRange()) types \(board.types?.map(\.rawValue) ?? [])")
        return super.readSelection(from: board)
    }

    override func didChangeText() {
        super.didChangeText()
        changes += 1
        trace("changed \(string.debugDescription)")
    }
}

@MainActor
private struct Draft {
    let window: NSWindow
    let editor: Editor
    let body: NSAttributedString
    let first: NSRange
    let second: NSRange

    init(title: String) {
        let frame = NSRect(x: 0, y: 0, width: 480, height: 180)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        editor = Editor(frame: frame)
        editor.isRichText = true
        editor.allowsUndo = true
        window.contentView = editor
        window.makeFirstResponder(editor)

        let example = NSMutableAttributedString(string: "头😀abc｜abc尾\n外部段落",
                                                attributes: [.font: NSFont.systemFont(ofSize: 15)])
        let whole = example.string as NSString
        let first = whole.range(of: originalWord)
        let second = whole.range(of: originalWord, options: .backwards)
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 15), .underlineStyle: 1]
        example.addAttributes(style, range: first)
        example.addAttributes(style, range: second)
        example.addAttribute(.link, value: URL(string: "https://example.invalid")!, range: NSRange(location: 0, length: 1))
        let attachment = NSTextAttachment()
        attachment.fileWrapper = FileWrapper(regularFileWithContents: Data("synthetic attachment".utf8))
        example.append(NSAttributedString(attachment: attachment))
        body = NSAttributedString(attributedString: example)
        self.first = first
        self.second = second
        editor.textStorage?.setAttributedString(body)
        editor.setSelectedRange(first)
        editor.history.removeAllActions()
    }

    var offscreen: Bool { !window.isVisible && !window.isKeyWindow }
    var unchanged: Bool { editor.attributedString().isEqual(to: body) }

    func replacement(_ range: NSRange, with value: String) -> String {
        (body.string as NSString).replacingCharacters(in: range, with: value)
    }

    func close() {
        window.close()
        trace("closed \(window.title) hidden=\(offscreen)")
    }
}

@MainActor
private func payload(_ board: NSPasteboard) -> [[String: Data]] {
    (board.pasteboardItems ?? []).map { item in
        Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
            item.data(forType: type).map { (type.rawValue, $0) }
        })
    }
}

@MainActor
private final class Probe {
    private var failures = 0

    func expect(_ label: String, _ condition: Bool) {
        if !condition { failures += 1 }
        trace("\(condition ? "PASS" : "FAIL") \(label)")
    }

    func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04)) }

    func hiddenRequestorAndPayload() {
        let draft = Draft(title: "Identity")
        let other = Draft(title: "Another document")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); draft.close(); other.close() }
        let edit = draft.editor
        expect("native rich send and return accepted with a selection",
               (edit.validRequestor(forSendType: richType, returnType: richType) as? NSTextView) === edit)
        expect("native plain send and return accepted with a selection",
               (edit.validRequestor(forSendType: stringType, returnType: stringType) as? NSTextView) === edit)

        let menu = installServicesMenu()
        menu.update()
        trace("hidden Services menu items=\(menu.items.count) stock enabled=\(NSShowsServicesMenuItem(stockService))")

        func export(_ editor: Editor) -> [[String: Data]] {
            board.clearContents()
            guard editor.writeSelection(to: board, types: [richType, stringType]) else { return [] }
            return payload(board)
        }
        let first = export(edit)
        edit.setSelectedRange(draft.second)
        let second = export(edit)
        let otherWindow = export(other.editor)
        expect("two positions and another window export identical complete nonempty data", !first.isEmpty && first == second && first == otherWindow)
        edit.setSelectedRange(NSRange(location: draft.first.location, length: 0))
        expect("caret rejects combined send and return", edit.validRequestor(forSendType: stringType, returnType: stringType) == nil)
        expect("caret permits return only", (edit.validRequestor(forSendType: nil, returnType: stringType) as? NSTextView) === edit)
        edit.isEditable = false
        expect("read-only requestor rejects return", edit.validRequestor(forSendType: nil, returnType: stringType) == nil)
        expect("identity probes leave both drafts unchanged and hidden", draft.unchanged && other.unchanged && draft.offscreen && other.offscreen)
    }

    func stockTransport() {
        let draft = Draft(title: "Real service, native import")
        let edit = draft.editor
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); draft.close() }
        let exports = edit.writeSelection(to: board, types: [richType, stringType])
        trace("stock call begins")
        let transported = exports && NSPerformService(stockService, board)
        trace("stock call returned \(transported) with \(board.string(forType: .string)?.debugDescription ?? "nil")")
        expect("actual stock service returned text and rich data", transported && board.string(forType: .string) == resultWord && board.data(forType: .rtf) != nil)
        expect("NSPerformService only updates its pasteboard", draft.unchanged && edit.imports == 0 && !edit.history.canUndo)
        if transported {
            // NSPerformService does not connect the board back to a requestor.
            expect("one native manual import succeeds", edit.readSelection(from: board))
            expect("one edit, target and UTF-16 caret", edit.exports == 1 && edit.imports == 1 && edit.changes == 1 &&
                   edit.string == draft.replacement(draft.first, with: resultWord) &&
                   edit.selectedRange() == NSRange(location: NSMaxRange(draft.first), length: 0))
            let styled = NSMutableAttributedString(attributedString: draft.body)
            styled.replaceCharacters(in: draft.first, with: resultWord)
            let actual = edit.attributedString()
            trace("exact attributed equality after stock return \(actual.isEqual(to: styled))")
            for index in 0..<min(actual.length, styled.length) {
                let before = styled.attributes(at: index, effectiveRange: nil) as NSDictionary
                let after = actual.attributes(at: index, effectiveRange: nil) as NSDictionary
                if !before.isEqual(after) {
                    let keys = Set(styled.attributes(at: index, effectiveRange: nil).keys)
                        .union(actual.attributes(at: index, effectiveRange: nil).keys)
                    let different = keys.filter { key in
                        (before[key] as? NSObject) != (after[key] as? NSObject)
                    }.map(\.rawValue).sorted()
                    trace("attribute differences at UTF-16 \(index) \(different)")
                }
            }
            let font = actual.attribute(.font, at: draft.first.location, effectiveRange: nil) as? NSFont
            let underline = actual.attribute(.underlineStyle, at: draft.first.location, effectiveRange: nil) as? Int
            let sourceFont = draft.body.attribute(.font, at: draft.first.location, effectiveRange: nil) as? NSFont
            trace("stock running font \(sourceFont?.fontName ?? "nil") -> \(font?.fontName ?? "nil") underlined=\(underline == 1)")
            let prefix = NSRange(location: 0, length: draft.first.location)
            let suffix = NSRange(location: NSMaxRange(draft.first), length: styled.length - NSMaxRange(draft.first))
            expect("stock import preserves attributes outside the replacement",
                   actual.attributedSubstring(from: prefix).isEqual(to: styled.attributedSubstring(from: prefix)) &&
                   actual.attributedSubstring(from: suffix).isEqual(to: styled.attributedSubstring(from: suffix)))
            settle()
            expect("native undo available", edit.history.canUndo)
            if edit.history.canUndo { edit.history.undo() }
            expect("one native undo restores text and attributes", draft.unchanged && !edit.history.canUndo)
        }
        expect("stock transport kept fixture offscreen", draft.offscreen && !NSApp.isActive)
    }

    func nativeBoundary(_ action: String) {
        let draft = Draft(title: action)
        let other = Draft(title: "Other – \(action)")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); draft.close(); other.close() }
        let edit = draft.editor
        expect("\(action) exported source", edit.writeSelection(to: board, types: [richType, stringType]))
        let alternate = Editor(frame: edit.frame)
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in
            MainActor.assumeIsolated {
                trace("\(action) scheduled native mutation")
                switch action {
                case "move": edit.setSelectedRange(draft.second)
                case "switch":
                    edit.addSubview(alternate)
                    draft.window.makeFirstResponder(alternate)
                    other.editor.moveToEndOfDocument(nil)
                    other.editor.insertText("用户另窗输入", replacementRange: other.editor.selectedRange())
                case "edit":
                    edit.insertText("xyz", replacementRange: draft.first)
                    edit.setSelectedRange(draft.first)
                default: break
                }
            }
        }
        if ["move", "switch", "edit"].contains(action) { RunLoop.main.add(timer, forMode: .common) }
        defer { timer.invalidate() }
        trace("\(action) stock call begins")
        let transported = NSPerformService(stockService, board)
        expect("\(action) stock call returned", transported)
        guard transported else { return }

        switch action {
        case "move":
            expect("selection moved while the stock call was pending", edit.selectedRange() == draft.second)
            expect("later selection takes the native result", edit.selectedRange() == draft.second && edit.readSelection(from: board) &&
                   edit.string == draft.replacement(draft.second, with: resultWord) && edit.changes == 1)
        case "switch":
            expect("first responder changed and other window edited while stock call was pending",
                   draft.window.firstResponder === alternate && other.editor.string == other.body.string + "用户另窗输入")
            expect("delivery to the original object still edits it", draft.window.firstResponder === alternate &&
                   edit.readSelection(from: board) && edit.string == draft.replacement(draft.first, with: resultWord))
        case "edit":
            expect("original changed to equal-length text while transport was pending",
                   edit.string == draft.replacement(draft.first, with: "xyz") && edit.selectedRange() == draft.first)
            settle()
            expect("manual delivery would overwrite edited source", edit.string == draft.replacement(draft.first, with: "xyz") &&
                   edit.readSelection(from: board) && edit.string == draft.replacement(draft.first, with: resultWord))
        case "append":
            let appended = NSMutableAttributedString(attributedString: draft.body.attributedSubstring(from: draft.first))
            appended.append(NSAttributedString(string: resultWord, attributes: appended.attributes(at: 0, effectiveRange: nil)))
            guard let encoded = try? appended.data(from: NSRange(location: 0, length: appended.length),
                                                  documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) else {
                expect("synthetic append encodes", false)
                return
            }
            board.clearContents()
            board.setData(encoded, forType: .rtf)
            expect("synthetic rich return rewrites selection as source plus suffix", edit.readSelection(from: board) &&
                   edit.string == draft.replacement(draft.first, with: originalWord + resultWord) &&
                   edit.selectedRange().location == NSMaxRange(draft.first) + (resultWord as NSString).length)
            let actual = edit.attributedString().attributedSubstring(from: draft.first)
            trace("append source styles equal after RTF round-trip \(actual.isEqual(to: draft.body.attributedSubstring(from: draft.first)))")
        case "caret":
            edit.setSelectedRange(NSRange(location: NSMaxRange(draft.first), length: 0))
            expect("native manual import inserts at a caret", edit.readSelection(from: board) &&
                   edit.string == draft.replacement(draft.first, with: originalWord + resultWord))
        default:
            expect("unknown boundary test", false)
        }
        settle()
        if edit.history.canUndo { edit.history.undo() }
        switch action {
        case "switch":
            expect("one native undo restores original object and leaves other user's edit",
                   draft.unchanged && !edit.history.canUndo && other.editor.string == other.body.string + "用户另窗输入")
        case "edit":
            expect("one native undo retains the user's intervening edit", edit.string == draft.replacement(draft.first, with: "xyz"))
        default:
            expect("\(action) one native undo restores source and leaves second draft intact", draft.unchanged && other.unchanged && !edit.history.canUndo)
        }
    }

    func lateResult() {
        let draft = Draft(title: "Local deadline control")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); draft.close() }
        expect("deadline control exported selection", draft.editor.writeSelection(to: board, types: [richType, stringType]))
        let deadline = ProcessInfo.processInfo.systemUptime + 0.001
        trace("deadline stock call begins")
        let transported = NSPerformService(stockService, board)
        let now = ProcessInfo.processInfo.systemUptime
        trace("deadline stock call returned after \(now - deadline) seconds beyond fixture deadline")
        if transported && now <= deadline { _ = draft.editor.readSelection(from: board) }
        expect("actual remote reply arrived after the artificial deadline", transported && now > deadline && board.string(forType: .string) == resultWord)
        expect("caller-controlled late rejection kept original body, attributes, selection and undo",
               draft.unchanged && draft.editor.selectedRange() == draft.first && draft.editor.imports == 0 && !draft.editor.history.canUndo)
    }

    func unavailable() {
        let draft = Draft(title: "Unavailable service")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); draft.close() }
        expect("unavailable service exported selection", draft.editor.writeSelection(to: board, types: [richType, stringType]))
        let original = payload(board)
        expect("real service lookup refuses unknown item", !NSPerformService("Missing \(UUID().uuidString)", board))
        expect("refusal leaves text, styles, selection, undo and board unchanged", draft.unchanged &&
               draft.editor.selectedRange() == draft.first && !draft.editor.history.canUndo &&
               draft.editor.imports == 0 && payload(board) == original)
    }

    func run() -> Int32 {
        hiddenRequestorAndPayload()
        stockTransport()
        for action in ["move", "switch", "edit", "append", "caret"] { nativeBoundary(action) }
        lateResult()
        unavailable()
        expect("no app activation or remaining visible window", !NSApp.isActive && !NSApp.windows.contains(where: \.isVisible))
        return failures == 0 ? 0 : 1
    }
}

@MainActor
private final class StockMenuLab: NSObject, NSWindowDelegate {
    let draft = Draft(title: "Services Probe – Synthetic Draft")

    func run() {
        _ = installServicesMenu()
        NSApp.finishLaunching()
        draft.window.delegate = self
        draft.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        trace("visible opt-in: use the existing Convert Text to Full Width service, then Edit > Undo")
        NSApp.run()
    }

    func windowWillClose(_ notification: Notification) {
        trace("closed visible synthetic draft, exports=\(draft.editor.exports), imports=\(draft.editor.imports), matches original=\(draft.unchanged)")
        NSApp.terminate(nil)
    }
}

@main
struct Main {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments == [CommandLine.arguments[0], "--foreground-stock-menu"] {
            guard app.setActivationPolicy(.regular) || app.activationPolicy() == .regular else { exit(2) }
            let lab = StockMenuLab()
            withExtendedLifetime(lab) { lab.run() }
            return
        }
        _ = app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited, !app.isActive else { exit(2) }
        app.finishLaunching()
        exit(Probe().run())
    }
}
