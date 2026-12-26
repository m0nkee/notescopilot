import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum ResultWriteAction: String {
    case insert = "i", replace = "r"

    static let modifierHint = "⌃⇧⌘"
    static let eventModifiers: NSEvent.ModifierFlags = [.control, .shift, .command]
    static let cgModifiers: CGEventFlags = [.maskControl, .maskShift, .maskCommand]
    static let relevantModifiers: NSEvent.ModifierFlags = [.control, .shift, .command, .option, .function, .help]
    static let relevantCGModifiers: CGEventFlags = [.maskControl, .maskShift, .maskCommand, .maskAlternate, .maskSecondaryFn, .maskHelp]
    static let selectFirst = "Select the text you want to replace, then reopen the writing tool."
    static let selectionEndHelp = "Place the caret at the end of the original selection, then press %@. You can also copy the result."
    static let manualWrite = "Copy the result, then paste it in the original app at the caret or over the text you select."
    static let unavailable = "Writing is unavailable in this field. You can still copy the result."
    static let noOutput = "There’s no result available to write."

    static func hasOutput(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hint: String { Self.modifierHint + rawValue.uppercased() }
    var title: String { L10n.text(self == .insert ? "Insert" : "Replace") }
    var labeledHint: String { "\(title) \(hint)" }

    static func shortcut(_ characters: String?, modifiers: NSEvent.ModifierFlags, repeatKey: Bool,
                         hasMarkedText: Bool) -> Self? {
        guard !repeatKey, !hasMarkedText, modifiers.intersection(relevantModifiers) == eventModifiers,
              let key = characters?.lowercased() else { return nil }
        return Self(rawValue: key)
    }

    func range(at original: CFRange, explicitAnchor: CFRange? = nil, in value: String) -> CFRange? {
        let anchor = explicitAnchor ?? original
        let text = value as NSString
        func valid(_ span: CFRange) -> Bool {
            guard span.location >= 0, span.location <= text.length, span.length >= 0,
                  span.length <= text.length - span.location else { return false }
            return [span.location, span.location + span.length].allSatisfy { offset in
                offset == text.length || !(0xDC00...0xDFFF).contains(text.character(at: offset))
            }
        }
        guard valid(original), valid(anchor) else { return nil }
        if self == .replace { return anchor.length > 0 ? anchor : nil }
        return CFRange(location: original.location + original.length, length: 0)
    }

    func inPlaceRange(at original: CFRange, explicitAnchor: CFRange? = nil, in value: String) -> CFRange? {
        guard let target = range(at: original, explicitAnchor: explicitAnchor, in: value),
              target.location == original.location, target.length == original.length else { return nil }
        return target
    }

    // A selected insertion may use this endpoint only after the editor independently reports that caret.
    func writeRange(at original: CFRange, anchor: CFRange?, in value: String) -> CFRange? {
        guard self == .insert, original.length > 0 else {
            return inPlaceRange(at: original, explicitAnchor: anchor, in: value)
        }
        guard let end = range(at: original, in: value),
              let selected = Range(NSRange(location: original.location, length: original.length), in: value),
              selected.lowerBound.samePosition(in: value) != nil,
              selected.upperBound.samePosition(in: value) != nil else { return nil }
        return end
    }
}

enum InstructionWriteResult {
    case written, needsSelectionEnd, manual, failed(String)

    init(_ error: String?) { self = error.map(Self.failed) ?? .written }

    var message: String? {
        switch self {
        case .written: return nil
        case .needsSelectionEnd: return L10n.format(ResultWriteAction.selectionEndHelp, ResultWriteAction.insert.hint)
        case .manual: return L10n.text(ResultWriteAction.manualWrite)
        case .failed(let message): return message
        }
    }
}

@MainActor
enum ResultWriteClaim {
    private static var active = false

    static func begin() -> Bool {
        guard !active else { return false }
        active = true
        return true
    }

    static func end() { active = false }
}

enum SelectionScope: String {
    case notes, global

    enum PrivacyMode: String {
        case blocklist, allowlist

        static let defaultsKey = "nc.selai.privacy.mode"
    }

    static let defaultsKey = "nc.selai.scope"
    static let enabledKey = "nc.selai.enabled"
    static let pausedKey = "nc.selai.paused"
    static let privacyAppsKey = "nc.selai.privacy.apps"

    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .notes
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
    }

    static func privacyMode(in defaults: UserDefaults = .standard) -> PrivacyMode {
        defaults.string(forKey: PrivacyMode.defaultsKey).flatMap(PrivacyMode.init(rawValue:)) ?? .blocklist
    }

    static func isPaused(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: pausedKey)
    }

    /// 只保存应用标识，不保存选中文本。
    static func privacyApps(in defaults: UserDefaults = .standard) -> [String] {
        (defaults.stringArray(forKey: privacyAppsKey) ?? []).filter { !$0.isEmpty }
    }

    static func allowsGlobalSelection(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && current(in: defaults) == .global && !isPaused(in: defaults)
    }

    static func allowsApplication(_ app: NSRunningApplication?, in defaults: UserDefaults = .standard) -> Bool {
        guard allowsGlobalSelection(in: defaults), let app else { return false }
        let identity = app.bundleIdentifier ?? app.localizedName ?? String(app.processIdentifier)
        return allows(identity: identity, in: defaults)
    }

    static func allows(identity: String, in defaults: UserDefaults = .standard) -> Bool {
        allowsGlobalSelection(in: defaults) && passesAppList(identity, in: defaults)
    }

    static func passesAppList(_ identity: String, in defaults: UserDefaults = .standard) -> Bool {
        let apps = Set(privacyApps(in: defaults))
        return privacyMode(in: defaults) == .allowlist ? apps.contains(identity) : !apps.contains(identity)
    }

    static func allowsResultWrite(in app: NSRunningApplication, defaults: UserDefaults = .standard,
                                  requiresGlobalScope: Bool = true) -> Bool {
        !app.isTerminated && !isPaused(in: defaults) &&
            passesAppList(app.bundleIdentifier ?? app.localizedName ?? String(app.processIdentifier), in: defaults) &&
            (!requiresGlobalScope || app.bundleIdentifier == NotesBridge.notesBundleID || allowsApplication(app, in: defaults))
    }
}

