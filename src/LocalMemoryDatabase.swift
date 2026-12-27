import CryptoKit
import Darwin
import Foundation
import SQLite3

// The SQLite schema contains ordering and ciphertext only. The authenticated
// manifest detects missing, added, reordered or substituted record versions.
final class LocalMemoryDatabase {
    struct Metadata: Codable {
        let identity: UUID
        var active: Bool
        var revision: UUID?
        var recordRevisions: [UUID]
    }

    struct Contents {
        var metadata: Metadata
        let positions: [Int64]
        let snapshot: LocalMemorySnapshot
    }

    enum Mutation {
        case add(LocalMemoryRecord), edit(Int, LocalMemoryRecord), delete(Int), clear, tidy([Int])
    }

    private enum Binding {
        case integer(Int64), blob(Data)
    }

    private static let applicationID = 0x4E434D45 // NCME
    private static let schemaVersion: Int64 = 2
    private static let metadataAAD = Data("NotesCopilot/Memory/SQLite/1/metadata".utf8)
    private static let recordSize = 2048
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let metadataSchema = """
        CREATE TABLE metadata (
            slot INTEGER PRIMARY KEY CHECK (slot = 1),
            sealed BLOB NOT NULL
        )
        """
    private static let recordsSchema = """
        CREATE TABLE records (
            position INTEGER PRIMARY KEY CHECK (position > 0),
            sealed BLOB NOT NULL
        )
        """
    private let db: OpaquePointer

