import AppKit

@main
struct DesktopFixture {
    @MainActor
    static func main() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["NC_CHROME_FIELD_FIXTURE"], let lane = environment["NC_CHROME_FIELD_LANE"] else { exit(2) }
        let root = URL(fileURLWithPath: path)
        let simulated: SelectionAIRequest.Completion? = lane == "simulated" ? { _, source in
            source.replacingOccurrences(of: "留成", with: "流程")
        } : nil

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
            completion: simulated,
            inspectPanel: { model, id in
                model.presentOffscreen = { [weak model] window in
                    guard let model, model.phase == .review else { return }
                    let event: [String: Any] = [
                        "id": id, "pid": ProcessInfo.processInfo.processIdentifier, "window": window.windowNumber,
                        "visible": window.isVisible, "canInsert": model.canInsert, "canReplace": model.canWrite,
                        "result": model.result, "original": model.original, "mode": lane, "status": model.status,
                    ]
                    guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
                    append("panels.jsonl", String(decoding: data, as: UTF8.self))
                    Task { @MainActor [weak window] in
                        let action = root.appendingPathComponent(id + ".action")
                        for _ in 0..<1800 {
                            if let key = try? String(contentsOf: action, encoding: .utf8), let window {
                                let handled = window.performToolKey?(key) == true
                                append("actions.log", "\(id) \(key) \(handled)")
                                let repeated = window.performToolKey?(key) == true
                                append("actions.log", "\(id) repeat \(repeated)")
                                return
                            }
                            try? await Task.sleep(for: .milliseconds(45))
                        }
                    }
                }
            }
        )
        exit(ChromeFieldNativeHost.runIfRequested(desktop: harness) ?? 2)
    }
}
