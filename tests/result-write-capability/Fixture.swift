import AppKit
import Carbon

@MainActor
final class Editor: NSObject, NSTextViewDelegate {
    nonisolated static let text = "审批流程需要重新确认。"
    static let target = NSRange(location: 2, length: 2)
    let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 440, height: 90))
    let history = UndoManager()
    let label: String
    let field: AXUIElement
    let window: AXUIElement
    let page: AXUIElement?
    let original: NSAttributedString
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

    func selectedTextWrite(_ text: String) {
        history.beginUndoGrouping()
        defer { history.endUndoGrouping() }
        _ = view.perform(NSSelectorFromString("setAccessibilitySelectedText:"), with: text)
    }
}

enum Fixture {
    static var frontmost: NSRunningApplication? { .current }
    nonisolated(unsafe) static var scope = "com.apple.TextEdit"
    nonisolated(unsafe) static var inputSource = HostShortcutInputSource.layout
    nonisolated(unsafe) static var inputID: String? = "layout-fixture"
    nonisolated(unsafe) static var candidate: Bool? = true
    nonisolated(unsafe) static var osVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 2)
    nonisolated(unsafe) static var appIsActive = true
    @MainActor static let board = NSPasteboard.withUniqueName()
    @MainActor static var current: Editor!
    @MainActor static var editors = [Editor]()
    @MainActor static var writes = [String]()
    @MainActor static var requests = [String]()
    @MainActor static var hasPaste = true
    @MainActor static var focusResolves = true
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
            guard let span = range(argument), NSMaxRange(span) <= editor.body.length else { return .noValue }
            if editor.protected { editor.privateReads += 1 }
            switch key as String {
            case kAXStringForRangeParameterizedAttribute:
                value?.pointee = (editor.view.string as NSString).substring(with: span) as CFString
            case kAXAttributedStringForRangeParameterizedAttribute:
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
        result?.pointee = [] as CFArray
        return .success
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
                if key as String == kAXSelectedTextRangeAttribute, let span = range(value),
                   let editor = editors.first(where: { CFEqual($0.field, object) }) {
                    editor.view.setSelectedRange(span)
                    return .success
                }
                return .cannotComplete
            }
            guard let editor = editors.first(where: { CFEqual($0.field, object) }), let replacement = value as? String,
                  key as String == kAXSelectedTextAttribute else { return .invalidUIElement }
            writes.append("AXSelectedText \(editor.label) \(editor.selection) \(replacement)")
            editor.selectedTextWrite(replacement)
            return .success
        }
    }

    static func AXUIElementPerformAction(_ object: AXUIElement, _ action: CFString) -> AXError {
        MainActor.assumeIsolated {
            guard CFEqual(object, paste), action as String == kAXPressAction,
                  let replacement = board.string(forType: .string), let current else { return .illegalArgument }
            writes.append("paste \(current.label) \(current.selection) \(replacement)")
            current.selectedTextWrite(replacement)
            return .success
        }
    }
}

@MainActor
final class Trial {
    private static var token: pid_t = 44000
    let label: String
    let a: Editor
    let b: Editor
    let c: Editor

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
        Fixture.osVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 2)
        Fixture.appIsActive = true
        Fixture.requests = []
        Fixture.writes = []
        Fixture.hasPaste = true
        Fixture.focusResolves = true
        Fixture.secure = false
        Fixture.board.clearContents()
        Fixture.board.setString("fixture clipboard", forType: .string)
    }
}