    init(path: String) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Self.error(result, systemError: 0, writing: false)
        }
        db = handle
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 256 * 1024)
        try execute("PRAGMA trusted_schema=OFF")
        let journalMode = try query("PRAGMA journal_mode") { Self.string($0) }
        guard journalMode == ["delete"] else { throw LocalMemoryError.corrupt }
        try execute("PRAGMA temp_store=MEMORY")
        try execute("PRAGMA secure_delete=ON")
        try execute("PRAGMA synchronous=EXTRA")
        try execute("PRAGMA fullfsync=ON")
    }

    deinit { sqlite3_close(db) }

    func hasSchema() throws -> Bool {
        let version = try pragmaInteger("PRAGMA user_version")
        let application = try pragmaInteger("PRAGMA application_id")
        if application == Self.applicationID, version > Self.schemaVersion { throw LocalMemoryError.futureVersion }
        if application == 0, version == 0, try pragmaInteger("PRAGMA page_count") == 0 { return false }
        guard application == Self.applicationID, (1...Self.schemaVersion).contains(version) else { throw LocalMemoryError.corrupt }
        let schema = try query("SELECT sql FROM sqlite_schema ORDER BY name LIMIT 3") { Self.string($0) }
        guard schema == [Self.metadataSchema, Self.recordsSchema] else { throw LocalMemoryError.corrupt }
        return true
    }

    func transaction<T>(writing: Bool = false, _ body: () throws -> T) throws -> T {
        try execute(writing ? "BEGIN IMMEDIATE" : "BEGIN", writing: writing)
        do {
            let value = try body()
            try execute("COMMIT", writing: writing)
            return value
        } catch {
            try? execute("ROLLBACK", writing: writing)
            throw error
        }
    }

    func metadata(key: SymmetricKey) throws -> Metadata {
        let rows = try query("SELECT sealed FROM metadata LIMIT 2") { try Self.blob($0, maximum: 16_384) }
        guard rows.count == 1 else { throw LocalMemoryError.corrupt }
        let metadata: Metadata = try Self.unseal(rows[0], key: key, aad: Self.metadataAAD)
        guard metadata.recordRevisions.count <= 100,
              metadata.revision != nil || metadata.recordRevisions.isEmpty else { throw LocalMemoryError.corrupt }
        return metadata
    }

    func contents(key: SymmetricKey) throws -> Contents {
        let metadata = try metadata(key: key)
        let rows = try query("SELECT position, sealed FROM records ORDER BY position DESC LIMIT 101") { statement in
            let position = sqlite3_column_int64(statement, 0)
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER, position > 0 else {
                throw LocalMemoryError.corrupt
            }
            let bytes = try Self.blob(statement, column: 1, maximum: Self.recordSize + 28)
            let record: LocalMemoryRecord = try Self.unseal(bytes, key: key,
                aad: Self.recordAAD(metadata, position: position), padded: true)
            return (position, record)
        }
        let records = rows.map(\.1)
        guard records.map(\.revision) == metadata.recordRevisions,
              Set(rows.map(\.0)).count == rows.count else { throw LocalMemoryError.corrupt }
        try Self.validate(records)
        return Contents(metadata: metadata, positions: rows.map(\.0),
                        snapshot: LocalMemorySnapshot(revision: metadata.revision, items: records))
    }

    func seed(_ snapshot: LocalMemorySnapshot, replacing identity: UUID?, active: Bool, key: SymmetricKey) throws {
        if let identity {
            guard try metadata(key: key).identity == identity else { throw LocalMemoryError.conflict }
            try execute("DELETE FROM records", writing: true)
        } else {
            try execute("""
                \(Self.metadataSchema);
                \(Self.recordsSchema);
                PRAGMA application_id=\(Self.applicationID);
                PRAGMA user_version=1;
                """, writing: true)
        }
        let metadata = Metadata(identity: UUID(), active: active, revision: snapshot.revision,
                                recordRevisions: snapshot.items.map(\.revision))
        for (index, record) in snapshot.items.enumerated() {
            try insert(record, position: Int64(snapshot.items.count - index), metadata: metadata, key: key)
        }
        try save(metadata, key: key)
        try fenceForContext(snapshot.items)
    }

    func save(_ metadata: Metadata, key: SymmetricKey) throws {
        let bytes = try Self.seal(metadata, key: key, aad: Self.metadataAAD)
        try mutate("INSERT INTO metadata (slot, sealed) VALUES (1, ?) ON CONFLICT(slot) DO UPDATE SET sealed=excluded.sealed",
                   bindings: [.blob(bytes)])
    }

    func apply(_ mutation: Mutation, current: Contents, key: SymmetricKey) throws -> LocalMemorySnapshot {
        guard current.metadata.active else { throw LocalMemoryError.corrupt }
        var items = current.snapshot.items
        var metadata = current.metadata
        switch mutation {
        case .add(let record):
            try insert(record, position: try nextPosition(current), metadata: metadata, key: key)
            items.insert(record, at: 0)
        case .edit(let index, let record):
            let position = try nextPosition(current)
            let sealed = try Self.seal(record, key: key, aad: Self.recordAAD(metadata, position: position), padded: true)
            try mutate("UPDATE records SET position=?, sealed=? WHERE position=?",
                       bindings: [.integer(position), .blob(sealed), .integer(current.positions[index])])
            guard sqlite3_changes(db) == 1 else { throw LocalMemoryError.conflict }
            items.remove(at: index)
            items.insert(record, at: 0)
        case .delete(let index):
            try mutate("DELETE FROM records WHERE position=?", bindings: [.integer(current.positions[index])])
            guard sqlite3_changes(db) == 1 else { throw LocalMemoryError.conflict }
            items.remove(at: index)
        case .clear:
            try execute("DELETE FROM records", writing: true)
            items.removeAll()
        case .tidy(let indices):
            guard !indices.isEmpty else { return current.snapshot }
            for index in indices.reversed() {
                try mutate("DELETE FROM records WHERE position=?", bindings: [.integer(current.positions[index])])
                guard sqlite3_changes(db) == 1 else { throw LocalMemoryError.conflict }
                items.remove(at: index)
            }
        }
        let revision = UUID()
        metadata.revision = revision
        metadata.recordRevisions = items.map(\.revision)
        try save(metadata, key: key)
        try fenceForContext(items)
        return LocalMemorySnapshot(revision: revision, items: items)
    }

    static func validate(_ records: [LocalMemoryRecord]) throws {
        guard records.count <= 100,
              Set(records.map(\.id)).count == records.count,
              Set(records.map(\.identity)).count == records.count,
              records.allSatisfy({ record in
                  guard (try? LocalMemoryRecord.normalized(record.text)) == record.text else { return false }
                  guard let context = record.context else { return true }
                  return record.scope == .situational && LocalMemoryContext(project: context.project ?? "", validThrough: context.validThrough) == context
              }) else {
            throw LocalMemoryError.corrupt
        }
    }

    private func fenceForContext(_ items: [LocalMemoryRecord]) throws {
        if items.contains(where: { $0.context != nil }) || Set(items.map(\.text)).count != items.count {
            try execute("PRAGMA user_version=\(Self.schemaVersion)", writing: true)
        }
    }

    private func nextPosition(_ current: Contents) throws -> Int64 {
        let top = current.positions.first ?? 0
        guard top < Int64.max else { throw LocalMemoryError.writeFailed }
        return top + 1
    }

    private func insert(_ record: LocalMemoryRecord, position: Int64, metadata: Metadata, key: SymmetricKey) throws {
        let bytes = try Self.seal(record, key: key, aad: Self.recordAAD(metadata, position: position), padded: true)
        try mutate("INSERT INTO records (position, sealed) VALUES (?, ?)", bindings: [.integer(position), .blob(bytes)])
    }

    private static func recordAAD(_ metadata: Metadata, position: Int64) -> Data {
        Data("NotesCopilot/Memory/SQLite/1/record/\(metadata.identity.uuidString)/\(position)".utf8)
    }

    private static func seal<T: Encodable>(_ value: T, key: SymmetricKey, aad: Data, padded: Bool = false) throws -> Data {
        do {
            let encoded = try JSONEncoder().encode(value)
            var payload = encoded
            if padded {
                guard encoded.count <= recordSize - 2 else { throw LocalMemoryError.writeFailed }
                payload = Data([UInt8(encoded.count >> 8), UInt8(truncatingIfNeeded: encoded.count)])
                payload.append(encoded)
                payload.append(Data(count: recordSize - payload.count))
            }
            guard let combined = try AES.GCM.seal(payload, using: key, authenticating: aad).combined else {
                throw LocalMemoryError.writeFailed
            }
            return combined
        } catch {
            throw LocalMemoryError.writeFailed
        }
    }

    private static func unseal<T: Decodable>(_ bytes: Data, key: SymmetricKey, aad: Data,
                                              padded: Bool = false) throws -> T {
        do {
            let box = try AES.GCM.SealedBox(combined: bytes)
            let payload = try AES.GCM.open(box, using: key, authenticating: aad)
            if padded {
                guard payload.count == recordSize else { throw LocalMemoryError.corrupt }
                let size = Int(payload[0]) << 8 | Int(payload[1])
                guard size <= recordSize - 2 else { throw LocalMemoryError.corrupt }
                return try JSONDecoder().decode(T.self, from: payload[2..<(2 + size)])
            }
            return try JSONDecoder().decode(T.self, from: payload)
        } catch {
            throw LocalMemoryError.corrupt
        }
    }

    private static func blob(_ statement: OpaquePointer, column: Int32 = 0, maximum: Int) throws -> Data {
        let size = Int(sqlite3_column_bytes(statement, column))
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB, size > 0, size <= maximum,
              let data = sqlite3_column_blob(statement, column) else { throw LocalMemoryError.corrupt }
        return Data(bytes: data, count: size)
    }

    private static func string(_ statement: OpaquePointer) -> String? {
        sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }

    private func pragmaInteger(_ sql: String) throws -> Int64 {
        let rows = try query(sql) { sqlite3_column_int64($0, 0) }
        guard rows.count == 1 else { throw LocalMemoryError.corrupt }
        return rows[0]
    }

    private func execute(_ sql: String, writing: Bool = false) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil), writing: writing)
    }

    private func query<T>(_ sql: String, read: (OpaquePointer) throws -> T) throws -> [T] {
        try withStatement(sql, writing: false) { statement in
            var rows = [T]()
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                rows.append(try read(statement))
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw error(status, writing: false) }
            return rows
        }
    }

    private func mutate(_ sql: String, bindings: [Binding]) throws {
        try withStatement(sql, writing: true) { statement in
            for (index, binding) in bindings.enumerated() {
                let column = Int32(index + 1)
                switch binding {
                case .integer(let number):
                    try check(sqlite3_bind_int64(statement, column, number), writing: true)
                case .blob(let data):
                    try data.withUnsafeBytes {
                        try check(sqlite3_bind_blob(statement, column, $0.baseAddress, Int32($0.count), Self.transient),
                                  writing: true)
                    }
                }
            }
            let status = sqlite3_step(statement)
            guard status == SQLITE_DONE else { throw error(status, writing: true) }
        }
    }

    private func withStatement<T>(_ sql: String, writing: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), writing: writing)
        guard let statement else { throw LocalMemoryError.corrupt }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func check(_ status: Int32, writing: Bool) throws {
        guard status == SQLITE_OK else { throw error(status, writing: writing) }
    }

    private func error(_ status: Int32, writing: Bool) -> LocalMemoryError {
        let systemError = sqlite3_system_errno(db)
        if writing, status & 0xff == SQLITE_CANTOPEN, let path = sqlite3_db_filename(db, "main") {
            // Failure to create a rollback journal can surface as CANTOPEN
            // after the VFS has already checked for the missing journal.
            var volume = statfs()
            if statfs(path, &volume) == 0, volume.f_bavail == 0 { return .diskFull }
        }
        return Self.error(status, systemError: systemError, writing: writing)
    }

    private static func error(_ status: Int32, systemError: Int32, writing: Bool) -> LocalMemoryError {
        switch status & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED: return .conflict
        case SQLITE_FULL: return .diskFull
        case SQLITE_IOERR, SQLITE_CANTOPEN:
            if systemError == ENOSPC || systemError == EDQUOT { return .diskFull }
            return writing ? .writeFailed : .readFailed
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA, SQLITE_ERROR, SQLITE_TOOBIG: return .corrupt
        default: return writing ? .writeFailed : .readFailed
        }
    }
}
