import AppKit
import Carbon

/// Only these four fields can reach the completion request. AX identities stay local.
struct ExplainReference: Equatable {
    var application: String?
    var title: String?
    var before: String?
    var after: String?

    var hasNearbyText: Bool { before != nil || after != nil }

    var fields: [String: String] {
        ["application": application, "title": title, "before": before, "after": after].compactMapValues { $0 }
    }

    func choosing(_ options: ExplainOptions) -> Self {
        .init(application: options.source ? application : nil,
              title: options.source && options.title ? title : nil,
              before: options.nearby ? before : nil, after: options.nearby ? after : nil)
    }

    // Reject the whole optional field if it could disclose a location. Do this
    // before clipping, so a truncated URL cannot turn into an innocent title.
    static func safe(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.range(of: #"(?<!\s)/|/(?!\s)|\\"#, options: .regularExpression) == nil,
              value.range(of: #"(?i)(?:\b[a-z][a-z0-9+.-]*:(?=\S)|\b[\p{L}\d-]+\.[a-z]{2,}\b|\b(?:\d{1,3}\.){3}\d{1,3}\b|\[[\da-f:]*:[\da-f:]+\]|\blocalhost\b)"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func nearby(left: String, right: String) -> Self {
        func sentence(_ side: String, before: Bool) -> String {
            let paragraphs = side.components(separatedBy: .newlines)
            guard let paragraph = before ? paragraphs.last : paragraphs.first else { return "" }
            var sentence = ""
            paragraph.enumerateSubstrings(in: paragraph.startIndex..<paragraph.endIndex, options: .bySentences) {
                _, range, _, stop in
                sentence = String(paragraph[range])
                if !before { stop = true }
            }
            return safe(sentence) ?? ""
        }
        let before = sentence(left, before: true), after = sentence(right, before: false)
        let leftCount = min(before.count, max(150, 300 - after.count))
        return .init(before: safe(String(before.suffix(leftCount))), after: safe(String(after.prefix(300 - leftCount))))
    }

    func verified(against live: Self) -> Self {
        func agree(_ old: String?, _ new: String?) -> String? {
            guard let old, let new, old.utf16.elementsEqual(new.utf16) else { return nil }
            return old
        }
        return .init(application: agree(application, live.application), title: agree(title, live.title),
                     before: agree(before, live.before), after: agree(after, live.after))
    }
}

struct ExplainOptions: Equatable {
    var source = false
    var title = false
    var nearby = false

    static func saved(for app: String?, in defaults: UserDefaults) -> Self {
        guard let app, let flags = defaults.dictionary(forKey: "nc.explain.options." + app) as? [String: Bool] else { return Self() }
        return Self(source: flags["source"] == true, title: flags["title"] == true, nearby: flags["nearby"] == true)
    }

    func save(for app: String, in defaults: UserDefaults) {
        defaults.set(["source": source, "title": title, "nearby": nearby], forKey: "nc.explain.options." + app)
    }
}

/// Snapshot before the panel takes focus. Rechecks can remove fields, never
/// introduce reference material from a different selection or tab.
@MainActor
struct ExplainCapture {
    let bundleID: String?
    let original: ExplainReference
    let read: () -> ExplainReference

    func verified() -> ExplainReference { original.verified(against: read()) }

    // Orca also renders conversation history in its web view. An arbitrary
    // text area is insufficient evidence that it holds a single draft.
    nonisolated static func allowsNearby(appID: String?, editable: Bool, editorClasses: [String]?) -> Bool {
        guard appID == "com.stablyai.orca" else { return true }
        return editable && editorClasses?.contains("ProseMirror") == true
    }

    static func capture(app: NSRunningApplication, window: AXUIElement, anchor: TextSelectionAnchor,
                        selected: String, noteID: String? = nil, notes: NotesBridge = .shared) -> Self? {
        guard !IsSecureEventInputEnabled(), !AXText.isProtected(anchor.element), !app.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let name = ExplainReference.safe(app.localizedName) else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        let element = anchor.element
        let id = app.bundleIdentifier
        let isNotes = id == NotesBridge.notesBundleID
        let browser = ["com.apple.Safari", "com.google.Chrome"].contains(id)
        let page = webArea(of: element)
        // Navigation can reuse an AX element. Keep an in-process hash solely for
        // comparing document identities; no location is part of the wire schema.
        func documentIdentity() -> Int? {
            let value = page.flatMap { AXText.attribute($0, kAXURLAttribute) } ?? AXText.attribute(window, kAXDocumentAttribute)
            return (value as? URL)?.absoluteString.hashValue ?? (value as? String)?.hashValue
        }
        let document = documentIdentity()
        let field = [kAXTextFieldRole, kAXTextAreaRole].contains(AXText.attribute(element, kAXRoleAttribute) as? String ?? "")
        let appOnly = ExplainReference(application: name)
        func nearbyAllowed() -> Bool {
            guard id == "com.stablyai.orca", case .input(let host) = anchor.source else { return true }
            return allowsNearby(appID: id, editable: host.editable && InputFieldBridge.isWritable(element),
                                editorClasses: AXText.attribute(element, "AXDOMClassList") as? [String])
        }
        func bound() -> Bool {
            guard !app.isTerminated, !IsSecureEventInputEnabled(),
                  let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  front == app.processIdentifier || front == ProcessInfo.processInfo.processIdentifier,
                  let currentWindow = AXText.element(application, kAXFocusedWindowAttribute),
                  CFEqual(currentWindow, window), documentIdentity() == document, !AXText.isProtected(element),
                  let owner = AXText.element(element, kAXWindowAttribute), CFEqual(owner, window),
                  let live = InputFieldBridge.selection(in: element), live.identity == anchor.extent.identity,
                  live.text(in: element)?.utf16.elementsEqual(selected.utf16) == true else { return false }
            if case .excerpt = anchor.extent { return false }
            guard let focus = AXText.element(application, kAXFocusedUIElementAttribute),
                  !AXText.isProtected(focus) else { return false }
            if field || isNotes {
                guard CFEqual(focus, element) else { return false }
            } else {
                guard let page, let focusedPage = webArea(of: focus), CFEqual(focusedPage, page) else { return false }
            }
            if let page {
                guard let current = webArea(of: element), CFEqual(current, page) else { return false }
            }
            if isNotes { return noteID != nil && notes.canIdentifyNoteWithoutPrompt && notes.selectedNoteID() == noteID }
            return true
        }
        func read() -> ExplainReference {
            if IsSecureEventInputEnabled() || AXText.isProtected(element)
                || AXText.element(application, kAXFocusedUIElementAttribute).map(AXText.isProtected) == true { return .init() }
            guard bound() else { return appOnly }
            var reference = appOnly
            if browser, let page {
                let title = shortTitle(AXText.attribute(page, kAXTitleAttribute) as? String)
                if id != "com.apple.Safari" || title == AXText.attribute(window, kAXTitleAttribute) as? String {
                    reference.title = title
                }
            }
            if field && (isNotes || page != nil), nearbyAllowed(), case .characters(let range) = anchor.extent,
               let length = (AXText.attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
               range.location >= 0, range.length > 0, range.location <= length, range.length <= length - range.location,
               substring(element, range.location, range.length)?.utf16.elementsEqual(selected.utf16) == true,
               !selected.contains(where: \.isNewline) {
                let end = range.location + range.length
                let width = 1200 // UTF-16 units, bounded even for a very long paragraph
                let leftCount = min(width, range.location), rightCount = min(width, length - end)
                if let left = substring(element, range.location - leftCount, leftCount),
                   let right = substring(element, end, rightCount),
                   Range(NSRange(location: left.utf16.count, length: selected.utf16.count),
                         in: left + selected + right) != nil {
                    // An outer sampling boundary may bisect a grapheme cluster.
                    let prefix = range.location > leftCount ? String(left.dropFirst()) : left
                    let suffix = length - end > rightCount ? String(right.dropLast()) : right
                    let nearby = ExplainReference.nearby(left: prefix, right: suffix)
                    reference.before = nearby.before
                    reference.after = nearby.after
                }
            }
            if isNotes, let noteID { reference.title = shortTitle(notes.title(ofSelectedNote: noteID)) }
            return bound() ? reference : appOnly
        }
        return Self(bundleID: id, original: read(), read: read)
    }

    private static func shortTitle(_ value: String?) -> String? {
        guard let value = ExplainReference.safe(value), value.count <= 200, !value.contains(where: \.isNewline) else { return nil }
        return value
    }

    static func substring(_ element: AXUIElement, _ offset: Int, _ length: Int) -> String? {
        if length == 0 { return "" }
        var range = CFRange(location: offset, length: length)
        guard let value = AXValueCreate(.cfRange, &range),
              let text = AXText.parameter(element, kAXStringForRangeParameterizedAttribute, value) as? String,
              text.utf16.count == length else { return nil }
        return text
    }

    static func webArea(of element: AXUIElement, canRead: () -> Bool = { true }) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<32 {
            guard let node = current, canRead(), !AXText.isProtected(node), canRead() else { break }
            let role = AXText.attribute(node, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return node }
            if role == kAXWindowRole { break }
            current = AXText.element(node, kAXParentAttribute)
        }
        return nil
    }
}
