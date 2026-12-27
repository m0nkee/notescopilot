import Foundation
import NaturalLanguage

actor LocalMemoryRecall {
    enum Reason: Equatable, Sendable {
        case global, keywords, semantic, mixed

        var title: String {
            switch self {
            case .global: return L10n.text("Global Preference")
            case .keywords: return L10n.text("Keyword Match")
            case .semantic: return L10n.text("On-device Semantic Match")
            case .mixed: return L10n.text("Keyword + Semantic Match")
            }
        }
    }

    struct Match: Sendable {
        let record: LocalMemoryRecord
        let reason: Reason
    }

    private struct Vector {
        let language: NLLanguage
        let values: [Double]

        func similarity(to other: Self) -> Double {
            guard language == other.language, values.count == other.values.count else { return 0 }
            return zip(values, other.values).reduce(0) { $0 + $1.0 * $1.1 }
        }
    }

    private lazy var models = Self.embeddingModels()
    private var vectors: [UUID: Vector] = [:]
    private var evaluated: Set<UUID> = []
    private var revision: UUID?
    private var library: LocalMemoryMatching.Library?

    private static func embeddingModels() -> [NLLanguage: NLEmbedding] {
        [.english, .simplifiedChinese].reduce(into: [:]) { models, language in
            models[language] = NLEmbedding.sentenceEmbedding(for: language)
        }
    }

    func supportedLanguages() -> [String] { models.keys.map(\.rawValue).sorted() }

    func clear() {
        vectors.removeAll()
        evaluated.removeAll()
        revision = nil
        library = nil
    }

    private func vector(_ raw: String) -> Vector? {
        let text = String(raw.prefix(320))
        guard text.filter(\.isLetter).count >= 4 else { return nil }
        let containsHan = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let language: NLLanguage = containsHan ? .simplifiedChinese : .english
        guard let values = models[language]?.vector(for: text) else { return nil }
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard norm > 0, norm.isFinite else { return nil }
        return Vector(language: language, values: values.map { $0 / norm })
    }

    func matches(_ snapshot: LocalMemorySnapshot, intent: String, source: String) -> [Match] {
        guard !Task.isCancelled else { return [] }
        let records = snapshot.items.filter { $0.scope != .privateOnly }
        guard !records.isEmpty else { clear(); return [] }
        let source = String(source.prefix(1600))
        let intent = String(intent.prefix(600))
        if revision != snapshot.revision || library == nil {
            clear()
            revision = snapshot.revision
            library = LocalMemoryMatching.Library(records)
        }
        guard let library else { return [] }
        let compatible = records.filter { library.compatible($0, intent: intent, selection: source) }
        let lexical = library.suggest(selection: source, intent: intent, skill: nil).filter { suggestion in
            library.hasTopic(suggestion.source == .selection ? source : intent)
        }
        let lexicalIDs = Set(lexical.map(\.id))
        let queryTexts = library.switchesProject(intent: intent, source: source) ? [intent] : [intent, source]
        let queries = queryTexts.compactMap { text in vector(text).map { (text, $0) } }
        var candidates: [(match: Match, score: Double)] = []
        for record in compatible where record.scope == .situational {
            guard !Task.isCancelled else { return [] }
            let keyword = lexicalIDs.contains(record.id)
            let grounded = queries.filter { library.semanticGrounding(record, query: $0.0) }
            if !grounded.isEmpty, evaluated.insert(record.revision).inserted { vectors[record.revision] = vector(record.text) }
            let candidate = vectors[record.revision]
            let similarity = candidate.map { candidate in
                grounded.map { candidate.similarity(to: $0.1) }.max() ?? 0
            } ?? 0
            let chinese = candidate?.language == .simplifiedChinese
            // Apple's Chinese sentence scores cluster near one, even for some
            // unrelated questions about the same subject.
            guard keyword || similarity >= (chinese ? 0.975 : 0.78) else { continue }
            let reason: Reason = keyword ? (similarity >= (chinese ? 0.93 : 0.62) ? .mixed : .keywords) : .semantic
            candidates.append((Match(record: record, reason: reason), (keyword ? 1 : 0) + similarity))
        }
        candidates.sort { ($0.score, $0.match.record.updatedAt) > ($1.score, $1.match.record.updatedAt) }
        // Keep one slot for a relevant situation, and prefer a single global
        // preference when several may contradict one another.
        let global = compatible.first { $0.scope == .global }
        var selected = global.map { [Match(record: $0, reason: .global)] } ?? []
        for candidate in candidates where selected.count < 2 {
            let record = candidate.match.record
            let relations = LocalMemoryRelations(LocalMemoryRecord.searchText(record.text))
            guard selected.allSatisfy({ !relations.conflicts(with: LocalMemoryRelations(LocalMemoryRecord.searchText($0.record.text))) }) else { continue }
            selected.append(candidate.match)
        }
        return selected
    }
}
