import AppKit
import Carbon

enum ProofreadComposition: String { case composing = "组词中", committed = "已提交", unknown = "输入法状态未知" }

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

    static func focused(_ app: NSRunningApplication) -> Self? {
        guard let id = app.bundleIdentifier, knownApps[id] != nil, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.12)
        guard let window = AXText.element(ax, kAXFocusedWindowAttribute),
              let field = InputFieldBridge.focusedElement(in: app, application: ax),
              let owner = AXText.element(field, kAXWindowAttribute), CFEqual(owner, window),
              !AXText.isProtected(field), let role = AXText.attribute(field, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole].contains(role), InputFieldBridge.isWritable(field),
              AXText.attribute(field, "AXEditable") as? Bool != false,
              ((AXText.attribute(field, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1 else { return nil }
        let page = ExplainCapture.webArea(of: field)
        if ["com.apple.Safari","com.google.Chrome"].contains(id) && page == nil { return nil }
        let doc: String?
        if id == NotesBridge.notesBundleID {
            guard role == kAXTextAreaRole, NotesBridge.shared.canIdentifyNoteWithoutPrompt,
                  let note = NotesBridge.shared.selectedNoteID() else { return nil }
            doc = note
        } else {
            let source = page ?? window
            let value = AXText.attribute(source, page == nil ? kAXDocumentAttribute : kAXURLAttribute)
            doc = (value as? URL)?.absoluteString ?? value as? String
            if ["com.apple.Safari","com.google.Chrome"].contains(id) {
                guard let doc, let scheme = URL(string: doc)?.scheme?.lowercased(), ["file","http","https"].contains(scheme) else { return nil }
            }
        }
        return Self(app: app, field: field, window: window, page: page, document: doc, scope: id)
    }

    func same(as other: Self?) -> Bool {
        guard let other else { return false }
        return app.processIdentifier == other.app.processIdentifier && CFEqual(field, other.field) &&
            CFEqual(window, other.window) && page == other.page && document == other.document
    }
    var composition: ProofreadComposition { composition(observedCommit: false) }
    func composition(observedCommit: Bool) -> ProofreadComposition {
        guard !IsSecureEventInputEnabled(), !AXText.isProtected(field) else { return .unknown }
        let input = HostShortcutInputSource.current
        if input == .chineseIME {
            switch SelectionAIPanel.chineseCandidateWindowIsAbsent(in: AXUIElementCreateApplication(app.processIdentifier)) {
            case false: return .composing
            case nil: return .unknown
            default: break
            }
        }
        var raw: CFTypeRef?
        switch AXUIElementCopyAttributeValue(field, "AXMarkedTextRange" as CFString, &raw) {
        case .success:
            guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return .unknown }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return .unknown }
            return range.length > 0 ? .composing : range.length == 0 ? .committed : .unknown
        case .noValue: return input == .unsupported ? .unknown : .committed
        case .attributeUnsupported, .notImplemented:
            if input == .layout || (input == .chineseIME && observedCommit) { return .committed }
            return .unknown
        default: return .unknown
        }
    }
    var writable: Bool {
        ["com.apple.Notes", "com.apple.TextEdit", "com.google.Chrome", "com.apple.Safari"].contains(scope) &&
            AXText.isSettable(field, kAXSelectedTextRangeAttribute) &&
            (page != nil || AXText.isSettable(field, kAXSelectedTextAttribute))
    }
    func snapshot(observedCommit: Bool) -> ProofreadSnapshot? {
        guard composition(observedCommit: observedCommit) == .committed,
              let cursor = AXText.range(of: field), cursor.length == 0,
              let n = (AXText.attribute(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
              (0...max(n, 0)).contains(cursor.location), n >= 0 else { return nil }
        let width = min(160, cursor.location), start = cursor.location - width
        guard let prefix = ExplainCapture.substring(field, start, width),
              let sentence = ProofreadSentence.slice(prefix, offset: start),
              let tail = ExplainCapture.substring(field, cursor.location, min(8, n - cursor.location)),
              let after = AXText.range(of: field), after.location == cursor.location, after.length == 0 else { return nil }
        return ProofreadSnapshot(host: self, sentence: sentence, cursor: cursor.location, length: n, tail: tail)
    }
    // AX may expose linguistic annotations as well as style. Compare only formatting
    // attributes. Refuse a replacement spanning two different formatting runs.
    func formatting(in r: CFRange) -> [NSDictionary]? {
        var range = r
        guard let value = AXValueCreate(.cfRange, &range),
              let rich = AXText.parameter(field, kAXAttributedStringForRangeParameterizedAttribute, value) as? NSAttributedString,
              rich.length == r.length else { return nil }
        var runs: [NSDictionary] = []
        rich.enumerateAttributes(in: NSRange(location: 0, length: rich.length)) { attrs, _, _ in
            let selected = attrs.filter { key, _ in
                ["font","color","underline","strikethrough","attachment","link","superscript"].contains { key.rawValue.lowercased().contains($0) }
            } as NSDictionary
            if runs.last != selected { runs.append(selected) }
        }
        return runs
    }
    func setRange(_ r: CFRange) -> Bool {
        var range = r
        guard let v = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, v) == .success
    }
}

