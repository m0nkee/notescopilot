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
        "能不能|怎么样|怎么办|有没有|帮我|请问|请将|麻烦|一下|这个|那个|这些|那些|我们|你们|他们|我的|你的|相关|内容|事情|信息|整理|写作|回复|请求|生成|润色|处理|说明|希望|需要|建议|请|的|把|将|和|与|及|对|就|也|并|帮|吗|呢")
    private static let hanSpaces = try! NSRegularExpression(pattern: #"(?<=\p{Han})\s+(?=\p{Han})"#)
    private static let splitIdentifier = try! NSRegularExpression(pattern:
        #"(?<![a-z0-9])[a-z]{1,8}[\s-]+[0-9]+[a-z0-9]*(?![a-z0-9])"#)
    private static let genericHanTerms: Set<String> = [
        "项目", "工作", "检查", "确认", "核实", "时间", "要求", "问题", "使用", "简单", "简短", "具体", "完成", "文档", "文本",
        "产品", "客户", "计划", "好的", "谢谢", "您好", "可以", "详细", "更新", "修改", "结果", "版本", "进行", "这个", "一下",
        "当前", "实际", "情况", "一般", "正常", "提供", "文章", "参考", "尽快", "重点", "合理"
    ]
    private static let genericWords: Set<String> = [
        "about", "also", "always", "and", "answer", "apply", "ask", "before", "can", "change", "check", "confirm",
        "could", "details", "document", "draft", "format", "from", "give", "have", "hello", "help", "here", "how", "into",
        "keep", "kindly", "let", "like", "make", "message", "need", "note", "notes", "only", "our", "output", "please",
        "project", "provide", "reply", "request", "respond", "response", "review", "should", "some", "summary", "tell",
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

    /// Derived only from the currently open snapshot and shared by browsing and recall.
    struct Library {
        private let entries: [(record: LocalMemoryRecord, folded: String, terms: Set<Term>)]

        init(_ records: [LocalMemoryRecord]) {
            entries = records.map { ($0, LocalMemoryRecord.searchText($0.text), LocalMemoryMatching.terms($0.text)) }
        }

        func search(_ query: String) -> [LocalMemoryRecord] {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return entries.map(\.record) }
            let needle = LocalMemoryRecord.searchText(query)
            let queryTerms = LocalMemoryMatching.terms(query)
            var matches: [(record: LocalMemoryRecord, score: Int, order: Int)] = []
            for (order, entry) in entries.enumerated() {
                let score: Int
                if entry.folded == needle {
                    score = 100
                } else if entry.folded.contains(needle) {
                    score = 99
                } else if let match = LocalMemoryMatching.evidence(in: entry.terms, for: queryTerms) {
                    score = match.score
                } else {
                    continue
                }
                matches.append((entry.record, score, order))
            }
            return matches.sorted { ($0.score, -$0.order) > ($1.score, -$1.order) }.map(\.record)
        }

        func suggest(selection: String, intent: String?, skill: String?) -> [Suggestion] {
            let inputs: [(Source, String)] = [(.selection, selection), (.intent, intent ?? ""), (.skill, skill ?? "")]
            let queries = inputs.map { ($0.0, LocalMemoryMatching.terms($0.1)) }.filter { !$0.1.isEmpty }
            guard !queries.isEmpty else { return [] }
            var matches: [(suggestion: Suggestion, score: Int, order: Int)] = []
            for (order, entry) in entries.enumerated() {
                var best: (source: Source, terms: [Term], score: Int)?
                for (source, query) in queries {
                    guard let match = LocalMemoryMatching.evidence(in: entry.terms, for: query),
                          best.map({ ($0.score, $0.source.rawValue) < (match.score, source.rawValue) }) ?? true else { continue }
                    best = (source, match.terms, match.score)
                }
                if let best {
                    matches.append((Suggestion(record: entry.record, source: best.source, terms: best.terms.map(\.text)), best.score, order))
                }
            }
            return matches.sorted {
                ($0.score, $0.suggestion.source.rawValue, -$0.order) > ($1.score, $1.suggestion.source.rawValue, -$1.order)
            }.prefix(3).map(\.suggestion)
        }
    }

    private static func evidence(in snippet: Set<Term>, for query: Set<Term>) -> (terms: [Term], score: Int)? {
        // Adjacent Han n-grams usually describe a single piece of evidence.
        var terms: [Term] = []
        for term in snippet.intersection(query).sorted() where !terms.contains(where: { $0.overlaps(term) }) {
            terms.append(term)
            if terms.count == 2 { break }
        }
        let score = terms.reduce(0) { $0 + $1.weight }
        return score >= 4 ? (terms, score) : nil
    }

    private struct Term: Hashable, Comparable {
        let text: String
        let weight: Int
        let han: Bool

        static func < (lhs: Term, rhs: Term) -> Bool {
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            return lhs.text < rhs.text
        }

        func overlaps(_ other: Term) -> Bool {
            guard han && other.han else { return false }
            if text.contains(other.text) || other.text.contains(text) { return true }
            return (2..<min(text.count, other.text.count)).contains { length in
                text.suffix(length) == other.text.prefix(length) || other.text.suffix(length) == text.prefix(length)
            }
        }
    }

    private static func terms(_ input: String) -> Set<Term> {
        var folded = String(input.unicodeScalars.prefix(2_000))
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        folded = hanSpaces.stringByReplacingMatches(in: folded, range: NSRange(folded.startIndex..., in: folded), withTemplate: "")
        for (phrase, canonical) in recallAliases where folded.contains(phrase) {
            folded = folded.replacingOccurrences(of: phrase, with: canonical)
        }
        folded = genericChinese.stringByReplacingMatches(in: folded, range: NSRange(folded.startIndex..., in: folded), withTemplate: " ")
        var output: Set<Term> = []
        for match in splitIdentifier.matches(in: folded, range: NSRange(folded.startIndex..., in: folded)) {
            guard let range = Range(match.range, in: folded) else { continue }
            let part = folded[range]
            guard !genericWords.contains(String(part.prefix(while: \.isLetter))) else { continue }
            let identifier = String(part.filter { $0.isLetter || $0.isNumber })
            if identifier.count >= 3 { output.insert(Term(text: identifier, weight: 7, han: false)) }
        }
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
            let text = wordAliases[token] ?? token
            guard text.count >= 3, !genericWords.contains(text),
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
        guard let signature = variant(proposal) else { return nil }
        return items.first { $0.id != id && variant($0.text) == signature }.map {
            Duplicate(record: $0, proposal: proposal, exact: false)
        }
    }

    /// Compare only limited courtesy, leading verb and sentence-ending variants.
    /// Keep the entire operand verbatim, including case, negation, numbers and order.
    private static func variant(_ text: String) -> String? {
        guard text.rangeOfCharacter(from: CharacterSet(charactersIn: "`[]{}<>=_*^&|/\\;\n\r")) == nil else { return nil }
        var phrase = text
        if phrase.last == "。", phrase.dropLast().unicodeScalars.last.map(isHan) == true {
            phrase.removeLast()
        }
        let chineseVerbs = [("核实", "确认"), ("查证", "确认"), ("确认", "确认"), ("留存", "保留"), ("保留", "保留")]
        for courtesy in ["请帮忙", "麻烦", "请", ""] where phrase.hasPrefix(courtesy) {
            let request = phrase.dropFirst(courtesy.count)
            for (verb, canonical) in chineseVerbs where request.hasPrefix(verb) {
                let subject = request.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
                if !subject.isEmpty { return canonical + " " + subject }
            }
        }
        for prefix in ["Please confirm ", "Kindly confirm ", "Confirm ", "confirm "] where phrase.hasPrefix(prefix) {
            var subject = phrase.dropFirst(prefix.count)
            if subject.last == ".", subject.dropLast().last?.isLetter == true { subject.removeLast() }
            return "confirm " + subject
        }
        return phrase
    }
}
