import AppKit
import Carbon

@MainActor
enum DraftFixture {
    static weak var keyWindow: SelectionKeyPanel?
    static var now: TimeInterval = 0
    static var native = [UInt16]()
    static var complete: CheckedContinuation<Void, Never>?
    static var pauseAnalysis = false

    static func edits(_ sentence: String) async -> [ProofreadEdit] {
        if pauseAnalysis { await withCheckedContinuation { complete = $0 } }
        let range = (sentence as NSString).range(of: "留成")
        return range.location == NSNotFound ? [] : [
            ProofreadEdit(old: "留成", new: "流程安排", range: range, confidence: 1, source: "isolated fixture")
        ]
    }

    static func deliverNative(_ event: NSEvent, to window: SelectionKeyPanel) {
        guard event.type == .keyDown, let editor = window.firstResponder as? NSTextView else { return }
        native.append(event.keyCode)
        let undo = editor.undoManager
        undo?.beginUndoGrouping()
        defer { undo?.endUndoGrouping() }
        if event.keyCode == UInt16(kVK_Tab) {
            editor.insertTab(nil)
        } else if event.keyCode == UInt16(kVK_ANSI_X) {
            editor.insertText("x", replacementRange: editor.selectedRange())
        }
    }
}

@MainActor
private final class DraftTrial {
    static let body = "前缀😀审批留成尾部。"
    let label: String
    let model = SelectionAIPanel()
    let panel: SelectionKeyPanel
    let editor: NSTextView
    let word: NSRange
    let original: NSAttributedString
    var draft: ResultDraftProofreading { model.draftProofreading }
    var errors = [String]()

    init?(_ label: String, selectWord: Bool = false) {
        self.label = label
        DraftFixture.now = 0
        DraftFixture.native = []
        DraftFixture.pauseAnalysis = false
        let model = self.model
        var mounted: SelectionKeyPanel?
        model.presentOffscreen = { mounted = $0 }
        model.openDraftOracle(Self.body)
        model.presentOffscreen = { _ in }
        guard let panel = mounted, let editor = panel.resultEditor, let storage = editor.textStorage else {
            for window in NSApp.windows { window.close() }
            return nil
        }
        self.panel = panel
        self.editor = editor
        panel.identifier = NSUserInterfaceItemIdentifier("isolated-result-draft-\(UUID())")
        DraftFixture.keyWindow = panel
        word = (Self.body as NSString).range(of: "留成")
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: word)
        storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: word)
        storage.addAttribute(.link, value: URL(string: "https://fixture.invalid/draft")!, range: NSRange(location: 0, length: 2))
        original = NSAttributedString(attributedString: storage)
        panel.makeFirstResponder(editor)
        editor.setSelectedRange(selectWord ? word : NSRange(location: storage.length - 1, length: 0))
        editor.undoManager?.removeAllActions()
        editor.undoManager?.groupsByEvent = false
    }

    func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
        if !condition() { errors.append(reason) }
    }

    func ready() async -> ResultDraftProofreading.Suggestion? {
        model.checkResultDraft()
        await settle()
        let suggestion = draft.suggestions.first
        check(suggestion?.range == word, "real editor could not bind its draft suggestion")
        return suggestion
    }

    func settle() async {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }

    func key(_ code: Int, _ character: String, modifiers: NSEvent.ModifierFlags = [], repeats: Bool = false) {
        let events: [(NSEvent.EventType, Bool)] = repeats ? [(.keyDown, false), (.keyDown, true), (.keyUp, false)]
            : [(.keyDown, false), (.keyUp, false)]
        for (type, repeated) in events {
            panel.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil, characters: character,
                                            charactersIgnoringModifiers: character, isARepeat: repeated, keyCode: UInt16(code))!)
        }
    }

    func verify(_ range: NSRange, selection: NSRange, style: [NSAttributedString.Key: Any]) async {
        let expected = NSMutableAttributedString(attributedString: original)
        expected.replaceCharacters(in: range, with: NSAttributedString(string: "流程安排", attributes: style))
        check(editor.attributedString().isEqual(to: expected), "commit altered formatting, prefix, suffix, or the target")
        check(editor.selectedRange() == selection, "caret or selected original changed unexpectedly")
        await settle()
        check(model.result.utf16.elementsEqual(expected.string.utf16), "commit missed the real draft model")
        check(editor.undoManager?.canUndo == true, "native editor has no Undo")
        editor.undoManager?.undo()
        await settle()
        check(editor.attributedString().isEqual(to: original), "one Undo did not restore the body and formatting")
        check(model.result.utf16.elementsEqual(original.string.utf16), "one Undo did not restore the draft model: \(model.result)")
        check(editor.undoManager?.canUndo == false, "commit left more than one undo step")
        editor.undoManager?.redo()
        await settle()
        check(editor.attributedString().isEqual(to: expected) && model.result == expected.string, "native Redo left the editor and draft out of sync")
        editor.undoManager?.undo()
        await settle()
    }

    func refused(_ suggestion: ResultDraftProofreading.Suggestion, action: ResultDraftProofreading.Action = .replace) {
        let body = NSAttributedString(attributedString: editor.attributedString())
        let selection = editor.selectedRange()
        let undo = editor.undoManager?.canUndo
        check(!draft.apply(action, to: suggestion.id), "invalid ticket committed")
        check(editor.attributedString().isEqual(to: body) && editor.selectedRange() == selection &&
              editor.undoManager?.canUndo == undo, "refusal changed attributed text, selection, or undo")
    }

    func finish() -> Bool {
        let result = model.result
        model.hide()
        let windows = NSApp.windows
        check(!NSApp.isActive && windows.allSatisfy { !$0.isVisible && !$0.isKeyWindow }, "an isolated window was shown")
        let ids = windows.map { window -> String in
            if window.identifier == nil { window.identifier = NSUserInterfaceItemIdentifier("isolated-draft-\(UUID())") }
            window.close()
            return window.identifier!.rawValue
        }
        check(windows.allSatisfy { !$0.isVisible && !$0.isMainWindow && !$0.isKeyWindow }, "a test window remained active")
        let row: [String: Any] = ["case": label, "passed": errors.isEmpty, "errors": errors, "windows_closed": ids,
                                  "draft": result, "native_keys": DraftFixture.native]
        print("RESULT " + String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
        return errors.isEmpty
    }
}

