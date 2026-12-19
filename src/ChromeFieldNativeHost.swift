import AppKit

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
    }

    static func runIfRequested(_ args: [String] = CommandLine.arguments,
                               desktop: ChromeFieldDesktopSession.Harness? = nil) -> Int32? {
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
        let channel = ChromeFieldChannel()
        guard let first = try? channel.receive() else { return 0 }
        let ownership = ChromeFieldOwnership.chromeLaunchingHost()
        if let message = try? JSONDecoder().decode(ChromeFieldDesktopMessage.self, from: first),
           message.type == "desktop-open" {
            guard let ownership, let lease = message.lease, ownership.current(lease) else { return 2 }
            return MainActor.assumeIsolated {
                ChromeFieldDesktopSession.run(message, channel: channel, engine: engine, harness: desktop) {
                    ownership.current(lease)
                }
            }
        }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do { try await serve(engine, channel: channel, first: first, ownership: ownership) }
            catch { ProofreadTrace.record("chrome-field-host", "transport-closed") }
        }
        done.wait()
        return 0
    }

    private static func serve(_ engine: LocalProofreader, channel: ChromeFieldChannel, first: Data,
                              ownership: ChromeFieldOwnership?) async throws {
        let lease = ownership.map(ChromeFieldBrowserLease.init)
        var packet: Data? = first
        var analysis: Task<Void, Never>?
        defer { analysis?.cancel() }
        while let body = packet {
            if let message = try? JSONDecoder().decode(OwnershipMessage.self, from: body) {
                switch message.type {
                case "ownership-hold":
                    let permitted = !SelectionScope.isPaused(in: .standard) &&
                        ownership?.bundleID.map { SelectionScope.passesAppList($0, in: .standard) } == true
                    if !permitted { await lease?.end(message.id) }
                    let granted = permitted ? await lease?.renew(message.id) == true : false
                    try channel.send(OwnershipMessage(type: "ownership-held", id: message.id, granted: granted))
                case "ownership-yield", "ownership-revoke":
                    await lease?.end(message.id, revoked: message.type == "ownership-revoke")
                    try channel.send(OwnershipMessage(type: "ownership-ended", id: message.id))
                default: return
                }
                packet = try channel.receive()
                continue
            }
            guard body.count <= 8192, let request = try? JSONDecoder().decode(Request.self, from: body),
                  request.id.count == 36, UUID(uuidString: request.id) != nil else {
                ProofreadTrace.record("chrome-field-host", "request-refused")
                return
            }
            analysis?.cancel()
            let capturedLease = await lease?.activeID()
            analysis = Task {
                ProofreadTrace.record("chrome-field-host", "request")
                let edit: Edit?
                if let lease, let capturedLease {
                    edit = await analyze(request, with: engine, lease: lease, id: capturedLease)
                } else { edit = nil }
                guard !Task.isCancelled else { return }
                let active = await lease?.activeID()
                let current = capturedLease != nil && capturedLease == active
                try? channel.send(Reply(id: request.id, edit: current ? edit : nil))
                ProofreadTrace.record("chrome-field-host", "reply edit=\(current && edit != nil)")
            }
            packet = try channel.receive()
        }
    }

    static func edits(_ text: String, usage: LocalProofreader.Usage, engine: LocalProofreader) async throws -> [ProofreadEdit] {
        guard text.contains(where: ProofreadTokenizer.isHan) else { return [] }
        let candidates = try await engine.candidates(text, usage: usage)
        return ProofreadProtection.filter(
            candidates.filter { $0.confidence >= ProofreadFeedbackStore.initialThreshold }, text: text, words: []
        )
    }

    static func desktopResult(_ text: String, engine: LocalProofreader) async throws -> String {
        let edits = try await edits(text, usage: .explicit, engine: engine)
        let draft = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            guard let original = Range(edit.range, in: text), text[original].utf16.elementsEqual(edit.old.utf16) else { continue }
            draft.replaceCharacters(in: edit.range, with: edit.new)
        }
        return draft as String
    }

    private static func analyze(_ request: Request, with engine: LocalProofreader,
                                lease: ChromeFieldBrowserLease, id: UUID) async -> Edit? {
        let text = request.text
        guard (1...640).contains(text.utf16.count), !text.utf16.contains(0),
              !text.contains(where: \.isNewline) else { return nil }
        let candidate: ProofreadEdit?
        if let cached = await lease.cachedAnalysis(text: text, live: request.live, lease: id) {
            ProofreadTrace.record("chrome-field-host", "analysis-cache-hit")
            candidate = cached.edit
        } else {
            do { candidate = try await edits(text, usage: request.live ? .live : .explicit, engine: engine).first }
            catch { return nil }
            await lease.remember(.init(text: text, live: request.live, edit: candidate), lease: id)
        }
        guard let first = candidate, let range = Range(first.range, in: text),
              text[range].utf16.elementsEqual(first.old.utf16) else { return nil }
        return Edit(start: first.range.location, end: NSMaxRange(first.range), original: first.old, replacement: first.new)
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
