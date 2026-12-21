import AppKit
import Carbon
import Darwin
import Security

/// Adopt Safari's authenticated AF_UNIX framing for two processes of the very
/// same signed NotesCopilot build. There is no launch agent or TCP listener.
final class ChromeFieldResidentPeer: @unchecked Sendable {
    private let requirement: SecRequirement
    private let ownHash: Data

    init?() {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              let info = Self.signingInfo(code),
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              identifier.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil,
              team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil,
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              let requirement = Self.requirement(identifier, team: team) else { return nil }
        self.requirement = requirement
        ownHash = hash
    }

    private static func signingInfo(_ code: SecCode) -> [String: Any]? {
        var diskCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &diskCode) == errSecSuccess, let diskCode,
              SecCodeCopySigningInformation(diskCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess else { return nil }
        return information as? [String: Any]
    }

    private static func requirement(_ identifier: String, team: String) -> SecRequirement? {
        let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    func verifiedPID(_ fd: Int32) -> pid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var audit = audit_token_t()
        var auditSize = socklen_t(MemoryLayout.size(ofValue: audit))
        var pid: pid_t = 0
        var pidSize = socklen_t(MemoryLayout.size(ofValue: pid))
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &audit, &auditSize) == 0,
              auditSize == MemoryLayout.size(ofValue: audit),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0,
              pidSize == MemoryLayout.size(ofValue: pid), pid > 1 else { return nil }
        let attributes = [kSecGuestAttributeAudit as String: withUnsafeBytes(of: &audit) { Data($0) }]
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              Self.signingInfo(code)?[kSecCodeInfoUnique as String] as? Data == ownHash else { return nil }
        return pid
    }

    static func isStableChrome(_ pid: pid_t) -> Bool {
        let stableChromeTeam = "EQH" + "XZ8M8AV"
        guard let requirement = requirement("com.google.Chrome", team: stableChromeTeam) else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        return SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess &&
            code.map { SecCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
    }
}

private final class ChromeFieldResidentSocket: @unchecked Sendable {
    private static let frameLimit = 32 * 1024
    let fd: Int32
    private let cancellation = NSLock()
    private var interrupted = false
    init(_ fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
    }
    deinit { close(fd) }

    static func address(_ path: String, _ use: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { target in bytes.withUnsafeBytes { target.copyBytes(from: $0) } }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(2 + bytes.count)
        let length = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use($0, length) }
        }
    }

    func interrupt() {
        cancellation.withLock { interrupted = true }
        _ = shutdown(fd, SHUT_RDWR)
    }

    var isInterrupted: Bool { cancellation.withLock { interrupted } }

    func isOpen() -> Bool {
        var byte: UInt8 = 0
        let amount = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return amount < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    }

    private func read(_ count: Int) -> Data? {
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                let step = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                if step < 0 && errno == EINTR { continue }
                guard step > 0 else { return false }
                offset += step
            }
            return true
        }
        return complete ? data : nil
    }

    func receive<T: Decodable>(_ type: T.Type) -> T? {
        guard let header = read(4) else { return nil }
        let size = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard (1...Self.frameLimit).contains(size), let body = read(size) else { return nil }
        return try? JSONDecoder().decode(type, from: body)
    }

    @discardableResult
    func send(_ value: some Encodable) -> Bool {
        guard let body = try? JSONEncoder().encode(value), body.count <= Self.frameLimit else { return false }
        var size = UInt32(body.count).littleEndian
        var frame = Data(bytes: &size, count: 4)
        frame.append(body)
        return frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let step = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if step < 0 && errno == EINTR { continue }
                guard step > 0 else { return false }
                offset += step
            }
            return true
        }
    }
}

struct ChromeFieldResidentRequest: Codable, Sendable {
    let authorization: ChromeFieldRegistration.Authorization
    let id: UUID
    let lease: UUID
    let text: String
    let live: Bool
    let desktop: Bool
    var cached: ChromeFieldResidentRevision? = nil
}

