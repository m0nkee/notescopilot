import AppKit
import Carbon

/// Native Messaging adapter for a field whose owner explicitly enabled the Chrome extension.
enum ChromeFieldNativeHost {
    private struct Request: Decodable {
        let id: String
        let text: String
        let live: Bool
    }

    private struct OwnershipMessage: Codable {
        let type: String
        let id: UUID
        var granted: Bool? = nil
        var reason: String? = nil
    }

    struct Edit: Encodable {
        let start: Int
        let end: Int
        let original: String
        let replacement: String
    }

    private struct Reply: Encodable {
        let id: String
        let edit: Edit?
        let status: String
    }

    private enum AnalysisOutcome {
        case checked(Edit?)
        case modelUnavailable
        case memoryPressure
        case denied

        var edit: Edit? {
            if case .checked(let edit) = self { return edit }
            return nil
        }

        var status: String {
            switch self {
            case .checked: return "checked"
            case .modelUnavailable: return "model_unavailable"
            case .memoryPressure: return "memory_pressure"
            case .denied: return "denied"
            }
        }
    }

    static func runIfRequested(_ args: [String] = CommandLine.arguments,
                               desktop: ChromeFieldDesktopSession.Harness? = nil,
                               residentSocket: URL? = nil,
                               authorization: ChromeFieldRegistration.Authorization? = nil,
                               stillRegistered: @escaping @Sendable () -> Bool = { true }) -> Int32? {
        guard args.dropFirst().first == "--chrome-field-host" else { return nil }
        ProofreadTrace.record("chrome-field-host", "launched")
        guard args.count == 5, args[2] == args[4],
              args[2].range(of: #"\Achrome-extension://[a-p]{32}/\z"#, options: .regularExpression) != nil,
              let store = try? ProofreadModelStore.standard() else {
            ProofreadTrace.record("chrome-field-host", "launch-refused")
            return 2
        }
        let directory: URL
        if args[3] == "--installed-model" {
            directory = store.installed
        } else {
            guard args[3].hasPrefix("/") else { return 2 }
            directory = URL(fileURLWithPath: args[3], isDirectory: true)
        }

        // Explicit pack injection bypasses delivery/download for the entire host lifetime.
        let engine = LocalProofreader(pack: directory, digest: store.index.modelManifestSHA256)
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler {
            let events = pressure.data
            let state: LocalProofreader.Pressure = events.contains(.critical) ? .critical : events.contains(.warning) ? .warning : .normal
            let sequence = Int(clamping: DispatchTime.now().uptimeNanoseconds)
            Task { await engine.setPressure(state, sequence: sequence) }
        }
        pressure.resume()
        defer { pressure.cancel() }
        let socket = residentSocket ?? (args[3] == "--installed-model" ? ChromeFieldResidentClient.socketURL(create: false) : nil)
        let channel = ChromeFieldChannel()
        guard let first = try? channel.receive() else { return 0 }
        let ownership = ChromeFieldOwnership.chromeLaunchingHost()
        if let message = try? JSONDecoder().decode(ChromeFieldDesktopMessage.self, from: first),
           message.type == "desktop-open" {
            guard let ownership, let lease = message.lease, ownership.current(lease),
                  let id = UUID(uuidString: message.id) else { return 2 }
            let current: @Sendable () -> Bool = { ownership.current(lease) && stillRegistered() && permitted(ownership) }
            let completion: SelectionAIRequest.Completion = { _, text in
                guard current() else { throw CancellationError() }
                if let socket, let authorization, text.contains(where: ProofreadTokenizer.isHan) {
                    let request = ChromeFieldResidentRequest(authorization: authorization, id: id, lease: lease,
                                                            text: text, live: false, desktop: true)
                    if let reply = try await residentCheck(request, at: socket) {
                        guard reply.status == .result, current() else { throw CancellationError() }
                        return applying(reply.edits ?? [], to: text)
                    }
                }
                let result = try await desktopResult(text, engine: engine, isCurrent: current)
                guard current() else { throw CancellationError() }
                return result
            }
            return MainActor.assumeIsolated {
                ChromeFieldDesktopSession.run(message, channel: channel, engine: engine, harness: desktop,
                                              completion: completion, ownsLease: current)
            }
        }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do { try await serve(engine, directory: directory, channel: channel, first: first, ownership: ownership,
                                 authorization: authorization, socket: socket, stillRegistered: stillRegistered) }
            catch { ProofreadTrace.record("chrome-field-host", "transport-closed") }
        }
        done.wait()
        return 0
    }

