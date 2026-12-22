import AppKit
import Carbon
import Darwin

/// The Safari app extension has no network permission. The containing app verifies
/// an active Safari lease and hosts manual Writing Tools sessions over the local socket.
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
    private let slots = DispatchSemaphore(value: 8)

    static func startIfConfigured() -> SafariFieldBridge? {
        guard let appID = Bundle.main.bundleIdentifier,
              let peer = SafariFieldPeer(expectedIdentifier: appID + ".Extension"),
              let socket = SafariFieldWire.appGroupSocket() else { return nil }
        return SafariFieldBridge(socket: socket, peer: peer) {
            guard !IsSecureEventInputEnabled(), SelectionScope.isEnabled(), !SelectionScope.isPaused(),
                  SelectionScope.passesAppList("com.apple.Safari"),
                  let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.Safari" else { return nil }
            return app.processIdentifier
        }
    }

    init?(socket: URL, ownershipDirectory: URL? = nil,
          desktopHarness: ChromeFieldDesktopSession.Harness? = nil, peer: SafariFieldPeer? = nil,
          frontPID: @escaping () -> pid_t?) {
        guard let listener = Listener(url: socket) else { return nil }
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
        if let binding, let lease {
            Task { await lease.end(binding.id) }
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
        guard !stopped, request.kind == .desktop || request.command == nil else { return .init() }
        switch request.kind {
        case .hold:
            guard !renewing, !isRetired(target) else { return .init() }
            guard request.lease == nil,
                  let pid = frontPID() ?? browserPID, acceptsFocus(for: target, pid: pid) else { return .init() }
            renewing = true
            defer { renewing = false }
            if browserPID != pid {
                let previousLease = lease
                let previous = binding
                cancelDesktop()
                browserPID = pid
                binding = nil
                browserOwnership = ChromeFieldOwnership(pid: pid, directory: ownershipDirectory)
                lease = browserOwnership.map(ChromeFieldBrowserLease.init)
                if let previous {
                    retire(previous)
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
            } else if binding == target, await lease.activeID() == nil {
                // An expired lease must never re-acquire the browser lock on a
                // stale heartbeat; retire it so only a fresh lease can take over.
                retire(target)
                binding = nil
                cancelDesktop()
                return .init()
            }
            guard !isRetired(target) else { return .init() }
            binding = target
            let granted = await lease.renew(target.id)
            guard granted, binding == target, !isRetired(target), acceptsFocus(for: target, pid: pid) else {
                if binding == target { binding = nil; cancelDesktop() }
                await lease.end(target.id)
                return .init()
            }
            return .init(granted: true)
        case .yield, .revoke:
            guard request.lease == nil else { return .init() }
            // A disconnect or revocation can arrive ahead of an in-flight
            // hold over a different native message connection.
            retire(target)
            if binding == target {
                cancelDesktop()
                binding = nil
                if !renewing { await lease?.end(target.id) }
            }
            return .init()
        case .desktop:
            guard request.lease != nil, binding == target, let pid = browserPID else { return .init() }
            guard await lease?.activeID() == target.id, binding == target else {
                if binding == target {
                    retire(target)
                    binding = nil
                    cancelDesktop()
                }
                return .init()
            }
            return desktopReply(request, target: target, pid: pid)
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
                row.session = ChromeFieldDesktopSession.safariSession(command, browser: browser,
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