struct ChromeFieldResidentReply: Codable, Sendable {
    enum Status: String, Codable { case result, unchanged, unavailable, modelUnavailable, memoryPressure, denied }
    let id: UUID
    let status: Status
    var edits: [ProofreadEdit]? = nil
    var revision: ChromeFieldResidentRevision? = nil
}

enum ChromeFieldResidentClient {
    static func socketURL(create: Bool) -> URL? {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 1 else { return nil }
        var location = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &location, length) == length else { return nil }
        let root = URL(fileURLWithPath: String(cString: location)).appendingPathComponent("nc-chrome", isDirectory: true)
        guard (try? ProofreadModelFile.directory(root, create: create, privateDirectory: true)) == true else { return nil }
        return root.appendingPathComponent("proofread.sock")
    }

    static func check(_ request: ChromeFieldResidentRequest, at url: URL) async -> ChromeFieldResidentReply? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .init(id: request.id, status: .denied) }
        let connection = ChromeFieldResidentSocket(fd)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let denied = ChromeFieldResidentReply(id: request.id, status: .denied)
                    guard !connection.isInterrupted else { continuation.resume(returning: denied); return }
                    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                    if ChromeFieldResidentSocket.address(url.path, { Darwin.connect(fd, $0, $1) }) != 0 {
                        // Only absence or a stale listener can use the original local engine.
                        continuation.resume(returning: errno == ENOENT || errno == ECONNREFUSED ? nil : denied)
                        return
                    }
                    _ = fcntl(fd, F_SETFL, 0)
                    var sendTimeout = timeval(tv_sec: 3, tv_usec: 0)
                    var recvTimeout = timeval(tv_sec: 11, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout.size(ofValue: sendTimeout)))
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout.size(ofValue: recvTimeout)))
                    // No request bytes have been sent. A different app build cannot
                    // receive the text, and the original per-host engine can still serve it.
                    guard let peer = ChromeFieldResidentPeer(), peer.verifiedPID(fd) != nil else {
                        continuation.resume(returning: nil); return
                    }
                    guard !connection.isInterrupted, connection.send(request), let reply = connection.receive(ChromeFieldResidentReply.self),
                          reply.id == request.id else { continuation.resume(returning: denied); return }
                    continuation.resume(returning: reply)
                }
            }
        } onCancel: { connection.interrupt() }
    }
}

@MainActor
final class ChromeFieldResidentService {
    private final class RuntimeFence: @unchecked Sendable {
        struct State: Equatable {
            var focusGeneration = UUID()
            var cacheGeneration = UUID()
            var awake = true
            var pressure = LocalProofreader.Pressure.normal
            var renewedAfter: TimeInterval = 0
        }

        private let lock = NSLock()
        private var value = State()
        private var pressureSequence = 0

        func snapshot() -> State { lock.withLock { value } }

        func setAwake(_ awake: Bool) {
            lock.withLock {
                let next = UUID()
                value.focusGeneration = next
                value.cacheGeneration = next
                value.awake = awake
                value.renewedAfter = ChromeFieldOwnership.continuousNow
            }
        }

        func setPressure(_ pressure: LocalProofreader.Pressure) -> Int {
            lock.withLock {
                pressureSequence += 1
                if value.pressure != pressure {
                    let next = UUID()
                    value.cacheGeneration = next
                    if pressure == .critical || value.pressure == .critical {
                        value.focusGeneration = next
                    }
                    value.pressure = pressure
                }
                return pressureSequence
            }
        }

        func invalidate() {
            lock.withLock {
                let next = UUID()
                value.focusGeneration = next
                value.cacheGeneration = next
            }
        }
    }

    private final class Listener: @unchecked Sendable {
        let socket: ChromeFieldResidentSocket
        let path: String
        let lock: Int32

        init?(url: URL) {
            let path = url.path
            let lock = open(path + ".lock", O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            guard lock >= 0 else { return nil }
            var info = stat()
            guard fstat(lock, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & 0o777 == 0o600, info.st_nlink == 1, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                close(lock); return nil
            }
            if lstat(path, &info) == 0 {
                guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else {
                    close(lock); return nil
                }
            } else if errno != ENOENT { close(lock); return nil }
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { close(lock); return nil }
            let connection = ChromeFieldResidentSocket(fd)
            guard ChromeFieldResidentSocket.address(path, { Darwin.bind(fd, $0, $1) }) == 0 else { close(lock); return nil }
            guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { unlink(path); close(lock); return nil }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            socket = connection
            self.path = path
            self.lock = lock
        }

        deinit { unlink(path); close(lock) }
    }