    private final class ModelDirectoryWatcher: @unchecked Sendable {
        private let directory: URL
        private let onInvalidate: @Sendable () -> Void
        private let lock = NSLock()
        private var source: DispatchSourceFileSystemObject?
        private var lastDirectoryStamp: ProofreadModelFile.Stamp?
        private var lastManifestStamp: ProofreadModelFile.Stamp?
        private var stopped = false

        init(directory: URL, onInvalidate: @escaping @Sendable () -> Void) {
            self.directory = directory.standardizedFileURL
            self.onInvalidate = onInvalidate
            lock.withLock {
                (lastDirectoryStamp, lastManifestStamp) = Self.sample(self.directory)
                armLocked()
            }
        }

        private static func sample(_ directory: URL) -> (ProofreadModelFile.Stamp?, ProofreadModelFile.Stamp?) {
            let dirStamp = try? ProofreadModelFile.directoryStamp(directory)
            let manifestStamp = (try? ProofreadModelFile.openRead("manifest.json", in: directory))
                .flatMap { try? ProofreadModelFile.Stamp($0) }
            return (dirStamp, manifestStamp)
        }

        private func armLocked() {
            guard !stopped else { return }
            source?.cancel()
            source = nil
            let fd = open(directory.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            let watcher = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke],
                queue: DispatchQueue.global(qos: .utility)
            )
            watcher.setEventHandler { [weak self, weak watcher] in
                guard let self, let watcher else { return }
                let flags = watcher.data
                let changed = self.handleEvent(rearm: !flags.intersection([.delete, .rename, .revoke]).isEmpty)
                if changed { self.onInvalidate() }
            }
            watcher.setCancelHandler { close(fd) }
            source = watcher
            watcher.resume()
        }

        private func handleEvent(rearm: Bool) -> Bool {
            lock.withLock {
                guard !stopped else { return false }
                let (dirStamp, manifestStamp) = Self.sample(directory)
                let changed = dirStamp != lastDirectoryStamp || manifestStamp != lastManifestStamp
                if changed {
                    lastDirectoryStamp = dirStamp
                    lastManifestStamp = manifestStamp
                }
                if rearm || source == nil { armLocked() }
                return changed
            }
        }

        func checkNow() {
            let changed = handleEvent(rearm: false)
            if changed { onInvalidate() }
        }

        func refresh() {
            lock.withLock {
                guard !stopped else { return }
                (lastDirectoryStamp, lastManifestStamp) = Self.sample(directory)
                if source == nil { armLocked() }
            }
        }

