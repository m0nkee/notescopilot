import Foundation

/// Keep written constraints attached to nearby text. Comparison requires
/// evidence for the same binding. Retrieval can also use an unqualified note.
struct LocalMemoryRelations {
    private struct Binding {
        let kind: String
        let value: String
        let scope: String
    }

    private struct Order {
        let first: String
        let second: String
        let explicit: Bool
    }

    private static let calendar = #"(?:(?:[0-9]{4}年)?[0-9]{1,2}月[0-9]{1,2}[日号]|(?:上|下|本|这)?(?:星期|礼拜|周)[一二三四五六日天]|(?:今|明|昨|后)天|(?<![0-9])[0-9]{1,2}(?:[:：][0-9]{2}|[时点](?:半|[0-9]{1,2}分)?)|\b(?:(?:next|last|this)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|today|tomorrow|yesterday)\b)"#
    private static let date = try! NSRegularExpression(pattern: calendar)
    private static let place = try! NSRegularExpression(pattern:
        #"(?:地点[：:]\s*|(?:^|[，,；;\s])(?:在|到|于)?)[\p{Han}]{2,8}(?:广场|公园|车站|机场|大厅|校门|南门|北门|东门|西门)(?=集合|见面|碰面|[，。；：,;\s]|$)"#)
    private static let permission = #"尚未(?:获得|得到)?(?:获准|获批|批准|授权|许可)|未(?:经|获|被)(?:准许|准|批准|批|授权|许可)|(?:须经|待|需要)(?:批准|授权|许可)|禁止|不(?:得|准|允许|可以)|必须|仅限|已(?:获准|获批|批准|授权)|允许|准许|可以|获准|\b(?:not yet approved|must not|may not|not allowed|may|must|permitted|authorized)\b"#
    private static let constraint = try! NSRegularExpression(pattern:
        "(?<date>" + calendar + ")|(?<permission>" + permission + ")" +
        #"|(?<amount>[$€£¥]\s*\d+(?:[.,]\d+)*|(?<![a-z0-9])\d+(?:[.,]\d+)*\s*(?:人民币|公斤|千克|毫升|小时|分钟|美元|元|件|台|箱|%|\b(?:kg|g|lb|ml|usd|eur|days?|hours?)\b))"#)
    private static let compact = try! NSRegularExpression(pattern:
        #"请帮忙|请将|请把|麻烦|务必|安排在|定于|请|[的在于把将]|\b(?:please|the|a|at|on|in|of|for|to)\b|[\p{P}\p{Z}\s]+"#)
    private static let englishWords = try! NSRegularExpression(pattern: #"[a-z]+"#)
    private static let role = try! NSRegularExpression(pattern:
        #"^(?:由)?([\p{Han}]{1,8})(?:负责|承担|经办)[：:]?|^(?:由)?([甲乙丙丁](?:方)?)[：:\s]?"#)
    private static let forward = try! NSRegularExpression(pattern: #"先(.+?)(?:然后|随后|后再|再)(.+)"#)
    private static let inverse = try! NSRegularExpression(pattern: #"^(.+?)(?:之前|前)[，,\s]*(?:请)?先(.+)"#)
    private static let relativeOrder = try! NSRegularExpression(pattern: #"^(.{2,}?)(之前|之后|以后|前|后)[，,\s]*(.{2,})$"#)
    private static let boundary = CharacterSet(charactersIn: "，,。；;！？!?\n")
    private static let sentenceBreak = CharacterSet(charactersIn: "。；;！？!?\n")
    private static let edgeWords: Set<String> = ["完成", "集合", "开始", "结束", "发生", "为准", "进行", "左右", "以上", "以下",
        "日期", "日期为", "时间", "时间为", "安排", "暂定", "约定"]

    private var bindings: [Binding] = []
    private var order: [Order] = []

    init(_ text: String) {
        // The short record limit usually makes this a single clause. Skip the
        // relationship patterns when the record has no possible marker.
        if text.rangeOfCharacter(from: .decimalDigits) != nil || text.contains("day") || text.contains("tomorrow")
            || text.contains("负责") || text.contains("承担") || text.contains("经办")
            || ["周", "星期", "礼拜", "天", "甲", "乙", "丙", "丁", "准", "批", "授权", "许可", "允许", "可以",
                "必须", "仅限", "不得", "禁止", "may", "must", "authorized", "approved", "permitted", "allowed"]
                .contains(where: text.contains) {
            for sentence in text.components(separatedBy: Self.sentenceBreak) {
                let clauses = sentence.components(separatedBy: Self.boundary)
                for (index, clause) in clauses.enumerated() {
                    let next = index + 1 < clauses.count ? clauses[index + 1] : ""
                    addBindings(clause.trimmingCharacters(in: .whitespacesAndNewlines), next: next)
                }
            }
        }
        if text.contains("先") || text.contains("前") || text.contains("后") {
            for sentence in text.components(separatedBy: Self.sentenceBreak) {
                if let relation = Self.readOrder(sentence) { order.append(relation) }
            }
        }
    }

    static func focusText(_ text: String) -> String {
        var focus = LocalMemorySignals.replacing(date, in: text, with: " ")
        if text.contains("集合") || text.contains("地点") || text.contains("见面") {
            focus = LocalMemorySignals.replacing(place, in: focus, with: " ")
        }
        return focus
    }

    private mutating func addBindings(_ clause: String, next: String) {
        if let match = LocalMemorySignals.matches(Self.role, in: clause).first,
           let full = Range(match.range, in: clause),
           let key = (1..<match.numberOfRanges).compactMap({ Range(match.range(at: $0), in: clause) }).first {
            bindings.append(Binding(kind: "role", value: Self.context(clause[key]), scope: Self.context(clause[full.upperBound...])))
        }
        let located = LocalMemorySignals.matches(Self.constraint, in: clause).compactMap { match -> (String, Range<String.Index>)? in
            for kind in ["date", "amount", "permission"] {
                if let span = Range(match.range(withName: kind), in: clause) { return (kind, span) }
            }
            return nil
        }
        for (index, match) in located.enumerated() {
            let (kind, span) = match
            let right = index + 1 == located.count ? clause.endIndex : located[index + 1].1.lowerBound
            let left = index == 0 ? clause.startIndex : located[index - 1].1.upperBound
            var suffix = clause[span.upperBound..<right].drop(while: \.isWhitespace)
            let timeBound = kind == "date" ? Self.dateBound(&suffix) : ""
            let after = Self.context(suffix, quantity: kind == "amount", leading: true)
            let before = Self.context(clause[left..<span.lowerBound], quantity: kind == "amount", leading: false)
            let value = Self.value(clause[span], kind: kind) + timeBound
            let scope = after.isEmpty ? before : after
            let following = scope.isEmpty && kind == "date" ? Self.context(next[...]) : scope
            bindings.append(Binding(kind: kind, value: value, scope: following))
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

    private static func value(_ text: Substring, kind: String) -> String {
        if kind == "permission" {
            if ["不得", "不准", "不允许", "不可以", "禁止", "must not", "may not", "not allowed"].contains(text) {
                return "prohibited"
            }
            if text.hasPrefix("未") || text.hasPrefix("尚未") || text.hasPrefix("待") || text == "not yet approved" {
                return "pending"
            }
            if text.hasPrefix("须经") || text.hasPrefix("需要") || text == "必须" || text == "must" { return "required" }
            if text == "仅限" { return "restricted" }
            return "allowed"
        }
        return String(text.filter { !$0.isWhitespace }).replacingOccurrences(of: "星期", with: "周")
            .replacingOccurrences(of: "礼拜", with: "周")
    }

    private static func context(_ text: Substring, quantity: Bool = false, leading: Bool = true) -> String {
        if quantity && text.unicodeScalars.allSatisfy(\.isASCII) {
            let spaced = LocalMemorySignals.replacing(compact, in: String(text), with: " ")
            let words = LocalMemorySignals.fragments(englishWords, in: spaced)
            return (leading ? words.prefix(2) : words.suffix(2)).joined(separator: " ")
        }
        let content = LocalMemorySignals.replacing(compact, in: String(text), with: "")
        return edgeWords.contains(content) ? "" : content
    }

    private static func readOrder(_ text: String) -> Order? {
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

    func permitsComparison(_ other: Self) -> Bool {
        guard bindings.count == other.bindings.count, !reversesOrder(other) else { return false }
        var remaining = other.bindings
        for binding in bindings {
            guard let index = remaining.firstIndex(where: {
                $0.kind == binding.kind && $0.value == binding.value && Self.sameScope($0.scope, binding.scope)
            }) else { return false }
            remaining.remove(at: index)
        }
        func preservesExplicitOrder(_ source: [Order], in target: [Order]) -> Bool {
            source.filter(\.explicit).allSatisfy { step in
                target.contains { Self.sameScope(step.first, $0.first) && Self.sameScope(step.second, $0.second) }
            }
        }
        return preservesExplicitOrder(order, in: other.order) && preservesExplicitOrder(other.order, in: order)
    }

    func conflicts(withText text: String) -> Bool {
        guard !bindings.isEmpty || !order.isEmpty else { return false }
        let other = Self(text)
        for binding in bindings {
            let peers = other.bindings.filter { $0.kind == binding.kind }
            guard !peers.isEmpty else { continue }
            if !peers.contains(where: { $0.value == binding.value && Self.sameScope($0.scope, binding.scope) }) { return true }
        }
        return reversesOrder(other)
    }

    private func reversesOrder(_ other: Self) -> Bool {
        order.contains { step in
            other.order.contains { candidate in
                Self.sameScope(step.first, candidate.second) && Self.sameScope(step.second, candidate.first)
                && !(Self.sameScope(step.first, candidate.first) && Self.sameScope(step.second, candidate.second))
            }
        }
    }
}
