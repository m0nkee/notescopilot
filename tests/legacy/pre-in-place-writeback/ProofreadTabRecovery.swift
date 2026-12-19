import AppKit
import CryptoKit

// Lives independently of the suggestion and its card. A submitted AX request
// can still select the target after either of them has gone away.
@MainActor
struct ProofreadTabSelection {
    enum Decision: String { case clear, restored, protect }
    enum Check: Equatable {
        case passive, tab, positioning(selecting: Bool, anchor: Int? = nil), drag(endingAt: Int?), takeOver
    }
    enum Restore { case notDispatched, unconfirmed, verified }
    struct RestoreAccess {
        let bound: () -> Bool
        let committed: () -> Bool
        let range: () -> NSRange?
        let text: () -> String?
        let selectedText: () -> String?
        let submit: () -> Bool?
    }

    let host: ProofreadHost
    let caret: NSRange
    let target: NSRange
    let inputSource: String
    let anchor: CGRect
    private let sourceLength: Int
    private let source: HMAC<SHA256>.MAC
    private let key: SymmetricKey
    var mayRestore = true
    var sawTarget = false
    var restoreSent = false
    var selectionAcknowledged = false
    var caretRestored = false
    var writtenRange: NSRange?
    private var beforePositioning: (range: NSRange, selecting: Bool)?
    private var repositionedRange: NSRange?
    private var userSelection: NSRange?
    private var dragAnchor: Int?
    let id = UUID()

    init(host: ProofreadHost, sample: ProofreadTextSample, target: CFRange, inputSource: String, anchor: CGRect) {
        self.host = host
        caret = NSRange(location: sample.cursor, length: 0)
        self.target = NSRange(location: target.location, length: target.length)
        self.inputSource = inputSource
        self.anchor = anchor
        sourceLength = sample.length
        let key = SymmetricKey(size: .bits256)
        self.key = key
        source = HMAC<SHA256>.authenticationCode(for: Data(sample.text.utf8), using: key)
    }

    var canRestore: Bool { mayRestore && !restoreSent && writtenRange == nil }
    var isPositioning: Bool { beforePositioning != nil }

    mutating func relinquishRestoration() {
        mayRestore = false
        beforePositioning = nil
        repositionedRange = nil
        dragAnchor = nil
    }

    mutating func forgetUserSelection() { userSelection = nil }

    mutating func resolve(_ range: NSRange?, check: Check, restore: (Self) -> Restore) -> Decision {
        if check == .takeOver {
            relinquishRestoration()
            userSelection = nil
            guard let range else { return .protect }
            userSelection = range
            return .clear
        }
        guard let range else {
            if check != .passive && check != .tab { relinquishRestoration() }
            return .protect
        }
        let atRisk = range == target || range == writtenRange
        if userSelection != range { userSelection = nil }
        if case .drag(let end) = check {
            defer { relinquishRestoration() }
            if atRisk, let start = dragAnchor, let end,
               min(start, end) == range.location, max(start, end) == NSMaxRange(range) {
                userSelection = range
            }
            return atRisk && userSelection != range ? .protect : .clear
        }
        if let before = beforePositioning, range != before.range {
            if atRisk {
                // Two plain clicks cannot distinguish a late AX selection
                // from intentional reselection. Require a selection gesture
                // after the user moved off an observed, acknowledged span.
                if before.selecting, before.range == repositionedRange,
                   selectionAcknowledged, sawTarget, !caretRestored {
                    userSelection = range
                }
                repositionedRange = nil
            } else {
                repositionedRange = range
            }
        }
        if case .positioning(let selecting, let anchor) = check {
            beforePositioning = (range, selecting)
            dragAnchor = anchor
            mayRestore = false
        } else {
            beforePositioning = nil
        }

        guard atRisk else {
            // The read can permit native input without ending the watch: AX
            // can apply an earlier select even after a verified caret restore.
            if range == caret && !sawTarget && mayRestore { return .protect }
            mayRestore = false
            return .clear
        }
        if userSelection == range {
            // The host may replace this span before we next read AX. User
            // ownership of the current selection does not authorize a later
            // selection at the same coordinates.
            if check == .tab { userSelection = nil }
            return .clear
        }
        sawTarget = true
        guard canRestore else { return .protect }
        switch restore(self) {
        case .notDispatched: return .protect
        case .unconfirmed:
            restoreSent = true
            return .protect
        case .verified:
            caretRestored = true
            mayRestore = false
            return .restored
        }
    }

