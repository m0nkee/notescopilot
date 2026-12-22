import AppKit

@main
struct DesktopFixture {
    @MainActor
    static func main() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["NC_CHROME_FIELD_FIXTURE"], let lane = environment["NC_CHROME_FIELD_LANE"],
              lane == "writing" else { exit(2) }
        let root = URL(fileURLWithPath: path)
        guard let endpoint = environment["NC_CHROME_WRITING_TEST_ENDPOINT"],
              let url = URL(string: endpoint), url.scheme == "http", url.host == "127.0.0.1",
              let defaults = UserDefaults(suiteName: "local.notescopilot.writing-fixture." + UUID().uuidString) else { exit(2) }
        ProfileStore.defaults = defaults
        Config.defaults = defaults
        guard ProfileStore.save([ModelProfile(name: "Local test only", baseURL: endpoint,
                                              model: "deterministic-writing-fixture")]) else { exit(2) }

        func append(_ name: String, _ values: String) {
            let url = root.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data((values + "\n").utf8))
            }
        }

        let harness = ChromeFieldDesktopSession.Harness(
            canOpen: { true },
            ownsFocus: { !FileManager.default.fileExists(atPath: root.appendingPathComponent("lost-native-focus").path) },
            restore: {
                append("focus.log", "return requested")
                return !FileManager.default.fileExists(atPath: root.appendingPathComponent("no-browser-return").path)
            },
            completion: nil,
            inspectPanel: { model, id in
                driveWritingPanel(model, id: id, root: root, append: append)
            }
        )
        exit(ChromeFieldNativeHost.runIfRequested(desktop: harness) ?? 2)
    }

    @MainActor
    private static func driveWritingPanel(_ model: SelectionAIPanel, id: String, root: URL,
                                          append: @escaping (String, String) -> Void) {
        let dataFile = root.appendingPathComponent(id + ".writing")
        weak var mounted: SelectionKeyPanel?
        model.presentOffscreen = { [weak model] window in
            mounted = window
            guard let model else { return }
            let event: [String: Any] = [
                "id": id, "pid": getpid(), "visible": window.isVisible, "window": window.windowNumber,
                "phase": String(describing: model.phase), "followUp": model.isComposingFollowUp,
                "original": model.original, "result": model.result, "canInsert": model.canInsert,
                "canReplace": model.canWrite, "canAppend": model.canAppendInChrome,
                "standalone": model.isStandaloneSession, "status": model.status,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: event) {
                append("writing-panels.jsonl", String(decoding: data, as: UTF8.self))
            }
        }
        Task { @MainActor [weak model] in
            for _ in 0..<2200 {
                guard let model else { return }
                if let values = try? Data(contentsOf: dataFile),
                   let command = try? JSONDecoder().decode([String: String].self, from: values), let window = mounted {
                    try? FileManager.default.removeItem(at: dataFile)
                    let handled: Bool
                    if let key = command["key"] {
                        handled = window.performToolKey?(key) == true
                    } else if let draft = command["edit"] {
                        handled = model.selectReviewMode(.edit)
                        if handled { model.updateResult(draft); _ = model.selectReviewMode(.preview) }
                    } else if let instruction = command["instruction"] {
                        window.contentView?.layoutSubtreeIfNeeded()
                        if let field = window.instructionField, let target = field.target, let action = field.action {
                            field.stringValue = instruction
                            handled = NSApp.sendAction(action, to: target, from: field)
                        } else {
                            handled = false
                        }
                    } else if command["cancel"] == "true" {
                        model.dismiss()
                        handled = true
                    } else {
                        handled = false
                    }
                    append("writing-actions.log", "\(id) \(command["sequence"] ?? "") \(handled)")
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }
}