        func stop() {
            lock.withLock {
                stopped = true
                source?.cancel()
                source = nil
            }
        }
    }

    private static func serve(_ engine: LocalProofreader, directory: URL, channel: ChromeFieldChannel, first: Data,
                              ownership: ChromeFieldOwnership?, authorization: ChromeFieldRegistration.Authorization?,
                              socket: URL?, stillRegistered: @escaping @Sendable () -> Bool) async throws {
        let lease = ownership.map(ChromeFieldBrowserLease.init)
        let watcher = ModelDirectoryWatcher(directory: directory) {
            Task {
                await lease?.clearCachedAnalysis()
                if let active = await lease?.activeID() {
                    ProofreadTrace.record("chrome-field-host", "model-invalidated")
                    try? channel.send(OwnershipMessage(type: "model-invalidated", id: active))
                }
            }
        }
        var packet: Data? = first
        var analysis: Task<Void, Never>?
        defer {
            watcher.stop()
            analysis?.cancel()
        }
        while let body = packet {
            if let message = try? JSONDecoder().decode(OwnershipMessage.self, from: body) {
                switch message.type {
                case "ownership-hold":
                    let registered = stillRegistered()
                    let paused = SelectionScope.isPaused(in: .standard)
                    let allowedApp = ownership?.bundleID.map { SelectionScope.passesAppList($0, in: .standard) } == true
                    let permitted = registered && !paused && allowedApp
                    if !permitted {
                        analysis?.cancel()
                        analysis = nil
                        await lease?.end(message.id)
                    }
                    let granted = permitted ? await lease?.renew(message.id) == true : false
                    if !granted {
                        analysis?.cancel()
                        analysis = nil
                    }
                    let reason: String? = granted ? nil : !registered ? "unregistered" : paused ? "paused" : !allowedApp ? "privacy" : "busy"
                    try channel.send(OwnershipMessage(type: "ownership-held", id: message.id, granted: granted, reason: reason))
                    if granted { watcher.checkNow() }
                case "ownership-yield", "ownership-revoke":
                    analysis?.cancel()
                    analysis = nil
                    await lease?.end(message.id, revoked: message.type == "ownership-revoke")
                    try channel.send(OwnershipMessage(type: "ownership-ended", id: message.id))
                default: return
                }
                packet = try channel.receive()
                continue
            }
            guard body.count <= 8192, let request = try? JSONDecoder().decode(Request.self, from: body),
                  request.id.count == 36, let requestID = UUID(uuidString: request.id) else {
                ProofreadTrace.record("chrome-field-host", "request-refused")
                return
            }
            analysis?.cancel()
            let capturedLease = await lease?.activeID()
            analysis = Task {
                ProofreadTrace.record("chrome-field-host", "request")
                let outcome: AnalysisOutcome
                if let ownership, let lease, let capturedLease {
                    let current: @Sendable () -> Bool = {
                        ownership.current(capturedLease) && stillRegistered() && permitted(ownership)
                    }
                    outcome = await analyze(request, id: requestID, with: engine, lease: lease, leaseID: capturedLease,
                                            socket: socket, authorization: authorization, watcher: watcher, isCurrent: current)
                } else { outcome = .denied }
                #if NC_APP_TEST
                await pauseFixtureReply()
                #endif
                guard !Task.isCancelled else { return }
                let active = await lease?.activeID()
                let current = capturedLease != nil && capturedLease == active && stillRegistered()
                    && ownership.map(permitted) == true
                let reply = current ? Reply(id: request.id, edit: outcome.edit, status: outcome.status)
                                    : Reply(id: request.id, edit: nil, status: "denied")
                try? channel.send(reply)
                ProofreadTrace.record("chrome-field-host", "reply edit=\(current && outcome.edit != nil) status=\(reply.status)")
            }
            packet = try channel.receive()
        }
    }

    private static func permitted(_ owner: ChromeFieldOwnership) -> Bool {
        !IsSecureEventInputEnabled() && !SelectionScope.isPaused() &&
            owner.bundleID.map { SelectionScope.passesAppList($0) } == true
    }

    #if NC_APP_TEST
    /// The harness can withhold an already computed reply while heartbeats keep flowing.
    private static func pauseFixtureReply() async {
        guard let path = ProcessInfo.processInfo.environment["NC_CHROME_FIELD_FIXTURE"] else { return }
        let root = URL(fileURLWithPath: path)
        let control = root.appendingPathComponent("withhold-native-reply")
        guard let value = try? String(contentsOf: control, encoding: .utf8),
              let duration = Int(value), (1...20000).contains(duration) else { return }
        try? FileManager.default.removeItem(at: control)
        ProofreadTrace.record("chrome-fixture", "reply-withheld duration=\(duration)")
        try? await Task.sleep(for: .milliseconds(duration))
    }
    #endif

    static func edits(_ text: String, usage: LocalProofreader.Usage, engine: LocalProofreader,
                      isCurrent: @Sendable () -> Bool = { true }) async throws -> [ProofreadEdit] {
        guard text.contains(where: ProofreadTokenizer.isHan) else { return [] }
        let candidates = try await engine.candidates(text, usage: usage, isCurrent: isCurrent)
        return filter(candidates, text: text)
    }

    static func filter(_ candidates: [ProofreadEdit], text: String) -> [ProofreadEdit] {
        return ProofreadProtection.filter(
            candidates.filter { $0.confidence >= ProofreadFeedbackStore.initialThreshold }, text: text, words: []
        )
    }

    static func desktopResult(_ text: String, engine: LocalProofreader, isCurrent: @Sendable () -> Bool = { true }) async throws -> String {
        guard text.contains(where: ProofreadTokenizer.isHan) else { return text }
        let feedback = ChromeFieldFeedbackRevision()
        let before = await engine.currentChromeRevision()
        let result = try await edits(text, usage: .explicit, engine: engine, isCurrent: isCurrent)
        guard let after = await engine.currentChromeRevision(),
              before == nil || before?.pack == after.pack,
              feedback == ChromeFieldFeedbackRevision() else { throw CancellationError() }
        return applying(result, to: text)
    }

    private static func applying(_ edits: [ProofreadEdit], to text: String) -> String {
        let draft = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            guard let original = Range(edit.range, in: text), text[original].utf16.elementsEqual(edit.old.utf16) else { continue }
            draft.replaceCharacters(in: edit.range, with: edit.new)
        }
        return draft as String
    }

    private static func residentCheck(_ request: ChromeFieldResidentRequest, at url: URL) async throws -> ChromeFieldResidentReply? {
        let reply = await ChromeFieldResidentClient.check(request, at: url)
        try Task.checkCancellation()
        switch reply?.status {
        case .result, .unchanged: return reply
        case .unavailable, nil: return nil
        case .modelUnavailable: throw ProofreadFailure.unavailable
        case .memoryPressure: throw ProofreadFailure.memoryPressure
        case .denied: throw CancellationError()
        }
    }

    private static func analyze(_ request: Request, id: UUID, with engine: LocalProofreader,
                                lease: ChromeFieldBrowserLease, leaseID: UUID, socket: URL?,
                                authorization: ChromeFieldRegistration.Authorization?,
                                watcher: ModelDirectoryWatcher,
                                isCurrent: @Sendable () -> Bool) async -> AnalysisOutcome {
        let text = request.text
        guard isCurrent() else { return .denied }
        guard (1...640).contains(text.utf16.count), !text.utf16.contains(0),
              !text.contains(where: \.isNewline), text.contains(where: ProofreadTokenizer.isHan) else { return .checked(nil) }
        let feedback = ChromeFieldFeedbackRevision()
        let memo = await lease.cachedAnalysis(text: text, live: request.live, lease: leaseID)
        let cached = memo?.feedback == feedback ? memo : nil
        let result: ProofreadEdit?
        let revision: ChromeFieldBrowserLease.Analysis.Revision
        do {
            var residentReply: ChromeFieldResidentReply?
            if let socket, let authorization {
                var check = ChromeFieldResidentRequest(authorization: authorization, id: id, lease: leaseID,
                                                      text: text, live: request.live, desktop: false)
                if case .resident(let version) = cached?.revision { check.cached = version }
                residentReply = try await residentCheck(check, at: socket)
            }
            guard await lease.activeID() == leaseID, isCurrent() else { return .denied }
            if let reply = residentReply, let version = reply.revision {
                revision = .resident(version)
                if reply.status == .unchanged {
                    guard cached?.revision == revision else { return .denied }
                    ProofreadTrace.record("chrome-field-host", "analysis-cache-hit resident=true")
                    result = cached?.edit
                } else {
                    result = reply.edits?.first
                    watcher.refresh()
                }
            } else if residentReply != nil {
                return .denied
            } else if let version = await engine.currentChromeRevision(), cached?.revision == .local(version) {
                ProofreadTrace.record("chrome-field-host", "analysis-cache-hit")
                revision = .local(version)
                result = cached?.edit
            } else {
                result = try await edits(text, usage: request.live ? .live : .explicit, engine: engine, isCurrent: isCurrent).first
                guard let version = await engine.currentChromeRevision() else { return .modelUnavailable }
                revision = .local(version)
                watcher.refresh()
            }
        } catch ProofreadFailure.memoryPressure {
            return .memoryPressure
        } catch ProofreadFailure.unavailable, ProofreadFailure.mismatch, is ProofreadModelFailure {
            return .modelUnavailable
        } catch {
            return .denied
        }
        guard feedback == ChromeFieldFeedbackRevision(), !Task.isCancelled, isCurrent() else { return .denied }
        await lease.remember(.init(text: text, live: request.live, edit: result, revision: revision, feedback: feedback), lease: leaseID)
        guard let first = result, let range = Range(first.range, in: text),
              text[range].utf16.elementsEqual(first.old.utf16) else { return .checked(nil) }
        return .checked(Edit(start: first.range.location, end: NSMaxRange(first.range), original: first.old, replacement: first.new))
    }
}

/// One Chrome-launched process owns each stdio connection. The desktop path has
/// one reader and uses its main thread as the only writer.
final class ChromeFieldChannel: @unchecked Sendable {
    private let input = FileHandle.standardInput
    private let output = FileHandle.standardOutput
    private let outputLock = NSLock()

    func receive() throws -> Data? {
        guard let header = try read(4) else { return nil }
        let size = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard (1...32768).contains(size) else { return nil }
        return try read(size)
    }

    func send(_ message: some Encodable) throws {
        let body = try JSONEncoder().encode(message)
        var size = UInt32(body.count)
        var packet = Data(bytes: &size, count: MemoryLayout<UInt32>.size)
        packet.append(body)
        try outputLock.withLock { try output.write(contentsOf: packet) }
    }

    private func read(_ count: Int) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try input.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }
}
