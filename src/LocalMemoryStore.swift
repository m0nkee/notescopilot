import CryptoKit
import Darwin
import Foundation
import Security

enum LocalMemoryError: LocalizedError, Equatable {
    case blank, tooLong, duplicate, full, conflict, keyUnavailable, corrupt, futureVersion, readFailed, writeFailed, diskFull

    var errorDescription: String? {
        switch self {
        case .blank: return L10n.text("Enter a memory snippet.")
        case .tooLong: return L10n.text("Use at most 160 characters and 768 UTF-8 bytes.")
        case .duplicate: return L10n.text("This snippet is already saved.")
        case .full: return L10n.text("The memory library already contains 100 snippets.")
        case .conflict: return L10n.text("Memory changed in another window. Review the latest version before saving.")
        case .keyUnavailable: return L10n.text("The local memory key is unavailable. Unlock the keychain and try again.")
        case .corrupt: return L10n.text("The encrypted memory file could not be verified.")
        case .futureVersion: return L10n.text("This memory file requires a newer NotesCopilot version.")
        case .readFailed: return L10n.text("Couldn’t read the private memory directory.")
        case .writeFailed: return L10n.text("Couldn’t save the encrypted memory file.")
        case .diskFull: return L10n.text("There’s no space to save the encrypted memory file.")
        }
    }
}

struct LocalMemoryRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let updatedAt: Date
    let revision: UUID

    init(id: UUID = UUID(), text: String, updatedAt: Date = .now, revision: UUID = UUID()) {
        self.id = id
        self.text = text
        self.updatedAt = updatedAt
        self.revision = revision
    }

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

    private static func searchText(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }
}

struct LocalMemorySnapshot: Codable, Equatable, Sendable {
    static let empty = LocalMemorySnapshot(revision: nil, items: [])
    let revision: UUID?
    let items: [LocalMemoryRecord]
}

enum LocalMemoryChange: Sendable {
    case add(String), edit(UUID, String), delete(UUID), clear
}

actor LocalMemoryStore {
    static let shared = LocalMemoryStore(directory: FileManager.default.urls(for: .applicationSupportDirectory,
        in: .userDomainMask)[0].appendingPathComponent("NotesCopilot/Memory", isDirectory: true),
        key: { try LocalMemoryKeychain.key(create: $0) })

    private static let file = "v1.sealed"
    // Authenticate the format header along with the payload.
    private static let magic = Data("NCMEM".utf8)
    private static let header = magic + Data([1])
    private static let maxSize = 256 * 1024
    private let directory: URL
    private let key: @Sendable (Bool) throws -> SymmetricKey

    init(directory: URL, key: @escaping @Sendable (Bool) throws -> SymmetricKey) {
        self.directory = directory
        self.key = key
    }

    func snapshot() throws -> LocalMemorySnapshot {
        guard let directoryFD = try openDirectory(create: false) else { return .empty }
        defer { close(directoryFD) }
        return try read(directoryFD).snapshot
    }

    func commit(_ change: LocalMemoryChange, expected: UUID?) throws -> LocalMemorySnapshot {
        guard let directoryFD = try openDirectory(create: true) else { throw LocalMemoryError.writeFailed }
        defer { close(directoryFD) }
        let current = try read(directoryFD)
        guard current.snapshot.revision == expected else { throw LocalMemoryError.conflict }
        var items = current.snapshot.items
        switch change {
        case .add(let text):
            guard items.count < 100 else { throw LocalMemoryError.full }
            let normalized = try LocalMemoryRecord.normalized(text)
            guard !items.contains(where: { $0.text == normalized }) else { throw LocalMemoryError.duplicate }
            items.insert(LocalMemoryRecord(text: normalized), at: 0)
        case .edit(let id, let text):
            guard let index = items.firstIndex(where: { $0.id == id }) else { throw LocalMemoryError.conflict }
            let normalized = try LocalMemoryRecord.normalized(text)
            guard !items.contains(where: { $0.id != id && $0.text == normalized }) else { throw LocalMemoryError.duplicate }
            items.remove(at: index)
            items.insert(LocalMemoryRecord(id: id, text: normalized), at: 0)
        case .delete(let id):
            guard let index = items.firstIndex(where: { $0.id == id }) else { throw LocalMemoryError.conflict }
            items.remove(at: index)
        case .clear:
            items.removeAll()
        }
        let next = LocalMemorySnapshot(revision: UUID(), items: items)
        let encryptionKey = try current.key ?? key(true)
        let payload = try JSONEncoder().encode(next)
        let sealed = try AES.GCM.seal(payload, using: encryptionKey, authenticating: Self.header)
        guard let bytes = sealed.combined else { throw LocalMemoryError.writeFailed }
        try write(Self.header + bytes, at: directoryFD)
        return next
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

    private func read(_ directoryFD: Int32) throws -> (snapshot: LocalMemorySnapshot, key: SymmetricKey?) {
        let fd = openat(directoryFD, Self.file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1, errno == ENOENT { return (.empty, nil) }
        guard fd >= 0 else { throw LocalMemoryError.readFailed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size > Self.header.count, info.st_size <= Self.maxSize else { throw LocalMemoryError.corrupt }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: Self.maxSize + 1),
              bytes.count == Int(info.st_size), bytes.starts(with: Self.magic) else { throw LocalMemoryError.corrupt }
        guard bytes.starts(with: Self.header) else { throw LocalMemoryError.futureVersion }
        let encryptionKey = try key(false)
        do {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(Self.header.count))
            let payload = try AES.GCM.open(box, using: encryptionKey, authenticating: Self.header)
            let snapshot = try JSONDecoder().decode(LocalMemorySnapshot.self, from: payload)
            guard snapshot.revision != nil, snapshot.items.count <= 100,
                  Set(snapshot.items.map(\.id)).count == snapshot.items.count,
                  Set(snapshot.items.map(\.text)).count == snapshot.items.count,
                  try snapshot.items.allSatisfy({ try LocalMemoryRecord.normalized($0.text) == $0.text })
            else { throw LocalMemoryError.corrupt }
            return (snapshot, encryptionKey)
        } catch {
            throw LocalMemoryError.corrupt
        }
    }

    private func write(_ bytes: Data, at directoryFD: Int32) throws {
        guard bytes.count <= Self.maxSize else { throw LocalMemoryError.writeFailed }
        let temporary = ".sealed-\(UUID().uuidString)"
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.writeError(errno) }
        defer {
            close(fd)
            unlinkat(directoryFD, temporary, 0)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do { try handle.write(contentsOf: bytes) } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
                throw LocalMemoryError.diskFull
            }
            throw LocalMemoryError.writeFailed
        }
        guard fsync(fd) == 0, renameat(directoryFD, temporary, directoryFD, Self.file) == 0 else {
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
