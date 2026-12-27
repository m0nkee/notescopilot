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
            case execute, permit, prohibit, checkRule, onlyRecipient

            init(negative: Bool, only: Bool, checksRule: Bool, permits: Bool) {
                if negative { self = .prohibit }
                else if only { self = .onlyRecipient }
                else if checksRule { self = .checkRule }
                else { self = permits ? .permit : .execute }
            }

            var isPermission: Bool {
                self == .permit || self == .onlyRecipient || self == .prohibit
            }

            var endorsesTransfer: Bool {
                self == .execute || self == .permit || self == .onlyRecipient
            }
        }

        let action: Action
        let object: String
        let recipient: String
        let intent: Intent
        var recipientOptions: Set<String> = []

        func sameObject(as other: Self) -> Bool {
            action == other.action && !object.isEmpty && object == other.object
        }

        func covers(_ other: Self) -> Bool {
            sameObject(as: other) &&
                (other.recipient.isEmpty || identifies(other.recipient))
        }

        func identifies(_ role: String) -> Bool {
            !role.isEmpty && (recipient == role || recipientOptions.contains(role))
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
    private static let sentence = try! NSRegularExpression(pattern: #"(?:(?<=[a-z0-9])\.(?=[a-z0-9])|[^.。；;！？!?\n])+[.。；;！？!?]?"#)
    private static let inquiry = try! NSRegularExpression(pattern:
        #"[?？]$|(?:吗|么)[。！!]?$|^(?:请问|能否|可否|是否|能不能|\b(?:can|could|should|may|whether|is it)\b)"#)
    private static let transferForms = [
        #"转发给?|发送给?|发给|交给|交付给?|寄给|传给|分发给?|接收|收取|收到|\b(?:(?:send|sent|e-?mail|forward|share|deliver|distribute)(?:s|d|ed|ing)?|receiv(?:e|es|ed|ing))\b"#,
        #"发布|公布|公开发布|\b(?:publish|release)(?:s|d|ed|ing)?\b"#,
        #"提交|呈交|\b(?:submit|submitted|submitting|submits)\b"#,
        #"上传|\bupload(?:s|ed|ing)?\b"#
    ]
    private static let transferVerbs = try! NSRegularExpression(pattern: transferForms.map { "(" + $0 + ")" }.joined(separator: "|"))
    private static let receiveVerb = try! NSRegularExpression(pattern: #"^(?:接收|收取|收到|receiv(?:e|es|ed|ing))$"#)
    private static let receiverOnlyPrefix = try! NSRegularExpression(pattern: #"^(?:仅限|仅有|只有|仅|\bonly\s+)"#)
    private static let quotedTransfer = try! NSRegularExpression(pattern:
        #""[^"\n]+"|“[^”\n]+”|「[^」\n]+」|『[^』\n]+』|`[^`\n]+`|(?<!\p{L})['‘][^'’\n]+['’](?!\p{L})"#)
    private static let recipientChoice = try! NSRegularExpression(pattern: #"还是|\s+or\s+"#)
    private static let directedChoice = try! NSRegularExpression(pattern:
        #"^(?:请(?:把|将|发|转)|帮我|麻烦|务必|必须|先)|^(?:please|kindly|(?:could|would|will|can) you|you must)\b"#)
    private static let transferRecipient = try! NSRegularExpression(pattern:
        #"(?:^|\s+)(?:only\s+)?(?:to|with|for)\s+|^[给到至]"#)
    private static let recipientBeforeTransfer = try! NSRegularExpression(pattern: #"(?:向|给)([^，。\s]{2,24})$"#)
    private static let objectBeforeRecipient = try! NSRegularExpression(pattern: #"^(.{2,48}?)(?:给|至|到)([^，。\s]{2,24})$"#)
    private static let objectIntroduction = try! NSRegularExpression(pattern: #"^.*(?:把|将)"#)
    // Split coordination only when it introduces another predicate. Leave a
    // coordinated object or recipient intact so it cannot match a single role.
    private static let coordinatedPredicate = try! NSRegularExpression(pattern:
        #"(?<![合兼归吞一])(?:并(?:且|同时)?|随后|然后|亦|接着|同时|以及|或者|再)(?=\s*(?:请|先|想|能否|可否|是否|确认|核对|查询|询问|把|将|向|发给|发送|转发|提交|上传|发布|遵循|遵守|遵照|按(?:照)?|整理|归档|检查|写|列|登记|不要|不(?:得|可|能)|只(?:能|可)|仅(?:能|可)))|\b(?:and|or|but|then|also|while|as well as)\s+(?=(?:(?:then|also)\s+)?(?:could|can|may|would|will|should|is|are|do|never|don't|please|kindly|send|forward|share|email|publish|release|submit|upload|follow|comply|adhere|review|check|confirm|ask|document|summarize|write|archive|list|prepare)\b)"#)
    private static let policyNounSuffix = try! NSRegularExpression(pattern:
        #"^\s*(?:的)?(?:规定|规则|政策|限制|权限|流程|要求|\b(?:policy|rule|rules|guidelines|requirements)\b)"#)
    private static let policyNounLead = try! NSRegularExpression(pattern:
        #"(?:按(?:照)?|根据|依照|依据|遵守|遵循|遵照|核对|查阅|\b(?:the|our|their|check|review|follow|under|about|comply with|in accordance with)\b)\s*$"#)
    private static let hanRuleModal = #"能否|可否|是否(?:允许|可以|能)?|能不能|可不可以"#
    private static let hanPermission = #"尚未批准|未获准|不允许|(?<![得能可准许])不(?:得|准|许|可以|能|可|应)?|严禁|禁止|请勿|不要|别|勿|只(?:能|可|允许|限)?|仅(?:限|能|可|允许)?|允许|可以|准许|有权|获准|(?<!不)可|须|必须"#
    private static let hanNearPermission = try! NSRegularExpression(pattern: "(?:" + hanPermission + "|" + hanRuleModal + #")\s*$"#)
    private static let hanIntroducedPermission = try! NSRegularExpression(pattern:
        "(" + hanPermission + "|" + hanRuleModal + #")\s*(?=(?:把|将|向))"#)
    private static let hanInquiryLead = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:问一下|问|询问|确认|核对|查明|了解|注明|核实|看看)(?=.{2,})"#)
    private static let hanDiscussion = try! NSRegularExpression(pattern: #"^(?:写明|说明|注明|确认|核实|核对|查询|询问|请问|能否|可否|是否|可以)"#)
    private static let policyFamilies = [
        #"发放|发给|发送|转发|分发|外发|流转|交付|\b(?:distribution|sending|sharing|delivery)\b"#,
        #"披露|发布|\b(?:disclosure|release|publication)\b"#,
        #"提交|\bsubmission\b"#,
        #"上传|\bupload\b"#
    ]
    private static let policyActions = policyFamilies.map { try! NSRegularExpression(pattern: $0) }
    private static let policyWord = #"(?<policy>"# + policyFamilies.joined(separator: "|") + ")"
    private static let hanPolicyName = policyWord + #"(?:资料|文件)?(?:的)?(?:规定|规则|政策|要求|指引)"#
    private static let englishPolicyName = policyWord + #"\s+(?:policy|rules?|guidelines|requirements)"#
    private static let hanRuleLead = try! NSRegularExpression(pattern:
        #"^\s*(?:请)?(?:按(?:照)?|根据|依照|依据|遵循|遵照|遵守)\s*(?:(?<object>[^\p{P}\s]{2,36}?)(?:的)?)?"# +
        hanPolicyName + #"(?:处理|办理|核对|注明|确认)?\s*"#)
    private static let englishRuleLead = try! NSRegularExpression(pattern:
        #"^(?:please\s+)?(?:(?:under|in accordance with|according to)\s+|(?<directive>(?:follow|comply with|adhere to))\s+)"# +
        #"(?:the\s+)?(?:"# + englishPolicyName + #"|policy(?=\s+on$))(?:\s+for\s+(?<object>.+?))?\s*(?:when|while|on)?$"#)
    private static let englishRuleTail = try! NSRegularExpression(pattern:
        #"\s+(?:under|in accordance with|according to|following)\s+(?:the\s+)?"# + englishPolicyName +
        #"(?:\s+for\s+(?<object>.+))?$"#)
    private static let englishInquiryLead = try! NSRegularExpression(pattern:
        #"^(?:(?<verification>(?:please\s+)?(?:check|confirm|ask|tell me|find out)\s+(?:if|whether)\s+))?(?:(?:can|may|could|should)\s+(?:i|we|one)|(?:is|would)\s+it\s+(?:be\s+)?(?:permitted|allowed|within policy|against policy)\s+to|(?<declarative>(?:i|we|one)\s+(?:can|may))|(?:is|are)\s+.{2,48}?\s+(?:permitted|allowed)\s+to\s+be)\s*(?:(?:now|(?:[a-z]+ly))\s+)?$"#)
    private static let englishDenial = #"(?:(?:must|may|shall|should)\s+not|(?:is|are)\s+(?:not\s+(?:permitted|allowed|authorized)\s+to|(?:prohibited|forbidden|barred)\s+from)|cannot|can['’]t|don['’]t|do not|(?:must\s+)?never)"#
    private static let englishProhibition = try! NSRegularExpression(pattern:
        #"\b"# + englishDenial + #"(?:\s+be)?(?:\s+[a-z]+ly)?\s*$"#)
    private static let englishPermission = try! NSRegularExpression(pattern:
        #"\b(?:(?:may|can)(?:\s+be)?|(?:permitted|allowed|authorized)\s+to(?:\s+be)?)\s*$"#)
    private static let englishReceiveSubject = try! NSRegularExpression(pattern:
        #"^(?:(?<inquiry>(?:can|may|could|should)\s+)|(?:please\s+)?let\s+)?(?<role>.+?)(?:\s+(?:"# + englishDenial +
        #"|(?:may|can)\s+only|only\s+(?:may|can)|(?:is|are)\s+(?:permitted|allowed|authorized)\s+to|must|shall|should|may|can)(?:\s+[a-z]+ly)?)?$"#)
    private static let englishReceivingAgent = try! NSRegularExpression(pattern: #"^\s+by\s+"#)
    private static let englishOnly = try! NSRegularExpression(pattern:
        #"(?<!not )\bonly(?:\s+(?:can|may|be|allowed to|permitted to|ever))*\s*$"#)
    private static let englishOnlyTail = try! NSRegularExpression(pattern: #"\s+only\s*$"#)
    private static let englishPassiveObject = try! NSRegularExpression(pattern:
        #"^(?:is\s+|are\s+)?(.{2,80}?)\s+(?:(?:is\s+|are\s+)?(?:not\s+)?(?:permitted|allowed)\s+to|(?:must|may|should|can|shall)(?:\s+not)?)(?:\s+only)?\s+be\s*$"#)
    private static let transferDeterminer = try! NSRegularExpression(pattern: #"^(?:的\s*|(?:the|a|an)\s+)"#)
    private static let unresolvedTransferRole = try! NSRegularExpression(pattern:
        #"^(?:(?:它们?|他们?|她们?|其|该(?:表|件|份|人|组|部门)?|[这那](?:份|个|张|一份|一张|一项)?|同一份|上述|前者|后者|同上|对方|自己|相关人员|it|them|him|her|i|me|we|us|you|he|she|they)$|(?:this|that|these|those|same)\b)"#)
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
                let endsInQuestion = next.isEmpty && (sentence.hasSuffix("?") || sentence.hasSuffix("？"))
                let actions = checkingTransfers ? Self.readTransfers(clause, endsInQuestion: endsInQuestion) : []
                if hasBindings {
                    let ruleInquiry = !actions.isEmpty && actions.allSatisfy { $0.intent == .checkRule }
                    addBindings(clause, previous: previous, next: next, isInquiry: ruleInquiry || (next.isEmpty && isInquiry))
                }
                transfers.append(contentsOf: actions)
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

    private static func readTransfers(_ text: String, endsInQuestion: Bool) -> [Transfer] {
        let wording = text.trimmingCharacters(in: CharacterSet(charactersIn: ".：:").union(.whitespaces))
        let quotes = LocalMemorySignals.matches(quotedTransfer, in: wording)
        let verbs = LocalMemorySignals.matches(transferVerbs, in: wording).filter { verb in
            !quotes.contains { NSLocationInRange(verb.range.location, $0.range) }
        }
        guard !verbs.isEmpty else { return [] }
        let boundaries = LocalMemorySignals.matches(coordinatedPredicate, in: wording).compactMap { boundary in
            quotes.contains { NSLocationInRange(boundary.range.location, $0.range) } ? nil : Range(boundary.range, in: wording)
        }
        let starts = [wording.startIndex] + boundaries.map(\.upperBound)
        let ends = boundaries.map(\.lowerBound) + [wording.endIndex]
        let parts = zip(starts, ends).map { $0.0..<$0.1 }
        return parts.enumerated().flatMap { index, part in
            let actions: [(Transfer.Action, Range<String.Index>)] = verbs.compactMap { match in
                guard let verb = Range(match.range, in: wording), part.contains(verb.lowerBound),
                      let action = Transfer.Action.allCases.first(where: { match.range(at: $0.rawValue + 1).location != NSNotFound })
                else { return nil }
                if !LocalMemorySignals.matches(policyNounSuffix, in: String(wording[verb.upperBound..<part.upperBound])).isEmpty &&
                    !LocalMemorySignals.matches(policyNounLead, in: String(wording[part.lowerBound..<verb.lowerBound])).isEmpty { return nil }
                return (action, verb)
            }
            return actions.enumerated().map { position, hit in
                let (action, verb) = hit
                let start = position > 0 ? actions[position - 1].1.upperBound : part.lowerBound
                let end = position + 1 < actions.count ? actions[position + 1].1.lowerBound : part.upperBound
                let lead = String(wording[start..<verb.lowerBound]).trimmingCharacters(in: .whitespaces)
                let tail = String(wording[verb.upperBound..<end])
                let token = wording[verb]
                let question = endsInQuestion && index == parts.count - 1 && position == actions.count - 1
                let choice = question && LocalMemorySignals.matches(directedChoice, in: lead).isEmpty
                let receives = !LocalMemorySignals.matches(receiveVerb, in: String(token)).isEmpty
                if token.unicodeScalars.first?.properties.isIdeographic == true {
                    return hanTransfer(action, verb: token, lead: lead, tail: tail, question: question, choice: choice, receives: receives)
                }
                return englishTransfer(action, lead: lead, tail: tail, question: question, choice: choice, receives: receives)
            }
        }
    }

    private static func hanTransfer(_ action: Transfer.Action, verb: Substring, lead: String, tail: String,
                                    question: Bool, choice: Bool, receives: Bool) -> Transfer {
        let rule = LocalMemorySignals.matches(hanRuleLead, in: lead).first
        let rulePrefix = rule.flatMap { Range($0.range, in: lead) }
        let local = rulePrefix.map { String(lead[$0.upperBound...]) } ?? lead
        let attached = local.isEmpty || local.hasPrefix("把") || local.hasPrefix("将") ||
            local.hasPrefix("向") || !LocalMemorySignals.matches(hanDiscussion, in: local).isEmpty
        let nearest = LocalMemorySignals.matches(hanNearPermission, in: local).last
        let introduced = LocalMemorySignals.matches(hanIntroducedPermission, in: local).last
        let modal = (nearest ?? introduced).flatMap { Range($0.range, in: local) }
        let marker = modal.map { local[$0].trimmingCharacters(in: .whitespaces) } ?? ""
        let negative = ["不", "禁", "严禁", "勿", "请勿", "别", "未", "尚未"].contains { marker.hasPrefix($0) }
            && marker != "能不能" && marker != "可不可以"
        let only = marker.hasPrefix("只") || marker.hasPrefix("仅")
        let permits = ["可", "可以", "允许", "准许", "有权", "获准"].contains(marker)
        let asks = marker.range(of: hanRuleModal, options: .regularExpression) != nil ||
            (permits && (question || tail.hasSuffix("吗") || tail.hasSuffix("么")))
        let withoutModal = modal.map { local.replacingCharacters(in: $0, with: "") } ?? local
        let unwrapped = LocalMemorySignals.replacing(objectIntroduction, in: withoutModal, with: "")
        let object: String
        let recipient: String
        if receives {
            object = tail
            recipient = LocalMemorySignals.replacing(hanInquiryLead, in: unwrapped, with: "")
        } else if !verb.hasSuffix("给"), let before = LocalMemorySignals.matches(recipientBeforeTransfer, in: unwrapped).first,
           let role = Range(before.range(at: 1), in: unwrapped), let span = Range(before.range, in: unwrapped), !tail.isEmpty {
            recipient = String(unwrapped[role])
            let preceding = unwrapped[..<span.lowerBound]
            object = preceding.isEmpty || unwrapped == withoutModal ? tail : String(preceding)
        } else if !verb.hasSuffix("给"), let split = LocalMemorySignals.matches(objectBeforeRecipient, in: tail).first,
                  let subject = Range(split.range(at: 1), in: tail), let role = Range(split.range(at: 2), in: tail) {
            object = String(tail[subject])
            recipient = String(tail[role])
        } else {
            object = LocalMemorySignals.replacing(hanInquiryLead, in: unwrapped, with: "")
            recipient = LocalMemorySignals.replacing(transferRecipient, in: tail, with: "")
        }
        let item = transferRole(object)
        let honorsRule = attached && rule.map { ruleApplies($0, in: lead, action: action, object: item) } == true
        let exclusiveRole = receives && !LocalMemorySignals.matches(receiverOnlyPrefix, in: recipient).isEmpty
        let role = exclusiveRole ? LocalMemorySignals.replacing(receiverOnlyPrefix, in: recipient, with: "") : recipient
        return transfer(action, object: item, recipient: role, negative: negative, only: only || exclusiveRole,
                        checksRule: asks || honorsRule, permits: permits, choice: choice)
    }

    private static func englishTransfer(_ action: Transfer.Action, lead: String, tail: String,
                                        question: Bool, choice: Bool, receives: Bool) -> Transfer {
        let trailingRule = LocalMemorySignals.matches(englishRuleTail, in: tail).first
        let suffix = trailingRule.flatMap { Range($0.range, in: tail) }
        let body = suffix.map { String(tail[..<$0.lowerBound]) } ?? tail
        let onlyTail = LocalMemorySignals.matches(englishOnlyTail, in: body).first.flatMap { Range($0.range, in: body) }
        let arguments = onlyTail.map { String(body[..<$0.lowerBound]) } ?? body
        let asks = LocalMemorySignals.matches(englishInquiryLead, in: lead).first.map {
            $0.range(withName: "declarative").location == NSNotFound ||
                $0.range(withName: "verification").location != NSNotFound || question
        } ?? false
        let negative = !LocalMemorySignals.matches(englishProhibition, in: lead).isEmpty
        let permits = !LocalMemorySignals.matches(englishPermission, in: lead).isEmpty
        let limited = !LocalMemorySignals.matches(englishOnly, in: lead).isEmpty
        if receives, let by = LocalMemorySignals.matches(englishReceivingAgent, in: arguments).first,
           let agent = Range(by.range, in: arguments),
           let passive = LocalMemorySignals.matches(englishPassiveObject, in: lead).first,
           let item = Range(passive.range(at: 1), in: lead) {
            return transfer(action, object: transferRole(String(lead[item])), recipient: String(arguments[agent.upperBound...]),
                            negative: negative, only: limited || onlyTail != nil, checksRule: asks,
                            permits: permits, choice: choice)
        }
        if receives, let subject = LocalMemorySignals.matches(englishReceiveSubject, in: lead).first,
           let role = Range(subject.range(withName: "role"), in: lead) {
            let asksRecipient = question && subject.range(withName: "inquiry").location != NSNotFound
            let receiver = String(lead[role])
            let exclusiveRole = !LocalMemorySignals.matches(receiverOnlyPrefix, in: receiver).isEmpty
            let recipient = exclusiveRole ? LocalMemorySignals.replacing(receiverOnlyPrefix, in: receiver, with: "") : receiver
            return transfer(action, object: transferRole(arguments), recipient: recipient, negative: negative,
                            only: limited || onlyTail != nil || exclusiveRole, checksRule: asksRecipient,
                            permits: permits, choice: choice)
        }
        let delimiter = LocalMemorySignals.matches(transferRecipient, in: arguments).first.flatMap { Range($0.range, in: arguments) }
        let only = onlyTail != nil || limited ||
            delimiter.map { arguments[$0].contains("only") } == true
        var object = delimiter.map { String(arguments[..<$0.lowerBound]) } ?? arguments
        if object.trimmingCharacters(in: .whitespaces).isEmpty,
           let match = LocalMemorySignals.matches(englishPassiveObject, in: lead).first,
           let span = Range(match.range(at: 1), in: lead) {
            object = String(lead[span])
        }
        let recipient = delimiter.map { String(arguments[$0.upperBound...]) } ?? ""
        let item = transferRole(object)
        let leadingRule = LocalMemorySignals.matches(englishRuleLead, in: lead).first
        let linked = leadingRule.map {
            $0.range(withName: "directive").location == NSNotFound || [" when", " while", " on"].contains { lead.hasSuffix($0) }
        } ?? false
        let honorsRule = trailingRule.map { ruleApplies($0, in: tail, action: action, object: item) } == true ||
            (linked && leadingRule.map { ruleApplies($0, in: lead, action: action, object: item) } == true)
        return transfer(action, object: item, recipient: recipient, negative: negative, only: only,
                        checksRule: asks || honorsRule, permits: permits, choice: choice)
    }

    private static func transfer(_ action: Transfer.Action, object: String, recipient: String, negative: Bool,
                                 only: Bool, checksRule: Bool, permits: Bool, choice: Bool) -> Transfer {
        // A genuine choice question names alternatives. A distribution list
        // or an instruction with an unspecified recipient does not.
        let parts = choice ? LocalMemorySignals.replacing(recipientChoice, in: recipient, with: "\n").components(separatedBy: "\n") : []
        let options = Set(parts.map(transferRole))
        let offersChoice = options.count > 1 && !options.contains("")
        let intent = Transfer.Intent(negative: negative, only: only, checksRule: checksRule || offersChoice, permits: permits)
        return Transfer(action: action, object: object, recipient: transferRole(recipient), intent: intent,
                        recipientOptions: intent == .checkRule && offersChoice ? options : [])
    }

    private static func ruleApplies(_ match: NSTextCheckingResult, in text: String,
                                    action: Transfer.Action, object: String) -> Bool {
        if let noun = Range(match.range(withName: "policy"), in: text),
           LocalMemorySignals.matches(policyActions[action.rawValue], in: String(text[noun])).isEmpty { return false }
        guard let range = Range(match.range(withName: "object"), in: text) else { return true }
        return !object.isEmpty && transferRole(String(text[range])) == object
    }

    private static func transferRole(_ text: String) -> String {
        let edge = CharacterSet(charactersIn: ".。！？!?吗么呢：:").union(.whitespaces)
        let role = LocalMemorySignals.replacing(transferDeterminer, in: text.trimmingCharacters(in: edge), with: "")
        guard LocalMemorySignals.matches(unresolvedTransferRole, in: role).isEmpty else { return "" }
        return role.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func checksTransferRule(in candidate: Self) -> Bool {
        transfers.contains { request in
            request.intent == .checkRule && candidate.transfers.contains { request.covers($0) }
        }
    }

    func permitsAutomaticUse(of candidate: Self) -> Bool {
        for rule in candidate.transfers {
            let relevant = transfers.filter { $0.sameObject(as: rule) }
            if !rule.recipient.isEmpty && relevant.contains(where: { !$0.covers(rule) }) { return false }
            guard rule.intent.isPermission else { continue }

            // Topic similarity cannot supply a missing participant or decide
            // which operation the stored permission governs.
            if rule.object.isEmpty || (rule.action == .send && rule.recipient.isEmpty) { return false }
            if transfers.contains(where: { $0.action == rule.action && $0.object.isEmpty }) { return false }
            let aligned = relevant.filter { $0.covers(rule) && (rule.action != .send || !$0.recipient.isEmpty) }
            if aligned.isEmpty { return false }
            if rule.intent == .prohibit {
                if aligned.contains(where: { $0.intent.endorsesTransfer }) { return false }
            } else if aligned.contains(where: { $0.intent == .prohibit }) { return false }
        }
        return true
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
                let conflicting = (current.intent.endorsesTransfer && earlier.intent == .prohibit) ||
                    (current.intent == .prohibit && earlier.intent.endorsesTransfer)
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
