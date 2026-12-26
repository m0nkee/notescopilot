import AppKit
import Carbon

@MainActor
enum WritingToolsInspection {
    static func report(for app: NSRunningApplication?, defaults: UserDefaults = .standard, inspectText: Bool = true) -> String {
        let scope = SelectionScope.current(in: defaults)
        let enabled = SelectionScope.isEnabled(in: defaults)
        let paused = SelectionScope.isPaused(in: defaults)
        let trusted = AXIsProcessTrusted()
        let listening = KeywordListener.shared.isRunning
        var lines = [
            L10n.format("App: %@", app?.localizedName ?? L10n.text("Unknown")),
            L10n.format("Writing tools: %@ · %@", L10n.text(enabled ? "On" : "Off"),
                        L10n.text(scope == .notes ? "Notes Only" : "All Apps")),
            L10n.text(paused ? "Global tools are paused." : "Global tools are not paused.")
        ]
        let isNotes = app?.bundleIdentifier == NotesBridge.notesBundleID
        let listAllows = app.map {
            SelectionScope.passesAppList($0.bundleIdentifier ?? $0.localizedName ?? String($0.processIdentifier), in: defaults)
        }
        if let listAllows {
            lines.append(L10n.format("%@: %@", L10n.text(SelectionScope.privacyMode(in: defaults) == .allowlist ? "Allowlist" : "Blocklist"),
                                     L10n.text(listAllows ? "Allowed" : "Excluded")))
        }
        lines.append(L10n.format("Accessibility: %@", L10n.text(trusted ? "Granted" : "Not granted")))
        lines.append(L10n.format("Keyboard listener: %@", L10n.text(listening ? "Listening" : "Inactive")))
        let input: String
        switch HostShortcutInputSource.current {
        case .layout: input = "Keyboard layout"
        case .chineseIME: input = "Apple Chinese input method · finish composition first"
        case .unsupported: input = "Double M unavailable for this input source"
        }
        lines.append(L10n.format("Input source: %@", L10n.text(input)))
        lines.append(L10n.text("Double M: press twice within 0.35 seconds. You can also click the selection button or use macOS Services."))
        if isNotes {
            lines.append(L10n.format("Notes Automation: %@", L10n.text(NotesBridge.shared.canIdentifyNoteWithoutPrompt ? "Granted" : "Unconfirmed")))
        }
        guard inspectText else { return lines.joined(separator: "\n") }
        let finding: String
        if let app, FrontmostTracker.isHost(app) {
            if !enabled || !SelectionScope.allowsResultWrite(in: app, defaults: defaults) {
                finding = L10n.text("Selection and editing are unknown. Check Selection Writing Tools in Settings › Commands & Expansion.")
            } else if !trusted {
                finding = L10n.text("Selection and editing are unknown. Grant Accessibility access, then check the app again.")
            } else {
                finding = capability(in: app)
            }
        } else {
            finding = L10n.text("Focus a text field or select some text in the app, then open this menu again.")
        }
        lines.append("")
        lines.append(finding)
        if enabled && trusted && !listening {
            lines.append(L10n.text("Until the keyboard listener is active, click the writing tools button beside a selection."))
        }
        return lines.joined(separator: "\n")
    }

    private static func capability(in app: NSRunningApplication) -> String {
        let unknown = L10n.text("Selection or editing is unknown. Focus the original field or select text, then check again.")
        guard !IsSecureEventInputEnabled() else { return L10n.text("Secure input is active. Try an ordinary text field.") }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == app.processIdentifier || !FrontmostTracker.isHost(front) else { return unknown }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        guard let window = AXText.element(application, kAXFocusedWindowAttribute) else { return unknown }
        if HostShortcutInputSource.current == .chineseIME,
           AXText.chineseCandidateWindowIsAbsent(in: application) == false {
            return L10n.text("Finish composing or choosing a candidate, then press M twice.")
        }
        let field = InputFieldBridge.focusedElement(in: app, application: application)
        if let field {
            if AXText.isProtected(field) { return L10n.text("Secure input is active. Try an ordinary text field.") }
            if AXText.isComposing(field) { return L10n.text("Finish composing or choosing a candidate, then press M twice.") }
            if let owner = AXText.element(field, kAXWindowAttribute), !CFEqual(owner, window) { return unknown }
        }
        let notes = NotesBridge.shared
        let isNotes = app.bundleIdentifier == NotesBridge.notesBundleID
        let anchor = isNotes ? notes.selectionAnchor() : InputFieldBridge.anchor(in: app, allowPointerLookup: false)
        if let anchor, let text = anchor.extent.text(in: anchor.element), !text.isEmpty {
            let status = L10n.format("Selected: %lld characters.", Int64(text.count))
            if InputFieldBridge.hasHostBoundWriteTransaction,
               let target = InstructionInsertionTarget.capture(in: app, matchingSelection: text),
               target.canReplace, CFEqual(target.fieldElement, anchor.element) {
                return status + " " + L10n.text("Press M twice to open tools. I inserts after the selection, R replaces it, and A also inserts.")
            }
            if AXText.attribute(anchor.element, "AXEditable") as? Bool == false
                || [kAXStaticTextRole, "AXWebArea"].contains(AXText.attribute(anchor.element, kAXRoleAttribute) as? String ?? "") {
                return status + " " + L10n.text("Read-only selection. Open Writing Tools, then copy the result with C.")
            }
            return status + " " + L10n.text("The selection is readable. Open the writing tools and press C to copy the result.")
        }
        guard let field, AXText.range(of: field)?.length == 0, InputFieldBridge.selection(in: field) == nil else { return unknown }
        if InputFieldBridge.hasHostBoundWriteTransaction,
           (!isNotes || notes.canIdentifyNoteWithoutPrompt), InstructionInsertionTarget.capture(in: app) != nil {
            return L10n.text("No selection. Editable cursor verified. Press M twice to draft, then I to insert here.")
        }
        return L10n.text("No selection. You can draft an instruction and copy the result.")
    }
}
