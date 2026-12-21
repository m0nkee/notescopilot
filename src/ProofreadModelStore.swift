import CryptoKit
import Darwin
import Foundation

struct ProofreadModelIndex: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let path: String
        let offset: UInt64
        let size: UInt64
        let sha256: String

        var modelPath: String { String(path.dropFirst("ProofreadModel/".count)) }
    }

    static let pinnedSHA256 = "f0793330ac5baf2303c357c1da5e0152ec9fbb04b2f2f834d3345f1bc5bfcd94"
    let format: Int
    let revision: String
    let releaseTag: String
    let archive: String
    let size: UInt64
    let sha256: String
    let modelManifestSHA256: String
    let entries: [Entry]

    var modelEntries: [Entry] { entries.filter { $0.path.hasPrefix("ProofreadModel/") } }
    var directoryName: String { "\(revision)-\(modelManifestSHA256)" }
    var endpoint: URL {
        URL(string: "https://github.com/m0nkee/notescopilot/releases/download")!
            .appendingPathComponent(releaseTag).appendingPathComponent(archive)
    }

    static func load(_ url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        guard ProofreadModelFile.hex(SHA256.hash(data: data)) == pinnedSHA256 else {
            throw ProofreadModelFailure.invalid
        }
        let index = try JSONDecoder().decode(Self.self, from: data)
        guard index.format == 1, ProofreadModelFile.safePath(index.revision),
              ProofreadModelFile.safePath(index.releaseTag), ProofreadModelFile.safePath(index.archive),
              let manifest = index.modelEntries.first(where: { $0.modelPath == "manifest.json" }),
              manifest.sha256 == index.modelManifestSHA256,
              Set(index.entries.map(\.path)).count == index.entries.count,
              index.entries.allSatisfy({ ProofreadModelFile.safePath($0.path) && $0.offset < index.size
                  && $0.size > 0 && $0.size <= index.size - $0.offset }) else {
            throw ProofreadModelFailure.invalid
        }
        return index
    }
}

enum ProofreadModelFailure: Error, LocalizedError, Equatable, Sendable {
    case missing, invalid, unsafeStorage, noSpace, unavailable, server, incomplete

    var errorDescription: String? {
        switch self {
        case .missing: return L10n.text("The local proofreading model is missing.")
        case .invalid: return L10n.text("The proofreading model failed version or integrity verification.")
        case .unsafeStorage: return L10n.text("The local proofreading model folder could not be used safely.")
        case .noSpace: return L10n.text("There isn’t enough disk space for the local proofreading model.")
        case .unavailable: return L10n.text("The local proofreading model could not be downloaded. Check your connection and retry, or import a local copy.")
        case .server: return L10n.text("The proofreading model download returned an unexpected response. Retry or import a local copy.")
        case .incomplete: return L10n.text("The proofreading model download was interrupted. Retry to continue.")
        }
    }

    static func classify(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC)
            || nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError { return .noSpace }
        if nsError.domain == NSURLErrorDomain {
            return nsError.code == NSURLErrorNetworkConnectionLost ? .incomplete : .unavailable
        }
        return .unsafeStorage
    }
}

enum ProofreadModelPhase: Equatable, Sendable {
    case idle, checking, missing, importing, downloading(UInt64, UInt64), verifying, available, failed(ProofreadModelFailure)

    var diagnosticName: String {
        switch self {
        case .idle: return "idle"
        case .checking: return "checking"
        case .missing: return "missing"
        case .importing: return "importing"
        case .downloading: return "downloading"
        case .verifying: return "verifying"
        case .available: return "available"
        case .failed: return "failed"
        }
    }

    var downloadProgress: Double? {
        guard case .downloading(let bytes, let total) = self, total > 0 else { return nil }
        return min(1, Double(bytes) / Double(total))
    }

    var message: String {
        switch self {
        case .idle: return L10n.text("Local proofreading model has not been checked.")
        case .checking: return L10n.text("Checking for a verified local proofreading model…")
        case .missing: return L10n.text("Local proofreading model is missing. Enable live proofreading or run a manual check to download it.")
        case .importing: return L10n.text("Importing a local proofreading model…")
        case .downloading:
            let percent = Int((downloadProgress ?? 0) * 100)
            return L10n.format("Downloading local proofreading model… %lld%%", percent)
        case .verifying: return L10n.text("Verifying the local proofreading model…")
        case .available: return L10n.text("Local proofreading model verified and available offline.")
        case .failed(let failure): return failure.localizedDescription
        }
    }
}

enum ProofreadModelFile {
    struct Stamp: Equatable, Sendable {
        private let device: Int32
        private let inode: UInt64
        private let size: Int64
        private let changed: [Int]

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec,
                       info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }

