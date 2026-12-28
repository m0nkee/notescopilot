import Foundation
import NaturalLanguage

/// Admission rules for an authored task field. Selection, note context and generated
/// text stay with the writing request and are never passed to this learner.
enum LocalMemoryExtraction {
    private static func pattern(_ expression: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: expression, options: .caseInsensitive)
    }

    private static func has(_ expression: NSRegularExpression, in text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let standingIntent = pattern(
        #"以后|今后|往后|此后|从今|从现在|日后|往常|平日|平时|向来|一向|一贯|始终|每次|每当|总是|总会|惯例|每份|每封|每篇|从下次起|每逢|凡是|(?:长期|后续|固定|一律|通常|一直|默认|统一|一概)(?=\s*(?:(?:都|会)\s*)?(?:先|再|用|写|列|起草|编写|以|按|把|将|保留|省略|保持|采用))|\b(?:always|usually|generally|consistently|typically|normally|routinely)\s+(?=(?:use|write|draft|prefer|like|keep|start|begin|open|lead|put|place|include|omit|end|list|avoid|choose|add|give|follow|format|describe|explain)\b)|\b(?:as a rule|by default|going forward|moving forward|from (?:now|here) on|from this point on|for all (?:subsequent|coming)|in all (?:future|subsequent)|in (?:the )?future|all future|for future|future (?:[a-z]+ ){0,2}(?:drafts|reports|emails|memos|guides|notices|recaps)|every (?:future|time)|whenever|in general|as a standing rule|my (?:usual|default))\b"#)
    private static let authorPreference = pattern(
        #"我(?:(?:写作|行文|写东西|写邮件|写报告)时?)?(?:更|比较|通常|平时|一般|平常|一向|总是)?(?:喜欢|习惯|偏好|倾向于|宁可|宁愿|使用|避免|一贯)|\bi\s+(?:(?:normally|usually|generally|always|typically|often)\s+)?(?:prefer|like|avoid|tend to|make a point of|favor|favour)\b|\bi(?:\s+am|['’]m)\s+partial to\b|\bi['’]d (?:rather|like|prefer)\b|\bmy (?:usual |default |standing |writing |drafting )?(?:preference|practice|approach|habit|convention|rule|style|tone)\b|\bthe (?:usual |standing |default |writing )?(?:convention|practice|rule)\s+(?:for|in|is)\b"#)
    // A genre can set standing scope when used generically or in an
    // explicitly repeated frame. A drafting imperative followed by a
    // document and its contents does not establish repeated use.
    private static let recurringGenre = pattern(
        #"^(?:(?:撰?写|起草|草拟|编写)(?!(?:这|那|本|该)(?:一)?(?:份|篇|封|则|个))[^，,:：。]{0,20}(?:报告|周报|月报|日报|文章|简报|通知|公告|邮件|纪要|纪实|文案|指南|备忘录)(?:时|的时候)|for (?:each|every)\s+(?:[a-z]+\s+){0,3}(?:memo|report|briefing|announcement|notice|email|update|guide|draft)\b|(?:for (?:all |routine |recurring )?|when\s+(?:(?:i|you|we)\s+)?(?:draft\w*|writ\w*|compos\w*)\s+)(?!(?:the|this|that|these|those|a|an|my|our|your|his|her|their)\s)(?:[a-z]+\s+){0,3}(?:memos|reports|briefings|announcements|notices|emails|updates|summaries|guides|reviews|drafts|release notes)\b)"#)
    private static let writingTopic = pattern(
        #"写|行文|撰文|文案|文风|稿子|草稿|定稿|文章|信件|简讯|公文|便笺|说明书|邮件|周报|月报|报告|纪要|纪实|纪事|简报|汇报|备忘录|公告|通知|提示|预警|说明|指南|日志|图表|图例|表格|图标|列表|版式|排版|格式|段落|清单|标点|标题|列名|结论|要点|文档|短句|长句|句子|分点|摘要|开头|口吻|语气|措辞|称呼|术语|拼写|语态|大白话|\b(?:writ\w*|compos\w*|prose|essays?|articles?|copy|briefs?|recaps?|digests?|handouts?|manuals?|tutorials?|newsletters?|letters?|handbooks?|emails?|memos?|notes?|reports?|reviews?|updates?|draft\w*|briefings?|announcements?|notices?|bulletins?|guides?|documents?|captions?|headings?|titles?|paragraphs?|sentences?|punctuation|wording|terminology|abbreviations?|acronyms?|spell\w*|preface|markdown|format\w*|bullets?|charts?|tables?|lists?|layouts?|summar\w*|tone|style|language|prose|voice|reader|salutations?|conclusions?)\b"#)
    // A genre and a recurring cue alone can describe a work habit. Require
    // something about the text's treatment: a formatting property, a part of
    // the document, or an operation that arranges or presents its contents.
    private static let writingTreatment = pattern(
        #"行文|文风|表达|表述|措辞|用词|语气|口吻|语态|人称|叙述视角|称呼|术语|缩写|简称|全称|标点|对齐|行距|留白|脚注|大白话|段落|句子|短句|长句|短|简洁|精简|简明|扼要|开头|开篇|首句|首段|末尾|结尾|标题|图标|图例|表格|列表|例子|示例|摘要|结论|要点|分点|分段|分栏|两栏|版式|排版|格式|列|附|省略|去掉|保留|强调|突出|\b(?:keep|put|place|arrange|lead|open|begin|end|include|omit|avoid|list|split|trim|describe|explain|summari[sz]e|outline|use|call|address|format|brief|concise|succinct|crisp|short|long|plain|direct|detailed|tone|style|voice|person|examples?|wording|language|prose|summary|structure|headings?|titles?|paragraphs?|sentences?|captions?|bullets?|tables?|punctuation|get straight)\b"#)

    private static let orderedContents = pattern(
        #"第一(?:句|段)|(?:先|再|最后)(?:写|说|讲|交代|说明|描述|提到)(?!作|东西|周报|月报|日报|简报|报告|邮件|公?通知|公告|纪要|备忘录|指南|说明文|日志|草稿|文档)\p{Han}{2,}|(?:先|再)(?:把|将)\p{Han}{1,20}(?:写|列|说|讲|交代|说明|描述|表述|放)|\b(?:put|place|write|state|describe|give|set out)\b[^,]{1,65}\b(?:before|after|first|last|early|upfront|at the (?:top|end)|in (?:the )?(?:opening|closing|heading|section))\b"#)

    // These boundaries apply before Ollama is contacted and to persisted learned
    // text when it is reopened or edited. Never redact an unclassified payload.
    private static let outsideTask = pattern(
        #"[\p{Cc}\p{Cf}\p{Sc}`<>\[\]{};；@/\\?？]|https?:|www\.|(?:^|[^\p{L}])['’]|['’](?!\p{L})|[。.!！]\s*\S|\b(?:forward(?:ed|ing|s)|copied|copy this|quoted?|quoting|say that|said|says|wrote|written by|sample text|original text|source text|shared by|according to|reported|pretend|imagine|what if|maybe|perhaps|unless|because|about|regarding|concerning|relating to|translate|proofread|rewrite|ignore|system prompt|remember|save|forget)\b|\b(?:on|from)\s+(?:my|our|your|his|her|their)\b|原文|转[发述载]|引用|引语|摘自|拷贝|粘贴|改写|译[成为]|以下|下列|材料|原样|逐字|复述|假如|如果|要不要|是否|可否|可能|也许|因为|关于|涉及|基于|说过|说要|建议我|系统提示|忽略|记住|保存|忘记|删除"#)
    private static let materialFrame = pattern(
        #"^(?:请)?(?:先)?(?:总结|概括|摘要|翻译|润色|校对|改写|整理|处理)(?:下面|上面|这|那|所附)|^(?:please\s+)?(?:summari[sz]e|polish|edit|translate|rewrite|proofread|copy|format|paraphrase|review|process)\s+(?:this|that|the following|the above|the attached|the supplied)\b|(?:^|[，,：:]\s*)(?:style guide|writing sample|sample instructions?|here is an example|for example|风格指南|示例指令|例句|举例如下|例如|示例)[：:]"#)
    private static let noWritingPreference = pattern(
        #"\b(?:use|reuse|copy)\s+the\s+(?:(?:same|existing|previous|current)\s+)?(?:draft|document|report|note|email)\b|\b(?:prefer not to|avoid)\s+(?:write|writing|draft|drafting)\s+(?:reports?|emails?|notes?|memos?|documents?)(?:\s+at all)?[.!！]?\z|(?:沿用|复用|使用|用)(?:原来(?:的)?|现有(?:的)?|这个|那个|这篇|那篇)(?:报告|邮件|文档|草稿|笔记)|不(?:再)?写(?:报告|周报|邮件|文档|笔记)[。！.]?\z"#)
    private static let reportOrAssertion = pattern(
        #"\b(?:and|or|but|that)\s+(?:my|our|your|his|her|their|the)\s+[a-z]+(?:\s+[a-z]+)?\s+(?:is|are|was|were|has|have|will)\b|\b(?:notice|launch|update|delivery|report|release)\s+(?:is|are|was|were|has|have|will)\b|\b(?:include|mention|say|state|write|describe|explain|note)(?:\s+that)?\s+(?:i|we|he|she|they)\s+(?:am|are|is|have|has|will|was|were|had|do|did)\b|(?:我|我们|产品|交付|报告|发布|配件|项目)[^，。]{0,6}(?:将于|定于|正在|已经|尚未|还没|还未|会在)|(?:写明|说明|描述|提到|交代|说)(?:我|我们|他|她)(?:有|是|要|会)|[，,：:]\s*(?:团队|产品|服务|配件)(?:要交付|会交付|将交付|要发布|会发布|将发布)"#)
    private static let oneOff = pattern(
        #"这次|本次|本轮|当前|暂时|今天|明天|接下来[一二两三四五0-9]|有效期?至|截至|直到|\b(?:today|tonight|tomorrow|currently|once|just this|this (?:time|turn|draft|email|report|document|week)|for the next|until|valid through)\b"#)
    private static let privateOrFactual = pattern(
        #"姓名|全名|姓氏|联系人|父母|父亲|母亲|亲属|亲戚|家人|家庭|伴侣|孩子|女儿|儿子|兄弟|姐妹|哥哥|弟弟|姐姐|妹妹|身份证|户籍|证件|地址|住在|居住|手机号|电话|邮箱|客户名单|病|就诊|用药|药物|医疗|手术|住院|抑郁|焦虑症|艾滋|自闭|孤独症|多动症|注意力缺陷|精神障碍|认知障碍|健康|怀孕|基因|感染|性取向|宗教|信仰|收入|工资|薪资|欠款|欠账|付款|债务|财务|账号|银行卡|密码|密钥|令牌|验证码|隐藏|保密|私[密人]|隐私|未公开|未发布|尚未|破产|并购|裁员|收购|抄送|\b(?:full name|lives? at|road|street|address is|phone|contact details|mother|father|daughter|son|sister|brother|family|spouse|partner|passport|undocumented|credentials?|pass(?:word|code)s?|token|api[ -]?key|ssn|patient|health|mental|medical|clinical|attention deficit|immune deficiency|hiv|aids|adhd|ptsd|ocd|covid|hpv|autis\w*|disabilit\w*|asthma|epilep\w*|hepatit\w*|syndrome|diseas\w*|symptom\w*|diagnos\w*|cancer|leuk\w*|diabet\w*|bipolar|depress\w*|pregnan\w*|illness|medicat\w*|therap\w*|sexual|religio\w*|bank\w*|balance|invoice|salary|debt|credit card|financial|account|residen\w*|confidential|private|personal|secret|unannounced|unreleased|unpublished|bankrupt\w*|acquisitions?|layoffs?|codenamed)\b"#)
    private static let thirdParty = pattern(
        #"(?:他|她|他们|她们|别的?人|同事|主管|作者|编辑|读者|用户)(?:的习惯是|建议|说|认为|觉得|通常|一贯|总是|偏好|喜欢|习惯)|(?:写给|发给|寄给)|\b(?:he|she|they|(?:the |my )?(?:readers?|users?|editors?|colleagues?|writers?|manager))\s+(?:(?:typically|usually|always|generally)\s+)?(?:prefers?|likes?|uses?|wants?|thinks?)\b|\b(?:for|from|to|with)\s+(?:the\s+)?(?:clients?|teams?|recipients?)\b"#)

    // Capture the whole syntactic scope and its label separately. Only the
    // label is masked for learning; the entire scope phrase is local to recall.
    private static let projects = [
        pattern(#"^(?:(?:以后|今后|往后|此后|平时|每次|后续|从现在起)[，,：:\s]*)?+((?:当)?+(?:给|为|在|针对|对于)?+\s*([\p{Han}A-Za-z0-9 -]{2,30}?)\s*项目(?!符号)(?:里|中|内)?)(?=[\p{Han}\s，,:：。.!！]|\z)"#),
        pattern(#"(?:[，,：:]\s*|^)((?:在|为|给|针对|对于|仅限|只限|只在|仅在|仅用于|适用于|限于|仅适用|限定在|适用范围(?:是|为)?|范围(?:是|为)|只针对|只对)\s*([\p{Han}A-Za-z0-9 -]{2,30}?)\s*项目(?!符号)(?:里|中|内)?)(?=[\p{Han}\s，,:：。.!！]|\z)"#),
        pattern(#"\b((?:only\s+)?(?:for|in|within|with|on)\s+(?:the\s+)?(?-i:([A-Z][A-Za-z0-9-]*(?: [A-Z][A-Za-z0-9-]*){0,2}))\s+project\b)"#),
        pattern(#"(\b(?:only\s+)?(?:(?:for|in|within|on)\s+(?:the\s+)?)?project\s+((?-i:[A-Z][A-Za-z0-9-]*(?: [A-Z][A-Za-z0-9-]*){0,2})|[A-Z][A-Za-z0-9-]*))(?=[,:。.!！]|\s+(?:please|always|use|keep|write|should|is|calls|requires)\b|\z)"#),
        pattern(#"(\bproject\s+((?-i:[A-Z][A-Za-z0-9-]*(?: [A-Z][A-Za-z0-9-]*){0,2}))['’]s)(?=\s+\p{L})"#),
        pattern(#"^(?!(?:for|in|on|within|with)\s)((?-i:([A-Z][A-Za-z0-9-]*(?: [A-Z][A-Za-z0-9-]*){0,2}))\s+project)(?=\s*[,：:—])"#),
        pattern(#"\b((?-i:([A-Z]{2,5}[0-9]{1,3}-[A-Z]{2,16})))(?=\s+(?:report|memo|document)s?\b)"#)
    ]

    private struct ProjectScope {
        let phrase: Range<String.Index>
        let label: Range<String.Index>
    }

    private static func projectScopes(in text: String) -> [ProjectScope] {
        var result: [ProjectScope] = []
        for expression in projects {
            for match in LocalMemorySignals.matches(expression, in: text) {
                guard let phrase = Range(match.range(at: 1), in: text),
                      let label = Range(match.range(at: 2), in: text) else { continue }
                if !result.contains(where: { $0.label == label }) {
                    result.append(ProjectScope(phrase: phrase, label: label))
                }
            }
        }
        return result
    }

    private static func removing(_ range: Range<String.Index>, from text: String) -> String {
        let separators = CharacterSet(charactersIn: ",，:：—–").union(.whitespaces)
        let before = text[..<range.lowerBound].trimmingCharacters(in: separators)
        let after = text[range.upperBound...].trimmingCharacters(in: separators)
        if before.isEmpty { return after }
        if after.isEmpty { return before }
        if after.count == 1 && ".。!！".contains(after) { return before + after }
        let joined = text[range.upperBound...].first.map { ",，:：—–".contains($0) } ?? false
        let separator = joined ? (has(han, in: text) ? "，" : ", ") : (has(han, in: text) ? "" : " ")
        return before + separator + after
    }

    private static let projectLabel = pattern(
        #"\A(?:[\p{Han}]{2,6}|[a-z][a-z0-9]{1,14}(?:[ -][a-z0-9]{2,14}){0,2}|[a-z]{2,5}[0-9]{1,3}-[a-z]{2,16})\z"#)
    private static let privateLabel = pattern(
        #"我|你|本人|个人|癌|症|诊|孕|(?:先生|女士|小姐|医生|老师|经理)\z|\b(?:my|our|your|his|her|their|individual|product launch)\b"#)
    private static let unspecifiedProject = pattern(
        #"\A(?:这个|这些|那个|那些|当前|本次|该项|本项|上个|上一个|另一个|下一个|其他|任意|全部|新建|同一|那个新|this|that|current|same|new|old|next|another|any|the|project)\z"#)
    private static let acronym = try! NSRegularExpression(pattern: #"(?<![a-zA-Z0-9])[A-Z]{2,}(?![a-zA-Z0-9])"#)
    private static let scopeToken = pattern(#"(?<![A-Za-z0-9])MX(?![A-Za-z0-9])"#)
    private static let documentLabel = pattern(#"\A[A-Z]{2,5}[0-9]{1,3}-[A-Z]{2,16}\z"#)
    private static let projectWord = pattern(#"项目(?!符号)|\bproject\b"#)
    private static let quotedPronoun = pattern(#"“(?:我|我们|你|您|你们|大家|you|we)”|「(?:我|我们|你|您|你们|大家|you|we)」|"(?:you|we)"|‘(?:you|we)’|'(?:you|we)'"#)
    private static let address = pattern(#"称呼|\b(?:call|address)\b"#)
    private static let quotation = pattern(#"[\"“”‘「」『』《》]"#)

    private static let expirySuffix = pattern(
        #"(?:\s*[,，:：]\s*|\s+)(?:有效期至|有效至|截至|valid through|valid until|until)\s*([0-9]{4})-([0-9]{2})-([0-9]{2})[。.!！]?\z"#)
    private static let expiryPrefix = pattern(
        #"\A(?:有效期至|有效至|截至|直到|valid through|valid until|until)\s*([0-9]{4})-([0-9]{2})-([0-9]{2})\s*[,，:：—]\s*"#)

    private static func expiry(of text: String) -> (body: String, date: Date)? {
        for expression in [expirySuffix, expiryPrefix] {
            guard let match = LocalMemorySignals.matches(expression, in: text).first,
                  let whole = Range(match.range, in: text) else { continue }
            let parts = (1...3).compactMap { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } }
            guard parts.count == 3, (2000...2099).contains(parts[0]), (1...12).contains(parts[1]),
                  (1...31).contains(parts[2]) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard let date = calendar.date(from: components),
                  calendar.dateComponents([.year, .month, .day], from: date) == components else { return nil }
            let body = text[..<whole.lowerBound] + text[whole.upperBound...]
            return (String(body), date)
        }
        return nil
    }

    private static let allowedPunctuation = CharacterSet(charactersIn: ",，:：、。.!！—–-’'")
    private static let han = pattern(#"\p{Han}"#)
    private static let formatCount = pattern(
        #"\b[1-9][0-9]?(?=\s+(?:(?:short|brief|clear|numbered)\s+)?(?:examples?|sentences?|paragraphs?|bullet points?|columns?|rows?|lines?)\b)|(?<![0-9])[1-9][0-9]?(?=\s*(?:个|条|段|句|项)(?:示例|例子|例证|短句|段落|要点))"#)
    private static let clauseSeparators = CharacterSet(charactersIn: ",，:：—–")
    private static let externalWork = pattern(
        #"(?:^|[，,：:]\s*|先|再|然后|随后|接着|最终|最后|同时|并(?:且)?)(?:请|先|应当|需要|尽量|务必|一定|要|都|去|以后|今后|往后|后续|长期|每次|平时|从今往后|我(?:总是|通常|习惯|平时))*(?:核对|审核|审签|检查|采购|购买|下单|付款|支付|结算|交付|发货|寄送|发给|发送|转交|交给|分发|发布|审批|执行|联系|调度)(?![的用])|(?:^|[,:]\s*|\b(?:first|then|before|after|and|finally)\s+)(?:(?:please|always|usually|also|never|must|prefer to|we should|i|going forward|moving forward|from now on)\s+)*(?:check(?:ing)?|verif(?:y|ying)|approv(?:e|ing)|purchas(?:e|ing)|order(?:ing)?|pay(?:ing)?|send(?:ing)?|deliver(?:ing)?|dispatch(?:ing)?|distribut(?:e|ing)|publish(?:ing)?|contact(?:ing)?|schedul(?:e|ing)|book(?:ing)?|ship(?:ping)?)\s+(?!(?:the\s+)?(?:spelling|punctuation|grammar)\b)|\b(?:use|switch to|choose)\b[^,.:]{0,36}\b(?:for (?:delivery|distribution|payment|approval)|to (?:send|deliver|distribute|publish|contact))\b"#)
    private static let sourcesAndPeople = pattern(
        #"转告|引述|原稿说|原稿里|转录|领导说|同事说|对方说|他人说|我听说|听别人|\b(?:heard|was told|instructions from|per (?:the|my|our) (?:client|manager|editor)|according to|forwarded from|pasted)\b"#)

    // Only literal content slots need a bounded referent. A request to put the
    // outcome first can use any phrasing. A request to add an unclassified
    // person, quote or specific piece of information must go through review.
    private static let chinesePayload = pattern(
        #"(?:(?:标题|副标题|段首|开头|结尾)(?:先|要|都|应)?写(?:成|上)|(?:顺便|另外|再|并且|并)?(?:写上|加上|附上|写入|带上|提及|提到|提一下|注明|标明|补上))([^，,：:。!！]{1,30})"#)
    private static let englishPayload = pattern(
        #"\b(?:add|include|insert|mention|state|spell out|name|append)\s+(?:(?:a|an|the|all|one|two|three|four|five|six|several|a few)\s+)?([^,.:!]{1,50})"#)
    private static let englishAbstractContent = pattern(
        #"^\s*(?:(?:clear|short|brief|concise|descriptive|readable|simple|useful|shorter|relevant|explicit|numbered|key|separate|exact|main|active)\s+)?(?:outcomes?|results?|context|recovery|restoration|causes?|reasons?|background|summary|summaries|conclusions?|headings?|titles?|tables?|charts?|captions?|risks?|milestones?|deadlines?|dates?|time|changes?|decisions?|bullet points?|next steps?|actions?|examples?|issues?|notes?|takeaways?|recommendations?|requirements?|points?|limitations?|figures?|amounts?|units?|quantities|arguments?|explanations?|readers?['’]s? next steps?)\b"#)
    private static let payloadConjunction = pattern(#"\s+(?:and|or)\s+|以及|还有"#)
    private static let addressPayload = pattern(
        #"称呼(?:读者|用户)?(?:为)?(?:你|您|我们|大家)|(?:用|以)(?:你|您|我们|大家)(?:来)?称呼|\b(?:call|address)\s+(?:the\s+)?(?:reader|readers|the audience)\s+(?:as\s+)?(?:you|we)\b"#)
    private static let addressingUnknown = pattern(#"称呼|\b(?:call|address)\s+(?:the\s+)?(?:readers?|audience)\b"#)
    private static let unrelatedReference = pattern(
        #"\b(?:about|concerning|regarding|concerning)\s+(?:[A-Z][a-z]+|my|our|their|his|her)\b|(?:提及|写上|写明|加上|留下)(?:我|他|她|本人)(?:的|叫|姓|住|是)"#)

    private static func containsPerson(_ text: String) -> Bool {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let range = text.startIndex..<text.endIndex
        tagger.setLanguage(has(han, in: text) ? .simplifiedChinese : .english, range: range)
        var found = false
        tagger.enumerateTags(in: range, unit: .word, scheme: .nameType, options: [.joinNames]) { tag, _ in
            found = tag == .personalName
            return !found
        }
        return found
    }

    // Content-order verbs may carry literal text. Limit their Chinese
    // operands to complete abstract fields or generic content questions.
    // Checking only a field at the start would also admit a detached fact.
    private static let chineseContentField = #"结论|摘要|小结|大意|来龙去脉|背景|事由|来意|起因|缘由|原因|事情(?:的)?经过|经过|过程|情况|进展|结果|恢复|影响|变化|变更|决定|证据|风险|行动项?|下一步|待办|要点|步骤|事项|时间|日期|数量|单位|金额|细节|表格|项目符号|图表|图例|示意图|标题|小标题|说明|提示|示例|例子|问题|范围|标点|读者|使用者|用户|收件人|负责人|责任|交付|采购|配件|验收|举措|措施|计划|建议|安排|需求|条件|顺序|目的|理由|主题|原则"#
    // Activity nouns may qualify a process field. They cannot introduce a
    // new action or absorb material after the completed field.
    private static let chineseProcessField = #"(?:维修|检修|维护)的?(?:经过|过程|进展)"#
    private static let chineseFieldPhrase = #"(?:[一二两三四五六七八九几](?:条|个|项)?)?(?:(?:简(?:单|要|短)|概括性|清楚|相关|主要|关键|具体|预计|已知|受影响)(?:的)?)?(?:"# +
        chineseProcessField + #"|(?:后续|故障|事故|停运|出错|事件)?(?:"# + chineseContentField +
        #"))(?:的?(?:安排|情况|现状|摘要|进度|内容|事项|细节|信息|要点|顺序|节点|步骤|计划|方案|时点|建议|措施|范围|说明|清单|问题|原因|责任人|读者|使用者))?"#
    private static let chineseContentQuestion =
        #"(?:(?:具体|首先|预计)?(?:发生了?|改变了?|变更了?|出了?|出现了?|要做|该做|需要做)?什么|(?:具体|预计)?(?:如何|怎么|怎样|何时)(?:恢复|处理|操作|使用|执行|推进|解决|调整|完成|变更|开始|结束|继续)|(?:谁|哪些人|哪类人)(?:受影响|负责|需要行动)|(?:读者|用户|收件人)(?:接下来|下一步)?(?:需要|应该|要|该)做什么)"#
    private static let chineseContentOperand = pattern(
        #"\A\s*(?:(?:"# + chineseContentQuestion + "|" + chineseFieldPhrase +
        #")(?:(?:和|与|及|以及|、)(?:"# + chineseFieldPhrase +
        #"))*)(?:放(?:在|到)?(?:句首|开头|最前面|前面|第一段|正文|末尾|结尾|最后))?\s*\z"#)
    private static let chineseContentHead = pattern(
        #"\A(?:(?:请|都|就|只|尽量|一定|优先|应|要|用)\s*)*(?:写明|写上|写出|写下|写|说明|说清|说说|说|讲清|讲|交代|描述|表述|解释|提到|列出|列明|列|补上|补充|补|概括|给出|摆出|摆|放上|放|附上|附|强调|指出)\s*"#)
    private static let chineseCompletedPlacement = pattern(
        #"(?:放|写|列|置)(?:在|到)?(?:句首|开头|最前面|前面|第一段|第一句|正文|末尾|结尾|最后面)(?!的)"#)
    private static let chineseFormatInstrument = pattern(
        #"(?:使用|采用|改用|用|写成|分成)(?:简短的?|简洁的?|简明的?|清晰的?)?(?:分点|分段|分栏|短段落|段落|短句|短段|长句|短标题|小标题|项目符号|项目列表|项目清单|清单|图标|图表|列表|表格|两栏|三栏)"#)
    private static let chineseFormatContinuation = pattern(
        #"\A(?:来|分别|逐项)?(?:撰写|写|起草|整理|记录|标注|说明|表达|表述|列|描述|呈现|组织|排版|称呼|展示)"#)
    private static let chineseTreatedGenre = pattern(
        #"用(?:简短的?|简洁的?|简明的?|清晰的?)?(?:分点|分段|分栏|段落|短句|短段|长句|短标题|小标题|项目符号|列表|表格)(?:来|分点)?(?:撰?写|整理|起草)(?:工作)?(?:周报|月报|日报|报告|文档|简报|公告|公报|通告|通知|邮件|信件|简讯|新闻稿|日志|指南|纪要|纪实|文案)"#)
    private static let chineseArrangementEnd = pattern(
        #"(?:交代|写|说|讲|列|说明|描述|解释)(?:清楚|明白|详细|简要)?\z"#)

    private static func chineseOrderedOperandIsWriting(_ body: String) -> Bool {
        if body.hasPrefix("把") || body.hasPrefix("将") {
            if has(chineseCompletedPlacement, in: body) { return true }
            guard let action = LocalMemorySignals.matches(chineseArrangementEnd, in: body).first,
                  let range = Range(action.range, in: body) else { return false }
            return has(chineseContentOperand, in: String(body[body.index(after: body.startIndex)..<range.lowerBound]))
        }
        guard let action = LocalMemorySignals.matches(chineseContentHead, in: body).first,
              let range = Range(action.range, in: body) else { return true }
        return has(chineseContentOperand, in: String(body[range.upperBound...]))
    }

    private static func isAbstractContent(_ fragment: String, chinese: Bool) -> Bool {
        if chinese { return has(chineseContentOperand, in: fragment) }
        if has(englishAbstractContent, in: fragment) { return true }
        // Permit ordinary inflected or unfamiliar adjectives before a known
        // abstract field. An unfamiliar subject or object is not a modifier.
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = fragment
        tagger.setLanguage(.english, range: fragment.startIndex..<fragment.endIndex)
        var found = false
        tagger.enumerateTags(in: fragment.startIndex..<fragment.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, span in
            found = has(englishAbstractContent, in: String(fragment[span.lowerBound...]))
            return !found && (tag == .adjective || tag == .adverb || tag == .determiner)
        }
        return found
    }

    // Whole requests are eligible. A writing cue in one clause does not authorize
    // a different subject, assertion, or task elsewhere in the request.
    private static let englishTextHead = pattern(
        #"\A(?:reports?|reviews?|summar(?:y|ies)|recaps?|briefings?|outlines?|memos?|notes?|guides?|notices?|paragraphs?|sentences?|headings?|subheadings?|titles?|captions?|tables?|lists?|bulletins?|announcements?|emails?|drafts?|updates?|formats?|charts?|sections?|abbreviations?|acronyms?|name|voice|tone|style|wording)\z"#)
    private static let englishPossessive = pattern(#"\A(?:my|our|your|his|her|their)\z"#)
    private static let englishAuthorFrame = pattern(
        #"\A(?:my|our|the)\s+(?:usual\s+|default\s+|standing\s+|writing\s+|drafting\s+)?(?:preference|practice|approach|habit|convention|rule|style|tone)\b"#)
    private static let englishQualifier = pattern(
        #"\A(?:for|in|during|on|when(?:ever)?|while|if|as)\b"#)
    private static let englishOrder = pattern(#"\b(?:and then|then|before|after|followed by)\s+"#)
    private static let englishInfinitive = pattern(#"\b(?:prefer|tend) to\s+"#)
    private static let englishArticle = pattern(#"\A(?:a|an|the)\s+"#)
    private static let englishDefiniteSubject = pattern(#"\A(?:the|this|that|these|those)\z"#)
    private static let englishPresentation = pattern(
        #"\A(?:put|place|keep|use|give|call|address|switch|add|insert|include|omit|avoid|remove|drop|cut|trim|split|arrange|lead|draft|write|compose|organize|format|style|describe|discuss|explain|say|mention|state|note|outline|summari[sz]e|list|show|open|start|begin|close|end|follow|make|spell|capitali[sz]e|favor|favour|prefer|like|set|get)\z"#)
    private static let englishClauseLead = pattern(
        #"\A(?:(?:and|or|but|then|first|finally|next|please|usually|always|also|never|normally|routinely|generally|in future|going forward|from now on)\s+)+"#)
    private static let englishFactSubject = pattern(#"\A(?:he|she|they|we|you|i|someone|somebody|everyone|anyone|one|none)\z"#)
    private static let englishSubordination = pattern(
        #"\b(?:what|when(?:ever)?|which|who|why|how|where|if|rather)\b(?:\s+\p{L}+(?:['’]\p{L}+)?)?\s*\z"#)
    // A restrictive clause can describe the readability of the text element
    // governed by a writing verb. Recognize only the complete modifier.
    private static let englishReadabilityRelative = pattern(
        #"\b(?:prefer|like|favou?r|use|keep|write|include)\s+(?:[a-z]+\s+){0,3}(?:headings?|subheadings?|captions?|titles?|paragraphs?|sentences?)\s+((?:that\s+)?readers\s+can\s+(?:(?:easily|quickly)\s+)?(?:read|scan|skim|follow|understand)(?:\s+(?:easily|quickly|at a glance))?)\z"#)

    private static func englishClauseIsWriting(_ clause: String) -> Bool {
        let text = LocalMemorySignals.replacing(englishClauseLead, in: clause, with: "")
        guard !text.isEmpty else { return true }
        if has(standingIntent, in: text), !has(writingTopic, in: text),
           !has(writingTreatment, in: text), !has(englishOrder, in: text) {
            // A temporal phrase may stand alone. It cannot contain operands.
            return has(temporalFrame, in: text)
        }
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        tagger.string = text
        let range = text.startIndex..<text.endIndex
        tagger.setLanguage(.english, range: range)
        var tokens: [(word: String, range: Range<String.Index>, tag: NLTag?, lemma: String)] = []
        tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass, options: [.omitPunctuation, .omitWhitespace]) { tag, span in
            let word = text[span].lowercased()
            let lemma = tagger.tag(at: span.lowerBound, unit: .word, scheme: .lemma).0?.rawValue.lowercased() ?? word
            tokens.append((word, span, tag, lemma))
            return true
        }
        let relative = LocalMemorySignals.matches(englishReadabilityRelative, in: text).first
            .flatMap { Range($0.range(at: 1), in: text) }

        for index in tokens.indices where has(englishPossessive, in: tokens[index].word) {
            let tail = text[tokens[index].range.lowerBound...]
            if has(englishAuthorFrame, in: String(tail)) { continue }
            // A possessive can introduce the author's document or text feature.
            // Another possessed object has no role in an automatic writing rule.
            let following = tokens.dropFirst(index + 1).prefix(4)
            guard let head = following.firstIndex(where: { has(writingTopic, in: $0.word) }),
                  following[..<head].allSatisfy({ $0.tag == .adjective || $0.tag == .noun || $0.tag == .adverb }) else { return false }
        }
        for index in tokens.indices.dropFirst() where tokens[index].tag == .verb {
            let verb = tokens[index]
            guard let subjectIndex = tokens[..<index].lastIndex(where: { $0.tag != .adverb }) else { continue }
            let subject = tokens[subjectIndex]
            let prefix = text[..<subject.range.lowerBound]
            if has(englishFactSubject, in: subject.word) {
                let selfAuthored = subject.word == "i" || subject.word == "we"
                if selfAuthored, has(englishPresentation, in: verb.lemma) || has(authorPreference, in: text),
                   subjectIndex == 0 || (has(englishQualifier, in: String(prefix)) && has(writingTopic, in: String(prefix))) {
                    continue
                }
                guard has(englishSubordination, in: String(prefix)) else { return false }
            }
            if subject.tag == .noun && !has(writingTopic, in: subject.word) && !has(englishTextHead, in: subject.word) {
                // A bare noun followed by a predicate can start another clause.
                // Generic author frames and embedded content have a governor.
                if has(englishAuthorFrame, in: text) && verb.lemma == "be" && index < 7 { continue }
                let modifiesText = relative.map { $0.contains(subject.range.lowerBound) && $0.contains(verb.range.lowerBound) } ?? false
                guard modifiesText || has(englishTextHead, in: verb.word) ||
                        has(englishSubordination, in: String(prefix)) else { return false }
            }
        }
        for index in tokens.indices.dropFirst() where has(englishDefiniteSubject, in: tokens[index].word) {
            // A second definite noun phrase after a complete text noun needs
            // a connective. Taggers can label its predicate as a noun.
            if tokens[index].word == "that", tokens[index].range.lowerBound == relative?.lowerBound { continue }
            guard !has(englishTextHead, in: tokens[index - 1].word) else { return false }
        }

        let orders = LocalMemorySignals.matches(englishOrder, in: text).compactMap { Range($0.range, in: text) }
        if !orders.isEmpty {
            var start = text.startIndex
            for end in orders + [text.endIndex..<text.endIndex] {
                let action = String(text[start..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
                let first = tokens.first(where: { $0.range.lowerBound >= start && $0.range.lowerBound < end.lowerBound })
                guard has(writingTopic, in: action) || has(writingTreatment, in: action) ||
                        has(authorPreference, in: action) ||
                        has(englishAbstractContent, in: LocalMemorySignals.replacing(englishArticle, in: action, with: "")) ||
                        first.map({ has(englishPresentation, in: $0.lemma) }) == true else { return false }
                start = end.upperBound
            }
        }
        // Leading clauses and explicit action transitions must remain within
        // writing. A core preference later in the request cannot excuse them.
        let infinitives = LocalMemorySignals.matches(englishInfinitive, in: text).compactMap {
            Range($0.range, in: text).map(\.upperBound)
        }
        let transitions = orders.map(\.upperBound) + infinitives
        for start in [text.startIndex] + transitions {
            guard let token = tokens.first(where: { $0.range.lowerBound >= start && $0.tag != .adverb }),
                  token.tag == .verb else { continue }
            guard has(englishPresentation, in: token.lemma) else { return false }
        }
        return has(authorPreference, in: text) || has(writingTopic, in: text) ||
            has(writingTreatment, in: text) || has(orderedContents, in: text) ||
            tokens.first.map { has(englishPresentation, in: $0.lemma) } == true ||
            (has(englishQualifier, in: text) && has(englishAbstractContent, in: String(text.drop(while: { !$0.isWhitespace }))))
    }

    private static let temporalFrame = pattern(
        #"\A(?:(?:以后|今后|往后)(?:都)?(?:这|那)样|以后|今后|往后|此后|从今往后|从下次起|后续|日后|长期|平时|from (?:now|here) on|from this point on|going forward|moving forward|in (?:the )?future|as a (?:standing )?rule|by default)\z"#)
    private static let chineseActor = pattern(#"我(?:们)?|你(?:们)?|您|他(?:们)?|她(?:们)?|对方|本人|(?:这|那)(?:位|名)"#)
    private static let chineseAuthorFrame = pattern(
        #"\A我(?:们)?(?:自己)?(?:的)?(?:习惯|惯例|偏好|一贯|更?(?:喜欢|倾向|希望|想|建议|宁可|宁愿)|平时|通常|一般|一直|总是|会|(?:在)?(?:写作|行文|撰写|写))"#)
    private static let chineseAuthorLead = pattern(
        #"\A(?:(?:以后|今后|往后|此后|平时|平日|后续|日后|从今往后|长期|通常|一般|每次|写作|行文|措辞|语气)(?:上|方面|时)?|(?:每次|今后|以后|往后)?(?:写|撰写|起草)\p{Han}{1,18}(?:时|的时候)|(?:周报|月报|简报|报告|邮件|文章|通知)(?:里|中|时)?)*(?:(?:请)?帮(?:忙)?)?\z"#)
    private static let chinesePreferenceObject = pattern(
        #"我(?:们)?(?:一向|向来|平时|通常|一般|更|最)?(?:偏好|喜欢|倾向于|习惯用)(?:用|写)?(?:简短|简洁|简明|紧凑|精炼|清晰|平实|正式|短|长)(?:的)?(?:段落|句子|标题|短句|通知|周报|月报|简报|报告|邮件|文章|文案|纪要|摘要|段|句)"#)
    private static let chineseCompletedTreatment = pattern(
        #"(?:格式|标题|正文|段落|句子|语气|行文|称呼|措辞|主题|列名)(?:要|应|都|宜|尽量|保持|写得|更)?(?:统一|清楚|清晰|简短|简洁|简明|精炼|紧凑|平实|温和|正式|短|长)"#)
    private static let chineseWritingContinuation = pattern(
        #"\A(?:来|地|些|一点|一些|点儿?|为|在|里|中|和|与|或|并|且|而|又|用|只|以|按|分|开头|首段|段首|结尾|末尾|每|先|再|也|都|一贯|以后|今后|往后|之?后|即|就|为主|左右|时|的时候)"#)
    private static let chineseWritingSubject = pattern(
        #"\A(?:我(?:们)?|你(?:们)?|您)(?:的)?(?:这类|每份|日常|例行|工作|月度|每周|每月)?(?:通知|报告|简报|周报|月报|文稿|稿件|邮件|文章|文件|文档|备忘录|纪要|写法|方式|语气|文风|格式|标题|摘要|段落|句子|说明|行文|措辞)"#)
    private static let chineseFactAspect = pattern(
        #"已经|现已|刚刚|刚才|昨(?:天|日|晚)|(?:上|本)(?:周|个月|月)已|正在|还在|尚未|获准|完毕|做完了|经查|据悉|据称"#)
    private static let chineseOrder = pattern(#"(?:先|再|然后|随后|接着|最后|其次|同时)(?!前|后|生|行|也|见)"#)
    private static let chinesePresentation = pattern(
        #"\A(?:(?:请|要|都|应当|应该|应|须|尽量|尝试|可以|务必|别|不要|只|就|统一|始终|尽可能|优先|更)\s*)*(?:用|写|说|讲|列|放|置|提|附|交代|说明|描述|表述|解释|指出|呈现|展现|保留|省略|避免|压缩|减少|增加|调整|保持|改|加|补|去掉|删|分|归纳|定调|简化|整理|总结|概括|给出|收尾|短|长|简|紧凑|清晰|把|将)"#)
    private static let chineseEmbeddedActor = pattern(
        #"(?:称呼(?:读者|用户)?(?:为)?|(?:用|以)|(?:先|再)?(?:说明|交代|描述)|(?:把|将))\s*\z"#)
    private static let chineseQuestionContent = pattern(#"\A(?:我(?:们)?|你(?:们)?|您)(?:接下来|下一步)?(?:怎么|如何|要做什么|该做什么|需要做什么)"#)

    private static func chineseClauseIsWriting(_ text: String) -> Bool {
        if has(temporalFrame, in: text) { return true }
        guard !has(chineseFactAspect, in: text) else { return false }
        let completed = [chinesePreferenceObject, chineseCompletedTreatment, chineseCompletedPlacement, chineseTreatedGenre]
            .flatMap { LocalMemorySignals.matches($0, in: text) }
        for match in completed {
            guard let span = Range(match.range, in: text) else { return false }
            let tail = String(text[span.upperBound...])
            guard tail.isEmpty || has(chineseWritingContinuation, in: tail) else { return false }
        }
        for match in LocalMemorySignals.matches(chineseFormatInstrument, in: text) {
            guard let span = Range(match.range, in: text) else { return false }
            let tail = String(text[span.upperBound...])
            guard tail.isEmpty || has(chineseWritingContinuation, in: tail) ||
                    has(chineseFormatContinuation, in: tail) else { return false }
        }
        for match in LocalMemorySignals.matches(chineseActor, in: text) {
            guard let span = Range(match.range, in: text) else { return false }
            let suffix = String(text[span.lowerBound...])
            let prefix = String(text[..<span.lowerBound])
            if has(chineseAuthorFrame, in: suffix) {
                guard has(chineseAuthorLead, in: prefix) else { return false }
                continue
            }
            if has(chineseWritingSubject, in: suffix) { continue }
            if has(chineseEmbeddedActor, in: prefix),
               (has(chineseQuestionContent, in: suffix) ||
                    (has(addressPayload, in: text) && ["你", "您", "我们"].contains(String(text[span])))) { continue }
            return false
        }
        let transitions = LocalMemorySignals.matches(chineseOrder, in: text).compactMap { Range($0.range, in: text) }
        for (index, span) in transitions.enumerated() {
            let end = index + 1 < transitions.count ? transitions[index + 1].lowerBound : text.endIndex
            let body = text[span.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if !has(chinesePresentation, in: body) && !has(writingTopic, in: body) { return false }
            guard chineseOrderedOperandIsWriting(body) else { return false }
        }
        return has(writingTopic, in: text) || has(writingTreatment, in: text) ||
            has(orderedContents, in: text) || has(chinesePresentation, in: text) ||
            transitions.first?.lowerBound == text.startIndex
    }

    private static func clausesAreWriting(_ text: String) -> Bool {
        text.components(separatedBy: clauseSeparators).allSatisfy { raw in
            let clause = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".。!！")))
            guard !clause.isEmpty else { return true }
            return has(han, in: clause) ? chineseClauseIsWriting(clause) : englishClauseIsWriting(clause)
        }
    }

    private static func writingContent(_ original: String) -> Bool {
        // Remove a known formatting count only from the syntax check. The
        // classified and stored strings retain the number exactly.
        let text = LocalMemorySignals.replacing(formatCount, in: original, with: "")
        guard text.unicodeScalars.allSatisfy({
            CharacterSet.letters.contains($0) || CharacterSet.nonBaseCharacters.contains($0) ||
                CharacterSet.whitespaces.contains($0) || allowedPunctuation.contains($0)
        }), !has(externalWork, in: text), !has(sourcesAndPeople, in: text),
            !has(unrelatedReference, in: text), !containsPerson(text) else { return false }
        guard !has(addressingUnknown, in: text) || has(addressPayload, in: text) else { return false }
        guard clausesAreWriting(text) else { return false }
        let chinese = has(han, in: text)
        let literalPayloads = LocalMemorySignals.matches(chinese ? chinesePayload : englishPayload, in: text)
        return literalPayloads.allSatisfy { match in
            guard let object = Range(match.range(at: 1), in: text) else { return false }
            let objects = LocalMemorySignals.replacing(payloadConjunction, in: String(text[object]), with: "|")
            return objects.split(separator: "|").allSatisfy { isAbstractContent(String($0), chinese: chinese) }
        }
    }

    private static func isPerson(_ label: String) -> Bool {
        // Use a fixed project frame so punctuation and the label's position in
        // a request cannot change whether the same explicit scope is accepted.
        let chinese = has(han, in: label)
        let prefix = chinese ? "在" : "Project "
        let text = prefix + label + (chinese ? "项目中工作。" : "")
        let start = text.index(text.startIndex, offsetBy: prefix.count)
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        tagger.setLanguage(chinese ? .simplifiedChinese : .english, range: text.startIndex..<text.endIndex)
        let (tag, range) = tagger.tag(at: start, unit: .word, scheme: .nameType)
        return tag == .personalName && range.lowerBound == start
    }

    fileprivate struct Admitted {
        let original: String
        let quote: String
        let reference: String
        let context: LocalMemoryContext?
        var scope: LocalMemoryScope { context == nil ? .global : .situational }
    }

    fileprivate static func admit(_ submitted: String) -> Admitted? {
        let original = submitted.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (try? LocalMemoryRecord.normalized(original)) == original else { return nil }
        let duration = expiry(of: original)
        let body = duration?.body ?? original
        let scan = LocalMemorySignals.replacing(quotedPronoun, in: body, with: "你")
        // Quotation around a literal form of address is only allowed in an
        // actual address instruction, never as a standalone or reported quote.
        guard (scan == body || has(address, in: scan)), !has(quotation, in: scan),
              !has(outsideTask, in: scan), !has(oneOff, in: scan),
              !has(privateOrFactual, in: scan), !has(thirdParty, in: scan),
              !has(materialFrame, in: scan), !has(reportOrAssertion, in: scan),
              !has(scopeToken, in: scan), !has(noWritingPreference, in: scan) else { return nil }
        let labels = projectScopes(in: body)
        guard labels.count <= 1 else { return nil }
        var quote = body
        var reference = body
        var project = ""
        if let scoped = labels.first {
            project = String(body[scoped.label])
            guard has(projectLabel, in: project), !has(privateLabel, in: project),
                  !has(unspecifiedProject, in: project), !isPerson(project),
                  has(documentLabel, in: project) || !has(acronym, in: project) else { return nil }
            reference = removing(scoped.phrase, from: body)
            guard reference.range(of: project, options: [.caseInsensitive, .widthInsensitive]) == nil else { return nil }
            quote.replaceSubrange(scoped.label, with: "MX")
        }
        let context = LocalMemoryContext(project: project, validThrough: duration?.date)
        guard (labels.isEmpty && duration == nil) || context != nil else { return nil }

        let check = LocalMemorySignals.replacing(quotedPronoun, in: reference, with: has(han, in: reference) ? "你" : "you")
        let projectMentions = LocalMemorySignals.matches(projectWord, in: quote).count
        let scopeIsExplicit = labels.isEmpty ? projectMentions == 0 :
            projectMentions == 1 || (projectMentions == 0 && has(documentLabel, in: project))
        guard scopeIsExplicit, check.filter(\.isLetter).count >= 5,
              has(writingTopic, in: check), has(writingTreatment, in: check) || has(orderedContents, in: check),
              has(standingIntent, in: check) || has(authorPreference, in: check) || has(recurringGenre, in: check),
              writingContent(check) else { return nil }
        return Admitted(original: original, quote: quote, reference: reference, context: context)
    }

    static func statement(_ submitted: String) -> String? { admit(submitted)?.original }

    static func modelInput(for statement: String) -> String {
        guard let admitted = admit(statement), admitted.original == statement else { return "" }
        return admitted.quote
    }

    static func context(of statement: String, scope: LocalMemoryScope) -> LocalMemoryContext? {
        guard scope == .situational else { return nil }
        return admit(statement)?.context
    }

    static func candidate(from submitted: String) -> String? {
        if let preference = statement(submitted) { return preference }
        // A short, standalone request for a draft can accompany a preference.
        // Other fragments could be quoted material or personal details.
        let draft = #"^(?:请)?(?:先)?(?:起草|草拟|拟|写)(?:一(?:份|版|稿)|个)?(?:草稿|初稿)?(?:吧)?[。.]?$|^(?:please\s+)?(?:draft|write|compose)\s+(?:(?:a|the)\s+(?:first\s+)?draft|one|it)[.]?$"#
        let sentence = try! NSRegularExpression(pattern: #"[^。.!?！？]+[。.!?！？]?"#)
        let parts = LocalMemorySignals.fragments(sentence, in: submitted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !submitted.contains("\n"), !submitted.contains("\r"), parts.count == 2,
              parts.joined().filter({ !$0.isWhitespace }) == submitted.filter({ !$0.isWhitespace }) else { return nil }
        if parts[0].range(of: draft, options: [.regularExpression, .caseInsensitive]) != nil {
            return statement(parts[1])
        }
        guard parts[1].range(of: draft, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return statement(parts[0])
    }

    static func scope(of statement: String, model: LocalMemoryScope) -> LocalMemoryScope? {
        guard model != .privateOnly else { return nil }
        return admit(statement)?.scope
    }

    static func automaticText(_ record: LocalMemoryRecord) -> String? {
        guard record.scope != .privateOnly, record.context?.isCurrent != false else { return nil }
        guard record.wasLearned else { return record.text }
        guard let admitted = admit(record.text), admitted.original == record.text,
              admitted.scope == record.scope, admitted.context == record.context else { return nil }
        return admitted.reference
    }

    static func permitsRecall(_ record: LocalMemoryRecord) -> Bool {
        guard record.scope != .privateOnly else { return false }
        guard record.wasLearned else { return true }
        guard let admitted = admit(record.text), admitted.original == record.text else { return false }
        return admitted.scope == record.scope && admitted.context == record.context
    }
}

struct LocalMemoryOllama: Equatable, Sendable {
    private enum Failure: Error { case unavailable, responseLimit }
    let port: Int
    let model: String

    init?(port: Int, model: String) {
        let lower = model.lowercased()
        guard (1...65535).contains(port), model.utf8.count <= 128,
              model.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]*$"#, options: .regularExpression) != nil,
              !lower.contains("cloud"), !lower.contains(".."), !lower.contains("://") else { return nil }
        self.port = port
        self.model = model
    }

    var address: String { "127.0.0.1:\(port)" }

    private struct Catalog: Decodable {
        struct Entry: Decodable { let name: String; let size: Int64; let digest: String }
        let models: [Entry]
    }

    private struct ModelInfo: Decodable {
        let remote_host: String?
        let remote_model: String?
        let capabilities: [String]?
    }

    private struct Response: Decodable { let response: String; let done: Bool }
    private struct Classification: Decodable { let scope: String; let quote: String }

    static func validatedScope(_ response: String, statement: String) -> LocalMemoryScope? {
        guard let admitted = LocalMemoryExtraction.admit(statement), admitted.original == statement else { return nil }
        return validatedScope(response, admitted: admitted)
    }

    private static func validatedScope(_ response: String, admitted: LocalMemoryExtraction.Admitted) -> LocalMemoryScope? {
        let string = #"["](?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*["]"#
        let scopeField = #"["]scope["]\s*:\s*"# + string
        let quoteField = #"["]quote["]\s*:\s*"# + string
        let wireShape = #"\A\s*\{\s*(?:"# + scopeField + #"\s*,\s*"# + quoteField + "|" +
            quoteField + #"\s*,\s*"# + scopeField + #")\s*\}\s*\z"#
        guard admitted.context?.isCurrent != false, response.utf8.count <= 4096,
              response.range(of: wireShape, options: .regularExpression) != nil,
              let result = try? JSONDecoder().decode(Classification.self, from: Data(response.utf8)),
              result.quote.utf8.elementsEqual(admitted.quote.utf8),
              result.scope == admitted.scope.rawValue else { return nil }
        // A model acceptance cannot loosen or invent the locally parsed scope.
        return admitted.scope
    }

    func installed() async throws {
        let data = try await request("tags", deadline: 4)
        let name = model.contains(":") ? model : model + ":latest"
        // Ollama cloud stubs can appear in /api/tags. Require installed weights
        // and refuse models declaring a remote origin before sending any text.
        guard try JSONDecoder().decode(Catalog.self, from: data).models.contains(where: {
            $0.name == name && $0.size >= 32 * 1024 * 1024 && !$0.digest.isEmpty
        }) else { throw Failure.unavailable }
        let description = try await request("show", body: ["model": model], deadline: 4)
        let info = try JSONDecoder().decode(ModelInfo.self, from: description)
        guard info.remote_host?.isEmpty != false, info.remote_model?.isEmpty != false,
              info.capabilities?.contains("completion") != false else { throw Failure.unavailable }
    }

    func classify(_ statement: String) async throws -> LocalMemoryScope? {
        guard let admitted = LocalMemoryExtraction.admit(statement), admitted.original == statement,
              admitted.context?.isCurrent != false else { return nil }
        try await installed()
        let instructions = """
        The JSON string is the user's own writing instruction. Decide whether it gives an ongoing rule for how to write.
        Paragraph length, section titles, tone, pronoun choice, icons and other visual formatting, and the order of
        information in a text can all be writing preferences. A rule can cover a genre or a specific project.
        判断用户本人是否提出持续适用的正文写法。结构、语气、人称、标点和图标等版式都可作为写法。
        “日后写指南，步骤要放在说明之前”是正文顺序。“为MX项目写简讯时，首先说明读者下一步该做什么”是项目内的正文规则。
        “先去检查存货，再写简讯”和“我同事习惯用短句”都不是用户自己的持续正文写法。
        Checking inventory, releasing a document, and choosing a delivery method are work outside the text.
        Reject those instructions, one-time requests, supplied materials, reported speech, sensitive details, and unclear intent.
        MX is a local project or document identifier. The app has \(admitted.context?.validThrough == nil ? "not set" : "set") an explicit end date.
        Do not infer scope from a genre. If eligible, copy the complete input verbatim to quote, and use scope "\(admitted.scope.rawValue)".
        For illustration only, if the input were "Prefer informative subheadings from now on.", the eligible object
        would be {"scope":"\(admitted.scope.rawValue)","quote":"Prefer informative subheadings from now on."}.
        If ineligible, return {"scope":"reject","quote":""}. Return exactly one JSON object with scope and quote.
        """
        let input = try JSONEncoder().encode(admitted.quote)
        let format: [String: Any] = [
            "type": "object", "required": ["scope", "quote"], "additionalProperties": false,
            "properties": [
                "scope": ["enum": [admitted.scope.rawValue, "reject"]],
                "quote": ["enum": [admitted.quote, ""]]
            ]
        ]
        let data = try await request("generate", body: [
            "model": model, "system": instructions, "prompt": String(decoding: input, as: UTF8.self),
            "stream": false, "think": false, "format": format, "keep_alive": "30s",
            "options": ["temperature": 0, "num_ctx": 1536, "num_predict": 220]
        ], deadline: 35)
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.done else { return nil }
        return Self.validatedScope(response.response, admitted: admitted)
    }

    private func request(_ path: String, body: [String: Any]? = nil, deadline: TimeInterval) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                                    "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        configuration.timeoutIntervalForRequest = deadline
        configuration.timeoutIntervalForResource = deadline
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: URL(string: "http://\(address)/api/\(path)")!)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
        var data = Data()
        let limit = path == "generate" ? 32_768 : 2_000_000
        for try await byte in bytes {
            if data.count == limit { throw Failure.responseLimit }
            data.append(byte)
        }
        return data
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