    private let source: DispatchSourceRead
    private let peer: ChromeFieldResidentPeer
    private let engine: LocalProofreader
    private let directory: URL
    private let digest: String
    private let authorizes: @Sendable (ChromeFieldRegistration.Authorization) -> Bool
    private let focus: (pid_t, pid_t, Bool) -> Bool
    private let slots = DispatchSemaphore(value: 8)
    private let fence = RuntimeFence()
    private let workspaceEvents = NSWorkspace.shared.notificationCenter
    private var observers: [NSObjectProtocol] = []
    private var lastFeedback: ChromeFieldFeedbackRevision?
    private var feedbackGeneration = UUID()
    private var pressureUpdate: Task<Void, Never>?
    private let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)

    static func startIfConfigured() -> ChromeFieldResidentService? {
        let registration = ChromeFieldRegistration()
        guard registration.hasConfiguredOrigin, let store = try? ProofreadModelStore.standard(),
              let url = ChromeFieldResidentClient.socketURL(create: true) else { return nil }
        return ChromeFieldResidentService(url: url, engine: .shared, directory: store.installed,
                                         digest: store.index.modelManifestSHA256, authorizes: { registration.authorizes($0) }) {
            browser, peer, desktop in
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            return front == browser || desktop && front == peer
        }
    }

