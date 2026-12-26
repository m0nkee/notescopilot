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
                case .mutating: stage = "mutating"
                }
                if stage == mode || "fresh-\(stage)" == mode { _exit(77) }
                if mode == "fresh-hold", stage == "fenced" {
                    try Data().write(to: root.appendingPathComponent("ready"))
                    for _ in 0..<1000 {
                        if FileManager.default.fileExists(atPath: root.appendingPathComponent("resume").path) { return }
                        usleep(10_000)
                    }
                    throw LocalMemoryError.conflict
                }
            }
            if mode.hasPrefix("fresh-") {
                _ = try await store.commit(.add(text), expected: nil)
            } else {
                _ = try await store.snapshot()
            }
            return
        }
        try await fresh(root)
        try await interruptions(root)
        try await firstWrites(root)
        try await restoreBoundaries(root)
        try await migrationErrors(root)
        matching()
        print("SQLite memory: fresh install, row CRUD, integrity, locking, migration and interruption recovery passed")
    }

    private static func matching() {
        let project = LocalMemoryRecord(text: "蓝鲸项目：确认 ＰＲＪ４２ 的交货凭证。")
        let freight = LocalMemoryRecord(text: "运费计入星图采购单。")
        let generic = LocalMemoryRecord(text: "请检查这个项目计划，回复相关内容。")
        let filler = (0..<97).map { index in
            LocalMemoryRecord(text: "星磐编号 BZ\(1000 + index) · " + String(repeating: "审核零件装箱照片并逐一登记批次。", count: 8))
        }
        let items = [generic] + filler + [freight, project]
        precondition(items.count == 100 && items.allSatisfy { (try? LocalMemoryRecord.normalized($0.text)) == $0.text })
        let library = LocalMemoryMatching.Library(items)
        func rank(_ input: String, intent: String? = nil, skill: String? = nil) -> [LocalMemoryMatching.Suggestion] {
            library.suggest(selection: input, intent: intent, skill: skill)
        }
        let mixed = rank("交付凭证，核实 prj42；蓝鲸项目")
        precondition(mixed.map(\.id) == [project.id] && mixed.first?.terms.contains("prj42") == true)
        precondition(rank("蓝鲸项目").map(\.id) == [project.id])
        precondition(rank("星图采购；邮费怎么记？").map(\.id) == [freight.id])
        precondition(rank("请检查这个项目计划，回复相关内容。").isEmpty)
        precondition(rank("Please check the project and write a reply.").isEmpty)
        precondition(rank("检查北岸餐厅菜单").isEmpty)
        precondition(rank("编号 42").isEmpty)
        precondition(rank("请回复", intent: "PRJ42", skill: "星图采购").first?.source == .intent)
        precondition(rank("请回复", skill: "星图采购").first?.source == .skill)
        let proof = LocalMemoryRecord(text: "Please check the invoice for CX007.")
        precondition(LocalMemoryMatching.Library([proof]).suggest(selection: "ＩＮＶＯＩＣＩＮＧ on cx007",
            intent: nil, skill: nil).first?.id == proof.id)
        let repeated = (0..<6).map { LocalMemoryRecord(text: "蓝鲸项目 PRJ42 候选 \($0)") }
        precondition(LocalMemoryMatching.Library(repeated).suggest(selection: "蓝鲸项目 PRJ42", intent: nil, skill: nil)
            .map(\.id) == Array(repeated.prefix(3).map(\.id)))
        precondition(library.search("交付凭证  ＰＲＪ - ４２  蓝 鲸 项 目") == [project])
        precondition(library.search("冷链收据").isEmpty && library.search("please update this project").isEmpty)
        let exact = LocalMemoryRecord(text: "PRJ42")
        let literal = LocalMemoryRecord(text: "记录 PRJ42")
        precondition(LocalMemoryMatching.Library([literal, project, exact]).search("ｐｒｊ４２") == [exact, literal, project])

        let saved = LocalMemoryRecord(text: "请确认蓝鲸项目 PRJ42 的运费为 ¥120。")
        let near = "麻烦核实蓝鲸项目 PRJ42 的运费为 ¥120"
        func duplicate(_ text: String, excluding: UUID? = nil) -> LocalMemoryMatching.Duplicate? {
            LocalMemoryMatching.duplicate(of: text, in: [saved], excluding: excluding)
        }
        precondition(duplicate(saved.text)?.exact == true && duplicate(saved.text, excluding: saved.id) == nil)
        // A full stop after a Han character is optional. Currency and identifier spellings remain literal.
        let withPeriod = near + "。"
        precondition(duplicate(withPeriod)?.exact == false && duplicate(near) == nil)
        for (operand, changed) in [("¥120", "¥1200"), ("¥120", "$120"), ("PRJ42", "prj42"), ("PRJ42", "PRJ43"),
                                   ("蓝鲸项目", "蓝雁项目"), ("运费", "不含运费")] {
            precondition(duplicate(withPeriod.replacingOccurrences(of: operand, with: changed)) == nil,
                         "Material difference flagged: \(changed)")
        }
        for pair in [
            ("请确认版本 v1.2 已发布。", "麻烦核实版本 v1.3 已发布。"),
            ("请确认已到账。", "麻烦核实未到账。"),
            ("请确认代码 array[0]。", "麻烦核实代码 array[1]。"),
            ("请确认交接顺序甲乙。", "麻烦核实交接顺序乙甲。")
        ] {
            precondition(LocalMemoryMatching.duplicate(of: pair.1, in: [LocalMemoryRecord(text: pair.0)], excluding: nil) == nil)
        }
        let english = LocalMemoryRecord(text: "Please confirm the freight quote.")
        precondition(LocalMemoryMatching.duplicate(of: "Kindly confirm the freight quote",
            in: [english], excluding: nil)?.exact == false)
        let full = (0..<99).map { index in
            let prefix = "编号 LQ\(index) "
            return LocalMemoryRecord(text: prefix + String(String(repeating: "跨仓盘点回执核对归档", count: 18).prefix(160 - prefix.count)))
        } + [LocalMemoryRecord(text: project.text + String(repeating: "甲", count: 160 - project.text.count))]
        let clock = ContinuousClock()
        func measure(_ operation: () -> Int) -> String {
            let samples = (0..<31).map { _ in
                let start = clock.now
                let count = operation()
                let duration = start.duration(to: clock.now).components
                precondition(count > 0)
                return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1.0e15
            }.sorted()
            return String(format: "median %.2f ms, P95 %.2f ms", samples[15], samples[29])
        }
        let normal = measure {
            library.suggest(selection: "交付凭证，核实 prj42；蓝鲸项目", intent: "确认星图采购邮费", skill: "审核零件装箱照片").count
        }
        let search = measure { library.search("交付凭证  ＰＲＪ - ４２  蓝 鲸 项 目").count }
        let long = measure {
            LocalMemoryMatching.Library(full).suggest(selection: "PRJ42 " + String(repeating: "甲", count: 1_360),
                intent: String(repeating: "跨仓盘点回执", count: 42), skill: String(repeating: "核对归档", count: 85)).count
        }
        print("Memory matching · 100 snippets, 31 samples each · warm recall \(normal) · warm search \(search) · cold 160-character rows and long inputs \(long)")
    }

    private static func makeStore(_ directory: URL) -> LocalMemoryStore {
        LocalMemoryStore(directory: directory, key: { _ in key })
    }

    private static func db(_ directory: URL) -> URL { directory.appendingPathComponent("memory.sqlite3") }
    private static func old(_ directory: URL) -> URL { directory.appendingPathComponent("v1.sealed") }

    private static func fixtureChild(_ directory: URL, mode: String) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [directory.path, mode]
        try child.run()
        return child
    }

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
            let child = try fixtureChild(directory, mode: mode)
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

    private static func firstWrites(_ root: URL) async throws {
        let failure = root.appendingPathComponent("FreshRollback")
        let failedStore = makeStore(failure)
        await failedStore.onMigration { phase in
            if case .importing = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await failedStore.commit(.add(text), expected: nil) }
        try await expect(makeStore(failure).snapshot(), .empty)
        precondition(!FileManager.default.fileExists(atPath: old(failure).path))
        let blankDB = try sql(db(failure), "PRAGMA user_version; SELECT count(*) FROM sqlite_schema")
        precondition(blankDB == "0\n0")
        let clean = makeStore(failure)
        let first = try await clean.commit(.add(text), expected: nil)
        try await expect(makeStore(failure).snapshot(), first)

        for phase in ["importing", "imported", "fenced"] {
            let directory = root.appendingPathComponent("fresh-\(phase)")
            let child = try fixtureChild(directory, mode: "fresh-\(phase)")
            child.waitUntilExit()
            precondition(child.terminationStatus == 77)
            let store = makeStore(directory)
            precondition(FileManager.default.fileExists(atPath: old(directory).path) == (phase == "fenced"))
            if phase == "importing" {
                try await expect(store.snapshot(), .empty)
                _ = try await store.commit(.add(text), expected: nil)
            }
            let recovered = try await store.snapshot()
            precondition(recovered.items.map(\.text) == [text] && recovered.revision != nil)
            try await reject(.conflict) { try await store.commit(.add("stale first writer"), expected: nil) }
            try inspect(directory, records: recovered.items)
        }

        let oldWriter = root.appendingPathComponent("FreshThenLegacy")
        let interrupted = try fixtureChild(oldWriter, mode: "fresh-imported")
        interrupted.waitUntilExit()
        precondition(interrupted.terminationStatus == 77 && !FileManager.default.fileExists(atPath: old(oldWriter).path))
        try LegacyMemoryFixture.write(initial, to: oldWriter, key: key)
        try await expect(makeStore(oldWriter).snapshot(), initial)

        let racing = root.appendingPathComponent("RacingFirstWrite")
        let child = try fixtureChild(racing, mode: "fresh-hold")
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let ready = racing.appendingPathComponent("ready")
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(FileManager.default.fileExists(atPath: ready.path))
        try await reject(.conflict) { try await makeStore(racing).commit(.add("competing first writer"), expected: nil) }
        let lock = Process()
        lock.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        lock.arguments = ["-batch", "-bail", "-init", "/dev/null", db(racing).path]
        let commands = Pipe(), output = Pipe()
        lock.standardInput = commands
        lock.standardOutput = output
        try lock.run()
        defer {
            try? commands.fileHandleForWriting.close()
            lock.waitUntilExit()
        }
        try commands.fileHandleForWriting.write(contentsOf: Data("BEGIN IMMEDIATE;\n.shell echo held\n".utf8))
        precondition(output.fileHandleForReading.readData(ofLength: 5) == Data("held\n".utf8))
        try Data().write(to: racing.appendingPathComponent("resume"))
        child.waitUntilExit()
        precondition(child.terminationStatus == 0, "The first write tried to use SQLite after the fence")
        try commands.fileHandleForWriting.write(contentsOf: Data("ROLLBACK;\n.quit\n".utf8))
        lock.waitUntilExit()
        let reopened = try await makeStore(racing).snapshot()
        precondition(reopened.items.map(\.text) == [text])
        print("SQLite first write: rollback before fence, all interruption phases, legacy writer recovery and real post-fence contention passed")
    }

    private static func restoreBoundaries(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Restored")
        let foreign = root.appendingPathComponent("Foreign")
        try LegacyMemoryFixture.write(initial, to: directory, key: key)
        let store = makeStore(directory)
        try await expect(store.snapshot(), initial)
        let backup = try Data(contentsOf: db(directory))
        let bound = try Data(contentsOf: old(directory))
        let other = try await makeStore(foreign).commit(.add("Other library, same key"), expected: nil)
        let otherDB = try Data(contentsOf: db(foreign))
        try otherDB.write(to: db(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        try await reject(.corrupt) { try await store.commit(.clear, expected: other.revision) }
        let untouched = try Data(contentsOf: db(directory))
        let originalFence = try Data(contentsOf: old(directory))
        precondition(untouched == otherDB && originalFence == bound)
        try backup.write(to: db(directory))
        try FileManager.default.removeItem(at: old(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        precondition(FileManager.default.createFile(atPath: old(directory).path, contents: bound,
                                                    attributes: [.posixPermissions: 0o600]))
        try await expect(store.snapshot(), initial)

        let paired = root.appendingPathComponent("RestoredPair")
        try FileManager.default.copyItem(at: directory, to: paired)
        try await expect(makeStore(paired).snapshot(), initial)

        await store.onMigration { phase in
            if case .mutating = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await store.commit(.clear, expected: initial.revision) }
        try await expect(makeStore(directory).snapshot(), initial)
        let rebound = try Data(contentsOf: old(directory))
        precondition(rebound == bound, "A failed clear changed the fence")
        await store.onMigration { _ in }
        let cleared = try await store.commit(.clear, expected: initial.revision)
        try await expect(makeStore(directory).snapshot(), cleared)
        precondition(cleared.items.isEmpty)
        let last = try await store.commit(.add("Last entry"), expected: cleared.revision)
        let deleted = try await store.commit(.delete(last.items[0].id), expected: last.revision)
        try await expect(makeStore(directory).snapshot(), deleted)
        let count = try sql(db(directory), "PRAGMA integrity_check; SELECT count(*) FROM records")
        precondition(count == "ok\n0" && deleted.items.isEmpty)
        let afterDeletion = try Data(contentsOf: db(directory))
        let finalFence = try Data(contentsOf: old(directory))
        precondition(finalFence == bound, "Normal changes must write only SQLite")

        // An older complete SQLite snapshot from the same library retains the
        // same identity. Its external restoration is outside SQLite's transactions.
        try backup.write(to: db(directory))
        try await expect(store.snapshot(), initial)
        try afterDeletion.write(to: db(directory))
        try await expect(store.snapshot(), deleted)

        // A marker written by the first SQLite preview is bound on first open.
        try Data("NCMEM\u{02}SQLITE".utf8).write(to: old(directory))
        try await expect(store.snapshot(), deleted)
        let upgradedFence = try Data(contentsOf: old(directory))
        precondition(upgradedFence.count == bound.count)
        try otherDB.write(to: db(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        print("SQLite restore boundary: foreign and missing fence rejected, consistent pair restored, clear rollback and last deletion passed")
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
