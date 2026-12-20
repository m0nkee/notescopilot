import AppKit
import Carbon

// The same metadata binding supports the status badge and the text pipeline.
// It can be discovered without asking the window or editor for any text.
@MainActor
struct ProofreadEditorFocus {
    let app: NSRunningApplication
    let field: AXUIElement
    let window: AXUIElement
    let page: AXUIElement?
    let notesDocument: String?

    init(app: NSRunningApplication, field: AXUIElement, window: AXUIElement, page: AXUIElement?, notesDocument: String? = nil) {
        self.app = app
        self.field = field
        self.window = window
        self.page = page
        self.notesDocument = notesDocument
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return app.processIdentifier == other.app.processIdentifier && CFEqual(window, other.window) &&
            CFEqual(field, other.field) && page == other.page && notesDocument == other.notesDocument
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        if let rect = AXText.rect(AXText.attribute(element, "AXFrame")) { return rect }
        guard let position = AXText.attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = AXText.attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    var windowViewport: CGRect? {
        guard AXText.attribute(window, kAXMinimizedAttribute) as? Bool != true else { return nil }
        return frame(window)
    }

    func frames() -> (viewport: CGRect, window: CGRect)? {
        guard let windowFrame = windowViewport, let fieldFrame = frame(field) else { return nil }
        var clipped = windowFrame.intersection(fieldFrame)
        var ancestor = AXText.element(field, kAXParentAttribute)
        for _ in 0..<32 {
            guard let node = ancestor, !CFEqual(node, window) else { break }
            let role = AXText.attribute(node, kAXRoleAttribute) as? String
            if role == kAXScrollAreaRole || role == "AXWebArea" || role == "AXClipView" {
                if let frame = frame(node) { clipped = clipped.intersection(frame) }
            }
            ancestor = AXText.element(node, kAXParentAttribute)
        }
        return (clipped, windowFrame)
    }
}

@MainActor
struct ProofreadHost {
    static let knownApps = ["com.apple.Notes": "Notes", "com.apple.TextEdit": "TextEdit",
                            "com.google.Chrome": "Chrome", "com.apple.Safari": "Safari",
                            "com.stablyai.orca": "Orca", "com.tencent.xinWeChat": "WeChat",
                            "com.electron.lark": "Lark", "com.bytedance.macos.feishu": "Feishu"]
    let app: NSRunningApplication
    let field: AXUIElement
    let window: AXUIElement
    let page: AXUIElement?
    let document: String?
    let scope: String
    let notesDocument: String?
    var isNotesObservation: Bool { scope == NotesBridge.notesBundleID }

    init(app: NSRunningApplication, field: AXUIElement, window: AXUIElement, page: AXUIElement?, document: String?,
         scope: String, notesDocument: String? = nil) {
        self.app = app
        self.field = field
        self.window = window
        self.page = page
        self.document = document
        self.scope = scope
        self.notesDocument = notesDocument
    }

    private static func notesQuery<T>(_ app: NSRunningApplication, timeout: Float? = nil, endingBy: TimeInterval? = nil,
                                      canRead: () -> Bool,
                                      onPause: (ProofreadInputPause) -> Void,
                                      _ query: (AXUIElement, Float, () -> Bool) throws -> T) -> T? {
        let now = ProcessInfo.processInfo.systemUptime
        let deadline = min(now + (timeout.map(Double.init) ?? 0.16), endingBy ?? .infinity)
        return withoutActuallyEscaping(canRead) { read in
            func permitted() -> Bool {
                read() && AXIsProcessTrusted() && !IsSecureEventInputEnabled() &&
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier &&
                    ProcessInfo.processInfo.systemUptime < deadline
            }
            do {
                guard permitted() else { throw ProofreadNotesAX.Failure(.focusUnavailable) }
                let messageTimeout = min(timeout ?? 0.05, Float(deadline - now))
                let value = try query(AXUIElementCreateApplication(app.processIdentifier), messageTimeout, permitted)
                guard permitted() else { throw ProofreadNotesAX.Failure(.focusUnavailable) }
                return value
            } catch let failure as ProofreadNotesAX.Failure {
                let pause = ProcessInfo.processInfo.systemUptime >= deadline ? .editorTimedOut : failure.pause
                ProofreadTrace.record("notes-editor", pause.rawValue)
                onPause(pause)
                return nil
            } catch {
                onPause(.focusUnavailable)
                return nil
            }
        }
    }

