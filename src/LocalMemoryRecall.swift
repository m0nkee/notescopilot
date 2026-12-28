import Foundation
import NaturalLanguage

enum LocalMemoryWriting {
    private static let artifact = #"周报|月报|日报|报告|汇报|简报|邮件|回信|公告|预警|通知|提醒|纪要|文案|提纲|briefing|brief|report|notice|announcement|heads[ -]up|bulletin|email|letter|memo|note|update|outline|minutes"#
    private static let outputArtifact = artifact + #"|会议记录|通告|概述|摘要|小结|summary|overview|rundown|recap|(?:status|progress)\s+snapshot"#
    private static let transformLead = try! NSRegularExpression(pattern:
        #"\A(?:(?:请)?(?:(?:把|将)(?:这|那|上述|所选|选中)?[\p{Han}]{0,9}(?:记录|笔记|情况|材料|讨论|内容|要点|选区)(?:整理|归纳|梳理|改写|浓缩|压缩)(?:成|为)|(?:根据(?:下面|以下|所选)?的?(?:记录|材料|选区)[，,]?\s*)?(?:提炼|概括|归纳)(?:出|成|为)?)|(?:please\s+)?(?:(?:turn|shape|convert|condense)\s+(?:this|it|the following|(?:this|these|the(?: following)?)\s+(?:notes?|points?|text|records?|selection|material|discussion))\s+into|boil\s+(?:this|it|the\s+(?:text|selection))\s+down\s+to)\s+)"#,
        options: .caseInsensitive)
    private static let draftLead = try! NSRegularExpression(pattern:
        #"\A(?:(?:请)?(?:帮我)?(?:起草|草拟|拟写|撰写|编写|写|拟|出)|(?:please\s+)?(?:draft|compose|write|prepare|put together|pull together|draw up)\s+)"#,
        options: .caseInsensitive)
    private static let nominalLead = try! NSRegularExpression(pattern:
        #"\A(?:一(?:份|篇|封|则|个)|(?:a|an|one)\s+)"#, options: .caseInsensitive)
    private static let trailingMeasure = try! NSRegularExpression(pattern:
        #"\A((?:简短|简要|简洁|本周|阶段|例行|进度)?(?:"# + outputArtifact + #"))\s*一[份篇封则个]\z"#)
    private static let politenessTail = try! NSRegularExpression(pattern:
        #"(?:,\s*|\s+)please\z|[，,]?\s*(?:多谢|谢谢(?:你|您)?|麻烦了)\z"#, options: .caseInsensitive)
    private static let courteousQualifier = try! NSRegularExpression(pattern:
        #"\A,?\s*please\s+(?:for|to|about|on)\s+([a-z][a-z '-]{0,65})\z"#, options: .caseInsensitive)
    private static let lookupQuestion = try! NSRegularExpression(pattern:
        #"\A(?:\b(?:what|which|where|when|who|why|how)\b[^?？]*|[^?？]*(?:几点|多少|哪里|哪儿|何时|什么|如何|怎么)[^?？]*)[?？]\z"#,
        options: .caseInsensitive)
    private static let outputHead = try! NSRegularExpression(pattern:
        #"\A\s*(?:(?:一(?:份|篇|封|则|个))?[\p{Han}]{0,18}?(?:"# + outputArtifact +
        #")(?=\z|[，,：:]|(?:用于|询问|说明|告知|提醒|介绍|列出))|(?:(?:a|an|the)\s+)?(?:[a-z][a-z-]*\s+){0,4}?(?:"# +
        outputArtifact + #")s?\b(?=\z|\s+(?:on|about|for|from|to|asking|explaining|describing|summarizing)\b|[,：:]))"#,
        options: .caseInsensitive)

    struct OutputRequest {
        let genres: Set<Int>
        let requiresMaterial: Bool
        fileprivate let endsConversion: Bool
    }

    /// An unlabeled suffix is material only after a complete conversion request.
    static func inlineConversion(_ input: String) -> (task: String, material: String, genres: Set<Int>)? {
        guard let boundary = materialBoundary(in: input) else { return nil }
        let task = String(input[..<boundary])
        guard let output = outputRequest(task), output.endsConversion else { return nil }
        return (task, String(input[input.index(after: boundary)...]), output.genres)
    }

    static func startsWithDelimitedLookup(_ input: String) -> Bool {
        guard let boundary = materialBoundary(in: input) else { return false }
        let question = input[..<boundary].trimmingCharacters(in: .whitespaces)
        if LocalMemorySignals.matches(draftLead, in: question).first != nil && isDrafting(question) { return false }
        return LocalMemorySignals.matches(lookupQuestion, in: question).first != nil
    }

    private static func materialBoundary(in input: String) -> String.Index? {
        input.firstIndex { $0.isNewline || $0 == ":" || $0 == "：" }
    }

    /// Recognize a requested deliverable in the task field, independently of
    /// the genre of any document the user is working from.
    static func outputRequest(_ task: String) -> OutputRequest? {
        guard task.utf8.count <= 512 else { return nil }
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".。!！")))
        let task = LocalMemorySignals.replacing(politenessTail, in: trimmed, with: "")
        if let match = LocalMemorySignals.matches(trailingMeasure, in: task).first,
           let name = Range(match.range(at: 1), in: task) {
            return OutputRequest(genres: outputGenres(String(task[name])), requiresMaterial: true, endsConversion: false)
        }
        let transform = LocalMemorySignals.matches(transformLead, in: task).first
        let action = transform ?? LocalMemorySignals.matches(draftLead, in: task).first
        let nominal = action == nil
        guard let lead = action ?? LocalMemorySignals.matches(nominalLead, in: task).first,
              let leadRange = Range(lead.range, in: task) else { return nil }
        let output = String(task[leadRange.upperBound...])
        guard let match = LocalMemorySignals.matches(outputHead, in: output).first,
              let range = Range(match.range, in: output) else { return nil }
        let remaining = output[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !nominal || remaining.isEmpty || isCourteousQualifier(remaining) else { return nil }
        // The source noun must end the argument. In "from the records desk",
        // "records" modifies the sender rather than naming source material.
        let usesSource = remaining.range(of: #"\Afrom\s+(?:the|this|these|those|my)\s+(?:notes?|points?|records?|text|selection|materials?|discussion)(?=\z|[,，;；:：]|\s+(?:above|below|for|to)\b)"#,
                                         options: [.regularExpression, .caseInsensitive]) != nil
        return OutputRequest(genres: outputGenres(String(output[range])),
                             requiresMaterial: transform != nil || nominal || usesSource,
                             endsConversion: transform != nil && remaining.isEmpty)
    }

    private static func isCourteousQualifier(_ suffix: String) -> Bool {
        guard let match = LocalMemorySignals.matches(courteousQualifier, in: suffix).first,
              let range = Range(match.range(at: 1), in: suffix) else { return false }
        let nounPhrase = String(suffix[range])
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = nounPhrase
        let rangeOfPhrase = nounPhrase.startIndex..<nounPhrase.endIndex
        tagger.setLanguage(.english, range: rangeOfPhrase)
        var valid = true
        var nouns = 0
        tagger.enumerateTags(in: rangeOfPhrase, unit: .word, scheme: .lexicalClass, options: [.omitWhitespace]) { tag, _ in
            if tag == .noun { nouns += 1 }
            valid = tag == .noun || tag == .adjective || tag == .determiner
            return valid
        }
        return valid && nouns > 0
    }

    private static func outputGenres(_ name: String) -> Set<Int> {
        let known = genres(name)
        if !known.isEmpty { return known }
        let aliases = [
            (#"(?:进展|进度|阶段)的?小结|\b(?:status|progress)\s+(?:rundowns?|recaps?|summaries?|snapshots?)\b"#, "报告"),
            ("提醒", "通知"), (#"\bminutes\b"#, "会议纪要")
        ]
        return Set(aliases.compactMap { alias, genre in
            name.range(of: alias, options: [.regularExpression, .caseInsensitive]) == nil ? nil : genres(genre).first
        })
    }

    private static let drafting = try! NSRegularExpression(pattern:
        #"(?:起草|草拟|拟写|撰写|编写|写明|写一(?:封|份|篇|则))|(?:写|拟|出|做|整理|生成).{0,12}(?:"# + artifact +
        #")|\b(?:draft|compose|write|outline)\s+\S|\b(?:prepare|put together|draw up|produce)\s+.{0,40}\b(?:"# + artifact + #")\b"#,
        options: .caseInsensitive)
    private static let bareArtifact = try! NSRegularExpression(pattern:
        #"^(?:(?:请)?(?:起草|草拟|拟写|撰写|写|拟|出|做|生成)(?:一?[份篇封则个])?\s*(?:"# + artifact +
        #")|(?:please\s+)?(?:draft|compose|write|prepare|put together|draw up|produce)\s+(?:(?:a|an|the)\s+)?(?:"# + artifact +
        #"))[.。!！]?$"#, options: .caseInsensitive)
    private static let writingGenres = [
        #"邮件|电邮|回信|\b(?:e-?mails?|mails?|letters?)\b"#,
        #"周报|月报|日报|报告|汇报|更新简报|进度简报|\b(?:weekly|monthly|daily|progress|status)\s+(?:reports?|updates?|briefs?|briefings?)\b|\breports?\b"#,
        #"公告|通告|通知|通报|预警|提醒(?=稿|(?:使用|用).{0,6}(?:短句|列表|分点|语气|版式)|[。.!！？，,；;\n]|$)|\b(?:announcements?|notices?|bulletins?|notifications?|alerts?|heads[ -]up)\b"#,
        #"会议纪要|会议记录|会议议程|\b(?:meeting minutes|meeting agendas?)\b"#,
        #"备忘录|\bmemos?\b"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func isDrafting(_ task: String) -> Bool {
        !LocalMemorySignals.matches(drafting, in: task).isEmpty
    }

    static func isBareArtifact(_ task: String) -> Bool {
        !LocalMemorySignals.matches(bareArtifact, in: task).isEmpty
    }

    static func genres(_ text: String) -> Set<Int> {
        Set(writingGenres.indices.filter { !LocalMemorySignals.matches(writingGenres[$0], in: text).isEmpty })
    }
}

actor LocalMemoryRecall {
    enum GlobalUse: Equatable, Sendable {
        case unrestricted, writing(output: Set<Int>?, scopedWording: Bool), inlineWriting(output: Set<Int>), skip

        var allowsScopedWording: Bool {
            switch self {
            case .unrestricted: return true
            case .writing(_, let supported): return supported
            case .inlineWriting, .skip: return false
            }
        }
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
        let text: String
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
    private static let writingSubjects = [
        #"志愿者|志工|\bvolunteers?\b"#,
        #"签到|报到|登记到场|\b(?:check[ -]?in|sign[ -]?in|attendance)\b"#,
        #"入口|进场地点|入场地点|\b(?:entrance|entry point|access point)\b"#,
        #"维护|检修|\b(?:maintenance|servicing)\b"#,
        #"中断|停机|故障|\b(?:downtime|outage|interruption)\b"#,
        #"恢复|复原|\b(?:recovery|restoration|return to service)\b"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static let opening = try! NSRegularExpression(pattern:
        #"先(?:写|说|列|交代|给出)|开头|开篇|首(?:句|段)|第[一1](?:句|段)|段首|\b(?:lead|start|open|begin)\s+with\b|\b(?:opening|first) (?:sentence|paragraph)\b|\bup[ -]?front\b"#,
        options: .caseInsensitive)
    private static let closing = try! NSRegularExpression(pattern:
        #"最后(?:写|说|列|交代|给出)|放到最后|结尾|收尾|末(?:句|段)|\b(?:close|end|finish) with\b|\b(?:last|final|closing) (?:sentence|paragraph)\b|\bat the end\b"#,
        options: .caseInsensitive)
    private static let openingSubjects = [
        #"结论|\b(?:conclusions?|takeaways?)\b"#,
        #"下一步|后续行动|\b(?:next steps?|follow[ -]?up actions?)\b"#,
        #"风险|隐患|\b(?:risks?|hazards?)\b"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let clauses = CharacterSet(charactersIn: "，。！？；,.;!?\n")
    private static let factSentences = try! NSRegularExpression(pattern:
        #"(?:(?<=\d)\.(?=\d)|[^。.!！？?\n])+[。.!！？?]?"#)
    private static let possibleFact = try! NSRegularExpression(pattern: #"^\s*(?:如果|假如|假设|若|if\b)"#, options: .caseInsensitive)
    private static let delay = try! NSRegularExpression(pattern: #"延误|延期|延迟|晚点|\b(?:delay(?:ed|s)?|running late|behind schedule)\b"#, options: .caseInsensitive)
    private static let deliveryStatus = try! NSRegularExpression(pattern:
        #"^(?<object>.*?)(?:交付|交运|交货|发运|发货|配送|到货|\b(?:delivery|shipment|shipping)\b)\s*(?<state>(?:"#
            + #"(?:并未|并无|已经|确已|已确认|尚未|没有|发生|出现|确认|可能|预计|是否|究竟|并|仍|已|曾|有|未|不|无|会|将)*+\s*(?:延误|延期|延迟|晚点|按期|按时|准时|如期)(?:了|吗|么)?"#
            + #"|(?:(?:is|was|has|had|been|be|have|did|does|isn['’]t|wasn['’]t|hasn['’]t|not|never|no|any|already|confirmed|might|may|could|probably)\s+)*+(?:delay(?:ed|s)?|running late|behind schedule|on time|on schedule)))$"#)
    private static let timelyOrDenied = try! NSRegularExpression(pattern:
        #"未|不|无|没有|按期|按时|准时|如期|\b(?:not|no|never|on time|on schedule|isn['’]t|wasn['’]t|hasn['’]t)\b"#)
    private static let factNegation = try! NSRegularExpression(pattern:
        #"并未|尚未|并无|没有|未|不|\b(?:not|never)\s+"#)
    private static let factObjectLead = try! NSRegularExpression(pattern:
        #"^(?:(?:本轮|本次|今天|目前|现在|实际|据确认|确认)\s*|(?:the|today|currently|now|actually|confirmed|is|was|has)\s+)+"#)
    private static let factVerdictLead = try! NSRegularExpression(pattern:
        #"^(?:出现|发生|there (?:is|are)\s+(?:a\s+)?|(?:材料|正文|原文|(?:source\s+)?text|material)\s*[:：]\s*)|(?:的时候|时)$"#)
    private static let uncertain = try! NSRegularExpression(pattern:
        #"如果|若|假设|可能|预计|是否|疑似|未|不|无|没有|问|吗|担心|担忧|关注|风险|隐患|^\s*(?:is|are|was|were|can|do|has|have)\b|\b(?:if|may|might|could|whether|not|no|without|possible|potential|expected|risks?)\b"#,
        options: .caseInsensitive)
    private static let confirmedFact = try! NSRegularExpression(pattern:
        #"已经|已|确已|已然|实际|发生|出现|\b(?:has|have|is|are|was|were|already|confirmed)\b"#)
    private static let writingPremise = try! NSRegularExpression(pattern:
        #"写|起草|草拟|撰写|\b(?:draft(?:ing)?|writ(?:e|ing)|compos(?:e|ing)|prepar(?:e|ing))\b"#,
        options: .caseInsensitive)

    private struct WritingEvidence {
        let genres: Set<Int>
        let subjects: Set<Int>
        let opening: Set<Int>
        let closing: Set<Int>

        init(_ text: String) {
            genres = LocalMemoryWriting.genres(text)
            subjects = Set(writingSubjects.indices.filter { !LocalMemorySignals.matches(writingSubjects[$0], in: text).isEmpty })
            func at(_ position: NSRegularExpression, excluding other: NSRegularExpression) -> Set<Int> {
                Set(text.components(separatedBy: clauses).flatMap { clause -> [Int] in
                    guard !LocalMemorySignals.matches(position, in: clause).isEmpty,
                          LocalMemorySignals.matches(other, in: clause).isEmpty else { return [] }
                    return openingSubjects.indices.filter { !LocalMemorySignals.matches(openingSubjects[$0], in: clause).isEmpty }
                })
            }
            opening = at(LocalMemoryRecall.opening, excluding: LocalMemoryRecall.closing)
            closing = at(LocalMemoryRecall.closing, excluding: LocalMemoryRecall.opening)
        }

        func aligns(with other: Self, sameLanguage: Bool) -> Bool {
            let genre = !genres.isDisjoint(with: other.genres)
            let compatible = genre || other.genres.isEmpty
            return (sameLanguage && genre && subjects.intersection(other.subjects).count >= 2) ||
                (sameLanguage && compatible && !opening.isDisjoint(with: other.opening))
        }

        func contradicts(_ other: Self) -> Bool {
            !opening.isDisjoint(with: other.closing) || !closing.isDisjoint(with: other.opening)
        }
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
        let conditionWriting: WritingEvidence?
        let fact: FactTrigger?
        let writing: WritingEvidence

        init(_ text: String) {
            let body = LocalMemoryMatching.withoutProjectMentions(text)
            language = LocalMemoryRecall.language(body)
            content = body
            topic = Topic(body)
            let premise = LocalMemorySignals.leadingCondition(in: body)?.premise
            let isFact = !LocalMemorySignals.matches(possibleFact, in: body).isEmpty ||
                premise.map { !LocalMemorySignals.matches(delay, in: $0).isEmpty && Topic($0).actions.isEmpty } == true
            fact = isFact ? FactTrigger(premise ?? "") : nil
            condition = isFact ? nil : premise.map(Topic.init)
            conditionWriting = !isFact ? premise.flatMap {
                LocalMemorySignals.matches(writingPremise, in: $0).isEmpty ? nil : WritingEvidence($0)
            } : nil
            writing = WritingEvidence(body)
        }
    }

    private struct FactObservation {
        enum Verdict { case affirmed, denied, unresolved }

        let text: String
        let deliveryObject: String?
        let verdict: Verdict

        init(_ raw: String, question: Bool) {
            text = LocalMemorySignals.replacing(factVerdictLead, in: raw.lowercased().trimmingCharacters(in: .whitespaces),
                                                with: "").trimmingCharacters(in: .whitespaces)
            let match = LocalMemorySignals.matches(deliveryStatus, in: text).first
            if let match, let object = Range(match.range(withName: "object"), in: text) {
                deliveryObject = LocalMemorySignals.replacing(factObjectLead, in: String(text[object]), with: "")
                    .trimmingCharacters(in: .whitespaces)
            } else {
                deliveryObject = nil
            }
            if question { verdict = .unresolved }
            else if let match, let state = Range(match.range(withName: "state"), in: text),
                    !LocalMemorySignals.matches(timelyOrDenied, in: String(text[state])).isEmpty { verdict = .denied }
            else {
                verdict = LocalMemorySignals.matches(uncertain, in: text).isEmpty ? .affirmed : .unresolved
            }
        }

        static func read(_ text: String) -> [Self] {
            LocalMemorySignals.fragments(factSentences, in: text).flatMap { sentence in
                let question = sentence.hasSuffix("?") || sentence.hasSuffix("？")
                return sentence.components(separatedBy: clauses).filter { !$0.isEmpty }.map { Self($0, question: question) }
            }
        }
    }

    private struct FactTrigger {
        let premise: FactObservation

        init(_ text: String) { premise = FactObservation(text, question: false) }

        func verdict(in observations: [FactObservation]) -> FactObservation.Verdict? {
            guard !premise.text.isEmpty, premise.verdict == .affirmed else { return .unresolved }
            var affirmative = false
            for observation in observations {
                if let object = premise.deliveryObject {
                    guard observation.deliveryObject == object else { continue }
                } else {
                    let confirmed = !LocalMemorySignals.matches(confirmedFact, in: observation.text).isEmpty
                    let negated = observation.verdict != .affirmed &&
                        LocalMemorySignals.replacing(factNegation, in: observation.text, with: "") == premise.text
                    guard negated || observation.text == premise.text ||
                        (confirmed && observation.text.contains(premise.text)) else { continue }
                }
                switch observation.verdict {
                case .affirmed: affirmative = true
                case .denied: return .denied
                case .unresolved: return .unresolved
                }
            }
            return affirmative ? .affirmed : nil
        }

        func isSatisfied(current: [FactObservation], selection: [FactObservation]) -> Bool {
            // A current statement or question about this object settles which
            // evidence is eligible. Older material can fill a missing fact.
            (verdict(in: current) ?? verdict(in: selection)) == .affirmed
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

    #if NC_APP_TEST
    func useKeywordsForTesting() {
        models.removeAll()
        clear()
    }
    #endif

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
            let records: [(LocalMemoryRecord, String)] = snapshot.items.compactMap { record in
                guard let body = LocalMemoryExtraction.automaticText(record),
                      !record.wasLearned || seen.insert(LocalMemoryStore.learningKey(record)).inserted else { return nil }
                return (record, body)
            }
            revision = snapshot.revision
            indexedDay = today
            library = LocalMemoryMatching.Library(automatic: records)
            descriptors = Dictionary(uniqueKeysWithValues: records.filter { $0.0.scope == .situational }.map { record, body in
                (record.id, Descriptor(body))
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
        let task = LocalMemoryMatching.separateInlineMaterial(in: intent).task
        let taskBody = LocalMemoryMatching.withoutProjectMentions(task)
        let taskWriting = WritingEvidence(taskBody)
        // Unlabeled inline prose can establish that writing has something to
        // work on; it is not evidence for selecting a situational rule.
        let inlineOutput: Set<Int>?
        if case .inlineWriting(let output) = globals { inlineOutput = output }
        else { inlineOutput = nil }
        var candidates: [(match: Match, score: Double)] = []
        let scenes = evidence.candidates.filter { inlineOutput == nil && $0.record.scope == .situational }.sorted {
            ($0.keywordQueries.isEmpty ? 0 : 1, $0.sharedSubjects.count, $0.record.updatedAt) >
                ($1.keywordQueries.isEmpty ? 0 : 1, $1.sharedSubjects.count, $1.record.updatedAt)
        }
        let needsFacts = scenes.contains { descriptors[$0.record.id]?.fact != nil }
        let currentFacts = needsFacts ? FactObservation.read(content[0]) : []
        let selectedFacts = needsFacts && content.count > 1 ? FactObservation.read(content[1]) : []
        // Bound the first request's work for large, closely related libraries.
        // Other records continue to use lexical evidence until a later query.
        var newVectorBudget = 24
        for candidateEvidence in scenes {
            guard !Task.isCancelled else { return [] }
            let record = candidateEvidence.record
            guard let descriptor = descriptors[record.id], !taskWriting.contradicts(descriptor.writing) else { continue }
            if let fact = descriptor.fact, !fact.isSatisfied(current: currentFacts, selection: selectedFacts) { continue }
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
            let sameLanguage = languages[0] == descriptor.language
            let conditionSatisfied = applicable.contains(0) ||
                descriptor.conditionWriting.map { taskWriting.aligns(with: $0, sameLanguage: sameLanguage) } == true
            let groundedFact = descriptor.fact != nil && sameLanguage &&
                !taskWriting.genres.isDisjoint(with: descriptor.writing.genres) &&
                topics[0].concepts.intersection(descriptor.topic.concepts).count >= 2
            let wording = globals.allowsScopedWording && LocalMemoryWriting.isDrafting(taskBody) && conditionSatisfied &&
                candidateEvidence.sharedSubjects.contains(0) &&
                (groundedFact || taskWriting.aligns(with: descriptor.writing, sameLanguage: sameLanguage))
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
            guard keyword || wording || similarity >= threshold else { continue }
            let reason: Reason
            if keyword { reason = similarity >= (chinese ? 0.93 : 0.62) ? .mixed : .keywords }
            else { reason = similarity >= threshold ? .semantic : .keywords }
            candidates.append((Match(record: record, reason: reason, text: candidateEvidence.text), (keyword || wording ? 1 : 0) + similarity))
        }
        candidates.sort { ($0.score, $0.match.record.updatedAt) > ($1.score, $1.match.record.updatedAt) }
        // Keep one slot for a relevant situation, and prefer a single global
        // preference when several may contradict one another.
        let genres: Set<Int>
        if let inlineOutput {
            genres = inlineOutput
        } else if case .writing(let output?, _) = globals {
            genres = output
        } else {
            genres = taskWriting.genres.isEmpty ? LocalMemoryWriting.genres(source) : taskWriting.genres
        }
        let global = evidence.candidates.first {
            guard $0.record.scope == .global, globals != .skip else { return false }
            guard !taskWriting.contradicts(WritingEvidence($0.text)) else { return false }
            let preference = LocalMemoryWriting.genres($0.text)
            return globals == .unrestricted || preference.isEmpty || !preference.isDisjoint(with: genres)
        }
        var selected = global.map { [Match(record: $0.record, reason: .global, text: $0.text)] } ?? []
        for candidate in candidates where selected.count < 2 {
            let relations = LocalMemoryRelations(LocalMemoryRecord.searchText(candidate.match.text))
            guard selected.allSatisfy({ !relations.conflicts(with: LocalMemoryRelations(LocalMemoryRecord.searchText($0.text))) }) else { continue }
            selected.append(candidate.match)
            break
        }
        lastQuery = (intent, source, globals, selected)
        return selected
    }
}
