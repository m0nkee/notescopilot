import AppKit
import Darwin

/// The only shared information is whether a particular Chrome process's focused
/// editor is being handled by its extension. Field text remains in its adapter.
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

    static func chromeLaunchingHost() -> ChromeFieldOwnership? {
        let parent = getppid()
        // A local stdio relay may sit between the browser and the proofreading host.
        for pid in [parent, processInfo(parent).map { pid_t($0.pbi_ppid) } ?? 0] {
            if let id = browserBundle(pid), ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: id, webArea: true) {
                return Self(pid: pid)
            }
        }
        return nil
    }

    static func directChromeParent(of peer: pid_t) -> ChromeFieldOwnership? {
        guard let process = processInfo(peer) else { return nil }
        let parent = pid_t(process.pbi_ppid)
        guard browserBundle(parent) == "com.google.Chrome" else { return nil }
        return Self(pid: parent)
    }

    init?(pid: pid_t, directory: URL? = nil) {
        guard let process = Self.processInfo(pid) else { return nil }
        let root: URL
        if let directory { root = directory }
        else {
            let support = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            let app = support.appendingPathComponent("NotesCopilot", isDirectory: true)
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            guard (try? ProofreadModelFile.directory(app, create: true)) == true else { return nil }
            var info = stat()
            guard lstat(app.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return nil }
            root = app.appendingPathComponent("ChromeOwnership", isDirectory: true)
        }
        guard (try? ProofreadModelFile.directory(root, create: true, privateDirectory: true)) == true else { return nil }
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
        guard let handle = try? ProofreadModelFile.openExternal(file("state")) else { return nil }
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

/// A Chrome memo is valid only under the preferences and feedback files from
/// its computation. This reads metadata, without opening anyone's feedback.
struct ChromeFieldFeedbackRevision: Equatable, Sendable {
    private let settings: [String]
    private let files: [ProofreadModelFile.Stamp?]

    init(defaults: UserDefaults = .standard, directory: URL? = nil) {
        settings = [String(defaults.bool(forKey: ProofreadPreferences.enabled)),
                    String(defaults.bool(forKey: ProofreadPreferences.review)),
                    ProofreadPreferences.scope(defaults).rawValue, String(SelectionScope.isPaused(in: defaults)),
                    SelectionScope.privacyMode(in: defaults).rawValue] +
            [ProofreadPreferences.apps(defaults).joined(separator: "\n"),
             SelectionScope.privacyApps(in: defaults).joined(separator: "\n")]
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotesCopilot/Proofreading", isDirectory: true)
        files = ["feedback.sqlite", "feedback.sqlite-wal", "feedback.sqlite-journal"].map { name in
            (try? ProofreadModelFile.info(root.appendingPathComponent(name))).map(ProofreadModelFile.Stamp.init)
        }
    }
}

struct ChromeFieldResidentRevision: Codable, Equatable, Sendable {
    let model: UUID
    let runtime: UUID
    let feedback: UUID
}

actor ChromeFieldBrowserLease {
    struct Analysis {
        enum Revision: Equatable { case local(LocalProofreader.ChromePackRevision), resident(ChromeFieldResidentRevision) }
        let text: String
        let live: Bool
        let edit: ProofreadEdit?
        let revision: Revision
        let feedback: ChromeFieldFeedbackRevision
    }

    private let ownership: ChromeFieldOwnership
    private var requestLock: ChromeFieldOwnership.Lock?
    private var editorLock: ChromeFieldOwnership.Lock?
    private var id: UUID?
    private var expires: TimeInterval = 0
    private var continuousExpires: TimeInterval = 0
    private var expiry: Task<Void, Never>?
    private var lastAnalysis: Analysis?

    init(_ ownership: ChromeFieldOwnership) { self.ownership = ownership }

    func renew(_ lease: UUID) async -> Bool {
        if activeID() != lease { lastAnalysis = nil }
        if id != lease {
            end(id)
            guard let intent = ownership.request() else { return false }
            requestLock = intent
            id = lease
            do { try ownership.publish(.init(id: lease, expires: 0, revoked: false)) }
            catch { end(lease); return false }
            // Keep the previous desktop owner until it has removed its UI.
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

    func cachedAnalysis(text: String, live: Bool, lease: UUID) -> Analysis? {
        guard activeID() == lease, let lastAnalysis, lastAnalysis.live == live,
              lastAnalysis.text.utf16.elementsEqual(text.utf16) else { return nil }
        return lastAnalysis
    }

    func remember(_ analysis: Analysis, lease: UUID) {
        guard !Task.isCancelled, activeID() == lease else { return }
        lastAnalysis = analysis
    }

    func clearCachedAnalysis() { lastAnalysis = nil }

    /// Even if the helper dies abruptly, the last published deadline fences
    /// the renderer's earlier grant before AX can present another suggestion.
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
        lastAnalysis = nil
        expires = 0
        continuousExpires = 0
        id = nil
        editorLock = nil
        requestLock = nil
    }
}

/// Retain only verified AX identities for explicit opt-outs. A tab or document
/// with the same field text is never enough to carry a refusal forward.
@MainActor
final class ChromeFieldFallback<Focus> {
    private let matches: (Focus, Focus) -> Bool
    private let makeOwnership: (pid_t) -> ChromeFieldOwnership?
    private var ownership: ChromeFieldOwnership?
    private var desktopLock: ChromeFieldOwnership.Lock?
    private var observed: (id: UUID, focus: Focus)?
    private var revoked: [Focus] = []

    init(matches: @escaping (Focus, Focus) -> Bool,
         makeOwnership: @escaping (pid_t) -> ChromeFieldOwnership? = { ChromeFieldOwnership(pid: $0) }) {
        self.matches = matches
        self.makeOwnership = makeOwnership
    }

    func release() { desktopLock = nil }

    var mustYield: Bool { desktopLock != nil && ownership?.browserRequestsControl == true }

    func claim(pid: pid_t, focus: Focus, rememberExtensionOptOut: Bool = true) -> Bool {
        if ownership?.pid != pid {
            release()
            ownership = makeOwnership(pid)
            observed = nil
            revoked.removeAll()
        }
        // The extension cannot acquire a lease when the shared directory is unavailable.
        guard let ownership else { return true }
        let record = ownership.record
        if rememberExtensionOptOut, let record, record.revoked, let prior = observed, prior.id == record.id {
            if !revoked.contains(where: { matches($0, prior.focus) }) {
                revoked.append(prior.focus)
                if revoked.count > 32 { revoked.removeFirst() }
            }
            observed = nil
        }
        let live = record?.isUnexpired == true
        if ownership.browserRequestsControl || live {
            if rememberExtensionOptOut, let record, !record.revoked, live || record.expires == 0 {
                if observed?.id != record.id { observed = (record.id, focus) }
                if live, let observed, observed.id == record.id {
                    revoked.removeAll { matches($0, observed.focus) }
                }
            }
            return false
        }
        if rememberExtensionOptOut, revoked.contains(where: { matches($0, focus) }) { return false }
        if desktopLock == nil { desktopLock = ownership.edit() }
        return desktopLock != nil && !ownership.browserRequestsControl
    }

    func browserReservesEditor(pid: pid_t) -> Bool {
        guard let ownership, ownership.pid == pid else { return false }
        return ownership.browserRequestsControl || ownership.record?.isUnexpired == true
    }

    func activeLease(pid: pid_t) -> UUID? {
        guard let ownership, ownership.pid == pid, let id = ownership.record?.id,
              ownership.current(id) else { return nil }
        return id
    }

    func mayContinue(pid: pid_t) -> Bool {
        guard let ownership else { return true }
        return ownership.pid == pid && desktopLock != nil && !ownership.browserRequestsControl
    }
}