@MainActor
struct ProofreadSnapshot {
    let host: ProofreadHost
    let sentence: ProofreadSentence
    let cursor: Int
    let length: Int
    let tail: String
    func current(observedCommit: Bool) -> Bool {
        guard let live = ProofreadHost.focused(host.app), host.same(as: live),
              let snap = live.snapshot(observedCommit: observedCommit) else { return false }
        return snap.cursor == cursor && snap.length == length && snap.tail.utf16.elementsEqual(tail.utf16) &&
            snap.sentence.offset == sentence.offset && snap.sentence.text.utf16.elementsEqual(sentence.text.utf16)
            && snap.sentence.context.utf16.elementsEqual(sentence.context.utf16)
    }
    func range(_ edit: ProofreadEdit) -> CFRange {
        CFRange(location: sentence.offset + edit.range.location, length: edit.range.length)
    }
    func bounds(_ edit: ProofreadEdit) -> CGRect? {
        AXText.bounds(host.field, range(edit)) ?? AXText.bounds(host.field, CFRange(location: cursor, length: 0))
    }
    enum Outcome { case verified(ProofreadSnapshot), stale, uncertain }
    func apply(_ edit: ProofreadEdit, observedCommit: Bool, valid: () -> Bool) async -> Outcome {
        let old = sentence.text as NSString
        guard valid(), host.writable, current(observedCommit: observedCommit),
              Range(edit.range, in: sentence.text) != nil, old.substring(with: edit.range).utf16.elementsEqual(edit.old.utf16)
        else { return .stale }
        let target = range(edit)
        let formatting = host.formatting(in: target)
        guard (formatting?.count ?? 0) <= 1 else { return .stale }
        func bound() -> Bool {
            valid() && host.same(as: ProofreadHost.focused(host.app)) && host.composition(observedCommit: observedCommit) == .committed
        }
        if host.scope == NotesBridge.notesBundleID {
            guard let snap = NotesBridge.shared.readTextSnapshot(), snap.noteID == host.document, CFEqual(snap.element, host.field),
                  snap.range.location == cursor, snap.range.length == 0, bound() else { return .stale }
            if NotesBridge.shared.replaceText(in: snap, range: target, with: edit.new, isOperationValid: bound) != nil { return .uncertain }
        } else {
            guard bound(), host.setRange(target), bound(), let selected = AXText.range(of: host.field),
                  selected.location == target.location, selected.length == target.length,
                  (AXText.attribute(host.field, kAXSelectedTextAttribute) as? String)?.utf16.elementsEqual(edit.old.utf16) == true,
                  ExplainCapture.substring(host.field, sentence.offset, old.length + tail.utf16.count)?.utf16.elementsEqual((sentence.text + tail).utf16) == true
            else { return .stale }
            if host.page != nil {
                let owner = InputFieldHost(application: host.app, window: host.window, editable: true)
                let anchor = TextSelectionAnchor(element: host.field, extent: .characters(target), source: .input(owner))
                guard let selection = InputFieldBridge.capture(anchor), bound() else { return .stale }
                if await InputFieldBridge.write(selection, text: edit.new, append: false, isValid: bound) != nil { return .uncertain }
            } else {
                guard AXUIElementSetAttributeValue(host.field, kAXSelectedTextAttribute as CFString, edit.new as CFString) == .success else { return .uncertain }
            }
        }
        let expected = old.replacingCharacters(in: edit.range, with: edit.new)
        let delta = edit.new.utf16.count - edit.range.length
        for _ in 0..<10 {
            guard bound() else { return .uncertain }
            if (AXText.attribute(host.field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == length + delta,
               ExplainCapture.substring(host.field, sentence.offset, expected.utf16.count + tail.utf16.count)?.utf16.elementsEqual((expected + tail).utf16) == true {
                if let formatting, host.formatting(in: CFRange(location: target.location, length: edit.new.utf16.count)) != formatting { return .uncertain }
                let end = target.location + edit.new.utf16.count
                guard let caret = AXText.range(of: host.field),
                      (caret.location == end && caret.length == 0) ||
                      (caret.location == target.location && caret.length == edit.new.utf16.count) ||
                      (caret.location == cursor + delta && caret.length == 0),
                      host.setRange(CFRange(location: cursor + delta, length: 0)),
                      let next = host.snapshot(observedCommit: observedCommit), next.cursor == cursor + delta,
                      next.sentence.text.utf16.elementsEqual(expected.utf16), bound() else { return .uncertain }
                return .verified(next)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return .uncertain
    }
}