enum AXText {
    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ object: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(object, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &writable) == .success && writable.boolValue
    }

    static func range(of element: AXUIElement, attribute name: String = kAXSelectedTextRangeAttribute) -> CFRange? {
        guard let value = attribute(element, name),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    static func parameter(_ element: AXUIElement, _ name: String, _ argument: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, argument, &value) == .success else { return nil }
        return value
    }

    static func bounds(_ element: AXUIElement, _ selection: CFRange) -> CGRect? {
        var range = selection
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        return rect(self.parameter(element, kAXBoundsForRangeParameterizedAttribute, parameter))
    }

    static func rect(_ value: CFTypeRef?) -> CGRect? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty, !rect.isInfinite else { return nil }
        return rect
    }

    static func isProtected(_ element: AXUIElement) -> Bool {
        attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
            || attribute(element, "AXProtectedContent") as? Bool == true
            || attribute(element, "AXSecureTextEntry") as? Bool == true
    }

    static func isPrivateForWriting(_ element: AXUIElement) -> Bool {
        guard !isProtected(element) else { return true }
        return [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, "AXDOMIdentifier", "AXDOMAutocomplete"]
            .compactMap { attribute(element, $0) as? String }
            .map { $0.lowercased().filter(\.isLetter) }
            .contains { value in
                ["securetext", "protected", "private", "sensitive", "password", "passcode", "creditcard",
                 "cardnumber", "onetimecode", "verificationcode", "securitycode", "username", "emailaddress",
                 "phonenumber", "ccnumber", "cccsc", "ccname"].contains(where: value.contains)
            }
    }

    enum MarkedTextState: Equatable {
        case empty
        case composing(NSRange?)
        case unavailable
        case unknown
    }

    static func markedTextState(_ element: AXUIElement, canRead: () -> Bool = { true }) -> MarkedTextState {
        var sawEmpty = false
        var sawError = false
        for name in ["AXMarkedTextRange", "AXTextInputMarkedRange"] {
            guard canRead() else { return .unknown }
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, name as CFString, &raw)
            switch status {
            case .success:
                guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return .unknown }
                var range = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.length >= 0 else { return .unknown }
                if range.length > 0 {
                    let span = range.location >= 0 && range.location != NSNotFound
                        ? NSRange(location: range.location, length: range.length) : nil
                    return .composing(span)
                }
                sawEmpty = true
            case .noValue, .attributeUnsupported, .notImplemented:
                break
            default:
                sawError = true
            }
        }
        if sawError { return .unknown }
        if sawEmpty { return .empty }
        guard canRead() else { return .unknown }
        if let markers = attribute(element, "AXMarkedTextMarkerRange"), CFGetTypeID(markers) == AXTextMarkerRangeGetTypeID() {
            let range = markers as! AXTextMarkerRange
            return CFEqual(AXTextMarkerRangeCopyStartMarker(range), AXTextMarkerRangeCopyEndMarker(range))
                ? .empty : .composing(nil)
        }
        return .unavailable
    }

    static func permitsMarkedText(state: MarkedTextState, input: HostShortcutInputSource) -> Bool {
        switch state {
        case .empty: return true
        case .unavailable: return input == .layout
        case .composing, .unknown: return false
        }
    }

    static func isComposing(_ element: AXUIElement) -> Bool {
        if case .composing = markedTextState(element) { return true }
        return false
    }

    static func hasCommittedWritingInput(_ element: AXUIElement, in application: AXUIElement,
                                         canRead: () -> Bool = { true }) -> Bool {
        guard canRead(), !IsSecureEventInputEnabled() else { return false }
        let input = HostShortcutInputSource.current
        return permitsWriting(input: input,
            hasNoMarkedText: hasNoMarkedText(element, input: input, canRead: canRead),
            candidateWindowIsAbsent: chineseCandidateWindowIsAbsent(in: application, canRead: canRead)) && canRead()
    }

    static func permitsWriting(input: HostShortcutInputSource, hasNoMarkedText: @autoclosure () -> Bool,
                               candidateWindowIsAbsent: @autoclosure () -> Bool?) -> Bool {
        // Chinese candidate UI can remain active with an empty marked range.
        input != .unsupported && hasNoMarkedText() && (input != .chineseIME || candidateWindowIsAbsent() == true)
    }

    private static func hasNoMarkedText(_ element: AXUIElement, input: HostShortcutInputSource,
                                        canRead: () -> Bool) -> Bool {
        permitsMarkedText(state: markedTextState(element, canRead: canRead), input: input)
    }

    static func chineseCandidateWindowIsAbsent(timeout: Float? = nil, in application: AXUIElement,
                                               canRead: () -> Bool = { true }) -> Bool? {
        let deadline = timeout.map { ProcessInfo.processInfo.systemUptime + Double($0) * 2 }
        func permitted() -> Bool { canRead() && (deadline.map { ProcessInfo.processInfo.systemUptime < $0 } ?? true) }
        func setTimeout(_ element: AXUIElement) -> Bool {
            guard let timeout else { return true }
            return AXUIElementSetMessagingTimeout(element, timeout) == .success
        }
        guard permitted(), let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        let inputPIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard let id = app.bundleIdentifier,
                  id == "com.apple.inputmethod.SCIM" || id == "com.apple.inputmethod.TCIM" ||
                  id.hasPrefix("com.apple.inputmethod.SCIM.") || id.hasPrefix("com.apple.inputmethod.TCIM.") else { return nil }
            return app.processIdentifier
        })
        if windows.contains(where: { ($0[kCGWindowOwnerPID as String] as? pid_t).map(inputPIDs.contains) == true }) { return false }
        guard permitted(), setTimeout(application) else { return nil }
        var rawWindows: CFTypeRef?
        let windowsStatus = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &rawWindows)
        let hostWindows: [AXUIElement]
        if windowsStatus == .success, let list = rawWindows as? [AXUIElement] {
            hostWindows = list
        } else {
            var pid: pid_t = 0
            if AXUIElementGetPid(application, &pid) == .success,
               pid == ProcessInfo.processInfo.processIdentifier,
               [.noValue, .attributeUnsupported, .apiDisabled].contains(windowsStatus) {
                return permitted() ? true : nil
            }
            return nil
        }
        func readOptionalString(_ element: AXUIElement, _ attribute: String) -> (verified: Bool, value: String?) {
            guard permitted(), setTimeout(element) else { return (false, nil) }
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) {
            case .success:
                let value = raw as? String
                return (value != nil, value)
            case .noValue, .attributeUnsupported:
                return (true, nil)
            default:
                return (false, nil)
            }
        }
        for window in hostWindows {
            let subrole = readOptionalString(window, kAXSubroleAttribute)
            guard subrole.verified else { return nil }
            guard subrole.value == kAXDialogSubrole else { continue }
            guard permitted(), let children = AXText.attribute(window, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
            for child in children {
                let identifier = readOptionalString(child, kAXIdentifierAttribute)
                guard identifier.verified else { return nil }
                if identifier.value == "InputMethodCandidateList" { return false }
            }
        }
        return permitted() ? true : nil
    }
}

// Chromium and Electron expose the renderer's accessibility tree on request. Remember
// each activation because requesting the mode on every poll resets Chromium's debounce.
@MainActor
final class BrowserSelectionAccess {
    private var current: NSRunningApplication?
    private var attribute: String?
    private var requested = false
    private var nextCheck = Date.distantPast

    func update(for app: NSRunningApplication?) {
        if current != app {
            if let current, !current.isTerminated, requested, let attribute {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(current.processIdentifier), attribute as CFString, kCFBooleanFalse)
            }
            current = app
            attribute = nil
            requested = false
            nextCheck = .distantPast
        }
        guard let app, Date() >= nextCheck else { return }
        nextCheck = Date().addingTimeInterval(3)
        if attribute == nil {
            // Launch Services may announce a new process before its bundle and AX server are ready.
            guard let frameworks = app.bundleURL?.appendingPathComponent("Contents/Frameworks") else { return }
            let files = FileManager.default
            if files.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path) {
                attribute = "AXManualAccessibility"
            } else if let bundles = try? files.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil),
                      bundles.contains(where: { framework in
                          framework.pathExtension == "framework" && files.fileExists(
                              atPath: framework.appendingPathComponent("Resources/chrome_100_percent.pak").path)
                      }) {
                attribute = "AXEnhancedUserInterface"
            } else {
                nextCheck = .distantFuture
                return
            }
        }
        guard let attribute else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.2)
        if AXText.attribute(element, attribute) as? Bool == true { return }
        if requested, AXText.attribute(element, "AXManualAccessibility") != nil,
           AXText.element(element, kAXFocusedUIElementAttribute) != nil { return }
        // Chrome forwards the request and can still report attributeUnsupported from AppKit.
        let status = AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue)
        if status == .success || status == .attributeUnsupported { requested = true }
    }
}