        init(_ file: FileHandle) throws {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0 else { throw ProofreadModelFile.posix() }
            self.init(info)
        }
    }

    static func directoryStamp(_ url: URL) throws -> Stamp {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posix() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw ProofreadModelFailure.invalid }
        return Stamp(info)
    }

    static func posix() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func safePath(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }
    }

    static func info(_ url: URL) throws -> stat? {
        var attributes = stat()
        if lstat(url.path, &attributes) == 0 { return attributes }
        if errno == ENOENT { return nil }
        throw posix()
    }

    static func directory(_ url: URL, create: Bool = false, privateDirectory: Bool = false) throws -> Bool {
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST { throw posix() }
        guard let attributes = try info(url) else { return false }
        guard attributes.st_mode & S_IFMT == S_IFDIR,
              !privateDirectory || (attributes.st_uid == getuid() && attributes.st_mode & 0o777 == 0o700) else {
            throw ProofreadModelFailure.unsafeStorage
        }
        return true
    }

    // Open each component with no symlink following. The file is copied and
    // verified using this descriptor even if the external path changes.
    static func openRead(_ relative: String, in directory: URL) throws -> FileHandle {
        guard safePath(relative) else { throw ProofreadModelFailure.invalid }
        let parts = relative.split(separator: "/").map(String.init)
        var parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw posix() }
        defer { close(parent) }
        for component in parts.dropLast() {
            let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw posix() }
            close(parent)
            parent = next
        }
        return try regularFile(openat(parent, parts[parts.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }

    static func openExternal(_ url: URL) throws -> FileHandle {
        try regularFile(open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }

    private static func regularFile(_ fd: Int32) throws -> FileHandle {
        guard fd >= 0 else { throw posix() }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw ProofreadModelFailure.invalid
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func size(_ file: FileHandle) throws -> UInt64 {
        var attributes = stat()
        guard fstat(file.fileDescriptor, &attributes) == 0, attributes.st_size >= 0 else { throw posix() }
        return UInt64(attributes.st_size)
    }

    static func digest(_ file: FileHandle) throws -> String {
        try file.seek(toOffset: 0)
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hex(hash.finalize())
    }

    static func createFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posix() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func copyBytes(from source: FileHandle, offset: UInt64, count: UInt64, to destination: URL) throws {
        let output = try createFile(destination)
        try source.seek(toOffset: offset)
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try source.read(upToCount: Int(min(remaining, 1024 * 1024))), !chunk.isEmpty else {
                throw ProofreadModelFailure.incomplete
            }
            try output.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
        try output.synchronize()
        try output.close()
    }

    static func assertSpace(_ bytes: UInt64, at directory: URL) throws {
        var capacity = statfs()
        guard statfs(directory.path, &capacity) == 0 else { throw posix() }
        guard UInt64(capacity.f_bavail) * UInt64(capacity.f_bsize) >= bytes else { throw ProofreadModelFailure.noSpace }
    }
}

struct ProofreadModelStore: Sendable {
    typealias Progress = @Sendable (ProofreadModelPhase) -> Void
    let root: URL
    let index: ProofreadModelIndex
    private var files: FileManager { .default }
    var installed: URL { root.appendingPathComponent(index.directoryName, isDirectory: true) }
    private var stage: URL { root.appendingPathComponent(index.directoryName + ".partial", isDirectory: true) }
    private var transfers: URL { root.appendingPathComponent(index.directoryName + ".transfers", isDirectory: true) }

    static func standard() throws -> Self {
        let files = FileManager.default
        guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let resource = Bundle.main.url(forResource: "proofread-model-index", withExtension: "json") else {
            throw ProofreadModelFailure.invalid
        }
        return try Self(root: support.appendingPathComponent("NotesCopilot/ProofreadingModels", isDirectory: true),
                        index: ProofreadModelIndex.load(resource))
    }

    private func lock() throws -> FileHandle {
        // Create only the app-owned components, refusing a redirected store.
        let parent = root.deletingLastPathComponent()
        try files.createDirectory(at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try ProofreadModelFile.directory(parent, create: true)
        var parentInfo = stat()
        guard lstat(parent.path, &parentInfo) == 0, parentInfo.st_uid == getuid(),
              parentInfo.st_mode & (S_IWGRP | S_IWOTH) == 0 else { throw ProofreadModelFailure.unsafeStorage }
        _ = try ProofreadModelFile.directory(root, create: true, privateDirectory: true)
        let fd = open(root.appendingPathComponent(".lock").path, O_RDWR | O_NOFOLLOW | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProofreadModelFile.posix() }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1,
              attributes.st_uid == getuid(), attributes.st_mode & 0o777 == 0o600 else {
            throw ProofreadModelFailure.unsafeStorage
        }
        return lock
    }

    private func verified(_ entry: ProofreadModelIndex.Entry, in directory: URL) throws -> Bool {
        do {
            let file = try ProofreadModelFile.openRead(entry.modelPath, in: directory)
            return try ProofreadModelFile.size(file) == entry.size && ProofreadModelFile.digest(file) == entry.sha256
        } catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    func verify(_ directory: URL) throws -> Bool {
        guard try ProofreadModelFile.directory(directory) else { return false }
        let entries = index.modelEntries
        let expected = Set(entries.map(\.modelPath))
        let allowedDirs = Set(expected.flatMap { path -> [String] in
            let parts = path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        })
        guard let walker = files.enumerator(at: directory, includingPropertiesForKeys: nil, options: []) else { return false }
        // The enumerator can spell an ancestor alias differently from the supplied directory.
        // Normalize only for the path comparison. Keep checking file types on the original URLs.
        let base = directory.resolvingSymlinksInPath().pathComponents
        var actual = Set<String>()
        for case let item as URL in walker {
            guard let info = try ProofreadModelFile.info(item) else { return false }
            let components = item.resolvingSymlinksInPath().pathComponents
            guard components.count > base.count, components.starts(with: base) else { return false }
            let path = components.dropFirst(base.count).joined(separator: "/")
            switch info.st_mode & S_IFMT {
            case S_IFDIR: guard allowedDirs.contains(path) else { return false }
            case S_IFREG: guard actual.insert(path).inserted, expected.contains(path) else { return false }
            default: return false
            }
        }
        guard actual == expected else { return false }
        for entry in entries where try !verified(entry, in: directory) { return false }
        return true
    }

    private func existing() throws -> URL? {
        guard try ProofreadModelFile.directory(installed, privateDirectory: true) else { return nil }
        return try verify(installed) ? installed : nil
    }

    private func stagedDirectory(for entry: ProofreadModelIndex.Entry) throws -> URL {
        var parent = stage
        for component in entry.modelPath.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(component), isDirectory: true)
            _ = try ProofreadModelFile.directory(parent, create: true, privateDirectory: true)
        }
        return parent
    }

    private func put(_ entry: ProofreadModelIndex.Entry, into parent: URL, source: FileHandle, offset: UInt64, clone: Bool) throws {
        let scratch = parent.appendingPathComponent(".incoming-\(UUID().uuidString)")
        defer { try? files.removeItem(at: scratch) }
        if !clone || fclonefileat(source.fileDescriptor, AT_FDCWD, scratch.path, UInt32(CLONE_NOOWNERCOPY)) != 0 {
            try ProofreadModelFile.assertSpace(entry.size, at: parent)
            try ProofreadModelFile.copyBytes(from: source, offset: offset, count: entry.size, to: scratch)
        }
        let staged = try ProofreadModelFile.openRead(scratch.lastPathComponent, in: parent)
        guard try ProofreadModelFile.size(staged) == entry.size,
              try ProofreadModelFile.digest(staged) == entry.sha256 else { throw ProofreadModelFailure.invalid }
        let output = parent.appendingPathComponent(URL(fileURLWithPath: entry.modelPath).lastPathComponent)
        if let info = try ProofreadModelFile.info(output), info.st_mode & S_IFMT != S_IFREG {
            throw ProofreadModelFailure.unsafeStorage
        }
        guard rename(scratch.path, output.path) == 0 else { throw ProofreadModelFile.posix() }
    }

    private func prepareStage() throws {
        _ = try ProofreadModelFile.directory(stage, create: true, privateDirectory: true)
        // A crash during a verified copy can leave a temporary regular file.
        if let walker = files.enumerator(at: stage, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where url.lastPathComponent.hasPrefix(".incoming-") {
                guard let info = try ProofreadModelFile.info(url), info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == getuid() else { throw ProofreadModelFailure.unsafeStorage }
                try files.removeItem(at: url)
            }
        }
    }

    private func fill(_ missing: [ProofreadModelIndex.Entry], from source: URL) throws -> [ProofreadModelIndex.Entry] {
        // Only import directories from this exact model release; repair may
        // still reuse the surviving files from a damaged copy of that release.
        guard let manifest = index.modelEntries.first(where: { $0.modelPath == "manifest.json" }),
              try verified(manifest, in: source) || source == installed else { return missing }
        let byDigest = Dictionary(grouping: index.modelEntries, by: \.sha256)
        var remaining = [ProofreadModelIndex.Entry]()
        for entry in missing {
            try Task.checkCancellation()
            let candidates = [entry] + (byDigest[entry.sha256] ?? []).filter { $0.modelPath != entry.modelPath }
            let recovered = try candidates.contains { candidate in
                guard let input = try? ProofreadModelFile.openRead(candidate.modelPath, in: source),
                      try ProofreadModelFile.size(input) == entry.size else { return false }
                do {
                    try put(entry, into: stagedDirectory(for: entry), source: input, offset: 0, clone: true)
                    return true
                } catch ProofreadModelFailure.invalid { return false }
            }
            if !recovered { remaining.append(entry) }
        }
        return remaining
    }

    private func fill(_ missing: [ProofreadModelIndex.Entry], fromArchive archive: URL) throws {
        let input = try ProofreadModelFile.openExternal(archive)
        guard try ProofreadModelFile.size(input) == index.size,
              try ProofreadModelFile.digest(input) == index.sha256 else { throw ProofreadModelFailure.invalid }
        // Read only fixed, pinned member ranges. No archive path is interpreted.
        for entry in missing {
            try put(entry, into: stagedDirectory(for: entry), source: input, offset: entry.offset, clone: false)
        }
    }

    private func publish() throws -> URL {
        guard try verify(stage) else { throw ProofreadModelFailure.invalid }
        if try ProofreadModelFile.directory(installed, privateDirectory: true) {
            guard renamex_np(stage.path, installed.path, UInt32(RENAME_SWAP)) == 0 else { throw ProofreadModelFile.posix() }
        } else {
            guard renamex_np(stage.path, installed.path, UInt32(RENAME_EXCL)) == 0 else { throw ProofreadModelFile.posix() }
        }
        return installed
    }

    private func cleanCommittedScratch() {
        for directory in [stage, transfers] where (try? ProofreadModelFile.directory(directory, privateDirectory: true)) == true {
            try? files.removeItem(at: directory)
        }
    }

    // Synchronous so a legacy updater cannot delete its old app before the
    // new process has committed a locally usable copy. Never waits for network.
    func preserve(legacySource: URL) throws {
        let gate = try lock()
        guard flock(gate.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw ProofreadModelFile.posix() }
        defer { try? gate.close() }
        if try existing() != nil { cleanCommittedScratch(); return }
        try prepareStage()
        let missing = try index.modelEntries.filter { try !verified($0, in: stage) }
        guard try fill(missing, from: legacySource).isEmpty else { throw ProofreadModelFailure.invalid }
        _ = try publish()
        cleanCommittedScratch()
    }

    func resolve(sources: [URL], archives: [URL], diskImages: [URL] = [], endpoint: URL?,
                 progress: @escaping Progress = { _ in }) async throws -> URL? {
        progress(.checking)
        let gate = try lock()
        defer { try? gate.close() }
        while flock(gate.fileDescriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw ProofreadModelFile.posix() }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try Task.checkCancellation()
        if let local = try existing() { cleanCommittedScratch(); return local }
        if endpoint == nil && sources.isEmpty && archives.isEmpty && diskImages.isEmpty,
           try !ProofreadModelFile.directory(installed) { return nil }
        try prepareStage()
        var missing = try index.modelEntries.filter { try !verified($0, in: stage) }
        missing = try fill(missing, from: installed)
        for source in sources where !missing.isEmpty {
            progress(.importing)
            missing = try fill(missing, from: source)
        }
        for archive in archives where !missing.isEmpty {
            progress(.importing)
            do { try fill(missing, fromArchive: archive); missing = [] }
            catch ProofreadModelFailure.invalid { continue }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain
                && [ENOENT, EACCES, EPERM, ELOOP].contains(Int32(error.code)) { continue }
        }
        for diskImage in diskImages where !missing.isEmpty {
            progress(.importing)
            missing = try ProofreadModelSources.withLegacyImage(diskImage, in: root, fallback: missing) { source in
                try fill(missing, from: source)
            }
        }
        if let endpoint, !missing.isEmpty {
            _ = try ProofreadModelFile.directory(transfers, create: true, privateDirectory: true)
            let total = missing.reduce(0) { $0 + $1.size }
            var completed: UInt64 = 0
            for entry in missing {
                let before = completed
                let partial = transfers.appendingPathComponent(entry.sha256)
                try await ProofreadModelTransfer.fetch(entry: entry, archiveSize: index.size, from: endpoint, into: partial) {
                    progress(.downloading(before + $0, total))
                }
                let input = try ProofreadModelFile.openRead(partial.lastPathComponent, in: transfers)
                do { try put(entry, into: stagedDirectory(for: entry), source: input, offset: 0, clone: true) }
                catch ProofreadModelFailure.invalid { try files.removeItem(at: partial); throw ProofreadModelFailure.invalid }
                // Retain a verified range until all entries are complete. Identical
                // files in both Core ML bundles reuse the same downloaded bytes.
                completed += entry.size
            }
            missing = []
        }
        guard missing.isEmpty else { return nil }
        progress(.verifying)
        let local = try publish()
        cleanCommittedScratch()
        return local
    }
}
