import CryptoKit
import Darwin
import Foundation
import Security

enum LocalMemoryError: LocalizedError, Equatable {
    case blank, tooLong, duplicate, full, conflict, invalidContext, keyUnavailable, corrupt, futureVersion, readFailed, writeFailed, diskFull

    var errorDescription: String? {
        switch self {
        case .blank: return L10n.text("Enter a memory snippet.")
        case .tooLong: return L10n.text("Use at most 160 characters and 768 UTF-8 bytes.")
        case .duplicate: return L10n.text("This snippet is already saved.")
        case .full: return L10n.text("The memory library already contains 100 snippets.")
        case .conflict: return L10n.text("Memory changed in another window. Review the latest version before saving.")
        case .invalidContext: return L10n.text("Use 2–30 letters or numbers for the project name. Spaces, dots, hyphens and underscores are allowed.")
        case .keyUnavailable: return L10n.text("The local memory key is unavailable. Unlock the keychain and try again.")
        case .corrupt: return L10n.text("The encrypted memory file could not be verified.")
        case .futureVersion: return L10n.text("This memory file requires a newer NotesCopilot version.")
        case .readFailed: return L10n.text("Couldn’t read the private memory directory.")
        case .writeFailed: return L10n.text("Couldn’t save the encrypted memory file.")
        case .diskFull: return L10n.text("There’s no space to save the encrypted memory file.")
        }
    }
}

enum LocalMemoryScope: String, Codable, CaseIterable, Sendable {
    case privateOnly, global, situational

    var title: String {
        switch self {
        case .privateOnly: return L10n.text("Private")
        case .global: return L10n.text("Global Preference")
        case .situational: return L10n.text("Situational Memory")
        }
    }
}

struct LocalMemoryContext: Codable, Equatable, Hashable, Sendable {
    let project: String?
    let validThrough: Date?

    init?(project: String, validThrough: Date?) {
        let normalized = project.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty || validThrough != nil else { return nil }
        guard normalized.isEmpty || (2...30).contains(normalized.count), normalized.utf8.count <= 120,
              normalized.range(of: #"^[\p{L}\p{M}\p{N} _.-]*$"#, options: .regularExpression) != nil,
              validThrough?.timeIntervalSinceReferenceDate.isFinite != false else { return nil }
        self.project = normalized.isEmpty ? nil : normalized
        self.validThrough = validThrough
    }

    var isCurrent: Bool {
        validThrough.map { $0 >= Calendar.current.startOfDay(for: .now) } ?? true
    }
}

struct LocalMemoryRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let updatedAt: Date
    let revision: UUID
    // Optional keys keep v2.22 rows readable without touching their ciphertext.
    private let classification: LocalMemoryScope?
    private let learned: Bool?
    private let manuallyRevised: Bool?
    let context: LocalMemoryContext?
    var scope: LocalMemoryScope { classification ?? .privateOnly }
    var wasLearned: Bool { learned == true }
    var wasManuallyRevised: Bool { manuallyRevised == true }

    init(id: UUID = UUID(), text: String, updatedAt: Date = .now, revision: UUID = UUID(),
         scope: LocalMemoryScope = .privateOnly, learned: Bool = false, context: LocalMemoryContext? = nil,
         manuallyRevised: Bool = false) {
        self.id = id
        self.text = text
        self.updatedAt = updatedAt
        self.revision = revision
        classification = scope == .privateOnly ? nil : scope
        self.learned = learned ? true : nil
        self.context = context
        self.manuallyRevised = manuallyRevised ? true : nil
    }

    struct Identity: Hashable {
        let text: String
        let scope: LocalMemoryScope
        let context: LocalMemoryContext?
    }

    var identity: Identity { Identity(text: text, scope: scope, context: context) }
    var matchingText: String { context?.project.map { "「\($0)」 project · \(text)" } ?? text }

    static func normalized(_ text: String) throws -> String {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty else { throw LocalMemoryError.blank }
        guard normalized.count <= 160, normalized.utf8.count <= 768 else { throw LocalMemoryError.tooLong }
        return normalized
    }