@main @MainActor
private struct DraftOracle {
    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var passed = true
        func run(_ label: String, selected: Bool = false, _ test: (DraftTrial) async -> Void) async {
            guard let trial = DraftTrial(label, selectWord: selected) else {
                print("RESULT {\"case\":\"\(label)\",\"passed\":false,\"errors\":[\"SwiftUI draft editor did not mount\"]}")
                passed = false
                return
            }
            await test(trial)
            passed = trial.finish() && passed
        }

        await run("owned-caret-insert") { t in
            guard await t.ready() != nil else { return }
            let span = t.editor.selectedRange()
            let style = t.editor.typingAttributes.filter { $0.key != .attachment }
            t.key(kVK_ANSI_I, "i", modifiers: ResultWriteAction.eventModifiers)
            await t.verify(span, selection: NSRange(location: span.location + 4, length: 0), style: style)
            t.check(DraftFixture.native.isEmpty, "editing shortcut went to plain typing")
        }
        await run("owned-selection-append", selected: true) { t in
            guard await t.ready() != nil else { return }
            let span = NSRange(location: NSMaxRange(t.word), length: 0)
            let style = t.original.attributes(at: span.location - 1, effectiveRange: nil)
            t.key(kVK_ANSI_A, "a", modifiers: ResultWriteAction.eventModifiers)
            await t.verify(span, selection: t.word, style: style)
        }
        await run("owned-exact-selection-replace", selected: true) { t in
            guard let edit = await t.ready() else { return }
            t.check(t.draft.apply(.replace, to: edit.id), "visible Apply action rejected exact selection")
            let end = NSRange(location: t.word.location + 4, length: 0)
            await t.verify(t.word, selection: end, style: t.original.attributes(at: t.word.location, effectiveRange: nil))
        }
        await run("owned-replace-shortcut", selected: true) { t in
            guard await t.ready() != nil else { return }
            t.key(kVK_ANSI_R, "r", modifiers: ResultWriteAction.eventModifiers)
            let end = NSRange(location: t.word.location + 4, length: 0)
            await t.verify(t.word, selection: end, style: t.original.attributes(at: t.word.location, effectiveRange: nil))
        }
        await run("owned-hovered-tab-and-repeats") { t in
            guard let edit = await t.ready() else { return }
            let caret = t.editor.selectedRange()
            t.draft.hover(edit.id, entered: true)
            t.check(t.draft.offersTab(edit), "hover row did not advertise Tab")
            t.key(kVK_Tab, "\t", repeats: true)
            await t.verify(t.word, selection: NSRange(location: caret.location + 2, length: 0),
                           style: t.original.attributes(at: t.word.location, effectiveRange: nil))
            t.check(DraftFixture.native.isEmpty, "Tab repeated the edit or reached native input")
            t.key(kVK_Tab, "\t")
            t.check(DraftFixture.native == [UInt16(kVK_Tab)], "separate native Tab was consumed")
        }
        await run("owned-unhovered-tab-and-typing") { t in
            guard let edit = await t.ready() else { return }
            t.refused(edit)
            t.key(kVK_ANSI_X, "x")
            t.key(kVK_Tab, "\t")
            t.check(DraftFixture.native == [UInt16(kVK_ANSI_X), UInt16(kVK_Tab)] && t.editor.string.contains("x"),
                    "ordinary editor typing or Tab did not reach AppKit")
            t.refused(edit, action: .insert)
        }
        await run("owned-mixed-format-replacement-refused", selected: true) { t in
            t.editor.textStorage?.addAttribute(.foregroundColor, value: NSColor.blue,
                                               range: NSRange(location: t.word.location, length: 1))
            guard let edit = await t.ready() else { return }
            t.draft.hover(edit.id, entered: true)
            t.check(!t.draft.offersTab(edit), "mixed-format correction advertised a write")
            t.refused(edit)
        }
        for reason in ["expired", "reselected", "refocused", "window-switch", "edited-and-restored", "ime"] {
            await run("owned-\(reason)", selected: true) { t in
                guard let edit = await t.ready() else { return }
                var other: NSWindow?
                switch reason {
                case "expired": DraftFixture.now = 35
                case "reselected":
                    t.editor.setSelectedRange(NSRange(location: 0, length: 0))
                    t.editor.setSelectedRange(t.word)
                case "refocused":
                    t.panel.makeFirstResponder(nil)
                    t.panel.makeFirstResponder(t.editor)
                case "window-switch":
                    let peer = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
                    other = peer
                    peer.isReleasedWhenClosed = false
                    peer.identifier = NSUserInterfaceItemIdentifier("isolated-peer-\(UUID())")
                    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: t.panel)
                    DraftFixture.keyWindow = nil
                    t.refused(edit)
                    DraftFixture.keyWindow = t.panel
                case "edited-and-restored":
                    t.editor.textStorage?.replaceCharacters(in: t.word, with: "文本")
                    t.editor.textStorage?.setAttributedString(t.original)
                case "ime":
                    t.editor.undoManager?.beginUndoGrouping()
                    t.editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: t.word)
                    t.editor.undoManager?.endUndoGrouping()
                    t.check(t.editor.hasMarkedText(), "fixture did not enter composition")
                default: break
                }
                t.refused(edit)
                withExtendedLifetime(other) {}
            }
        }
        await run("owned-delayed-model-after-new-selection", selected: true) { t in
            DraftFixture.pauseAnalysis = true
            t.model.checkResultDraft()
            await t.settle()
            let pending = DraftFixture.complete
            t.check(pending != nil, "fixture did not await the model")
            t.editor.setSelectedRange(NSRange(location: 0, length: 0))
            t.editor.setSelectedRange(t.word)
            DraftFixture.complete = nil
            pending?.resume()
            await t.settle()
            t.check(t.draft.suggestions.isEmpty && t.editor.attributedString().isEqual(to: t.original),
                    "late analysis armed a stale edit")
        }
        exit(passed ? 0 : 1)
    }
}
