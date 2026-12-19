import AppKit
import Carbon

@MainActor
final class Editor: NSObject, NSTextViewDelegate {
    nonisolated static let text = "审批留成需要重新确认。"
    static let target = NSRange(location: 2, length: 2)
    static let corrected = NSRange(location: 2, length: 4)
    let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 440, height: 90))
    let history = UndoManager()
    let label: String
    let field: AXUIElement
    let window: AXUIElement
    let page: AXUIElement?
    let original: NSAttributedString
    let correctionRange: NSRange
    var protected = false
    var privateReads = 0
    var markedRange: NSRange? = .init(location: 0, length: 0)
    var document = "https://fixture.invalid/document"

    var body: NSAttributedString { NSAttributedString(attributedString: view.attributedString()) }
    var selection: NSRange { view.selectedRange() }
    var end: NSRange { NSRange(location: body.length, length: 0) }

    init(_ label: String, field: pid_t, window: AXUIElement, web: Bool, text: String) {
        self.label = label
        self.field = AXUIElementCreateApplication(field)
        self.window = window
        page = web ? AXUIElementCreateApplication(field + 30) : nil
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 42)]
        let source = NSMutableAttributedString(string: text,
            attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: paragraph])
        correctionRange = (text as NSString).range(of: "留成")
        source.addAttributes([.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.blue,
                              .underlineStyle: NSUnderlineStyle.single.rawValue], range: correctionRange)
        original = source
        super.init()
        view.delegate = self
        view.isRichText = true
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textStorage?.setAttributedString(source)
        view.setSelectedRange(end)
        history.removeAllActions()
    }

    func undoManager(for view: NSTextView) -> UndoManager? { history }

    func expected(_ range: NSRange, _ replacement: String) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: body)
        let style = body.attributes(at: min(range.location, body.length - 1), effectiveRange: nil)
        result.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: style))
        return result
    }

    func selectedTextWrite(_ text: String) {
        history.beginUndoGrouping()
        defer { history.endUndoGrouping() }
        _ = view.perform(NSSelectorFromString("setAccessibilitySelectedText:"), with: text)
    }

    func replaceInPlace(_ range: NSRange, with text: String) {
        let style = body.attributes(at: range.location, effectiveRange: nil)
        history.beginUndoGrouping()
        defer { history.endUndoGrouping() }
        _ = view.performValidatedReplacement(in: range, with: NSAttributedString(string: text, attributes: style))
    }
}

