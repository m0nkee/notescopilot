import Foundation

enum LocalMemoryMatching {
    enum Source: Int {
        case skill, selection, intent

        var title: String {
            switch self {
            case .skill: return L10n.text("Skill")
            case .selection: return L10n.text("Selected Text")
            case .intent: return L10n.text("This Request")
            }
        }
    }

    struct Suggestion: Equatable, Identifiable {
        let record: LocalMemoryRecord
        let source: Source
        let terms: [String]
        var id: UUID { record.id }
    }

    struct Duplicate: Equatable {
        let record: LocalMemoryRecord
        let proposal: String
        let exact: Bool
    }

    private static let genericChinese = try! NSRegularExpression(pattern:
        "能不能|怎么样|怎么办|有没有|什么时候|怎么|怎样|如何|何时|帮我|请问|请将|麻烦|帮忙|一下|这个|那个|这些|那些|这是|那是|我们|你们|他们|我的|你的|相关|内容|事情|信息|关于|针对|草拟|写作|回复|请求|生成|润色|处理|说明|希望|需要|建议|核实|确认|检查|查证|一并|统一|然后|请|的|把|就|也|并|吗|呢")
    private static let hanSpaces = try! NSRegularExpression(pattern: #"(?<=\p{Han})[\p{Zs}\t]+(?=\p{Han})"#)
    private static let genericHanTerms: Set<String> = [
        "项目", "工作", "检查", "确认", "核实", "时间", "要求", "问题", "使用", "简单", "简短", "具体", "完成", "文档", "文本",
        "产品", "客户", "计划", "好的", "谢谢", "您好", "可以", "详细", "更新", "修改", "结果", "版本", "进行", "这个", "一下",
        "当前", "实际", "情况", "一般", "正常", "提供", "文章", "参考", "尽快", "重点", "合理", "会议", "安排", "流程",
        "通知", "集合", "地点", "参加", "活动", "碰面", "准备", "大家"
    ]
    private static let genericWords: Set<String> = [
        "a", "an", "as", "at", "be", "by", "if", "in", "is", "it", "of", "on", "or", "so", "to", "up",
        "about", "also", "always", "and", "answer", "apply", "ask", "before", "brief", "can", "change", "check", "confirm",
        "concise", "could", "details", "document", "draft", "format", "from", "give", "have", "hello", "help", "here", "how", "inspect", "into",
        "keep", "kindly", "let", "like", "make", "message", "need", "next", "note", "notes", "only", "our", "outline", "output", "please",
        "project", "provide", "related", "reply", "request", "respond", "response", "review", "should", "some", "status", "step", "steps", "summary", "tell",
        "text", "than", "thank", "thanks", "that", "the", "their", "them", "then", "there", "these", "they", "this", "time", "update",
        "use", "using", "verify", "version", "want", "well", "what", "when", "where", "which", "will", "with",
        "work", "would", "write", "writing", "you", "your"
    ]
    private static let recallAliases = [
        ("交货", "交付"), ("运送", "配送"), ("邮费", "运费"), ("报价单", "报价"),
        ("发货日期", "发货日"), ("发货时间", "发货日")
    ]
    private static let wordAliases = [
        "shipments": "shipping", "shipment": "shipping", "invoicing": "invoice", "invoices": "invoice"
    ]
    private static let nearSegments = try! NSRegularExpression(pattern: #"\p{Han}+|[\p{L}\p{M}\p{N}&&[^\p{Han}]]+"#)
    private static let nearGlue = try! NSRegularExpression(pattern: "之后|之前|此后|随后|接着|一同|同时|记得|整理好|统一|再")
    private static let nearStop: Set<String> = ["after", "all", "also", "any", "and", "are", "both", "but", "for", "had",
        "has", "into", "just", "may", "must", "off", "onto", "out", "per", "than", "too", "upon", "via", "was", "were"]
    private static let codePunctuation = CharacterSet(charactersIn: "`[]{}<>=_*^&|\\")
    private static let standaloneProjectLabel = try! NSRegularExpression(pattern:
        #"(?m)^\h*(?:[【\[]?(?i:(?:current\s+)?project)[】\]]?\h*[:：]\h*[A-Za-z][\p{L}0-9_-]*(?:\h+[A-Za-z][\p{L}0-9_-]*){0,3}|(?:当前)?项目\h*[:：]\h*[「『“"]?[\p{Han}a-zA-Z0-9_-]{2,15}[」』”"]?)\h*(?=[。.!！?？;；\n]|$)"#)
    private static let projectConnectors = try! NSRegularExpression(pattern:
        #"^\s*(?:(?:为|给|替|在|向|对于|针对)\s+|(?:for|in|with)\s+(?:the\s+)?)|(?:\s+(?:for|in|with)(?:\s+the)?|[，,]\s*(?:为|给|替|在|向|对于|针对|仅限|只限|仅用于|适用于))\s*(?=[.。!！?？]*$)"#,
        options: .caseInsensitive)

    // Preserve punctuation between digits. Changing it can change a value.
    private static let clausePunctuation = try! NSRegularExpression(pattern: #"\s*(?:(?<!\d)[,:;、]|[,:;、](?!\d))\s*"#)
    private static let currencySpacing = try! NSRegularExpression(pattern: #"\s+(?=[$€£¥])|(?<=[$€£¥])\s+(?=[0-9])"#)
    private static let registerID = try! NSRegularExpression(pattern:
        #"(?:编号|型号|[单票批购]号)\s*[:,]?\s*([a-zA-Z]{1,12}-?[0-9]+[a-zA-Z0-9]*)(?![a-zA-Z0-9./@-])"#)
    private static let literalCase = try! NSRegularExpression(pattern: #"区分大小写|大小写敏感|原样|逐字|\bcase[- ]sensitive\b"#,
                                                            options: .caseInsensitive)
    private static let subjectHeading = #"^([\p{Han}]{2,14})\s*[:|]\s*"#
    private static let proseHeadingPipe = try! NSRegularExpression(pattern:
        #"^([\p{Han}]{2,14})\s*\|\s*(?=\p{Han}{2,}[^|]*[,;，；]\s*\p{Han})"#)
    private static let numberedObject = #"([a-zA-Z]{1,12}-[0-9]+[a-zA-Z0-9]*\s*的(?:(?![甲乙丙丁由])\p{Han}){1,12})"#
    private static let party = #"([甲乙丙丁]方)"#
    private static let action = #"((?:(?![甲乙丙丁由])\p{Han}){2,6})"#
    private static let voiceForms: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: subjectHeading + party + action + #"\s*"# + numberedObject + #"([。.！!]?)$"#),
         "$1:$4由$2$3$5"),
        (try! NSRegularExpression(pattern: subjectHeading + numberedObject + "由?" + party + action + #"([。.！!]?)$"#),
         "$1:$2由$3$4$5")
    ]

    /// Derived only from the currently open snapshot and shared by browsing and recall.
    struct Library {
        private let entries: [(record: LocalMemoryRecord, folded: String, profile: Profile,
                               relations: LocalMemoryRelations?, facts: LocalMemorySignals.ExplicitFacts?)]
        private let frequency: [Term: Int]
        private let projectLabels: [(String, NSRegularExpression)]

        init(_ records: [LocalMemoryRecord], indexRelations: Bool = false) {
            entries = records.map { record in
                let body = indexRelations ? LocalMemoryMatching.automaticBody(of: record) : record.matchingText
                var profile = Profile(body)
                if indexRelations, let project = record.context?.project {
                    profile.signals.includeProject(Self.projectKey(project))
                }
                return (record, LocalMemoryRecord.searchText(record.matchingText), profile,
                        indexRelations ? LocalMemoryRelations(LocalMemoryMatching.foldedText(body), checkingTransfers: true) : nil,
                        indexRelations ? LocalMemorySignals.ExplicitFacts(profile.folded) : nil)
            }
            let labels = Set(entries.flatMap { $0.profile.signals.projects })
                .union(records.compactMap { $0.context?.project.map(Self.projectKey) })
            projectLabels = labels.compactMap { label in
                let pattern = #"(?<![a-z0-9])"# + NSRegularExpression.escapedPattern(for: label) + #"(?![a-z0-9])"#
                return (try? NSRegularExpression(pattern: pattern)).map { (label, $0) }
            }
            var frequency: [Term: Int] = [:]
            for entry in entries {
                for term in entry.profile.terms { frequency[term, default: 0] += 1 }
            }
            self.frequency = frequency
        }

        private func queryProfile(_ text: String) -> Profile {
            var profile = Profile(text)
            profile.signals.recognizeProjectLabels(projectLabels, in: profile.folded)
            profile.signals = profile.signals.resolvingModelSubjects(in: entries.lazy.map { $0.profile.signals })
            return profile
        }

        func search(_ query: String) -> [LocalMemoryRecord] {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return entries.map(\.record) }
            let needle = LocalMemoryRecord.searchText(query)
            let profile = queryProfile(query)
            let relations = LocalMemoryRelations(profile.folded)
            var matches: [(record: LocalMemoryRecord, score: Int, order: Int)] = []
            for (order, entry) in entries.enumerated() {
                let score: Int
                if entry.folded == needle {
                    score = 100
                } else if entry.folded.contains(needle) {
                    score = 99
                } else if let match = evidence(in: entry.profile, for: profile, relations: relations) {
                    score = match.score
                } else {
                    continue
                }
                matches.append((entry.record, score, order))
            }
            return matches.sorted { ($0.score, -$0.order) > ($1.score, -$1.order) }.map(\.record)
        }

        func suggest(selection: String, intent: String?, skill: String?) -> [Suggestion] {
            let selected = queryProfile(selection)
            let selectedRelations = LocalMemoryRelations(selected.folded)
            let intent = intent.map(queryProfile)
            let explicitRelations = intent.map { LocalMemoryRelations($0.folded) }
            let changesProject = intent?.signals.changesProject(from: selected.signals) == true
            var queries: [(Source, Profile, LocalMemoryRelations)] = changesProject ? [] : [(.selection, selected, selectedRelations)]
            if let intent, let explicitRelations { queries.append((.intent, intent, explicitRelations)) }
            if let skill {
                let profile = queryProfile(skill)
                queries.append((.skill, profile, LocalMemoryRelations(profile.folded)))
            }
            var matches: [(suggestion: Suggestion, score: Int, directIntent: Bool, order: Int)] = []
            for (order, entry) in entries.enumerated() {
                if let intent {
                    let context = entry.profile.signals
                    if intent.signals.conflicts(with: context, fallback: selected.signals) { continue }
                    if changesProject, intent.signals.projects.isDisjoint(with: context.projects),
                       intent.signals.identifiers.isDisjoint(with: context.identifiers) { continue }
                }
                var cached: LocalMemoryRelations?
                func candidateRelations() -> LocalMemoryRelations {
                    if let relations = entry.relations { return relations }
                    if let cached { return cached }
                    let parsed = LocalMemoryRelations(entry.profile.folded)
                    cached = parsed
                    return parsed
                }
                var best: (source: Source, terms: [String], score: Int)?
                for (source, query, relations) in queries {
                    let fallback = source == .selection ? nil : (changesProject ? intent?.signals : selected.signals)
                    guard let match = evidence(in: entry.profile, for: query, relations: relations,
                                               fallback: fallback, candidateRelations: candidateRelations) else { continue }
                    if best?.source == .intent { continue }
                    if source != .intent, let best, (best.score, best.source.rawValue) >= (match.score, source.rawValue) { continue }
                    best = (source, match.terms, match.score)
                }
                if let best {
                    if best.source != .intent && explicitRelations?.conflicts(with: candidateRelations()) == true { continue }
                    if best.source != .selection && !changesProject && selectedRelations.conflicts(with: candidateRelations()) { continue }
                    matches.append((Suggestion(record: entry.record, source: best.source, terms: best.terms),
                                    best.score, best.source == .intent, order))
                }
            }
            return matches.sorted {
                if $0.directIntent != $1.directIntent { return $0.directIntent }
                return ($0.score, $0.suggestion.source.rawValue, -$0.order) > ($1.score, $1.suggestion.source.rawValue, -$1.order)
            }.prefix(3).map(\.suggestion)
        }

        private static func projectKey(_ project: String) -> String { LocalMemoryRecord.searchText(project).lowercased() }

        struct AutomaticEvidence {
            let record: LocalMemoryRecord
            var semanticQueries: Set<Int> = []
            var sharedSubjects: Set<Int> = []
            var keywordQueries: Set<Int> = []
        }

        func automaticEvidence(intent: String, source: String) -> (queries: [String], candidates: [AutomaticEvidence]) {
            let task = queryProfile(intent)
            let selection = queryProfile(source)
            let action = LocalMemoryMatching.foldedText(LocalMemoryMatching.separateInlineMaterial(in: intent).task)
            let taskRelations = LocalMemoryRelations(action, checkingTransfers: true)
            let taskFacts = LocalMemorySignals.ExplicitFacts(task.folded)
            let sourceRelations = LocalMemoryRelations(selection.folded)
            let switches = task.signals.changesProject(from: selection.signals)
            let restricted = LocalMemorySignals.hasSubstantiveRestriction(action)
            let requiresAction = !LocalMemoryRelations.isRuleInquiry(action) &&
                action.range(of: #"允许|必须|务必|可以|\b(?:allow|permit|must|required|always)\b"#,
                             options: .regularExpression) != nil
            let projects = task.signals.projects.isEmpty ? selection.signals.projects : task.signals.projects
            let queryProfiles = switches ? [task] : [task, selection]
            let queryTexts = switches ? [intent] : [intent, source]
            let lexical = Dictionary(uniqueKeysWithValues: suggest(selection: source, intent: intent, skill: nil).compactMap {
                let index = $0.source == .selection ? 1 : 0
                return hasTopic($0.source == .selection ? selection : task) ? ($0.id, index) : nil
            })
            var candidates: [AutomaticEvidence] = []
            for entry in entries {
                guard !Task.isCancelled else { return ([], []) }
                let record = entry.record
                let candidate = entry.profile
                let relations = entry.relations ?? LocalMemoryRelations(LocalMemoryMatching.foldedText(record.text), checkingTransfers: true)
                if let project = record.context?.project, !projects.contains(Self.projectKey(project)) { continue }
                if restricted && !candidate.signals.negative && !taskRelations.checksTransferRule(in: relations) { continue }
                if requiresAction && candidate.signals.negative && !task.signals.negative &&
                    !taskRelations.checksTransferRule(in: relations) { continue }
                guard !task.signals.conflicts(with: candidate.signals, fallback: selection.signals),
                      taskRelations.permitsAutomaticUse(of: relations),
                      !taskRelations.conflicts(with: relations), switches || !sourceRelations.conflicts(with: relations),
                      !LocalMemorySignals.explicitStyleConflict(action, candidate.folded) else { continue }
                if record.scope == .situational,
                   taskFacts.conflicts(with: entry.facts ?? LocalMemorySignals.ExplicitFacts(candidate.folded)) { continue }
                var available = AutomaticEvidence(record: record)
                if let index = lexical[record.id] { available.keywordQueries.insert(index) }
                if record.scope == .situational {
                    for (index, query) in queryProfiles.enumerated() where query.signals.negative == candidate.signals.negative {
                        let sharesSubject = !query.signals.projects.isDisjoint(with: candidate.signals.projects) ||
                            !query.signals.identifiers.isDisjoint(with: candidate.signals.identifiers) ||
                            record.context?.project.map { query.signals.projects.contains(Self.projectKey($0)) } == true
                        let sharedTerms = query.terms.intersection(candidate.terms)
                        if sharesSubject {
                            available.sharedSubjects.insert(index)
                            if sharedTerms.contains(where: { term in
                                term.text.count >= (term.han ? 2 : 4) && frequency[term, default: 0] <= 2 &&
                                    !query.signals.projects.contains { $0.contains(term.text) }
                            }) { available.keywordQueries.insert(index) }
                        }
                        let unscopedTopic = candidate.signals.projects.isEmpty && candidate.signals.identifiers.isEmpty &&
                            record.context?.project == nil && sharedTerms.contains { $0.text.count >= ($0.han ? 3 : 4) }
                        if sharesSubject || unscopedTopic { available.semanticQueries.insert(index) }
                    }
                }
                candidates.append(available)
            }
            return (queryTexts, candidates)
        }

        private func hasTopic(_ profile: Profile) -> Bool {
            let anchors = profile.signals.projects.union(profile.signals.identifiers)
            return profile.terms.contains { term in
                !anchors.contains { $0.contains(term.text) } && term.text.count >= (term.han ? (anchors.isEmpty ? 3 : 2) : 4)
            }
        }

        private func evidence(in snippet: Profile, for query: Profile, relations: LocalMemoryRelations,
                              fallback: LocalMemorySignals? = nil,
                              candidateRelations: (() -> LocalMemoryRelations)? = nil) -> (terms: [String], score: Int)? {
            guard !query.signals.conflicts(with: snippet.signals, fallback: fallback) else { return nil }
            let identifiers = query.signals.identifiers.intersection(snippet.signals.identifiers).sorted()
            let projects = query.signals.projects.intersection(snippet.signals.projects).sorted()
            let anchors = identifiers + projects
            let matchedVersion = !query.signals.versions.isDisjoint(with: snippet.signals.versions)
            let matchedEnvironment = !query.signals.environments.isDisjoint(with: snippet.signals.environments)
            let shared = snippet.terms.intersection(query.terms)
            let candidates = shared.sorted { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                let leftCount = frequency[lhs, default: 0]
                let rightCount = frequency[rhs, default: 0]
                if leftCount != rightCount { return leftCount < rightCount }
                return lhs.text < rhs.text
            }
            var focus: [Term] = []
            for term in candidates where !focus.contains(where: { $0.overlaps(term) }) {
                focus.append(term)
                if focus.count == 3 { break }
            }
            let focusScore = focus.reduce(0) { $0 + $1.weight }
            let anchorScore = (identifiers.isEmpty ? 0 : 7) + (projects.isEmpty ? 0 : 4)
                + (matchedVersion ? 3 : 0) + (matchedEnvironment ? 3 : 0)
            if query.terms.isEmpty, !anchors.isEmpty {
                return relations.conflicts(with: candidateRelations?() ?? LocalMemoryRelations(snippet.folded))
                    ? nil : (Array(anchors.prefix(2)), anchorScore)
            }
            let hasContext = !anchors.isEmpty
            let coverage = shared.reduce(0) { $0 + $1.coverageWeight }
            let rarePhrase = coverage * 2 >= query.coverageWeight
                && focus.contains { $0.han && $0.text.count >= 4 && frequency[$0, default: 0] <= 2 }
            let distinctTerms = focus.count >= 2 && focusScore >= 5 && coverage * 3 >= query.coverageWeight
            let shortModelQuery = !identifiers.isEmpty && focusScore >= 2 && query.coverageWeight <= 2
            guard distinctTerms || rarePhrase || (hasContext && focusScore >= 3) || shortModelQuery else { return nil }
            // Without a name or ID, a widely repeated piece of boilerplate cannot
            // supply all of the evidence for every match.
            guard hasContext || focus.contains(where: { frequency[$0, default: 0] <= max(2, entries.count / 5) }) else { return nil }
            guard !relations.conflicts(with: candidateRelations?() ?? LocalMemoryRelations(snippet.folded)) else { return nil }
            let reasons = Array((Array(focus.prefix(1)).map(\.text) + anchors + focus.dropFirst().map(\.text)).prefix(2))
            return (reasons, focusScore * 3 + anchorScore)
        }
    }

    static func topicTerms(_ text: String) -> Set<String> {
        Set(Profile(text).terms.filter { $0.text.count >= ($0.han ? 3 : 4) }.map(\.text))
    }

    static func separateInlineMaterial(in text: String) -> (task: String, material: String) {
        let marker = #"(?:^|[。.!?！？\n;,；，]\s*)(?:选区|原文|正文|材料|草稿|(?:source\s+)?text|materials?|draft)\s*[:：]\s*"#
        guard let range = text.range(of: marker, options: [.regularExpression, .caseInsensitive]) else { return (text, "") }
        return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
    }

    struct HistoryConstraints {
        private let profile: Profile
        private let relations: LocalMemoryRelations

        init(_ task: String) {
            let profile = Profile(task)
            self.profile = profile
            relations = LocalMemoryRelations(profile.folded, checkingTransfers: true)
        }

        func conflicts(with earlier: String, scopeFrom source: String? = nil) -> Bool {
            let prior = Profile(earlier)
            if let source {
                let scope = prior.signals.projects.isEmpty && prior.signals.identifiers.isEmpty ? Profile(source) : prior
                if profile.signals.changesProject(from: scope.signals) { return true }
            }
            return relations.conflicts(with: LocalMemoryRelations(prior.folded, checkingTransfers: true))
        }
    }

    static func withoutProjectMentions(_ input: String) -> String {
        guard input.contains("项目") || input.range(of: "project", options: .caseInsensitive) != nil else { return input }
        let content = LocalMemorySignals.withoutProjectMentions(input, isGenericWord: genericWords.contains)
        guard content != input else { return input }
        return content.replacingOccurrences(of: #"^\s*(?:for|in|with)\s+(?:the\s+)?(?=[,，:：.·]|$)"#,
                                            with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",，:：·")))
    }

    static func writingBody(_ text: String) -> (text: String, hasProjectLabel: Bool) {
        let withoutLabels = LocalMemorySignals.replacing(standaloneProjectLabel, in: text, with: "")
        let body = withoutProjectMentions(withoutLabels)
        let trim = CharacterSet(charactersIn: "，,。.;；：:·【】[]").union(.whitespacesAndNewlines)
        guard body != text else { return (body.trimmingCharacters(in: trim), false) }
        return (LocalMemorySignals.replacing(projectConnectors, in: body, with: "").trimmingCharacters(in: trim), true)
    }

    /// Remove only recognized scope syntax around an already validated learned
    /// label. A handwritten snippet remains exactly as entered.
    static func automaticBody(of record: LocalMemoryRecord) -> String {
        guard record.wasLearned, let context = record.context else { return record.text }
        var body = record.text
        if context.validThrough != nil {
            body = body.replacingOccurrences(
                of: #"[,，：:\s]+(?:有效期至|有效至|截至|valid through|valid until|until)\s*\d{4}-\d{2}-\d{2}([。.])?$"#,
                with: "$1", options: [.regularExpression, .caseInsensitive])
        }
        if let project = context.project {
            let name = NSRegularExpression.escapedPattern(for: project)
            let han = #"(?:(?:给|为|在|针对|对于)\s*)?"# + name + #"\s*项目"#
            let english = #"\b(?:for|in|with)\s+(?:the\s+)?(?:project\s+"# + name + "|" + name + #"\s+project)\b"#
            let suffix = #"[,，：:\s]+(?:(?:仅限|只限|仅用于|适用于)\s*"# + han +
                #"|(?:(?:only|solely)\s+"# + english + "|" + english + #"\s+(?:only|exclusively)))([。.])?$"#
            body = body.replacingOccurrences(of: suffix, with: "$1", options: [.regularExpression, .caseInsensitive])
            body = body.replacingOccurrences(of: han + "|" + english,
                                             with: "", options: [.regularExpression, .caseInsensitive])
            body = body.replacingOccurrences(of: #"\s+([,，。])"#, with: "$1", options: .regularExpression)
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
    }

    private struct Profile {
        var signals: LocalMemorySignals
        let folded: String
        let terms: Set<Term>
        let coverageWeight: Int

        init(_ input: String) {
            folded = LocalMemoryMatching.foldedText(input)
            let cleaned = LocalMemorySignals.replacing(genericChinese, in: folded, with: " ")
            signals = LocalMemorySignals(folded, projectText: cleaned, isGenericWord: genericWords.contains)
            terms = LocalMemoryMatching.terms(LocalMemoryRelations.focusText(signals.focusText), identifiers: signals.identifiers)
            coverageWeight = min(12, terms.reduce(0) { $0 + $1.coverageWeight })
        }

    }

    private struct Term: Hashable {
        let text: String
        let weight: Int
        let han: Bool
        var coverageWeight: Int { han ? (weight == 2 ? 1 : 0) : 2 }

        func overlaps(_ other: Term) -> Bool {
            guard han && other.han else { return false }
            if text.contains(other.text) || other.text.contains(text) { return true }
            return (2..<min(text.count, other.text.count)).contains { length in
                text.suffix(length) == other.text.prefix(length) || other.text.suffix(length) == text.prefix(length)
            }
        }
    }

    private static func foldedText(_ input: String) -> String {
        let folded = String(input.unicodeScalars.prefix(2_000))
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return LocalMemorySignals.replacing(hanSpaces, in: folded, with: "").replacingOccurrences(of: "’", with: "'")
    }

    private static func terms(_ input: String, identifiers: Set<String>) -> Set<Term> {
        var folded = input
        for (phrase, canonical) in recallAliases where folded.contains(phrase) {
            folded = folded.replacingOccurrences(of: phrase, with: canonical)
        }
        var output: Set<Term> = []
        var han: [Unicode.Scalar] = []
        var word = String.UnicodeScalarView()
        func finishHan() {
            var generic = Array(repeating: false, count: han.count)
            for start in han.indices.dropLast() {
                let pair = String(String.UnicodeScalarView(han[start...start + 1]))
                if genericHanTerms.contains(pair) {
                    generic[start] = true
                    generic[start + 1] = true
                }
            }
            for start in han.indices {
                let limit = min(start + 4, han.count)
                guard start + 2 <= limit else { break }
                for end in (start + 2)...limit where !generic[start..<end].allSatisfy({ $0 }) {
                    let text = String(String.UnicodeScalarView(han[start..<end]))
                    let weight = end - start == 2 ? 2 : end - start + 1
                    output.insert(Term(text: text, weight: weight, han: true))
                }
            }
            han.removeAll(keepingCapacity: true)
        }
        func finishWord() {
            let token = String(word)
            word.removeAll(keepingCapacity: true)
            let text = lexicalWord(token)
            guard text.count >= 3, !genericWords.contains(text), !identifiers.contains(text),
                  !identifiers.contains(where: { $0.prefix(while: \.isLetter) == text }),
                  text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return }
            let weight = text.unicodeScalars.contains(where: CharacterSet.decimalDigits.contains) ? 7
                : min(5, text.count)
            output.insert(Term(text: text, weight: weight, han: false))
        }
        for scalar in folded.unicodeScalars {
            if isHan(scalar) {
                if !word.isEmpty { finishWord() }
                han.append(scalar)
            } else {
                if !han.isEmpty { finishHan() }
                if CharacterSet.alphanumerics.contains(scalar) {
                    word.append(scalar)
                } else if !word.isEmpty {
                    finishWord()
                }
            }
        }
        if !han.isEmpty { finishHan() }
        if !word.isEmpty { finishWord() }
        return output
    }

    private static func lexicalWord(_ token: String) -> String {
        if let alias = wordAliases[token] { return alias }
        if token.count > 4, token.hasSuffix("s"), !token.hasSuffix("ss"), !token.hasSuffix("us"), !token.hasSuffix("is"),
           token.utf8.allSatisfy({ (97...122).contains($0) }) {
            return String(token.dropLast())
        }
        return token
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }

    static func duplicate(of proposal: String, in items: [LocalMemoryRecord], excluding id: UUID?) -> Duplicate? {
        if let exact = items.first(where: { $0.id != id && $0.text == proposal }) {
            return Duplicate(record: exact, proposal: proposal, exact: true)
        }
        guard let proposed = NearPhrase(proposal) else { return nil }
        let proposedRelations = LocalMemoryRelations(foldedText(proposed.prose))
        let presentation = proposed.protectedPresentation
        var best: (record: LocalMemoryRecord, score: Double)?
        for item in items where item.id != id {
            guard let saved = NearPhrase(item.text) else { continue }
            // Only whole-text equality can admit a protected rewrite. If any
            // detail changes, the ordinary signal and relation checks apply.
            if (proposed.signature != saved.signature || !proposed.permitsLexicalComparison || !saved.permitsLexicalComparison),
               presentation == saved.protectedPresentation {
                best = (item, 1)
                break
            }
            guard let score = proposed.similarity(to: saved),
                  score > (best?.score ?? 0),
                  proposed.signals.permitsComparison(saved.signals, text: proposed.prose, against: saved.prose) else { continue }
            if proposed.signature != saved.signature,
               !proposedRelations.permitsComparison(LocalMemoryRelations(foldedText(saved.prose))) { continue }
            best = (item, score)
            if score == 1 { break }
        }
        return best.map { Duplicate(record: $0.record, proposal: proposal, exact: false) }
    }

    private struct NearPhrase {
        let prose: String
        let typographicHeading: String?
        let roleWording: String?
        let permitsLexicalComparison: Bool
        let presentationProse: String
        let signals: LocalMemorySignals
        let signature: String
        let chunks: [[String]]
        let sequence: [String]
        let pairs: Set<[String]>
        let words: Set<String>

        init?(_ raw: String) {
            let original = LocalMemorySignals.normalizingHeadingPipes(raw)
            let width = widthFolded(original)
            let headed = width.contains("|") ? LocalMemorySignals.replacing(proseHeadingPipe, in: width, with: "$1:") : width
            // Check the original separator before width folding loses the
            // distinction between a typographic divider and an ASCII pipe.
            let isProseHeading = headed != width && original.first(where: { $0 == "|" || $0 == "｜" }) == "｜"
            let text = isProseHeading ? headed : original
            let lexicalText = isProseHeading ? headed : width
            typographicHeading = isProseHeading ? Self.headingTitle(in: headed) : nil
            let roleWording = Self.normalizingVoice(headed)
            self.roleWording = roleWording
            presentationProse = roleWording ?? headed
            permitsLexicalComparison = lexicalText.rangeOfCharacter(from: codePunctuation) == nil
            // A remaining pipe is still code punctuation.
            guard presentationProse.rangeOfCharacter(from: codePunctuation) == nil else { return nil }
            prose = text
            let folded = LocalMemoryMatching.foldedText(text)
            let cleaned = LocalMemorySignals.replacing(genericChinese, in: folded, with: " ")
            signals = LocalMemorySignals(folded, projectText: cleaned, isGenericWord: genericWords.contains)
            signature = LocalMemoryMatching.variant(lexicalText)
            let body = LocalMemorySignals.replacing(nearGlue, in: signals.focusText, with: " ")
            var chunks: [[String]] = []
            var pairs: Set<[String]> = []
            var words: Set<String> = []
            for fragment in LocalMemorySignals.fragments(nearSegments, in: body) {
                if fragment.unicodeScalars.first.map(isHan) == true {
                    let units = fragment.map(String.init)
                    chunks.append(units)
                    for index in units.indices.dropLast() { pairs.insert(Array(units[index...index + 1])) }
                } else {
                    let word = lexicalWord(fragment)
                    guard word.count >= 3, !genericWords.contains(word), !nearStop.contains(word),
                          !signals.identifiers.contains(fragment),
                          word.unicodeScalars.contains(where: CharacterSet.letters.contains) else { continue }
                    chunks.append([word])
                    words.insert(word)
                }
            }
            self.chunks = chunks
            self.sequence = chunks.flatMap { $0 }
            self.pairs = pairs
            self.words = words
        }

        private static func headingTitle(in text: String) -> String? {
            guard let colon = text.firstIndex(of: ":") else { return nil }
            return text[..<colon].trimmingCharacters(in: .whitespaces)
        }

        private static func normalizingVoice(_ text: String) -> String? {
            guard text.contains("方"), text.contains(":") || text.contains("|") else { return nil }
            for (pattern, template) in voiceForms where !LocalMemorySignals.matches(pattern, in: text).isEmpty {
                return LocalMemorySignals.replacing(pattern, in: text, with: template)
            }
            return nil
        }

        var protectedPresentation: String {
            var surface = permitsLexicalComparison && roleWording == nil ? signature : variant(presentationProse)
            // The positive label matters: generic code and unlabeled IDs
            // still retain literal case in the ordinary checks.
            if surface.contains("号"), LocalMemorySignals.matches(literalCase, in: surface).isEmpty {
                for match in LocalMemorySignals.matches(registerID, in: surface).reversed() {
                    if let span = Range(match.range(at: 1), in: surface) {
                        surface.replaceSubrange(span, with: surface[span].lowercased())
                    }
                }
            }
            return LocalMemoryRelations.normalizingAmountExclusion(surface)
        }

        func similarity(to other: Self) -> Double? {
            guard permitsLexicalComparison, other.permitsLexicalComparison else { return nil }
            if signature == other.signature { return 1 }
            if let title = typographicHeading, title != Self.headingTitle(in: other.presentationProse) { return nil }
            if let title = other.typographicHeading, title != Self.headingTitle(in: presentationProse) { return nil }
            // An explicitly paired party and action must survive the rewrite.
            guard roleWording == nil && other.roleWording == nil else { return nil }
            // Moving words around a prohibition can change what it applies to.
            guard !signals.negative, !other.signals.negative,
                  !signals.reversingAction, !other.signals.reversingAction else { return nil }
            guard sequence.count >= 3 && other.sequence.count >= 3, !substitutesShortSpan(other) else { return nil }
            let sharedWords = words.intersection(other.words)
            let sharedPairs = pairs.intersection(other.pairs)
            guard sharedWords.count + sharedPairs.count >= 3 else { return nil }
            let lhs = Double(covered(by: sharedPairs, words: sharedWords)) / Double(sequence.count)
            let rhs = Double(other.covered(by: sharedPairs, words: sharedWords)) / Double(other.sequence.count)
            let score = (lhs + rhs) / 2
            guard min(lhs, rhs) >= 0.64, max(lhs, rhs) >= 0.78, score >= 0.76 else { return nil }
            return score
        }

        private func covered(by pairs: Set<[String]>, words: Set<String>) -> Int {
            chunks.reduce(0) { count, chunk in
                if chunk.count == 1 { return count + (words.contains(chunk[0]) ? 1 : 0) }
                var covered = Set<Int>()
                for index in chunk.indices.dropLast() where pairs.contains(Array(chunk[index...index + 1])) {
                    covered.insert(index)
                    covered.insert(index + 1)
                }
                return count + covered.count
            }
        }

        /// A compact substitution between otherwise unchanged words typically
        /// changes an object or qualifier. Reordering intact phrases uses coverage.
        private func substitutesShortSpan(_ other: Self) -> Bool {
            let prefix = zip(sequence, other.sequence).prefix(while: { $0 == $1 }).count
            let suffix = zip(sequence.dropFirst(prefix).reversed(), other.sequence.dropFirst(prefix).reversed())
                .prefix(while: { $0 == $1 }).count
            let left = sequence.dropFirst(prefix).dropLast(suffix)
            let right = other.sequence.dropFirst(prefix).dropLast(suffix)
            return prefix + suffix >= 3 && (1...3).contains(left.count) && (1...3).contains(right.count)
                && Set(left).isDisjoint(with: right)
        }
    }

    /// Preserve word order and numeric meaning while normalizing presentation.
    private static func widthFolded(_ text: String) -> String {
        text.folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func variant(_ text: String) -> String {
        var phrase = LocalMemoryRelations.canonicalScalars(text)
        phrase = LocalMemorySignals.replacing(clausePunctuation, in: phrase, with: ",")
        phrase = LocalMemorySignals.replacing(currencySpacing, in: phrase, with: "")
        if let courtesy = ["请帮忙", "请", "麻烦"].first(where: { phrase.hasPrefix($0) }) {
            phrase = String(phrase.dropFirst(courtesy.count)).trimmingCharacters(in: .whitespaces)
        }
        if let last = phrase.last, ".!。！".contains(last) {
            phrase.removeLast()
        }
        let chineseVerbs = [("核实", "确认"), ("查证", "确认"), ("确认", "确认"), ("留存", "保留"), ("保留", "保留")]
        for (verb, canonical) in chineseVerbs where phrase.hasPrefix(verb) {
            let subject = phrase.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
            if !subject.isEmpty { return canonical + " " + subject }
        }
        for prefix in ["Please confirm ", "Kindly confirm ", "Confirm ", "confirm "] where phrase.hasPrefix(prefix) {
            var subject = phrase.dropFirst(prefix.count)
            if subject.last == ".", subject.dropLast().last?.isLetter == true { subject.removeLast() }
            return "confirm " + subject
        }
        return phrase
    }
}
