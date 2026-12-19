import Foundation

// Offline test harness for synthetic or authorized public fixtures.
@main
enum EvaluateProofread {
    struct Example: Decodable {
        let id: String
        let original: String
        let target: String
    }
    struct Frame: Encodable {
        let end: Int
        let firstCorrect: Bool
        let shown: Bool
        let exact: Bool
        let boundary: Bool
        let eighthHan: Bool
        let engineMS: Double
        let selectionMS: Double
    }
    struct Result: Encodable {
        let id: String
        let wrong: Bool
        let frames: [Frame]
    }
    enum Mode: String { case whole, pauses, fallback }
    enum InvalidFixture: Error { case invalidRange, usage }

    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard (5...6).contains(args.count), let mode = Mode(rawValue: args[1]) else {
            print("evaluate-proofread whole|pauses|fallback MODEL INPUT_JSON OUTPUT_JSON [REPLAY_JSON]")
            throw InvalidFixture.usage
        }
        let pack = URL(fileURLWithPath: args[2])
        let engine = try LocalProofreader(pack: pack, digest: ProofreadDigest.sha256(pack.appendingPathComponent("manifest.json")))
        if mode == .fallback { await engine.setPressure(.warning, sequence: 1) }
        let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: URL(fileURLWithPath: args[3])))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try ProofreadFeedbackStore(directory: scratch)
        var results: [Result] = []
        var replay: [ProofreadReplayCase] = []
        for example in examples {
            var frames: [Frame] = []
            if mode != .pauses {
                let (frame, choices) = try await evaluate(example.original, offset: 0, original: example.original, target: example.target,
                                                         engine: engine, store: store, live: false, end: example.original.count,
                                                         boundary: true, eighthHan: false)
                frames.append(frame)
                if args.count == 6 {
                    replay.append(ProofreadFeedbackStore.replayCase(original: example.original, target: example.target,
                                                                   choices: ProofreadProtection.filter(choices, text: example.original, words: [])))
                }
            } else {
                var prefix = "", hanCount = 0
                for (index, character) in example.original.enumerated() {
                    prefix.append(character)
                    let end = index + 1
                    let han = ProofreadTokenizer.isHan(character)
                    if han { hanCount += 1 }
                    let boundary = end == example.original.count || character.unicodeScalars.contains(where: ProofreadSentence.terminators.contains)
                    guard han || boundary else { continue }
                    let length = prefix.utf16.count
                    let commit = NSRange(location: length - character.utf16.count, length: character.utf16.count)
                    let sample = ProofreadTextSample(cursor: length, length: length, offset: 0, text: prefix)
                    let sentence = ProofreadSentence.changed(in: sample, range: commit).last
                    let (frame, _) = try await evaluate(sentence?.text ?? "", offset: sentence?.offset ?? length,
                        original: example.original, target: example.target, engine: engine, store: store, live: true,
                        end: end, boundary: boundary, eighthHan: boundary || han && hanCount.isMultiple(of: 8))
                    frames.append(frame)
                }
            }
            results.append(.init(id: example.id, wrong: example.original != example.target, frames: frames))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(results).write(to: URL(fileURLWithPath: args[4]), options: .atomic)
        if args.count == 6 { try encoder.encode(replay).write(to: URL(fileURLWithPath: args[5]), options: .atomic) }
        print("\(mode.rawValue): \(results.count) examples, \(results.reduce(0) { $0 + $1.frames.count }) observations")
    }

    @MainActor static func evaluate(_ sentence: String, offset: Int, original: String, target: String,
                                    engine: LocalProofreader, store: ProofreadFeedbackStore, live: Bool,
                                    end: Int, boundary: Bool, eighthHan: Bool) async throws -> (Frame, [ProofreadEdit]) {
        let start = ProcessInfo.processInfo.systemUptime
        let raw: [ProofreadEdit]
        if sentence.isEmpty { raw = [] }
        else {
            #if NC_PROOFREAD_RANKING
            raw = try await engine.candidates(sentence, usage: live ? .live : .explicit)
            #else
            raw = try await engine.candidates(sentence)
            #endif
        }
        let predicted = ProcessInfo.processInfo.systemUptime
        let visible = try store.suggestions(raw, text: sentence, scope: "com.apple.TextEdit").map(\.0)
        let selected = ProcessInfo.processInfo.systemUptime
        let global = visible.map {
            ProofreadEdit(old: $0.old, new: $0.new, range: NSRange(location: $0.range.location + offset, length: $0.range.length),
                          confidence: $0.confidence, source: $0.source)
        }
        let gold = target as NSString
        let source = original as NSString
        let edited = NSMutableString(string: original)
        for edit in global.sorted(by: { $0.range.location > $1.range.location }) {
            guard Range(edit.range, in: original) != nil, source.substring(with: edit.range) == edit.old else {
                throw InvalidFixture.invalidRange
            }
            edited.replaceCharacters(in: edit.range, with: edit.new)
        }
        let firstCorrect = global.first.map {
            source.length == gold.length && $0.new.utf16.count == $0.range.length &&
                gold.substring(with: $0.range) == $0.new
        } ?? false
        return (.init(end: end, firstCorrect: firstCorrect, shown: !visible.isEmpty, exact: (edited as String) == target,
                      boundary: boundary, eighthHan: eighthHan, engineMS: (predicted - start) * 1000,
                      selectionMS: (selected - predicted) * 1000), raw)
    }
}