enum Fixture {
    static var frontmost: NSRunningApplication? { .current }
    nonisolated(unsafe) static var scope = "com.apple.TextEdit"
    nonisolated(unsafe) static var inputSource = HostShortcutInputSource.layout
    nonisolated(unsafe) static var inputID: String? = "layout-fixture"
    nonisolated(unsafe) static var candidate: Bool? = true
    nonisolated(unsafe) static var pointer = CGPoint(x: 36, y: 22)
    nonisolated(unsafe) static var osVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 2)
    nonisolated(unsafe) static var appIsActive = true
    static let keyboardAvailable = true
    @MainActor static let board = NSPasteboard.withUniqueName()
    @MainActor static var current: Editor!
    @MainActor static var editors = [Editor]()
    @MainActor static var cardVisible = false
    @MainActor static var clicks = [String: NSButton]()
    @MainActor static var labels = [String]()
    @MainActor static var writes = [String]()
    @MainActor static var requests = [String]()
    @MainActor static var markOrders = 0
    @MainActor static var loseWriteAcknowledgment = false
    @MainActor static var navigationCount = 0
    @MainActor static var hasPaste = true
    @MainActor static var focusResolves = true
    @MainActor static var advertisesRange = false
    @MainActor static var rangeDoesNotWrite = false
    @MainActor static var rangeRejection = false
    @MainActor static var exposesWholeFieldStyle = true
    @MainActor static var deferRangeBody: ((Editor, NSRange, String) -> Void)?
    @MainActor static var deferSelectedText: ((Editor, String) -> Void)?
    @MainActor static var deferPaste: (() -> Void)?
    @MainActor static var selectedTextDoesNotWrite = false
    @MainActor static var referenceTransportEnabled = false
    @MainActor static var secure = false
    private static let menuBar = AXUIElementCreateApplication(43001)
    private static let heading = AXUIElementCreateApplication(43002)
    private static let menu = AXUIElementCreateApplication(43003)
    private static let copy = AXUIElementCreateApplication(43004)
    private static let paste = AXUIElementCreateApplication(43005)

    static func isHost(_ app: NSRunningApplication) -> Bool { app.processIdentifier == getpid() }
    static func AXIsProcessTrusted() -> Bool { true }
    static func IsSecureEventInputEnabled() -> Bool { MainActor.assumeIsolated { secure } }
    @discardableResult static func AXUIElementSetMessagingTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError { .success }
    static func candidateAbsent(in app: AXUIElement, canRead: () -> Bool) -> Bool? { canRead() ? candidate : nil }
    static func character(_ code: CGKeyCode, keyboardType: UInt32) -> String? {
        [34: "i", 15: "r", 35: "p", 8: "c", 0: "a"][code]
    }

    @MainActor static func capture(_ view: NSView, overlay: Bool, undo: Bool) -> Bool {
        if overlay { cardVisible = true }
        if overlay || undo {
            func read(_ node: NSView) {
                if let label = node as? NSTextField { labels.append(label.stringValue) }
                if let button = node as? NSButton { clicks[button.title] = button }
                node.subviews.forEach(read)
            }
            read(view)
        }
        return true
    }

    static func rangeValue(_ range: NSRange) -> AXValue {
        var span = CFRange(location: range.location, length: range.length)
        return AXValueCreate(.cfRange, &span)!
    }

    static func rectValue(_ rect: CGRect) -> AXValue {
        var rect = rect
        return AXValueCreate(.cgRect, &rect)!
    }

    static func range(_ raw: CFTypeRef) -> NSRange? {
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    @MainActor static func attribute(_ object: AXUIElement, _ key: String) -> CFTypeRef? {
        if key == kAXFocusedUIElementAttribute { return focusResolves ? current?.field : nil }
        if key == kAXFocusedWindowAttribute { return focusResolves ? current?.window : nil }
        if key == kAXFrontmostAttribute { return appIsActive ? kCFBooleanTrue : kCFBooleanFalse }
        if key == kAXMenuBarAttribute { return hasPaste ? menuBar : nil }
        if CFEqual(object, menuBar) { return key == kAXChildrenAttribute ? [heading] as CFArray : nil }
        if CFEqual(object, heading) { return key == kAXChildrenAttribute ? [menu] as CFArray : nil }
        if CFEqual(object, menu) { return key == kAXChildrenAttribute ? [copy, paste] as CFArray : nil }
        if CFEqual(object, copy) || CFEqual(object, paste) {
            if key == kAXMenuItemCmdCharAttribute { return (CFEqual(object, copy) ? "c" : "v") as CFString }
            if key == kAXMenuItemCmdModifiersAttribute { return NSNumber(value: 0) }
            if key == kAXEnabledAttribute { return kCFBooleanTrue }
        }
        if let editor = editors.first(where: { $0.page.map { CFEqual($0, object) } == true }) {
            switch key {
            case kAXRoleAttribute: return "AXWebArea" as CFString
            case kAXParentAttribute, kAXWindowAttribute: return editor.window
            case kAXURLAttribute: return editor.document as CFString
            default: return nil
            }
        }
        guard let editor = editors.first(where: { CFEqual($0.field, object) }) else {
            guard let owner = editors.first(where: { CFEqual($0.window, object) }) else { return nil }
            if key == kAXRoleAttribute { return kAXWindowRole as CFString }
            if key == kAXMainAttribute { return kCFBooleanTrue }
            if key == kAXMinimizedAttribute { return kCFBooleanFalse }
            if key == kAXDocumentAttribute { return owner.document as CFString }
            if key == "AXFrame" { return rectValue(CGRect(x: 6, y: 6, width: 430, height: 90)) }
            return nil
        }
        if editor.protected, [kAXSelectedTextAttribute, kAXValueAttribute, kAXNumberOfCharactersAttribute].contains(key) {
            editor.privateReads += 1
        }
        switch key {
        case kAXRoleAttribute: return kAXTextAreaRole as CFString
        case "AXEditable", kAXEnabledAttribute: return kCFBooleanTrue
        case kAXFocusedAttribute: return editor === current ? kCFBooleanTrue : kCFBooleanFalse
        case "AXProtectedContent": return editor.protected ? kCFBooleanTrue : kCFBooleanFalse
        case kAXParentAttribute: return editor.page ?? editor.window
        case kAXWindowAttribute: return editor.window
        case "AXFrame": return rectValue(CGRect(x: 9, y: 9, width: 420, height: 80))
        case kAXVisibleCharacterRangeAttribute: return rangeValue(NSRange(location: 0, length: editor.body.length))
        case kAXSelectedTextRangeAttribute: return rangeValue(editor.selection)
        case kAXSelectedTextAttribute: return (editor.view.string as NSString).substring(with: editor.selection) as CFString
        case kAXNumberOfCharactersAttribute: return NSNumber(value: editor.body.length)
        case kAXValueAttribute: return editor.view.string as CFString
        case "AXMarkedTextRange": return editor.markedRange.map(rangeValue)
        default: return nil
        }
    }

    static func AXUIElementCopyAttributeValue(_ object: AXUIElement, _ key: CFString,
                                              _ value: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        MainActor.assumeIsolated {
            let result = attribute(object, key as String)
            value?.pointee = result
            return result == nil ? .noValue : .success
        }
    }

    static func AXUIElementCopyMultipleAttributeValues(_ object: AXUIElement, _ keys: CFArray, _ flags: AXCopyMultipleAttributeOptions,
                                                       _ value: UnsafeMutablePointer<CFArray?>?) -> AXError {
        MainActor.assumeIsolated {
            var error = AXError.noValue
            let noValue = AXValueCreate(.axError, &error)!
            let attributes = keys as! [String]
            value?.pointee = attributes.map { attribute(object, $0) ?? noValue } as CFArray
            return .success
        }
    }

    static func AXUIElementCopyParameterizedAttributeValue(_ object: AXUIElement, _ key: CFString, _ argument: CFTypeRef,
                                                           _ value: UnsafeMutablePointer<CFTypeRef?>?) -> AXError {
        MainActor.assumeIsolated {
            guard let editor = editors.first(where: { CFEqual($0.field, object) }) else { return .invalidUIElement }
            if key as String == "AXReplaceRangeWithText" {
                guard advertisesRange, let arguments = argument as? [String: AnyObject], arguments.count == 2,
                      let rawRange = arguments["AXReplacementRange"], let span = range(rawRange),
                      let replacement = arguments["AXReplacementText"] as? String, NSMaxRange(span) <= editor.body.length else {
                    return .illegalArgument
                }
                writes.append("AXReplaceRangeWithText \(editor.label) \(span) at caret \(editor.selection) \(replacement)")
                if rangeRejection { return .illegalArgument }
                if !rangeDoesNotWrite {
                    if let deferRangeBody { deferRangeBody(editor, span, replacement) }
                    else { editor.replaceInPlace(span, with: replacement) }
                }
                value?.pointee = kCFBooleanTrue
                return loseWriteAcknowledgment ? .cannotComplete : .success
            }
            guard let span = range(argument),
                  NSMaxRange(span) <= editor.body.length else { return .noValue }
            if editor.protected { editor.privateReads += 1 }
            switch key as String {
            case kAXStringForRangeParameterizedAttribute:
                value?.pointee = (editor.view.string as NSString).substring(with: span) as CFString
            case kAXAttributedStringForRangeParameterizedAttribute:
                if !exposesWholeFieldStyle && span.length == editor.body.length { return .parameterizedAttributeUnsupported }
                value?.pointee = editor.body.attributedSubstring(from: span)
            case kAXBoundsForRangeParameterizedAttribute:
                value?.pointee = rectValue(CGRect(x: 10 + span.location * 12, y: 19, width: span.length * 12, height: 14))
            default: return .parameterizedAttributeUnsupported
            }
            return .success
        }
    }

    static func AXUIElementCopyParameterizedAttributeNames(_ element: AXUIElement,
                                                           _ result: UnsafeMutablePointer<CFArray?>?) -> AXError {
        MainActor.assumeIsolated {
            result?.pointee = (advertisesRange ? ["AXReplaceRangeWithText"] : []) as CFArray
            return .success
        }
    }

    static func AXUIElementIsAttributeSettable(_ element: AXUIElement, _ key: CFString,
                                               _ value: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        value.pointee = DarwinBoolean([kAXValueAttribute, kAXSelectedTextAttribute].contains(key as String))
        return .success
    }

    static func AXUIElementSetAttributeValue(_ object: AXUIElement, _ key: CFString, _ value: CFTypeRef) -> AXError {
        MainActor.assumeIsolated {
            if key as String == kAXSelectedTextRangeAttribute || key as String == kAXValueAttribute {
                requests.append("\(key) \(String(describing: range(value)))")
                return .cannotComplete
            }
            guard let editor = editors.first(where: { CFEqual($0.field, object) }), let replacement = value as? String,
                  key as String == kAXSelectedTextAttribute else { return .invalidUIElement }
            writes.append("AXSelectedText \(editor.label) \(editor.selection) \(replacement)")
            if let deferSelectedText {
                deferSelectedText(editor, replacement)
                return .cannotComplete
            }
            if selectedTextDoesNotWrite { return .success }
            editor.selectedTextWrite(replacement)
            return loseWriteAcknowledgment ? .cannotComplete : .success
        }
    }

    static func AXUIElementPerformAction(_ object: AXUIElement, _ action: CFString) -> AXError {
        MainActor.assumeIsolated {
            guard CFEqual(object, paste), action as String == kAXPressAction,
                  let replacement = board.string(forType: .string), let current else { return .illegalArgument }
            writes.append("paste \(current.label) \(current.selection) \(replacement)")
            if let deferPaste {
                deferPaste()
                return .cannotComplete
            }
            current.selectedTextWrite(replacement)
            return .success
        }
    }
}

