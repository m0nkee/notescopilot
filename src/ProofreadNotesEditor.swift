import ApplicationServices
import Foundation

// Notes' scripting selection belongs to its note list. A live check is scoped
// to the visible editor's AX window and field and carries no persistent note ID.
@MainActor
struct ProofreadNotesAX {
    struct Focus {
        let window: AXUIElement
        let field: AXUIElement
        let document: String?

        func sameEditor(as other: Self) -> Bool { CFEqual(window, other.window) && CFEqual(field, other.field) }
        func same(as other: Self) -> Bool { sameEditor(as: other) && document == other.document }
    }

    enum MenuFocus: Equatable { case pending, confirmed }

    struct Extent: Equatable {
        let selection: NSRange
        let length: Int

        func matches(_ sample: ProofreadTextSample) -> Bool {
            length == sample.length && selection.location == sample.cursor && selection.length == sample.selectionLength
        }
    }

    let attribute: (AXUIElement, String) throws -> CFTypeRef?
    let settable: (AXUIElement, String) throws -> Bool
    let substring: (AXUIElement, NSRange) throws -> String?

    struct Failure: Error {
        let pause: ProofreadInputPause
        init(_ pause: ProofreadInputPause) { self.pause = pause }
    }

    private static func check(_ status: AXError) throws -> Bool {
        switch status {
        case .success: return true
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented: return false
        case .cannotComplete: throw Failure(.editorTimedOut)
        default: throw Failure(.focusUnavailable)
        }
    }