    private static var browserBundles: [URL: Bool] = [:]

    private static func isBrowser(_ app: NSRunningApplication) -> Bool {
        let id = identity(app)
        if ["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "com.microsoft.edgemac",
            "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]
            .contains(where: { id == $0 || id.hasPrefix($0 + ".") }) { return true }
        guard let url = app.bundleURL else { return false }
        if let result = browserBundles[url] { return result }
        let types = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        let browser = schemes.contains("http") && schemes.contains("https")
        browserBundles[url] = browser
        return browser
    }

    private struct FieldMetadata {
        let role: String?
        let parent: AXUIElement?
        let isPrivate: Bool
        let editable: Bool?
        let enabled: Bool?

        init(_ field: AXUIElement, canRead: () -> Bool = { true }) {
            let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, "AXDOMIdentifier",
                        "AXProtectedContent", "AXSecureTextEntry", kAXParentAttribute, "AXEditable", kAXEnabledAttribute]
            var raw: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(field, keys as CFArray, [], &raw)
            let attributes = raw as? [AnyObject]
            func value(_ index: Int) -> CFTypeRef? {
                guard canRead() else { return nil }
                if status == .success, let attributes, attributes.count == keys.count { return attributes[index] }
                guard [.success, .notImplemented, .attributeUnsupported].contains(status) else { return nil }
                return AXText.attribute(field, keys[index])
            }
            role = value(0) as? String
            let identifier = [value(2) as? String, value(3) as? String].compactMap { $0 }.joined(separator: " ")
            isPrivate = ProofreadFieldPolicy.isPrivate(role: role, subrole: value(1) as? String, identifier: identifier,
                protected: value(4) as? Bool == true, secureEntry: value(5) as? Bool == true, toolbar: role == kAXToolbarRole)
            if let owner = value(6), CFGetTypeID(owner) == AXUIElementGetTypeID() { parent = (owner as! AXUIElement) }
            else { parent = nil }
            editable = value(7) as? Bool
            enabled = value(8) as? Bool
        }

        func canObserve(_ field: AXUIElement) -> Bool {
            let textRole = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains { $0 == role }
            guard textRole || editable == true else { return false }
            return ProofreadFieldPolicy.canObserve(textRole: textRole, editable: editable, enabled: enabled,
                settableValue: editable != true && enabled != false && textRole && AXText.isSettable(field, kAXValueAttribute))
        }
    }

    static func identity(_ app: NSRunningApplication) -> String {
        app.bundleIdentifier ?? app.localizedName ?? String(app.processIdentifier)
    }

    static func focused(_ app: NSRunningApplication, applicationTimeout: Float? = nil,
                        forManualSelection: Bool = false, onPause: (ProofreadInputPause) -> Void = { _ in },
                        canRead: () -> Bool = { true }) -> Self? {
        guard let editor = focusedEditor(app, applicationTimeout: applicationTimeout, forManualSelection: forManualSelection,
                                         onPause: onPause, canRead: canRead) else { return nil }
        return bound(to: editor, forManualSelection: forManualSelection, onPause: onPause, canRead: canRead)
    }