@MainActor
final class Trial {
    private static var token: pid_t = 44000
    let label: String
    let listener = KeywordListener()
    let controller = LiveProofreadController()
    let a: Editor
    let b: Editor
    let c: Editor
    var errors = [String]()
    var gestures = [[String: Any]]()

    init(_ label: String, web: Bool = false, text: String = Editor.text) {
        self.label = label
        let token = Self.token
        Self.token += 70
        let w1 = AXUIElementCreateApplication(token)
        let w2 = AXUIElementCreateApplication(token + 1)
        a = Editor("source", field: token + 2, window: w1, web: web, text: text)
        b = Editor("same-window", field: token + 3, window: w1, web: web, text: text)
        c = Editor("other-window", field: token + 4, window: w2, web: web, text: text)
        Fixture.editors = [a, b, c]
        Fixture.current = a
        Fixture.scope = web ? "com.apple.Safari" : "com.apple.TextEdit"
        Fixture.inputSource = .layout
        Fixture.inputID = "layout-fixture"
        Fixture.candidate = true
        Fixture.pointer = CGPoint(x: 36, y: 22)
        Fixture.osVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 2)
        Fixture.appIsActive = true
        Fixture.cardVisible = false
        Fixture.clicks = [:]
        Fixture.labels = []
        Fixture.requests = []
        Fixture.writes = []
        Fixture.markOrders = 0
        Fixture.loseWriteAcknowledgment = false
        Fixture.navigationCount = 0
        Fixture.hasPaste = true
        Fixture.focusResolves = true
        Fixture.advertisesRange = false
        Fixture.rangeDoesNotWrite = false
        Fixture.rangeRejection = false
        Fixture.exposesWholeFieldStyle = true
        Fixture.deferRangeBody = nil
        Fixture.deferSelectedText = nil
        Fixture.deferPaste = nil
        Fixture.selectedTextDoesNotWrite = false
        Fixture.secure = false
        Fixture.board.clearContents()
        Fixture.board.setString("fixture clipboard", forType: .string)
        listener.proofreadTestController = controller
    }

    func check(_ condition: @autoclosure () -> Bool, _ problem: String) {
        if !condition() { errors.append(problem) }
    }

    func seed() {
        let liveCorrection = (a.view.string as NSString).range(of: "留成")
        Fixture.pointer = CGPoint(x: 12 + (liveCorrection.location == NSNotFound ? a.correctionRange.location : liveCorrection.location) * 12, y: 22)
        let host = ProofreadHost(app: .current, field: a.field, window: a.window, page: a.page,
                                 document: a.document, scope: Fixture.scope)
        controller.seedInPlaceOracle(host, text: a.view.string, caret: a.selection)
        check(Fixture.cardVisible, "red mark did not open a real suggestion card")
    }

    func select(_ range: NSRange, in editor: Editor? = nil, notify: Bool = true) {
        let editor = editor ?? a
        Fixture.current = editor
        let point = Fixture.pointer
        let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
        check(!listener.handleTestEvent(event), "mouse down was intercepted")
        let mouse = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        controller.handleOracleMouse(mouse)
        editor.view.setSelectedRange(range)
        if notify { controller.handleOracleAX(editor.field, kAXSelectedTextChangedNotification) }
    }

    func press(_ code: CGKeyCode, flags: CGEventFlags = [], repeatKey: Bool = false,
               typedText: String? = nil, host: Editor? = nil, deliverNative: Bool = true) -> [Bool] {
        let host = host ?? a
        Fixture.current = host
        let previous = host.selection
        let before = host.body.string
        let edges = repeatKey ? [(true, false), (true, true), (false, false)] : [(true, false), (false, false)]
        let result = edges.map { down, repeated -> Bool in
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
            let consumed = listener.handleTestEvent(event)
            if !consumed, down, deliverNative {
                switch code {
                case 48 where host.page != nil: Fixture.navigationCount += 1
                case 48: host.view.insertTab(nil)
                case 51: host.view.deleteBackward(nil)
                case 9 where flags.contains(.maskCommand):
                    _ = host.view.readSelection(from: Fixture.board)
                case 124 where flags.contains(.maskShift): host.view.moveRightAndModifySelection(nil)
                default:
                    if let typedText { host.view.insertText(typedText, replacementRange: host.selection) }
                }
            }
            return consumed
        }
        gestures.append(["code": Int(code), "consumed": result, "before": before, "after": host.body.string,
                         "selection_before": [previous.location, previous.length],
                         "selection_after": [host.selection.location, host.selection.length], "field": host.label])
        return result
    }

    func button(_ title: String) {
        guard let button = Fixture.clicks[title], let action = button.action else {
            errors.append("missing active card control \(title)"); return
        }
        _ = button.target?.perform(action, with: button)
    }

    func settle() async {
        for _ in 0..<4 { await Task.yield() }
        var remaining = 400
        while controller.oracleApplying, remaining > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            remaining -= 1
        }
        for _ in 0..<4 { await Task.yield() }
        check(!controller.oracleApplying, "write did not settle")
    }

    func preservedPrefix(_ host: Editor? = nil) {
        let host = host ?? a
        check(host.body.length >= host.original.length &&
              host.body.attributedSubstring(from: NSRange(location: 0, length: host.original.length)) == host.original,
              "original text or source style changed")
    }

    func finish(writes: Int) -> Bool {
        check(Fixture.requests.isEmpty, "submitted a host selection request or overwrote the field")
        check(Fixture.writes.count == writes, "expected \(writes) dispatched writes, got \(Fixture.writes.count)")
        let result: [String: Any] = ["case": label, "passed": errors.isEmpty, "errors": errors, "requests": Fixture.requests,
                                     "risk_control": label.hasPrefix("negative-control-"),
                                     "reference_transport": Fixture.referenceTransportEnabled,
                                     "writes": Fixture.writes, "gestures": gestures, "mark_orders": Fixture.markOrders,
                                     "labels": Fixture.labels, "text": a.body.string, "cursor": [a.selection.location, a.selection.length],
                                     "status": controller.status, "browser_navigation": Fixture.navigationCount]
        print("RESULT " + String(decoding: try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        controller.endInPlaceOracle()
        return errors.isEmpty
    }
}

@main @MainActor
struct Oracle {
    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        UserDefaults.standard.set(true, forKey: ProofreadPreferences.enabled)
        UserDefaults.standard.set(false, forKey: ProofreadPreferences.edgeStatus)
        var passed = true
        func run(_ label: String, web: Bool = false, text: String = Editor.text, writes: Int = 0, reference: Bool = true,
                 _ check: (Trial) async -> Void) async {
            let trial = Trial(label, web: web, text: text)
            Fixture.referenceTransportEnabled = reference
            await check(trial)
            passed = trial.finish(writes: writes) && passed
        }
        let command = ResultWriteAction.cgModifiers
        await run("unarmed-native-tab-and-letter", reference: false) { t in
            t.check(t.press(48) == [false, false], "native Tab must pass")
            t.check(t.press(7, typedText: "x") == [false, false], "native x must pass")
            t.check(t.a.body.string == Editor.text + "\tx" && t.a.selection == t.a.end, "native text or caret differs")
            t.preservedPrefix()
        }
        await run("hover-at-caret-passes-tab-and-repeats") { t in
            t.seed()
            t.check(Fixture.labels.contains(where: { $0.contains("then press Tab or") }), "missing selection instructions")
            t.check(t.press(48, repeatKey: true) == [false, false, false], "caret-only Tab was consumed")
            t.check(t.a.body.string == Editor.text + "\t\t" && t.a.selection == t.a.end, "Tab inserted at wrong location")
            t.preservedPrefix()
        }
        await run("select-then-tab-and-native-undo", writes: 1) { t in
            t.seed()
            let expected = t.a.expected(Editor.target, "办理流程")
            t.select(Editor.target)
            Fixture.pointer = CGPoint(x: 150, y: 25)
            t.check(t.press(48, repeatKey: true) == [true, true, true], "selected Tab was not consumed as one gesture")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "replacement, rich attributes or caret differs")
            t.check(t.controller.status == "Correction verified.", "product did not verify the replacement")
            t.check(t.a.history.canUndo, "host failed to register native Undo")
            t.a.history.undo()
            t.check(t.a.body == t.a.original, "one native Undo did not restore the exact attributed source")
        }
        await run("precise-product-undo-needs-explicit-selection", writes: 2) { t in
            t.seed()
            t.select(Editor.target)
            t.button("Replace marked text")
            await t.settle()
            t.button("Undo correction")
            t.check(Fixture.writes.count == 1, "Undo dispatched without an exact selection")
            t.select(Editor.corrected)
            t.button("Undo correction")
            await t.settle()
            t.check(t.a.body == t.a.original && t.a.selection == NSRange(location: 4, length: 0), "inverse did not restore source/style or native caret")
            t.check(t.controller.status == "Undo verified.", "product did not verify the inverse")
        }
        await run("select-then-replace-shortcut", writes: 1) { t in
            t.seed()
            let expected = t.a.expected(Editor.target, "办理流程")
            t.select(Editor.target)
            t.check(t.press(15, flags: command, repeatKey: true) == [true, true, true], "R did not consume the single gesture")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "R wrote wrong text, style or caret")
        }
        await run("insert-shortcut-at-current-caret", writes: 1) { t in
            t.seed()
            let expected = t.a.expected(t.a.end, "办理流程")
            t.check(t.press(34, flags: command) == [true, true], "I should be handled")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == t.a.end, "I moved or replaced the original caret")
            t.check(t.controller.status.contains("Insertion verified"), "insertion readback was not verified")
            t.check(Fixture.writes.first?.hasPrefix("AXSelectedText") == true, "TextEdit insertion did not take the verified native path")
            t.check(Fixture.board.string(forType: .string) == "fixture clipboard", "clipboard was not restored")
        }
        await run("insert-does-not-replace-a-selection") { t in
            t.seed()
            t.select(Editor.target)
            _ = t.press(34, flags: command)
            await t.settle()
            t.check(t.a.body == t.a.original && t.a.selection == Editor.target, "I overwrote or moved selected text")
            t.check(t.controller.status.contains("Place the caret"), "missing caret instruction")
        }
        await run("browser-tab-navigates-at-caret-and-on-selection", web: true) { t in
            t.seed()
            t.check(t.press(48) == [false, false], "browser Tab from caret was intercepted")
            t.seed()
            t.select(Editor.target)
            t.check(t.press(48) == [false, false], "browser Tab from selection was intercepted")
            t.check(Fixture.navigationCount == 2 && t.a.body == t.a.original && t.a.selection == Editor.target, "browser route moved the text selection")
        }
        await run("browser-replace-uses-existing-selection", web: true, writes: 1) { t in
            t.seed()
            let expected = t.a.expected(Editor.target, "办理流程")
            t.select(Editor.target)
            _ = t.press(15, flags: command)
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "browser Paste changed the wrong span or style")
            t.check(t.controller.status == "Correction verified.", "browser replacement was not verified")
        }
        await run("native-letter-after-unavailable-replacement") { t in
            t.seed()
            t.button("Replace marked text")
            t.check(t.press(7, typedText: "x") == [false, false], "native letter was intercepted")
            t.check(t.a.body.string == Editor.text + "x" && t.a.selection == t.a.end, "letter replaced source span")
            t.preservedPrefix()
        }
        await run("native-delete-after-unavailable-replacement") { t in
            t.a.view.insertText("x", replacementRange: t.a.end)
            t.seed()
            t.button("Replace marked text")
            t.check(t.press(51) == [false, false], "delete was intercepted")
            t.check(t.a.body == t.a.original && t.a.selection == t.a.end, "delete targeted a product selection")
        }
        await run("native-paste-after-unavailable-replacement") { t in
            t.seed()
            t.button("Replace marked text")
            t.check(t.press(9, flags: .maskCommand) == [false, false], "native paste was intercepted")
            t.check(t.a.body.string == Editor.text + "fixture clipboard" && t.a.selection == t.a.end, "paste replaced source span")
            t.preservedPrefix()
        }
        await run("repeat-and-fresh-tabs-after-no-request") { t in
            t.seed()
            for _ in 0..<3 { t.check(t.press(48, repeatKey: true) == [false, false, false], "independent Tab was suppressed") }
            t.check(t.a.body.string == Editor.text + String(repeating: "\t", count: 6) && t.a.selection == t.a.end, "native Tabs missed caret")
            t.preservedPrefix()
        }
        await run("same-range-user-reselection-after-unarmed-tab", writes: 1) { t in
            t.seed()
            t.check(t.press(48, deliverNative: false) == [false, false], "unselected Tab was intercepted")
            t.seed()
            t.select(NSRange(location: 2, length: 0), notify: false)
            let expected = t.a.expected(Editor.target, "办理流程")
            t.select(Editor.target, notify: false)
            t.check(t.press(48) == [true, true], "explicitly reselected range was not accepted")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "reselection wrote wrong text")
        }
        await run("different-range-user-selection-stays-native", text: "审批留成与留成需要确认。") { t in
            t.seed()
            let other = NSRange(location: 5, length: 2)
            t.select(other)
            let expected = t.a.expected(other, "\t")
            t.check(t.press(48) == [false, false], "same word at a different offset was treated as the target")
            t.check(t.a.body.string == expected.string && t.a.selection == NSRange(location: 6, length: 0), "native Tab missed the user's other selection")
        }
        await run("same-document-different-field") { t in
            t.seed()
            t.select(Editor.target, in: t.b, notify: false)
            let expected = t.b.expected(Editor.target, "\t")
            t.check(t.press(48, host: t.b) == [false, false], "same-window different field Tab was intercepted")
            t.check(t.a.body == t.a.original && t.b.body.string == expected.string && t.b.selection == NSRange(location: 3, length: 0),
                    "native Tab missed the intended field or altered the source field")
        }
        await run("same-document-different-window") { t in
            t.seed()
            t.select(Editor.target, in: t.c, notify: false)
            let expected = t.c.expected(Editor.target, "\t")
            t.check(t.press(48, host: t.c) == [false, false], "equal document ID in another window accepted correction")
            t.check(t.a.body == t.a.original && t.c.body.string == expected.string && t.c.selection == NSRange(location: 3, length: 0),
                    "native Tab missed the intended window or altered the source window")
        }
        await run("native-shift-selection-then-tab", writes: 1) { t in
            t.a.view.setSelectedRange(NSRange(location: 2, length: 0))
            t.seed()
            for _ in 0..<2 { t.check(t.press(124, flags: .maskShift) == [false, false], "native Shift+Right was intercepted") }
            t.check(t.a.selection == Editor.target, "native keyboard selection did not reach the original word")
            let expected = t.a.expected(Editor.target, "办理流程")
            t.check(t.press(48) == [true, true], "Tab did not use the keyboard selection")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "keyboard-selected replacement lost style or caret")
        }
        await run("unavailable-binding-produces-no-request") { t in
            t.seed()
            t.select(Editor.target)
            Fixture.focusResolves = false
            t.check(t.press(48, deliverNative: false) == [false, false], "unverified focus intercepted Tab")
            t.check(t.a.selection == Editor.target && t.a.body == t.a.original, "unavailable binding changed the editor")
        }
        await run("ordinary-result-replacement-exact-selection", web: true, writes: 1) { t in
            let offSelection = InstructionInsertionTarget.capture(in: .current, anchor: Editor.target, matching: "留成")
            t.check(offSelection != nil && offSelection?.canReplace == false, "off-selection anchor armed ordinary R")
            let denied = await offSelection?.write(.replace, text: "办理流程", isValid: { true })
            t.check(denied?.message == L10n.text(ResultWriteAction.selectFirst) && t.a.selection == t.a.end && t.a.body == t.a.original,
                    "ordinary R had no explicit selection or moved the cursor")
            t.select(Editor.target)
            let expected = t.a.expected(Editor.target, "办理流程")
            guard let inPlace = InstructionInsertionTarget.capture(in: .current, anchor: Editor.target, matching: "留成") else {
                t.check(false, "ordinary R could not capture explicit user selection"); return
            }
            let outcome = await inPlace.write(.replace, text: "办理流程", isValid: { true })
            t.check(outcome.message == nil && t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "ordinary R did not paste into the saved selection")
        }
        await run("document-identity-changed") { t in
            t.seed()
            t.select(Editor.target)
            t.a.document = "https://fixture.invalid/new-document"
            t.check(t.press(48, deliverNative: false) == [false, false], "new document identity accepted old suggestion")
            t.check(t.a.body == t.a.original && t.a.selection == Editor.target, "document switch changed the target")
        }
        await run("stale-text-even-after-return-to-original") { t in
            t.seed()
            t.a.view.insertText("x", replacementRange: t.a.end)
            t.controller.handleOracleAX(t.a.field, kAXValueChangedNotification)
            t.a.view.deleteBackward(nil)
            t.controller.handleOracleAX(t.a.field, kAXValueChangedNotification)
            t.select(Editor.target)
            t.check(t.press(48, deliverNative: false) == [false, false], "old card survived a confirmed text change")
            t.check(t.a.body == t.a.original, "source changed on expired card")
        }
        await run("ime-visible-and-unknown") { t in
            for candidate in [false, nil] as [Bool?] {
                Fixture.inputSource = .layout
                t.seed()
                t.select(Editor.target)
                Fixture.inputSource = .chineseIME
                Fixture.candidate = candidate
                t.check(t.press(48, deliverNative: false) == [false, false], "Tab intercepted an unverified IME")
                Fixture.inputSource = .layout
                t.seed()
                Fixture.inputSource = .chineseIME
                t.check(t.press(15, flags: command, deliverNative: false) == [false, false], "R intercepted an unverified IME")
                t.check(t.a.body == t.a.original && t.a.selection == Editor.target, "IME changed source or selection")
            }
            Fixture.inputSource = .layout
            t.seed()
            Fixture.inputSource = .unsupported
            t.check(t.press(34, flags: command, deliverNative: false) == [false, false], "an unsupported source intercepted I")
            t.check(t.a.body == t.a.original && t.a.selection == Editor.target, "unknown source changed the editor")
        }
        await run("protected-and-secure-field") { t in
            t.seed()
            t.select(Editor.target)
            t.a.protected = true
            t.check(t.press(48, deliverNative: false) == [false, false], "protected field Tab was intercepted")
            t.check(t.a.privateReads == 0, "protected text was read")
            Fixture.secure = true
            t.check(t.press(15, flags: command, deliverNative: false) == [false, false], "secure field command was consumed")
        }
        await run("copy-fallback-does-not-edit", web: true) { t in
            Fixture.hasPaste = false
            t.seed()
            t.check(Fixture.labels.contains(where: { $0.contains("Replacement is unavailable") }), "missing limitation message")
            t.button("Copy replacement")
            t.check(Fixture.board.string(forType: .string) == "办理流程", "Copy did not provide exactly the replacement")
            t.check(t.a.body == t.a.original && t.a.selection == t.a.end, "Copy changed the field")
        }
        await run("lost-write-acknowledgment-without-retry", writes: 1) { t in
            t.seed()
            Fixture.loseWriteAcknowledgment = true
            let expected = t.a.expected(Editor.target, "办理流程")
            t.select(Editor.target)
            t.check(t.press(48, repeatKey: true) == [true, true, true], "attempted Tab leaked through on missing acknowledgment")
            await t.settle()
            t.check(t.a.body == expected && t.a.selection == NSRange(location: 6, length: 0), "acknowledgment loss caused duplicate edit")
        }
        await run("advertised-range-never-arms-tab-replace-or-card") { t in
            Fixture.advertisesRange = true
            t.seed()
            t.check(Fixture.labels.contains(where: { $0.contains("Select the marked original") }), "card omitted the explicit-selection instruction")
            _ = t.press(15, flags: command, deliverNative: false)
            await t.settle()
            t.button("Replace marked text")
            await t.settle()
            t.check(Fixture.writes.isEmpty && t.a.body == t.a.original, "caret R or card dispatched an absolute range")
            t.check(t.press(48, repeatKey: true, deliverNative: false) == [false, false, false], "advertisement armed native Tab at the caret")
        }
        await run("advertised-range-retains-explicit-selection-and-card-undo", writes: 2) { t in
            Fixture.advertisesRange = true
            t.seed()
            t.select(Editor.target)
            t.check(t.press(48) == [true, true], "explicitly selected Tab no longer works")
            await t.settle()
            t.button("Undo correction")
            t.check(Fixture.writes.count == 1, "undo at the caret dispatched an absolute range")
            t.select(Editor.corrected)
            t.button("Undo correction")
            await t.settle()
            t.check(t.a.body == t.a.original && t.controller.status == "Undo verified.", "one selected card undo failed to restore the rich source")
        }
        await run("unverified-os-with-advertised-range-uses-selection", writes: 1) { t in
            Fixture.advertisesRange = true
            Fixture.osVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 1)
            t.seed()
            t.check(t.press(48, deliverNative: false) == [false, false], "unverified OS accepted the undocumented range operation")
            t.seed()
            t.select(Editor.target)
            t.check(t.press(48) == [true, true], "selected-text fallback did not accept the exact selection")
            await t.settle()
            t.check(Fixture.writes.first?.hasPrefix("AXSelectedText") == true && t.a.view.string.contains("办理流程"), "fallback used wrong route")
        }
        await run("advertised-range-cannot-cross-targets") { t in
            Fixture.advertisesRange = true
            t.seed()
            t.check(t.press(48, host: t.c) == [false, false], "advertised range wrote to another window")
            t.check(t.a.body == t.a.original && t.c.view.string == Editor.text + "\t" && t.c.selection == t.c.end,
                    "source changed or native input did not remain in the other window")
        }
        await run("selected-result-retains-binding-for-native-caret", web: true, text: "😀" + Editor.text, writes: 1) { t in
            let span = t.a.correctionRange
            t.select(span)
            guard let target = InstructionInsertionTarget.capture(in: .current) else {
                t.check(false, "selected writing target could not be captured"); return
            }
            let selected = await target.write(.insert, text: "新", isValid: { true })
            if case .needsSelectionEnd = selected {} else { t.check(false, "selection was not offered a caret fallback") }
            t.check(Fixture.writes.isEmpty && t.a.body == t.a.original && t.a.selection == span,
                    "selected I dispatched or changed the editor")
            let end = NSRange(location: NSMaxRange(span), length: 0)
            t.select(end)
            let inserted = await target.write(.insert, text: "新", isValid: { true })
            let prefix = NSRange(location: 0, length: end.location)
            let suffix = NSRange(location: end.location, length: t.a.original.length - end.location)
            let expected = (t.a.original.string as NSString).replacingCharacters(in: end, with: "新")
            let body = t.a.body
            t.check(inserted.message == nil && body.string == expected, "caret fallback outcome: \(inserted.message ?? body.string)")
            if body.length == t.a.original.length + 1 {
                t.check(body.attributedSubstring(from: prefix) == t.a.original.attributedSubstring(from: prefix) &&
                    body.attributedSubstring(from: NSRange(location: suffix.location + 1, length: suffix.length)) ==
                    t.a.original.attributedSubstring(from: suffix), "existing selections or suffix lost their style")
            }
            t.check(t.a.history.canUndo, "caret insertion did not register native Undo")
            if t.a.history.canUndo { t.a.history.undo() }
            t.check(t.a.body == t.a.original, "one native Undo did not restore the formatted source")
        }
        await run("selected-result-denies-wrong-caret-composition-and-foreign-field") { t in
            Fixture.advertisesRange = true
            t.select(Editor.target)
            guard let target = InstructionInsertionTarget.capture(in: .current) else {
                t.check(false, "selection was not captured"); return
            }
            let end = NSRange(location: NSMaxRange(Editor.target), length: 0)
            t.select(NSRange(location: Editor.target.location, length: 0))
            let wrongCaret = await target.write(.insert, text: "新", isValid: { true })
            t.check(wrongCaret.message?.contains("changed") == true, "wrong caret accepted")
            t.select(end, in: t.b)
            let wrongField = await target.write(.insert, text: "新", isValid: { true })
            t.check(wrongField.message?.contains("changed") == true && t.b.body == t.b.original, "foreign field accepted")
            t.select(end)
            Fixture.inputSource = .chineseIME
            Fixture.candidate = nil
            let composing = await target.write(.insert, text: "新", isValid: { true })
            t.check(composing.message?.contains("changed") == true, "unknown candidate window permitted a write")
            let expired = await target.write(.insert, text: "新", isValid: { false })
            t.check(expired.message?.contains("canceled") == true && t.a.body == t.a.original, "expired result dispatched")
        }
        await run("selected-result-denies-changed-body-and-replacement-after-collapse") { t in
            t.select(Editor.target)
            guard let target = InstructionInsertionTarget.capture(in: .current) else {
                t.check(false, "selection was not captured"); return
            }
            let end = NSRange(location: NSMaxRange(Editor.target), length: 0)
            t.select(end)
            let replace = await target.write(.replace, text: "新", isValid: { true })
            t.check(replace.message?.contains("changed") == true, "R accepted a collapsed selection")
            t.a.view.insertText("。", replacementRange: t.a.end)
            t.select(end)
            let changed = await target.write(.insert, text: "新", isValid: { true })
            t.check(changed.message?.contains("changed") == true && t.a.body.string == Editor.text + "。", "changed text was treated as original")
        }
        for change in ["prefix-before-readback", "prefix-after-timeout", "same-length-replacement", "focus-loss"] {
            await run("no-range-dispatch-\(change)", reference: false) { t in
                Fixture.advertisesRange = true
                Fixture.loseWriteAcknowledgment = true
                var delayed: (() -> Void)?
                Fixture.deferRangeBody = { editor, span, text in delayed = { editor.replaceInPlace(span, with: text) } }
                t.seed()
                t.check(t.press(48, repeatKey: true, deliverNative: false) == [false, false, false], "caret Tab was intercepted")
                t.check(!t.controller.oracleApplying && delayed == nil, "absolute request was queued before host input")
                if change == "prefix-after-timeout" { await t.settle() }
                if change == "focus-loss" {
                    t.select(t.c.end, in: t.c)
                    t.check(t.press(48, host: t.c) == [false, false] && t.c.body.string == Editor.text + "\t", "new window missed native Tab")
                } else if change == "same-length-replacement" {
                    t.select(Editor.target)
                    _ = t.press(7, typedText: "新词")
                } else {
                    t.select(NSRange(location: 0, length: 0))
                    _ = t.press(7, typedText: "x")
                }
                delayed?()
                let expected = change == "focus-loss" ? Editor.text : change == "same-length-replacement"
                    ? "审批新词需要重新确认。" : "x" + Editor.text
                t.check(t.a.body.string == expected && delayed == nil, "unexpected edit after the denied range gesture")
            }
        }
        await run("negative-control-late-selected-text-uses-host-selection", writes: 1) { t in
            t.seed()
            t.select(Editor.target)
            var delayed: (() -> Void)?
            Fixture.deferSelectedText = { editor, value in delayed = { editor.selectedTextWrite(value) } }
            t.check(t.press(48, repeatKey: true) == [true, true, true], "explicit selected write was not sent")
            await t.settle()
            t.check(t.a.body == t.a.original && t.controller.status.contains("could not be verified"), "late receipt was misreported")
            let changedSelection = NSRange(location: 0, length: 2)
            t.select(changedSelection)
            delayed?()
            t.check(t.a.body.string == "办理流程留成需要重新确认。", "control did not reproduce late selection-relative overwrite")
        }
        await run("foreground-selected-ack-without-write", writes: 1) { t in
            Fixture.selectedTextDoesNotWrite = true
            t.seed()
            t.select(Editor.target)
            t.check(t.press(48, repeatKey: true) == [true, true, true], "explicit Tab did not complete as a single gesture")
            await t.settle()
            t.check(t.a.body == t.a.original && t.a.selection == Editor.target &&
                t.controller.status.contains("could not be verified"), "an unchanged foreground editor was reported as written")
            t.select(t.a.end)
            t.check(t.press(7, typedText: "x") == [false, false] && t.a.body.string == Editor.text + "x", "typing after a false receipt targeted a product selection")
            t.preservedPrefix()
        }
        await run("negative-control-late-menu-paste-resolves-new-focus", web: true, writes: 1) { t in
            t.select(Editor.target)
            guard let target = InstructionInsertionTarget.capture(in: .current) else {
                t.check(false, "could not bind the selected fallback control"); return
            }
            var delayed: (() -> Void)?
            Fixture.deferPaste = {
                delayed = {
                    if let value = Fixture.board.string(forType: .string) { Fixture.current.selectedTextWrite(value) }
                }
            }
            let result = await target.write(.replace, text: "新", isValid: { true })
            t.check(result.message?.contains("verify") == true && Fixture.board.string(forType: .string) == "fixture clipboard",
                    "menu timeout was reported as success or baseless rejection")
            t.select(Editor.target, in: t.c)
            delayed?()
            t.check(t.a.body == t.a.original && t.c.body.string == "审批fixture clipboard需要重新确认。",
                    "control did not reproduce late menu resolution and clipboard restoration race")
        }
        await run("product-live-select-and-caret-keys-pass-native", reference: false) { t in
            Fixture.advertisesRange = true
            t.seed()
            t.check(Fixture.clicks["Copy replacement"] != nil && Fixture.clicks["Replace marked text"] == nil &&
                    Fixture.clicks[ResultWriteAction.insert.labeledHint] == nil, "a disabled mutation is still advertised")
            t.select(Editor.target)
            t.check(t.press(15, flags: command, deliverNative: false) == [false, false], "R intercepted a native gesture")
            t.check(t.press(34, flags: command, deliverNative: false) == [false, false], "I intercepted a native gesture")
            t.check(t.press(48, repeatKey: true, deliverNative: false) == [false, false, false], "Tab intercepted a selected native gesture")
            t.check(t.a.body == t.a.original && t.a.selection == Editor.target, "disabled correction changed the field")
        }
        for web in [false, true] {
            await run(web ? "product-result-disables-menu-paste" : "product-result-disables-selected-text", web: web, reference: false) { t in
                t.select(Editor.target)
                guard let target = InstructionInsertionTarget.capture(in: .current) else {
                    t.check(false, "could not bind a readable selection"); return
                }
                let prompt = L10n.text(ResultWriteAction.manualWrite)
                t.check(!target.canRouteHostShortcut(), "a disabled result would intercept a host key")
                let insert = await target.write(.insert, text: "新", isValid: { true })
                let replace = await target.write(.replace, text: "新", isValid: { true })
                t.check(insert.message == prompt && replace.message == prompt, "selected result lacks manual guidance")
                t.select(NSRange(location: NSMaxRange(Editor.target), length: 0))
                let caret = await target.write(.insert, text: "新", isValid: { true })
                var wouldDispatch = false
                let paste = await InputFieldBridge.writeVerified("新", into: .current,
                    at: CFRange(location: NSMaxRange(Editor.target), length: 0), isReady: { _ in true },
                    willDispatch: { wouldDispatch = true }, readBack: { .verified })
                t.check(caret.message == prompt && paste == prompt && !wouldDispatch, "the clipboard transaction bypassed the gate")
                t.check(t.a.body == t.a.original && Fixture.board.string(forType: .string) == "fixture clipboard", "disabled result changed the editor or clipboard")
            }
        }
        exit(passed ? 0 : 1)
    }
}
