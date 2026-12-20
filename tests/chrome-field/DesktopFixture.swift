import AppKit

@main
struct DesktopFixture {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--resident-chrome-fixture" {
            runResidentFixture()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--ownership-desktop" {
            runOwnershipDesktop()
            return
        }
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["NC_CHROME_FIELD_FIXTURE"], let lane = environment["NC_CHROME_FIELD_LANE"] else { exit(2) }
        let root = URL(fileURLWithPath: path)
        let writing = lane == "writing" || lane == "timeout"
        if writing {
            guard let endpoint = environment["NC_CHROME_WRITING_TEST_ENDPOINT"],
                  let url = URL(string: endpoint), url.scheme == "http", url.host == "127.0.0.1",
                  let defaults = UserDefaults(suiteName: "local.notescopilot.writing-fixture." + UUID().uuidString) else { exit(2) }
            ProfileStore.defaults = defaults
            Config.defaults = defaults
            guard ProfileStore.save([ModelProfile(name: "Local test only", baseURL: endpoint,
                                                    model: "deterministic-writing-fixture")]) else { exit(2) }
        }
        if lane == "timeout" {
            Task.detached {
                let path = root.appendingPathComponent("paused").path
                while true {
                    let paused = FileManager.default.fileExists(atPath: path)
                    UserDefaults.standard.register(defaults: [SelectionScope.pausedKey: paused])
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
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
                if writing {
                    driveWritingPanel(model, id: id, root: root, append: append)
                    return
                }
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
        let address = environment["NC_CHROME_TEST_RESIDENT_SOCKET"].map { URL(fileURLWithPath: $0) }
        let authorization = CommandLine.arguments.dropFirst(2).first.flatMap { residentAuthorization($0, at: root) }
        exit(ChromeFieldNativeHost.runIfRequested(desktop: harness, residentSocket: address, authorization: authorization) ?? 2)
    }

    private static func residentAuthorization(_ origin: String, at root: URL) -> ChromeFieldRegistration.Authorization? {
        var info = stat()
        guard lstat(root.appendingPathComponent("native-host").path, &info) == 0 else { return nil }
        return .init(origin: origin, registration: .init(info))
    }

    @MainActor
    private static func runResidentFixture() {
        let arguments = CommandLine.arguments
        let cold = arguments.contains("--cold")
        let positional = arguments.filter { $0 != "--cold" }
        guard positional.count == 6, let store = try? ProofreadModelStore.standard() else { exit(2) }
        let url = URL(fileURLWithPath: positional[2])
        let model = URL(fileURLWithPath: positional[3], isDirectory: true)
        let ready = URL(fileURLWithPath: positional[4])
        let origin = positional[5]
        let engine = LocalProofreader(pack: model, digest: store.index.modelManifestSHA256)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            if !cold {
                do { try await engine.warm() } catch { exit(3) }
            }
            guard let service = ChromeFieldResidentService(url: url, engine: engine, directory: model,
                    digest: store.index.modelManifestSHA256, authorizes: {
                        $0.origin == origin && residentAuthorization(origin, at: ready.deletingLastPathComponent())?.registration == $0.registration
                    }, focus: { _, _, _ in true }) else { exit(4) }
            try? Data(String(getpid()).utf8).write(to: ready)
            withExtendedLifetime(service) {
                // Keep the fixture's main run loop available to the listener.
                residentFixture = service
            }
            let command = ready.deletingLastPathComponent().appendingPathComponent("resident-command")
            let done = ready.deletingLastPathComponent().appendingPathComponent("resident-command-done")
            while !Task.isCancelled {
                if let value = try? String(contentsOf: command, encoding: .utf8) {
                    try? FileManager.default.removeItem(at: command)
                    switch value {
                    case "sleep":
                        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
                    case "wake":
                        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
                    case "pressure": await service.fixturePressure(.critical)
                    case "warning": await service.fixturePressure(.warning)
                    case "normal": await service.fixturePressure(.normal)
                    case "rewarm":
                        do { try await engine.warm() } catch { exit(5) }
                    default: exit(6)
                    }
                    try? Data(value.utf8).write(to: done, options: .atomic)
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        app.run()
    }

    @MainActor private static var residentFixture: ChromeFieldResidentService?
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

    @MainActor
    private static func runOwnershipDesktop() {
        let args = CommandLine.arguments
        guard args.count >= 5, let pid = pid_t(args[2]) else { exit(2) }
        let root = URL(fileURLWithPath: args[3])
        let model = URL(fileURLWithPath: args[4])
        guard let store = try? ProofreadModelStore.standard(),
              let connection = ChromeFieldOwnership(pid: pid) else { exit(2) }
        let engine = LocalProofreader(pack: model, digest: store.index.modelManifestSHA256)
        let fallback = ChromeFieldFallback<String>(matches: ==)
        let input = root.appendingPathComponent("desktop-in")
        let output = root.appendingPathComponent("desktop-out")
        Task { @MainActor in
            var previous = ""
            var count = 0
            var draft = ""
            var lastFocus = ""
            var hadControl = false
            var finishedCheck = false
            for _ in 0..<3600 {
                let command = (try? String(contentsOf: input, encoding: .utf8)) ?? ""
                if command == "stop" { break }
                let parts = command.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    let focus = String(parts[0])
                    let text = String(parts[1])
                    let permission = parts[2] == "allow"
                    let allowed = permission && fallback.claim(pid: pid, focus: focus)
                    if !allowed { fallback.release() }
                    if lastFocus != focus || permission && !allowed && hadControl || command != previous {
                        draft = ""
                        finishedCheck = false
                    }
                    lastFocus = focus
                    previous = command
                    hadControl = allowed
                    if allowed, !finishedCheck, !text.isEmpty {
                        let result = try? await ChromeFieldNativeHost.desktopResult(text, engine: engine)
                        if fallback.mayContinue(pid: pid) {
                            draft = result ?? ""
                            count += 1
                            finishedCheck = true
                        } else {
                            fallback.release()
                            continue
                        }
                    }
                    let record = connection.record
                    let state: [String: Any] = ["pid": getpid(), "focus": focus, "allowed": allowed,
                      "draft": draft, "checks": count, "extension": connection.browserRequestsControl,
                      "revoked": record?.revoked == true]
                    if let data = try? JSONSerialization.data(withJSONObject: state) {
                        try? data.write(to: output, options: .atomic)
                    }
                }
                try? await Task.sleep(for: .milliseconds(65))
            }
            exit(0)
        }
        dispatchMain()
    }

}