    static let system = Self(
        attribute: { element, name in
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, name as CFString, &result)
            return try check(status) ? result : nil
        },
        settable: { element, name in
            var result = DarwinBoolean(false)
            let status = AXUIElementIsAttributeSettable(element, name as CFString, &result)
            return try check(status) && result.boolValue
        },
        substring: { element, span in
            var range = CFRange(location: span.location, length: span.length)
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var result: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &result)
            return try check(status) ? result as? String : nil
        })

    private func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func range(_ value: CFTypeRef?) -> NSRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &result),
              result.location >= 0, result.location != NSNotFound, result.length >= 0 else { return nil }
        return NSRange(location: result.location, length: result.length)
    }

    private func query(_ app: AXUIElement, timeout: Float, canRead: () -> Bool) throws -> Focus {
        _ = AXUIElementSetMessagingTimeout(app, timeout)
        guard canRead(), let window = element(try attribute(app, kAXFocusedWindowAttribute)), canRead(),
              let field = element(try attribute(app, kAXFocusedUIElementAttribute)), canRead()
        else { throw Failure(.focusUnavailable) }
        _ = AXUIElementSetMessagingTimeout(window, timeout)
        _ = AXUIElementSetMessagingTimeout(field, timeout)
        return Focus(window: window, field: field, document: nil)
    }

    func document(in window: AXUIElement, canRead: () -> Bool) throws -> String? {
        guard canRead() else { throw Failure(.focusUnavailable) }
        let value = try attribute(window, kAXDocumentAttribute)
        let name = (value as? URL)?.absoluteString ?? value as? String
        guard let name, name.utf8.count <= 4096, let url = URLComponents(string: name), url.scheme != nil,
              (!url.path.isEmpty && url.path != "/") || url.query?.isEmpty == false else { return nil }
        return name
    }

    func requireCurrent(_ target: Focus, app: AXUIElement, timeout: Float, canRead: () -> Bool) throws {
        guard try target.sameEditor(as: query(app, timeout: timeout, canRead: canRead)),
              try document(in: target.window, canRead: canRead) == target.document, canRead()
        else { throw Failure(.focusUnavailable) }
    }

    func focus(_ app: AXUIElement, timeout: Float, checkDocument: Bool = true, canRead: () -> Bool) throws -> Focus {
        let target = try query(app, timeout: timeout, canRead: canRead)
        try validateEditor(target, requireFocused: true, canRead: canRead)
        guard checkDocument else {
            guard try target.sameEditor(as: query(app, timeout: timeout, canRead: canRead)), canRead()
            else { throw Failure(.focusUnavailable) }
            return target
        }
        let identified = Focus(window: target.window, field: target.field,
                               document: try document(in: target.window, canRead: canRead))
        try requireCurrent(identified, app: app, timeout: timeout, canRead: canRead)
        return identified
    }

    func menuFocus(_ target: Focus, in app: AXUIElement, timeout: Float,
                   canRead: () -> Bool) throws -> MenuFocus {
        _ = AXUIElementSetMessagingTimeout(app, timeout)
        _ = AXUIElementSetMessagingTimeout(target.window, timeout)
        _ = AXUIElementSetMessagingTimeout(target.field, timeout)
        func matches(_ key: String, _ expected: AXUIElement) throws -> Bool {
            guard canRead() else { throw Failure(.focusUnavailable) }
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(app, key as CFString, &raw) {
            case .noValue:
                return false
            case .success:
                guard let actual = element(raw), CFEqual(actual, expected) else { throw Failure(.focusUnavailable) }
                return true
            case .cannotComplete:
                throw Failure(.editorTimedOut)
            default:
                throw Failure(.focusUnavailable)
            }
        }
        let windowPresent = try matches(kAXFocusedWindowAttribute, target.window)
        let fieldPresent = try matches(kAXFocusedUIElementAttribute, target.field)
        let fullyPresent = windowPresent && fieldPresent
        guard fullyPresent || target.document != nil else { throw Failure(.focusUnavailable) }
        guard try document(in: target.window, canRead: canRead) == target.document else { throw Failure(.focusUnavailable) }
        try validateEditor(target, requireFocused: fullyPresent, canRead: canRead)
        let windowStillPresent = try matches(kAXFocusedWindowAttribute, target.window)
        let fieldStillPresent = try matches(kAXFocusedUIElementAttribute, target.field)
        guard try document(in: target.window, canRead: canRead) == target.document, canRead()
        else { throw Failure(.focusUnavailable) }
        if fullyPresent, windowStillPresent, fieldStillPresent { return .confirmed }
        guard target.document != nil else { throw Failure(.focusUnavailable) }
        return .pending
    }

    private func validateEditor(_ target: Focus, requireFocused: Bool, canRead: () -> Bool) throws {
        let (field, window) = (target.field, target.window)
        func value(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
            guard canRead() else { throw Failure(.focusUnavailable) }
            return try attribute(element, key)
        }
        guard try value(window, kAXRoleAttribute) as? String == kAXWindowRole,
              try value(window, kAXMinimizedAttribute) as? Bool != true,
              try value(window, kAXModalAttribute) as? Bool != true,
              let owner = element(try value(field, kAXWindowAttribute)), CFEqual(owner, window),
              let top = element(try value(field, kAXTopLevelUIElementAttribute)), CFEqual(top, window)
        else { throw Failure(.focusUnavailable) }
        let role = try value(field, kAXRoleAttribute) as? String
        let subrole = try value(field, kAXSubroleAttribute) as? String
        let identifier = try value(field, kAXIdentifierAttribute) as? String
        let protected = try value(field, "AXProtectedContent") as? Bool == true
        let secure = try value(field, "AXSecureTextEntry") as? Bool == true
        guard !ProofreadFieldPolicy.isPrivate(role: role, subrole: subrole, identifier: identifier,
                                              protected: protected, secureEntry: secure, toolbar: false)
        else { throw Failure(.privateField) }
        guard role == kAXTextAreaRole else { throw Failure(.noEditableField) }
        if requireFocused {
            guard try value(field, kAXFocusedAttribute) as? Bool == true, canRead() else { throw Failure(.focusUnavailable) }
        }
        guard try value(field, kAXEnabledAttribute) as? Bool != false,
              try value(field, "AXEditable") as? Bool != false,
              canRead(), try settable(field, kAXValueAttribute)
        else { throw Failure(.notesReadOnly) }
        // Notes search fields, sidebars and sheets are outside an ordinary
        // document path, even if they happen to expose an editable text area.
        var node = element(try value(field, kAXParentAttribute))
        for _ in 0..<24 {
            guard let current = node, !CFEqual(current, window) else { break }
            let role = try value(current, kAXRoleAttribute) as? String
            let subrole = try value(current, kAXSubroleAttribute) as? String
            let identifier = try value(current, kAXIdentifierAttribute) as? String
            let protected = try value(current, "AXProtectedContent") as? Bool == true
            let secure = try value(current, "AXSecureTextEntry") as? Bool == true
            guard ![kAXSheetRole, kAXDrawerRole, kAXToolbarRole].contains(role ?? ""),
                  !ProofreadFieldPolicy.isPrivate(role: role, subrole: subrole, identifier: identifier,
                                                  protected: protected, secureEntry: secure, toolbar: false)
            else { throw Failure(.privateField) }
            guard role != nil, role != kAXApplicationRole, role != kAXWindowRole
            else { throw Failure(.focusUnavailable) }
            node = element(try value(current, kAXParentAttribute))
        }
        guard let node, CFEqual(node, window) else { throw Failure(.focusUnavailable) }
    }

    func extent(of field: AXUIElement, canRead: () -> Bool) throws -> Extent {
        guard canRead(), ((try attribute(field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1,
              canRead(), let selection = range(try attribute(field, kAXSelectedTextRangeAttribute)),
              canRead(), let length = try attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber,
              ProofreadTextSample.captureRange(length: length.intValue, selection: selection) != nil
        else { throw Failure(.textUnavailable) }
        return Extent(selection: selection, length: length.intValue)
    }

    func acceptsPasteItem(_ item: AXUIElement, in menu: AXUIElement, application: AXUIElement,
                          canRead: () -> Bool) -> Bool {
        func read(_ object: AXUIElement, _ name: String) -> CFTypeRef? {
            guard canRead(), AXUIElementSetMessagingTimeout(object, 0.025) == .success else { return nil }
            return try? attribute(object, name)
        }
        func plainShortcut(_ object: AXUIElement, _ key: String) -> Bool {
            (read(object, kAXMenuItemCmdCharAttribute) as? String)?.lowercased() == key &&
                (read(object, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue == 0
        }
        guard read(item, kAXRoleAttribute) as? String == kAXMenuItemRole,
              let parent = element(read(item, kAXParentAttribute)), CFEqual(parent, menu),
              read(item, kAXEnabledAttribute) as? Bool == true, plainShortcut(item, "v"),
              let heading = element(read(menu, kAXParentAttribute)),
              read(heading, kAXRoleAttribute) as? String == kAXMenuBarItemRole,
              let root = element(read(heading, kAXParentAttribute)),
              let bar = element(read(application, kAXMenuBarAttribute)), CFEqual(root, bar),
              let items = read(menu, kAXChildrenAttribute) as? [AXUIElement], items.count <= 64,
              items.contains(where: { plainShortcut($0, "c") }) else { return false }
        return canRead()
    }

    func pressedMenuItem(at point: CGPoint, in menu: AXUIElement, canRead: () -> Bool) -> AXUIElement? {
        guard canRead() else { return nil }
        let screen = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(screen, 0.025) == .success else { return nil }
        defer { AXUIElementSetMessagingTimeout(screen, 0) }
        var item: AXUIElement?
        guard AXUIElementCopyElementAtPosition(screen, Float(point.x), Float(point.y), &item) == .success,
              let item, isMenuFocus(item, in: menu, canRead: canRead), !CFEqual(item, menu) else { return nil }
        return item
    }

    func isMenuFocus(_ node: AXUIElement, in menu: AXUIElement, canRead: () -> Bool) -> Bool {
        guard canRead() else { return false }
        if CFEqual(node, menu) { return true }
        guard AXUIElementSetMessagingTimeout(node, 0.025) == .success,
              (try? attribute(node, kAXRoleAttribute)) as? String == kAXMenuItemRole,
              canRead(), let parent = element(try? attribute(node, kAXParentAttribute)) else { return false }
        return CFEqual(parent, menu) && canRead()
    }

    func capture(_ target: Focus, app: AXUIElement, timeout: Float, canRead: () -> Bool,
                 composition: () -> ProofreadComposition) throws -> ProofreadTextSample {
        func requireFocus() throws {
            guard try target.same(as: focus(app, timeout: timeout, canRead: canRead)), canRead()
            else { throw Failure(.focusUnavailable) }
        }
        func requireCommit() throws {
            let state = composition()
            guard state == .committed else {
                throw Failure(state == .composing ? .compositionActive : .compositionUnverifiable)
            }
        }
        try requireFocus()
        let before = try extent(of: target.field, canRead: canRead)
        let (selection, length) = (before.selection, before.length)
        guard let span = ProofreadTextSample.captureRange(length: length, selection: selection)
        else { throw Failure(.textUnavailable) }
        try requireCommit()
        // Recheck the focused pair immediately before the only body IPC.
        try requireCurrent(target, app: app, timeout: timeout, canRead: canRead)
        guard let text = try substring(target.field, span), text.utf16.count == span.length
        else { throw Failure(.textUnavailable) }
        guard try extent(of: target.field, canRead: canRead) == before else { throw Failure(.focusUnavailable) }
        try requireFocus()
        try requireCommit()
        guard canRead() else { throw Failure(.focusUnavailable) }
        return ProofreadTextSample(cursor: selection.location, length: length, offset: span.location,
                                   text: text, selectionLength: selection.length)
    }
}

struct ProofreadNotesInput {
    typealias Extent = ProofreadNotesAX.Extent
    enum Source: String { case key, menuPaste, markedText }
    enum Decision { case idle, wait(TimeInterval), reselected, unverified, commit(NSRange, Source) }

    private(set) var baseline: Extent?
    private(set) var sawValueChange = false
    private var sawSelectionChange = false
    private var source: Source?
    private var expires = TimeInterval.zero
    private var candidate: Extent?
    private var settleAt = TimeInterval.zero
    var hasPendingChange: Bool { sawValueChange || sawSelectionChange }

    mutating func reset(to extent: Extent? = nil) {
        self = Self()
        baseline = extent
    }

    mutating func establish(_ source: Source, at time: TimeInterval) {
        guard baseline != nil else { return }
        if self.source == .markedText, source == .key { return }
        self.source = source
        expires = time + 0.8
        candidate = nil
    }

    mutating func valueChanged() { sawValueChange = true }
    mutating func selectionChanged() { sawSelectionChange = true }

    mutating func observe(_ live: Extent, at now: TimeInterval, settlingFor interval: TimeInterval) -> Decision {
        guard let baseline else { reset(to: live); return .idle }
        guard live != baseline || sawValueChange || sawSelectionChange else { return .idle }
        guard let source, now < expires else {
            let selectionOnly = !sawValueChange
            reset(to: live)
            return selectionOnly ? .reselected : .unverified
        }
        guard sawValueChange else { return .wait(expires) }
        if candidate != live {
            candidate = live
            settleAt = now + interval
        }
        guard now >= settleAt else { return .wait(settleAt) }
        let edit = change(from: baseline, to: live, source: source)
        reset(to: live)
        return edit.map { .commit($0, source) } ?? .unverified
    }

    // The edit receipt supplies provenance. The caret and UTF-16 delta only
    // limit the range for that receipt, including bounded inserts and deletes.
    private func change(from old: Extent, to live: Extent, source: Source) -> NSRange? {
        guard live.selection.length == 0 else { return nil }
        let delta = live.length - old.length
        let inserted = delta + old.selection.length
        if inserted >= 0, live.selection.location == old.selection.location + inserted,
           inserted > 0 || source == .key && old.selection.length > 0 {
            return NSRange(location: old.selection.location, length: inserted)
        }
        if source == .key, delta < 0, old.selection.length == 0,
           live.selection.location == old.selection.location || live.selection.location == old.selection.location + delta {
            return NSRange(location: live.selection.location, length: 0)
        }
        return nil
    }

    @MainActor
    static func suggestions(_ candidates: [ProofreadEdit], in sentence: String) -> [ProofreadEdit] {
        ProofreadProtection.filter(candidates.filter { $0.confidence >= ProofreadFeedbackStore.initialThreshold },
                                   text: sentence, words: [])
    }
}