    func matches(_ query: String) -> Bool {
        let needle = Self.searchText(query.trimmingCharacters(in: .whitespacesAndNewlines))
        return needle.isEmpty || Self.searchText(text).contains(needle)
    }

    static func searchText(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }
}

struct LocalMemorySnapshot: Codable, Equatable, Sendable {
    static let empty = LocalMemorySnapshot(revision: nil, items: [])
    let revision: UUID?
    let items: [LocalMemoryRecord]
}

enum LocalMemoryChange: Sendable {
    case add(String, scope: LocalMemoryScope = .privateOnly, context: LocalMemoryContext? = nil)
    case edit(UUID, String, scope: LocalMemoryScope? = nil, context: LocalMemoryContext? = nil)
    case learn(String, scope: LocalMemoryScope), delete(UUID), clear
    case tidy
}

actor LocalMemoryStore {
    static let shared = LocalMemoryStore(directory: FileManager.default.urls(for: .applicationSupportDirectory,
        in: .userDomainMask)[0].appendingPathComponent("NotesCopilot/Memory", isDirectory: true),
        key: { try LocalMemoryKeychain.key(create: $0) })

    private static let legacyFile = "v1.sealed"
    private static let databaseFile = "memory.sqlite3"
    private static let magic = Data("NCMEM".utf8)
    private static let legacyHeader = magic + Data([1])
    // A future header makes v2.19.1/v2.20.0 refuse both reads and writes.
    private static let cutoverHeader = magic + Data([2]) + Data("SQLITE".utf8)
    private static let preparedCutover = ".sqlite-cutover"
    private static let maxLegacySize = 256 * 1024
    private let directory: URL
    private let key: @Sendable (Bool) throws -> SymmetricKey

    #if NC_LOCAL_MEMORY_TEST
    enum Checkpoint { case importing, imported, fenced, mutating }
    private var checkpoint: (Checkpoint) throws -> Void = { _ in }

    func onMigration(_ checkpoint: @escaping @Sendable (Checkpoint) throws -> Void) {
        self.checkpoint = checkpoint
    }
    #endif

    init(directory: URL, key: @escaping @Sendable (Bool) throws -> SymmetricKey) {
        self.directory = directory
        self.key = key
    }

    func snapshot() throws -> LocalMemorySnapshot {
        try access(change: nil, expected: nil)
    }

    func commit(_ change: LocalMemoryChange, expected: UUID?) throws -> LocalMemorySnapshot {
        try access(change: change, expected: expected)
    }

    private func access(change: LocalMemoryChange?, expected: UUID?) throws -> LocalMemorySnapshot {
        guard let fd = try openDirectory(create: change != nil) else { return .empty }
        defer { close(fd) }
        let legacy = try memoryFile(Self.legacyFile, at: fd)
        let fence = legacy.flatMap { $0.starts(with: Self.cutoverHeader) ? $0 : nil }
        let existing = try checkDatabaseFiles(at: fd) ? openDatabase(at: fd) : nil
        if let database = existing, try database.hasSchema() {
            let key = try key(false)
            let metadata = try database.metadata(key: key)
            let bound: Data
            if let fence {
                bound = metadata.active && fence != Self.cutoverHeader
                    ? fence : try finishMigration(database, fence: fence, at: fd, key: key)
            } else {
                let current = try database.transaction { try database.contents(key: key) }
                let prepared = try metadata.active ? recoverPrepared(current, at: fd, key: key) : nil
                if let legacy {
                    // Until the legacy path is fenced, the last valid old commit wins.
                    let source = try decodeLegacy(legacy, key: key).snapshot
                    if metadata.active || source != current.snapshot {
                        try importSnapshot(source, database: database, replacing: metadata.identity, key: key)
                    }
                    bound = try finishMigration(database, fence: nil, at: fd, key: key)
                } else if let prepared {
                    try publishCutover(at: fd)
                    bound = prepared
                } else {
                    // The first SQLite preview could leave an empty provisional
                    // database before it attempted its first mutation.
                    guard current.snapshot == .empty else { throw LocalMemoryError.corrupt }
                    guard let change else { return .empty }
                    let first = try Self.firstSnapshot(change, expected: expected)
                    return try create(first, database: database, replacing: metadata.identity, at: fd, key: key)
                }
            }
            return try access(database, change: change, expected: expected, fence: bound, key: key)
        }

        guard fence == nil else { throw LocalMemoryError.corrupt }
        if let legacy {
            let source = try decodeLegacy(legacy)
            let database = try existing ?? openDatabase(at: fd)
            try importSnapshot(source.snapshot, database: database, replacing: nil, key: source.key)
            let bound = try finishMigration(database, fence: nil, at: fd, key: source.key)
            return try access(database, change: change, expected: expected, fence: bound, key: source.key)
        }
        guard let change else { return .empty }
        let first = try Self.firstSnapshot(change, expected: expected)
        let key = try key(true)
        return try create(first, database: existing ?? openDatabase(at: fd), replacing: nil, at: fd, key: key)
    }

    private func recoverPrepared(_ contents: LocalMemoryDatabase.Contents, at fd: Int32, key: SymmetricKey) throws -> Data {
        // Only a durable prepared marker for this committed first write
        // permits recovery without a published marker.
        guard let prepared = try memoryFile(Self.preparedCutover, at: fd) else { throw LocalMemoryError.corrupt }
        try Self.verifyCutover(prepared, identity: contents.metadata.identity, key: key)
        return prepared
    }

    private func access(_ database: LocalMemoryDatabase, change: LocalMemoryChange?, expected: UUID?,
                        fence: Data, key: SymmetricKey) throws -> LocalMemorySnapshot {
        try database.transaction(writing: change != nil) {
            let current = try database.contents(key: key)
            guard current.metadata.active else { throw LocalMemoryError.corrupt }
            try Self.verifyCutover(fence, identity: current.metadata.identity, key: key)
            guard let change else { return current.snapshot }
            let mutation = try Self.mutation(change, expected: expected, current: current.snapshot)
            let result = try database.apply(mutation, current: current, key: key)
            #if NC_LOCAL_MEMORY_TEST
            try checkpoint(.mutating)
            #endif
            return result
        }
    }

    private static func firstSnapshot(_ change: LocalMemoryChange, expected: UUID?) throws -> LocalMemorySnapshot {
        let mutation = try mutation(change, expected: expected, current: .empty)
        switch mutation {
        case .add(let record): return LocalMemorySnapshot(revision: UUID(), items: [record])
        case .clear: return LocalMemorySnapshot(revision: UUID(), items: [])
        case .edit, .delete, .tidy: throw LocalMemoryError.conflict
        }
    }

    private func create(_ first: LocalMemorySnapshot, database: LocalMemoryDatabase, replacing identity: UUID?,
                        at fd: Int32, key: SymmetricKey) throws -> LocalMemorySnapshot {
        try database.transaction(writing: true) {
            try database.seed(first, replacing: identity, active: true, key: key)
            let verified = try database.contents(key: key)
            guard verified.snapshot == first else { throw LocalMemoryError.corrupt }
            _ = try prepareCutover(identity: verified.metadata.identity, at: fd, key: key)
            #if NC_LOCAL_MEMORY_TEST
            try checkpoint(.importing)
            #endif
        }
        #if NC_LOCAL_MEMORY_TEST
        try checkpoint(.imported)
        #endif
        try publishCutover(at: fd)
        #if NC_LOCAL_MEMORY_TEST
        try checkpoint(.fenced)
        #endif
        // The first mutation and schema already committed together. Publishing
        // the fence requires no further SQLite write or lock acquisition.
        return first
    }

    private func finishMigration(_ database: LocalMemoryDatabase, fence: Data?,
                                 at fd: Int32, key: SymmetricKey) throws -> Data {
        let current = try database.transaction { try database.contents(key: key) }
        let bound: Data
        if let fence, fence != Self.cutoverHeader {
            try Self.verifyCutover(fence, identity: current.metadata.identity, key: key)
            guard fsync(fd) == 0 else { throw Self.writeError(errno) }
            bound = fence
        } else {
            bound = try prepareCutover(identity: current.metadata.identity, at: fd, key: key)
            try publishCutover(at: fd)
        }
        if !current.metadata.active {
            #if NC_LOCAL_MEMORY_TEST
            try checkpoint(.fenced)
            #endif
            try database.transaction(writing: true) {
                var verified = try database.contents(key: key)
                try Self.verifyCutover(bound, identity: verified.metadata.identity, key: key)
                verified.metadata.active = true
                try database.save(verified.metadata, key: key)
            }
        }
        return bound
    }

    private static func mutation(_ change: LocalMemoryChange, expected: UUID?,
                                 current: LocalMemorySnapshot) throws -> LocalMemoryDatabase.Mutation {
        guard current.revision == expected else { throw LocalMemoryError.conflict }
        let items = current.items
        switch change {
        case .add(let text, let scope, let context):
            guard items.count < 100 else { throw LocalMemoryError.full }
            let normalized = try LocalMemoryRecord.normalized(text)
            let record = LocalMemoryRecord(text: normalized, scope: scope, context: scope == .situational ? context : nil)
            guard !items.contains(where: { $0.identity == record.identity }) else { throw LocalMemoryError.duplicate }
            return .add(record)
        case .learn(let text, let scope):
            try Task.checkCancellation()
            guard scope != .privateOnly, LocalMemoryExtraction.statement(text) == text,
                  LocalMemoryExtraction.scope(of: text, model: scope) == scope else { throw LocalMemoryError.conflict }
            guard items.count < 100 else { throw LocalMemoryError.full }
            let normalized = try LocalMemoryRecord.normalized(text)
            guard !items.contains(where: {
                $0.text == normalized || ((!$0.wasLearned || $0.wasManuallyRevised) &&
                    Self.learningIdentity($0.text) == Self.learningIdentity(normalized))
            }) else {
                throw LocalMemoryError.duplicate
            }
            return .add(LocalMemoryRecord(text: normalized, scope: scope, learned: true,
                                          context: LocalMemoryExtraction.context(of: normalized, scope: scope)))
        case .edit(let id, let text, let scope, let context):
            guard let index = items.firstIndex(where: { $0.id == id }) else { throw LocalMemoryError.conflict }
            let normalized = try LocalMemoryRecord.normalized(text)
            let current = items[index]
            let category = scope ?? current.scope
            let contextual = category == .situational ? (scope == nil ? current.context : context) : nil
            let record = LocalMemoryRecord(id: id, text: normalized, scope: category, learned: current.wasLearned,
                                           context: contextual, manuallyRevised: current.wasLearned)
            if record.identity == current.identity { return .tidy([]) }
            guard !items.contains(where: { $0.id != id && $0.identity == record.identity }) else { throw LocalMemoryError.duplicate }
            return .edit(index, record)
        case .delete(let id):
            guard let index = items.firstIndex(where: { $0.id == id }) else { throw LocalMemoryError.conflict }
            return .delete(index)
        case .clear:
            return .clear
        case .tidy:
            try Task.checkCancellation()
            var seen: Set<LocalMemoryRecord.Identity> = []
            let remove = items.indices.reversed().filter { index in
                let item = items[index]
                guard item.wasLearned, !item.wasManuallyRevised, LocalMemoryExtraction.permitsRecall(item) else { return false }
                return !seen.insert(Self.learningKey(item)).inserted
            }
            return .tidy(Array(remove.reversed()))
        }
    }

    static func learningKey(_ item: LocalMemoryRecord) -> LocalMemoryRecord.Identity {
        .init(text: learningIdentity(item.text), scope: item.scope, context: item.context)
    }

    private static func learningIdentity(_ text: String) -> String {
        // Coalesce presentation-only duplicates without rewriting any item or
        // normalizing case, digits, negation, subjects, or internal punctuation.
        let prose = text.last.map { ".。".contains($0) } == true ? String(text.dropLast()) : text
        let spacing = prose.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let english = spacing.replacingOccurrences(of: #"^I (?:usually|generally) prefer\b"#,
                                                   with: "I usually prefer", options: .regularExpression)
        return english.replacingOccurrences(of: #"^我(?:通常|一般|平时|平常)(?=偏好|习惯)"#,
                                             with: "我通常", options: .regularExpression)
    }

    private func importSnapshot(_ snapshot: LocalMemorySnapshot, database: LocalMemoryDatabase,
                                replacing identity: UUID?, key: SymmetricKey) throws {
        try database.transaction(writing: true) {
            try database.seed(snapshot, replacing: identity, active: false, key: key)
            guard try database.contents(key: key).snapshot == snapshot else { throw LocalMemoryError.corrupt }
            #if NC_LOCAL_MEMORY_TEST
            try checkpoint(.importing)
            #endif
        }
        #if NC_LOCAL_MEMORY_TEST
        try checkpoint(.imported)
        #endif
    }

    private func checkDatabaseFiles(at fd: Int32) throws -> Bool {
        let exists = try privateFile(Self.databaseFile, at: fd) != nil
        let hasJournal = try privateFile(Self.databaseFile + "-journal", at: fd) != nil
        let hasWAL = try privateFile(Self.databaseFile + "-wal", at: fd) != nil
        let hasSHM = try privateFile(Self.databaseFile + "-shm", at: fd) != nil
        guard !hasWAL, !hasSHM, exists || !hasJournal else { throw LocalMemoryError.corrupt }
        return exists
    }

    private func openDatabase(at fd: Int32) throws -> LocalMemoryDatabase {
        if try privateFile(Self.databaseFile, at: fd) == nil {
            let file = openat(fd, Self.databaseFile, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Self.writeError(errno) }
            close(file)
        }
        // Use the canonical directory already checked and locked, including when
        // the system temporary path was reached through /var's symlink.
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { throw LocalMemoryError.readFailed }
        return try LocalMemoryDatabase(path: String(cString: path) + "/" + Self.databaseFile)
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        var parent = stat()
        if lstat(directory.deletingLastPathComponent().path, &parent) == 0 {
            guard parent.st_mode & S_IFMT == S_IFDIR else { throw LocalMemoryError.readFailed }
        } else if errno != ENOENT {
            throw LocalMemoryError.readFailed
        }
        if create {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
                    throw LocalMemoryError.diskFull
                }
                throw LocalMemoryError.writeFailed
            }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if !create, fd == -1, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalMemoryError.readFailed }
        var info = stat()
        var volume = statfs()
        // Lock the directory across the read/compare/replace, including other app instances.
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            throw LocalMemoryError.readFailed
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? LocalMemoryError.conflict : LocalMemoryError.readFailed
        }
        return fd
    }

    private func privateFile(_ name: String, at directoryFD: Int32) throws -> stat? {
        var info = stat()
        if fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw LocalMemoryError.readFailed
        }
        guard Self.isPrivateFile(info) else { throw LocalMemoryError.corrupt }
        return info
    }

    private static func isPrivateFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600
            && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private func memoryFile(_ file: String, at directoryFD: Int32) throws -> Data? {
        let fd = openat(directoryFD, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalMemoryError.readFailed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.isPrivateFile(info),
              info.st_size > Self.legacyHeader.count, info.st_size <= Self.maxLegacySize else {
            throw LocalMemoryError.corrupt
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            guard let bytes = try handle.read(upToCount: Self.maxLegacySize + 1),
                  bytes.count == Int(info.st_size), bytes.starts(with: Self.magic) else {
                throw LocalMemoryError.corrupt
            }
            return bytes
        } catch let error as LocalMemoryError {
            throw error
        } catch {
            throw LocalMemoryError.readFailed
        }
    }

    private func decodeLegacy(_ bytes: Data, key existingKey: SymmetricKey? = nil)
        throws -> (snapshot: LocalMemorySnapshot, key: SymmetricKey) {
        guard bytes.starts(with: Self.legacyHeader) else { throw LocalMemoryError.futureVersion }
        let encryptionKey = try existingKey ?? key(false)
        do {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(Self.legacyHeader.count))
            let payload = try AES.GCM.open(box, using: encryptionKey, authenticating: Self.legacyHeader)
            let snapshot = try JSONDecoder().decode(LocalMemorySnapshot.self, from: payload)
            guard snapshot.revision != nil else { throw LocalMemoryError.corrupt }
            try LocalMemoryDatabase.validate(snapshot.items)
            return (snapshot, encryptionKey)
        } catch {
            throw LocalMemoryError.corrupt
        }
    }

    private static func verifyCutover(_ bytes: Data, identity: UUID, key: SymmetricKey) throws {
        guard bytes.starts(with: cutoverHeader), bytes.count == cutoverHeader.count + 36 + 28 else {
            throw LocalMemoryError.corrupt
        }
        do {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(cutoverHeader.count))
            let decoded = try AES.GCM.open(box, using: key, authenticating: cutoverHeader)
            guard decoded == Data(identity.uuidString.utf8) else { throw LocalMemoryError.corrupt }
        } catch {
            throw LocalMemoryError.corrupt
        }
    }

    private func prepareCutover(identity: UUID, at directoryFD: Int32, key: SymmetricKey) throws -> Data {
        let sealed = try AES.GCM.seal(Data(identity.uuidString.utf8), using: key, authenticating: Self.cutoverHeader)
        guard let payload = sealed.combined else { throw LocalMemoryError.writeFailed }
        let bytes = Self.cutoverHeader + payload
        let temporary = Self.preparedCutover
        if try privateFile(temporary, at: directoryFD) != nil {
            guard unlinkat(directoryFD, temporary, 0) == 0 else { throw Self.writeError(errno) }
        }
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.writeError(errno) }
        var ready = false
        defer {
            close(fd)
            if !ready { unlinkat(directoryFD, temporary, 0) }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do { try handle.write(contentsOf: bytes) } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
                throw LocalMemoryError.diskFull
            }
            throw LocalMemoryError.writeFailed
        }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0, fsync(directoryFD) == 0 else {
            throw Self.writeError(errno)
        }
        ready = true
        return bytes
    }

    private func publishCutover(at directoryFD: Int32) throws {
        guard renameat(directoryFD, Self.preparedCutover, directoryFD, Self.legacyFile) == 0,
              fsync(directoryFD) == 0 else {
            throw Self.writeError(errno)
        }
    }

    private static func writeError(_ code: Int32) -> LocalMemoryError {
        code == ENOSPC || code == EDQUOT ? .diskFull : .writeFailed
    }
}

