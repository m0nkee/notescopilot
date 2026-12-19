import ApplicationServices
import Foundation

// Notes' scripting selection belongs to its note list. A live check is scoped
// to the visible editor's AX window and field and carries no persistent note ID.
@MainActor
struct ProofreadNotesAX {
    struct Focus {
        let window: AXUIElement
        let field: AXUIElement

        func same(as other: Self) -> Bool { CFEqual(window, other.window) && CFEqual(field, other.field) }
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
        return Focus(window: window, field: field)
    }

    func focus(_ app: AXUIElement, timeout: Float, canRead: () -> Bool) throws -> Focus {
        let target = try query(app, timeout: timeout, canRead: canRead)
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
        guard try value(field, kAXFocusedAttribute) as? Bool == true, canRead()
        else { throw Failure(.focusUnavailable) }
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
        guard try target.same(as: query(app, timeout: timeout, canRead: canRead)), canRead()
        else { throw Failure(.focusUnavailable) }
        return target
    }

    func capture(_ target: Focus, app: AXUIElement, timeout: Float, canRead: () -> Bool,
                 composition: () -> ProofreadComposition) throws -> ProofreadTextSample {
        func requireFocus() throws {
            guard try target.same(as: focus(app, timeout: timeout, canRead: canRead)), canRead()
            else { throw Failure(.focusUnavailable) }
        }
        func selectionAndLength() throws -> (NSRange, Int) {
            guard canRead(),
                  ((try attribute(target.field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1,
                  canRead(), let selection = range(try attribute(target.field, kAXSelectedTextRangeAttribute)),
                  canRead(), let length = try attribute(target.field, kAXNumberOfCharactersAttribute) as? NSNumber
            else { throw Failure(.textUnavailable) }
            return (selection, length.intValue)
        }
        func requireCommit() throws {
            let state = composition()
            guard state == .committed else {
                throw Failure(state == .composing ? .compositionActive : .compositionUnverifiable)
            }
        }
        try requireFocus()
        let (selection, length) = try selectionAndLength()
        guard let span = ProofreadTextSample.captureRange(length: length, selection: selection)
        else { throw Failure(.textUnavailable) }
        try requireCommit()
        // Recheck the focused pair immediately before the only body IPC.
        guard try target.same(as: query(app, timeout: timeout, canRead: canRead)), canRead()
        else { throw Failure(.focusUnavailable) }
        guard let text = try substring(target.field, span), text.utf16.count == span.length
        else { throw Failure(.textUnavailable) }
        let (selectionAfter, lengthAfter) = try selectionAndLength()
        guard selection == selectionAfter, length == lengthAfter else { throw Failure(.focusUnavailable) }
        try requireFocus()
        try requireCommit()
        guard canRead() else { throw Failure(.focusUnavailable) }
        return ProofreadTextSample(cursor: selection.location, length: length, offset: span.location,
                                   text: text, selectionLength: selection.length)
    }
}

// Local keyboard input is evidence of an edit, never of a note's identity.
// An AX value change by itself might instead be a reused editor showing a note.
struct ProofreadNotesInput {
    private var expires: TimeInterval?
    private static let grace: TimeInterval = 0.8

    mutating func key(at time: TimeInterval) { expires = time + Self.grace }
    mutating func reset() { expires = nil }
    func hasRecentKey(at time: TimeInterval) -> Bool { expires.map { time < $0 } ?? false }

    func permitsChange(from old: ProofreadTextSample, to new: ProofreadTextSample, at time: TimeInterval) -> Bool {
        guard hasRecentKey(at: time), new.hasCaret, let oldSelection = old.selectionLength,
              let edit = new.change(from: old, reported: false) else { return false }
        let replaced = edit.length - (new.length - old.length)
        guard replaced >= 0 else { return false }
        return (edit.location...NSMaxRange(edit)).contains(new.cursor) &&
            edit.location <= old.cursor && old.cursor + oldSelection <= edit.location + replaced
    }

    @MainActor
    static func suggestions(_ candidates: [ProofreadEdit], in sentence: String) -> [ProofreadEdit] {
        ProofreadProtection.filter(candidates.filter { $0.confidence >= ProofreadFeedbackStore.initialThreshold },
                                   text: sentence, words: [])
    }
}
