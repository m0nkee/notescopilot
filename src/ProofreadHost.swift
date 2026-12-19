import AppKit
import Carbon

// Structural AX evidence is useful even when the document or its text cannot
// be verified. Probing it never requests AXValue or a document identifier.
@MainActor
struct ProofreadEditorFocus {
    let app: NSRunningApplication
    let field: AXUIElement
    let window: AXUIElement
    let role: String

    static func focused(_ app: NSRunningApplication, applicationTimeout: Float? = nil,
                        canRead: () -> Bool = { true }) -> Self? {
        guard FrontmostTracker.isHost(app), AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier, canRead() else {
            ProofreadTrace.record("binding", "application-unavailable")
            return nil
        }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, applicationTimeout ?? 0.12)
        guard let window = AXText.element(ax, kAXFocusedWindowAttribute), canRead(),
              let field = InputFieldBridge.focusedElement(in: app, application: ax,
                                                          fallbackTimeout: applicationTimeout == nil ? 0.12 : nil), canRead(),
              let owner = AXText.element(field, kAXWindowAttribute), CFEqual(owner, window), canRead(),
              !AXText.isProtected(field), canRead(), let role = AXText.attribute(field, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
              InputFieldBridge.isWritable(field), canRead(),
              AXText.attribute(field, "AXEditable") as? Bool != false else { return nil }
        return Self(app: app, field: field, window: window, role: role)
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return app.processIdentifier == other.app.processIdentifier && CFEqual(window, other.window) &&
            CFEqual(field, other.field)
    }

    func frames() -> (viewport: CGRect, window: CGRect)? {
        guard AXText.attribute(window, kAXMinimizedAttribute) as? Bool != true,
              let windowFrame = frame(window), let fieldFrame = frame(field) else { return nil }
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
        guard !clipped.isEmpty, !clipped.isInfinite else { return nil }
        return (clipped, windowFrame)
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
}

@MainActor
struct ProofreadHost {
    static let knownApps = ["com.apple.Notes": "备忘录", "com.apple.TextEdit": "文本编辑",
                            "com.google.Chrome": "Chrome", "com.apple.Safari": "Safari",
                            "com.stablyai.orca": "Orca", "com.tencent.xinWeChat": "微信",
                            "com.electron.lark": "飞书", "com.bytedance.macos.feishu": "飞书"]
    let app: NSRunningApplication
    let field: AXUIElement
    let window: AXUIElement
    let page: AXUIElement?
    let document: String?
    let scope: String

    static func focused(_ app: NSRunningApplication, applicationTimeout: Float? = nil,
                        canRead: () -> Bool = { true }) -> Self? {
        ProofreadTrace.record("binding-start", app.bundleIdentifier ?? "unbundled")
        guard let editor = ProofreadEditorFocus.focused(app, applicationTimeout: applicationTimeout, canRead: canRead) else { return nil }
        return bound(to: editor, canRead: canRead)
    }