    static func focusedEditor(_ app: NSRunningApplication, applicationTimeout: Float? = nil,
                              forManualSelection: Bool = false, checkNotesDocument: Bool = true,
                              onPause: (ProofreadInputPause) -> Void = { _ in },
                              canRead: () -> Bool = { true }) -> ProofreadEditorFocus? {
        let id = identity(app)
        func reject(_ reason: ProofreadInputPause) -> ProofreadEditorFocus? {
            onPause(reason)
            ProofreadTrace.record("binding", reason.rawValue)
            return nil
        }
        guard AXIsProcessTrusted() else { return reject(.accessibilityUnavailable) }
        guard !IsSecureEventInputEnabled() else { return reject(.privateField) }
        func foreground() -> Bool {
            canRead() && FrontmostTracker.isHost(app) && !IsSecureEventInputEnabled() &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }
        guard foreground() else { return reject(.focusUnavailable) }
        ProofreadTrace.record("binding-start", id)
        if id == NotesBridge.notesBundleID, !forManualSelection {
            return notesQuery(app, timeout: applicationTimeout, canRead: foreground, onPause: onPause) { ax, timeout, allowed in
                let target = try ProofreadNotesAX.system.focus(ax, timeout: timeout, checkDocument: checkNotesDocument, canRead: allowed)
                return ProofreadEditorFocus(app: app, field: target.field, window: target.window, page: nil,
                                            notesDocument: target.document)
            }
        }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, applicationTimeout ?? 0.12)
        guard let window = AXText.element(ax, kAXFocusedWindowAttribute), foreground(),
              let focus = InputFieldBridge.focusedElement(in: app, application: ax,
                   fallbackTimeout: applicationTimeout == nil ? 0.12 : nil), foreground() else {
            return reject(.focusUnavailable)
        }
        var page: AXUIElement?, editor: AXUIElement?, node: AXUIElement? = focus
        var reachedWindow = false
        // Find proxies and editable ancestors without reading any document text.
        for _ in 0..<24 {
            guard let current = node, foreground() else { break }
            let metadata = FieldMetadata(current, canRead: foreground)
            guard let role = metadata.role else { return reject(.focusUnavailable) }
            guard !metadata.isPrivate else { return reject(.privateField) }
            if CFEqual(current, window) { reachedWindow = true; break }
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            if role == "AXWebArea", page == nil { page = current }
            if editor == nil, role != "AXWebArea", metadata.canObserve(current) { editor = current }
            node = metadata.parent
        }
        if page == nil, isBrowser(app) { return reject(.privateField) }
        guard foreground(), let field = forManualSelection ? (editor ?? focus) : editor else { return reject(.noEditableField) }
        if let owner = AXText.element(field, kAXWindowAttribute) {
            guard CFEqual(owner, window) else { return reject(.focusUnavailable) }
        } else if !reachedWindow { return reject(.focusUnavailable) }
        guard foreground() else { return reject(.focusUnavailable) }
        return ProofreadEditorFocus(app: app, field: field, window: window, page: page)
    }