struct InputFieldHost {
    let application: NSRunningApplication
    let window: AXUIElement
    let editable: Bool
}

enum SelectionExtent {
    case characters(CFRange)
    case markers(AXTextMarkerRange)
    case excerpt(String) // Some read-only controls expose only AXSelectedText.

    enum Identity: Hashable {
        case characters(Int, Int), markers(Data, Data), excerpt(String)
    }

    var identity: Identity {
        switch self {
        case .characters(let range): return .characters(range.location, range.length)
        case .markers(let range):
            func bytes(_ marker: AXTextMarker) -> Data {
                Data(bytes: AXTextMarkerGetBytePtr(marker), count: AXTextMarkerGetLength(marker))
            }
            return .markers(bytes(AXTextMarkerRangeCopyStartMarker(range)), bytes(AXTextMarkerRangeCopyEndMarker(range)))
        case .excerpt(let text): return .excerpt(text)
        }
    }

    func bounds(in element: AXUIElement) -> CGRect? {
        switch self {
        case .characters(let range): return AXText.bounds(element, range)
        case .markers(let range):
            return AXText.rect(AXText.parameter(element, "AXBoundsForTextMarkerRange", range))
        case .excerpt: return nil
        }
    }

    func text(in element: AXUIElement) -> String? {
        if case .markers(let range) = self,
           let text = AXText.parameter(element, "AXStringForTextMarkerRange", range) as? String, !text.isEmpty { return text }
        if case .excerpt(let text) = self { return text }
        return AXText.attribute(element, kAXSelectedTextAttribute) as? String
    }
}

struct TextSelectionAnchor {
    enum Source { case notes, input(InputFieldHost) }
    let element: AXUIElement
    let extent: SelectionExtent
    var bounds: CGRect?
    let source: Source

    init(element: AXUIElement, extent: SelectionExtent, bounds: CGRect? = nil, source: Source) {
        self.element = element
        self.extent = extent
        self.bounds = bounds
        self.source = source
    }

    init(element: AXUIElement, range: CFRange, bounds: CGRect?) {
        self.init(element: element, extent: .characters(range), bounds: bounds, source: .notes)
    }

    var signature: String {
        let owner: String
        switch source {
        case .notes: owner = "notes"
        case .input(let host): owner = "\(host.application.processIdentifier):\(CFHash(host.window)):\(host.editable)"
        }
        return "\(owner):\(CFHash(element)):\(extent.identity.hashValue)"
    }

    func matches(_ element: AXUIElement, _ range: CFRange) -> Bool {
        CFEqual(self.element, element) && extent.identity == .characters(range.location, range.length)
    }
}

struct InputFieldSelection {
    let host: InputFieldHost
    let anchor: TextSelectionAnchor
    let text: String
    let fieldValue: String? // Full value is captured only for a verified editable target.
    let document: String?
    let windowTitle: String?
}

/// An editable source captured before a writing panel takes focus.
@MainActor
struct InstructionInsertionTarget {
    private enum Destination {
        case notes(NotesBridge.InstructionCaret)
        case input(InputFieldBridge.InstructionCaret)
    }

    private let destination: Destination
    private let foreground: SourceForeground
    let application: NSRunningApplication
    private let replacementAnchor: CFRange?
    var originallySelected: Bool {
        switch destination {
        case .notes(let target): return target.snapshot.range.length > 0
        case .input(let target): return target.field.range.length > 0
        }
    }
    var canReplace: Bool {
        switch destination {
        case .notes(let target):
            return ResultWriteAction.replace.inPlaceRange(at: target.snapshot.range, explicitAnchor: replacementAnchor,
                                                          in: target.snapshot.documentText) != nil
        case .input(let target):
            return ResultWriteAction.replace.inPlaceRange(at: target.field.range, explicitAnchor: replacementAnchor,
                                                          in: target.field.value) != nil
        }
    }

    @MainActor
    private final class SourceForeground {
        private let center = NSWorkspace.shared.notificationCenter
        private var observer: NSObjectProtocol?
        private var axObserver: AXObserver?
        private let sourcePID: pid_t
        private var watchedWindow: AXUIElement?
        private var watchedField: AXUIElement?
        private var watchedWindowTitle: String?
        private(set) var switchedAway = false
        private(set) var targetChanged = false

        var invalidated: Bool { switchedAway || targetChanged }

        init(application: NSRunningApplication) {
            sourcePID = application.processIdentifier
            let pid = sourcePID
            let ownPID = ProcessInfo.processInfo.processIdentifier
            observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                          object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let active = app.processIdentifier
                if active != pid && active != ownPID {
                    MainActor.assumeIsolated { self?.switchedAway = true }
                }
            }
        }