    static func bound(to editor: ProofreadEditorFocus, canRead: () -> Bool = { true }) -> Self? {
        let (app, field, window, role) = (editor.app, editor.field, editor.window, editor.role)
        let id = app.bundleIdentifier ?? String(app.processIdentifier)
        guard canRead(), [kAXTextFieldRole, kAXTextAreaRole].contains(role),
              ((AXText.attribute(field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1 else { return nil }
        let page = ExplainCapture.webArea(of: field, canRead: canRead)
        let browser = ["com.apple.Safari", "com.google.Chrome"].contains(id)
        guard canRead(), !browser || page != nil else {
            ProofreadTrace.record("binding", "\(id) web-area-unavailable")
            return nil
        }
        let doc: String?
        if id == NotesBridge.notesBundleID {
            guard role == kAXTextAreaRole, NotesBridge.shared.canIdentifyNoteWithoutPrompt,
                  let note = NotesBridge.shared.selectedNoteID() else {
                ProofreadTrace.record("binding", "\(id) note-identity-unavailable")
                return nil
            }
            doc = note
        } else {
            let source = page ?? window
            let value = AXText.attribute(source, page == nil ? kAXDocumentAttribute : kAXURLAttribute)
            doc = (value as? URL)?.absoluteString ?? value as? String
            guard page == nil || doc?.isEmpty == false else {
                ProofreadTrace.record("binding", "\(id) document-unavailable")
                return nil
            }
            if browser {
                guard let doc, let scheme = URL(string: doc)?.scheme?.lowercased(), ["file","http","https"].contains(scheme) else {
                    ProofreadTrace.record("binding", "\(id) document-scheme-rejected")
                    return nil
                }
            }
        }
        guard canRead() else { return nil }
        ProofreadTrace.record("binding", "\(id) bound web=\(page != nil) document=\(doc != nil)")
        return Self(app: app, field: field, window: window, page: page, document: doc, scope: id)
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return app.processIdentifier == other.app.processIdentifier && CFEqual(field, other.field) &&
            CFEqual(window, other.window) && page == other.page && document == other.document
    }
    var composition: ProofreadComposition { compositionState() }

    func compositionState(input: HostShortcutInputSource = .current, canRead: () -> Bool = { true }) -> ProofreadComposition {
        Self.composition(field: field, app: app, scope: scope, input: input, canRead: canRead)
    }

    static func composition(field: AXUIElement, app: NSRunningApplication, scope: String,
                            input: HostShortcutInputSource = .current, canRead: () -> Bool = { true }) -> ProofreadComposition {
        ProofreadTrace.record("ime-start", "\(scope) source=\(input)")
        guard canRead(), !IsSecureEventInputEnabled(), !AXText.isProtected(field), canRead() else { return .unknown }
        if input == .chineseIME {
            switch SelectionAIPanel.chineseCandidateWindowIsAbsent(in: AXUIElementCreateApplication(app.processIdentifier),
                                                                  canRead: canRead) {
            case false:
                ProofreadTrace.record("ime", "\(scope) candidate-present")
                return .composing
            case nil:
                ProofreadTrace.record("ime", "\(scope) candidate-unverifiable")
                return .unknown
            default: break
            }
        }
        guard canRead() else { return .unknown }
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, "AXMarkedTextRange" as CFString, &raw)
        ProofreadTrace.record("ime", "\(scope) source=\(input) marked-status=\(status.rawValue)")
        switch status {
        case .success:
            guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return .unknown }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return .unknown }
            ProofreadTrace.record("ime", "\(scope) marked-length=\(range.length)")
            if range.length > 0 { return .composing }
            if range.length == 0, range.location >= 0, range.location != NSNotFound { return .committed }
            return range.length == 0 && input == .chineseIME ? .chineseFallback : .unknown
        case .noValue:
            return input == .chineseIME ? .chineseFallback : .committed
        case .attributeUnsupported, .notImplemented:
            // Absence of a candidate window alone does not prove a commit.
            switch input {
            case .layout: return .committed
            case .chineseIME: return .chineseFallback
            case .unsupported: return .unknown
            }
        default:
            return .unknown
        }
    }
    var writable: Bool {
        ["com.apple.Notes", "com.apple.TextEdit", "com.google.Chrome", "com.apple.Safari"].contains(scope) &&
            AXText.isSettable(field, kAXSelectedTextRangeAttribute) &&
            (page != nil || AXText.isSettable(field, kAXSelectedTextAttribute))
    }
    func textSample(canRead: () -> Bool = { true }) -> ProofreadTextSample? {
        ProofreadTrace.record("capture-start", scope)
        guard canRead(), let cursor = AXText.range(of: field), cursor.length == 0, canRead(),
              let length = (AXText.attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
              length >= 0, (0...length).contains(cursor.location), canRead() else {
            ProofreadTrace.record("capture", "\(scope) no-bounded-caret")
            return nil
        }
        let start = max(0, cursor.location - 640)
        let end = cursor.location + min(160, length - cursor.location)
        guard let text = ExplainCapture.substring(field, start, end - start),
              canRead() else {
            ProofreadTrace.record("capture", "\(scope) range-text-unavailable span=\(end - start)")
            return nil
        }
        guard let after = AXText.range(of: field), after.location == cursor.location, after.length == 0,
              canRead(), (AXText.attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == length else {
            ProofreadTrace.record("capture", "\(scope) caret-or-length-moved")
            return nil
        }
        ProofreadTrace.record("capture", "\(scope) bounded offset=\(start) span=\(end - start) caret=\(cursor.location) length=\(length)")
        return ProofreadTextSample(cursor: cursor.location, length: length, offset: start, text: text)
    }

    var visibleCharacters: NSRange? {
        guard let range = AXText.range(of: field, attribute: kAXVisibleCharacterRangeAttribute),
              range.location >= 0, range.length >= 0, range.location < Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func viewport() -> CGRect? {
        ProofreadEditorFocus(app: app, field: field, window: window, role: "").frames()?.viewport
    }
    func formatting(in r: CFRange, matching original: String) -> NSDictionary? {
        var range = r
        guard let value = AXValueCreate(.cfRange, &range) else { return nil }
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
        guard host.same(as: ProofreadHost.focused(host.app, applicationTimeout: timeout, canRead: canRead)),
              host.compositionState(canRead: canRead).permitsSampling else { return false }
        return host.textSample(canRead: canRead) == sample && canRead()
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
              !edit.old.utf16.elementsEqual(edit.new.utf16) else { return nil }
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
                     canWrite: () -> Bool, canRestore: () -> Bool) -> ProofreadTabWrite.Disposition {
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
            return state.permitsSampling ? .verified : .changed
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
                rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step) == .verified &&
                permitted() && textMatches(attribute(kAXSelectedTextAttribute, step), step) == .verified
        }
        func ready(_ step: String) -> Readback {
            guard canWrite() else { return missingBinding(step) }
            let range = rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step, admittingSelection: true)
            guard range == .verified else { return range }
            guard canWrite() else { return missingBinding(step) }
            let text = textMatches(attribute(kAXSelectedTextAttribute, step), step)
            guard text == .verified else { return text }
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
            guard canWrite() else { return missingBinding(step) }
            if retry {
                let length = lengthMatches(attribute(kAXNumberOfCharactersAttribute, step), step)
                guard length == .verified else { return length }
                guard canWrite() else { return missingBinding(step) }
                let text = textMatches(attribute(kAXSelectedTextAttribute, step), step)
                guard text == .verified else { return text }
                guard canWrite() else { return missingBinding(step) }
                let range = rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), target, step)
                return range == .verified ? focusProof(step, canWrite) : range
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
            return checks.contains(.unavailable) ? .unavailable : focusProof(step, canWrite)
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
            let document = AXText.attribute(window, kAXDocumentAttribute)
            let matches = ((document as? URL)?.absoluteString ?? document as? String) == host.document
            trace(step, "window-match=true field-match=true document-match=\(matches)")
            guard matches else { return .changed }
            return permitted() ? .verified : missingBinding(step)
        }
        func originalReadback(_ step: String) -> Bool {
            guard canRestore(), current(timeout: timeout, canRead: canRestore), canRestore() else {
                trace(step, "original-caret-and-source-unverified")
                return false
            }
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(host.field, kAXSelectedTextAttribute as CFString, &raw)
            let empty = (status == .success && (raw as? String)?.isEmpty == true) ||
                (status == .noValue && raw == nil)
            trace(step, "selected-text status=\(status.rawValue) empty=\(empty)")
            return empty && canRestore() &&
                rangeMatches(attribute(kAXSelectedTextRangeAttribute, step), original, step) == .verified &&
                focusProof(step, canRestore) == .verified
        }
        func resolveWithoutWrite(_ request: SelectionRequest) -> ProofreadTabWrite.NoWriteEvidence {
            if request == .notDispatched {
                return originalReadback("not-dispatched") ? .original : .unresolved
            }
            guard bound("no-write", canRestore) == .verified, canRestore() else { return .unresolved }
            let range = attribute(kAXSelectedTextRangeAttribute, "no-write")
            if rangeMatches(range, original, "no-write") == .verified {
                // A timed-out request may still be pending. Seeing the old
                // caret alone cannot establish that it will stay there.
                let verified = originalReadback("unchanged")
                if request == .unconfirmed {
                    trace("no-write", "original-caret-with-unconfirmed-request verified=\(verified)")
                }
                return verified ? .original : .unresolved
            }
            guard rangeMatches(range, target, "no-write") == .verified, canRestore(),
                  lengthMatches(attribute(kAXNumberOfCharactersAttribute, "restore"), "restore") == .verified,
                  exactSource("restore", canRestore) == .verified, focusProof("restore", canRestore) == .verified,
                  selected("restore", canRestore),
                  setSelection(original, "restore-select", canRestore) != .notDispatched else { return .unresolved }
            let restored = originalReadback("restored")
            ProofreadTrace.record("selection", "\(host.scope) tab-restoration verified=\(restored)")
            return restored ? .restored : .unresolved
        }
        guard canWrite(), lengthMatches(attribute(kAXNumberOfCharactersAttribute, "preselect"), "preselect") == .verified,
              exactSource("preselect", canWrite) == .verified, focusProof("preselect", canWrite) == .verified, canWrite(),
              rangeMatches(attribute(kAXSelectedTextRangeAttribute, "preselect"), original, "preselect") == .verified,
              canWrite() else { return .pass }
        return ProofreadTabWrite.run(select: {
            setSelection(target, "select", canWrite)
        }, ready: {
            ProofreadTabWrite.verify(canRead: canWrite, read: finalRead)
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
        guard valid(), let checked = replacement(edit), checked.formatting == prepared.formatting else { return .notWritten }
        let target = checked.target
        let originalCaret = CFRange(location: sample.cursor, length: 0)
        let browser = host.page != nil
        var originalBrowserText: String?
        var browserSelectionLost = false
        func sameRange(_ lhs: CFRange, _ rhs: CFRange) -> Bool {
            lhs.location == rhs.location && lhs.length == rhs.length
        }
        func sourceStillBound() -> Bool {
            ownsOperation() && host.same(as: ProofreadHost.focused(host.app)) && host.composition.permitsSampling
        }
        func bound() -> Bool {
            valid() && sourceStillBound()
        }
        func sourceTextMatches() -> Bool {
            (AXText.attribute(host.field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == sample.length &&
                ExplainCapture.substring(host.field, sample.offset, sample.end - sample.offset)?.utf16.elementsEqual(sample.text.utf16) == true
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
                guard valid(), current(), bound(), host.setRange(target) else { return false }
                deadline = ProcessInfo.processInfo.systemUptime + 0.275
                return true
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
                    let owner = InputFieldHost(application: host.app, window: host.window, editable: true)
                    let anchor = TextSelectionAnchor(element: host.field, extent: .characters(target), source: .input(owner))
                    guard let originalBrowserText, let selection = InputFieldBridge.capture(anchor),
                          selection.fieldValue?.utf16.elementsEqual(originalBrowserText.utf16) == true, ready() else { return false }
                    return await InputFieldBridge.write(selection, text: edit.new, append: false,
                                                        willDispatch: { willDispatch(); dispatch() }, isValid: ready) == nil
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
        guard result == .verified else { return result == .notWritten ? .notWritten : .uncertain }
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
            if (AXText.attribute(host.field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == sample.length + delta,
               ExplainCapture.substring(host.field, sample.offset, expectedSample.utf16.count)?.utf16.elementsEqual(expectedSample.utf16) == true {
                let writtenRange = CFRange(location: target.location, length: edit.new.utf16.count)
                guard host.formatting(in: writtenRange, matching: edit.new) == prepared.formatting else {
                    ProofreadTrace.record("write-readback", "\(host.scope) formatting-mismatch")
                    return .uncertain
                }
                guard let caret = AXText.range(of: host.field),
                      (caret.location == end && caret.length == 0) ||
                      (caret.location == target.location && caret.length == edit.new.utf16.count) ||
                      (caret.location == restoredCursor && caret.length == 0),
                      bound(), host.setRange(CFRange(location: restoredCursor, length: 0)) else { return .uncertain }
                for attempt in 0..<(host.page == nil ? 1 : 10) {
                    guard bound(), let selected = AXText.range(of: host.field),
                          sameRange(selected, caret) || (selected.location == restoredCursor && selected.length == 0) else { break }
                    if let next = host.textSample(), next.cursor == restoredCursor, next.length == sample.length + delta,
                       ExplainCapture.substring(host.field, sentence.offset, expectedSentence.utf16.count)?.utf16.elementsEqual(expectedSentence.utf16) == true,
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
