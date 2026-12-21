import Foundation
import Darwin

/// Manages one per-user manifest for stable Google Chrome.
struct ChromeFieldRegistration: Sendable {
    static let name = "com.notescopilot.chrome_field"
    static let releaseIDKey = "NCChromeWebStoreExtensionID"
    private static let filename = name + ".json"
    private static let ownerAttribute = "local.notescopilot.chrome-field"
    private static let directory = ["Library", "Application Support", "Google", "Chrome", "NativeMessagingHosts"]
    private static let systemManifest = "/Library/Google/Chrome/NativeMessagingHosts/" + filename

    enum State: String {
        case noRelease, installApp, off, connected, repair, conflict, unavailable
    }

    struct Status {
        let state: State
        var canDisconnect = false
    }

    enum RegistrationError: Error {
        case noRelease, installApp, conflict, unavailable
    }

    struct FileIdentity: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let createdSeconds: Int
        let createdNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanos = info.st_birthtimespec.tv_nsec
        }
    }

    struct Authorization: Codable, Sendable {
        let origin: String
        let registration: FileIdentity
    }

    private struct Manifest: Encodable {
        let name = ChromeFieldRegistration.name
        let description = "NotesCopilot Chrome connection"
        let type = "stdio"
        let path: String
        let allowed_origins: [String]
    }

    private struct Receipt: Codable {
        let manifest: Data
        let executable: FileIdentity
    }

    private struct Managed {
        let identity: FileIdentity
        let receipt: Receipt
    }

    private enum Entry {
        case missing, managed(Managed), foreign
    }

    private let home: URL
    private let app: URL
    private let executable: URL?
    private let extensionID: String?

    init(bundle: Bundle = .main) {
        home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        app = bundle.bundleURL.resolvingSymlinksInPath()
        executable = bundle.bundleIdentifier == "local.notescopilot.app"
            ? bundle.executableURL?.standardizedFileURL : nil
        let candidate = bundle.object(forInfoDictionaryKey: Self.releaseIDKey) as? String
        extensionID = candidate.flatMap {
            $0.range(of: #"\A[a-p]{32}\z"#, options: .regularExpression) == nil ? nil : $0
        }
    }

    var storeURL: URL? {
        extensionID.flatMap { URL(string: "https://chromewebstore.google.com/detail/\($0)") }
    }

    private var origin: String? {
        extensionID.map { "chrome-extension://\($0)/" }
    }

    var hasConfiguredOrigin: Bool { origin != nil }

    var diagnosticSummary: String {
        switch status().state {
        case .noRelease:
            return L10n.text("Chrome Web Fields: Unavailable (missing verified NCChromeWebStoreExtensionID in Info.plist; requires an official Chrome Web Store release). Without the Chrome extension, Chrome Accessibility skips search boxes and cannot verify Chinese Pinyin composition.")
        case .installApp:
            return L10n.text("Chrome Web Fields: Copy NotesCopilot to a writable Applications folder and open that copy before enabling Chrome connection.")
        case .off:
            return L10n.text("Chrome Web Fields: Connection is off. Install the extension from Chrome Web Store, then enable Chrome connection in Settings.")
        case .connected:
            return L10n.text("Chrome Web Fields: Local host connection is enabled. Confirm Chrome 159+ is running, the extension is enabled, click its toolbar button on the page, and press Control–Shift–E in the input field.")
        case .repair:
            return L10n.text("Chrome Web Fields: NotesCopilot was updated or moved. Repair the Chrome connection in Settings.")
        case .conflict:
            return L10n.text("Chrome Web Fields: Another Chrome host registration uses this name. Review it before enabling.")
        case .unavailable:
            return L10n.text("Chrome Web Fields: The Chrome host registration folder is unavailable. Check its permissions.")
        }
    }

    func authorizes(_ candidate: Authorization) -> Bool {
        candidate.origin == origin && activeLease() == candidate.registration
    }

    func status() -> Status {
        do {
            let found = try withDirectory { try entry(in: $0) } ?? .missing
            switch found {
            case .foreign:
                return Status(state: .conflict)
            case .missing:
                if systemRegistrationExists() { return Status(state: .conflict) }
                if origin == nil { return Status(state: .noRelease) }
                return Status(state: installedExecutable() == nil ? .installApp : .off)
            case .managed(let managed):
                if origin == nil { return Status(state: .noRelease, canDisconnect: true) }
                if systemRegistrationExists() { return Status(state: .conflict, canDisconnect: true) }
                if installedExecutable() == nil { return Status(state: .installApp, canDisconnect: true) }
                return Status(state: try matchesCurrentInstall(managed) ? .connected : .repair, canDisconnect: true)
            }
        } catch {
            return Status(state: .unavailable)
        }
    }

    func enable() throws {
        guard let origin else { throw RegistrationError.noRelease }
        guard let (path, identity) = installedExecutable() else { throw RegistrationError.installApp }
        guard !systemRegistrationExists() else { throw RegistrationError.conflict }
        let manifest = try Self.encode(Manifest(path: path, allowed_origins: [origin]))
        let receipt = try Self.encode(Receipt(manifest: manifest, executable: identity))
        try withDirectoryLock(create: true) { directory in
            let oldEntry = try entry(in: directory)
            if case .foreign = oldEntry { throw RegistrationError.conflict }
            if case .managed(let managed) = oldEntry, try matchesCurrentInstall(managed) { return }

            let staging = ".notescopilot-" + UUID().uuidString
            let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw RegistrationError.unavailable }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            defer { _ = unlinkat(directory, staging, 0) }
            try file.write(contentsOf: manifest)
            let marked = receipt.withUnsafeBytes {
                fsetxattr(fd, Self.ownerAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            guard marked == 0, fsync(fd) == 0 else { throw RegistrationError.unavailable }
            if case .managed(let managed) = oldEntry { try remove(managed, from: directory) }
            // Exclusive publication keeps a newly created foreign manifest intact.
            guard renameatx_np(directory, staging, directory, Self.filename, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? RegistrationError.conflict : RegistrationError.unavailable
            }
        }
    }

    func disconnect() throws {
        try withDirectoryLock { directory in
            switch try entry(in: directory) {
            case .missing: return
            case .foreign: throw RegistrationError.conflict
            case .managed(let managed): try remove(managed, from: directory)
            }
        }
    }

    /// Chrome invokes the signed app's executable with the caller origin as argv[1].
    /// Keep the protocol and model handling in ChromeFieldNativeHost.
    func runNativeHost(_ args: [String] = CommandLine.arguments) -> Int32? {
        guard args.dropFirst().first?.hasPrefix("chrome-extension:") == true else { return nil }
        guard args.count == 2, let origin, args[1] == origin, let lease = activeLease() else { return 2 }
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(25))
        watchdog.setEventHandler {
            // End even an idle port. Its browser side invalidates document authorization and cached suggestions.
            if activeLease() != lease { _exit(0) }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        let authorization = Authorization(origin: origin, registration: lease)
        return ChromeFieldNativeHost.runIfRequested([args[0], "--chrome-field-host", origin, "--installed-model", origin],
            authorization: authorization, stillRegistered: { authorizes(authorization) })
    }

    private func activeLease() -> FileIdentity? {
        guard !systemRegistrationExists() else { return nil }
        return try? withDirectory { directory -> FileIdentity? in
            guard case .managed(let managed) = try entry(in: directory),
                  try matchesCurrentInstall(managed) else { return nil }
            return managed.identity
        } ?? nil
    }

    private func matchesCurrentInstall(_ managed: Managed) throws -> Bool {
        guard let origin, let (path, identity) = installedExecutable(),
              identity == managed.receipt.executable else { return false }
        return try Self.encode(Manifest(path: path, allowed_origins: [origin])) == managed.receipt.manifest
    }

    private func installedExecutable() -> (String, FileIdentity)? {
        guard let executable, app.pathExtension == "app",
              !app.pathComponents.contains(where: { ["AppTranslocation", ".Trash", ".Trashes"].contains($0) }),
              (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == false,
              executable.path == app.appendingPathComponent("Contents/MacOS/NotesCopilot").path,
              executable.path == executable.resolvingSymlinksInPath().path else { return nil }

        var info = stat()
        guard lstat(executable.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(executable.path, X_OK) == 0 else { return nil }
        return (executable.path, FileIdentity(info))
    }

    private func systemRegistrationExists() -> Bool {
        var info = stat()
        return lstat(Self.systemManifest, &info) == 0 || errno != ENOENT
    }

    private func withDirectory<T>(create: Bool = false, _ work: (Int32) throws -> T) throws -> T? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(home.path, flags)
        guard fd >= 0 else { throw RegistrationError.unavailable }
        defer { close(fd) }
        for component in Self.directory {
            if create, mkdirat(fd, component, 0o700) != 0, errno != EEXIST {
                throw RegistrationError.unavailable
            }
            let next = openat(fd, component, flags)
            guard next >= 0 else {
                if !create, errno == ENOENT { return nil }
                throw RegistrationError.unavailable
            }
            close(fd)
            fd = next
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
                throw RegistrationError.unavailable
            }
        }
        return try work(fd)
    }

    private func withDirectoryLock(create: Bool = false, _ work: (Int32) throws -> Void) throws {
        try withDirectory(create: create) { directory in
            // Serialize two NotesCopilot instances without a persistent lock file.
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw RegistrationError.unavailable }
            defer { flock(directory, LOCK_UN) }
            try work(directory)
        }
    }

    private func entry(in directory: Int32) throws -> Entry {
        let fd = openat(directory, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .missing }
            if errno == ELOOP { return .foreign }
            throw RegistrationError.unavailable
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RegistrationError.unavailable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              (1...8192).contains(info.st_size) else { return .foreign }
        let size = fgetxattr(fd, Self.ownerAttribute, nil, 0, 0, 0)
        guard (1...16384).contains(size) else { return .foreign }
        var attribute = Data(count: size)
        let read = attribute.withUnsafeMutableBytes {
            fgetxattr(fd, Self.ownerAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard read == size, let receipt = try? JSONDecoder().decode(Receipt.self, from: attribute),
              try file.read(upToCount: 8193) == receipt.manifest else { return .foreign }
        return .managed(Managed(identity: FileIdentity(info), receipt: receipt))
    }

    private func remove(_ expected: Managed, from directory: Int32) throws {
        guard case .managed(let current) = try entry(in: directory), current.identity == expected.identity else {
            throw RegistrationError.conflict
        }
        guard unlinkat(directory, Self.filename, 0) == 0 else { throw RegistrationError.unavailable }
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
