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

    // Only use bilingual terms across a shared literal project or identifier.
    // Broad terms alone must not link similarly worded work for two customers.
    private static let bilingualTopics = [
        #"\b(?:ship(?:ment|ping)?|deliver(?:y|ies)?|dispatch)\b|交运|交付|交割|配送|发运|发货"#,
        #"\b(?:freight|postage|shipping costs?)\b|运费|邮费|物流费用"#,
        #"\b(?:risks?|bottlenecks?|delays?|blockers?)\b|风险|隐患|瓶颈|延期|延误|阻塞"#,
        #"\b(?:milestones?|deadlines?|schedule|ship date|delivery date)\b|进度|节点|期限|日程|交付日期|发货日期"#,
        #"\b(?:weekly|status report|progress report)\b|周报|周度|进度报告"#,
        #"\b(?:quot(?:e|ation|ations)|estimates?)\b|报价|估价"#,
        #"\b(?:invoic(?:e|es|ing)|reconciliation)\b|发票|对账|核销"#,
        #"\b(?:billing|payments?|paid)\b|付款|支付|账款|实付"#,
        #"\b(?:inventory|stock|warehous(?:e|ing)|packing list)\b|库存|仓储|库房|盘点|点货|装箱清单|核对箱内"#,
        #"\b(?:retain|keep|archive|preserve)\b|留存|保管|归档|存档"#,
        #"\b(?:warrant(?:y|ies)|returns?|refunds?)\b|保修|退货|退款"#,
        #"\b(?:bullets?|numbered list|checklist)\b|要点|分点|清单"#,
        #"\b(?:tables?|spreadsheet|grid)\b|表格|数据表|网格"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static func topics(_ text: String) -> Set<Int> {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Set(bilingualTopics.indices.filter { bilingualTopics[$0].firstMatch(in: text, range: range) != nil })
    }

    private static func language(_ text: String) -> NLLanguage {
        text.range(of: #"\p{Han}"#, options: .regularExpression) != nil ? .simplifiedChinese : .english
    }

    private lazy var models = Self.embeddingModels()
    private var vectors: [UUID: Vector] = [:]
    private var evaluated: Set<UUID> = []
    private var revision: UUID?
    private var indexed: [UUID] = []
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
        indexed.removeAll()
        library = nil
    }

    private func vector(_ raw: String) -> Vector? {
        let text = String(raw.prefix(320))
        guard text.filter(\.isLetter).count >= 4 else { return nil }
        let language = Self.language(text)
        guard let values = models[language]?.vector(for: text) else { return nil }
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard norm > 0, norm.isFinite else { return nil }
        return Vector(language: language, values: values.map { $0 / norm })
    }

    func matches(_ snapshot: LocalMemorySnapshot, intent: String, source: String) -> [Match] {
        guard !Task.isCancelled else { return [] }
        var seen: Set<LocalMemoryRecord.Identity> = []
        let records = snapshot.items.filter {
            LocalMemoryExtraction.permitsRecall($0) && $0.context?.isCurrent != false &&
                (!$0.wasLearned || seen.insert(LocalMemoryStore.learningKey($0)).inserted)
        }
        guard !records.isEmpty else { clear(); return [] }
        let source = String(source.prefix(1600))
        let intent = String(intent.prefix(600))
        let currentRecordIDs = records.map(\.id)
        if revision != snapshot.revision || indexed != currentRecordIDs || library == nil {
            clear()
            revision = snapshot.revision
            indexed = currentRecordIDs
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
        let concepts = queryTexts.map { ($0, Self.language($0), Self.topics($0)) }
        var candidates: [(match: Match, score: Double)] = []
        for record in compatible where record.scope == .situational {
            guard !Task.isCancelled else { return [] }
            let language = Self.language(record.text)
            let candidateTopics = Self.topics(record.text)
            let anchoredTopics = concepts.filter { query, _, topics in
                topics.intersection(candidateTopics).count >= 2 && library.sharesSubject(record, query: query) &&
                    library.semanticGrounding(record, query: query)
            }
            let bilingual = anchoredTopics.contains { $0.1 != language }
            let corroborated = anchoredTopics.contains { $0.1 == language }
            let keyword = lexicalIDs.contains(record.id) || bilingual || queryTexts.contains {
                library.sharesFocusedTopic(record, query: $0)
            }
            let grounded = queries.filter { library.semanticGrounding(record, query: $0.0) }
            if !grounded.isEmpty, evaluated.insert(record.revision).inserted { vectors[record.revision] = vector(record.text) }
            let candidate = vectors[record.revision]
            let similarity = candidate.map { candidate in
                grounded.map { candidate.similarity(to: $0.1) }.max() ?? 0
            } ?? 0
            let chinese = candidate?.language == .simplifiedChinese
            // Apple's Chinese sentence scores cluster near one, even for some
            // unrelated questions about the same subject.
            let threshold = chinese ? (corroborated ? 0.93 : 0.975) : (corroborated ? 0.69 : 0.78)
            guard keyword || similarity >= threshold else { continue }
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