    static func bound(to editor: ProofreadEditorFocus, forManualSelection: Bool = false,
                      onPause: (ProofreadInputPause) -> Void = { _ in }, canRead: () -> Bool = { true }) -> Self? {
        let (app, field, window, page) = (editor.app, editor.field, editor.window, editor.page)
        let id = identity(app)
        func foreground() -> Bool {
            canRead() && !IsSecureEventInputEnabled() &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }
        guard foreground() else { onPause(.focusUnavailable); return nil }
        if id == NotesBridge.notesBundleID, !forManualSelection {
            let source = editor.notesDocument.map { doc -> String in
                if doc.hasPrefix("notes-window://single/") { return "single-window" }
                if doc.hasPrefix("x-coredata://") { return "main-selection" }
                return "ax-document"
            } ?? "none"
            ProofreadTrace.record("binding", "\(id) bound ax-editor document-reference=\(editor.notesDocument != nil) source=\(source)")
            return Self(app: app, field: field, window: window, page: nil, document: nil, scope: id,
                        notesDocument: editor.notesDocument)
        }
        guard ((AXText.attribute(field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1 else {
            onPause(.focusUnavailable)
            return nil
        }
        let source = page ?? window
        let value = AXText.attribute(source, page == nil ? kAXDocumentAttribute : kAXURLAttribute)
        let doc = (value as? URL)?.absoluteString ?? value as? String
        if let doc, page != nil, let scheme = URL(string: doc)?.scheme?.lowercased(),
           ["chrome", "chrome-extension", "edge", "about", "moz-extension", "safari-extension"].contains(scheme) {
            onPause(.privateField)
            return nil
        }
        guard foreground() else { onPause(.focusUnavailable); return nil }
        ProofreadTrace.record("binding", "\(id) bound web=\(page != nil) document=\(doc != nil)")
        return Self(app: app, field: field, window: window, page: page, document: doc, scope: id)
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return editorFocus.same(as: other.editorFocus) && document == other.document
    }

    var editorFocus: ProofreadEditorFocus {
        ProofreadEditorFocus(app: app, field: field, window: window, page: page, notesDocument: notesDocument)
    }
    var composition: ProofreadComposition { compositionState() }

    func compositionState(input: HostShortcutInputSource = .current, onMarkedText: (NSRange) -> Void = { _ in },
                          verifyMetadata: Bool = true,
                          canRead: () -> Bool = { true }) -> ProofreadComposition {
        Self.composition(of: editorFocus, input: input, onMarkedText: onMarkedText,
                         verifyMetadata: verifyMetadata, canRead: canRead)
    }

    static func composition(of editor: ProofreadEditorFocus, input: HostShortcutInputSource = .current,
                            onMarkedText: (NSRange) -> Void = { _ in },
                            verifyMetadata: Bool = true,
                            canRead: () -> Bool = { true }) -> ProofreadComposition {
        let (app, field) = (editor.app, editor.field)
        let scope = identity(app)
        ProofreadTrace.record("ime-start", "\(scope) source=\(input)")
        guard canRead(), !IsSecureEventInputEnabled(), input != .unsupported else { return .unknown }
        if verifyMetadata {
            let metadata = FieldMetadata(field, canRead: canRead)
            guard metadata.role != nil, !metadata.isPrivate, canRead() else { return .unknown }
        }
        let candidateWindowIsAbsent: Bool?
        if input == .chineseIME {
            let application = AXUIElementCreateApplication(app.processIdentifier)
            candidateWindowIsAbsent = scope == NotesBridge.notesBundleID
                ? AXText.chineseCandidateWindowIsAbsent(timeout: 0.04, in: application, canRead: canRead)
                : AXText.chineseCandidateWindowIsAbsent(in: application, canRead: canRead)
        } else {
            candidateWindowIsAbsent = true
        }
        if candidateWindowIsAbsent == false, scope != NotesBridge.notesBundleID {
            ProofreadTrace.record("ime", "\(scope) candidate-present")
            return .composing
        }
        guard canRead() else { return .unknown }
        var raw: CFTypeRef?
        let status: AXError
        if scope == NotesBridge.notesBundleID {
            // AppKit's Notes text view advertises this marked range via AX.
            // Only accept its absence in a keyboard layout, or a decoded empty range.
            status = AXUIElementCopyAttributeValue(field, "AXTextInputMarkedRange" as CFString, &raw)
        } else {
            status = AXUIElementCopyAttributeValue(field, "AXMarkedTextRange" as CFString, &raw)
        }
        ProofreadTrace.record("ime", "\(scope) source=\(input) marked-status=\(status.rawValue)")
        var markedLength: Int?
        switch status {
        case .success:
            guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return .unknown }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.length >= 0 else { return .unknown }
            ProofreadTrace.record("ime", "\(scope) marked-length=\(range.length)")
            markedLength = range.length
            if range.length > 0, range.location >= 0, range.location != NSNotFound, canRead() {
                onMarkedText(NSRange(location: range.location, length: range.length))
            }
        default: markedLength = nil
        }
        let secondaryAttribute = scope == NotesBridge.notesBundleID ? "AXMarkedTextRange" : "AXTextInputMarkedRange"
        if markedLength == nil, canRead() {
            var secondaryRaw: CFTypeRef?
            let secondaryStatus = AXUIElementCopyAttributeValue(field, secondaryAttribute as CFString, &secondaryRaw)
            if secondaryStatus == .success {
                guard let secondaryRaw, CFGetTypeID(secondaryRaw) == AXValueGetTypeID() else { return .unknown }
                var range = CFRange()
                guard AXValueGetValue(secondaryRaw as! AXValue, .cfRange, &range), range.length >= 0 else { return .unknown }
                markedLength = range.length
                if range.length > 0, range.location >= 0, range.location != NSNotFound, canRead() {
                    onMarkedText(NSRange(location: range.location, length: range.length))
                }
            }
        }
        if scope != NotesBridge.notesBundleID, markedLength == nil, canRead(),
           let markers = AXText.attribute(field, "AXMarkedTextMarkerRange"),
           CFGetTypeID(markers) == AXTextMarkerRangeGetTypeID() {
            let range = markers as! AXTextMarkerRange
            markedLength = CFEqual(AXTextMarkerRangeCopyStartMarker(range), AXTextMarkerRangeCopyEndMarker(range)) ? 0 : 1
        }
        guard canRead() else { return .unknown }
        return ProofreadFieldPolicy.composition(isKeyboardLayout: input == .layout, markedLength: markedLength,
            markedUnavailable: markedLength == nil && [.noValue, .attributeUnsupported, .notImplemented].contains(status),
            candidateWindowIsAbsent: candidateWindowIsAbsent)
    }
    func textSample(endingBy deadline: TimeInterval? = nil, onPause: (ProofreadInputPause) -> Void = { _ in },
                    canRead: () -> Bool = { true }) -> ProofreadTextSample? {
        ProofreadTrace.record("capture-start", scope)
        if isNotesObservation {
            let target = ProofreadNotesAX.Focus(window: window, field: field, document: notesDocument)
            return Self.notesQuery(app, endingBy: deadline, canRead: canRead, onPause: onPause) { ax, timeout, allowed in
                let sample = try ProofreadNotesAX.system.capture(target, app: ax, timeout: timeout, canRead: allowed) {
                    compositionState(verifyMetadata: false, canRead: allowed)
                }
                ProofreadTrace.record("capture", "\(scope) bounded offset=\(sample.offset) span=\(sample.end - sample.offset)")
                return sample
            }
        }
        guard canRead(), !IsSecureEventInputEnabled(), let length = textLength else {
            ProofreadTrace.record("capture", "\(scope) no-bounded-length")
            return nil
        }
        let selection = selectedRange
        guard let span = ProofreadTextSample.captureRange(length: length, selection: selection), canRead(),
              let text = text(in: span, fieldLength: length, canRead: canRead), canRead() else {
            ProofreadTrace.record("capture", "\(scope) range-text-unavailable")
            return nil
        }
        guard selectedRange == selection, canRead(), textLength == length, canRead(), !IsSecureEventInputEnabled() else {
            ProofreadTrace.record("capture", "\(scope) caret-or-length-moved")
            return nil
        }
        let cursor = selection?.location ?? length
        ProofreadTrace.record("capture", "\(scope) bounded offset=\(span.location) span=\(span.length) caret=\(cursor) length=\(length)")
        return ProofreadTextSample(cursor: cursor, length: length, offset: span.location, text: text,
                                   selectionLength: selection?.length)
    }

    func notesMenuFocus(endingBy deadline: TimeInterval, onPause: (ProofreadInputPause) -> Void,
                        canRead: () -> Bool) -> ProofreadNotesAX.MenuFocus? {
        let target = ProofreadNotesAX.Focus(window: window, field: field, document: notesDocument)
        return Self.notesQuery(app, endingBy: deadline, canRead: canRead, onPause: onPause) { ax, timeout, allowed in
            try ProofreadNotesAX.system.menuFocus(target, in: ax, timeout: timeout, canRead: allowed)
        }
    }

    func notesExtent(onPause: (ProofreadInputPause) -> Void, canRead: () -> Bool) -> ProofreadNotesAX.Extent? {
        let target = ProofreadNotesAX.Focus(window: window, field: field, document: notesDocument)
        return Self.notesQuery(app, canRead: canRead, onPause: onPause) { ax, timeout, allowed in
            try ProofreadNotesAX.system.requireCurrent(target, app: ax, timeout: timeout, canRead: allowed)
            let extent = try ProofreadNotesAX.system.extent(of: field, canRead: allowed)
            try ProofreadNotesAX.system.requireCurrent(target, app: ax, timeout: timeout, canRead: allowed)
            return extent
        }
    }

    var textLength: Int? { (AXText.attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue }

    var selectedRange: NSRange? {
        guard let range = AXText.range(of: field), range.location >= 0, range.location != NSNotFound,
              range.length >= 0, range.length <= Int.max - range.location else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    var selectedText: String? { AXText.attribute(field, kAXSelectedTextAttribute) as? String }

    func text(in span: NSRange, fieldLength: Int, canRead: () -> Bool = { true }) -> String? {
        guard canRead(), !IsSecureEventInputEnabled(), span.location >= 0, span.location <= fieldLength,
              span.length >= 0, span.length <= fieldLength - span.location,
              span.length <= ProofreadTextSample.wholeFieldLimit else { return nil }
        let metadata = FieldMetadata(field, canRead: canRead)
        guard metadata.role != nil, !metadata.isPrivate, canRead() else { return nil }
        if let text = ExplainCapture.substring(field, span.location, span.length) { return text }
        var range = CFRange(location: span.location, length: span.length)
        if canRead(), let parameter = AXValueCreate(.cfRange, &range),
           let value = AXText.parameter(field, kAXAttributedStringForRangeParameterizedAttribute, parameter) as? NSAttributedString,
           value.length == span.length { return value.string }
        // AXValue has no start/length argument. Only request it if the separate
        // character count demonstrates it is a small field, and reject drift.
        guard canRead(), fieldLength <= ProofreadTextSample.wholeFieldLimit,
              let value = AXText.attribute(field, kAXValueAttribute) as? String, value.utf16.count == fieldLength,
              let slice = Range(span, in: value) else { return nil }
        return String(value[slice])
    }

    var visibleCharacters: NSRange? {
        guard let range = AXText.range(of: field, attribute: kAXVisibleCharacterRangeAttribute),
              range.location >= 0, range.length >= 0, range.location < Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    var windowViewport: CGRect? { editorFocus.windowViewport }

    func viewport() -> CGRect? { editorFocus.frames()?.viewport }
    func formatting(in r: CFRange, matching original: String) -> NSDictionary? {
        ProofreadEditFormatting.uniform(attributedText(in: r), matching: original)
    }

    func attributedText(in r: CFRange) -> NSAttributedString? {
        var range = r
        guard !IsSecureEventInputEnabled() else { return nil }
        let metadata = FieldMetadata(field)
        guard metadata.role != nil, !metadata.isPrivate,
              let value = AXValueCreate(.cfRange, &range) else { return nil }
        return AXText.parameter(field, kAXAttributedStringForRangeParameterizedAttribute, value) as? NSAttributedString
    }

}

@MainActor
struct ProofreadSnapshot {
    let host: ProofreadHost
    let sentence: ProofreadSentence
    let sample: ProofreadTextSample

    func current(timeout: Float? = nil, canRead: () -> Bool = { true }) -> Bool {
        verifiedSample(requireSameSelection: true, timeout: timeout, canRead: canRead) != nil
    }

    func verifiedSample(requireSameSelection: Bool, selected expected: NSRange? = nil, timeout: Float? = nil,
                        onPause: (ProofreadInputPause) -> Void = { _ in },
                        canRead: () -> Bool = { true }) -> ProofreadTextSample? {
        // Notes' bounded capture already validates focus, privacy and
        // composition on both sides of the range read.
        if host.isNotesObservation, expected == nil {
            guard let observed = host.textSample(onPause: onPause, canRead: canRead),
                  requireSameSelection ? observed == sample : observed.sameText(as: sample) else { return nil }
            return observed
        }
        guard host.same(as: ProofreadHost.focused(host.app, applicationTimeout: timeout, onPause: onPause, canRead: canRead)),
              host.compositionState(canRead: canRead) == .committed,
              expected == nil || (canRead() && host.selectedRange == expected),
              let observed = host.textSample(onPause: onPause, canRead: canRead),
              requireSameSelection ? observed == sample : observed.sameText(as: sample),
              canRead(), host.compositionState(canRead: canRead) == .committed else { return nil }
        return observed
    }

    func range(_ edit: ProofreadEdit) -> CFRange {
        CFRange(location: sentence.offset + edit.range.location, length: edit.range.length)
    }

    func geometry(_ edit: ProofreadEdit, visible: NSRange?, viewport: CGRect?) -> ProofreadGeometry {
        let target = range(edit)
        var offset = target.location
        let parts = edit.old.map { character in
            let length = character.utf16.count
            defer { offset += length }
            return NSRange(location: offset, length: length)
        }
        return ProofreadGeometry.resolve(parts, visible: visible, viewport: viewport) { part in
            let rect = AXText.bounds(host.field, CFRange(location: part.location, length: part.length))
            ProofreadTrace.record("glyph-geometry", "\(host.scope) range=\(part) ax=\(String(describing: rect))")
            return rect
        }
    }

    struct Replacement {
        let target: CFRange
        let sampleRange: NSRange
        let formatting: NSDictionary
        let usesPaste: Bool
    }

    func replacement(_ edit: ProofreadEdit, forPresentation: Bool = false, timeout: Float? = nil,
                     canRead: () -> Bool = { true }) -> Replacement? {
        guard !host.isNotesObservation, InputFieldBridge.hasHostBoundWriteTransaction else { return nil }
        guard let source = Range(edit.range, in: sentence.text),
              sentence.text[source].utf16.elementsEqual(edit.old.utf16), !edit.old.isEmpty, !edit.new.isEmpty,
              !edit.old.utf16.elementsEqual(edit.new.utf16), sample.isComplete,
              sample.length - edit.old.utf16.count + edit.new.utf16.count <= ProofreadTextSample.wholeFieldLimit else { return nil }
        guard (host.scope != NotesBridge.notesBundleID && host.page == nil) || host.document?.isEmpty == false else { return nil }
        let target = range(edit)
        let span = NSRange(location: target.location, length: target.length)
        guard let source = Range(span, in: sample.text), sample.text[source].utf16.elementsEqual(edit.old.utf16),
              canRead(), let live = verifiedSample(requireSameSelection: false, timeout: timeout, canRead: canRead) else { return nil }
        let userSelectedTarget = live.cursor == span.location && live.selectionLength == span.length
        // Cross-process AX range commands carry neither the expected text nor a document revision.
        // The editor can execute a queued command after that absolute range has moved.
        guard forPresentation || userSelectedTarget, canRead(),
              let formatting = host.formatting(in: target, matching: edit.old), canRead() else { return nil }
        let usesPaste = host.page != nil || !AXText.isSettable(host.field, kAXSelectedTextAttribute)
        return Replacement(target: target, sampleRange: span, formatting: formatting, usesPaste: usesPaste)
    }

    enum Outcome { case verified(ProofreadSnapshot), notWritten, uncertain }

    private func readyToWrite(_ edit: ProofreadEdit, prepared: Replacement?, timeout: Float? = nil,
                              permitted: () -> Bool) -> Replacement? {
        guard permitted(), let current = replacement(edit, timeout: timeout, canRead: permitted),
              prepared.map({ $0.sampleRange == current.sampleRange && $0.formatting == current.formatting &&
                  $0.usesPaste == current.usesPaste }) ?? true,
              permitted(), host.same(as: ProofreadHost.focused(host.app, applicationTimeout: timeout, canRead: permitted)), permitted(),
              host.selectedText?.utf16.elementsEqual(edit.old.utf16) == true,
              permitted(), host.selectedRange == current.sampleRange, permitted() else { return nil }
        return current
    }

    func dispatchNative(_ edit: ProofreadEdit, prepared: Replacement? = nil, timeout: Float? = nil,
                        permitted: () -> Bool) -> Replacement? {
        guard host.page == nil, let ready = readyToWrite(edit, prepared: prepared, timeout: timeout, permitted: permitted),
              !ready.usesPaste else { return nil }
        if timeout != nil {
            guard AXUIElementSetMessagingTimeout(host.field, 0.050) == .success, permitted() else { return nil }
        }
        defer { if timeout != nil { AXUIElementSetMessagingTimeout(host.field, 0) } }
        let result = AXUIElementSetAttributeValue(host.field, kAXSelectedTextAttribute as CFString, edit.new as CFString)
        ProofreadTrace.record("write-dispatch", "\(host.scope) selected-text status=\(result.rawValue)")
        // Verification uses the resulting document. Neither a false receipt nor
        // a transport timeout permits a second write or delivery of the same Tab.
        return ready
    }

    func apply(_ edit: ProofreadEdit, prepared: Replacement, valid: () -> Bool) async -> Outcome {
        guard valid(), ResultWriteClaim.begin() else { return .notWritten }
        defer { ResultWriteClaim.end() }
        if !prepared.usesPaste {
            guard let written = dispatchNative(edit, prepared: prepared, permitted: valid) else { return .notWritten }
            return verifyWrite(edit, prepared: written, valid: valid)
        }
        var dispatched = false
        var outcome = Outcome.uncertain
        _ = await InputFieldBridge.writeVerified(edit.new, into: host.app, at: prepared.target, isReady: { _ in
            readyToWrite(edit, prepared: prepared, permitted: valid) != nil
        }, willDispatch: {
            dispatched = true
            ProofreadTrace.record("write-dispatch", "\(host.scope) paste into existing selection")
        }, readBack: {
            outcome = verifyWrite(edit, prepared: prepared, valid: valid)
            if case .verified = outcome { return .verified }
            guard valid(), verifiedSample(requireSameSelection: false, selected: prepared.sampleRange, canRead: valid) != nil else {
                return .changed
            }
            return .pending
        })
        return dispatched ? outcome : .notWritten
    }

    func verifyWrite(_ edit: ProofreadEdit, prepared: Replacement, valid: () -> Bool) -> Outcome {
        let expected = (sample.text as NSString).replacingCharacters(in: prepared.sampleRange, with: edit.new)
        let writtenRange = CFRange(location: prepared.target.location, length: edit.new.utf16.count)
        guard valid(), host.same(as: ProofreadHost.focused(host.app, canRead: valid)),
              host.compositionState(canRead: valid) == .committed,
              let next = host.textSample(canRead: valid), next.isComplete,
              next.text.utf16.elementsEqual(expected.utf16), next.hasCaret,
              next.cursor == writtenRange.location + writtenRange.length,
              host.formatting(in: writtenRange, matching: edit.new) == prepared.formatting, valid() else {
            ProofreadTrace.record("write-readback", "\(host.scope) unverified")
            return .uncertain
        }
        let sentenceText = (sentence.text as NSString).replacingCharacters(in: edit.range, with: edit.new)
        let updated = ProofreadSentence(text: sentenceText, offset: sentence.offset, context: sentence.context)
        ProofreadTrace.record("write-readback", "\(host.scope) verified")
        return .verified(ProofreadSnapshot(host: host, sentence: updated, sample: next))
    }
}