        func watch(window: AXUIElement, field: AXUIElement, windowTitle: String?) {
            guard axObserver == nil, AXIsProcessTrusted() else { return }
            watchedWindow = window
            watchedField = field
            watchedWindowTitle = windowTitle
            var created: AXObserver?
            let callback: AXObserverCallback = { _, element, name, ref in
                guard let ref else { return }
                let monitor = Unmanaged<SourceForeground>.fromOpaque(ref).takeUnretainedValue()
                MainActor.assumeIsolated { monitor.handleAX(element, name as String) }
            }
            guard AXObserverCreate(sourcePID, callback, &created) == .success, let created else { return }
            axObserver = created
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
            let appElement = AXUIElementCreateApplication(sourcePID)
            let ref = Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification] {
                _ = AXObserverAddNotification(created, appElement, name as CFString, ref)
            }
            for name in [kAXUIElementDestroyedNotification, kAXTitleChangedNotification] {
                _ = AXObserverAddNotification(created, window, name as CFString, ref)
            }
            for name in [kAXValueChangedNotification, kAXUIElementDestroyedNotification] {
                _ = AXObserverAddNotification(created, field, name as CFString, ref)
            }
        }

        private func handleAX(_ element: AXUIElement, _ name: String) {
            guard !invalidated else { return }
            switch name {
            case kAXValueChangedNotification:
                if let watchedField, CFEqual(element, watchedField) { targetChanged = true }
            case kAXUIElementDestroyedNotification:
                if (watchedField.map { CFEqual(element, $0) } == true) ||
                   (watchedWindow.map { CFEqual(element, $0) } == true) {
                    targetChanged = true
                }
            case kAXFocusedWindowChangedNotification:
                if let watchedWindow, !CFEqual(element, watchedWindow) {
                    targetChanged = true
                }
            case kAXFocusedUIElementChangedNotification:
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == sourcePID,
                   let watchedField, !CFEqual(element, watchedField) {
                    targetChanged = true
                }
            case kAXTitleChangedNotification:
                if let watchedWindow, CFEqual(element, watchedWindow),
                   AXText.attribute(watchedWindow, kAXTitleAttribute) as? String != watchedWindowTitle {
                    targetChanged = true
                }
            default: break
            }
        }

        deinit {
            if let observer { center.removeObserver(observer) }
            if let axObserver {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
            }
        }
    }

    var hasInvalidated: Bool { foreground.invalidated }

    func sharesHostCapture(with other: Self) -> Bool { foreground === other.foreground }

    func isCurrentForReview(panelIsKey: Bool) -> Bool {
        guard !foreground.invalidated, !application.isTerminated, !IsSecureEventInputEnabled() else { return false }
        switch destination {
        case .notes(let caret):
            return NotesBridge.shared.readNotesSnapshot().map(caret.snapshot.matches) == true
        case .input(let caret):
            return InputFieldBridge.targetIsCurrentForReview(caret, panelIsKey: panelIsKey)
        }
    }

    static func capture(in app: NSRunningApplication, selection: InputFieldSelection? = nil,
                        notesSelection: NotesBridge.SelectionSnapshot? = nil,
                        anchor: NSRange? = nil, matching text: String? = nil,
                        matchingSelection: String? = nil) -> Self? {
        guard !app.isTerminated, !IsSecureEventInputEnabled(),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        let foreground = SourceForeground(application: app)
        let destination: Destination
        let value: String
        let selected: CFRange
        let window: AXUIElement
        let windowTitle: String?
        if app.bundleIdentifier == NotesBridge.notesBundleID {
            guard NotesBridge.shared.canIdentifyNoteWithoutPrompt,
                  let caret = NotesBridge.shared.captureInstructionCaret(in: app) else { return nil }
            if let notesSelection, !caret.snapshot.matches(notesSelection) { return nil }
            destination = .notes(caret)
            value = caret.snapshot.documentText
            selected = caret.snapshot.range
            window = caret.window
            windowTitle = AXText.attribute(window, kAXTitleAttribute) as? String
        } else {
            guard let caret = InputFieldBridge.captureInstructionCaret(in: app) else { return nil }
            if let selection {
                guard CFEqual(caret.host.window, selection.host.window), CFEqual(caret.element, selection.anchor.element),
                      selection.anchor.matches(caret.element, caret.field.range), caret.document == selection.document,
                      caret.windowTitle == selection.windowTitle,
                      selection.fieldValue?.utf16.elementsEqual(caret.field.value.utf16) == true else { return nil }
            }
            destination = .input(caret)
            value = caret.field.value
            selected = caret.field.range
            window = caret.host.window
            windowTitle = caret.windowTitle
        }
        let field: AXUIElement
        switch destination {
        case .notes(let target): field = target.snapshot.element
        case .input(let target): field = target.element
        }
        foreground.watch(window: window, field: field, windowTitle: windowTitle)
        guard !foreground.invalidated, InputFieldBridge.canWriteAtSelection(in: app, field: field) else { return nil }
        if let matchingSelection {
            guard let span = ResultWriteAction.replace.inPlaceRange(at: selected, in: value),
                  (value as NSString).substring(with: NSRange(location: span.location, length: span.length))
                    .utf16.elementsEqual(matchingSelection.utf16) else { return nil }
        }
        var replacement: CFRange?
        if let anchor {
            guard let text, let range = Range(anchor, in: value), !range.isEmpty,
                  value[range].utf16.elementsEqual(text.utf16) else { return nil }
            replacement = CFRange(location: anchor.location, length: anchor.length)
        }
        return Self(destination: destination, foreground: foreground, application: app, replacementAnchor: replacement)
    }

    func canRouteHostShortcut() -> Bool {
        guard InputFieldBridge.hasHostBoundWriteTransaction, !foreground.invalidated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else {
            return false
        }
        let app = AXUIElementCreateApplication(application.processIdentifier)
        let system = AXUIElementCreateSystemWide()
        let timeout: Float = 0.015
        guard AXUIElementSetMessagingTimeout(system, timeout) == .success else { return false }
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        guard AXUIElementSetMessagingTimeout(app, timeout) == .success else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.065
        func permitted() -> Bool {
            ProcessInfo.processInfo.systemUptime < deadline &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier
        }
        let window: AXUIElement
        switch destination {
        case .notes(let target): window = target.window
        case .input(let target): window = target.host.window
        }
        guard let live = AXText.element(app, kAXFocusedWindowAttribute), CFEqual(live, window), permitted(),
              let field = InputFieldBridge.focusedElement(in: application, application: app, fallbackTimeout: nil),
              CFEqual(field, fieldElement) else { return false }
        return AXText.hasCommittedWritingInput(field, in: app, canRead: permitted)
    }

    var fieldElement: AXUIElement {
        switch destination {
        case .notes(let target): return target.snapshot.element
        case .input(let target): return target.element
        }
    }

    func write(_ action: ResultWriteAction, text: String, html: String? = nil,
               isValid: @escaping () -> Bool) async -> InstructionWriteResult {
        guard isValid(), !Task.isCancelled else { return .failed(L10n.text("Operation canceled.")) }
        guard ResultWriteAction.hasOutput(text) else { return .failed(L10n.text(ResultWriteAction.noOutput)) }
        guard InputFieldBridge.hasHostBoundWriteTransaction else { return .manual }
        guard action != .replace || canReplace else { return .failed(L10n.text(ResultWriteAction.selectFirst)) }
        guard !foreground.invalidated else { return .failed(L10n.text("The original app, text field, or selection changed.")) }
        guard ResultWriteClaim.begin() else { return .failed(L10n.text("Another write is in progress.")) }
        defer { ResultWriteClaim.end() }
        let isCurrent = { !foreground.invalidated && isValid() }
        switch destination {
        case .notes(let caret):
            return await NotesBridge.shared.writeInstruction(text, action: action, anchor: replacementAnchor,
                                                              html: html, into: caret, isValid: isCurrent)
        case .input(let caret):
            return await InputFieldBridge.writeInstruction(text, action: action, anchor: replacementAnchor,
                                                           into: caret, isValid: isCurrent)
        }
    }

    /// The standalone panel activates NotesCopilot. Only that handoff may
    /// reactivate the bound app. Never pull focus back from a different app.
    static func restoreHost(_ app: NSRunningApplication, isValid: () -> Bool) async -> Bool {
        guard isValid(), !Task.isCancelled, !app.isTerminated, !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication else { return false }
        if front.processIdentifier == app.processIdentifier { return true }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard front.processIdentifier == ownPID, app.activate(options: []) else { return false }
        for _ in 0..<16 {
            guard isValid(), !Task.isCancelled, !app.isTerminated, !IsSecureEventInputEnabled(),
                  let current = NSWorkspace.shared.frontmostApplication else { return false }
            if current.processIdentifier == app.processIdentifier { return true }
            guard current.processIdentifier == ownPID else { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

}

@MainActor
enum InputFieldBridge {
    // AXSelectedText and application-menu Paste can execute after a timeout with a different
    // selection or first responder. Current external hosts supply no transaction that checks
    // the captured document and target at execution time.
    static let hasHostBoundWriteTransaction = false

    struct InstructionFieldSnapshot {
        let value: String
        let range: CFRange
        private let editorIsEmpty: Bool?

        init(value: String, range: CFRange, editorIsEmpty: Bool?) {
            self.value = value
            self.range = range
            self.editorIsEmpty = !value.isEmpty && range.location == 0 && range.length == 0 ? editorIsEmpty : nil
        }

        var showsPlaceholder: Bool { editorIsEmpty == true }

        func matches(_ current: Self) -> Bool {
            range.location == current.range.location && range.length == current.range.length
                && value.utf16.elementsEqual(current.value.utf16)
                && editorIsEmpty == current.editorIsEmpty
        }

        func expectedValue(inserting text: String) -> String {
            if showsPlaceholder { return text }
            return (value as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length), with: text)
        }

        func verifiesInsertion(_ actual: String, expected: String, pasted: Bool,
                               editorIsEmpty: @autoclosure () -> Bool?) -> Bool {
            if showsPlaceholder {
                guard actual.utf16.elementsEqual(expected.utf16) else { return false }
                // If the result literally equals the placeholder, AXValue cannot
                // distinguish an unchanged editor from a successful paste.
                return !actual.utf16.elementsEqual(value.utf16) || editorIsEmpty() == false
            }
            let length = expected.utf16.count - value.utf16.count + range.length
            return InputFieldBridge.matchesWrite(actual, expected: expected,
                inserted: NSRange(location: range.location, length: length), pasted: pasted)
        }
    }

    struct InstructionCaret {
        let host: InputFieldHost
        let element: AXUIElement
        let field: InstructionFieldSnapshot
        let document: String?
        let windowTitle: String?
        let page: AXUIElement?
        let pageURL: String?
    }

    private enum CaretFocus: Equatable { case ready, restoring, changed }

    static func selection(in element: AXUIElement) -> SelectionExtent? {
        if let ranges = AXText.attribute(element, kAXSelectedTextRangesAttribute) as? [Any], ranges.count > 1 { return nil }
        let range = AXText.range(of: element)
        if let range, range.location >= 0, range.length > 0 { return .characters(range) }
        if let raw = AXText.attribute(element, "AXSelectedTextMarkerRange"), CFGetTypeID(raw) == AXTextMarkerRangeGetTypeID() {
            let markers = raw as! AXTextMarkerRange
            let start = AXTextMarkerRangeCopyStartMarker(markers), end = AXTextMarkerRangeCopyEndMarker(markers)
            guard !CFEqual(start, end) else { return nil }
            if let length = AXText.parameter(element, "AXLengthForTextMarkerRange", markers) as? NSNumber, length.intValue <= 0 { return nil }
            return .markers(markers)
        }
        if range == nil, let text = AXText.attribute(element, kAXSelectedTextAttribute) as? String, !text.isEmpty { return .excerpt(text) }
        return nil
    }

    private static func isField(_ role: String?) -> Bool {
        guard let role else { return false }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
    }

    private static func isEditableField(_ element: AXUIElement, role: String?) -> Bool {
        let editable = AXText.attribute(element, "AXEditable") as? Bool
        return editable != false && (isField(role) || editable == true) &&
            !AXText.isPrivateForWriting(element) && isWritable(element)
    }

    static func isWritable(_ element: AXUIElement) -> Bool {
        // WebKit advertises writable AXSelectedText even for readonly HTML inputs.
        AXText.attribute(element, kAXEnabledAttribute) as? Bool != false &&
            (AXText.isSettable(element, kAXValueAttribute) ||
             (AXText.attribute(element, "AXEditable") as? Bool == true && AXText.isSettable(element, kAXSelectedTextAttribute)))
    }

    private static func instructionRange(in element: AXUIElement, value: String) -> CFRange? {
        guard isEditableField(element, role: AXText.attribute(element, kAXRoleAttribute) as? String),
              let range = AXText.range(of: element), ResultWriteAction.insert.range(at: range, in: value) != nil,
              ((AXText.attribute(element, kAXSelectedTextRangesAttribute) as? [Any])?.count ?? 0) <= 1
        else { return nil }
        let selected = AXText.attribute(element, kAXSelectedTextAttribute) as? String
        if range.length == 0 {
            guard selected?.isEmpty != false, selection(in: element) == nil else { return nil }
        } else {
            let exact = (value as NSString).substring(with: NSRange(location: range.location, length: range.length))
            guard selected?.utf16.elementsEqual(exact.utf16) == true else { return nil }
        }
        return range
    }

    nonisolated static func emptyProseMirrorState(
        role: String?, classes: [String]?, children: @autoclosure () -> [(role: String?, classes: [String]?)]?
    ) -> Bool? {
        guard let role else { return nil }
        guard role == kAXTextAreaRole else { return false }
        guard let classes else { return nil }
        guard classes.contains("ProseMirror") else { return false }
        guard let children = children() else { return nil }
        guard children.count == 1 else { return false }
        guard let child = children.first, let childRole = child.role else { return nil }
        guard childRole == kAXGroupRole else { return false }
        return child.classes.map { $0.contains("is-empty") && $0.contains("is-editor-empty") }
    }

    private static func emptyProseMirrorState(in element: AXUIElement) -> Bool? {
        func directChildren() -> [(role: String?, classes: [String]?)]? {
            guard let children = AXText.attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
            // Two children already rule out the empty-editor structure.
            return children.prefix(2).map {
                (AXText.attribute($0, kAXRoleAttribute) as? String,
                 AXText.attribute($0, "AXDOMClassList") as? [String])
            }
        }
        return emptyProseMirrorState(role: AXText.attribute(element, kAXRoleAttribute) as? String,
                                    classes: AXText.attribute(element, "AXDOMClassList") as? [String],
                                    children: directChildren())
    }

    private static func instructionField(in element: AXUIElement) -> InstructionFieldSnapshot? {
        guard !AXText.isPrivateForWriting(element),
              let value = AXText.attribute(element, kAXValueAttribute) as? String,
              let range = instructionRange(in: element, value: value) else { return nil }
        let editorIsEmpty = range.location == 0 && !value.isEmpty ? emptyProseMirrorState(in: element) : nil
        return InstructionFieldSnapshot(value: value, range: range, editorIsEmpty: editorIsEmpty)
    }

    static func captureInstructionCaret(in app: NSRunningApplication) -> InstructionCaret? {
        guard AXIsProcessTrusted(), !app.isTerminated, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        guard let window = AXText.element(application, kAXFocusedWindowAttribute),
              let element = focusedElement(in: app, application: application),
              AXText.hasCommittedWritingInput(element, in: application),
              let field = instructionField(in: element) else { return nil }
        let page = webArea(of: element)
        let caret = InstructionCaret(host: InputFieldHost(application: app, window: window, editable: true),
                                     element: element, field: field, document: document(of: window),
                                     windowTitle: AXText.attribute(window, kAXTitleAttribute) as? String,
                                     page: page, pageURL: page.flatMap(pageURL))
        return instructionFocus(caret) == .ready ? caret : nil
    }

    private static func instructionFocus(_ target: InstructionCaret, matching expected: InstructionFieldSnapshot? = nil,
                                         checkingText: Bool = true) -> CaretFocus {
        let app = target.host.application
        let element = target.element
        guard !app.isTerminated, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return .changed }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        guard let window = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(window, target.host.window),
              document(of: window) == target.document,
              AXText.attribute(window, kAXTitleAttribute) as? String == target.windowTitle
        else { return .changed }

        var focused: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused)
        let focus: CaretFocus
        if let live = focusedElement(in: app, application: application, appFocus: (status, focused)) {
            guard CFEqual(live, element) else { return .changed }
            focus = .ready
        } else if status == .noValue || (status == .success && focused == nil) {
            // The same editor may briefly lose reported focus during an
            // Electron handoff. This state may wait but can never write.
            focus = .restoring
        } else {
            return .changed
        }

        let owner = AXText.element(element, kAXWindowAttribute)
        if let owner {
            guard CFEqual(owner, window) else { return .changed }
        } else if focus == .restoring {
            return .changed
        }
        guard webArea(of: element) == target.page, target.page.flatMap(pageURL) == target.pageURL,
              !AXText.isPrivateForWriting(element), AXText.hasCommittedWritingInput(element, in: application), isWritable(element),
              !checkingText || instructionField(in: element).map((expected ?? target.field).matches) == true,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier, !IsSecureEventInputEnabled()
        else { return .changed }

        if focus == .ready {
            guard let liveWindow = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(liveWindow, window),
                  let liveEditor = focusedElement(in: app, application: application), CFEqual(liveEditor, element)
            else { return .changed }
        }
        return focus
    }

    static func targetIsCurrentForReview(_ target: InstructionCaret, panelIsKey: Bool) -> Bool {
        let app = target.host.application
        let element = target.element
        guard !app.isTerminated, !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == app.processIdentifier ||
                  (panelIsKey && front.processIdentifier == ProcessInfo.processInfo.processIdentifier) else { return false }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        guard let window = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(window, target.host.window),
              document(of: window) == target.document,
              AXText.attribute(window, kAXTitleAttribute) as? String == target.windowTitle else { return false }
        if let owner = AXText.element(element, kAXWindowAttribute), !CFEqual(owner, window) { return false }
        var focused: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused)
        if let live = focusedElement(in: app, application: application, appFocus: (status, focused)) {
            guard CFEqual(live, element) else { return false }
        } else if !(panelIsKey && (status == .noValue || (status == .success && focused == nil))) {
            return false
        }
        guard webArea(of: element) == target.page, target.page.flatMap(pageURL) == target.pageURL,
              !AXText.isPrivateForWriting(element), !AXText.isComposing(element), isWritable(element),
              instructionField(in: element).map(target.field.matches) == true else { return false }
        return true
    }

    static func focusedElement(in app: NSRunningApplication, application: AXUIElement,
                               appFocus: (AXError, CFTypeRef?)? = nil, fallbackTimeout: Float? = 0.2) -> AXUIElement? {
        var value: CFTypeRef?
        let status: AXError
        if let appFocus { (status, value) = appFocus }
        else { status = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) }
        if status == .success, let value {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        guard status == .noValue || status == .attributeUnsupported || status == .success,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        // Some Chromium hosts only publish the active field on the system-wide
        // accessibility object. Accept that element only when it still belongs
        // to the same frontmost application, then verify its window below.
        let system = AXUIElementCreateSystemWide()
        if let fallbackTimeout { AXUIElementSetMessagingTimeout(system, fallbackTimeout) }
        defer { if fallbackTimeout != nil { AXUIElementSetMessagingTimeout(system, 0) } }
        guard let candidate = AXText.element(system, kAXFocusedUIElementAttribute) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(candidate, &pid) == .success, pid == app.processIdentifier,
              let owner = AXText.element(candidate, kAXWindowAttribute),
              let window = AXText.element(application, kAXFocusedWindowAttribute), CFEqual(owner, window) else { return nil }
        return candidate
    }

    static func anchor(in app: NSRunningApplication, allowPointerLookup: Bool = true) -> TextSelectionAnchor? {
        guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(), !app.isTerminated, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != NotesBridge.notesBundleID else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.2)
        guard let window = AXText.element(axApp, kAXFocusedWindowAttribute) else { return nil }
        let focused = focusedElement(in: app, application: axApp)
        if let focused, AXText.isPrivateForWriting(focused) { return nil }

        func find(from start: AXUIElement, focusedPath: Bool) -> TextSelectionAnchor? {
            var ancestor: AXUIElement? = start
            for _ in 0..<16 {
                guard let node = ancestor else { break }
                let role = AXText.attribute(node, kAXRoleAttribute) as? String
                if role == kAXWindowRole || role == kAXApplicationRole || AXText.isPrivateForWriting(node) { break }
                if let extent = selection(in: node) {
                    if let owner = AXText.element(node, kAXWindowAttribute), !CFEqual(owner, window) { return nil }
                    let editable = focusedPath && isEditableField(node, role: role)
                    let host = InputFieldHost(application: app, window: window, editable: editable)
                    return TextSelectionAnchor(element: node, extent: extent, source: .input(host))
                }
                if isField(role) || role == "AXWebArea" { break }
                ancestor = AXText.element(node, kAXParentAttribute)
            }
            return nil
        }
        if let focused {
            if let anchor = find(from: focused, focusedPath: true) { return anchor }
            if isField(AXText.attribute(focused, kAXRoleAttribute) as? String) { return nil }
        }
        // Read-only documents can keep keyboard focus on the window while text is dragged.
        guard allowPointerLookup, let point = CGEvent(source: nil)?.location else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(axApp, Float(point.x), Float(point.y), &hit) == .success, let hit,
              let hitWindow = AXText.element(hit, kAXWindowAttribute), CFEqual(hitWindow, window) else { return nil }
        return find(from: hit, focusedPath: false)
    }

    private static func currentAnchor(_ original: TextSelectionAnchor) -> TextSelectionAnchor? {
        guard case .input(let host) = original.source,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == host.application.processIdentifier || front.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              let current = anchor(in: host.application), case .input(let currentHost) = current.source,
              CFEqual(host.window, currentHost.window), CFEqual(original.element, current.element),
              current.extent.identity == original.extent.identity else { return nil }
        // A pointer hit can discover the selection before the editor gains focus.
        // Capture derives permission from the live field; a read-only observation
        // must not permanently downgrade the same window, element and range.
        return current
    }

    static func isFocused(_ original: TextSelectionAnchor) -> Bool { currentAnchor(original) != nil }

    // Keep only the selected text while the passive button is visible. A renderer
    // can clear AXSelectedText on mouse-up or as the pointer leaves the web view.
    static func launcherExcerpt(_ anchor: TextSelectionAnchor) -> InputFieldSelection? {
        guard case .input(let host) = anchor.source,
              let text = anchor.extent.text(in: anchor.element), !text.isEmpty,
              selection(in: anchor.element)?.identity == anchor.extent.identity else { return nil }
        return InputFieldSelection(host: host, anchor: anchor, text: text, fieldValue: nil,
                                   document: document(of: host.window),
                                   windowTitle: AXText.attribute(host.window, kAXTitleAttribute) as? String)
    }

    static func isInSourceContext(_ excerpt: InputFieldSelection, front: NSRunningApplication?) -> Bool {
        let host = excerpt.host
        guard AXIsProcessTrusted(), front?.processIdentifier == host.application.processIdentifier,
              !host.application.isTerminated else { return false }
        let app = AXUIElementCreateApplication(host.application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let window = AXText.element(app, kAXFocusedWindowAttribute), CFEqual(window, host.window),
              excerpt.document == document(of: window),
              excerpt.windowTitle == AXText.attribute(window, kAXTitleAttribute) as? String else { return false }
        return AXText.element(app, kAXFocusedUIElementAttribute).map(AXText.isProtected) != true
    }

    static func openSelection(_ anchor: TextSelectionAnchor, excerpt: InputFieldSelection?) -> InputFieldSelection? {
        if let live = capture(anchor) {
            guard let excerpt else { return live }
            guard live.text.utf16.elementsEqual(excerpt.text.utf16),
                  live.document == excerpt.document, live.windowTitle == excerpt.windowTitle else { return nil }
            return live
        }
        guard let excerpt, isInSourceContext(excerpt, front: NSWorkspace.shared.frontmostApplication) else { return nil }
        if let other = self.anchor(in: excerpt.host.application),
           other.extent.text(in: other.element)?.utf16.elementsEqual(excerpt.text.utf16) != true { return nil }
        return excerpt
    }

    static func capture(_ anchor: TextSelectionAnchor) -> InputFieldSelection? {
        guard let current = currentAnchor(anchor), case .input(let host) = current.source,
              let text = current.extent.text(in: current.element), !text.isEmpty else { return nil }
        var fieldValue: String?
        if host.editable, case .characters(let range) = current.extent,
           let value = AXText.attribute(current.element, kAXValueAttribute) as? String {
            let full = value as NSString
            if range.location <= full.length, range.length <= full.length - range.location,
               full.substring(with: NSRange(location: range.location, length: range.length)).utf16.elementsEqual(text.utf16) {
                fieldValue = value
            }
        }
        let snapshot = InputFieldSelection(host: host, anchor: current, text: text, fieldValue: fieldValue,
                                           document: document(of: host.window),
                                           windowTitle: AXText.attribute(host.window, kAXTitleAttribute) as? String)
        return isFocused(current) ? snapshot : nil
    }

    private static func document(of window: AXUIElement) -> String? {
        let document = AXText.attribute(window, kAXDocumentAttribute)
        return (document as? URL)?.absoluteString ?? document as? String
    }

    private static func pageURL(_ element: AXUIElement) -> String? {
        let url = AXText.attribute(element, kAXURLAttribute)
        return (url as? URL)?.absoluteString ?? url as? String
    }

    private static func webArea(of element: AXUIElement) -> AXUIElement? {
        var ancestor: AXUIElement? = element
        for _ in 0..<32 {
            guard let current = ancestor else { break }
            let role = AXText.attribute(current, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return current }
            if role == kAXWindowRole { break }
            ancestor = AXText.element(current, kAXParentAttribute)
        }
        return nil
    }

    static func isCurrent(_ original: InputFieldSelection) -> Bool {
        guard let current = capture(original.anchor) else { return false }
        if let value = original.fieldValue {
            guard let other = current.fieldValue, value.utf16.elementsEqual(other.utf16) else { return false }
        } else if current.fieldValue != nil { return false }
        return original.document == current.document && original.windowTitle == current.windowTitle
            && original.text.utf16.elementsEqual(current.text.utf16)
    }

    static func readOnlySelectionSurvivesMemoryReview(_ original: InputFieldSelection) -> Bool {
        guard !original.host.editable, !IsSecureEventInputEnabled(),
              isInSourceContext(original, front: NSWorkspace.shared.frontmostApplication),
              !AXText.isProtected(original.anchor.element) else { return false }
        // A browser can stop exposing the selection after a panel takes the
        // keyboard. Preserve the captured excerpt if the same source is still
        // active. An observable change of editor or selection invalidates it.
        guard let live = anchor(in: original.host.application) else { return true }
        return CFEqual(live.element, original.anchor.element) && live.extent.identity == original.anchor.extent.identity &&
            live.extent.text(in: live.element)?.utf16.elementsEqual(original.text.utf16) == true
    }

    // Electron can leave its focused element empty while a nonactivating tool panel
    // owns the keyboard. The original editor still exposes its exact live selection.
    static func selectionSurvivesFocusHandoff(_ original: InputFieldSelection) -> Bool {
        let host = original.host
        let element = original.anchor.element
        guard host.editable, let value = original.fieldValue, !host.application.isTerminated,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == host.application.processIdentifier || front.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(host.application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var focused: CFTypeRef?
        let focusStatus = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        guard focusStatus == .noValue || (focusStatus == .success && focused == nil),
              let window = AXText.element(app, kAXFocusedWindowAttribute), CFEqual(window, host.window),
              let owner = AXText.element(element, kAXWindowAttribute), CFEqual(owner, window),
              original.document == document(of: window),
              original.windowTitle == AXText.attribute(window, kAXTitleAttribute) as? String,
              !AXText.isProtected(element), !AXText.isComposing(element), isWritable(element),
              let live = selection(in: element), live.identity == original.anchor.extent.identity,
              let text = live.text(in: element), text.utf16.elementsEqual(original.text.utf16),
              let full = AXText.attribute(element, kAXValueAttribute) as? String else { return false }
        return full.utf16.elementsEqual(value.utf16)
    }

    /// Find the ordinary Copy/Paste menu in the bound application, independently of its language.
    private static func pasteItem(in app: NSRunningApplication, retainingStyle: Bool = false) -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        guard let bar = AXText.element(application, kAXMenuBarAttribute),
              let headings = AXText.attribute(bar, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        func hasShortcut(_ item: AXUIElement, _ key: String) -> Bool {
            guard let character = AXText.attribute(item, kAXMenuItemCmdCharAttribute) as? String,
                  character.lowercased() == key else { return false }
            return (AXText.attribute(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue == 0
        }
        for heading in headings {
            guard let menus = AXText.attribute(heading, kAXChildrenAttribute) as? [AXUIElement], let menu = menus.first,
                  let items = AXText.attribute(menu, kAXChildrenAttribute) as? [AXUIElement],
                  items.contains(where: { hasShortcut($0, "c") }) else { continue }
            if retainingStyle {
                let titles = ["Paste and Retain Style", "粘贴并保留样式", "粘贴并保留格式", "貼上並保留樣式"]
                if let paste = items.first(where: { item in
                    (AXText.attribute(item, kAXTitleAttribute) as? String).map(titles.contains) == true
                }) { return paste }
            } else if let paste = items.first(where: { hasShortcut($0, "v") }) { return paste }
        }
        return nil
    }

    private static var pasteInProgress = false

    static func canPaste(in app: NSRunningApplication, retainingStyle: Bool = false) -> Bool {
        !pasteInProgress && pasteItem(in: app, retainingStyle: retainingStyle) != nil
    }

    static func hasVerifiedTextEditBridge(in app: NSRunningApplication) -> Bool {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return app.bundleIdentifier == "com.apple.TextEdit" && os.majorVersion == 26 && os.minorVersion == 5 && os.patchVersion == 2
    }

    private static func canWriteTextEditSelection(in app: NSRunningApplication, field: AXUIElement) -> Bool {
        hasVerifiedTextEditBridge(in: app) && AXText.isSettable(field, kAXSelectedTextAttribute)
    }

    static func canWriteAtSelection(in app: NSRunningApplication, field: AXUIElement) -> Bool {
        canWriteTextEditSelection(in: app, field: field) || canPaste(in: app)
    }

    enum PasteDispatch { case accepted, rejected, uncertain }

    static func pasteText(_ text: String, html: String? = nil, into app: NSRunningApplication,
                          isReady: () -> Bool, willDispatch: () -> Void = {},
                          verify: () async -> String?) async -> String? {
        guard hasHostBoundWriteTransaction else { return L10n.text(ResultWriteAction.manualWrite) }
        guard !pasteInProgress, let item = pasteItem(in: app, retainingStyle: html != nil) else {
            return L10n.text("Paste is unavailable in this app.")
        }
        return await pasteText(text, html: html, on: .general, isReady: isReady, willDispatch: willDispatch,
                               canDispatch: { AXText.attribute(item, kAXEnabledAttribute) as? Bool != false },
                               dispatch: {
            switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
            case .success: return .accepted
            case .cannotComplete: return .uncertain
            default: return .rejected
            }
        },
                               verify: verify)
    }

    static func pasteText(_ text: String, html: String? = nil, on board: NSPasteboard,
                          isReady: () -> Bool, willDispatch: () -> Void,
                          canDispatch: () -> Bool, dispatch: () -> PasteDispatch,
                          verify: () async -> String?) async -> String? {
        guard !pasteInProgress else { return L10n.text("Paste is unavailable in this app.") }
        let stale = L10n.text("The original app, text field, or selection changed.")
        guard isReady(), !IsSecureEventInputEnabled() else { return stale }
        pasteInProgress = true
        guard let restore = NotesBridge.shared.prepareVerifiedPasteboard(text: text, html: html, pasteboard: board) else {
            pasteInProgress = false
            return L10n.text("The clipboard changed or could not be preserved. Try again.")
        }
        defer {
            restore()
            pasteInProgress = false
        }
        let version = board.changeCount
        // Resolving the menu and preparing the clipboard can both block. Validate
        // the exact saved caret again before dispatching one native Paste command.
        guard canDispatch() else {
            return L10n.text("Paste is unavailable in this app.")
        }
        guard isReady(), !IsSecureEventInputEnabled(),
              board.changeCount == version, board.string(forType: .string)?.utf16.elementsEqual(text.utf16) == true,
              isReady(), board.changeCount == version else { return stale }
        willDispatch()
        switch dispatch() {
        case .accepted: return await verify()
        case .uncertain: return L10n.text("Couldn’t verify the final text. Check the original field.")
        case .rejected:
            return L10n.text("The original app didn’t accept the paste.")
        }
    }

    // WebKit can preserve a visible boundary space in contenteditable by making it a NBSP.
    nonisolated static func matchesWrite(_ actual: String, expected: String, inserted: NSRange, pasted: Bool) -> Bool {
        if actual.utf16.elementsEqual(expected.utf16) { return true }
        guard pasted, actual.utf16.count == expected.utf16.count else { return false }
        for (index, pair) in zip(actual.utf16, expected.utf16).enumerated() where pair.0 != pair.1 {
            guard (index == inserted.location - 1 || index == NSMaxRange(inserted)),
                  pair.0 == 0x00A0, pair.1 == 0x0020 else { return false }
        }
        return true
    }

    static func writeInstruction(_ text: String, action: ResultWriteAction, anchor: CFRange?, into target: InstructionCaret,
                                 isValid: () -> Bool) async -> InstructionWriteResult {
        guard ResultWriteAction.hasOutput(text) else { return .failed(L10n.text(ResultWriteAction.noOutput)) }
        guard hasHostBoundWriteTransaction else { return .manual }
        let stale = L10n.text("The original app, text field, or selection changed.")
        let app = target.host.application
        let field = target.field
        guard let span = action.writeRange(at: field.range, anchor: anchor, in: field.value),
              await InstructionInsertionTarget.restoreHost(app, isValid: isValid) else { return .failed(stale) }
        let selectedInsert = action == .insert && field.range.length > 0
        let edited = selectedInsert ? InstructionFieldSnapshot(value: field.value, range: span, editorIsEmpty: nil) : field
        for _ in 0..<16 {
            guard isValid(), !Task.isCancelled else { return .failed(L10n.text("Operation canceled.")) }
            let focus = instructionFocus(target, matching: edited)
            if focus == .ready { break }
            if selectedInsert {
                let original = instructionFocus(target)
                if original == .ready, isValid() { return .needsSelectionEnd }
                if original != .restoring && focus != .restoring { return .failed(stale) }
            } else if focus != .restoring { return .failed(stale) }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        guard isValid(), instructionFocus(target, matching: edited) == .ready else { return .failed(stale) }
        let role = AXText.attribute(target.element, kAXRoleAttribute) as? String
        if (role == kAXTextFieldRole || role == kAXComboBoxRole), text.rangeOfCharacter(from: .newlines) != nil {
            return .failed(L10n.text("This field accepts a single line. Copy the result to edit it first."))
        }
        let expected = edited.expectedValue(inserting: text)
        if !field.showsPlaceholder && expected.utf16.elementsEqual(field.value.utf16) { return .written }
        if canWriteTextEditSelection(in: app, field: target.element) {
            guard app.isActive, isValid(), !Task.isCancelled, instructionFocus(target, matching: edited) == .ready, isValid() else { return .failed(stale) }
            _ = AXUIElementSetAttributeValue(target.element, kAXSelectedTextAttribute as CFString, text as CFString)
            guard isValid(), instructionFocus(target, checkingText: false) == .ready,
                  let result = AXText.attribute(target.element, kAXValueAttribute) as? String,
                  edited.verifiesInsertion(result, expected: expected, pasted: false,
                                           editorIsEmpty: emptyProseMirrorState(in: target.element)),
                  let caret = AXText.range(of: target.element),
                  caret.length == 0, caret.location == span.location + text.utf16.count else {
                return .failed(L10n.text("Couldn’t verify the final text. Check the original field."))
            }
            return .written
        }
        return InstructionWriteResult(await writeVerified(text, into: app, at: span,
            isReady: { _ in
                isValid() && instructionFocus(target, matching: edited) == .ready && isValid()
            }, readBack: {
                guard isValid(), instructionFocus(target, checkingText: false) == .ready,
                      let value = AXText.attribute(target.element, kAXValueAttribute) as? String else { return .changed }
                if edited.verifiesInsertion(value, expected: expected, pasted: true,
                                             editorIsEmpty: emptyProseMirrorState(in: target.element)) {
                    if selectedInsert {
                        guard let caret = AXText.range(of: target.element), caret.length == 0,
                              caret.location == span.location + text.utf16.count else { return .changed }
                    }
                    return .verified
                }
                return value.utf16.elementsEqual(field.value.utf16) ? .pending : .changed
            }))
    }

    enum WriteReadback { case pending, changed, verified }

    static func writeVerified(_ text: String, html: String? = nil, into app: NSRunningApplication,
                              at target: CFRange,
                              isReady: (CFRange) -> Bool, willDispatch: () -> Void = {},
                              readBack: () -> WriteReadback) async -> String? {
        let stale = L10n.text("The original app, text field, or selection changed.")
        guard !Task.isCancelled, isReady(target) else { return stale }
        return await pasteText(text, html: html, into: app,
                               isReady: { !Task.isCancelled && isReady(target) }, willDispatch: willDispatch) {
            for attempt in 0..<20 {
                switch readBack() {
                case .verified: return nil
                case .changed: break
                case .pending where attempt < 19 && !Task.isCancelled:
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    continue
                case .pending: break
                }
                break
            }
            return L10n.text("Couldn’t verify the final text. Check the original field.")
        }
    }

}