    init?(url: URL, engine: LocalProofreader, directory: URL, digest: String,
          authorizes: @escaping @Sendable (ChromeFieldRegistration.Authorization) -> Bool,
          focus: @escaping (pid_t, pid_t, Bool) -> Bool) {
        guard let peer = ChromeFieldResidentPeer(), let listener = Listener(url: url) else { return nil }
        self.peer = peer
        self.engine = engine
        self.directory = directory
        self.digest = digest
        self.authorizes = authorizes
        self.focus = focus
        source = DispatchSource.makeReadSource(fileDescriptor: listener.socket.fd, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.accept(from: listener.socket.fd) }
        source.setCancelHandler { withExtendedLifetime(listener) {} }
        source.resume()
        observers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { event in
            workspaceEvents.addObserver(forName: event, object: nil, queue: .main) { [fence] _ in
                fence.setAwake(event == NSWorkspace.didWakeNotification)
            }
        }
        observers.append(workspaceEvents.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [fence] _ in fence.invalidate() })
        let memory = pressureSource
        memory.setEventHandler { [weak self] in
            self?.applyPressure(memory.data)
        }
        memory.resume()
    }

    @discardableResult
    private func applyPressure(_ pressure: DispatchSource.MemoryPressureEvent) -> Task<Void, Never> {
        let mode: LocalProofreader.Pressure = pressure.contains(.critical) ? .critical :
            pressure.contains(.warning) ? .warning : .normal
        let sequence = fence.setPressure(mode)
        let previous = pressureUpdate
        let task = Task { [engine] in
            await previous?.value
            if mode == .critical { await engine.unload(reason: "chrome-resident-pressure") }
            await engine.setPressure(mode, sequence: sequence)
        }
        pressureUpdate = task
        return task
    }

    #if NC_APP_TEST
    func fixturePressure(_ pressure: DispatchSource.MemoryPressureEvent) async {
        await applyPressure(pressure).value
    }
    #endif

    func stop() {
        for observer in observers { workspaceEvents.removeObserver(observer) }
        observers.removeAll()
        fence.setAwake(false)
        pressureSource.cancel()
        source.cancel()
    }

    deinit {
        for observer in observers { workspaceEvents.removeObserver(observer) }
        pressureSource.cancel()
        source.cancel()
    }

    private nonisolated func accept(from listener: Int32) {
        while true {
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else { return }
            let connection = ChromeFieldResidentSocket(fd)
            guard slots.wait(timeout: .now()) == .success else { continue }
            DispatchQueue.global(qos: .utility).async { self.receive(connection) }
        }
    }

    private nonisolated func receive(_ connection: ChromeFieldResidentSocket) {
        _ = fcntl(connection.fd, F_SETFL, 0)
        // Bound only the transport's initial frame, like the Safari bridge.
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(connection.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(connection.fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        guard let pid = peer.verifiedPID(connection.fd), let owner = ChromeFieldOwnership.directChromeParent(of: pid),
              ChromeFieldResidentPeer.isStableChrome(owner.pid),
              let request = connection.receive(ChromeFieldResidentRequest.self) else { slots.signal(); return }
        Task { @MainActor in
            defer { slots.signal() }
            let job = Task { await respond(request, from: pid, owner: owner, connection: connection) }
            let monitor = DispatchSource.makeReadSource(fileDescriptor: connection.fd, queue: .global(qos: .utility))
            monitor.setEventHandler { job.cancel() }
            monitor.setCancelHandler { withExtendedLifetime(connection) {} }
            monitor.resume()
            let reply = await job.value
            monitor.cancel()
            if !job.isCancelled { connection.send(reply) }
        }
    }

    private func respond(_ request: ChromeFieldResidentRequest, from pid: pid_t, owner: ChromeFieldOwnership,
                         connection: ChromeFieldResidentSocket) async -> ChromeFieldResidentReply {
        let denied = ChromeFieldResidentReply(id: request.id, status: .denied)
        let authorizes = self.authorizes
        let fence = self.fence
        let state = fence.snapshot()
        let authorized: @Sendable () -> Bool = {
            let current = fence.snapshot()
            return state.awake && current.awake && current.focusGeneration == state.focusGeneration && connection.isOpen() &&
                authorizes(request.authorization) && owner.current(request.lease, renewedAfter: current.renewedAfter) &&
                !IsSecureEventInputEnabled() && !SelectionScope.isPaused() && SelectionScope.passesAppList("com.google.Chrome")
        }
        guard authorized(), focus(owner.pid, pid, request.desktop), !IsSecureEventInputEnabled(),
              (1...640).contains(request.text.utf16.count), !request.text.utf16.contains(0),
              request.desktop || !request.text.contains(where: \.isNewline) else { return denied }
        guard fence.snapshot().pressure != .critical else { return .init(id: request.id, status: .memoryPressure) }
        let feedback = ChromeFieldFeedbackRevision()
        if feedback != lastFeedback {
            lastFeedback = feedback
            feedbackGeneration = UUID()
        }
        let generation = feedbackGeneration
        let cached = request.cached.flatMap {
            let current = fence.snapshot()
            return !request.desktop && $0.runtime == current.cacheGeneration && $0.feedback == generation ? $0.model : nil
        }
        do {
            let result = try await engine.residentChromeCandidates(request.text, usage: request.live ? .live : .explicit,
                directory: directory, digest: digest, cached: cached, isCurrent: authorized)
            let postState = fence.snapshot()
            guard authorized(), postState.pressure != .critical, focus(owner.pid, pid, request.desktop), !IsSecureEventInputEnabled(),
                  feedback == ChromeFieldFeedbackRevision(), generation == feedbackGeneration,
                  !Task.isCancelled else { return denied }
            guard let result else { return .init(id: request.id, status: .unavailable) }
            let revision = ChromeFieldResidentRevision(model: result.revision, runtime: postState.cacheGeneration, feedback: generation)
            guard let edits = result.edits else { return .init(id: request.id, status: .unchanged, revision: revision) }
            ProofreadTrace.record("chrome-resident-service", request.desktop ? "desktop-result" : "live-result")
            let filtered = ChromeFieldNativeHost.filter(edits, text: request.text)
            return .init(id: request.id, status: .result, edits: request.desktop ? filtered : Array(filtered.prefix(1)), revision: revision)
        } catch ProofreadFailure.memoryPressure {
            return .init(id: request.id, status: .memoryPressure)
        } catch ProofreadFailure.unavailable, ProofreadFailure.mismatch, is ProofreadModelFailure {
            return .init(id: request.id, status: .modelUnavailable)
        } catch { return denied }
    }
}
