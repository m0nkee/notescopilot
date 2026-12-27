import Foundation
import NaturalLanguage

actor LocalMemoryRecall {
    enum GlobalUse: Equatable, Sendable {
        case unrestricted, writing, skip
    }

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

    private static let shipping = try! NSRegularExpression(pattern:
        #"\b(?:ship(?:s|ments?|ping)?|deliver(?:y|ies)?|dispatch|logistics)\b|交运|交付|交割|交货|配送|发运|发货|到货|运送|物流"#,
        options: .caseInsensitive)
    private static let presentation = try! NSRegularExpression(pattern:
        #"\b(?:tables?|spreadsheet|grid|bullets?|numbered list|style|format(?:ting)?|layout|typography)\b|表格|数据表|网格|要点|分点|版式|排版|格式|样式|字体|对齐|缩进|行距|标点"#,
        options: .caseInsensitive)
    private static let presentationBoilerplate = try! NSRegularExpression(pattern:
        #"\b(?:unchanged|consistent|consistency|preserve|maintain)\b|保持|保留|沿用|一致|原有|原来|原样|不变"#,
        options: .caseInsensitive)
    // Shared content or purpose is useful across languages. Project names,
    // document formatting and a broad industry by themselves are insufficient.
    private static let topics = [shipping] + [
        #"\b(?:freight|postage|shipping costs?)\b|运费|邮费|物流费用"#,
        #"\b(?:risks?|bottlenecks?|delays?|blockers?|hazards?|early warnings?)\b|风险|隐患|预警|瓶颈|延期|延误|阻塞|受阻|滞后|拖延|无法按(?:约|时|期)"#,
        #"\b(?:milestones?|deadlines?|schedules?|ship date|delivery date)\b|节点|期限|日程|交付日期|发货日期|排期"#,
        #"\b(?:weekly|status report|progress report|progress update)\b|周报|周度|进度报告|进度汇报|汇报进度|工作进展"#,
        #"\b(?:notices?|announcements?|bulletins?|notifications?|alerts?)\b|通知|通告|公告|告示|通报|预警"#,
        #"\b(?:quot(?:e|ation|ations)|estimates?)\b|报价|估价"#,
        #"\b(?:invoic(?:e|es|ing)|reconciliation)\b|发票|对账|核销"#,
        #"\b(?:billing|payments?|paid)\b|付款|支付|账款|实付"#,
        #"\b(?:inventory|stock|warehous(?:e|ing)|packing list)\b|库存|仓储|库房|盘点|点货|装箱清单|核对箱内"#,
        #"\b(?:archiv(?:e|es|ing)|recordkeeping|record retention)\b|留存|保管|归档|存档"#,
        #"\b(?:warrant(?:y|ies)|returns?|refunds?)\b|保修|退货|退款"#,
        #"\b(?:conference rooms?|meeting rooms?|room reservations?)\b|会议室|会客室|预订场地"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let triggerActions = [
        #"\b(?:follow[ -]?up|track(?:ing)?|monitor(?:ing)?)\b|跟进|追踪|跟踪|监控|持续观察"#,
        #"\b(?:audit(?:ing)?|inspect(?:ing)?|verif(?:y|ying)|check(?:ing)?)\b|审查|审计|审核|核对|检查|核查"#,
        #"\b(?:plan(?:ning)?|schedul(?:e|ing))\b|规划|排定|排期|制定计划"#,
        #"\b(?:notifying|notify|send(?:ing)? (?:a |the )?(?:notice|alert))\b|发出通知|发通知|告知|通报|预警"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let writingGenres = [
        #"邮件|电邮|回信|\b(?:emails?|mails?|letters?)\b"#,
        #"周报|月报|日报|报告|汇报|更新简报|进度简报|\b(?:weekly|monthly|daily|progress|status)\s+(?:reports?|updates?|briefs?|briefings?)\b|\breports?\b"#,
        #"公告|通告|通知|通报|预警|\b(?:announcements?|notices?|bulletins?|notifications?|alerts?)\b"#,
        #"会议纪要|会议记录|会议议程|\b(?:meeting minutes|meeting agendas?)\b"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static func genres(_ text: String) -> Set<Int> {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Set(writingGenres.indices.filter { writingGenres[$0].firstMatch(in: text, range: range) != nil })
    }

    private struct Topic {
        let concepts: Set<Int>
        let terms: Set<String>
        let hasPresentation: Bool
        let actions: Set<Int>

        init(_ text: String) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            concepts = Set(topics.indices.filter { topics[$0].firstMatch(in: text, range: range) != nil })
            actions = Set(triggerActions.indices.filter { triggerActions[$0].firstMatch(in: text, range: range) != nil })
            hasPresentation = presentation.firstMatch(in: text, range: range) != nil
            var content = LocalMemorySignals.replacing(presentation, in: text, with: " ")
            if hasPresentation { content = LocalMemorySignals.replacing(presentationBoilerplate, in: content, with: " ") }
            terms = LocalMemoryMatching.topicTerms(LocalMemorySignals.replacing(shipping, in: content, with: " "))
        }

        func covers(_ condition: Self) -> Bool {
            guard condition.actions.isSubset(of: actions), condition.concepts.isSubset(of: concepts) else { return false }
            if condition.concepts.count >= 2 { return true }
            // One broad concept or a document type cannot establish the trigger.
            return !terms.isDisjoint(with: condition.terms)
        }
    }

    private struct Descriptor {
        let language: NLLanguage
        let content: String
        let topic: Topic
        let condition: Topic?

        init(_ text: String) {
            let body = LocalMemoryMatching.withoutProjectMentions(text)
            language = LocalMemoryRecall.language(body)
            content = body
            topic = Topic(body)
            condition = LocalMemorySignals.leadingCondition(in: body).map { Topic($0.premise) }
        }
    }

    private static func language(_ text: String) -> NLLanguage {
        text.range(of: #"\p{Han}"#, options: .regularExpression) != nil ? .simplifiedChinese : .english
    }

    private lazy var models = Self.embeddingModels()
    private var vectors: [UUID: Vector] = [:]
    private var evaluated: Set<UUID> = []
    private var revision: UUID?
    private var indexedDay: Date?
    private var library: LocalMemoryMatching.Library?
    private var descriptors: [UUID: Descriptor] = [:]
    private var queryVectors: [String: Vector] = [:]
    private var lastQuery: (intent: String, source: String, globals: GlobalUse, matches: [Match])?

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
        indexedDay = nil
        library = nil
        descriptors.removeAll()
        queryVectors.removeAll()
        lastQuery = nil
    }

    private func queryVector(_ raw: String) -> Vector? {
        let text = String(raw.prefix(320))
        if let cached = queryVectors[text] { return cached }
        guard let result = vector(text) else { return nil }
        if queryVectors.count >= 8 { queryVectors.removeAll() }
        queryVectors[text] = result
        return result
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

    func matches(_ snapshot: LocalMemorySnapshot, intent: String, source: String, globals: GlobalUse = .unrestricted) -> [Match] {
        guard !Task.isCancelled else { return [] }
        let source = String(source.prefix(1600))
        let intent = String(intent.prefix(600))
        let today = Calendar.current.startOfDay(for: .now)
        if revision != snapshot.revision || indexedDay != today || library == nil {
            clear()
            var seen: Set<LocalMemoryRecord.Identity> = []
            let records = snapshot.items.filter {
                LocalMemoryExtraction.permitsRecall($0) && $0.context?.isCurrent != false &&
                    (!$0.wasLearned || seen.insert(LocalMemoryStore.learningKey($0)).inserted)
            }
            revision = snapshot.revision
            indexedDay = today
            library = LocalMemoryMatching.Library(records, indexRelations: true)
            descriptors = Dictionary(uniqueKeysWithValues: records.filter { $0.scope == .situational }.map { record in
                (record.id, Descriptor(record.text))
            })
        }
        if let lastQuery, lastQuery.intent == intent, lastQuery.source == source, lastQuery.globals == globals { return lastQuery.matches }
        guard let library else { return [] }
        let evidence = library.automaticEvidence(intent: intent, source: source)
        // An exact project name establishes scope. Mask it for topic and
        // vector comparison so it cannot dominate the task body.
        let content = evidence.queries.map(LocalMemoryMatching.withoutProjectMentions)
        let topics = content.map(Topic.init)
        let languages = content.map(Self.language)
        var candidates: [(match: Match, score: Double)] = []
        let scenes = evidence.candidates.filter { $0.record.scope == .situational }.sorted {
            ($0.keywordQueries.isEmpty ? 0 : 1, $0.sharedSubjects.count, $0.record.updatedAt) >
                ($1.keywordQueries.isEmpty ? 0 : 1, $1.sharedSubjects.count, $1.record.updatedAt)
        }
        // Bound the first request's work for large, closely related libraries.
        // Other records continue to use lexical evidence until a later query.
        var newVectorBudget = 24
        for candidateEvidence in scenes {
            guard !Task.isCancelled else { return [] }
            let record = candidateEvidence.record
            guard let descriptor = descriptors[record.id] else { continue }
            let applicable = topics.indices.filter { index in
                guard let condition = descriptor.condition else { return true }
                // An explicit task topic takes precedence over a selected passage.
                if !topics[0].concepts.isEmpty { return topics[0].covers(condition) }
                return topics[index].covers(condition)
            }
            let topical = applicable.filter { index in
                !topics[index].terms.isDisjoint(with: descriptor.topic.terms) ||
                    topics[index].concepts.intersection(descriptor.topic.concepts).count >= 2
            }
            let anchoredTopics = topical.filter { index in
                candidateEvidence.sharedSubjects.contains(index) &&
                    topics[index].concepts.intersection(descriptor.topic.concepts).count >= 2
            }
            let bilingual = anchoredTopics.contains { languages[$0] != descriptor.language }
            let corroborated = anchoredTopics.contains { languages[$0] == descriptor.language }
            let keyword = bilingual || applicable.contains { index in
                candidateEvidence.keywordQueries.contains(index) &&
                    (!(topics[index].hasPresentation || descriptor.topic.hasPresentation) || topical.contains(index))
            }
            let grounded = topical.compactMap { index -> Vector? in
                guard candidateEvidence.semanticQueries.contains(index), content[index].count >= 6,
                      languages[index] == descriptor.language else { return nil }
                return queryVector(content[index])
            }
            if !grounded.isEmpty, newVectorBudget > 0, evaluated.insert(record.revision).inserted {
                newVectorBudget -= 1
                vectors[record.revision] = vector(descriptor.content)
            }
            let candidate = vectors[record.revision]
            let similarity = candidate.map { candidate in
                grounded.map { candidate.similarity(to: $0) }.max() ?? 0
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
        let taskGenres = Self.genres(LocalMemoryMatching.separateInlineMaterial(in: intent).task)
        let genres = taskGenres.isEmpty ? Self.genres(source) : taskGenres
        let global = evidence.candidates.first {
            guard $0.record.scope == .global, globals != .skip else { return false }
            let preference = Self.genres($0.record.text)
            return globals == .unrestricted || preference.isEmpty || !preference.isDisjoint(with: genres)
        }?.record
        var selected = global.map { [Match(record: $0, reason: .global)] } ?? []
        for candidate in candidates where selected.count < 2 {
            let record = candidate.match.record
            let relations = LocalMemoryRelations(LocalMemoryRecord.searchText(record.text))
            guard selected.allSatisfy({ !relations.conflicts(with: LocalMemoryRelations(LocalMemoryRecord.searchText($0.record.text))) }) else { continue }
            selected.append(candidate.match)
            break
        }
        lastQuery = (intent, source, globals, selected)
        return selected
    }
}
