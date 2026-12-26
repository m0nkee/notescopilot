import CryptoKit
import Darwin
import Foundation

@main
struct SQLiteMemoryFixture {
    private static let key = SymmetricKey(data: Data(repeating: 0x51, count: 32))
    private static let text = "青岚 secret-marker full-width ＡＢＣ and a synthetic label"
    private static let items = [
        LocalMemoryRecord(text: text, updatedAt: Date(timeIntervalSince1970: 1_700_000_000)),
        LocalMemoryRecord(text: "青岚 related materials", updatedAt: Date(timeIntervalSince1970: 1_600_000_000))
    ]
    private static let initial = LocalMemorySnapshot(revision: UUID(), items: items)

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let mode = CommandLine.arguments.dropFirst(2).first
        if let mode {
            let store = makeStore(root)
            await store.onMigration { checkpoint in
                let stage: String
                switch checkpoint {
                case .importing: stage = "importing"
                case .imported: stage = "imported"
                case .fenced: stage = "fenced"
                }
                if stage == mode { _exit(77) }
            }
            _ = try await store.snapshot()
            return
        }
        try await fresh(root)
        try await interruptions(root)
        try await migrationErrors(root)
        print("SQLite memory: fresh install, row CRUD, integrity, locking, migration and interruption recovery passed")
    }

    private static func makeStore(_ directory: URL) -> LocalMemoryStore {
        LocalMemoryStore(directory: directory, key: { _ in key })
    }

    private static func db(_ directory: URL) -> URL { directory.appendingPathComponent("memory.sqlite3") }
    private static func old(_ directory: URL) -> URL { directory.appendingPathComponent("v1.sealed") }

    private static func reject(_ expected: LocalMemoryError, _ action: () async throws -> LocalMemorySnapshot) async throws {
        do {
            _ = try await action()
            fatalError("Expected \(expected)")
        } catch let error as LocalMemoryError {
            precondition(error == expected, "Expected \(expected), got \(error)")
        }
    }

    private static func expect(_ actual: LocalMemorySnapshot, _ expected: LocalMemorySnapshot) {
        precondition(actual == expected, "Snapshot differs")
    }

    @discardableResult
    private static func sql(_ db: URL, _ statement: String) throws -> String {
        let cli = Process()
        cli.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        cli.arguments = ["-batch", "-bail", "-init", "/dev/null", db.path, statement]
        let output = Pipe()
        cli.standardOutput = output
        try cli.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        cli.waitUntilExit()
        precondition(cli.terminationStatus == 0, "sqlite3 command failed")
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func fresh(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Fresh")
        let store = makeStore(directory)
        try await expect(store.snapshot(), .empty)
        precondition(!FileManager.default.fileExists(atPath: directory.path))
        let first = try await store.commit(.add(text), expected: nil)
        let renewed = makeStore(directory)
        try await expect(renewed.snapshot(), first)
        let raced = await withTaskGroup(of: LocalMemorySnapshot?.self) { group in
            for writer in [store, renewed] {
                group.addTask { try? await writer.commit(.add("second row"), expected: first.revision) }
            }
            var winners = [LocalMemorySnapshot]()
            for await result in group { if let result { winners.append(result) } }
            return winners
        }
        precondition(raced.count == 1)
        let second = raced[0]
        let originalRow = try sql(db(directory), "SELECT hex(sealed) FROM records WHERE position=1")
        let edited = try await store.commit(.edit(second.items[0].id, "third wording"), expected: second.revision)
        precondition(edited.items.first?.id == second.items.first?.id)
        precondition(edited.items.first?.revision != second.items.first?.revision)
        let untouched = try sql(db(directory), "SELECT hex(sealed) FROM records WHERE position=1")
        precondition(originalRow == untouched, "An unrelated row was rewritten")
        try await reject(.conflict) { try await renewed.commit(.delete(second.items[0].id), expected: second.revision) }
        let deleted = try await store.commit(.delete(edited.items[0].id), expected: edited.revision)
        precondition(deleted.items.count == 1)
        let structure = try sql(db(directory), "PRAGMA integrity_check; PRAGMA application_id; PRAGMA user_version; PRAGMA journal_mode; SELECT count(*), length(sealed), typeof(sealed) FROM records;")
        print(structure)
        precondition(structure == "ok\n1313033541\n1\ndelete\n1|2076|blob")
        try inspect(directory, records: deleted.items)

        let lock = open(directory.path, O_RDONLY | O_DIRECTORY)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        try await reject(.conflict) { try await renewed.snapshot() }
        close(lock)

        let lockProcess = Process()
        lockProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        lockProcess.arguments = ["-batch", "-bail", "-init", "/dev/null", db(directory).path]
        let commands = Pipe(), output = Pipe()
        lockProcess.standardInput = commands
        lockProcess.standardOutput = output
        try lockProcess.run()
        defer {
            try? commands.fileHandleForWriting.close()
            lockProcess.waitUntilExit()
        }
        // A real rollback journal captures the original row while the transaction is open.
        try commands.fileHandleForWriting.write(contentsOf: Data("""
            BEGIN IMMEDIATE;
            UPDATE records SET sealed=zeroblob(length(sealed));
            .shell echo held
            """.appending("\n").utf8))
        precondition(output.fileHandleForReading.readData(ofLength: 5) == Data("held\n".utf8))
        precondition(FileManager.default.fileExists(atPath: db(directory).path + "-journal"))
        try inspect(directory, records: deleted.items)
        try await reject(.conflict) { try await renewed.commit(.clear, expected: deleted.revision) }
        try commands.fileHandleForWriting.write(contentsOf: Data("ROLLBACK;\n.quit\n".utf8))
        lockProcess.waitUntilExit()
        try await expect(renewed.snapshot(), deleted)

        chmod(db(directory).path, 0o644)
        try await reject(.corrupt) { try await renewed.snapshot() }
        chmod(db(directory).path, 0o600)
        try sql(db(directory), "PRAGMA user_version=42")
        try await reject(.futureVersion) { try await renewed.snapshot() }
        try sql(db(directory), "PRAGMA user_version=1")
        let encryptedBackup = try Data(contentsOf: db(directory))
        try sql(db(directory), "UPDATE records SET sealed=zeroblob(length(sealed))")
        try await reject(.corrupt) { try await renewed.snapshot() }
        try encryptedBackup.write(to: db(directory))
        try sql(db(directory), "DELETE FROM records")
        try await reject(.corrupt) { try await renewed.snapshot() }
        print("SQLite memory: rollback journal privacy, extended busy result, schema version and missing-row authentication passed")
    }

    private static func interruptions(_ root: URL) async throws {
        for mode in ["importing", "imported", "fenced"] {
            let directory = root.appendingPathComponent(mode)
            let store = makeStore(directory)
            try LegacyMemoryFixture.write(initial, to: directory, key: key)
            let original = try Data(contentsOf: old(directory))
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = [directory.path, mode]
            try child.run()
            child.waitUntilExit()
            precondition(child.terminationStatus == 77, "Missed interruption at \(mode)")
            try inspect(directory, records: items)
            let currentLegacy = try Data(contentsOf: old(directory))
            precondition((currentLegacy == original) == (mode != "fenced"))
            var latest = initial
            if mode == "imported" {
                // Simulate a legacy writer that acquired the shared directory lock after interruption.
                latest = LocalMemorySnapshot(revision: UUID(), items: [
                    LocalMemoryRecord(text: "Legacy process saved newer text"), items[0]
                ])
                try LegacyMemoryFixture.write(latest, to: directory, key: key)
            }
            try await expect(store.snapshot(), latest)
            try await expect(makeStore(directory).snapshot(), latest)
            let count = try sql(db(directory), "PRAGMA integrity_check; SELECT count(*) FROM records")
            precondition(count == "ok\n2")
            let cleared = try await store.commit(.clear, expected: latest.revision)
            try await expect(makeStore(directory).snapshot(), cleared)
            let empty = try sql(db(directory), "SELECT count(*) FROM records")
            precondition(empty == "0")

            let fence = try Data(contentsOf: old(directory))
            try original.write(to: old(directory))
            try await reject(.corrupt) { try await makeStore(directory).snapshot() }
            try fence.write(to: old(directory))
            try await expect(makeStore(directory).snapshot(), cleared)
            try FileManager.default.removeItem(at: db(directory))
            try await reject(.corrupt) { try await makeStore(directory).snapshot() }
            precondition(!FileManager.default.fileExists(atPath: db(directory).path))
        }
    }

    private static func migrationErrors(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Errors")
        try LegacyMemoryFixture.write(initial, to: directory, key: key)
        let original = try Data(contentsOf: old(directory))
        let denied = LocalMemoryStore(directory: directory, key: { _ in throw LocalMemoryError.keyUnavailable })
        let store = makeStore(directory)
        try await reject(.keyUnavailable) { try await denied.snapshot() }
        precondition(!FileManager.default.fileExists(atPath: db(directory).path))
        var future = original
        future[5] = 99
        try future.write(to: old(directory))
        try await reject(.futureVersion) { try await store.snapshot() }
        var corrupt = original
        corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: old(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        try original.write(to: old(directory))
        await store.onMigration { phase in
            if case .importing = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await store.snapshot() }
        let untouched = try Data(contentsOf: old(directory))
        precondition(untouched == original)
        let rolledBack = try sql(db(directory), "PRAGMA user_version; SELECT count(*) FROM sqlite_schema")
        precondition(rolledBack == "0\n0")
        let racing = await withTaskGroup(of: LocalMemorySnapshot?.self) { group in
            for _ in 0..<2 {
                group.addTask { try? await makeStore(directory).snapshot() }
            }
            var recovered = [LocalMemorySnapshot]()
            for await result in group { if let result { recovered.append(result) } }
            return recovered
        }
        precondition(!racing.isEmpty && racing.allSatisfy { $0 == initial })
        try await expect(makeStore(directory).snapshot(), initial)
        try await reject(.keyUnavailable) { try await denied.snapshot() }

        let clearedVault = root.appendingPathComponent("LegacyClear")
        let clearedBeforeMigration = LocalMemorySnapshot(revision: UUID(), items: [])
        try LegacyMemoryFixture.write(clearedBeforeMigration, to: clearedVault, key: key)
        try await expect(makeStore(clearedVault).snapshot(), clearedBeforeMigration)
        let count = try sql(db(clearedVault), "SELECT count(*) FROM records")
        precondition(count == "0")
    }

    private static func inspect(_ directory: URL, records: [LocalMemoryRecord]) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            precondition(!file.lastPathComponent.hasSuffix("-wal") && !file.lastPathComponent.hasSuffix("-shm"))
            let bytes = try Data(contentsOf: file)
            for record in records {
                for value in [record.text, record.id.uuidString, record.revision.uuidString] {
                    precondition(bytes.range(of: Data(value.utf8)) == nil, "Plaintext in \(file.lastPathComponent)")
                }
            }
        }
    }
}