enum LocalMemoryKeychain {
    // Apple Development release builds do not have a provisioning profile for the
    // data protection keychain. Pin the file-based item to this app's code identity.
    static func key(create: Bool, keychain: SecKeychain? = nil,
                    account: String = "aes-gcm-v1") throws -> SymmetricKey {
        var destination = keychain
        if destination == nil {
            guard SecKeychainCopyDomainDefault(.user, &destination) == errSecSuccess else {
                throw LocalMemoryError.keyUnavailable
            }
        }
        guard let destination else { throw LocalMemoryError.keyUnavailable }
        var flags: SecKeychainStatus = 0
        guard SecKeychainGetStatus(destination, &flags) == errSecSuccess, flags & kSecUnlockStateStatus != 0 else {
            throw LocalMemoryError.keyUnavailable
        }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.notescopilot.app.memory",
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        var query = attributes
        query[kSecMatchSearchList as String] = [destination]
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound, create {
            if keychain == nil, !hasStableSigningIdentity() { throw LocalMemoryError.keyUnavailable }
            var trusted: SecTrustedApplication?
            var access: SecAccess?
            guard SecTrustedApplicationCreateFromPath(nil, &trusted) == errSecSuccess, let trusted,
                  SecAccessCreate("NotesCopilot Local Memory" as CFString, [trusted] as CFArray, &access) == errSecSuccess,
                  let access else { throw LocalMemoryError.keyUnavailable }
            let material = SymmetricKey(size: .bits256)
            var addition = attributes
            addition[kSecUseKeychain as String] = destination
            addition[kSecAttrAccess as String] = access
            addition[kSecValueData as String] = material.withUnsafeBytes { Data($0) }
            status = SecItemAdd(addition as CFDictionary, nil)
            if status == errSecSuccess { return material }
            if status == errSecDuplicateItem { status = SecItemCopyMatching(query as CFDictionary, &result) }
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw LocalMemoryError.keyUnavailable
        }
        return SymmetricKey(data: data)
    }

    private static func hasStableSigningIdentity() -> Bool {
        var running: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let details = info as? [String: Any], let team = details[kSecCodeInfoTeamIdentifier as String] as? String
        else { return false }
        return !team.isEmpty
    }
}
