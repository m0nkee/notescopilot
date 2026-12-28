import Foundation

/// Explicit constraints are independent of lexical overlap. Only patterns that
/// identify an object or a written constraint participate in these checks.
struct LocalMemorySignals {
    private(set) var projects: Set<String>
    let identifiers: Set<String>
    let versions: Set<String>
    let environments: Set<String>
    let negative: Bool
    let reversingAction: Bool
    let focusText: String
    private let orderedVersions: [String]
    private let orderedEnvironments: [String]

    private static let projectPattern = try! NSRegularExpression(pattern:
        #"(?:项目|\bproject)\s*[：:]?\s*[「“"]([^」”"]{2,32})[」”"]|[「“"]([^」”"]{2,32})[」”"]\s*(?:项目|project\b)|项目\s*[：:]\s*([\p{Han}a-z0-9-]{2,12})|\b([a-z][a-z0-9-]{1,30})\s*项目|(?:切换到|切到|换到|改为|转到|针对|对于|给|为|在|向|替)?([\p{Han}]{2,8})\s*项目|\bproject(?:\s+|\s*[：:]\s*)([a-z][a-z0-9-]+)|\b([a-z][a-z0-9-]+)\s+project\b"#,
        options: .caseInsensitive)
    private static let versionPattern = try! NSRegularExpression(pattern:
        #"(?:(?<![a-z0-9])v(?:er\.?)?|\b(?:version|release|build)|版本|构建号)\s*[:：#]?\s*[0-9]+(?:[.][0-9a-z]+)*(?:[-+][0-9a-z]+(?:[.-][0-9a-z]+)*)?(?![a-z0-9])|(?<![0-9.])[0-9]+(?:\.[0-9]+){2,3}(?:[-+][0-9a-z]+(?:[.-][0-9a-z]+)*)?(?![a-z0-9.])|(?<![0-9.])[0-9]+(?:\.[0-9]+)?(?=\s*版)"#)
    private static let identifierPattern = try! NSRegularExpression(pattern:
        #"(?<![a-z0-9])[a-z]{1,12}[\t -]*[0-9]+[a-z0-9]*(?![a-z0-9])"#, options: [.caseInsensitive])
    private static let environmentPattern = try! NSRegularExpression(pattern:
        #"(?:生产|线上|测试|开发)(?:环境|服务器|服务|库|服)|(?:生产|线上)(?=(?:自动)?(?:回滚|部署|发布|变更|切流))|预发布(?:环境)?|演练(?:环境)?|沙箱|\b(?:production|prod|staging|preprod|sandbox|uat)\b|\b(?:test|dev|development)\s+(?:environment|env)\b"#)
    private static let negativePattern = try! NSRegularExpression(pattern:
        #"不(?!锈钢|干胶)|未(?!来)|勿|禁止|无须|无需|拒绝|避免|\bno\b(?!\s*\.?\s*\d)|\b(?:not|never|cannot|without|avoid|prohibit(?:ed)?|forbid(?:den)?|don't|doesn't|mustn't|can't)\b"#)
    private static let outputBoilerplate = try! NSRegularExpression(pattern:
        #"(?:不要|无需|无须|不必)(?:另外|另行|额外)?(?:解释|添加解释|说明原因|添加评论)|\b(?:(?:do not|don't) explain|without (?:any )?commentary|no additional explanation)\b"#,
        options: .caseInsensitive)

    static func hasSubstantiveRestriction(_ intent: String) -> Bool {
        let clean = replacing(outputBoilerplate, in: intent, with: " ")
        return !matches(negativePattern, in: clean).isEmpty
    }

    private static let conditional = try! NSRegularExpression(pattern:
        #"^\s*(?:(?:如果|假如|假设|若)\s*([^，,。；;：:\n]{2,72})(?=\s*[,，:：])|(?:当)?([^，,。；;：:\n]{2,72}?)(?:的时候|时)(?=\s*(?:[,，:：]|应|须|要|请|先|固定|总是|用|列|说明|记录))|(?:when|while|if|whenever|for)\s+([^,;:\n]{3,100})(?=\s*[,;:]))"#,
        options: .caseInsensitive)

    static func leadingCondition(in text: String) -> (premise: String, bodyStart: String.Index)? {
        guard let match = matches(conditional, in: text).first, let entire = Range(match.range, in: text),
              let premise = (1...3).compactMap({ Range(match.range(at: $0), in: text) }).first else { return nil }
        return (String(text[premise]), entire.upperBound)
    }

    static func withoutProjectQualifiers(_ text: String) -> String {
        replacing(projectPattern, in: text, with: " ")
    }
    private static let reverseActionPattern = try! NSRegularExpression(pattern:
        #"关闭|禁用|停用|撤销|撤回|\b(?:disable|disabled|deactivate|deactivated|revoke|revoked)\b"#)
    private static let materialPattern = try! NSRegularExpression(pattern:
        #"(?:[$€£¥￥]\s*|\b(?:usd|eur|cny|rmb|gbp|jpy)\s*)?[+−-]?\d+(?:[.,:/-]\d+)*(?:\s*(?:%|‰|°[cf]|公斤|千克|毫克|毫升|分钟|小时|天|个月|年|月|日|秒|吨|克|升|米|元|美元|英镑|欧元|人民币|件|台|箱|人|次|\b(?:kg|mg|g|ml|l|mm|cm|km|m|ms|s|h|hr|hours?|minutes?|days?|units?|lbs?|oz|usd|eur|cny|rmb|gbp|jpy)\b))?|(?:下|上|本|这)?(?:星期|礼拜|周)[一二三四五六日天]|(?:今|明|昨|后)天"#)
    private static let recipientPattern = try! NSRegularExpression(pattern:
        #"(?i:[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})|(?i:\b(?:to|give|tell|notify|email|cc))\s+([A-Z][a-z]+(?:\s+[A-Z][a-z]+)?)(?=$|[\s.,;!?])|(?:交给|发给|送给|转给|抄送给|收件人[：:])([\p{Han}]{2,4})(?=$|[\s，。！？、；,;:.!?])"#)
    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let englishDatePattern = try! NSRegularExpression(pattern:
        #"\b(?:(?:next|last|this)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|today|tomorrow|yesterday)\b"#)
    private static let hanQuantityPattern = try! NSRegularExpression(pattern:
        #"[零〇一二三四五六七八九十百千万亿两]+(?:点[零〇一二三四五六七八九]+)?\s*(?:个?月|日|年|点钟|分钟|小时|天|公斤|千克|毫克|毫升|秒|吨|克|升|米|万元|元|美元|英镑|欧元|人民币|件|台|箱|人|次)"#)
    private static let relativeDatePattern = try! NSRegularExpression(pattern: #"上个月|下个月|本月|这个月|上月|下月|上周|下周|本周|这周|上季度|下季度|本季度"#)
    private static let modelSubject = try! NSRegularExpression(pattern:
        #"(?:^|[，。；：,;:\s])([\p{Han}]{2,8}?)(?:项目|型号|编号|机型)?[「“:"\s]*$"#)
    private static let modelHeading = try! NSRegularExpression(pattern:
        #"(?:^|[。！？.!?；;\n])\s*(?<name>[\p{Han}]{2,14})\s*(?<separator>[|｜:：])\s*(?=[a-z]{1,12}[\t -]*[0-9])"#, options: [.caseInsensitive])
    private static let headingSeparators = CharacterSet(charactersIn: "|｜:：")
    private static let parentheticSubject = try! NSRegularExpression(pattern: #"^\s*[（(「“]([\p{Han}]{2,8})[）)」”]"#)
    private static let labelBoundary = CharacterSet(charactersIn: "，,；;：:。！？!?\n")
    private static let unsupportedModelLabels: Set<String> = ["项目", "型号", "机型", "编号", "规格", "设备", "本次", "待查", "记录", "报价", "说明", "参数"]
    private static let modelLead = try! NSRegularExpression(pattern: #"^(?:请|麻烦|检查|核实|核对|确认|查证|关于|查询|查看|针对)+"#)
    private struct Subject: Hashable {
        let name: String
        var heading = false

        func matches(_ other: Self) -> Bool {
            if name == other.name { return true }
            guard heading != other.heading else { return false }
            let title = heading ? name : other.name
            let short = heading ? other.name : name
            // A short label can be written as a longer heading, but two
            // different headings are kept distinct.
            return title.hasPrefix(short) && title.count - short.count <= 3
        }
    }
    private var modelSubjects: [String: Set<Subject>]
    private let detachedNames: Set<String>
    private static let genericProjectLabels: Set<String> = [
        "all", "current", "delivery", "each", "for", "from", "in", "management", "new", "plan", "planning",
        "scope", "schedule", "status", "summary", "timeline", "update", "the", "this", "that", "with",
        "当前", "全部", "现有", "相关", "新建", "每个", "其他"
    ]

    init(_ folded: String, projectText: String, isGenericWord: (String) -> Bool) {
        var names = Set<String>()
        var focus = projectText
        let mentions = projectText.contains("项目") || projectText.contains("project")
            ? Self.matches(Self.projectPattern, in: projectText) : []
        for match in mentions.reversed() {
            guard let name = Self.projectLabel(match, in: projectText), !isGenericWord(name),
                  // An article before “project” is never a name.
                  let range = Range(match.range, in: focus) else { continue }
            names.insert(name)
            focus.replaceSubrange(range, with: " ")
        }
        projects = names
        let withoutScalars = LocalMemoryRelations.withoutScalars(folded)
        orderedVersions = Self.fragments(Self.versionPattern, in: withoutScalars).map(Self.versionKey)
        versions = Set(orderedVersions)
        let unversioned = versions.isEmpty ? withoutScalars : Self.replacing(Self.versionPattern, in: withoutScalars, with: " ")
        let headings = unversioned.rangeOfCharacter(from: Self.headingSeparators) == nil ? [:] :
            Dictionary(uniqueKeysWithValues: Self.matches(Self.modelHeading, in: unversioned).compactMap { match in
                Range(match.range(withName: "name"), in: unversioned).map { (NSMaxRange(match.range), String(unversioned[$0])) }
            })
        var models: [String: Set<Subject>] = [:]
        for match in Self.matches(Self.identifierPattern, in: unversioned) {
            guard let span = Range(match.range, in: unversioned) else { continue }
            let value = unversioned[span]
            let prefix = value.prefix(while: \.isLetter)
            guard !isGenericWord(String(prefix)), !Self.genericProjectLabels.contains(String(prefix)),
                  // Prevent a word immediately before a standalone number from becoming an ID.
                  !value.contains(" ") || value.contains("-") || prefix.count <= 4 else { continue }
            let id = String(value.filter { $0.isLetter || $0.isNumber })
            let preceding = String(unversioned[..<span.lowerBound].suffix(18))
            let hasTrailingText = unversioned[span.upperBound...].contains(where: \.isLetter)
            var subjects = Set(names.map { Subject(name: $0) })
            if subjects.isEmpty {
                if let heading = headings[match.range.location], !Self.unsupportedModelLabels.contains(heading) {
                    subjects.insert(Subject(name: heading, heading: true))
                } else if let name = Self.subject(after: unversioned[span.upperBound...]) {
                    subjects.insert(Subject(name: name))
                } else if hasTrailingText, !preceding.isEmpty,
                          let match = Self.matches(Self.modelSubject, in: preceding).first,
                          let range = Range(match.range(at: 1), in: preceding) {
                    let label = Self.replacing(Self.modelLead, in: String(preceding[range]), with: "")
                    if label.count >= 2, !Self.unsupportedModelLabels.contains(label) { subjects.insert(Subject(name: label)) }
                }
            }
            models[id, default: []].formUnion(subjects)
        }
        identifiers = Set(models.keys)
        modelSubjects = models
        detachedNames = identifiers.isEmpty ? [] : Set(unversioned.components(separatedBy: Self.labelBoundary).compactMap { part in
            let label = part.trimmingCharacters(in: .whitespaces)
            guard (2...8).contains(label.count), label.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }),
                  !Self.unsupportedModelLabels.contains(label) else { return nil }
            return label
        })
        focusText = versions.isEmpty ? focus : Self.replacing(Self.versionPattern, in: focus, with: " ")
        orderedEnvironments = Self.fragments(Self.environmentPattern, in: folded).map(Self.environmentKey)
        environments = Set(orderedEnvironments)
        negative = !Self.matches(Self.negativePattern, in: folded).isEmpty
        reversingAction = !Self.matches(Self.reverseActionPattern, in: folded).isEmpty
    }

    private static func projectLabel(_ match: NSTextCheckingResult, in text: String) -> String? {
        (1..<match.numberOfRanges).lazy.compactMap { Range(match.range(at: $0), in: text) }
            .map { String(text[$0]).lowercased() }.first { !genericProjectLabels.contains($0) }
    }

    static func withoutProjectMentions(_ text: String, isGenericWord: (String) -> Bool) -> String {
        var content = text
        for match in matches(projectPattern, in: text).reversed() {
            guard let label = projectLabel(match, in: text), !isGenericWord(label),
                  let span = Range(match.range, in: content) else { continue }
            content.replaceSubrange(span, with: " ")
        }
        return content
    }

    private static func subject(after text: Substring) -> String? {
        guard text.first(where: { !$0.isWhitespace }).map({ "（(「“".contains($0) }) == true else { return nil }
        let tail = String(text.prefix(16))
        guard let match = matches(parentheticSubject, in: tail).first, let range = Range(match.range(at: 1), in: tail) else { return nil }
        let subject = String(tail[range])
        return unsupportedModelLabels.contains(subject) ? nil : subject
    }

    static func normalizingHeadingPipes(_ text: String) -> String {
        guard text.contains("|") || text.contains("｜") else { return text }
        var normalized = text
        for match in matches(modelHeading, in: text).reversed() {
            if let separator = Range(match.range(withName: "separator"), in: normalized),
               normalized[separator] == "|" || normalized[separator] == "｜" {
                normalized.replaceSubrange(separator, with: ":")
            }
        }
        return normalized
    }

    func resolvingModelSubjects(in candidates: some Sequence<Self>) -> Self {
        guard !detachedNames.isEmpty, modelSubjects.values.contains(where: \.isEmpty) else { return self }
        var resolved = self
        for id in identifiers where modelSubjects[id]?.isEmpty == true {
            let labels = Set(candidates.flatMap { $0.modelSubjects[id] ?? [] })
            let clues = detachedNames.map { Subject(name: $0) }.filter { hint in labels.contains { $0.matches(hint) } }
            resolved.modelSubjects[id, default: []].formUnion(clues)
        }
        return resolved
    }

    mutating func recognizeProjectLabels(_ labels: [(String, NSRegularExpression)], in text: String) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for (label, matcher) in labels where matcher.firstMatch(in: text, range: range) != nil {
            projects.insert(label)
        }
    }

    mutating func includeProject(_ name: String) { projects.insert(name) }

    private static func disjoint(_ left: Set<String>, _ right: Set<String>) -> Bool {
        !left.isEmpty && !right.isEmpty && left.isDisjoint(with: right)
    }

    func changesProject(from previous: Self) -> Bool {
        Self.disjoint(projects, previous.projects) || Self.disjoint(identifiers, previous.identifiers) || contradictsModels(previous)
    }

    func conflicts(with candidate: Self, fallback: Self? = nil) -> Bool {
        let switchesProject = fallback.map { changesProject(from: $0) } ?? false
        let inherited = switchesProject ? nil : fallback
        let project = projects.isEmpty ? inherited?.projects ?? [] : projects
        let code = identifiers.isEmpty ? inherited?.identifiers ?? [] : identifiers
        let version = versions.isEmpty ? inherited?.versions ?? [] : versions
        let environment = environments.isEmpty ? inherited?.environments ?? [] : environments
        return Self.disjoint(project, candidate.projects) || Self.disjoint(code, candidate.identifiers)
            || Self.disjoint(version, candidate.versions) || Self.disjoint(environment, candidate.environments)
            || contradictsModels(candidate) || (modelSubjects.values.allSatisfy(\.isEmpty)
                && inherited?.contradictsModels(candidate) == true)
    }

    private func contradictsModels(_ other: Self) -> Bool {
        modelSubjects.contains { id, subjects in
            guard let otherSubjects = other.modelSubjects[id], !subjects.isEmpty, !otherSubjects.isEmpty else { return false }
            return !subjects.contains { subject in otherSubjects.contains { subject.matches($0) } }
        }
    }

    func permitsComparison(_ other: Self, text: String, against otherText: String) -> Bool {
        guard projects == other.projects, identifiers == other.identifiers, !contradictsModels(other),
              orderedVersions == other.orderedVersions,
              orderedEnvironments == other.orderedEnvironments,
              negative == other.negative, reversingAction == other.reversingAction,
              Self.facts(in: text) == Self.facts(in: otherText) else { return false }
        let left = Self.recipients(in: text)
        let right = Self.recipients(in: otherText)
        if !left.isEmpty && !right.isEmpty { return left == right }
        return left.allSatisfy { otherText.contains($0.name) } && right.allSatisfy { text.contains($0.name) }
    }

    private struct Facts: Equatable {
        let measures: [String]
        let dates: [String]
        let identifiers: [String]
    }

    private static func facts(in text: String) -> Facts {
        // Keep literal identifier case and bind numeric quantities to their units.
        let widthFolded = text.folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let dated = LocalMemoryRelations.canonicalScalars(widthFolded.lowercased())
        let versionless = replacing(versionPattern, in: dated, with: " ")
        let measures = fragments(materialPattern, in: versionless).map { replacing(whitespace, in: $0, with: "") }
        let hanMeasures = fragments(hanQuantityPattern, in: text).map { replacing(whitespace, in: $0, with: "") }
        let dates = fragments(englishDatePattern, in: versionless) + fragments(relativeDatePattern, in: text)
        let originalIDs = fragments(identifierPattern, in: LocalMemoryRelations.withoutScalars(widthFolded)).filter { !$0.contains(" ") }
        return Facts(measures: measures + hanMeasures, dates: dates, identifiers: originalIDs.sorted())
    }

    private static let comparableAmount = try! NSRegularExpression(pattern:
        #"(?:[$€£¥￥]|\b(?:usd|eur|cad|cny|rmb|gbp|jpy)\s*)\s*[0-9][0-9.,]*|[0-9][0-9.,]*\s*(?:美元|加元|人民币|元|欧元|英镑|日元|公斤|千克|克|分钟|小时|件|台|箱|托|%|\b(?:usd|eur|cad|cny|rmb|gbp|jpy|kg|mg|lbs?|hours?|units?)\b)"#)
    private static let namedParty = try! NSRegularExpression(pattern: #"[甲乙丙丁]方|\bparty\s+[a-d]\b"#)
    private static let quotedLimit = try! NSRegularExpression(pattern:
        #"报价上限|报价封顶|最高报价|报价最高|限价|\b(?:quote ceiling|quotation ceiling|maximum quote|quote cap)\b"#)
    private static let settledAmount = try! NSRegularExpression(pattern:
        #"已结算|实付|已付款|已支付|结算金额|实际付款|\b(?:amount paid|settled amount|actual payment|already paid)\b"#)
    private static let perUnit = try! NSRegularExpression(pattern:
        #"(?:/|每|\bper\b)\s*(箱|托盘|托|件|套|公斤|千克|pallets?|cartons?|box(?:es)?|units?|packs?|kilograms?|kg)"#)

    struct ExplicitFacts {
        let amounts: Set<String>
        let parties: Set<String>
        let units: Set<String>
        let moneyRole: Int?

        init(_ text: String) {
            amounts = Set(LocalMemorySignals.fragments(comparableAmount, in: LocalMemoryRelations.canonicalScalars(text)).map {
                LocalMemorySignals.replacing(whitespace, in: $0, with: "")
            })
            parties = Set(LocalMemorySignals.fragments(namedParty, in: text))
            units = Set(LocalMemorySignals.matches(perUnit, in: text).compactMap { match in
                guard let range = Range(match.range(at: 1), in: text) else { return nil }
                switch text[range] {
                case "箱", "box", "boxes", "carton", "cartons": return "box"
                case "托", "托盘", "pallet", "pallets": return "pallet"
                case "件", "unit", "units": return "unit"
                case "套", "pack", "packs": return "pack"
                default: return "kg"
                }
            })
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let limit = quotedLimit.firstMatch(in: text, range: range) != nil
            let settled = settledAmount.firstMatch(in: text, range: range) != nil
            moneyRole = limit == settled ? nil : (limit ? 1 : 2)
        }

        func conflicts(with other: Self) -> Bool {
            LocalMemorySignals.disjoint(amounts, other.amounts) || LocalMemorySignals.disjoint(units, other.units) ||
                (!amounts.isEmpty && !other.amounts.isEmpty && moneyRole != nil && other.moneyRole != nil && moneyRole != other.moneyRole) ||
                (parties.count == 1 && other.parties.count == 1 && LocalMemorySignals.disjoint(parties, other.parties))
        }
    }

    static func explicitStyleConflict(_ current: String, _ saved: String) -> Bool {
        let pairs = [
            (#"简短|简明|精简|\b(?:concise|brief|short)\b"#, #"详尽|详细|全面展开|\b(?:detailed|comprehensive|in depth)\b"#),
            (#"(?:只用|改用|使用|写成|用)表格|\b(?:use|only as|as a) tables?\b"#, #"(?:只用|改用|使用|写成|用)(?:纯文本|段落)|\b(?:use|only as|as) (?:plain text|paragraphs)\b"#)
        ]
        return pairs.contains { first, second in
            let left = current.range(of: first, options: .regularExpression) != nil
            let right = current.range(of: second, options: .regularExpression) != nil
            guard left != right else { return false }
            return saved.range(of: left ? second : first, options: .regularExpression) != nil
        }
    }

    private struct Recipient: Equatable {
        let name: String
        let copied: Bool
    }

    private static func recipients(in text: String) -> [Recipient] {
        matches(recipientPattern, in: text).compactMap { match in
            let range = (1..<match.numberOfRanges).map { match.range(at: $0) }
                .first { $0.location != NSNotFound } ?? match.range
            guard let nameRange = Range(range, in: text), let matchRange = Range(match.range, in: text) else { return nil }
            let prefix = text[matchRange.lowerBound..<nameRange.lowerBound].lowercased()
            return Recipient(name: String(text[nameRange]), copied: prefix.hasPrefix("cc ") || prefix.hasPrefix("抄送"))
        }
    }

    private static func versionKey(_ value: String) -> String {
        String(value.drop(while: { !$0.isNumber }))
            .replacingOccurrences(of: " ", with: "")
    }

    private static func environmentKey(_ value: String) -> String {
        if value.hasPrefix("生产") || value.hasPrefix("线上") { return "production" }
        if value.hasPrefix("测试") { return "test" }
        if value.hasPrefix("开发") { return "development" }
        switch value {
        case "production", "prod": return "production"
        case "staging", "preprod", "预发布", "预发布环境": return "staging"
        case "演练", "演练环境": return "drill"
        case "沙箱": return "sandbox"
        default: return value.split(whereSeparator: \.isWhitespace).first.map {
            $0 == "dev" ? "development" : String($0)
        } ?? value
        }
    }

    static func matches(_ regex: NSRegularExpression, in text: String) -> [NSTextCheckingResult] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func fragments(_ regex: NSRegularExpression, in text: String) -> [String] {
        matches(regex, in: text).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    static func replacing(_ regex: NSRegularExpression, in text: String, with substitute: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: substitute)
    }
}