    // Recheck the original document, source and selected range immediately
    // before setting only the caret. This path never changes text.
    func restoreCaret(using access: RestoreAccess) -> Restore {
        func original(_ text: String) -> Bool {
            text.utf16.count == sourceLength &&
                HMAC<SHA256>.isValidAuthenticationCode(source, authenticating: Data(text.utf8), using: key)
        }
        guard access.bound(), access.committed(), access.range() == target, let text = access.text(), original(text),
              access.bound(), let selected = access.selectedText(),
              selected.utf16.elementsEqual((text as NSString).substring(with: target).utf16),
              access.bound(), access.range() == target, let acknowledged = access.submit() else { return .notDispatched }
        guard acknowledged, access.bound(), access.committed(), access.text().map(original) == true,
              access.selectedText() == "", access.range() == caret else { return .unconfirmed }
        return .verified
    }

    func restoreCaret(timeout: Float, permitted: @escaping () -> Bool) -> Restore {
        func sameLayout() -> Bool {
            permitted() && HostShortcutInputSource.current == .layout && HostShortcutInputSource.currentID == inputSource
        }
        func bound() -> Bool {
            sameLayout() && host.same(as: ProofreadHost.focused(host.app, applicationTimeout: timeout, canRead: sameLayout))
                && sameLayout() && host.tabDocumentMatches() == true && sameLayout()
        }
        return restoreCaret(using: RestoreAccess(bound: bound, committed: {
            host.compositionState(input: .layout, canRead: sameLayout) == .committed
        }, range: {
            sameLayout() ? host.selectedRange : nil
        }, text: {
            guard sameLayout(), host.textLength == sourceLength else { return nil }
            return host.text(in: NSRange(location: 0, length: sourceLength), fieldLength: sourceLength, canRead: sameLayout)
        }, selectedText: {
            sameLayout() ? host.tabSelectedText() : nil
        }, submit: {
            host.setRangeResult(CFRange(location: caret.location, length: 0), canSet: sameLayout).map { $0 == .success }
        }))
    }
}

extension ProofreadHost {
    func tabPosition(at point: CGPoint, system: AXUIElement) -> Int? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit, CFEqual(hit, field) else { return nil }
        var point = point
        guard let parameter = AXValueCreate(.cgPoint, &point),
              let value = AXText.parameter(field, kAXRangeForPositionParameterizedAttribute, parameter),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.location != NSNotFound else { return nil }
        return range.location
    }

    func tabSelectedText() -> String? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, kAXSelectedTextAttribute as CFString, &raw)
        if status == .noValue && raw == nil { return "" }
        return status == .success ? raw as? String : nil
    }

    static func focusedTabEditor(_ app: NSRunningApplication, timeout: Float,
                                 permitted: () -> Bool) -> ProofreadEditorFocus? {
        guard permitted() else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(ax, timeout) == .success else { return nil }
        // Tab dispatch already proves this direct binding in native TextEdit.
        guard permitted(), let window = AXText.element(ax, kAXFocusedWindowAttribute),
              permitted(), let field = AXText.element(ax, kAXFocusedUIElementAttribute),
              permitted() else { return nil }
        return ProofreadEditorFocus(app: app, field: field, window: window, page: nil)
    }

    func tabDocumentMatches() -> Bool? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &raw)
        if status == .noValue || status == .attributeUnsupported { return document == nil }
        guard status == .success else { return nil }
        let identity = (raw as? URL)?.absoluteString ?? raw as? String
        guard raw == nil || identity != nil else { return nil }
        return identity == document
    }
}
