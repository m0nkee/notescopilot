import AppKit
import Darwin

/// Tracks an active browser-extension field writing lease per browser process.
/// Field text remains inside the browser until the user explicitly opens Writing Tools.
struct ChromeFieldOwnership: Sendable {
    struct Record: Codable {
        let id: UUID
        let expires: TimeInterval
        let revoked: Bool
        var continuousExpires: TimeInterval? = nil

        var isUnexpired: Bool {
            expires > ChromeFieldOwnership.now && continuousExpires.map { $0 > ChromeFieldOwnership.continuousNow } != false
        }
    }

    final class Lock: @unchecked Sendable {
        private let descriptor: Int32
        fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    let pid: pid_t
    let bundleID: String?
    private let directory: URL
    private let key: String
    static let duration: TimeInterval = 5
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static var continuousNow: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { return nil }
        return info
    }

    private static func browserBundle(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let bundleURL = URL(fileURLWithPath: String(cString: path))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: bundleURL)?.bundleIdentifier
    }

    private static func ensureOwnedDirectory(_ url: URL, privateDirectory: Bool = false) -> Bool {
        let path = url.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { return false }
            let mode: mode_t = privateDirectory ? 0o700 : 0o755
            guard mkdir(path, mode) == 0 || errno == EEXIST else { return false }
            guard lstat(path, &info) == 0 else { return false }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if privateDirectory {
            if info.st_mode & 0o077 != 0 { _ = chmod(path, 0o700) }
            guard lstat(path, &info) == 0, info.st_mode & 0o077 == 0 else { return false }
        } else {
            guard info.st_mode & 0o022 == 0 else { return false }
        }
        return true
    }

    static func chromeLaunchingHost() -> ChromeFieldOwnership? {
        let parent = getppid()
        for pid in [parent, processInfo(parent).map { pid_t($0.pbi_ppid) } ?? 0] {
            if let id = browserBundle(pid), BrowserFieldHost.isSupportedChrome(id) {
                return Self(pid: pid)
            }
        }
        return nil
    }

    init?(pid: pid_t, directory: URL? = nil) {
        guard let process = Self.processInfo(pid) else { return nil }
        let root: URL
        if let directory {
            root = directory
        } else {
            let support = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            let app = support.appendingPathComponent("NotesCopilot", isDirectory: true)
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            guard Self.ensureOwnedDirectory(app) else { return nil }
            root = app.appendingPathComponent("ChromeOwnership", isDirectory: true)
        }
        guard Self.ensureOwnedDirectory(root, privateDirectory: true) else { return nil }
        self.pid = pid
        bundleID = Self.browserBundle(pid)
        self.directory = root
        key = "\(pid)-\(process.pbi_start_tvsec)-\(process.pbi_start_tvusec)"
    }

    private func file(_ suffix: String) -> URL {
        directory.appendingPathComponent("\(key).\(suffix)")
    }

    private func lock(_ suffix: String) -> Lock? {
        let descriptor = open(file(suffix).path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return Lock(descriptor)
    }

    func request() -> Lock? { lock("request") }
    func edit() -> Lock? { lock("editor") }
    var browserRequestsControl: Bool { request() == nil }

    var record: Record? {
        let fd = open(file("state").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            close(fd)
            return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 256) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    func publish(_ record: Record) throws {
        try JSONEncoder().encode(record).write(to: file("state"), options: .atomic)
    }

    func current(_ id: UUID, renewedAfter: TimeInterval = 0) -> Bool {
        guard let record, record.id == id, !record.revoked, record.isUnexpired,
              renewedAfter == 0 || record.continuousExpires.map({ $0 > renewedAfter + Self.duration }) == true else { return false }
        return browserRequestsControl
    }
}

actor ChromeFieldBrowserLease {
    private let ownership: ChromeFieldOwnership
    private var requestLock: ChromeFieldOwnership.Lock?
    private var editorLock: ChromeFieldOwnership.Lock?
    private var id: UUID?
    private var expires: TimeInterval = 0
    private var continuousExpires: TimeInterval = 0
    private var expiry: Task<Void, Never>?

    init(_ ownership: ChromeFieldOwnership) { self.ownership = ownership }

    func renew(_ lease: UUID) async -> Bool {
        if id != lease {
            end(id)
            guard let intent = ownership.request() else { return false }
            requestLock = intent
            id = lease
            do { try ownership.publish(.init(id: lease, expires: 0, revoked: false)) }
            catch { end(lease); return false }
            for _ in 0..<30 {
                editorLock = ownership.edit()
                if editorLock != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        guard id == lease, editorLock != nil else { end(lease); return false }
        let deadline = ChromeFieldOwnership.now + ChromeFieldOwnership.duration
        let continuousDeadline = ChromeFieldOwnership.continuousNow + ChromeFieldOwnership.duration
        do { try ownership.publish(.init(id: lease, expires: deadline, revoked: false, continuousExpires: continuousDeadline)) }
        catch { end(lease); return false }
        expires = deadline
        continuousExpires = continuousDeadline
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ChromeFieldOwnership.duration))
            if !Task.isCancelled { await self?.expire(lease, deadline: deadline) }
        }
        return true
    }

    private func expire(_ lease: UUID, deadline: TimeInterval) {
        if id == lease, expires == deadline { end(lease) }
    }

    func activeID() -> UUID? {
        editorLock != nil && expires > ChromeFieldOwnership.now && continuousExpires > ChromeFieldOwnership.continuousNow ? id : nil
    }

    func end(_ lease: UUID?, revoked: Bool = false) {
        guard let lease else { return }
        if id != lease {
            if revoked, let lock = ownership.request(), ownership.record?.id == lease {
                withExtendedLifetime(lock) {
                    try? ownership.publish(.init(id: lease, expires: ChromeFieldOwnership.now, revoked: true))
                }
            }
            return
        }
        if editorLock != nil && activeID() != nil {
            try? ownership.publish(.init(id: lease, expires: ChromeFieldOwnership.now, revoked: revoked))
        }
        expiry?.cancel()
        expiry = nil
        expires = 0
        continuousExpires = 0
        id = nil
        editorLock = nil
        requestLock = nil
    }
}
