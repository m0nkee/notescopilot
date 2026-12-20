import ApplicationServices
import Foundation

// Notes does not populate AXDocument on macOS 15+/26+ because ICNote is
// CoreData-backed rather than NSDocument-backed. Resolve a public document
// identity in strict priority order:
// 1. Window AXDocument URL when populated by the host.
// 2. Single-note standalone window (IMCSingleNoteWindowIdentifier without a
//    note-list table) scoped to its AXWindow instance.
// 3. Main Notes window whose split group shows one selected note-list row,
//    corroborated by a non-prompting bounded Notes scripting selection URI.
// Otherwise fail closed to nil (manual-only checking, zero automatic reads).
@MainActor
struct ProofreadNotesAX {
    static let bodyIdentifier = "Note Body Text View"
    static let singleNoteWindowIdentifier = "IMCSingleNoteWindowIdentifier"
    static let noteListIdentifierPrefix = "ICMNoteListTableView"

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

    private struct ValidatedEditor {
        let surface: [String: CFTypeRef]
        let editor: [String: CFTypeRef]
        let bodyScrollArea: AXUIElement?
        let splitGroup: AXUIElement?
    }

    let attribute: (AXUIElement, String) throws -> CFTypeRef?
    let settable: (AXUIElement, String) throws -> Bool
    let substring: (AXUIElement, NSRange) throws -> String?
    let selectedMainNote: (TimeInterval) -> String?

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
        },
        selectedMainNote: { timeout in
            NotesBridge.shared.selectedNoteIDWithoutPrompt(timeout: timeout)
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

    private func properties(_ node: AXUIElement, _ keys: [String],
                            canRead: () -> Bool) throws -> [String: CFTypeRef] {
        guard canRead() else { throw Failure(.focusUnavailable) }
        var raw: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &raw)
        guard canRead() else { throw Failure(.focusUnavailable) }
        if status == .notImplemented || status == .attributeUnsupported {
            var values: [String: CFTypeRef] = [:]
            for key in keys {
                guard canRead() else { throw Failure(.focusUnavailable) }
                values[key] = try attribute(node, key)
            }
            return values
        }
        guard try Self.check(status), let values = raw as? [AnyObject], values.count == keys.count else {
            throw Failure(.focusUnavailable)
        }
        var result: [String: CFTypeRef] = [:]
        for (key, value) in zip(keys, values) {
            if value is NSNull { continue }
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.failure
                guard AXValueGetValue(value as! AXValue, .axError, &error) else { throw Failure(.focusUnavailable) }
                _ = try Self.check(error)
            } else {
                result[key] = value
            }
        }
        return result
    }

    private func query(_ app: AXUIElement, timeout: Float, canRead: () -> Bool) throws -> Focus {
        _ = AXUIElementSetMessagingTimeout(app, timeout)
        let pair = try properties(app, [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute], canRead: canRead)
        guard let window = element(pair[kAXFocusedWindowAttribute]),
              let field = element(pair[kAXFocusedUIElementAttribute]), canRead()
        else { throw Failure(.focusUnavailable) }
        _ = AXUIElementSetMessagingTimeout(window, timeout)
        _ = AXUIElementSetMessagingTimeout(field, timeout)
        return Focus(window: window, field: field, document: nil)
    }

    func document(in window: AXUIElement, canRead: () -> Bool) throws -> String? {
        guard canRead() else { throw Failure(.focusUnavailable) }
        return documentReference(try attribute(window, kAXDocumentAttribute))
    }

    private func documentReference(_ value: CFTypeRef?) -> String? {
        let name = (value as? URL)?.absoluteString ?? value as? String
        guard let name, name.utf8.count <= 4096, let url = URLComponents(string: name), url.scheme != nil,
              (!url.path.isEmpty && url.path != "/") || url.query?.isEmpty == false else { return nil }
        return name
    }

    private func windowContainsNoteList(_ container: AXUIElement, canRead: () -> Bool) throws -> Bool {
        guard let children = try attribute(container, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        for child in children.prefix(16) {
            guard canRead() else { throw Failure(.focusUnavailable) }
            let info = try properties(child, [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute], canRead: canRead)
            let role = info[kAXRoleAttribute] as? String
            let identifier = info[kAXIdentifierAttribute] as? String
            if role == kAXTableRole || role == kAXOutlineRole || identifier?.hasPrefix(Self.noteListIdentifierPrefix) == true {
                return true
            }
            if role == kAXScrollAreaRole, let nested = info[kAXChildrenAttribute] as? [AXUIElement] {
                for item in nested.prefix(8) {
                    guard canRead() else { throw Failure(.focusUnavailable) }
                    let nestedInfo = try properties(item, [kAXRoleAttribute, kAXIdentifierAttribute], canRead: canRead)
                    let nestedRole = nestedInfo[kAXRoleAttribute] as? String
                    let nestedID = nestedInfo[kAXIdentifierAttribute] as? String
                    if nestedRole == kAXTableRole || nestedRole == kAXOutlineRole ||
                        nestedID?.hasPrefix(Self.noteListIdentifierPrefix) == true {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func mainSplitHasSingleSelectedNote(_ splitGroup: AXUIElement, excluding bodyScrollArea: AXUIElement?,
                                              canRead: () -> Bool) throws -> Bool {
        guard let children = try attribute(splitGroup, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        var verifiedListCount = 0
        var singleSelection = false
        for child in children.prefix(16) {
            guard canRead() else { throw Failure(.focusUnavailable) }
            if let bodyScrollArea, CFEqual(child, bodyScrollArea) { continue }
            let info = try properties(child, [kAXRoleAttribute, kAXChildrenAttribute], canRead: canRead)
            guard info[kAXRoleAttribute] as? String == kAXScrollAreaRole,
                  let nested = info[kAXChildrenAttribute] as? [AXUIElement] else { continue }
            for item in nested.prefix(8) {
                guard canRead() else { throw Failure(.focusUnavailable) }
                let meta = try properties(item, [kAXRoleAttribute, kAXIdentifierAttribute], canRead: canRead)
                guard meta[kAXRoleAttribute] as? String == kAXTableRole,
                      (meta[kAXIdentifierAttribute] as? String)?.hasPrefix(Self.noteListIdentifierPrefix) == true else { continue }
                verifiedListCount += 1
                let rows = try attribute(item, kAXSelectedRowsAttribute) as? [AXUIElement]
                singleSelection = rows?.count == 1
            }
        }
        return verifiedListCount == 1 && singleSelection && canRead()
    }

    private func resolveDocument(window: AXUIElement, surface: [String: CFTypeRef], editor: [String: CFTypeRef],
                                 bodyScrollArea: AXUIElement?, splitGroup: AXUIElement?,
                                 timeout: Float, canRead: () -> Bool) throws -> String? {
        guard canRead() else { throw Failure(.focusUnavailable) }
        if let direct = documentReference(surface[kAXDocumentAttribute]) { return direct }
        guard editor[kAXIdentifierAttribute] as? String == Self.bodyIdentifier else { return nil }
        let windowID = surface[kAXIdentifierAttribute] as? String
        if windowID == Self.singleNoteWindowIdentifier {
            guard try !windowContainsNoteList(splitGroup ?? window, canRead: canRead), canRead() else { return nil }
            return documentReference("notes-window://single/\(CFHash(window))" as CFString)
        }
        guard surface[kAXMainAttribute] as? Bool == true,
              let splitGroup,
              try mainSplitHasSingleSelectedNote(splitGroup, excluding: bodyScrollArea, canRead: canRead),
              canRead(),
              let selected = selectedMainNote(min(Double(timeout), 0.05)),
              let verified = documentReference(selected as CFString),
              verified.hasPrefix("x-coredata://"),
              canRead() else { return nil }
        return verified
    }

    private func documentMatches(_ target: Focus, surface: [String: CFTypeRef], timeout: Float,
                                 canRead: () -> Bool) throws -> Bool {
        guard canRead() else { throw Failure(.focusUnavailable) }
        if let direct = documentReference(surface[kAXDocumentAttribute]) {
            return direct == target.document
        }
        guard let expected = target.document else { return true }
        if expected.hasPrefix("notes-window://single/") {
            return surface[kAXIdentifierAttribute] as? String == Self.singleNoteWindowIdentifier &&
                expected == "notes-window://single/\(CFHash(target.window))"
        }
        if expected.hasPrefix("x-coredata://") {
            guard surface[kAXMainAttribute] as? Bool == true,
                  let selected = selectedMainNote(min(Double(timeout), 0.05)),
                  canRead() else { return false }
            return selected == expected
        }
        return false
    }

    func requireCurrent(_ target: Focus, app: AXUIElement, timeout: Float, canRead: () -> Bool) throws {
        guard try target.sameEditor(as: query(app, timeout: timeout, canRead: canRead)) else {
            throw Failure(.focusUnavailable)
        }
        let surface = try properties(target.window, windowKeys, canRead: canRead)
        guard try documentMatches(target, surface: surface, timeout: timeout, canRead: canRead), canRead()
        else { throw Failure(.focusUnavailable) }
    }

    func focus(_ app: AXUIElement, timeout: Float, checkDocument: Bool = true, canRead: () -> Bool) throws -> Focus {
        let target = try query(app, timeout: timeout, canRead: canRead)
        let validated = try validateEditor(target, requireFocused: true, canRead: canRead)
        guard checkDocument else {
            guard try target.sameEditor(as: query(app, timeout: timeout, canRead: canRead)), canRead()
            else { throw Failure(.focusUnavailable) }
            return target
        }
        let doc = try resolveDocument(window: target.window, surface: validated.surface, editor: validated.editor,
                                      bodyScrollArea: validated.bodyScrollArea, splitGroup: validated.splitGroup,
                                      timeout: timeout, canRead: canRead)
        let identified = Focus(window: target.window, field: target.field, document: doc)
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
        let validated = try validateEditor(target, requireFocused: fullyPresent, canRead: canRead)
        guard try resolveDocument(window: target.window, surface: validated.surface, editor: validated.editor,
                                  bodyScrollArea: validated.bodyScrollArea, splitGroup: validated.splitGroup,
                                  timeout: timeout, canRead: canRead) == target.document
        else { throw Failure(.focusUnavailable) }
        let windowStillPresent = try matches(kAXFocusedWindowAttribute, target.window)
        let fieldStillPresent = try matches(kAXFocusedUIElementAttribute, target.field)
        let refreshedSurface = try properties(target.window, windowKeys, canRead: canRead)
        guard try documentMatches(target, surface: refreshedSurface, timeout: timeout, canRead: canRead),
              canRead()
        else { throw Failure(.focusUnavailable) }
        if fullyPresent, windowStillPresent, fieldStillPresent { return .confirmed }
        guard target.document != nil else { throw Failure(.focusUnavailable) }
        return .pending
    }

    private var windowKeys: [String] {
        [kAXRoleAttribute, kAXMinimizedAttribute, kAXModalAttribute,
         kAXDocumentAttribute, kAXIdentifierAttribute, kAXMainAttribute]
    }

    private func validateEditor(_ target: Focus, requireFocused: Bool, includeExtent: Bool = false,
                                canRead: () -> Bool) throws -> ValidatedEditor {
        let (field, window) = (target.field, target.window)
        let identity = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                        "AXProtectedContent", "AXSecureTextEntry", kAXParentAttribute]
        let surface = try properties(window, windowKeys, canRead: canRead)
        guard surface[kAXRoleAttribute] as? String == kAXWindowRole,
              surface[kAXMinimizedAttribute] as? Bool != true,
              surface[kAXModalAttribute] as? Bool != true
        else { throw Failure(.focusUnavailable) }
        let editorKeys = identity + [kAXWindowAttribute, kAXTopLevelUIElementAttribute,
                                    kAXFocusedAttribute, kAXEnabledAttribute, "AXEditable"]
        let editor = try properties(field, includeExtent ? editorKeys + extentKeys : editorKeys, canRead: canRead)
        guard let owner = element(editor[kAXWindowAttribute]), CFEqual(owner, window),
              let top = element(editor[kAXTopLevelUIElementAttribute]), CFEqual(top, window)
        else { throw Failure(.focusUnavailable) }
        func isPrivate(_ properties: [String: CFTypeRef]) -> Bool {
            ProofreadFieldPolicy.isPrivate(role: properties[kAXRoleAttribute] as? String,
                subrole: properties[kAXSubroleAttribute] as? String, identifier: properties[kAXIdentifierAttribute] as? String,
                protected: properties["AXProtectedContent"] as? Bool == true,
                secureEntry: properties["AXSecureTextEntry"] as? Bool == true, toolbar: false)
        }
        guard !isPrivate(editor) else { throw Failure(.privateField) }
        guard editor[kAXRoleAttribute] as? String == kAXTextAreaRole else { throw Failure(.noEditableField) }
        guard !requireFocused || editor[kAXFocusedAttribute] as? Bool == true else { throw Failure(.focusUnavailable) }
        guard editor[kAXEnabledAttribute] as? Bool != false, editor["AXEditable"] as? Bool != false,
              canRead(), try settable(field, kAXValueAttribute)
        else { throw Failure(.notesReadOnly) }
        // Notes search fields, sidebars and sheets are outside an ordinary
        // document path, even if they happen to expose an editable text area.
        let bodyScrollArea = element(editor[kAXParentAttribute])
        var splitGroup: AXUIElement?
        var node = bodyScrollArea
        for _ in 0..<24 {
            guard let current = node, !CFEqual(current, window) else { break }
            let parent = try properties(current, identity, canRead: canRead)
            let role = parent[kAXRoleAttribute] as? String
            guard ![kAXSheetRole, kAXDrawerRole, kAXToolbarRole].contains(role ?? ""),
                  !isPrivate(parent)
            else { throw Failure(.privateField) }
            guard role != nil, role != kAXApplicationRole, role != kAXWindowRole
            else { throw Failure(.focusUnavailable) }
            if role == kAXSplitGroupRole, splitGroup == nil { splitGroup = current }
            node = element(parent[kAXParentAttribute])
        }
        guard let node, CFEqual(node, window), canRead() else { throw Failure(.focusUnavailable) }
        return ValidatedEditor(surface: surface, editor: editor, bodyScrollArea: bodyScrollArea, splitGroup: splitGroup)
    }

    private var extentKeys: [String] { [kAXSelectedTextRangesAttribute, kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute] }

    func extent(of field: AXUIElement, canRead: () -> Bool) throws -> Extent {
        try extent(from: properties(field, extentKeys, canRead: canRead))
    }

    private func extent(from values: [String: CFTypeRef]) throws -> Extent {
        guard (values[kAXSelectedTextRangesAttribute] as? [Any] ?? []).count <= 1,
              let selection = range(values[kAXSelectedTextRangeAttribute]),
              let length = values[kAXNumberOfCharactersAttribute] as? NSNumber,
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
        func editorExtent() throws -> Extent {
            guard try target.sameEditor(as: query(app, timeout: timeout, canRead: canRead))
            else { throw Failure(.focusUnavailable) }
            let validated = try validateEditor(target, requireFocused: true, includeExtent: true, canRead: canRead)
            guard try resolveDocument(window: target.window, surface: validated.surface, editor: validated.editor,
                                      bodyScrollArea: validated.bodyScrollArea, splitGroup: validated.splitGroup,
                                      timeout: timeout, canRead: canRead) == target.document,
                  canRead() else { throw Failure(.focusUnavailable) }
            return try extent(from: validated.editor)
        }
        func requireCommit() throws {
            let state = composition()
            guard state == .committed else {
                throw Failure(state == .composing ? .compositionActive : .compositionUnverifiable)
            }
        }
        // Verify composition and full editor/document/extent state strictly
        // before and after the single bounded body IPC.
        try requireCommit()
        let before = try editorExtent()
        let (selection, length) = (before.selection, before.length)
        guard let span = ProofreadTextSample.captureRange(length: length, selection: selection)
        else { throw Failure(.textUnavailable) }
        ProofreadTrace.record("notes-read", "bounded IPC")
        guard let text = try substring(target.field, span), text.utf16.count == span.length
        else { throw Failure(.textUnavailable) }
        try requireCommit()
        guard try editorExtent() == before, canRead() else { throw Failure(.focusUnavailable) }
        ProofreadTrace.record("notes-read", "verified")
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
