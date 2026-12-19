import AppKit

/// Drives the existing offscreen AppKit window and leaves AIService intact.
@MainActor
final class SafariWritingFixture {
    private weak var panel: SelectionAIPanel?
    private weak var window: SelectionKeyPanel?
    private var session = ""
    private let defaults: UserDefaults
    private let requestLog: URL
    private let suite = "local.notescopilot.safari.writing-fixture." + UUID().uuidString

    init(endpoint: String, root: URL) throws {
        guard let url = URL(string: endpoint), url.scheme == "http", url.host == "127.0.0.1",
              let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.featureUnsupported) }
        self.defaults = defaults
        self.requestLog = root.appendingPathComponent("writing-requests.json")
        ProfileStore.defaults = defaults
        Config.defaults = defaults
        guard ProfileStore.save([ModelProfile(name: "Local writing fixture", baseURL: endpoint,
                                               model: "deterministic-safari-writing")]) else { throw CocoaError(.fileWriteUnknown) }
    }

    var harness: ChromeFieldDesktopSession.Harness {
        .init(canOpen: { true }, ownsFocus: { true }, restore: { true }, completion: nil,
              inspectPanel: { [weak self] panel, id in
            self?.panel = panel
            self?.session = id
            panel.presentOffscreen = { [weak self] window in self?.window = window }
        })
    }

    func inspect(_ command: [String: Any]) -> [String: Any] {
        let data = try? Data(contentsOf: requestLog)
        let requests = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        guard let panel, let window else { return ["phase": "closed", "requests": requests] }
        var handled = false
        if command["id"] as? String == session {
            if let key = command["key"] as? String {
                handled = window.performToolKey?(key) == true
            } else if let text = command["edit"] as? String {
                handled = panel.selectReviewMode(.edit)
                if handled {
                    panel.updateResult(text)
                    _ = panel.selectReviewMode(.preview)
                }
            } else if let instruction = command["instruction"] as? String {
                window.contentView?.layoutSubtreeIfNeeded()
                if let field = window.instructionField, let target = field.target, let action = field.action {
                    field.stringValue = instruction
                    handled = NSApp.sendAction(action, to: target, from: field)
                }
            }
        }
        return ["id": session, "phase": String(describing: panel.phase), "followUp": panel.isComposingFollowUp,
                "standalone": panel.isStandaloneSession, "original": panel.original, "result": panel.result,
                "hint": panel.insertHint, "safari": panel.isSafariFieldSession,
                "insert": panel.canInsert, "append": panel.canAppendInChrome, "replace": panel.canWrite,
                "window": window.windowNumber, "visible": window.isVisible, "handled": handled, "requests": requests]
    }

    func cleanup() {
        window?.close()
        defaults.removePersistentDomain(forName: suite)
    }
}
