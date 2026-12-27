import Foundation

/// Keep written constraints attached to nearby text. Comparison requires
/// evidence for the same binding. Retrieval can also use an unqualified note.
struct LocalMemoryRelations {
    private enum Kind: String, CaseIterable {
        case date, clock, money, count, mass, volume, duration, rate, permission, assertion, state, role
    }

    private struct Binding {
        let kind: Kind
        let value: String
        let scope: String
        let leadingScope: String
        var followingScope = ""
    }

    private struct Order {
        let first: String
        let second: String
        let explicit: Bool
    }

    private struct Transfer {
        enum Action: Int, CaseIterable {
            case send, publish, submit, upload
        }
        enum Intent {
            case execute, prohibit, checkRule
        }

        let action: Action
        let object: String
        let recipient: String
        let intent: Intent

        func sameObject(as other: Self) -> Bool {
            action == other.action && !object.isEmpty && !other.object.isEmpty &&
                sameScope(object, other.object)
        }

        func covers(_ other: Self) -> Bool {
            sameObject(as: other) &&
                (other.recipient.isEmpty || (!recipient.isEmpty && sameScope(recipient, other.recipient)))
        }
    }

    private static let absolute = #"(?<![a-z0-9.])(?<!版本)(?<!版本[ :：])(?<!构建号)(?<!构建号[ :：])(?<!version )(?<!release )(?<!build )(?<!v )(?:(?:[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2})|[0-9]{4}年[0-9]{1,2}月[0-9]{1,2}[日号])(?![0-9.])"#
    private static let relative = #"[0-9]{1,2}月[0-9]{1,2}[日号]|(?:上|下|本|这)?(?:星期|礼拜|周)[一二三四五六日天]|(?:今|明|昨|后)天|\b(?:(?:next|last|this)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|today|tomorrow|yesterday)\b"#
    private static let absoluteDate = try! NSRegularExpression(pattern: absolute)
    private static let number = #"[-+−]?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?"#
    private static let measure = #"(?<![a-z0-9])"# + number + #"\s*"#
    private static let currency = #"(?:[$€£¥]|(?<![a-z0-9])(?:usd|eur|gbp|rmb|cny|jpy))"#
    private static let money = currency + #"\s*"# + number + "|" + measure
        + #"(?:人民币|美元|欧元|英镑|日元|万元|元|(?:usd|eur|gbp|rmb|cny|jpy)(?![a-z0-9]))"#
    private static let movedExclusion = try! NSRegularExpression(pattern:
        "(" + money + #"),((?<topic>\p{Han}{2,8})\p{Han}{2,16})\(((?:未|不)含\k<topic>)\)$"#,
        options: .caseInsensitive)
    private static let spacedExclusion = try! NSRegularExpression(pattern:
        #"(?:(?<=\p{Han})\s+)?("# + money + #")\s*(?=(?:未|不)含)"#, options: .caseInsensitive)
    private static let scalars = [
        "(?<date>" + absolute + "|" + relative + ")",
        #"(?<clock>(?<![a-z0-9])[0-9]{1,2}(?:[:：][0-9]{2}|[时点](?:半|[0-9]{1,2}分)?))"#,
        "(?<money>" + money + ")",
        "(?<count>" + measure + #"(?:件|台|箱|份|套|支|包|张|人|次|(?:units?|pcs?)(?![a-z0-9])))"#,
        "(?<mass>" + measure + #"(?:千克|公斤|毫克|克|吨|(?:kg|mg|g|lbs?|oz)(?![a-z0-9])))"#,
        "(?<volume>" + measure + #"(?:毫升|升|(?:ml|l)(?![a-z0-9])))"#,
        "(?<duration>" + measure + #"(?:小时|分钟|秒|天|(?:hours?|hrs?|minutes?|days?|ms)(?![a-z0-9])))"#,
        "(?<rate>" + measure + "(?:%|‰))"
    ].joined(separator: "|")
    private static let scalarPattern = try! NSRegularExpression(pattern: scalars, options: [.caseInsensitive])
    private static let numberToken = try! NSRegularExpression(pattern: number)
    private static let place = try! NSRegularExpression(pattern:
        #"(?:地点[：:]\s*|(?:^|[，,；;\s])(?:在|到|于)?)[\p{Han}]{2,8}(?:广场|公园|车站|机场|大厅|校门|南门|北门|东门|西门)(?=集合|见面|碰面|[，。；：,;\s]|$)"#)
    private static let permission = #"尚未(?:获得|得到)?(?:获准|获批|批准|授权|许可)|未(?:经|获|被)(?:准许|准|批准|批|授权|许可)|(?:须经|待|需要)(?:批准|授权|许可)|禁止|不(?:得|准|允许|可以|能|可)|(?:请勿|勿|别|不要|不应)(?=(?:把|将)?[^，。；!！?？]{0,36}(?:发送|发给|发布|交给|转发|提交|上传|执行))|必须|仅限|(?:仅|只)(?:允许|可|能)|已(?:获准|获批|批准|授权)|允许|准许|可以|获准|\b(?:not yet approved|must not|may not|not allowed|do not|don't|never|may|must|permitted|authorized|approved)\b"#
    private static let constraint = try! NSRegularExpression(pattern: scalars + "|(?<permission>" + permission + ")" +
        #"|(?<assertion>(?:暂时|已经|确已|明确)?不(?=确认|执行|提交|发出|发送|启用|签收)|(?:暂时|已经|确已|明确)(?=确认|执行|提交|发出|发送|启用|签收))"#
        + #"|(?<state>启用|停用|开启|禁用|\b(?:enable|disable|re-enable|activate|deactivate)\b)"#)
    private static let compact = try! NSRegularExpression(pattern:
        #"请帮忙|请将|请把|麻烦|务必|安排在|定于|(?<=手动|自动)执行|请|[的在于把将]|\b(?:please|the|a|at|on|in|of|for|to)\b|[\p{P}\p{Z}\s]+"#)
    private static let englishWords = try! NSRegularExpression(pattern: #"[a-z]+"#)
    private static let mode = try! NSRegularExpression(pattern: #"(?<manual>手动(?:执行)?|manually|manual)|(?<automatic>自动(?:执行)?|automatically|automatic)"#)
    private static let role = try! NSRegularExpression(pattern:
        #"^(?:由)?([\p{Han}]{1,8})(?:负责|承担|经办)[：:]?|^(?:请)?(?:核对|核实|确认|查看|查询|列出)?(?:由)?([甲乙丙丁](?:方)?)[：:\s]?"#)
    private static let copula = try! NSRegularExpression(pattern: #"^(?:是|为|的)|(?:是|为|定于|约在)$"#)
    private static let directional = try! NSRegularExpression(pattern: #"从|向|给|由|先|再|前|后"#)
    private static let forward = try! NSRegularExpression(pattern: #"先(.+?)(?:然后|随后|后再|再)(.+)"#)
    private static let inverse = try! NSRegularExpression(pattern: #"^(.+?)(?:之前|前)[，,\s]*(?:请)?先(.+)"#)
    private static let relativeOrder = try! NSRegularExpression(pattern: #"^(.{2,}?)(之前|之后|以后|前|后)[，,\s]*(.{2,})$"#)
    private static let positionedOrder = try! NSRegularExpression(pattern:
        #"^(.{2,}?)(?:应当|应该|必须|务必|需要|应|须|需|要)?在(.{2,}?)(之前|之后|以前|以后|前|后)(.*)$"#)
    private static let englishOrder = try! NSRegularExpression(pattern: #"^(.+?)\s+(before|after|prior to|following)\s+(.+)$"#)
    private static let leadingEnglishOrder = try! NSRegularExpression(pattern: #"^(before|after|prior to|following)\s+(.+?),\s*(.+)$"#)
    private static let leadingOrderConnector = try! NSRegularExpression(pattern:
        #"^(?:before|after|prior to|following)\b|(?:之前|之后|以前|以后|前|后)$"#)
    private static let followingOrderConnector = try! NSRegularExpression(pattern: #"^(?:再|随后|然后|后再|then\b)"#)
    private static let orderWrapper = try! NSRegularExpression(pattern:
        #"(?:应当|应该|必须|务必|需要|应|须)$|\b(?:must|should|shall|be|is|are|completed|complete|finish)\b"#)
    private static let leadingOrderAction = try! NSRegularExpression(pattern:
        #"^(归档|登记|签收|提交|核对|检查|确认|发出|发送|打印|盖章|验收)([\p{Han}]{2,})$"#)
    private static let orderLeadIn = try! NSRegularExpression(pattern:
        #"^(?:(?:才|先|随后|接着|然后|再)?(?:完成|进行)|才|先|随后|接着|然后|再)(?=\p{Han}{2,})"#)
    private static let openingPlacement = try! NSRegularExpression(pattern:
        #"(?:把|将)([^，。！？]{2,45}?)(?:放|写|移|排)(?:在|到)?(?:第一句|第一段|首句|首段|开头|开篇)|(?:第一句|第一段|首句|首段|开头|开篇)(?:要|应|先|须)?(?:写|说|交代|说明|列出|列|放|强调)([^，。！？]{2,45})$"#)
    private static let boundary = CharacterSet(charactersIn: "，,。；;！？!?\n")
    private static let groupingComma = try! NSRegularExpression(pattern: #"(?<=\d),(?=\d{3}(?:\D|$))"#)
    private static let sentence = try! NSRegularExpression(pattern: #"(?:(?<=\d)\.(?=\d)|[^.。；;！？!?\n])+[.。；;！？!?]?"#)
    private static let inquiry = try! NSRegularExpression(pattern:
        #"[?？]$|(?:吗|么)[。！!]?$|^(?:请问|能否|可否|是否|能不能|\b(?:can|could|should|may|whether|is it)\b)"#)
    private static let transferVerbs = [
        #"转发给?|发送给?|发给|交给|交付给?|寄给|传给|分发给?|\b(?:send|sent|e-?mail|forward|share|deliver|distribute)(?:s|ed|ing)?\b"#,
        #"发布|公布|公开发布|\b(?:publish|release)(?:s|d|ed|ing)?\b"#,
        #"提交|呈交|\b(?:submit|submitted|submitting|submits)\b"#,
        #"上传|\bupload(?:s|ed|ing)?\b"#
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let transferRecipient = try! NSRegularExpression(pattern:
        #"(?:^|\s+)(?:to|with|for)\s+|^[给到至]"#)
    private static let recipientBeforeTransfer = try! NSRegularExpression(pattern: #"(?:向|给)([^，。\s]{2,24})$"#)
    private static let objectBeforeRecipient = try! NSRegularExpression(pattern: #"^(.{2,48}?)(?:给|至|到)([^，。\s]{2,24})$"#)
    private static let objectIntroduction = try! NSRegularExpression(pattern: #"^.*(?:把|将)"#)
    private static let recipientInquiry = try! NSRegularExpression(pattern:
        #"遵守|遵循|遵照|依据|按(?:照)?[^，。]{0,14}(?:规则|规定|要求)|(?:查询|核对|请问).{0,24}(?:规则|规定|权限|是否允许|是否可以)|^(?:请问\s*)?(?:能否|可否|是否允许|是否可以|能不能)(?!\s*(?:帮忙|麻烦|请|替我|帮我|你|您))|(?:可以|能否|可否|是否允许|能不能)(?!(?:帮忙|麻烦|请|替我|帮我|你|您)).{1,45}(?:吗|么)$|\b(?:comply with|adhere to|follow)\b.{0,40}\b(?:rule|rules|policy|guidelines)\b|\b(?:can|may|could) (?:i|we|one)\b|\b(?:is|are)\b.{0,55}\b(?:permitted|allowed|prohibited)\b|\b(?:who|which recipients?)\b.{0,35}\b(?:can|may)\b"#)
    private static let edgeWords: Set<String> = ["完成", "集合", "开始", "结束", "发生", "为准", "进行", "左右", "以上", "以下",
        "日期", "日期为", "时间", "时间为", "安排", "暂定", "约定"]

    private var bindings: [Binding] = []
    private var order: [Order] = []
    private var opening: [String] = []
    private var transfers: [Transfer] = []

    init(_ text: String, checkingTransfers: Bool = false) {
        let text = text.contains(",") ? LocalMemorySignals.replacing(Self.groupingComma, in: text, with: "") : text
        // The short record limit usually makes this a single clause. Skip the
        // relationship patterns when the record has no possible marker.
        let hasBindings = text.rangeOfCharacter(from: .decimalDigits) != nil || text.contains("day") || text.contains("tomorrow")
            || text.contains("负责") || text.contains("承担") || text.contains("经办")
            || ["周", "星期", "礼拜", "天", "甲", "乙", "丙", "丁", "准", "批", "授权", "许可", "允许", "可以",
                "必须", "仅限", "不得", "禁止", "不", "暂时", "已经", "启用", "停用", "开启", "禁用",
                "请", "转发", "发给", "发送", "交给", "提交", "发布", "上传",
                "enable", "disable", "may", "must", "authorized", "approved", "permitted", "allowed",
                "send", "share", "forward", "upload", "publish", "submit", "release", "do not", "don't", "never"]
                .contains(where: text.contains)
        let hasOrder = ["先", "前", "后", "第一句", "第一段", "首句", "首段", "开头", "开篇",
                        "before", "after", "prior to", "following"].contains(where: text.contains)
        guard hasBindings || hasOrder || checkingTransfers else { return }
        for sentence in LocalMemorySignals.fragments(Self.sentence, in: text) {
            let isInquiry = Self.isRuleInquiry(sentence)
            let pieces: [String]
            if let condition = LocalMemorySignals.leadingCondition(in: sentence) {
                pieces = [String(sentence[..<condition.bodyStart]), String(sentence[condition.bodyStart...])]
            } else {
                pieces = [sentence]
            }
            let clauses = pieces.flatMap { $0.components(separatedBy: Self.boundary) }.map {
                LocalMemorySignals.withoutProjectQualifiers($0).trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            for (index, clause) in clauses.enumerated() {
                let next = index + 1 < clauses.count ? clauses[index + 1] : ""
                let previous = index > 0 ? clauses[index - 1] : ""
                let task = clause.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
                let ruleRequest = checkingTransfers && !LocalMemorySignals.matches(Self.recipientInquiry, in: task).isEmpty
                if hasBindings { addBindings(clause, previous: previous, next: next, isInquiry: ruleRequest || (next.isEmpty && isInquiry)) }
                if checkingTransfers { transfers.append(contentsOf: Self.readTransfers(task, checkingRule: ruleRequest)) }
                if hasOrder {
                    if let match = LocalMemorySignals.matches(Self.openingPlacement, in: clause).first,
                       let range = (1...2).compactMap({ Range(match.range(at: $0), in: clause) }).first {
                        opening.append(Self.context(clause[range]))
                    }
                    if let relation = Self.readOrder(clause) {
                        order.append(relation)
                    } else if !next.isEmpty, Self.joinsOrder(clause, next), let relation = Self.readOrder(clause + "," + next) {
                        order.append(relation)
                    }
                }
            }
        }
    }

    static func isRuleInquiry(_ text: String) -> Bool {
        !LocalMemorySignals.matches(inquiry, in: text.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty
    }

    private static func readTransfers(_ text: String, checkingRule: Bool) -> [Transfer] {
        Transfer.Action.allCases.compactMap { action in
            guard let verb = LocalMemorySignals.matches(transferVerbs[action.rawValue], in: text).first,
                  let range = Range(verb.range, in: text) else { return nil }
            let lead = String(text[..<range.lowerBound])
            let tail = String(text[range.upperBound...])
            let banned = LocalMemorySignals.matches(constraint, in: text).contains { match in
                guard kind(of: match) == .permission, let span = Range(match.range, in: text),
                      span.upperBound <= range.lowerBound else { return false }
                return value(text[span], kind: .permission) == "prohibited"
            } || LocalMemorySignals.hasSubstantiveRestriction(lead)
            let object: String
            let recipient: String
            if text[range].unicodeScalars.first?.properties.isIdeographic == true {
                let unwrapped = LocalMemorySignals.replacing(objectIntroduction, in: lead, with: "")
                if let before = LocalMemorySignals.matches(recipientBeforeTransfer, in: unwrapped).first,
                   let role = Range(before.range(at: 1), in: unwrapped),
                   let whole = Range(before.range, in: unwrapped), !tail.isEmpty {
                    recipient = String(unwrapped[role])
                    let earlierObject = unwrapped[..<whole.lowerBound]
                    object = earlierObject.isEmpty || unwrapped == lead ? tail : String(earlierObject)
                } else if !text[range].hasSuffix("给"), let split = LocalMemorySignals.matches(objectBeforeRecipient, in: tail).first,
                          let subject = Range(split.range(at: 1), in: tail), let role = Range(split.range(at: 2), in: tail) {
                    object = String(tail[subject])
                    recipient = String(tail[role])
                } else {
                    object = LocalMemorySignals.replacing(constraint, in: unwrapped, with: "")
                    recipient = LocalMemorySignals.replacing(transferRecipient, in: tail, with: "")
                }
            } else if let delimiter = LocalMemorySignals.matches(transferRecipient, in: tail).first,
                      let target = Range(delimiter.range, in: tail) {
                let followingVerb = tail[..<target.lowerBound].trimmingCharacters(in: .whitespaces)
                object = followingVerb.isEmpty ? LocalMemorySignals.replacing(constraint, in: lead, with: "") : followingVerb
                recipient = String(tail[target.upperBound...])
            } else {
                object = tail
                recipient = ""
            }
            let destination = recipient.trimmingCharacters(in: CharacterSet(charactersIn: "吗么呢?？").union(.whitespaces))
            let intent: Transfer.Intent = banned ? .prohibit : (checkingRule ? .checkRule : .execute)
            return Transfer(action: action, object: context(object[...]), recipient: context(destination[...]), intent: intent)
        }
    }

    func checksTransferRule(in candidate: Self) -> Bool {
        transfers.contains { request in
            request.intent == .checkRule && candidate.transfers.contains { request.covers($0) }
        }
    }

    func permitsAutomaticUse(of candidate: Self) -> Bool {
        for request in transfers where !request.recipient.isEmpty {
            let alternatives = candidate.transfers.filter { request.sameObject(as: $0) && !$0.recipient.isEmpty }
                if !alternatives.isEmpty && !alternatives.contains(where: { request.covers($0) }) { return false }
        }
        // A matching subject can rank a prohibition highly, but only an
        // aligned negative instruction or a rule request makes it applicable.
        let prohibitions = candidate.transfers.filter { $0.intent == .prohibit }
        return prohibitions.allSatisfy { banned in
            let relevant = transfers.filter { $0.covers(banned) }
            return relevant.contains { $0.intent != .execute } && !relevant.contains { $0.intent == .execute }
        }
    }

    private static func joinsOrder(_ first: String, _ second: String) -> Bool {
        // A comma joins two steps only when the wording connects them.
        return !LocalMemorySignals.matches(leadingOrderConnector, in: first).isEmpty ||
            (first.contains("先") && !LocalMemorySignals.matches(followingOrderConnector, in: second).isEmpty)
    }

    static func focusText(_ text: String) -> String {
        var focus = withoutScalars(text)
        if text.contains("集合") || text.contains("地点") || text.contains("见面") {
            focus = LocalMemorySignals.replacing(place, in: focus, with: " ")
        }
        return focus
    }

    static func withoutScalars(_ text: String) -> String {
        LocalMemorySignals.replacing(scalarPattern, in: text, with: " ")
    }

    // Move a final exclusion note back to the amount only if the adjacent
    // clause names the very same charge. All other words remain in place.
    static func normalizingAmountExclusion(_ text: String) -> String {
        guard text.contains("未含") || text.contains("不含") else { return text }
        let inline = text.hasSuffix(")") ? LocalMemorySignals.replacing(movedExclusion, in: text, with: "$1$4,$2") : text
        return LocalMemorySignals.replacing(spacedExclusion, in: inline, with: "$1")
    }

    static func canonicalScalars(_ text: String) -> String {
        var result = text
        for match in LocalMemorySignals.matches(scalarPattern, in: text).reversed() {
            guard let range = Range(match.range, in: result), let kind = kind(of: match) else { continue }
            // Only rewrite standalone dates, leaving weekdays and their grammar intact.
            if kind == .date {
                if !LocalMemorySignals.matches(absoluteDate, in: String(result[range])).isEmpty {
                    result.replaceSubrange(range, with: dateValue(result[range]))
                }
            } else if kind != .clock {
                result.replaceSubrange(range, with: numericValue(result[range]))
            }
        }
        return result
    }

    private static func kind(of match: NSTextCheckingResult) -> Kind? {
        Kind.allCases.first { $0 != .role && match.range(withName: $0.rawValue).location != NSNotFound }
    }

    private mutating func addBindings(_ clause: String, previous: String, next: String, isInquiry: Bool) {
        if let match = LocalMemorySignals.matches(Self.role, in: clause).first,
           let full = Range(match.range, in: clause),
           let key = (1..<match.numberOfRanges).compactMap({ Range(match.range(at: $0), in: clause) }).first {
            bindings.append(Binding(kind: .role, value: Self.context(clause[key]),
                                    scope: Self.context(clause[full.upperBound...]), leadingScope: ""))
        }
        let located = LocalMemorySignals.matches(Self.constraint, in: clause).compactMap { match -> (Kind, Range<String.Index>)? in
            guard let kind = Self.kind(of: match), let span = Range(match.range, in: clause) else { return nil }
            return (kind, span)
        }
        for (index, match) in located.enumerated() {
            let (kind, span) = match
            if isInquiry && kind == .permission { continue }
            let right = index + 1 == located.count ? clause.endIndex : located[index + 1].1.lowerBound
            let left = index == 0 ? clause.startIndex : located[index - 1].1.upperBound
            var suffix = clause[span.upperBound..<right].drop(while: \.isWhitespace)
            let timeBound = kind == .date || kind == .clock ? Self.dateBound(&suffix) : ""
            let numeric = [.money, .count, .mass, .volume, .duration, .rate].contains(kind)
            let date = kind == .date || kind == .clock
            let after = Self.context(suffix, quantity: numeric, leading: true, date: date)
            let before = Self.context(clause[left..<span.lowerBound], quantity: numeric, leading: false, date: date)
            let value = Self.value(clause[span], kind: kind) + timeBound
            let scope = after.isEmpty ? before : after
            let following: String
            if scope.isEmpty && kind == .date {
                following = Self.context(next[...])
            } else if scope.isEmpty && (kind == .permission || kind == .assertion) {
                following = Self.context(previous[...])
            } else {
                following = scope
            }
            bindings.append(Binding(kind: kind, value: value, scope: following,
                                    leadingScope: numeric || date ? before : "", followingScope: date ? after : ""))
        }
    }

    private static func dateBound(_ scope: inout Substring) -> String {
        for (prefix, bound) in [("之前", "前"), ("前", "前"), ("之后", "后"), ("以后", "后"), ("后", "后"), ("起", "起")] {
            if scope.hasPrefix(prefix) {
                scope = scope.dropFirst(prefix.count)
                return bound
            }
        }
        return ""
    }

    private static func dateValue(_ text: Substring) -> String {
        let parts = text.split { !$0.isASCII || !$0.isNumber }
        if parts.count == 3, parts[0].count == 4 {
            return parts.compactMap { Int($0).map(String.init) }.joined(separator: "-")
        }
        return String(text.filter { !$0.isWhitespace }).replacingOccurrences(of: "星期", with: "周")
            .replacingOccurrences(of: "礼拜", with: "周")
    }

    private static func numericValue(_ text: Substring, unitLast: Bool = false) -> String {
        let compact = String(text.filter { !$0.isWhitespace })
        guard let match = LocalMemorySignals.matches(numberToken, in: compact).first,
              let number = Range(match.range, in: compact) else { return compact }
        let digits = compact[number].replacingOccurrences(of: ",", with: "")
        let unit = compact[..<number.lowerBound] + compact[number.upperBound...]
        // Keep value precision. Decimal conversion could round long identifiers.
        let parts = digits.drop(while: { "+−-".contains($0) }).split(separator: ".", omittingEmptySubsequences: false)
        let integral = parts.first?.drop(while: { $0 == "0" }) ?? ""
        let fraction = parts.count > 1 ? String(parts[1].reversed().drop(while: { $0 == "0" }).reversed()) : ""
        let sign = digits.hasPrefix("-") || digits.hasPrefix("−") ? "-" : ""
        let value = sign + (integral.isEmpty ? "0" : String(integral)) + (fraction.isEmpty ? "" : "." + fraction)
        // Currency signs and letter codes stay ahead of digits so a second
        // reading recognizes the same dimension instead of an identifier.
        if !unitLast, let first = compact.first, first.isLetter || "$€£¥".contains(first) { return unit + value }
        return value + unit
    }

    private static func value(_ text: Substring, kind: Kind) -> String {
        if kind == .date { return dateValue(text) }
        if kind == .assertion { return text.contains("不") ? "negative" : "affirmed" }
        if kind == .state { return ["停用", "禁用", "disable", "deactivate"].contains(text) ? "inactive" : "active" }
        if kind == .permission {
            if ["不得", "不准", "不允许", "不可以", "不能", "不可", "禁止", "请勿", "勿", "别", "不要", "不应",
                "must not", "may not", "not allowed", "do not", "don't", "never"].contains(text) {
                return "prohibited"
            }
            if text.hasPrefix("未") || text.hasPrefix("尚未") || text.hasPrefix("待") || text == "not yet approved" {
                return "pending"
            }
            if text.hasPrefix("须经") || text.hasPrefix("需要") || text == "必须" || text == "must" { return "required" }
            if text.hasPrefix("仅") || text.hasPrefix("只") { return "restricted" }
            return "allowed"
        }
        if kind == .clock { return String(text.filter { !$0.isWhitespace }) }
        return numericValue(text, unitLast: true)
    }

    private static func context(_ text: Substring, quantity: Bool = false, leading: Bool = true, date: Bool = false) -> String {
        if quantity && text.unicodeScalars.allSatisfy(\.isASCII) {
            let spaced = LocalMemorySignals.replacing(compact, in: String(text), with: " ")
            let words = LocalMemorySignals.fragments(englishWords, in: spaced)
            return (leading ? words.prefix(2) : words.suffix(2)).joined(separator: " ")
        }
        let compacted = LocalMemorySignals.replacing(compact, in: String(text), with: "")
        let content = date ? LocalMemorySignals.replacing(copula, in: compacted, with: "") : compacted
        return edgeWords.contains(content) ? "" : content
    }

    private static func readOrder(_ text: String) -> Order? {
        if let match = LocalMemorySignals.matches(positionedOrder, in: text).first,
           let main = Range(match.range(at: 1), in: text), let anchor = Range(match.range(at: 2), in: text),
           let direction = Range(match.range(at: 3), in: text), let tail = Range(match.range(at: 4), in: text) {
            let prefix = LocalMemorySignals.replacing(orderWrapper, in: String(text[main]), with: "")
            let action = context(prefix[...]) + context(text[tail])
            let event = context(text[anchor])
            if !action.isEmpty && !event.isEmpty {
                let before = text[direction].hasSuffix("前")
                return before ? Order(first: action, second: event, explicit: false) : Order(first: event, second: action, explicit: false)
            }
        }
        if let match = LocalMemorySignals.matches(englishOrder, in: text).first,
           let main = Range(match.range(at: 1), in: text), let direction = Range(match.range(at: 2), in: text),
           let anchor = Range(match.range(at: 3), in: text) {
            let action = LocalMemorySignals.replacing(orderWrapper, in: String(text[main]), with: " ")
            let event = LocalMemorySignals.replacing(orderWrapper, in: String(text[anchor]), with: " ")
            let first = context(action[...]), second = context(event[...])
            if !first.isEmpty && !second.isEmpty {
                let before = ["before", "prior to"].contains(String(text[direction]))
                return before ? Order(first: first, second: second, explicit: false) : Order(first: second, second: first, explicit: false)
            }
        }
        if let match = LocalMemorySignals.matches(leadingEnglishOrder, in: text).first,
           let direction = Range(match.range(at: 1), in: text), let anchor = Range(match.range(at: 2), in: text),
           let main = Range(match.range(at: 3), in: text) {
            let event = context(text[anchor]), action = context(text[main])
            if !event.isEmpty && !action.isEmpty {
                let before = ["before", "prior to"].contains(String(text[direction]))
                return before ? Order(first: action, second: event, explicit: false) : Order(first: event, second: action, explicit: false)
            }
        }
        for (regex, flip) in [(inverse, true), (forward, false)] {
            guard let match = LocalMemorySignals.matches(regex, in: text).first,
                  let a = Range(match.range(at: 1), in: text), let b = Range(match.range(at: 2), in: text) else { continue }
            let first = context(text[a]), second = context(text[b])
            if !first.isEmpty && !second.isEmpty {
                return flip ? Order(first: second, second: first, explicit: true) : Order(first: first, second: second, explicit: true)
            }
        }
        if let match = LocalMemorySignals.matches(relativeOrder, in: text).first,
           let a = Range(match.range(at: 1), in: text), let direction = Range(match.range(at: 2), in: text),
           let b = Range(match.range(at: 3), in: text) {
            let first = context(text[a]), second = context(text[b])
            let flip = text[direction].hasSuffix("前")
            return flip ? Order(first: second, second: first, explicit: false) : Order(first: first, second: second, explicit: false)
        }
        return nil
    }

    private static func sameScope(_ first: String, _ second: String) -> Bool {
        if first == second { return true }
        return min(first.count, second.count) >= 2 && (first.contains(second) || second.contains(first))
    }

    private static func sameOrderStep(_ first: String, _ second: String) -> Bool {
        if sameScope(first, second) { return true }
        func normalized(_ step: String) -> String {
            let action = LocalMemorySignals.replacing(orderLeadIn, in: step, with: "")
            return LocalMemorySignals.replacing(leadingOrderAction, in: action, with: "$2$1")
        }
        return sameScope(normalized(first), normalized(second))
    }

    private static func sameBindingScope(_ first: Binding, _ second: Binding) -> Bool {
        if sameScope(first.scope, second.scope) { return true }
        guard first.kind == .date || first.kind == .clock else { return false }
        let lhs = first.leadingScope + first.followingScope
        let rhs = second.leadingScope + second.followingScope
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        // Moving a topic around its date can rotate two intact fragments.
        // Directional and ordered phrases need the ordinary role comparison.
        guard LocalMemorySignals.matches(directional, in: lhs).isEmpty,
              LocalMemorySignals.matches(directional, in: rhs).isEmpty else { return false }
        return (!first.leadingScope.isEmpty && !first.followingScope.isEmpty
                && rhs == first.followingScope + first.leadingScope)
            || (!second.leadingScope.isEmpty && !second.followingScope.isEmpty
                && lhs == second.followingScope + second.leadingScope)
    }

    func permitsComparison(_ other: Self) -> Bool {
        guard bindings.count == other.bindings.count, !reversesOrder(other) else { return false }
        var remaining = other.bindings
        for binding in bindings {
            guard let index = remaining.firstIndex(where: {
                $0.kind == binding.kind && $0.value == binding.value && Self.sameBindingScope($0, binding)
            }) else { return false }
            remaining.remove(at: index)
        }
        func preservesExplicitOrder(_ source: [Order], in target: [Order]) -> Bool {
            source.filter(\.explicit).allSatisfy { step in
                target.contains { Self.sameOrderStep(step.first, $0.first) && Self.sameOrderStep(step.second, $0.second) }
            }
        }
        return preservesExplicitOrder(order, in: other.order) && preservesExplicitOrder(other.order, in: order)
    }

    func conflicts(with candidate: @autoclosure () -> Self) -> Bool {
        guard !bindings.isEmpty || !order.isEmpty || !opening.isEmpty || !transfers.isEmpty else { return false }
        let other = candidate()
        if transfers.contains(where: { current in
            other.transfers.contains { earlier in
                let conflicting = (current.intent == .execute && earlier.intent == .prohibit) ||
                    (current.intent == .prohibit && earlier.intent == .execute)
                return conflicting && (current.covers(earlier) || earlier.covers(current))
            }
        }) { return true }
        for binding in bindings {
            guard !binding.scope.isEmpty else { continue }
            if binding.kind == .permission && other.bindings.contains(where: { Self.opposesExclusiveMode(binding, $0) }) { return true }
            let numeric = [.money, .count, .mass, .volume, .duration, .rate].contains(binding.kind)
            let peers = other.bindings.filter {
                $0.kind == binding.kind && (Self.sameScope($0.scope, binding.scope)
                    || (numeric && !binding.leadingScope.isEmpty && Self.sameScope($0.leadingScope, binding.leadingScope)))
            }
            if !peers.isEmpty && peers.allSatisfy({ Self.incompatible(binding, $0) }) { return true }
        }
        return reversesOrder(other) || opening.contains { lead in
            other.order.contains { Self.sameOrderStep($0.second, lead) && !Self.sameOrderStep($0.first, lead) }
        }
    }

    private static func incompatible(_ lhs: Binding, _ rhs: Binding) -> Bool {
        guard lhs.value != rhs.value else { return false }
        switch lhs.kind {
        case .permission:
            let accepted = ["allowed", "required"]
            let unavailable = ["pending", "prohibited"]
            return (accepted.contains(lhs.value) && unavailable.contains(rhs.value))
                || (accepted.contains(rhs.value) && unavailable.contains(lhs.value))
        case .date:
            func family(_ value: String) -> Int {
                if value.contains("-") { return 1 }
                if value.contains("月") { return 2 }
                if value.contains("周") { return 3 }
                return 4
            }
            return family(lhs.value) == family(rhs.value)
        case .clock, .assertion, .state, .role: return true
        default:
            let unit: (String) -> String = { $0.filter { !$0.isNumber && !"-,.−+".contains($0) } }
            return unit(lhs.value) == unit(rhs.value)
        }
    }

    private static func opposesExclusiveMode(_ first: Binding, _ second: Binding) -> Bool {
        guard second.kind == .permission, !second.scope.isEmpty else { return false }
        let values = Set([first.value, second.value])
        guard values == ["restricted", "allowed"] || values == ["restricted", "required"] else { return false }
        func extraction(_ scope: String) -> Bool? {
            let matches = LocalMemorySignals.matches(mode, in: scope)
            guard matches.count == 1, let match = matches.first else { return nil }
            return match.range(withName: "manual").location != NSNotFound
        }
        guard let lhs = extraction(first.scope), let rhs = extraction(second.scope), lhs != rhs else { return false }
        let firstAction = LocalMemorySignals.replacing(mode, in: first.scope, with: "")
        let secondAction = LocalMemorySignals.replacing(mode, in: second.scope, with: "")
        return !firstAction.isEmpty && !secondAction.isEmpty && sameScope(firstAction, secondAction)
    }

    private func reversesOrder(_ other: Self) -> Bool {
        order.contains { step in
            other.order.contains { candidate in
                Self.sameOrderStep(step.first, candidate.second) && Self.sameOrderStep(step.second, candidate.first)
                && !(Self.sameOrderStep(step.first, candidate.first) && Self.sameOrderStep(step.second, candidate.second))
            }
        }
    }
}
