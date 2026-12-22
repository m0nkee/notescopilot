import AppKit
import Carbon

/// Native Messaging adapter for a Chrome field whose owner explicitly enabled
/// NotesCopilot Writing Tools. Never performs background proofreading or loads local proofreading models.
enum ChromeFieldNativeHost {
    private struct OwnershipMessage: Codable {
        let type: String
        let id: UUID
        var granted: Bool? = nil
        var reason: String? = nil
    }

    static func runIfRequested(_ args: [String] = CommandLine.arguments,
                               desktop: ChromeFieldDesktopSession.Harness? = nil,
                               stillRegistered: @escaping @Sendable () -> Bool = { true }) -> Int32? {
        guard args.dropFirst().first == "--chrome-field-host" else { return nil }
        let origin: String
        let callerOrigin: String
        if args.count == 4 {
            origin = args[2]
            callerOrigin = args[3]
        } else if args.count == 5, args[3] == "--installed-model" {
            // Backward-compatible wrapper invocation; no local proofreading model is read or loaded.
            origin = args[2]
            callerOrigin = args[4]
        } else {
            return 2
        }
        guard origin == callerOrigin,
              origin.range(of: #"\Achrome-extension://[a-p]{32}/\z"#, options: .regularExpression) != nil else {
            return 2
        }

        let channel = ChromeFieldChannel()
        guard let first = try? channel.receive() else { return 0 }
        let ownership = ChromeFieldOwnership.chromeLaunchingHost()
        if let message = try? JSONDecoder().decode(ChromeFieldDesktopMessage.self, from: first),
           message.type == "desktop-open" {
            guard message.workflow == .writing,
                  let ownership, let lease = message.lease, ownership.current(lease),
                  UUID(uuidString: message.id) != nil else { return 2 }
            let current: @Sendable () -> Bool = { ownership.current(lease) && stillRegistered() && permitted(ownership) }
            return MainActor.assumeIsolated {
                ChromeFieldDesktopSession.run(message, channel: channel, harness: desktop, ownsLease: current)
            }
        }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            try? await serve(channel: channel, first: first, ownership: ownership, stillRegistered: stillRegistered)
        }
        done.wait()
        return 0
    }

    private static func serve(channel: ChromeFieldChannel, first: Data,
                              ownership: ChromeFieldOwnership?,
                              stillRegistered: @escaping @Sendable () -> Bool) async throws {
        let lease = ownership.map(ChromeFieldBrowserLease.init)
        var packet: Data? = first
        while let body = packet {
            guard let message = try? JSONDecoder().decode(OwnershipMessage.self, from: body) else {
                // Reject legacy proofreading check packets cleanly without running checks.
                return
            }
            switch message.type {
            case "ownership-hold":
                let registered = stillRegistered()
                let enabled = SelectionScope.isEnabled(in: .standard)
                let paused = SelectionScope.isPaused(in: .standard)
                let allowedApp = ownership?.bundleID.map { SelectionScope.passesAppList($0, in: .standard) } == true
                let permitted = registered && enabled && !paused && allowedApp
                if !permitted { await lease?.end(message.id) }
                let granted = permitted ? await lease?.renew(message.id) == true : false
                let reason: String? = granted ? nil
                    : !registered ? "unregistered"
                    : !enabled ? "disabled"
                    : paused ? "paused"
                    : !allowedApp ? "privacy"
                    : "busy"
                try channel.send(OwnershipMessage(type: "ownership-held", id: message.id, granted: granted, reason: reason))
            case "ownership-yield", "ownership-revoke":
                await lease?.end(message.id, revoked: message.type == "ownership-revoke")
                try channel.send(OwnershipMessage(type: "ownership-ended", id: message.id))
            default:
                return
            }
            packet = try channel.receive()
        }
    }

    private static func permitted(_ owner: ChromeFieldOwnership) -> Bool {
        !IsSecureEventInputEnabled() && SelectionScope.isEnabled() && !SelectionScope.isPaused() &&
            owner.bundleID.map { SelectionScope.passesAppList($0) } == true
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
