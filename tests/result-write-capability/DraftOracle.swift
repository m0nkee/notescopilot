import AppKit
import Carbon
import SwiftUI

@MainActor
enum DraftFixture {
    static weak var keyWindow: SelectionKeyPanel?
    static var now: TimeInterval = 0
    static var native = [UInt16]()
    static var complete: CheckedContinuation<Void, Never>?
    static var pauseAnalysis = false
    static let usesRealModel = ProcessInfo.processInfo.environment["NC_DRAFT_TEST_REAL_MODEL"] == "1"

    static var bounds = [String: Bounds.View]()
    static var mouseLocation = NSPoint(x: -1, y: -1)
    struct Bounds: NSViewRepresentable {
        let id: String
        final class View: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
        func makeNSView(context: Context) -> View { View() }
        func updateNSView(_ view: View, context: Context) { DraftFixture.bounds[id] = view }
    }

    static func edits(_ sentence: String) async -> [ProofreadEdit] {
        if pauseAnalysis { await withCheckedContinuation { complete = $0 } }
        #if DRAFT_GESTURES
        let typo = (sentence as NSString).range(of: "新情")
        if typo.location != NSNotFound {
            return [ProofreadEdit(old: "新", new: "心", range: NSRange(location: typo.location, length: 1),
                                  confidence: 1, source: "isolated fixture")]
        }
        #endif
        let range = (sentence as NSString).range(of: "留成")
        return range.location == NSNotFound ? [] : [
            ProofreadEdit(old: "留成", new: sentence == "审批留成需要重新确认。" ? "流程" : "流程安排",
                          range: range, confidence: 1, source: "isolated fixture")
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
final class DraftTrial {
    static let body = "前缀😀审批留成尾部。"
    let label: String
    let model = SelectionAIPanel()
    let panel: SelectionKeyPanel
    let editor: NSTextView
    let word: NSRange
    private(set) var original: NSAttributedString
    var draft: ResultDraftProofreading { model.draftProofreading }
    var errors = [String]()

    init?(_ label: String, selectWord: Bool = false, body: String? = nil, token: String = "留成") {
        self.label = label
        DraftFixture.now = 0
        DraftFixture.native = []
        DraftFixture.pauseAnalysis = false
        DraftFixture.bounds.removeAll()
        DraftFixture.mouseLocation = NSPoint(x: -1, y: -1)
        let model = self.model
        let body = body ?? Self.body
        var mounted: SelectionKeyPanel?
        model.presentOffscreen = { mounted = $0 }
        model.openDraftOracle(body)
        model.presentOffscreen = { _ in }
        guard let panel = mounted, let editor = panel.resultEditor, let storage = editor.textStorage else {
            for window in NSApp.windows { window.close() }
            return nil
        }
        self.panel = panel
        self.editor = editor
        panel.identifier = NSUserInterfaceItemIdentifier("isolated-result-draft-\(UUID())")
        DraftFixture.keyWindow = panel
        word = (body as NSString).range(of: token, options: .backwards)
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

    func locate(_ title: String) -> NSRect? {
        _ = panel.resultEditor
        guard let view = DraftFixture.bounds[title], view.window === panel else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    func move(to title: String) {
        guard let frame = locate(title), !frame.isEmpty else {
            errors.append("missing hover row: \(title)")
            return
        }
        let point = NSPoint(x: frame.midX, y: frame.midY)
        DraftFixture.mouseLocation = point
        panel.sendEvent(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 0, pressure: 0)!)
    }

    #if DRAFT_GESTURES
    func mouse(_ type: NSEvent.EventType, at point: NSPoint) {
        DraftFixture.mouseLocation = point
        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                       pressure: type == .leftMouseDown ? 1 : 0)!
        panel.sendEvent(event)
    }

    func scroll() {
        let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                             wheel1: -16, wheel2: 0, wheel3: 0)!
        panel.sendEvent(NSEvent(cgEvent: scroll)!)
    }

    func click(_ title: String) async -> NSPoint? {
        guard let frame = locate(title), !frame.isEmpty else {
            errors.append("missing button bounds: \(title)")
            return nil
        }
        let point = NSPoint(x: frame.midX, y: frame.midY)
        guard panel.contentView?.hitTest(point) != nil else {
            errors.append("button does not hit-test: \(title)")
            return nil
        }
        print("CLICK \(title) \(point) window=\(panel.windowNumber)")
        mouse(.mouseMoved, at: point)
        mouse(.leftMouseDown, at: point)
        await settle()
        mouse(.leftMouseUp, at: point)
        await settle()
        return point
    }

    func clickCheck() async -> (ResultDraftProofreading.Suggestion, NSPoint)? {
        guard let point = await click("check") else { return nil }
        let until = ProcessInfo.processInfo.systemUptime + (DraftFixture.usesRealModel ? 12 : 1)
        while draft.suggestions.isEmpty && ProcessInfo.processInfo.systemUptime < until { await settle() }
        guard let suggestion = draft.suggestions.first else {
            errors.append("the check button produced no suggestion: \(draft.status)")
            return nil
        }
        _ = panel.resultEditor
        check(suggestion.range == word, "the check button bound a different occurrence")
        print("SUGGESTION \(suggestion.edit.old) → \(suggestion.edit.new) \(suggestion.range) \(suggestion.edit.source)")
        return (suggestion, point)
    }

    func stableSelection(_ selection: NSRange) async {
        for _ in 0..<4 { await settle() }
        _ = panel.resultEditor
        editor.setSelectedRange(selection)
        await settle()
        original = NSAttributedString(attributedString: editor.attributedString())
        editor.undoManager?.removeAllActions()
    }

    func configureOffscreen() {
        panel.setContentSize(NSSize(width: 575, height: 490))
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        panel.setFrameOrigin(NSPoint(x: left - 1500, y: 0))
        panel.alphaValue = 0
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }), !NSApp.isActive else {
            errors.append("test panel is not outside all displays")
            return
        }
        panel.orderBack(nil)
        if NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) || NSApp.isActive {
            panel.orderOut(nil)
            errors.append("ordering the test panel changed desktop visibility")
        }
        panel.focusResultEditor()
        print("WINDOW \(panel.windowNumber) \(panel.frame) alpha=\(panel.alphaValue)")
    }
    #endif

    func key(_ code: Int, _ character: String, modifiers: NSEvent.ModifierFlags = [], repeats: Bool = false) {
        let events: [(NSEvent.EventType, Bool)] = repeats
            ? [(.keyDown, false)] + Array(repeating: (.keyDown, true), count: 4) + [(.keyUp, false)]
            : [(.keyDown, false), (.keyUp, false)]
        for (type, repeated) in events {
            panel.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil, characters: character,
                                            charactersIgnoringModifiers: character, isARepeat: repeated, keyCode: UInt16(code))!)
        }
    }

    func verify(_ range: NSRange, selection: NSRange, style: [NSAttributedString.Key: Any],
                replacement: String = "流程安排") async {
        let expected = NSMutableAttributedString(attributedString: original)
        expected.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: style))
        await settle()
        check(editor.attributedString().isEqual(to: expected), "commit altered formatting, prefix, suffix, or the target")
        check(editor.selectedRange() == selection, "caret or selected original changed unexpectedly")
        check(model.result.utf16.elementsEqual(expected.string.utf16), "commit missed the real draft model")
        check(editor.undoManager?.canUndo == true, "native editor has no Undo")
        if editor.undoManager?.canUndo == true { editor.undoManager?.undo() }
        await settle()
        check(editor.attributedString().isEqual(to: original), "one Undo did not restore the body and formatting")
        check(model.result.utf16.elementsEqual(original.string.utf16), "one Undo did not restore the draft model: \(model.result)")
        check(editor.undoManager?.canUndo == false, "commit left more than one undo step")
        if editor.undoManager?.canRedo == true { editor.undoManager?.redo() }
        await settle()
        check(editor.attributedString().isEqual(to: expected) && model.result == expected.string, "native Redo left the editor and draft out of sync")
        if editor.undoManager?.canUndo == true { editor.undoManager?.undo() }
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
        #if DRAFT_GESTURES
        panel.orderOut(nil)
        #endif
        DraftFixture.keyWindow = nil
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
    #if DRAFT_GESTURES
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Task { await runGestures() }
        NSApp.run()
    }

    static func runGestures() async {
        guard FileManager.default.homeDirectoryForCurrentUser.path == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
            print("isolated home unavailable")
            exit(2)
        }
        let emoji = "👩🏽‍💻今天新情很好。"
        let repeated = "审批留成需要重新确认。审批留成需要重新确认。"
        var passed = true

        func run(_ name: String, selected: Bool, body: String, token: String,
                 _ test: (DraftTrial) async -> Void) async {
            guard let t = DraftTrial(name, selectWord: selected, body: body, token: token) else {
                print("RESULT {\"case\":\"\(name)\",\"passed\":false,\"errors\":[\"could not mount\"]}")
                passed = false
                return
            }
            t.configureOffscreen()
            await t.stableSelection(selected ? t.word : NSRange(location: 18, length: 0))
            if t.errors.isEmpty { await test(t) }
            passed = t.finish() && passed
        }

        for number in 1...2 {
            await run("button-replace-emoji-\(number)", selected: true, body: emoji, token: "新") { t in
                guard let (edit, _) = await t.clickCheck() else { return }
                t.check(t.word == NSRange(location: 9, length: 1) && edit.edit.new == "心", "unexpected UTF-16 correction")
                t.check(!DraftFixture.usesRealModel || edit.edit.source == "MacBERT", "expected a real MacBERT edit")
                t.check(t.panel.firstResponder === t.editor, "check button displaced the editor as first responder")
                guard await t.click("r") != nil else { return }
                t.check(t.panel.firstResponder === t.editor, "replace button displaced the editor as first responder")
                t.check(t.draft.suggestions.isEmpty, "successful button edit left the suggestion live")
                await t.verify(t.word, selection: NSRange(location: 10, length: 0),
                               style: t.original.attributes(at: 9, effectiveRange: nil), replacement: "心")
            }
        }
        await run("shortcut-replace-emoji", selected: true, body: emoji, token: "新") { t in
            guard await t.clickCheck() != nil else { return }
            t.key(kVK_ANSI_R, "r", modifiers: ResultWriteAction.eventModifiers)
            await t.verify(t.word, selection: NSRange(location: 10, length: 0),
                           style: t.original.attributes(at: 9, effectiveRange: nil), replacement: "心")
        }
        await run("button-veto-no-undo", selected: true, body: emoji, token: "新") { t in
            guard await t.clickCheck() != nil else { return }
            let originalDelegate = t.editor.delegate
            let veto = DraftEditVeto()
            t.editor.delegate = veto
            guard await t.click("r") != nil else { return }
            await t.settle()
            t.editor.delegate = originalDelegate
            print("VETO calls=\(veto.calls) text=\(t.editor.string) draft=\(t.model.result) selection=\(t.editor.selectedRange()) undo=\(t.editor.undoManager?.canUndo == true) redo=\(t.editor.undoManager?.canRedo == true)")
            t.check(veto.calls == 1, "AppKit did not consult the native text delegate")
            t.check(t.editor.attributedString().isEqual(to: t.original) && t.model.result == emoji &&
                    t.editor.selectedRange() == t.word && t.editor.undoManager?.canUndo == false &&
                    t.editor.undoManager?.canRedo == false, "delegate veto left a change or an undo step")
            t.check(t.draft.suggestions.count == 1, "delegate veto was treated as a successful correction")
        }
        await run("button-veto-preserves-existing-redo", selected: true, body: emoji, token: "新") { t in
            guard let undo = t.editor.undoManager else { return }
            undo.beginUndoGrouping()
            t.editor.insertText("x", replacementRange: NSRange(location: emoji.utf16.count, length: 0))
            undo.endUndoGrouping()
            undo.undo()
            await t.settle()
            t.check(undo.canRedo && !undo.canUndo && t.model.result == emoji, "the earlier user edit left no redo control")
            t.editor.setSelectedRange(t.word)
            guard await t.clickCheck() != nil else { return }
            let originalDelegate = t.editor.delegate
            let veto = DraftEditVeto()
            t.editor.delegate = veto
            guard await t.click("r") != nil else { return }
            t.editor.delegate = originalDelegate
            t.check(veto.calls == 1 && !undo.canUndo && undo.canRedo, "the refused edit changed the existing undo history")
            if undo.canRedo { undo.redo() }
            await t.settle()
            t.check(t.editor.string == emoji + "x" && t.model.result == t.editor.string,
                    "the earlier user edit no longer redoes")
        }
        await run("stationary-pointer-native-tab", selected: false, body: repeated, token: "留成") { t in
            guard let (edit, point) = await t.clickCheck() else { return }
            await t.settle()
            let coversPointer = t.locate("row")?.contains(point) == true
            print("STATIONARY point=\(point) row=\(String(describing: t.locate("row"))) covered=\(coversPointer)")
            t.check(coversPointer && DraftFixture.mouseLocation == point, "layout did not move the row under the fixed pointer")
            t.check(!t.draft.offersTab(edit) && t.locate("tab") == nil, "stationary pointer advertised Tab")
            t.key(kVK_Tab, "\t")
            await t.settle()
            let expected = (repeated as NSString).replacingCharacters(in: NSRange(location: 18, length: 0), with: "\t")
            t.check(DraftFixture.native == [UInt16(kVK_Tab)] && t.editor.string == expected &&
                    t.model.result == expected, "ordinary Tab replaced the second occurrence")
        }
        await run("active-hover-first-tab-repeats-and-next-native-tab", selected: false, body: repeated, token: "留成") { t in
            guard let (edit, _) = await t.clickCheck() else { return }
            t.mouse(.mouseMoved, at: NSPoint(x: 1, y: 1))
            t.move(to: "suggestion")
            await t.settle()
            t.check(t.draft.offersTab(edit) && t.locate("tab") != nil, "active move over the visible row did not advertise Tab")
            t.key(kVK_Tab, "\t", repeats: true)
            let expected = (repeated as NSString).replacingCharacters(in: t.word, with: edit.edit.new)
            await t.settle()
            t.check(t.editor.string == expected && t.model.result == expected && DraftFixture.native.isEmpty,
                    "held Tab did not replace exactly the second occurrence")
            t.key(kVK_Tab, "\t")
            await t.settle()
            t.check(DraftFixture.native == [UInt16(kVK_Tab)] && t.editor.string.contains("\t") &&
                    t.model.result == t.editor.string, "the next independent Tab did not reach the editor")
        }
        await run("layout-scroll-and-new-card-revoke-hover", selected: false, body: repeated, token: "留成") { t in
            guard let (edit, _) = await t.clickCheck() else { return }
            @MainActor func enter() async {
                t.mouse(.mouseMoved, at: NSPoint(x: 1, y: 1))
                t.move(to: "suggestion")
                await t.settle()
                t.check(t.draft.offersTab(edit), "control never authorized active pointer movement")
            }
            await enter()
            t.scroll()
            await t.settle()
            t.check(!t.draft.offersTab(edit) && t.locate("tab") == nil, "scroll kept the old Tab authorization")
            await enter()
            t.panel.setContentSize(NSSize(width: 595, height: 490))
            await t.settle()
            t.check(!t.draft.offersTab(edit) && t.locate("tab") == nil, "layout kept the old Tab authorization")
            await enter()
            // Refresh in place with the last mouse position held fixed.
            t.model.checkResultDraft()
            let until = ProcessInfo.processInfo.systemUptime + (DraftFixture.usesRealModel ? 12 : 1)
            while t.draft.suggestions.isEmpty && ProcessInfo.processInfo.systemUptime < until { await t.settle() }
            guard let next = t.draft.suggestions.first else {
                t.errors.append("refresh did not publish a new card")
                return
            }
            await t.settle()
            t.check(next.id != edit.id && !t.draft.offersTab(next) && t.locate("tab") == nil,
                    "refresh inherited a previous card's pointer authorization")
        }
        exit(passed ? 0 : 1)
    }
    #else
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
            t.enterSuggestion(edit)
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
            t.enterSuggestion(edit)
            t.check(!t.draft.offersTab(edit), "mixed-format correction advertised a write")
            t.refused(edit)
        }
        for reason in ["expired", "reselected", "refocused", "window-switch", "edited-and-restored", "ime"] {
            await run("owned-\(reason)", selected: true) { t in
                guard let edit = await t.ready() else { return }
                t.enterSuggestion(edit)
                t.check(t.draft.offersTab(edit), "control did not first authorize hover")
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
                t.check(!t.draft.offersTab(edit), "invalidated draft still offered Tab")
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
    #endif
}

#if DRAFT_GESTURES
private final class DraftEditVeto: NSObject, NSTextViewDelegate {
    var calls = 0
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        calls += 1
        return false
    }
}
#endif
