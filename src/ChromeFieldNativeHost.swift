import Foundation

/// Native Messaging adapter for a field whose owner explicitly enabled the Chrome extension.
enum ChromeFieldNativeHost {
    private struct Request: Decodable {
        let id: String
        let text: String
        let live: Bool
    }

    private struct Edit: Encodable {
        let start: Int
        let end: Int
        let original: String
        let replacement: String
    }

    private struct Reply: Encodable {
        let id: String
        let edit: Edit?
    }

    static func runIfRequested(_ args: [String] = CommandLine.arguments) -> Int32? {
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
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do { try await serve(engine) }
            catch { ProofreadTrace.record("chrome-field-host", "transport-closed") }
        }
        done.wait()
        return 0
    }

    private static func serve(_ engine: LocalProofreader) async throws {
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        while let header = try read(4, from: input) {
            let count = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
            guard (1...8192).contains(count), let body = try read(count, from: input),
                  let request = try? JSONDecoder().decode(Request.self, from: body),
                  request.id.count == 36, UUID(uuidString: request.id) != nil else {
                ProofreadTrace.record("chrome-field-host", "request-refused")
                return
            }
            ProofreadTrace.record("chrome-field-host", "request")
            let edit = await analyze(request, with: engine)
            let bodyOut = try JSONEncoder().encode(Reply(id: request.id, edit: edit))
            var size = UInt32(bodyOut.count)
            var packet = Data(bytes: &size, count: MemoryLayout<UInt32>.size)
            packet.append(bodyOut)
            try output.write(contentsOf: packet)
            ProofreadTrace.record("chrome-field-host", "reply edit=\(edit != nil)")
        }
    }

    private static func read(_ count: Int, from input: FileHandle) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try input.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }

    private static func analyze(_ request: Request, with engine: LocalProofreader) async -> Edit? {
        let text = request.text
        guard (1...640).contains(text.utf16.count), !text.utf16.contains(0),
              !text.contains(where: \.isNewline), text.contains(where: ProofreadTokenizer.isHan),
              let candidates = try? await engine.candidates(text, usage: request.live ? .live : .explicit) else { return nil }
        let ranked = ProofreadProtection.filter(
            candidates.filter { $0.confidence >= ProofreadFeedbackStore.initialThreshold }, text: text, words: []
        )
        guard let first = ranked.first, let range = Range(first.range, in: text),
              text[range].utf16.elementsEqual(first.old.utf16) else { return nil }
        return Edit(start: first.range.location, end: NSMaxRange(first.range), original: first.old, replacement: first.new)
    }
}
