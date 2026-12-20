import AppKit
import Carbon
import Darwin

/// The Safari app extension has no model or network permission. The containing
/// app verifies an active Safari lease and runs its already installed model.
@MainActor
final class SafariFieldBridge {
    private final class Listener: @unchecked Sendable {
        let socket: Int32
        let path: String
        let lock: Int32

        init?(url: URL) {
            path = url.path
            let lock = open(path + ".lock", O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            guard lock >= 0 else { return nil }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); return nil }
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else { close(lock); return nil }
                unlink(path)
            }
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { close(lock); return nil }
            SafariFieldWire.configure(fd)
            guard SafariFieldWire.bind(fd, to: url) else { close(fd); close(lock); return nil }
            guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
                close(fd); unlink(path); close(lock)
                return nil
            }
            self.lock = lock
            socket = fd
        }

        deinit { close(socket); unlink(path); close(lock) }
    }

    private struct Binding: Hashable {
        let id: UUID
        let document: UUID
        let profile: UUID?
    }

    private final class Analysis {
        let id: UUID
        let deadline = ContinuousClock.now + .seconds(75)
        var result: SafariFieldWire.Reply?
        var task: Task<Void, Never>?

        init(id: UUID) { self.id = id }
        deinit { task?.cancel() }
    }

    private final class Desktop {
        let binding: Binding
        let id: UUID
        var session: ChromeFieldDesktopSession?
        var outgoing: ChromeFieldDesktopMessage?
        var finished = false

        init(binding: Binding, id: UUID) {
            self.binding = binding
            self.id = id
        }
    }

    private let engine: LocalProofreader
    private let desktopHarness: ChromeFieldDesktopSession.Harness?
    private let frontPID: () -> pid_t?
    private let ownershipDirectory: URL?
    private let peer: SafariFieldPeer?
    private let acceptSource: DispatchSourceRead
    private var browserPID: pid_t?
    private var lease: ChromeFieldBrowserLease?
    private var browserOwnership: ChromeFieldOwnership?
    private var desktop: Desktop?
    private var binding: Binding?
    private var retired: [Binding: TimeInterval] = [:]
    private static let retiredTTL: TimeInterval = 120
    private static let retiredLimit = 256
    private var renewing = false
    private var stopped = false
    private let fieldOwnership = ProofreadSafariOwnership.shared
    private var analysis: Analysis?
    private let slots = DispatchSemaphore(value: 8)

    static func startIfConfigured() -> SafariFieldBridge? {
        guard let appID = Bundle.main.bundleIdentifier,
              let peer = SafariFieldPeer(expectedIdentifier: appID + ".Extension"),
              let socket = SafariFieldWire.appGroupSocket(), let store = try? ProofreadModelStore.standard() else { return nil }
        let engine = LocalProofreader(pack: store.installed, digest: store.index.modelManifestSHA256)
        return SafariFieldBridge(socket: socket, engine: engine, peer: peer) {
            guard !IsSecureEventInputEnabled(), !SelectionScope.isPaused(), SelectionScope.passesAppList("com.apple.Safari"),
                  let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.Safari" else { return nil }
            return app.processIdentifier
        }
    }

    init?(socket: URL, engine: LocalProofreader, ownershipDirectory: URL? = nil,
          desktopHarness: ChromeFieldDesktopSession.Harness? = nil, peer: SafariFieldPeer? = nil,
          frontPID: @escaping () -> pid_t?) {
        guard let listener = Listener(url: socket) else { return nil }
        self.engine = engine
        self.desktopHarness = desktopHarness
        self.frontPID = frontPID
        self.ownershipDirectory = ownershipDirectory
        self.peer = peer
        acceptSource = DispatchSource.makeReadSource(fileDescriptor: listener.socket, queue: .global(qos: .utility))
        _ = fcntl(listener.socket, F_SETFL, O_NONBLOCK)
        acceptSource.setEventHandler { [weak self] in self?.accept(listener.socket) }
        acceptSource.setCancelHandler { withExtendedLifetime(listener) {} }
        acceptSource.resume()
    }

    deinit { acceptSource.cancel() }

    func stop() {
        stopped = true
        acceptSource.cancel()
        cancelDesktop()
        analysis = nil
        if let binding {
            fieldOwnership.clear(lease: binding.id)
            if let lease { Task { await lease.end(binding.id) } }
        }
        binding = nil
    }

    nonisolated private func accept(_ socket: Int32) {
        while true {
            let fd = Darwin.accept(socket, nil, nil)
            if fd < 0 { return }
            _ = fcntl(fd, F_SETFL, 0)
            SafariFieldWire.configure(fd)
            guard slots.wait(timeout: .now()) == .success else { close(fd); continue }
            DispatchQueue.global(qos: .utility).async { self.read(fd) }
        }
    }

    nonisolated private func read(_ fd: Int32) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), peer?.accepts(fd) != false,
              let request = SafariFieldWire.receive(SafariFieldWire.Request.self, from: fd) else {
            close(fd); slots.signal()
            return
        }
        Task { @MainActor in
            defer { close(fd); slots.signal() }
            let reply = await respond(to: request)
            SafariFieldWire.send(reply, to: fd)
        }
    }

    private func cancelDesktop() {
        desktop?.session?.finish()
        desktop = nil
    }

    private func acceptsFocus(for target: Binding, pid: pid_t) -> Bool {
        !stopped && (frontPID() == pid || (desktop?.binding == target && desktop?.session?.canRenewWhileInApp == true))
    }

    private func retire(_ binding: Binding) {
        let now = ChromeFieldOwnership.now
        let expires = now + Self.retiredTTL
        retired = retired.filter { $0.value > now }
        retired[binding] = expires
        if retired.count > Self.retiredLimit {
            for key in retired.sorted(by: { $0.value < $1.value }).prefix(retired.count - Self.retiredLimit).map(\.key) {
                retired.removeValue(forKey: key)
            }
        }
    }

    private func isRetired(_ target: Binding) -> Bool {
        let now = ChromeFieldOwnership.now
        retired = retired.filter { $0.value > now }
        return retired[target] != nil
    }

    private func respond(to request: SafariFieldWire.Request) async -> SafariFieldWire.Reply {
        let target = Binding(id: request.lease ?? request.id, document: request.document, profile: request.profile)
        guard !stopped, request.kind == .desktop || request.command == nil,
              request.kind == .hold || request.field == nil else { return .init() }
        switch request.kind {
        case .hold:
            guard !renewing, !isRetired(target) else { return .init() }
            guard request.lease == nil, request.text == nil, request.live == nil,
                  let pid = frontPID() ?? browserPID, acceptsFocus(for: target, pid: pid) else { return .init() }
            renewing = true
            defer { renewing = false }
            if browserPID != pid {
                let previousLease = lease
                let previous = binding
                cancelDesktop()
                browserPID = pid
                binding = nil
                analysis = nil
                browserOwnership = ChromeFieldOwnership(pid: pid, directory: ownershipDirectory)
                lease = browserOwnership.map(ChromeFieldBrowserLease.init)
                if let previous {
                    retire(previous)
                    fieldOwnership.clear(lease: previous.id)
                    await previousLease?.end(previous.id)
                }
            }
            guard let lease, browserPID == pid, acceptsFocus(for: target, pid: pid) else { return .init() }
            if let binding, binding != target {
                guard await lease.activeID() == nil, self.binding == binding,
                      browserPID == pid, frontPID() == pid else { return .init() }
                retire(binding)
                self.binding = nil
                cancelDesktop()
                analysis = nil
                fieldOwnership.clear(lease: binding.id)
            } else if binding == target, await lease.activeID() == nil {
                // An expired lease must never re-acquire the browser lock on a
                // stale heartbeat; retire it so only a fresh lease can take over.
                retire(target)
                binding = nil
                cancelDesktop()
                analysis = nil
                fieldOwnership.clear(lease: target.id)
                return .init()
            }
            guard !isRetired(target) else { return .init() }
            let newBinding = binding != target
            var attributedHost: ProofreadHost?
            if newBinding, let field = request.field,
               field.pageURL.utf16.count <= 2048, field.id.utf16.count <= 128, !field.id.isEmpty,
               let windowFrame = field.windowFrame?.rect,
               let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "com.apple.Safari",
               ProofreadPreferences.allows("com.apple.Safari", in: .standard),
               let host = ProofreadHost.focused(app, applicationTimeout: 0.04, canRead: { self.frontPID() == pid }) {
                fieldOwnership.bind(lease: target.id, host: host, pageURL: field.pageURL,
                                    fieldID: field.id, windowFrame: windowFrame)
                attributedHost = host
            }
            binding = target
            let granted = await lease.renew(target.id)
            guard granted, binding == target, !isRetired(target), acceptsFocus(for: target, pid: pid) else {
                fieldOwnership.clear(lease: target.id)
                if binding == target { binding = nil; cancelDesktop(); analysis = nil }
                await lease.end(target.id)
                return .init()
            }
            if let attributedHost,
               let app = NSRunningApplication(processIdentifier: pid),
               let currentHost = ProofreadHost.focused(app, applicationTimeout: 0.04, canRead: { self.frontPID() == pid }),
               !currentHost.same(as: attributedHost) {
                fieldOwnership.clear(lease: target.id)
            }
            return .init(granted: true)
        case .yield, .revoke:
            guard request.lease == nil, request.text == nil, request.live == nil else { return .init() }
            // A disconnect or revocation can arrive ahead of an in-flight
            // hold over a different native message connection.
            retire(target)
            if binding == target {
                cancelDesktop()
                binding = nil
                analysis = nil
                fieldOwnership.clear(lease: target.id)
                if !renewing { await lease?.end(target.id) }
            }
            // Safari authorization is separate from desktop AX preferences.
            // Resuming desktop proofread creates a fresh observation.
            return .init()
        case .desktop:
            guard request.lease != nil, request.text == nil, request.live == nil, binding == target,
                  let pid = browserPID else { return .init() }
            guard await lease?.activeID() == target.id, binding == target else {
                if binding == target {
                    retire(target)
                    binding = nil
                    cancelDesktop()
                    analysis = nil
                    fieldOwnership.clear(lease: target.id)
                }
                return .init()
            }
            return desktopReply(request, target: target, pid: pid)
        case .check, .poll:
            guard request.lease != nil, binding == target, let pid = frontPID(), pid == browserPID else { return .init() }
            guard await lease?.activeID() == target.id, binding == target, frontPID() == pid else {
                if binding == target, await lease?.activeID() == nil {
                    retire(target)
                    binding = nil
                    cancelDesktop()
                    analysis = nil
                    fieldOwnership.clear(lease: target.id)
                }
                return .init()
            }
            if request.kind == .poll {
                guard request.text == nil, request.live == nil, let analysis, analysis.id == request.id else { return .init() }
                if analysis.deadline <= .now { self.analysis = nil; return .init() }
                guard let result = analysis.result else { return .init(pending: true) }
                self.analysis = nil
                return result
            }
            guard let text = request.text, let live = request.live, analysis?.id != request.id,
                  (1...640).contains(text.utf16.count), !text.utf16.contains(0), !text.contains(where: \.isNewline) else {
                return .init()
            }
            let request = Analysis(id: request.id)
            analysis = request
            request.task = Task { [engine, weak request] in
                let first = try? await ChromeFieldNativeHost.edits(text, usage: live ? .live : .explicit, engine: engine).first
                guard !Task.isCancelled, let request, request.deadline > .now else { return }
                guard let first, let range = Range(first.range, in: text),
                      text[range].utf16.elementsEqual(first.old.utf16) else {
                    request.result = .init()
                    return
                }
                request.result = .init(edit: .init(start: first.range.location, end: NSMaxRange(first.range),
                                                   original: first.old, replacement: first.new))
            }
            return .init(pending: true)
        }
    }

    private func desktopReply(_ request: SafariFieldWire.Request, target: Binding, pid: pid_t) -> SafariFieldWire.Reply {
        if let command = request.command {
            guard UUID(uuidString: command.id) == request.id else { return .init() }
            if command.type == "desktop-open" {
                guard desktop == nil || desktop?.finished == true, frontPID() == pid,
                      SelectionScope.isEnabled(), command.workflow == .writing,
                      let selected = command.selected, let text = command.text,
                      ChromeFieldWorkflow.writing.accepts(text, selected: selected),
                      command.mode == nil, command.status == nil else { return .init() }
                let row = Desktop(binding: target, id: request.id)
                desktop = row
                let browser = NSRunningApplication(processIdentifier: pid)
                row.session = ChromeFieldDesktopSession.safariSession(command, engine: engine, browser: browser,
                    harness: desktopHarness, ownsLease: { [weak self, weak row] in
                        guard let self, let row, self.desktop === row, self.binding == target else { return false }
                        return self.browserOwnership?.current(target.id) == true
                    }, transmit: { [weak row] in row?.outgoing = $0; return row != nil },
                    didFinish: { [weak row] in row?.finished = true })
                row.session?.begin()
            } else {
                guard let row = desktop, row.id == request.id, row.binding == target,
                      command.text == nil, command.workflow == nil, command.mode == nil, command.selected == nil else {
                    return .init()
                }
                row.session?.receive(command)
            }
        }
        guard let row = desktop, row.id == request.id, row.binding == target else { return .init() }
        let message = row.outgoing
        row.outgoing = nil
        if row.finished { desktop = nil }
        return .init(pending: !row.finished, command: message)
    }

}
