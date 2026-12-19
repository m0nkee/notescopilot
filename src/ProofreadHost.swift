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

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return app.processIdentifier == other.app.processIdentifier && CFEqual(window, other.window) &&
            CFEqual(field, other.field) && page == other.page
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
                              forManualSelection: Bool = false, onPause: (ProofreadInputPause) -> Void = { _ in },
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
        guard foreground(), ((AXText.attribute(field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1 else {
            onPause(.focusUnavailable)
            return nil
        }
        let doc: String?
        if id == NotesBridge.notesBundleID, !forManualSelection {
            doc = NotesBridge.shared.canIdentifyNoteWithoutPrompt ? NotesBridge.shared.selectedNoteID() : nil
        } else {
            let source = page ?? window
            let value = AXText.attribute(source, page == nil ? kAXDocumentAttribute : kAXURLAttribute)
            doc = (value as? URL)?.absoluteString ?? value as? String
            if let doc, page != nil, let scheme = URL(string: doc)?.scheme?.lowercased(),
               ["chrome", "chrome-extension", "edge", "about", "moz-extension", "safari-extension"].contains(scheme) {
                onPause(.privateField)
                return nil
            }
        }
        guard foreground() else { onPause(.focusUnavailable); return nil }
        ProofreadTrace.record("binding", "\(id) bound web=\(page != nil) document=\(doc != nil)")
        return Self(app: app, field: field, window: window, page: page, document: doc, scope: id)
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return editorFocus.same(as: other.editorFocus) && document == other.document
    }

    var editorFocus: ProofreadEditorFocus { ProofreadEditorFocus(app: app, field: field, window: window, page: page) }
    var composition: ProofreadComposition { compositionState() }

    func compositionState(input: HostShortcutInputSource = .current, canRead: () -> Bool = { true }) -> ProofreadComposition {
        Self.composition(of: editorFocus, input: input, canRead: canRead)
    }

    static func composition(of editor: ProofreadEditorFocus, input: HostShortcutInputSource = .current,
                            canRead: () -> Bool = { true }) -> ProofreadComposition {
        let (app, field) = (editor.app, editor.field)
        let scope = identity(app)
        ProofreadTrace.record("ime-start", "\(scope) source=\(input)")
        guard canRead(), !IsSecureEventInputEnabled() else { return .unknown }
        let metadata = FieldMetadata(field, canRead: canRead)
        guard metadata.role != nil, !metadata.isPrivate, canRead() else { return .unknown }
        let candidateWindowIsAbsent = input == .chineseIME
            ? AXText.chineseCandidateWindowIsAbsent(in: AXUIElementCreateApplication(app.processIdentifier), canRead: canRead)
            : true
        if candidateWindowIsAbsent == false {
            ProofreadTrace.record("ime", "\(scope) candidate-present")
            return .composing
        }
        guard canRead() else { return .unknown }
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, "AXMarkedTextRange" as CFString, &raw)
        ProofreadTrace.record("ime", "\(scope) source=\(input) marked-status=\(status.rawValue)")
        var markedLength: Int?
        switch status {
        case .success:
            guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return .unknown }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.length >= 0 else { return .unknown }
            ProofreadTrace.record("ime", "\(scope) marked-length=\(range.length)")
            markedLength = range.length
        default: markedLength = nil
        }
        if markedLength == nil, canRead(), let markers = AXText.attribute(field, "AXMarkedTextMarkerRange"),
           CFGetTypeID(markers) == AXTextMarkerRangeGetTypeID() {
            let range = markers as! AXTextMarkerRange
            markedLength = CFEqual(AXTextMarkerRangeCopyStartMarker(range), AXTextMarkerRangeCopyEndMarker(range)) ? 0 : 1
        }
        return ProofreadFieldPolicy.composition(isKeyboardLayout: input == .layout, markedLength: markedLength,
            markedUnavailable: [.noValue, .attributeUnsupported, .notImplemented].contains(status),
            candidateWindowIsAbsent: candidateWindowIsAbsent)
    }
    var writable: Bool {
        if scope == NotesBridge.notesBundleID && document == nil { return false }
        guard AXText.isSettable(field, kAXSelectedTextRangeAttribute) else { return false }
        if page != nil { return document?.isEmpty == false }
        return AXText.isSettable(field, kAXSelectedTextAttribute)
    }
    func textSample(canRead: () -> Bool = { true }) -> ProofreadTextSample? {
        ProofreadTrace.record("capture-start", scope)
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

    var textLength: Int? { (AXText.attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue }

    var selectedRange: NSRange? {
        guard let range = AXText.range(of: field), range.location >= 0, range.location != NSNotFound,
              range.length >= 0, range.length <= Int.max - range.location else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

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
        var range = r
        guard !IsSecureEventInputEnabled() else { return nil }
        let metadata = FieldMetadata(field)
        guard metadata.role != nil, !metadata.isPrivate,
              let value = AXValueCreate(.cfRange, &range) else { return nil }
        let rich = AXText.parameter(field, kAXAttributedStringForRangeParameterizedAttribute, value) as? NSAttributedString
        return ProofreadEditFormatting.uniform(rich, matching: original)
    }
    func setRange(_ r: CFRange) -> Bool {
        setRangeResult(r) == .success
    }
    func setRangeResult(_ r: CFRange, canSet: () -> Bool = { true }) -> AXError? {
        var range = r
        guard let v = AXValueCreate(.cfRange, &range), canSet() else { return nil }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, v)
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

    func verifiedSample(requireSameSelection: Bool, timeout: Float? = nil,
                        canRead: () -> Bool = { true }) -> ProofreadTextSample? {
        guard host.same(as: ProofreadHost.focused(host.app, applicationTimeout: timeout, canRead: canRead)),
              host.compositionState(canRead: canRead) == .committed,
              let observed = host.textSample(canRead: canRead),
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
    }

    func replacement(_ edit: ProofreadEdit, checkPaste: Bool = true, timeout: Float? = nil,
                     canRead: () -> Bool = { true }) -> Replacement? {
        guard let source = Range(edit.range, in: sentence.text),
              sentence.text[source].utf16.elementsEqual(edit.old.utf16), !edit.old.isEmpty, !edit.new.isEmpty,
              !edit.old.utf16.elementsEqual(edit.new.utf16), sample.isComplete, sample.hasCaret,
              sample.length - edit.old.utf16.count + edit.new.utf16.count <= ProofreadTextSample.wholeFieldLimit else { return nil }
        let target = range(edit)
        guard target.location >= sample.offset, target.location <= sample.end,
              target.length <= sample.end - target.location else { return nil }
        let sampleRange = NSRange(location: target.location - sample.offset, length: target.length)
        guard let source = Range(sampleRange, in: sample.text), sample.text[source].utf16.elementsEqual(edit.old.utf16),
              canRead(), host.writable, current(timeout: timeout, canRead: canRead) else {
            ProofreadTrace.record("preflight", "\(host.scope) source-range-or-writability-rejected")
            return nil
        }
        guard let formatting = host.formatting(in: target, matching: edit.old), canRead() else {
            ProofreadTrace.record("preflight", "\(host.scope) style-unverified-or-mixed")
            return nil
        }
        if checkPaste, host.page != nil, !InputFieldBridge.canPaste(in: host.app) {
            ProofreadTrace.record("preflight", "\(host.scope) browser-paste-unavailable")
            return nil
        }
        ProofreadTrace.record("preflight", "\(host.scope) eligible")
        return Replacement(target: target, sampleRange: sampleRange, formatting: formatting)
    }

    enum Outcome { case verified(ProofreadSnapshot), notWritten, uncertain }

    func dispatchTab(_ edit: ProofreadEdit, prepared: Replacement, timeout: Float,
                     recovery: inout ProofreadTabSelection, canWrite: () -> Bool,
                     canRestore: () -> Bool) -> ProofreadTabWrite.Disposition {
        typealias Readback = ProofreadTabWrite.Readback
        typealias SelectionRequest = ProofreadTabWrite.SelectionRequest
        let target = prepared.target
        let original = CFRange(location: sample.cursor, length: 0)
        func trace(_ step: String, _ result: @autoclosure () -> String) {
            ProofreadTrace.record("tab-check", "\(host.scope) \(step) \(result())")
        }
        func missingBinding(_ step: String) -> Readback {
            let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier == host.app.processIdentifier
            trace(step, "binding-unavailable foreground-match=\(foreground)")
            return foreground ? .unavailable : .changed
        }
        func bound(_ step: String, _ permitted: () -> Bool) -> Readback {
            guard permitted() else { return missingBinding(step) }
            guard let live = ProofreadHost.focused(host.app, applicationTimeout: timeout, canRead: permitted) else {
                return missingBinding(step)
            }
            let same = host.same(as: live)
            trace(step, "binding-match=\(same) field-match=\(CFEqual(host.field, live.field)) " +
                "window-match=\(CFEqual(host.window, live.window)) document-match=\(host.document == live.document) " +
                "document-present=\(live.document != nil)")
            guard same else { return .changed }
            let state = host.compositionState(canRead: permitted)
            trace(step, "composition=\(state)")
            guard permitted() else { return missingBinding(step) }
            return state == .committed ? .verified : .changed
        }
        func setSelection(_ range: CFRange, _ step: String, _ permitted: () -> Bool) -> SelectionRequest {
            guard let status = host.setRangeResult(range, canSet: permitted) else {
                trace(step, "not-dispatched range=\(range.location)/\(range.length)")
                return .notDispatched
            }
            trace(step, "status=\(status.rawValue) acknowledged=\(status == .success) " +
                "range=\(range.location)/\(range.length)")
            return status == .success ? .acknowledged : .unconfirmed
        }
        func attribute(_ key: String, _ step: String) -> CFTypeRef? {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(host.field, key as CFString, &value)
            trace(step, "\(key) status=\(status.rawValue)")
            return status == .success ? value : nil
        }
        func rangeMatches(_ value: CFTypeRef?, _ expected: CFRange, _ step: String,
                          admittingSelection: Bool = false) -> Readback {
            guard let value, CFGetTypeID(value) == AXValueGetTypeID() else {
                trace(step, "selected-range unavailable"); return .unavailable
            }
            var live = CFRange()
            guard AXValueGetValue(value as! AXValue, .cfRange, &live),
                  live.location >= 0, live.location != NSNotFound, live.length >= 0 else {
                trace(step, "selected-range invalid"); return .changed
            }
            let result = ProofreadTabWrite.matchRange(NSRange(location: live.location, length: live.length),
                expected: NSRange(location: expected.location, length: expected.length),
                pendingAt: admittingSelection ? NSRange(location: original.location, length: original.length) : nil)
            trace(step, "selected-range match=\(result == .verified) actual=\(live.location)/\(live.length)")
            if result == .unavailable { trace(step, "selected-range waiting-for-target") }
            return result
        }
        func textMatches(_ value: CFTypeRef?, _ step: String) -> Readback {
            guard let text = value as? String else {
                trace(step, "selected-text unavailable"); return .unavailable
            }
            guard !text.isEmpty else {
                trace(step, "selected-text unavailable length=0"); return .unavailable
            }
            let matches = text.utf16.elementsEqual(edit.old.utf16)
            trace(step, "selected-text match=\(matches) length=\(text.utf16.count)")
            return matches ? .verified : .changed
        }
        func lengthMatches(_ value: CFTypeRef?, _ step: String) -> Readback {
            guard let length = (value as? NSNumber)?.intValue else {
                trace(step, "source-length unavailable"); return .unavailable
            }
            trace(step, "source-length match=\(length == sample.length) actual=\(length)")
            return length == sample.length ? .verified : .changed
        }
        func exactSource(_ step: String, _ permitted: () -> Bool) -> Readback {
            guard permitted() else { trace(step, "source-budget-or-ownership"); return .unavailable }
            var span = CFRange(location: sample.offset, length: sample.end - sample.offset)
            guard let parameter = AXValueCreate(.cfRange, &span) else { return .changed }
            var value: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(host.field, kAXStringForRangeParameterizedAttribute as CFString,
                                                                     parameter, &value)
            trace(step, "source-span status=\(status.rawValue)")
            let text: String
            if status == .success, let exact = value as? String {
                text = exact
            } else if [.cannotComplete, .noValue, .parameterizedAttributeUnsupported].contains(status), permitted() {
                value = nil
                let fallback = AXUIElementCopyParameterizedAttributeValue(host.field,
                    kAXAttributedStringForRangeParameterizedAttribute as CFString, parameter, &value)
                trace(step, "attributed-source-span status=\(fallback.rawValue)")
                guard fallback == .success, let attributed = value as? NSAttributedString else { return .unavailable }
                text = attributed.string
            } else { return .unavailable }
            let matches = text.utf16.elementsEqual(sample.text.utf16)
            trace(step, "source-span match=\(matches) length=\(text.utf16.count)")
            return matches ? .verified : .changed
        }
        func selected(_ step: String, _ permitted: () -> Bool) -> Bool {
            permitted() &&
                textMatches(attribute(kAXSelectedTextAttribute, step), step) == .verified &&
                permitted() && rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step) == .verified &&
                permitted()
        }
        func ready(_ step: String) -> Readback {
            guard canWrite() else { return missingBinding(step) }
            let range = rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step, admittingSelection: true)
            guard range == .verified else { return range }
            guard canWrite() else { return missingBinding(step) }
            let text = textMatches(attribute(kAXSelectedTextAttribute, step), step)
            guard text == .verified else { return text }
            recovery.sawTarget = true
            for name in [kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute] {
                guard canWrite() else { return missingBinding(step) }
                var writable = DarwinBoolean(false)
                let status = AXUIElementIsAttributeSettable(host.field, name as CFString, &writable)
                trace(step, "writable \(name) status=\(status.rawValue) settable=\(writable.boolValue)")
                if status == .cannotComplete || status == .noValue { return .unavailable }
                guard status == .success, writable.boolValue else { return .rejected }
            }
            guard canWrite() else { return missingBinding(step) }
            var selectedRange = target
            guard let parameter = AXValueCreate(.cfRange, &selectedRange) else { return .changed }
            var raw: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(host.field,
                kAXAttributedStringForRangeParameterizedAttribute as CFString, parameter, &raw)
            trace(step, "style status=\(status.rawValue)")
            if status == .cannotComplete || status == .noValue { return .unavailable }
            guard status == .success, let attributed = raw as? NSAttributedString else { return .rejected }
            let formatting = ProofreadEditFormatting.uniform(attributed, matching: edit.old)
            trace(step, "style-verified=\(formatting != nil) style-match=\(formatting == prepared.formatting)")
            guard formatting == prepared.formatting else { return .rejected }
            return bound(step, canWrite)
        }
        func finalRead(_ retry: Bool) -> Readback {
            let step = retry ? "final-retry" : "final"
            // Match the native click/Undo order: rebind and verify source
            // after selecting, before asking the host to read that selection.
            let ownership = retry ? "retry-before-selection-read" : "before-selection-read"
            let binding = bound(ownership, canWrite)
            guard binding == .verified else { return binding }
            let beforeSelection = exactSource(ownership, canWrite)
            guard beforeSelection == .verified else { return beforeSelection }
            let evidence = ready(retry ? "selected-retry" : "selected")
            guard evidence == .verified else { return evidence }
            let source = exactSource(step, canWrite)
            guard source == .verified else { return source }
            let bindingBeforeWrite = focusProof(step, canWrite)
            guard bindingBeforeWrite == .verified else { return bindingBeforeWrite }
            guard canWrite() else { return missingBinding(step) }
            if retry {
                let length = lengthMatches(attribute(kAXNumberOfCharactersAttribute, step), step)
                guard length == .verified else { return length }
                guard canWrite() else { return missingBinding(step) }
                let text = textMatches(attribute(kAXSelectedTextAttribute, step), step)
                guard text == .verified else { return text }
                guard canWrite() else { return missingBinding(step) }
                return rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step)
            }
            let keys = [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute]
            var raw: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(host.field, keys as CFArray, [], &raw)
            trace(step, "selected-attributes status=\(status.rawValue)")
            guard status == .success, let values = raw as? [AnyObject], values.count == keys.count else { return .unavailable }
            let attributes: [CFTypeRef?] = zip(keys, values).map { key, value in
                if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                    var failure = AXError.failure
                    if AXValueGetValue(value as! AXValue, .axError, &failure) {
                        trace(step, "\(key) status=\(failure.rawValue)")
                    }
                    return nil
                }
                return value
            }
            let checks = [lengthMatches(attributes[0], step), rangeMatches(attributes[1], target, step),
                          textMatches(attributes[2], step)]
            if checks.contains(.changed) { return .changed }
            return checks.contains(.unavailable) ? .unavailable : .verified
        }
        func focusProof(_ step: String, _ permitted: () -> Bool) -> Readback {
            guard permitted() else { return missingBinding(step) }
            let app = AXUIElementCreateApplication(host.app.processIdentifier)
            guard AXUIElementSetMessagingTimeout(app, timeout) == .success,
                  let window = AXText.element(app, kAXFocusedWindowAttribute) else { return missingBinding(step) }
            guard CFEqual(window, host.window) else {
                trace(step, "window-match=false")
                return .changed
            }
            guard permitted(), let field = AXText.element(app, kAXFocusedUIElementAttribute) else {
                return missingBinding(step)
            }
            guard CFEqual(field, host.field) else {
                trace(step, "field-match=false")
                return .changed
            }
            guard permitted() else { return missingBinding(step) }
            var document: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document)
            guard status == .success ||
                    (host.document == nil && [.noValue, .attributeUnsupported].contains(status)) else {
                return .unavailable
            }
            let documentID = (document as? URL)?.absoluteString ?? document as? String
            guard document == nil || documentID != nil else { return .unavailable }
            let matches = documentID == host.document
            trace(step, "window-match=true field-match=true document-match=\(matches)")
            guard matches else { return .changed }
            return permitted() ? .verified : missingBinding(step)
        }
        func originalReadback(_ step: String) -> Bool {
            guard canRestore(), current(timeout: timeout, canRead: canRestore),
                  focusProof(step, canRestore) == .verified, canRestore() else {
                trace(step, "original-caret-and-source-unverified")
                return false
            }
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(host.field, kAXSelectedTextAttribute as CFString, &raw)
            let empty = (status == .success && (raw as? String)?.isEmpty == true) ||
                (status == .noValue && raw == nil)
            trace(step, "selected-text status=\(status.rawValue) empty=\(empty)")
            return empty && canRestore() &&
                rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), original, step) == .verified && canRestore()
        }
        func resolveWithoutWrite(_: SelectionRequest) -> ProofreadTabWrite.NoWriteEvidence {
            guard bound("no-write", canRestore) == .verified, canRestore() else { return .unresolved }
            let range = attribute(kAXSelectedTextRangeAttribute, "no-write")
            // Even an acknowledged selection request can disagree with a
            // read of the old caret. Restore only a selection we can identify.
            guard rangeMatches(range, target, "no-write") == .verified, canRestore(),
                  lengthMatches(attribute(kAXNumberOfCharactersAttribute, "restore"), "restore") == .verified,
                  exactSource("restore", canRestore) == .verified, focusProof("restore", canRestore) == .verified,
                  selected("restore", canRestore) else { return .unresolved }
            recovery.sawTarget = true
            let request = setSelection(original, "restore-select", canRestore)
            recovery.restoreSent = request != .notDispatched
            guard request == .acknowledged else { return .unresolved }
            let restored = originalReadback("restored")
            recovery.caretRestored = restored
            if restored { recovery.mayRestore = false }
            ProofreadTrace.record("selection", "\(host.scope) tab-restoration verified=\(restored)")
            return restored ? .restored : .unresolved
        }
        guard canWrite(), lengthMatches(attribute(kAXNumberOfCharactersAttribute, "preselect"), "preselect") == .verified,
              exactSource("preselect", canWrite) == .verified, focusProof("preselect", canWrite) == .verified, canWrite(),
              rangeMatches(attribute(kAXSelectedTextRangeAttribute, "preselect"), original, "preselect") == .verified,
              canWrite() else { return .pass }
        return ProofreadTabWrite.run(select: {
            let request = setSelection(target, "select", canWrite)
            recovery.selectionAcknowledged = request == .acknowledged
            return request
        }, ready: {
            let proof = ProofreadTabWrite.verify(canRead: canWrite, read: finalRead)
            if proof == .changed { recovery.mayRestore = false }
            return proof
        }, resolveWithoutWrite: resolveWithoutWrite, write: {
            guard canWrite() else { trace("write", "not-dispatched"); return nil }
            let started = ProcessInfo.processInfo.systemUptime * 1_000
            let result = AXUIElementSetAttributeValue(host.field, kAXSelectedTextAttribute as CFString, edit.new as CFString)
            ProofreadTrace.record("write-dispatch", "\(host.scope) attempted tab")
            trace("write", "status=\(result.rawValue) call-start-ms=\(started)")
            return result == .success
        })
    }

    func apply(_ edit: ProofreadEdit, prepared: Replacement, ownsOperation: () -> Bool, beginDispatch: () -> Void,
               valid: () -> Bool) async -> Outcome {
        guard valid(), ResultWriteClaim.begin() else { return .notWritten }
        defer { ResultWriteClaim.end() }
        guard let checked = replacement(edit), checked.formatting == prepared.formatting else { return .notWritten }
        let target = checked.target
        let originalCaret = CFRange(location: sample.cursor, length: 0)
        let browser = host.page != nil
        var originalBrowserText: String?
        var browserSelectionLost = false
        func sameRange(_ lhs: CFRange, _ rhs: CFRange) -> Bool {
            lhs.location == rhs.location && lhs.length == rhs.length
        }
        func sourceStillBound() -> Bool {
            ownsOperation() && host.same(as: ProofreadHost.focused(host.app)) && host.composition == .committed
        }
        func bound() -> Bool {
            valid() && sourceStillBound()
        }
        func sourceTextMatches() -> Bool {
            host.textLength == sample.length &&
                host.text(in: NSRange(location: sample.offset, length: sample.end - sample.offset), fieldLength: sample.length)?
                    .utf16.elementsEqual(sample.text.utf16) == true
        }
        func selection() -> ProofreadSelectionWrite.Selection {
            guard sourceStillBound(), sourceTextMatches(), let live = AXText.range(of: host.field) else { return .changed }
            if sameRange(live, originalCaret) { return .pending }
            guard sameRange(live, target) else { return .changed }
            guard let selected = AXText.attribute(host.field, kAXSelectedTextAttribute) as? String, !selected.isEmpty else {
                return .pending
            }
            return selected.utf16.elementsEqual(edit.old.utf16) ? .target : .changed
        }
        var restoringSelection = false
        func restoreIfOwned() {
            guard sourceStillBound() else { return }
            if browser {
                guard let originalBrowserText, let value = AXText.attribute(host.field, kAXValueAttribute) as? String,
                      value.utf16.elementsEqual(originalBrowserText.utf16) else { return }
            }
            guard selection() == .target, ownsOperation() else { return }
            restoringSelection = host.setRange(originalCaret)
            ProofreadTrace.record("selection", "\(host.scope) restore-before-write acknowledged=\(restoringSelection)")
        }
        func ready() -> Bool {
            valid() && selection() == .target && host.writable && host.formatting(in: target, matching: edit.old) == prepared.formatting
                && bound() && sourceTextMatches() && AXText.range(of: host.field).map { sameRange($0, target) } == true
        }
        func dispatch() {
            beginDispatch()
            ProofreadTrace.record("write-dispatch", "\(host.scope) attempted")
        }
        let result: ProofreadSelectionWrite.Result
        if host.scope == NotesBridge.notesBundleID {
            guard let snap = NotesBridge.shared.readTextSnapshot(), snap.noteID == host.document, CFEqual(snap.element, host.field),
                  sameRange(snap.range, originalCaret), current(), bound() else { return .notWritten }
            var selected = false, dispatched = false
            let error = NotesBridge.shared.replaceText(in: snap, range: target, with: edit.new, retryWithPaste: false,
                                                       didSelect: { selected = true },
                                                       willWrite: { dispatched = true; dispatch() }, isOperationValid: {
                bound() && host.writable && host.formatting(in: target, matching: edit.old) == prepared.formatting
            })
            if selected && !dispatched { restoreIfOwned() }
            result = error == nil && dispatched ? .verified : dispatched ? .attempted : .notWritten
        } else {
            var deadline = TimeInterval.zero
            if browser {
                guard let value = AXText.attribute(host.field, kAXValueAttribute) as? String,
                      value.utf16.count == sample.length else { return .notWritten }
                originalBrowserText = value
            }
            result = await ProofreadSelectionWrite.run(attempts: browser ? 12 : 1, select: {
                guard valid(), current(), bound(),
                      let status = host.setRangeResult(target, canSet: bound) else { return false }
                deadline = ProcessInfo.processInfo.systemUptime + 0.275
                return status == .success || status == .cannotComplete
            }, read: {
                guard valid(), !browser || ProcessInfo.processInfo.systemUptime <= deadline else { return .changed }
                let state = selection()
                if state == .changed { browserSelectionLost = true }
                guard !browser || ProcessInfo.processInfo.systemUptime <= deadline else {
                    ProofreadTrace.record("selection", "\(host.scope) settlement-deadline")
                    return .changed
                }
                ProofreadTrace.record("selection", "\(host.scope) \(state)")
                return state
            }, wait: { try? await Task.sleep(nanoseconds: 20_000_000) }, restoreIfOwned: {
                if browser {
                    guard !browserSelectionLost else { return }
                    let retirementDeadline = deadline + 0.30
                    ProofreadTrace.record("selection", "\(host.scope) watching-undispatched-selection")
                    await ProofreadSelectionWrite.restoreLateSelection(attempts: 16, read: {
                        guard ProcessInfo.processInfo.systemUptime < retirementDeadline else { return .changed }
                        let state = selection()
                        return ProcessInfo.processInfo.systemUptime < retirementDeadline ? state : .changed
                    }, wait: { try? await Task.sleep(nanoseconds: 20_000_000) }, restore: {
                        guard ProcessInfo.processInfo.systemUptime < retirementDeadline else { return }
                        restoreIfOwned()
                    })
                } else {
                    restoreIfOwned()
                }
            }) { willDispatch in
                guard ready() else { return false }
                if browser {
                    guard let originalBrowserText else { return false }
                    let expected = (originalBrowserText as NSString).replacingCharacters(
                        in: NSRange(location: target.location, length: target.length), with: edit.new)
                    let error = await InputFieldBridge.pasteText(edit.new, into: host.app, isReady: {
                        ready() && (AXText.attribute(host.field, kAXValueAttribute) as? String)?
                            .utf16.elementsEqual(originalBrowserText.utf16) == true
                    }, willDispatch: { willDispatch(); dispatch() }) {
                        for attempt in 0..<20 {
                            guard bound(), let value = AXText.attribute(host.field, kAXValueAttribute) as? String else { break }
                            let inserted = NSRange(location: target.location, length: edit.new.utf16.count)
                            if InputFieldBridge.matchesWrite(value, expected: expected, inserted: inserted, pasted: true) { return nil }
                            guard attempt < 19, value.utf16.elementsEqual(originalBrowserText.utf16) else { break }
                            try? await Task.sleep(nanoseconds: 30_000_000)
                        }
                        return L10n.text("Couldn’t verify the final text. Check the original field.")
                    }
                    return error == nil
                }
                willDispatch(); dispatch()
                return AXUIElementSetAttributeValue(host.field, kAXSelectedTextAttribute as CFString, edit.new as CFString) == .success
            }
        }
        ProofreadTrace.record("write", "\(host.scope) \(result)")
        if result == .notWritten, restoringSelection {
            for attempt in 0..<(host.page == nil ? 1 : 6) {
                guard sourceStillBound(), sourceTextMatches(), let live = AXText.range(of: host.field) else { break }
                if sameRange(live, originalCaret) {
                    ProofreadTrace.record("selection", "\(host.scope) restoration-readback")
                    break
                }
                guard sameRange(live, target), attempt < 5 else { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        guard result != .notWritten else { return .notWritten }
        return await verifyWrite(edit, prepared: checked, bound: bound)
    }

    func verifyWrite(_ edit: ProofreadEdit, prepared: Replacement, bound: () -> Bool) async -> Outcome {
        let target = prepared.target
        func sameRange(_ lhs: CFRange, _ rhs: CFRange) -> Bool {
            lhs.location == rhs.location && lhs.length == rhs.length
        }
        let expectedSample = (sample.text as NSString).replacingCharacters(in: prepared.sampleRange, with: edit.new)
        let expectedSentence = (sentence.text as NSString).replacingCharacters(in: edit.range, with: edit.new)
        let delta = edit.new.utf16.count - edit.range.length
        let cursor = sample.cursor + (target.location + target.length <= sample.cursor ? delta : 0)
        // If a programmatic edit left the caret inside this suggestion, put it at
        // the end of the replacement instead of pointing into a changed range.
        let end = target.location + edit.new.utf16.count
        let restoredCursor = sample.cursor > target.location && sample.cursor < target.location + target.length ? end : cursor
        for _ in 0..<10 {
            guard bound() else { return .uncertain }
            let expectedLength = sample.length + delta
            if host.textLength == expectedLength,
               host.text(in: NSRange(location: sample.offset, length: expectedSample.utf16.count), fieldLength: expectedLength)?
                    .utf16.elementsEqual(expectedSample.utf16) == true {
                let writtenRange = CFRange(location: target.location, length: edit.new.utf16.count)
                guard host.formatting(in: writtenRange, matching: edit.new) == prepared.formatting else {
                    ProofreadTrace.record("write-readback", "\(host.scope) formatting-mismatch")
                    return .uncertain
                }
                guard let caret = AXText.range(of: host.field),
                      (caret.location == end && caret.length == 0) ||
                      (caret.location == target.location && caret.length == edit.new.utf16.count) ||
                      (caret.location == restoredCursor && caret.length == 0), bound() else { return .uncertain }
                if !sameRange(caret, CFRange(location: restoredCursor, length: 0)),
                   !host.setRange(CFRange(location: restoredCursor, length: 0)) { return .uncertain }
                for attempt in 0..<(host.page == nil ? 1 : 10) {
                    guard bound(), let selected = AXText.range(of: host.field),
                          sameRange(selected, caret) || (selected.location == restoredCursor && selected.length == 0) else { break }
                    if let next = host.textSample(), next.hasCaret, next.cursor == restoredCursor, next.length == expectedLength,
                       next.text.utf16.elementsEqual(expectedSample.utf16),
                       bound() {
                        let updated = ProofreadSentence(text: expectedSentence, offset: sentence.offset, context: sentence.context)
                        ProofreadTrace.record("write-readback", "\(host.scope) verified")
                        return .verified(ProofreadSnapshot(host: host, sentence: updated, sample: next))
                    }
                    if attempt < 9 { try? await Task.sleep(nanoseconds: 20_000_000) }
                }
                return .uncertain
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return .uncertain
    }
}
