import Foundation
import SQLite3
import CryptoKit

struct ProofreadReplayCase: Codable {
    struct Choice: Codable {
        let confidence: Double
        let correct: Bool
    }
    let wrong: Bool
    let choices: [Choice]
    func first(at threshold: Double) -> Choice? { choices.first { $0.confidence >= threshold } }
}

// Accessed only on the main actor. The store never needs a window title, note ID or full draft.
@MainActor
final class ProofreadFeedbackStore {
    enum Vote: String { case accepted, falseAlarm, undone }
    struct Term: Identifiable {
        let id: Int
        let scope: String
        let phrase: String
        let old: String
        let new: String
        let kind: String
    }
    enum StoreError: Error { case sqlite, invalid }
    static var standard: ProofreadFeedbackStore? = {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try? ProofreadFeedbackStore(directory: root.appendingPathComponent("NotesCopilot/Proofreading", isDirectory: true))
    }()
    nonisolated static let initialThreshold = 0.88
    private var db: OpaquePointer?
    private var key: SymmetricKey!
    private let model: String

    init(directory: URL, model: String = Bundle.main.object(forInfoDictionaryKey: "NCProofreadModelRevision") as? String
             ?? LocalProofreader.revision) throws {
        self.model = model
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("feedback.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw StoreError.sqlite }
        sqlite3_busy_timeout(db, 500)
        guard sqlite3_exec(db, """
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS votes(id TEXT PRIMARY KEY, scope TEXT, model TEXT, feature TEXT,
              sentence_hash TEXT, category TEXT, vote TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS terms(id INTEGER PRIMARY KEY, scope TEXT NOT NULL, kind TEXT NOT NULL,
              phrase TEXT NOT NULL, old TEXT NOT NULL, new TEXT NOT NULL, UNIQUE(scope,kind,phrase,old,new));
            CREATE TABLE IF NOT EXISTS examples(id INTEGER PRIMARY KEY, scope TEXT, model TEXT, original TEXT,
              target TEXT, sentence_hash TEXT, replay TEXT NOT NULL, UNIQUE(scope,model,sentence_hash));
            CREATE TABLE IF NOT EXISTS policy(scope TEXT, model TEXT, threshold REAL, previous REAL,
              watermark INTEGER, version INTEGER, PRIMARY KEY(scope,model));
            """, nil, nil, nil) == SQLITE_OK else { throw StoreError.sqlite }
        // INSERT OR IGNORE keeps concurrent first launches on the same key.
        let seed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        try exec("INSERT OR IGNORE INTO meta VALUES('key',?)", [seed])
        guard let s = try rows("SELECT v FROM meta WHERE k='key'").first?.first,
              let data = Data(base64Encoded: s), data.count == 32 else { throw StoreError.invalid }
        key = SymmetricKey(data: data)
    }
    deinit { sqlite3_close(db) }

    private func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw StoreError.sqlite }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), a, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw StoreError.sqlite }
        }
        var result: [[String]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                result.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            default: throw StoreError.sqlite
            }
        }
    }
    private func exec(_ sql: String, _ args: [String] = []) throws { _ = try rows(sql, args) }
    private func hash(_ fields: String...) -> String {
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: key)).base64EncodedString()
    }
    func vote(_ vote: Vote, id: UUID, scope: String, text: String, edit: ProofreadEdit) throws {
        let feature = hash(edit.phrase(in: text), edit.old, edit.new)
        try exec("""
            INSERT INTO votes VALUES(?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET vote=excluded.vote
            WHERE votes.scope=excluded.scope AND votes.feature=excluded.feature AND votes.vote='accepted'
              AND excluded.vote IN ('falseAlarm','undone')
            """, [id.uuidString, scope, model, feature, hash(text), edit.source, vote.rawValue])
    }

    func terms(scope: String? = nil) throws -> [Term] {
        let sql = "SELECT id,scope,phrase,old,new,kind FROM terms"
        return try rows(sql + (scope == nil ? "" : " WHERE scope=? OR scope='*'") + " ORDER BY id", scope.map { [$0] } ?? []).map {
            Term(id: Int($0[0])!, scope: $0[1], phrase: $0[2], old: $0[3], new: $0[4], kind: $0[5])
        }
    }
    func saveTerm(scope: String, phrase: String, edit: ProofreadEdit? = nil) throws {
        guard !scope.isEmpty, (1...32).contains(phrase.count), !phrase.contains(where: \.isNewline) else { throw StoreError.invalid }
        if let edit { guard scope != "*", phrase.contains(edit.old) else { throw StoreError.invalid } }
        try exec("INSERT OR IGNORE INTO terms(scope,kind,phrase,old,new) VALUES(?,?,?,?,?)",
                 [scope, edit == nil ? "protect" : "auto", phrase, edit?.old ?? "", edit?.new ?? ""])
    }
    func removeTerm(_ id: Int) throws { try exec("DELETE FROM terms WHERE id=?", [String(id)]) }
    func recordedExamples() throws -> [(Int, String)] {
        try rows("SELECT id,original FROM examples ORDER BY id").map { (Int($0[0])!, $0[1]) }
    }
    func removeExample(_ id: Int) throws { try exec("DELETE FROM examples WHERE id=?", [String(id)]) }
    func saveExample(scope: String, original: String, target: String, choices: [ProofreadEdit]) throws {
        guard (1...160).contains(original.count), (1...160).contains(target.count) else { throw StoreError.invalid }
        let replay = Self.replayCase(original: original, target: target, choices: choices)
        let encoded = String(decoding: try JSONEncoder().encode(replay), as: UTF8.self)
        try exec("INSERT OR REPLACE INTO examples(scope,model,original,target,sentence_hash,replay) VALUES(?,?,?,?,?,?)",
                 [scope, model, original, target, hash(original), encoded])
    }
    static func replayCase(original: String, target: String, choices: [ProofreadEdit]) -> ProofreadReplayCase {
        let changes = choices.map { edit in
            // Check whether accepting this single suggestion moves toward the independent gold text.
            let ns = target as NSString
            let correct = original.utf16.count == target.utf16.count && edit.new.utf16.count == edit.range.length
                && NSMaxRange(edit.range) <= ns.length && ns.substring(with: edit.range) == edit.new
            return ProofreadReplayCase.Choice(confidence: edit.confidence, correct: correct)
        }
        return ProofreadReplayCase(wrong: original != target, choices: changes)
    }
    func threshold(scope: String) throws -> Double {
        try rows("SELECT threshold FROM policy WHERE scope=? AND model=?", [scope, model]).first?.first.flatMap(Double.init) ?? Self.initialThreshold
    }
    func suggestions(_ candidates: [ProofreadEdit], text: String, scope: String) throws -> [(ProofreadEdit, Bool)] {
        let entries = try terms(scope: scope)
        let autos = entries.filter { $0.kind == "auto" && $0.scope == scope && text.contains($0.phrase) }.compactMap {
            ProofreadEdit.locate(old: $0.old, new: $0.new, sentence: text, confidence: 1, source: "保存的自动改法")
        }
        let limit = try threshold(scope: scope)
        let eligible = candidates.filter { $0.confidence >= limit }
        let safe = ProofreadProtection.filter(autos + eligible, text: text, words: entries.filter { $0.kind == "protect" }.map(\.phrase))
        var ranked: [(ProofreadEdit, Bool, Double)] = []
        var feedbackBlocked = 0, undoDecisive = 0
        for e in safe {
            let automatic = autos.contains(e)
            let feature = hash(e.phrase(in: text), e.old, e.new)
            let votes = try rows("""
                SELECT COALESCE(SUM(CASE WHEN vote='accepted' THEN 1 ELSE -1 END),0),
                       COALESCE(SUM(CASE WHEN vote='undone' THEN 1 ELSE 0 END),0)
                FROM votes WHERE scope=? AND model=? AND feature=?
                """, [scope, model, feature]).first ?? []
            let sum = votes.first.flatMap(Int.init) ?? 0
            if !automatic && sum < 0 {
                feedbackBlocked += 1
                if votes.count == 2, let undone = Int(votes[1]), sum + undone >= 0 { undoDecisive += 1 }
                continue
            }
            ranked.append((e, automatic, e.confidence + min(Double(sum) * 0.01, 0.09)))
        }
        ProofreadTrace.record("ranking", "\(scope) raw=\(candidates.count) threshold-passed=\(eligible.count) " +
            "after-protection=\(safe.count) feedback-blocked=\(feedbackBlocked) undo-decisive=\(undoDecisive) shown=\(ranked.count)")
        return ranked.sorted { a, b in a.1 != b.1 ? a.1 : a.2 > b.2 }.map { ($0.0, $0.1) }
    }

    struct Metrics: Equatable { var falseAlarms = 0, hits = 0 }
    static func replay(_ cases: [ProofreadReplayCase], at threshold: Double) -> Metrics {
        var m = Metrics()
        for item in cases {
            if let first = item.first(at: threshold) {
                if item.wrong && first.correct { m.hits += 1 }
                if !item.wrong { m.falseAlarms += 1 }
            }
        }
        return m
    }

    @discardableResult
    func updatePolicy(scope: String, frozen: [ProofreadReplayCase]) throws -> Bool {
        try exec("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? exec("ROLLBACK") } }
        let count = try rows("SELECT COUNT(*) FROM votes WHERE scope=? AND model=?", [scope, model]).first?.first.flatMap(Int.init) ?? 0
        let current = try rows("SELECT threshold,watermark FROM policy WHERE scope=? AND model=?", [scope, model]).first
        let old = current.flatMap { Double($0[0]) } ?? Self.initialThreshold
        let watermark = current.flatMap { Int($0[1]) } ?? 0
        guard count >= watermark + 30, frozen.contains(where: \.wrong), frozen.contains(where: { !$0.wrong }) else { return false }
        let personal = try rows("""
            SELECT replay FROM examples e WHERE e.scope=? AND e.model=? AND NOT EXISTS
            (SELECT 1 FROM votes v WHERE v.sentence_hash=e.sentence_hash)
            """, [scope, model]).map { try JSONDecoder().decode(ProofreadReplayCase.self, from: Data($0[0].utf8)) }
        guard !personal.isEmpty else { return false }
        let negatives = try rows("SELECT COUNT(*) FROM votes WHERE scope=? AND model=? AND vote!='accepted'", [scope, model]).first?.first.flatMap(Int.init) ?? 0
        let proposals = negatives * 2 >= count ? [0.90, 0.94, 0.97, 0.99] : [0.78, 0.80, 0.84, 0.90]
        let before = Self.replay(frozen, at: old), baseline = Self.replay(personal, at: old)
        let started = ProcessInfo.processInfo.systemUptime
        var best = old, bestFPR = before.falseAlarms
        for next in proposals {
            let m = Self.replay(frozen, at: next), p = Self.replay(personal, at: next)
            if m.falseAlarms < bestFPR && m.hits >= before.hits && p.falseAlarms <= baseline.falseAlarms && p.hits >= baseline.hits {
                best = next
                bestFPR = m.falseAlarms
            }
        }
        guard ProcessInfo.processInfo.systemUptime - started < 0.05 else { return false }
        try exec("""
            INSERT INTO policy VALUES(?,?,?,?,?,1) ON CONFLICT(scope,model) DO UPDATE SET
            previous=CASE WHEN threshold != excluded.threshold THEN threshold ELSE previous END,
            version=version+(threshold != excluded.threshold),threshold=excluded.threshold,watermark=excluded.watermark
            """, [scope, model, String(best), String(old), String(count)])
        try exec("COMMIT")
        committed = true
        return best != old
    }
    func rollback(scope: String) throws {
        try exec("UPDATE policy SET threshold=previous,previous=threshold,version=version+1 WHERE scope=? AND model=?", [scope, model])
    }
    func clear() throws {
        try exec("BEGIN IMMEDIATE")
        do {
            for table in ["votes", "terms", "examples", "policy"] { try exec("DELETE FROM " + table) }
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
}
