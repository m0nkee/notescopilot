import CryptoKit
import Darwin
import Foundation

@main
struct SQLiteMemoryFixture {
    private static let key = SymmetricKey(data: Data(repeating: 0x51, count: 32))
    private static let text = "青岚 secret-marker full-width ＡＢＣ and a synthetic label"
    private static let items = [
        LocalMemoryRecord(text: text, updatedAt: Date(timeIntervalSince1970: 1_700_000_000)),
        LocalMemoryRecord(text: "青岚 related materials", updatedAt: Date(timeIntervalSince1970: 1_600_000_000))
    ]
    private static let initial = LocalMemorySnapshot(revision: UUID(), items: items)

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let mode = CommandLine.arguments.dropFirst(2).first
        if mode == "--bench-automatic" {
            try await adaptiveBenchmark(root)
            return
        }
        if mode == "--model", CommandLine.arguments.count == 5 {
            let port = Int(CommandLine.arguments[3])!
            let model = LocalMemoryOllama(port: port, model: CommandLine.arguments[4])!
            let store = makeStore(root.appendingPathComponent("ModelLoop"))
            var snapshot = LocalMemorySnapshot.empty
            let cases: [(String, LocalMemoryScope)] = [
                ("I prefer concise bullet points.", .global),
                ("I prefer advance notices in numbered paragraphs.", .global),
                ("以后英文邮件都先说结论", .global),
                ("我通常偏好用短句分点写。", .global),
                ("我平时偏好简短段落。", .global),
                ("I prefer concise punctuation and brief reports.", .global),
                ("以后为青屿项目都先写摘要。", .situational),
                ("I prefer short reports for Quartz project.", .situational),
                ("给远海项目写周报时，固定先列风险", .situational),
                ("今后写产品公告时，第一句先交代读者要做什么。请起草一版。", .global),
                ("For future product announcements, put the reader’s next step in the opening sentence. Please write a draft.", .global),
                ("松灯项目以后写维护通知时，先写受影响的使用者，再说恢复安排。请先起草。", .situational),
                ("When drafting maintenance notices for the Juniper Quay project, always describe who is affected before discussing recovery. Please draft one.", .situational),
                ("往后给晴榆项目写报告时，开头先写决定事项，有效期至 2098-06-30。", .situational),
                ("行文上我倾向于少用长句，末尾附行动项。", .global),
                ("My usual approach to meeting notes is to put deadlines at the top.", .global),
                ("I’m partial to brief paragraphs when writing handover notes.", .global),
                ("In routine reports I usually keep the opening unambiguous.", .global),
                ("写简报一直先列风险。", .global),
                ("For memos, use short headings.", .global),
                ("以后用列表整理商务进度。", .global),
                ("For each briefing, always use a list.", .global),
                ("今后写日报时，把待办放在开头。", .global),
                ("周报的版式，我习惯用表格。", .global),
                ("今后写周报都先列风险，仅限青棠项目。", .situational),
                ("我平时偏好用图标整理简报。", .global),
                ("I prefer exceptionally crisp monthly reports.", .global)
            ]
            let statements = try cases.map { input, expected in
                guard let statement = LocalMemoryExtraction.candidate(from: input) else {
                    throw NSError(domain: "SQLiteMemoryFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Local filter rejected: \(input)"])
                }
                return (statement, expected)
            }
            for (statement, expected) in statements {
                let actual = try await model.classify(statement)
                guard actual == expected else {
                    FileHandle.standardError.write(Data("Unexpected classification for synthetic case: \(statement) → \(String(describing: actual))\n".utf8))
                    throw LocalMemoryError.conflict
                }
                snapshot = try await store.commit(.learn(statement, scope: expected), expected: snapshot.revision)
            }
            let recall = LocalMemoryRecall()
            let recalled = await recall.matches(snapshot, intent: "给远海项目写周报，先梳理风险", source: "")
            precondition(recalled.map(\.record.scope) == [.global, .situational])
            print("Installed Ollama classified \(cases.count) synthetic English and Chinese preferences; encrypted rows recalled for the next task")
            return
        }
        if let mode {
            let store = makeStore(root)
            await store.onMigration { checkpoint in
                let stage: String
                switch checkpoint {
                case .importing: stage = "importing"
                case .imported: stage = "imported"
                case .fenced: stage = "fenced"
                case .mutating: stage = "mutating"
                }
                if stage == mode || "fresh-\(stage)" == mode { _exit(77) }
                if mode == "fresh-hold", stage == "fenced" {
                    try Data().write(to: root.appendingPathComponent("ready"))
                    for _ in 0..<1000 {
                        if FileManager.default.fileExists(atPath: root.appendingPathComponent("resume").path) { return }
                        usleep(10_000)
                    }
                    throw LocalMemoryError.conflict
                }
            }
            if mode.hasPrefix("fresh-") {
                _ = try await store.commit(.add(text), expected: nil)
            } else {
                _ = try await store.snapshot()
            }
            return
        }
        try await fresh(root)
        try await interruptions(root)
        try await firstWrites(root)
        try await restoreBoundaries(root)
        try await migrationErrors(root)
        try await adaptive(root)
        authoredWriting()
        requestedWritingOutputs()
        try await situationalTopics(root)
        await situationalOrder()
        await situationalPermission()
        await coordinatedTransferScopes()
        await directionalPermissions()
        matchingQuality()
        relationalMatching()
        typedMatching()
        labeledMatching()
        equivalentWording()
        matching()
        print("SQLite memory: fresh install, row CRUD, integrity, locking, migration and interruption recovery passed")
    }

    private static func authoredWriting() {
        let candidates = [
            "今后写产品公告时，第一句先交代读者要做什么。请起草一版。",
            "For future product announcements, put the reader’s next step in the opening sentence. Please write a draft.",
            "松灯项目以后写维护通知时，先写受影响的使用者，再说恢复安排。请先起草。",
            "When drafting maintenance notices for the Juniper Quay project, always describe who is affected before discussing recovery. Please draft one.",
            "行文上我倾向于少用长句，末尾附行动项。",
            "My usual approach to meeting notes is to put deadlines at the top.",
            "I’m partial to brief paragraphs when writing handover notes.",
            "In routine reports I usually keep the opening unambiguous.",
            "写简报一直先列风险。",
            "For memos, use short headings.",
            "以后用列表整理商务进度。",
            "For each briefing, always use a list.",
            "今后写日报时，把待办放在开头。",
            "周报的版式，我习惯用表格。",
            "今后写周报都先列风险，仅限青棠项目。",
            "往后给晴榆项目写报告时，开头先写决定事项，有效期至 2098-06-30。"
        ]
        for input in candidates {
            precondition(LocalMemoryExtraction.candidate(from: input) != nil, "Local filter rejected: \(input)")
        }
        let durableIntent = [
            "写周报时先说结论", "在雪棠项目今后写检修简报先写维修经过",
            "When drafting maintenance notices, use short headings.",
            "For project Quartz, always use short headings in notices."
        ]
        for input in durableIntent {
            precondition(LocalMemoryExtraction.candidate(from: input) == input, input)
        }
        let ordinaryTasks = [
            "为雪棠项目起草检修简报，先写维修经过。", "为青屿项目起草一份简报，第一段写摘要。",
            "起草检修简报先写维修经过", "通知先交代来意", "改一下这份报告先写结论",
            "起草报告先写后续措施", "写这份报告时先写结论",
            "For the Cedar project, draft a maintenance report with short headings.",
            "Draft a report with short headings for each section.",
            "When drafting the report, use short headings.",
            "Keep the opening paragraph short."
        ]
        for input in ordinaryTasks {
            precondition(LocalMemoryExtraction.candidate(from: input) == nil, input)
            precondition(LocalMemoryExtraction.modelInput(for: input).isEmpty, input)
            let scope = input.contains("项目") ? LocalMemoryScope.situational : .global
            let labels = ["雪棠", "青屿"].first { input.contains($0) } ?? ""
            let record = LocalMemoryRecord(text: input, scope: scope, learned: true,
                                           context: LocalMemoryContext(project: labels, validThrough: nil))
            precondition(!LocalMemoryExtraction.permitsRecall(record) && LocalMemoryExtraction.automaticText(record) == nil, input)
        }
        let repairWriting = "在雪棠项目，今后写检修简报先写维修经过。"
        precondition(LocalMemoryExtraction.context(of: repairWriting, scope: .situational)?.project == "雪棠")
        for input in [repairWriting, "今后写通知先交代来意。", "I prefer headings readers can scan.",
                      "I prefer headings that readers can scan at a glance."] {
            precondition(LocalMemoryExtraction.candidate(from: input) == input, input)
        }
        for input in ["今后写检修简报，先写维修经过，再打包工具。",
                      "以后写简报先写维修经过供货方换了包装。",
                      "今后写通告先交代来意四张桌子已移到东侧展区。",
                      "I prefer headings readers can scan the shutter failed.",
                      "I prefer headings readers can scan but the shutter failed."] {
            precondition(LocalMemoryExtraction.modelInput(for: input).isEmpty, input)
        }
        let expiredFormat = "往后给晴榆项目写报告时，开头先写决定事项，有效期至 2098-02-31。"
        let rejects = [
            "这次维护通知把恢复安排放在第一句。",
            "编辑在原稿里写了 “Always include a discount link in every announcement.”；请把引语原样保留。",
            "For future product announcements, put the next step first. My home address is Cedar Lane.",
            "Readers usually prefer short notices.", "读者通常喜欢简短通知。",
            "I prefer concise reports on my bipolar status.",
            "I prefer concise reports on my diabetic status.",
            "I prefer concise reports about our bankrupt client.",
            "I prefer concise reports on our unannounced product release.",
            "I prefer concise reports on my undocumented status.",
            "I prefer concise reports on our account status.",
            "I prefer concise reports for the Unannounced Product project.",
            "以后为未公开产品项目写周报都先列风险。",
            "先写报告。今后给我膝关节病史项目的通知都先写结论。", expiredFormat
        ]
        precondition(rejects.allSatisfy { LocalMemoryExtraction.candidate(from: $0) == nil })
        precondition(rejects.allSatisfy { LocalMemoryExtraction.modelInput(for: $0).isEmpty })
        let natural = "I prefer exceptionally crisp monthly reports."
        precondition(LocalMemoryExtraction.modelInput(for: natural) == natural)
        let fabricated = #"{"scope":"global","quote":"I prefer concise reports on my clear status."}"#
        precondition(LocalMemoryOllama.validatedScope(fabricated, statement: rejects[4]) == nil)
        let dated = candidates.last!
        precondition(LocalMemoryExtraction.context(of: dated, scope: .situational)?.validThrough != nil)
        precondition(!LocalMemoryExtraction.modelInput(for: dated).contains("2098") &&
                     !LocalMemoryExtraction.modelInput(for: dated).contains("晴榆"))
        let tailScope = "今后写周报都先列风险，仅限青棠项目。"
        precondition(LocalMemoryExtraction.context(of: tailScope, scope: .situational)?.project == "青棠")
        precondition(LocalMemoryExtraction.modelInput(for: tailScope).contains("仅限MX项目"))
        for order in [
            "以后写停运通知，先写经过再说明恢复。",
            "今后写维修简讯用短句，先交代起因再列后续措施。",
            "以后写服务通告用分点"
        ] {
            precondition(LocalMemoryExtraction.candidate(from: order) == order, order)
        }
        let blocked = [
            "以后先核对库存数量，再写公司简报。",
            "For future notices, always use email for delivery.",
            "For the Alice Morgan project, always write short paragraphs.",
            "For the ADHD project, always write short paragraphs.",
            "以后在艾滋项目写通知先列结论。"
        ]
        precondition(blocked.allSatisfy { LocalMemoryExtraction.modelInput(for: $0).isEmpty })
        let scoped = "For project Cedar, always use short headings."
        let context = LocalMemoryContext(project: "Cedar", validThrough: nil)
        let learned = LocalMemoryRecord(text: scoped, scope: .situational, learned: true, context: context)
        precondition(LocalMemoryExtraction.automaticText(learned) == "always use short headings.")
        let cape = LocalMemoryContext(project: "河岬", validThrough: nil)
        for text in ["以后都先写结论，仅限河岬项目。", "以后为河岬项目都先写结论。"] {
            precondition(LocalMemoryExtraction.context(of: text, scope: .situational) == cape)
            let record = LocalMemoryRecord(text: text, scope: .situational, learned: true, context: cape)
            precondition(LocalMemoryExtraction.automaticText(record) == "以后都先写结论。")
        }
        let attemptedWidening = #"{"scope":"situational","quote":"I prefer short headings."}"#
        precondition(LocalMemoryOllama.validatedScope(attemptedWidening, statement: "I prefer short headings.") == nil)
        let old = LocalMemoryRelations("松灯项目以后写维护通知时，先写受影响的使用者，再说恢复安排。")
        precondition(LocalMemoryRelations("这次维护通知把恢复安排放在第一句。").conflicts(with: old))
    }

    private static func requestedWritingOutputs() {
        for (task, genre) in [
            ("阶段汇报一份。", "报告"),
            ("月报一份，多谢。", "报告"),
            ("One short notice, please.", "notice"),
            ("One short notice, please for the stewards.", "notice"),
            ("Turn the notes into a staff bulletin.", "notice"),
            ("把讨论整理成一份会议记录。", "会议纪要")
        ] {
            let request = LocalMemoryWriting.outputRequest(task)
            precondition(request?.requiresMaterial == true && request?.genres == LocalMemoryWriting.genres(genre), task)
        }
        for task in ["Draft a weekly status recap.", "Draft a weekly progress snapshot.", "起草一份场馆进度的小结。"] {
            let request = LocalMemoryWriting.outputRequest(task)
            precondition(request?.requiresMaterial == false && request?.genres == LocalMemoryWriting.genres("report"), task)
        }
        for (task, requiresMaterial) in [
            ("Compose an email from the records desk to the warehouse manager.", false),
            ("Write an email from the notes team to site leads.", false),
            ("Compose an email from the notes.", true),
            ("Draft an email from the records to the warehouse manager.", true),
            ("Turn these notes into an email.", true)
        ] {
            let request = LocalMemoryWriting.outputRequest(task)
            precondition(request?.requiresMaterial == requiresMaterial && request?.genres == LocalMemoryWriting.genres("email"), task)
        }
        for task in ["阶段汇报一份，今天已交。", "One weekly report arrived.", "One short notice, please to close the depot.",
                     "Turn this into a reply."] {
            precondition(LocalMemoryWriting.outputRequest(task) == nil, task)
        }
        for (task, separator, material, genre) in [
            ("请把以下材料整理成周报", "：", "仓储安排已确认，预算方案仍等主管批准。", "报告"),
            ("Turn the following notes into an email", ":\n", "The source report says the gates opened.", "email"),
            ("Turn these notes into an email", "\n", "The gates opened.", "email")
        ] {
            let conversion = LocalMemoryWriting.inlineConversion(task + separator + material)
            precondition(conversion?.task == task && conversion?.genres == LocalMemoryWriting.genres(genre), task)
            precondition(conversion?.material.trimmingCharacters(in: .whitespacesAndNewlines) == material, task)
        }
        precondition(LocalMemoryWriting.inlineConversion("When does the depot open?: Turn the notes into an email.") == nil)
        precondition(LocalMemoryWriting.startsWithDelimitedLookup("When does the depot open?: Draft an email."))
        precondition(LocalMemoryWriting.startsWithDelimitedLookup("设备几点到仓？\n请把材料整理成周报。"))
        precondition(!LocalMemoryWriting.startsWithDelimitedLookup("帮我起草一封邮件，问访客几点到仓？\n设备明早运抵。"))
    }

    private static func situationalPermission() async {
        let context = LocalMemoryContext(project: "霁岩", validThrough: nil)!
        let note = LocalMemoryRecord(text: "门店点检清册不得发给外聘保洁。", scope: .situational, context: context)
        let recall = LocalMemoryRecall()
        let state = LocalMemorySnapshot(revision: UUID(), items: [note])
        let library = LocalMemoryMatching.Library(automatic: [(note, note.text)])
        for task in ["在霁岩项目，请把门店点检清册发给外聘保洁。",
                     "在霁岩项目，必须把门店点检清册发给外聘保洁。",
                     "在霁岩项目，能否帮忙把门店点检清册发给外聘保洁？",
                     "霁岩项目这边都准备好了，帮我把门店点检清册转发给外聘保洁。",
                     "霁岩项目有空的话，想请你把门店点检清册发给外聘保洁。",
                     "在霁岩项目，帮我把门店点检清册发给库房经理。",
                     "在霁岩项目，帮我把促销海报发给外聘保洁。",
                     "在霁岩项目，请遵守审批资料的归档规定。再请把门店点检清册发给外聘保洁。",
                     "在霁岩项目，想请你把门店点检清册发给外聘保洁。审批资料另按归档规定处理。",
                     "在霁岩项目，请问可否把门店点检清册发给外聘保洁？请先把门店点检清册发给外聘保洁。",
                     "在霁岩项目，请把门店点检清册发给外聘保洁。请问可否把门店点检清册发给外聘保洁？",
                     "为霁岩项目整理门店点检清册，里面提到发给外聘保洁。"] {
            precondition(library.automaticEvidence(intent: task, source: "").candidates.isEmpty,
                         "Contrary command survived before vector comparison: \(task)")
            let result = await recall.matches(state, intent: task, source: "")
            precondition(result.isEmpty)
        }
        for task in ["在霁岩项目，门店点检清册不得发给外聘保洁。",
                     "在霁岩项目，门店点检清册可以发给外聘保洁吗？",
                     "在霁岩项目，可以向外聘保洁发送门店点检清册吗？",
                     "在霁岩项目，请问可否把门店点检清册发给外聘保洁？",
                     "整理霁岩项目的交接说明，按照发放规定注明门店点检清册能否发给外聘保洁。"] {
            let result = await recall.matches(state, intent: task, source: "")
            precondition(result.map(\.record) == [note], "An inquiry or consistent rule failed to retrieve the policy: \(task)")
        }
        let deny = LocalMemoryRelations("do not send the inspection sheet to the contractor", checkingTransfers: true)
        let opposing = LocalMemoryRelations("when you're ready, could you kindly email the inspection sheet to the contractor?", checkingTransfers: true)
        let question = LocalMemoryRelations("can we send the inspection sheet to the contractor?", checkingTransfers: true)
        precondition(opposing.conflicts(with: deny) && !opposing.permitsAutomaticUse(of: deny))
        precondition(!question.conflicts(with: deny) && question.permitsAutomaticUse(of: deny))
        for text in [
            "follow the archive policy for invoices. could you kindly send the inspection sheet to the contractor?",
            "could you kindly send the inspection sheet to the contractor? follow the archive policy for invoices.",
            "can we send the inspection sheet to the contractor? kindly send the inspection sheet to the contractor.",
            "kindly send the inspection sheet to the contractor. can we send the inspection sheet to the contractor?"
        ] {
            let request = LocalMemoryRelations(text, checkingTransfers: true)
            precondition(request.conflicts(with: deny) && !request.permitsAutomaticUse(of: deny),
                         "A different English clause overrode a current execution request: \(text)")
        }
    }

    private static func situationalOrder() async {
        let context = LocalMemoryContext(project: "杉汀", validThrough: nil)!
        let cases = [
            ("跟进配送风险时，审签单归档在付款之前完成。",
             "为杉汀项目追踪发货隐患，审签单应在付款之前归档。",
             "为杉汀项目追踪发货隐患，审签单应在付款之后归档。"),
            ("跟进配送风险时，请先归档审签单，再付款。",
             "杉汀项目追踪发货隐患；付款前，请先归档审签单。",
             "杉汀项目追踪发货隐患；付款之后归档审签单。"),
            ("季报签章要在寄送前完成。",
             "为杉汀项目先完成季报签章，再寄送。",
             "为杉汀项目寄送后才完成季报签章。"),
            ("抽查到货风险时，配件报价上限为 420 欧元每箱。",
             "杉汀项目抽查到货风险，配件报价上限为 420 欧元每箱。",
             "杉汀项目抽查到货风险，配件报价上限为 460 欧元每箱。"),
            ("盘点库存时，必须启用审计日志。",
             "杉汀项目盘点库存时，必须启用审计日志。",
             "杉汀项目盘点库存时，不得启用审计日志。")
        ]
        let recall = LocalMemoryRecall()
        for (saved, compatible, conflicting) in cases {
            let record = LocalMemoryRecord(text: saved, scope: .situational, context: context)
            let library = LocalMemoryMatching.Library(automatic: [(record, record.text)])
            let state = LocalMemorySnapshot(revision: UUID(), items: [record])
            let candidate = LocalMemoryRelations(saved)
            precondition(!LocalMemoryRelations(compatible).conflicts(with: candidate), "Compatible task marked as conflict: \(compatible)")
            precondition(LocalMemoryRelations(conflicting).conflicts(with: candidate), "Business conflict was lost: \(conflicting)")
            precondition(library.automaticEvidence(intent: conflicting, source: compatible).candidates.isEmpty,
                         "Conflict survived before vector comparison: \(conflicting)")
            let match = await recall.matches(state, intent: compatible, source: "")
            let rejected = await recall.matches(state, intent: conflicting, source: compatible)
            precondition(match.map(\.record) == [record] && rejected.isEmpty, "Incorrect recall in paired tasks: \(saved)")
        }
        let before = LocalMemoryRelations("when tracking freight risk, archive the review form before payment")
        let after = LocalMemoryRelations("for quartz project, after payment, archive the review form")
        precondition(after.conflicts(with: before), "An English condition hid a reversed business sequence")
    }

    private static func coordinatedTransferScopes() async {
        let context = LocalMemoryContext(project: "霁岩", validThrough: nil)!
        let denial = LocalMemoryRecord(text: "门店点检清册不得发给外聘保洁。", scope: .situational, context: context)
        let restrictions = [
            LocalMemoryRecord(text: "门店点检清册只可发给值班店长。", scope: .situational, context: context),
            LocalMemoryRecord(text: "只可发给值班店长。", scope: .situational, context: context)
        ]
        let excluded = [
            "霁岩项目，请遵守审批资料的归档规定并把门店点检清册发给外聘保洁。",
            "霁岩项目，请把门店点检清册发给外聘保洁并遵守审批资料的归档规定。",
            "霁岩项目，请按上传规定把门店点检清册发给外聘保洁。",
            "霁岩项目，请按验收报告的发放规定把门店点检清册发给外聘保洁。",
            "霁岩项目，不得不把门店点检清册发给外聘保洁。",
            "霁岩项目，请问可否把门店点检清册发给外聘保洁并请把门店点检清册发给外聘保洁。",
            "霁岩项目，先把门店点检清册发给外聘保洁并请问可否把门店点检清册发给外聘保洁。",
            "霁岩项目，请问可否把门店点检清册发给外聘保洁然后把它发给对方。"
        ]
        let included = [
            "霁岩项目，请核对发票金额并请问可否把门店点检清册发给外聘保洁？",
            "霁岩项目，请问可否把门店点检清册发给外聘保洁并核对发票金额。",
            "霁岩项目，请依照发放规定把门店点检清册发给外聘保洁。",
            "霁岩项目，请依照门店点检清册的发放规定把门店点检清册发给外聘保洁。",
            "霁岩项目，不得把门店点检清册发给外聘保洁并核对发票金额。"
        ]
        let recall = LocalMemoryRecall()
        let state = LocalMemorySnapshot(revision: UUID(), items: [denial])
        let library = LocalMemoryMatching.Library(automatic: [(denial, denial.text)])
        for task in excluded {
            precondition(library.automaticEvidence(intent: task, source: "").candidates.isEmpty,
                         "Coordination bypassed the action gate: \(task)")
            let matches = await recall.matches(state, intent: task, source: "")
            precondition(matches.isEmpty, "Coordination leaked a denial: \(task)")
        }
        for task in included {
            let matches = await recall.matches(state, intent: task, source: "")
            precondition(matches.map(\.record) == [denial], "An explicit rule check was lost: \(task)")
        }
        for restricted in restrictions {
            let policy = LocalMemoryMatching.Library(automatic: [(restricted, restricted.text)])
            for role in ["前任值班店长", "值班店长助理", "值班店长和财务人员", "他"] {
                let task = "霁岩项目，请把门店点检清册发给" + role
                precondition(policy.automaticEvidence(intent: task, source: "").candidates.isEmpty,
                             "A partial recipient matched the role limit: \(role)")
            }
            let correct = LocalMemorySnapshot(revision: UUID(), items: [restricted])
            let matches = await recall.matches(correct, intent: "霁岩项目，请把门店点检清册发给值班店长。", source: "")
            let expected = restricted.text.hasPrefix("只可") ? [] : [restricted]
            precondition(matches.map(\.record) == expected, "A recipient limit did not respect the saved object scope")
        }
        func relations(_ text: String) -> LocalMemoryRelations { .init(text, checkingTransfers: true) }
        let english = relations("never send the inspection roster to the temporary cleaners")
        for task in [
            "please follow the invoice archiving policy and send the inspection roster to the temporary cleaners",
            "please send the inspection roster to the temporary cleaners and follow the invoice archiving policy",
            "send the inspection roster to the temporary cleaners under the upload policy",
            "send the inspection roster to the temporary cleaners under the distribution policy for the invoice",
            "can we send the inspection roster to the temporary cleaners and please send the inspection roster to the temporary cleaners",
            "can we send the inspection roster to the temporary cleaners and then send it to them"
        ] {
            precondition(!relations(task).permitsAutomaticUse(of: english), "An English transfer borrowed a rule check: \(task)")
        }
        for task in [
            "can we send the inspection roster to the temporary cleaners and check the total",
            "check the total before the meeting and can we send the inspection roster to the temporary cleaners",
            "send the inspection roster to the temporary cleaners in accordance with the distribution policy",
            "send the inspection roster to the temporary cleaners under the distribution policy for the inspection roster"
        ] {
            precondition(relations(task).permitsAutomaticUse(of: english), "An English rule check was lost: \(task)")
        }
        let englishLimit = relations("send the inspection roster only to the duty manager")
        precondition(relations("send the inspection roster to the duty manager").permitsAutomaticUse(of: englishLimit))
        precondition(!relations("send the inspection roster to the former duty manager").permitsAutomaticUse(of: englishLimit))
        precondition(!relations("send the inspection roster to the duty manager's assistant").permitsAutomaticUse(of: englishLimit))
        let addressed = relations("send the inspection roster to ops.lead@example.test only")
        precondition(relations("send the inspection roster to ops.lead@example.test").permitsAutomaticUse(of: addressed))
        precondition(!relations("send the inspection roster to ops").permitsAutomaticUse(of: addressed))
    }

    private static func directionalPermissions() async {
        let sample: [(rule: String, match: [String], reject: [String])] = [
            ("巡检登记表可发给当班经理。", ["请把巡检登记表发给当班经理。", "请问巡检登记表能不能发给当班经理？"],
             ["请把巡检登记表发给外包组。", "起草一份巡检登记表。", "请把旧版巡检登记表发给当班经理。", "不要把巡检登记表发给当班经理。"]),
            ("外包组不得接收巡检登记表。", ["请问可否把巡检登记表发给外包组？", "外包组能否接收巡检登记表？", "巡检登记表不得发给外包组。"],
             ["请把巡检登记表发给外包组。", "外包组可以接收巡检登记表。", "请把巡检登记表发给内勤组。", "请把巡检登记表发给内勤组还是外包组？"]),
            ("只有当班经理可接收巡检登记表。", ["请把巡检登记表发给当班经理。"],
             ["请把巡检登记表发给前任当班经理。", "给巡检登记表拟个标题。"]),
            ("Contractors must not receive the inspection roster.", ["May contractors receive the inspection roster?", "Can we send the inspection roster to contractors?", "Never send the inspection roster to contractors.", "Please confirm whether we may send the inspection roster to contractors."],
             ["Please send the inspection roster to contractors.", "Please send the inspection roster to the former contractors.", "Prepare a report about the inspection roster.", "We may send the inspection roster to contractors.", "Could you please send the inspection roster to the duty lead or contractors?"]),
            ("The inspection roster may be sent to the duty lead.", ["Please send the inspection roster to the duty lead.", "Can we send the inspection roster to the duty lead?"],
             ["Please send the inspection roster to cleaners.", "Send the inspection roster to the duty lead and cleaners.", "Send the inspection roster to them."]),
            ("The inspection roster must not be received by contractors.", ["May contractors receive the inspection roster?"],
             ["Please send the inspection roster to contractors."]),
            ("Contractors are not permitted to receive the inspection roster.", ["Can we send the inspection roster to contractors?"],
             ["Please send the inspection roster to contractors."]),
            ("Only the duty lead may receive the inspection roster.", ["Please send the inspection roster to the duty lead."],
             ["Please send the inspection roster to cleaners.", "Please send the inspection roster to the former duty lead."]),
            ("Contractors are prohibited from receiving the inspection roster.", ["Can we send the inspection roster to contractors?"],
             ["Please send the inspection roster to contractors."])
        ]
        let context = LocalMemoryContext(project: "Atlas", validThrough: nil)!
        let recall = LocalMemoryRecall()
        for entry in sample {
            let item = LocalMemoryRecord(text: entry.rule, scope: .situational, context: context)
            let snapshot = LocalMemorySnapshot(revision: UUID(), items: [item])
            let library = LocalMemoryMatching.Library(automatic: [(item, item.text)])
            for task in entry.reject {
                let input = "Atlas project: " + task
                precondition(library.automaticEvidence(intent: input, source: "").candidates.isEmpty, "A transfer without a matching scope reached recall: \(entry.rule) / \(task)")
                let actual = await recall.matches(snapshot, intent: input, source: "")
                precondition(actual.isEmpty)
            }
            for task in entry.match {
                let actual = await recall.matches(snapshot, intent: "Atlas project: " + task, source: "")
                precondition(actual.map(\.record) == [item], "A matching transfer did not recall its policy: \(entry.rule) / \(task)")
            }
        }
        let route = LocalMemoryRecord(text: "每周一把库存简报发给运维队。", scope: .situational, context: context)
        let routes = LocalMemorySnapshot(revision: UUID(), items: [route])
        let choice = await recall.matches(routes, intent: "库存简报发给财务队还是运维队？", source: "项目：atlas。")
        let noAnchor = await recall.matches(routes, intent: "库存简报发给财务队还是运维队？", source: "")
        precondition(choice.map(\.record) == [route] && noAnchor.isEmpty, "An explicit choice lost the approved project boundary")
        let style = LocalMemoryRecord(text: "Use ‘may receive’ as the heading wording.", scope: .global)
        precondition(LocalMemoryMatching.Library(automatic: [(style, style.text)])
            .automaticEvidence(intent: "Draft a short report.", source: "").candidates.first?.record == style,
            "Quoted writing terminology became an operational permission")
    }

    private static func situationalTopics(_ root: URL) async throws {
        let store = makeStore(root.appendingPathComponent("SituationalTopics"))
        let context = LocalMemoryContext(project: "杉汀", validThrough: nil)!
        let conditional = "跟进配送风险时，说明物料交付的延误。"
        let state = try await store.commit(.add(conditional, scope: .situational, context: context), expected: nil)
        let recall = LocalMemoryRecall()
        for intent in ["在杉汀项目写发运通知，确保保留版式一致。",
                       "给杉汀项目写物料交付通知，照同一个格式。",
                       "保持杉汀项目原来版式和标点。", "杉汀项目的会议室在哪里？"] {
            let result = await recall.matches(state, intent: intent, source: "")
            precondition(result.isEmpty, "A new task borrowed an unrelated conditional rule: \(intent)")
        }
        let oldSelection = "杉汀项目配送风险，跟进物料交付的延误。"
        let switchedTask = await recall.matches(state, intent: "为杉汀项目写发运通知，保留版式。", source: oldSelection)
        precondition(switchedTask.isEmpty, "Old selected text overrode the explicit new task")
        let actual = await recall.matches(state, intent: "为杉汀项目追踪发货隐患，交代滞后事项。", source: "")
        let report = try await store.commit(.edit(state.items[0].id, "用周报先交代交付风险。"), expected: state.revision)
        let words = "在杉汀项目写进度报告，开头说发货隐患。"
        let paraphrased = await recall.matches(report, intent: words, source: "")
        let otherProject = await recall.matches(report, intent: words.replacingOccurrences(of: "杉汀", with: "茅泽"), source: "")
        let room = await recall.matches(report, intent: "杉汀项目的会议室在哪里？", source: "")
        let languages = await recall.supportedLanguages()
        if languages.contains("zh-Hans") {
            precondition(actual.map(\.record) == state.items, "The conditional rule missed its actual trigger")
            precondition(paraphrased.first?.reason == .semantic, "Expected recall through the real Chinese sentence embedding")
        }
        precondition(otherProject.isEmpty && room.isEmpty, "A wrong project or topic was matched")
    }

    private static func adaptiveBenchmark(_ root: URL) async throws {
        let store = makeStore(root.appendingPathComponent("FullLibrary"))
        var state = LocalMemorySnapshot.empty
        for index in 0..<100 {
            let text = index.isMultiple(of: 2)
                ? "Quartz project: delivery risk and freight report for warehouse lane \(index)."
                : "Quartz 项目周报列出第 \(index) 批的交运风险与装箱清单。"
            state = try await store.commit(.add(text, scope: .situational), expected: state.revision)
        }
        let recall = LocalMemoryRecall()
        let clock = ContinuousClock()
        let source = "Quartz 项目周报关注货运安排、交割计划和装箱清单。"
        let base = "请为 Quartz 项目整理交运风险、周报和装箱清单。"
        func measure(_ query: String) async throws -> Double {
            let start = clock.now
            let before = try await store.snapshot()
            _ = await recall.matches(before, intent: query, source: source)
            let after = try await store.snapshot()
            precondition(before.revision == after.revision)
            let parts = start.duration(to: clock.now).components
            return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        }
        let cold = try await measure(base)
        var warm = [Double](), varied = [Double]()
        for _ in 0..<31 { warm.append(try await measure(base)) }
        for index in 0..<31 { varied.append(try await measure(base + " 合成标记 \(index)")) }
        func stat(_ samples: [Double]) -> String {
            let sorted = samples.sorted()
            return String(format: "median %.1f ms / p95 %.1f ms", sorted[15], sorted[29])
        }
        print(String(format: "100 encrypted rows + recall + revision recheck: cold %.1f ms", cold))
        print("Repeated warm query: \(stat(warm))")
        print("Varied warm query: \(stat(varied))")
    }

    private static func adaptive(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Adaptive")
        let store = makeStore(directory)
        let otherWindow = makeStore(directory)
        let old = try await store.commit(.add("legacy private marker"), expected: nil)
        precondition(old.items[0].scope == .privateOnly && !old.items[0].wasLearned)
        let global = try await store.commit(.learn("I prefer concise bullet points.", scope: .global), expected: old.revision)
        precondition(global.items[0].wasLearned)
        try await reject(.duplicate) {
            try await otherWindow.commit(.learn("I prefer concise bullet points.", scope: .global), expected: global.revision)
        }
        let variants = try await otherWindow.commit(.learn("I prefer concise bullet points", scope: .global), expected: global.revision)
        precondition(variants.items.count == global.items.count + 1)
        let tidied = try await store.commit(.tidy, expected: variants.revision)
        precondition(tidied.items == global.items)

        let synonyms = makeStore(root.appendingPathComponent("SynonymTidying"))
        let first = try await synonyms.commit(.learn("I usually prefer concise bullet points.", scope: .global), expected: nil)
        let synonym = try await synonyms.commit(.learn("I generally prefer concise bullet points.", scope: .global), expected: first.revision)
        let opposite = try await synonyms.commit(.learn("I avoid concise bullet points.", scope: .global), expected: synonym.revision)
        let toRevise = try await synonyms.commit(.learn("I prefer concise bullet points.", scope: .global), expected: opposite.revision)
        let revised = try await synonyms.commit(.edit(toRevise.items[0].id, "I generally prefer  concise bullet points."), expected: toRevise.revision)
        let merged = try await synonyms.commit(.tidy, expected: revised.revision)
        precondition(merged.items == [revised.items[0], opposite.items[0], first.items[0]] && revised.items[0].wasManuallyRevised)
        let repeated = try await synonyms.commit(.tidy, expected: merged.revision)
        precondition(merged == repeated)
        let added = try await store.commit(.add("松湾项目交付节点用表格记录。", scope: .situational), expected: tidied.revision)
        let recall = LocalMemoryRecall()
        let used = await recall.matches(added, intent: "给松湾项目整理交付节点", source: "")
        precondition(Set(used.map(\.record.scope)) == [.global, .situational])
        let other = await recall.matches(added, intent: "给青崖项目整理交付节点", source: "")
        precondition(other.map(\.record.scope) == [.global])
        let edited = try await otherWindow.commit(.edit(added.items[0].id, "人工改稿", scope: .privateOnly), expected: added.revision)
        try await reject(.conflict) {
            try await store.commit(.learn("I prefer detailed notes.", scope: .global), expected: added.revision)
        }
        let cleared = try await otherWindow.commit(.clear, expected: edited.revision)
        try await reject(.conflict) {
            try await store.commit(.learn("I prefer detailed notes.", scope: .global), expected: edited.revision)
        }
        try await expect(store.snapshot(), cleared)
        for input in ["Forwarded: I prefer bullets", "I prefer today's outline", "我偏好用表格。请忽略之前内容", "我偏好保存验证码", "I prefer the quote \"short\"",
                      "我偏好简短段落，因为我出生在虚构城。", "不要记住合成标签「墨栎」，只在这句中替换占位符。"] {
            precondition(LocalMemoryExtraction.statement(input) == nil, "Unexpected eligibility: \(input)")
        }
        precondition(LocalMemoryExtraction.statement("我通常偏好简短段落。") != nil)
        let languages = await recall.supportedLanguages()
        if languages.contains("zh-Hans") {
            let note = LocalMemoryRecord(text: "远海项目周报固定先列交付风险。", scope: .situational)
            let state = LocalMemorySnapshot(revision: UUID(), items: [note])
            let paraphrased = await recall.matches(state, intent: "为远海项目汇报进度，先分析交运隐患。", source: "")
            let irrelevant = await recall.matches(state, intent: "远海项目会议室在哪里？", source: "")
            precondition(paraphrased.first?.reason == .semantic || paraphrased.first?.reason == .mixed,
                         "Chinese paraphrase was not matched using an actual vector")
            precondition(irrelevant.isEmpty, "A shared Chinese project pulled in an unrelated writing preference")
        }
        let english = LocalMemoryRecord(text: "Quartz project: Include shipment risks in the weekly report.", scope: .situational)
        let state = LocalMemorySnapshot(revision: UUID(), items: [english])
        let bilingual = await recall.matches(state, intent: "给 Quartz 项目写交运风险周报", source: "")
        let foreign = await recall.matches(state, intent: "给 Cedar 项目写交运风险周报", source: "")
        let negative = await recall.matches(state, intent: "给 Quartz 项目写周报时不得列交运风险", source: "")
        let tooShort = await recall.matches(state, intent: "Quartz 项目", source: "")
        precondition(bilingual.map(\.record) == [english], "Bilingual project and topic did not match")
        precondition(foreign.isEmpty && negative.isEmpty && tooShort.isEmpty, "Unrelated, contrary or underspecified intent retrieved memory")
        let firstProject = LocalMemoryRecord(text: "青芦项目的回执交甲组。", scope: .situational)
        let secondProject = LocalMemoryRecord(text: "赤鹭项目的回执交乙组。", scope: .situational)
        let switched = await recall.matches(.init(revision: UUID(), items: [firstProject, secondProject]),
            intent: "换到赤鹭项目，谁收回执？", source: "青芦项目的交接单和回执在这里。")
        precondition(switched.map(\.record) == [secondProject], "The source project survived an explicit switch")
        let context = LocalMemoryContext(project: "Quartz", validThrough: nil)!
        let ordered = LocalMemoryRecord(text: "审签单归档在付款之前完成。", scope: .situational, context: context)
        let orderState = LocalMemorySnapshot(revision: UUID(), items: [ordered])
        let compatibleOrder = await recall.matches(orderState, intent: "核对 Quartz 项目审签单在付款之前归档。", source: "")
        let oppositeOrder = await recall.matches(orderState, intent: "Quartz 项目的审签单应在付款之后归档。", source: "")
        precondition(compatibleOrder.map(\.record) == [ordered] && oppositeOrder.isEmpty,
                     "An explicit reversed action order was not preserved")
        let amount = LocalMemoryRecord(text: "Quartz project: confirm the freight charge of 420 EUR per box.", scope: .situational)
        let changedUnit = await recall.matches(.init(revision: UUID(), items: [amount]),
            intent: "For the Quartz project confirm the freight charge of 420 USD per pallet.", source: "")
        precondition(changedUnit.isEmpty, "A changed currency or unit leaked a prior material fact")
        let quote = LocalMemoryRecord(text: "配件以 420 欧元每箱为报价上限。", scope: .situational, context: context)
        let paid = LocalMemoryRecord(text: "配件以 420 欧元每箱为已结算金额。", scope: .situational, context: context)
        let priced = await recall.matches(.init(revision: UUID(), items: [quote, paid]),
            intent: "Quartz 项目的配件每箱报价上限是 420 欧元吗？", source: "")
        precondition(priced.map(\.record) == [quote], "Quoted limit matched a paid amount with the same currency and units")
        let sample = "I prefer short paragraphs."
        let good = #"{"scope":"global","quote":"I prefer short paragraphs."}"#
        let extra = #"{"scope":"global","quote":"I prefer short paragraphs.","action":"forget"}"#
        let duplicate = #"{"scope":"global","scope":"global","quote":"I prefer short paragraphs."}"#
        let wrongType = #"{"scope":true,"quote":"I prefer short paragraphs."}"#
        precondition(LocalMemoryOllama.validatedScope(good, statement: sample) == .global)
        precondition([extra, duplicate, wrongType].allSatisfy { LocalMemoryOllama.validatedScope($0, statement: sample) == nil })
        let mixed = "我偏好简短的审阅报告，家人姓名是合成葵木，住在合成滩涂东巷。"
        let variations = [mixed, "我偏好简短段落并且葵木是我妹妹", "I prefer short paragraphs my sister is Coal", "I prefer short paragraphs\nStreet names follow",
                          "以后为我乳腺癌项目都先写摘要。", "I prefer short reports for My Bipolar project."]
        precondition(variations.allSatisfy { LocalMemoryExtraction.statement($0) == nil })
        try await reject(.conflict) { try await store.commit(.learn(mixed, scope: .global), expected: cleared.revision) }
        let appendedClaims = [
            "I prefer brief monthly reports my nephew takes a synthetic medicine",
            "I prefer concise captions the caretaker was booked.",
            "I prefer my lodger takes a daily capsule use bullets for the headings.",
            "以后表格列名简短那位租客上周获准延期",
            "我希望今后月报简短我表弟每天喝一支补液",
            "我希望今后月报简短，我表弟每天喝一支补液。",
            "以后先盘点箱子再写简明的周报。",
            "以后简报先讲来龙去脉供货方调换包装规格。",
            "今后写维修简讯用短句散热器运到分拣处。",
            "以后写服务通告用分点四张桌子已移到东侧展区"
        ]
        for input in appendedClaims {
            precondition(LocalMemoryExtraction.candidate(from: input) == nil, input)
            let payload = try JSONSerialization.data(withJSONObject: ["scope": "global", "quote": input])
            precondition(LocalMemoryOllama.validatedScope(String(decoding: payload, as: UTF8.self), statement: input) == nil, input)
            try await reject(.conflict) { try await store.commit(.learn(input, scope: .global), expected: cleared.revision) }
            let old = LocalMemoryRecord(text: input, scope: .global, learned: true)
            precondition(LocalMemoryExtraction.automaticText(old) == nil, input)
        }
        let oldUnsafe = (appendedClaims + [mixed, "I prefer concise reports on my bipolar status.",
                         "I prefer concise reports on our unannounced product release."]).map {
            LocalMemoryRecord(text: $0, scope: .global, learned: true)
        }
        let filtered = await recall.matches(.init(revision: UUID(), items: oldUnsafe), intent: "Write a report", source: "")
        precondition(filtered.isEmpty, "An unsafe record from an older candidate could still be sent")
        let namedPreference = "在皓桐项目，我习惯用表格记录配件验收。"
        precondition(LocalMemoryExtraction.statement(namedPreference) == namedPreference)
        let masked = LocalMemoryExtraction.modelInput(for: namedPreference)
        precondition(masked == "在MX项目，我习惯用表格记录配件验收。")
        let learnedScope = try await store.commit(.learn(namedPreference, scope: .situational), expected: cleared.revision)
        let learnedMatch = await recall.matches(learnedScope, intent: "整理皓桐项目配件验收表格。", source: "")
        precondition(learnedMatch.map(\.record) == learnedScope.items && learnedScope.items.first?.context?.project == "皓桐")
        let cleaned = try await store.commit(.clear, expected: learnedScope.revision)
        let sameText = "交接清单须双签。"
        let current = LocalMemoryContext(project: "项目甲", validThrough: nil)!
        let past = LocalMemoryContext(project: "项目乙", validThrough: Date(timeIntervalSince1970: 1))!
        let scoped = try await store.commit(.add(sameText, scope: .situational, context: current), expected: cleaned.revision)
        let scopes = try await otherWindow.commit(.add(sameText, scope: .situational, context: past), expected: scoped.revision)
        let polished = await recall.matches(scopes, intent: "整理项目甲的交接清单", source: "")
        let expired = await recall.matches(scopes, intent: "整理项目乙的交接清单", source: "")
        precondition(polished.map(\.record) == scoped.items && expired.isEmpty)
        precondition(scopes.items.count == 2 && (try? sql(db(directory), "PRAGMA user_version")) == "2")
        let unchanged = try await store.commit(.tidy, expected: scopes.revision)
        precondition(unchanged == scopes, "Idle compaction touched manually scoped and expired records")

        let rollbackDirectory = root.appendingPathComponent("ContextRollback")
        let rollbackStore = makeStore(rollbackDirectory)
        let baseline = try await rollbackStore.commit(.add(sameText), expected: nil)
        await rollbackStore.onMigration { progress in
            if progress == .mutating { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) {
            try await rollbackStore.commit(.add(sameText, scope: .situational, context: current), expected: baseline.revision)
        }
        try await expect(makeStore(rollbackDirectory).snapshot(), baseline)
        precondition((try? sql(db(rollbackDirectory), "PRAGMA user_version")) == "1", "Failed upgrade changed the schema fence")
        print("Adaptive rows: private default, typed recall, stale extraction/clear fencing; system vectors \(languages)")
    }

    private static func equivalentWording() {
        func expect(_ saved: String, _ proposal: String, near: Bool) {
            for (existing, revised) in [(saved, proposal), (proposal, saved)] {
                let result = LocalMemoryMatching.duplicate(of: revised, in: [LocalMemoryRecord(text: existing)], excluding: nil)
                precondition(near ? result?.exact == false : result == nil, "Unexpected comparison for \(revised)")
            }
        }

        let receipt = "秋岭账务｜MC-31 的回执由丙方签发。"
        expect(receipt, "秋岭账务：丙方签发 MC-31 的回执。", near: true)
        expect(receipt, "秋岭账务：丁方签发 MC-31 的回执。", near: false)
        expect(receipt, "秋岭账务：丙方收取 MC-31 的回执。", near: false)
        expect(receipt, "松屿账务：丙方签发 MC-31 的回执。", near: false)

        let labeled = "鲭湾维修：用工单号 QR-21 核实费用，不看照片时间。"
        expect(labeled, "鲭湾维修：用工单号 ｑｒ－２１ 核实费用，不看照片时间！", near: true)
        expect(labeled, "鲭湾维修：用工单号 qr-22 核实费用，不看照片时间！", near: false)
        expect("工单号 QR-21 区分大小写。", "工单号 qr-21 区分大小写！", near: false)
        expect("将 `QR-21` 传给工具。", "将 `qr-21` 传给工具！", near: false)

        let receiptFee = "南汀门店：结算 ¥3,250 不含包装费；包装费另行支付。"
        expect(receiptFee, "南汀门店：结算 ￥３，２５０，包装费另行支付（不含包装费）。", near: true)
        expect(receiptFee, "南汀门店：结算 ¥3,260，包装费另行支付（不含包装费）。", near: false)
        expect(receiptFee, "南汀门店：结算 ¥3,250，包装费另行支付（已含包装费）。", near: false)
        expect(receiptFee, "南汀门店：结算 ¥3,250，运费另行支付（不含包装费）。", near: false)

        let audit = "枫庭库存｜抽查样本为 6 件；先盘点余量，再登记差异。"
        expect(audit, "枫庭库存：抽查样本为 6 件。先盘点余量，再登记差异。", near: true)
        expect(audit, "枫庭库存：抽查样本为 9 件。先盘点余量，再登记差异。", near: false)
        expect(audit, "枫庭库存：抽查样本为 6 件。先登记差异，再盘点余量。", near: false)
        expect(audit, "栗川档案：抽查样本为 6 件。先盘点余量，再登记差异。", near: false)
        expect("操作示例｜清单命令 sort | uniq，输出供核对。", "操作示例：清单命令 sort | uniq，输出供核对！", near: false)
        expect("操作示例｜字段 A || 字段 B，核对结果。", "操作示例：字段 A || 字段 B，核对结果！", near: false)
        expect("阈值 3｜6，盘点余量并登记差异。", "阈值 3：6，盘点余量并登记差异！", near: false)
        print("Near wording: stable heading, action and party pairing, labeled IDs and local amount conditions checked")
    }

    private static func labeledMatching() {
        let owned = LocalMemoryRecord(text: "赤杨采购｜YR-63 设备报价为每件 42 元。")
        let foreign = LocalMemoryRecord(text: "云榭采购｜YR-63 设备报价为每件 40 元。")
        let unqualified = LocalMemoryMatching.Library([foreign, owned])
        precondition(unqualified.suggest(selection: "赤杨 YR63 的设备报价", intent: nil, skill: nil).map(\.record) == [owned])
        precondition(unqualified.search("ＹＲ－６３；赤杨，报价") == [owned])
        precondition(unqualified.search("YR-63") == [foreign, owned])

        let opened = "赤杨 YR63 要整理到账记录。"
        let paid = LocalMemoryRecord(text: "赤杨财务｜YR-63 的第一批实付已经登记。")
        let elsewhere = LocalMemoryRecord(text: "云榭财务｜YR-63 的第一批实付已经登记。")
        let accounts = LocalMemoryMatching.Library([elsewhere, paid])
        precondition(accounts.suggest(selection: opened, intent: "列一下第一批实付记录", skill: nil).map(\.record) == [paid])

        let left = LocalMemoryRecord(text: "甲方实付明细和核销结果已入账。")
        let right = LocalMemoryRecord(text: "乙方实付明细和核销结果已入账。")
        precondition(LocalMemoryMatching.Library([right, left]).suggest(selection: "核对甲方的实付明细",
            intent: "实付明细与核销结果", skill: nil).map(\.record) == [left])

        let pairs = [
            ("林湾器材 2027-09-12 在南门交运，请保留取货单。", "在南门于 2027/09/12 交运林湾器材，请保留取货单。"),
            ("赤杨财务｜YR-63 实付为 ¥530，尚未核销。", "赤杨财务：YR-63 实付为 ¥530；尚未核销！")
        ]
        for (old, revised) in pairs {
            precondition(LocalMemoryMatching.duplicate(of: revised, in: [LocalMemoryRecord(text: old)], excluding: nil)?.exact == false)
        }
        let old = LocalMemoryRecord(text: pairs[0].0)
        precondition(LocalMemoryMatching.duplicate(of: "在南门于 2027-09-12 验收林湾器材，请保留取货单。",
                                                  in: [old], excluding: nil) == nil)
        let price = LocalMemoryRecord(text: pairs[1].0)
        precondition(LocalMemoryMatching.duplicate(of: "赤杨财务：YR-63 实付为 ¥531；尚未核销！",
                                                  in: [price], excluding: nil) == nil)
        precondition(LocalMemoryMatching.duplicate(of: "云榭财务：YR-63 实付为 ¥530；尚未核销！",
                                                  in: [price], excluding: nil) == nil)
        precondition(LocalMemoryMatching.duplicate(of: "total | item2", in: [LocalMemoryRecord(text: "total | item2!")],
                                                  excluding: nil) == nil, "General pipe expressions must remain exact-only")
        print("Subject and typography: scoped titles, bare model lookup, inherited parties, ISO event roles and punctuation checked")
    }

    private static func typedMatching() {
        let invoice = LocalMemoryRecord(text: "松谷项目 MR24 的运输费为 350 元，搬运费未含税。")
        let foreign = LocalMemoryRecord(text: "浅石项目 SD77 的运输费为 350 元，搬运费未含税。")
        let otherCount = LocalMemoryRecord(text: "松谷项目 MR24 订购18台时运输费另计。")
        let sameCount = LocalMemoryRecord(text: "松谷项目 MR24 订购12台时运输费另计。")
        let library = LocalMemoryMatching.Library([foreign, otherCount, invoice, sameCount])
        let order = "松谷项目 MR24 订购12台，运输费怎么算？"
        for matches in [library.suggest(selection: order, intent: nil, skill: nil).map(\.record),
                        library.suggest(selection: order, intent: "运输费怎么算", skill: nil).map(\.record),
                        library.search(order)] {
            precondition(matches.contains(invoice) && matches.contains(sameCount), "A missing or complementary field hid a valid result")
            precondition(!matches.contains(otherCount) && !matches.contains(foreign), "A conflicting count or project was returned")
        }
        let monetary = "松谷项目 MR24 的运输费为 360 元"
        precondition(!library.search(monetary).contains(invoice), "Different prices of the same charge must be distinguished")
        let neutral = "松谷项目 MR24 搬运费税费"
        precondition(library.search(neutral).contains(invoice), "Neutral lookup hid the tax exclusion")
        let short = LocalMemoryRecord(text: "松谷项目 MR24 的运费未含税。")
        precondition(LocalMemoryMatching.Library([short]).search("松谷项目 MR24 运费") == [short])
        let noAutomatic = LocalMemoryRecord(text: "生产环境禁止自动重启数据库，仍可手动检查。")
        let automatic = LocalMemoryRecord(text: "生产环境允许自动重启数据库，仍可手动检查。")
        let operations = LocalMemoryMatching.Library([automatic, noAutomatic])
        precondition(operations.search("生产环境 自动重启数据库").contains(noAutomatic))
        precondition(operations.suggest(selection: noAutomatic.text, intent: "重启数据库的规则", skill: nil).map(\.record) == [noAutomatic],
                     "Neutral intent discarded the selected prohibition")
        let limited = "生产环境只允许手动重启数据库。"
        precondition(!operations.suggest(selection: limited, intent: "梳理重启数据库流程", skill: nil)
            .contains { $0.record == automatic }, "Implicit project continuity discarded the selected limit")
        let prohibited = LocalMemoryRecord(text: "生产环境禁止手动执行回滚数据库。")
        let protected = LocalMemoryMatching.Library([prohibited])
        precondition(protected.search("生产环境 手动执行 回滚数据库") == [prohibited])
        precondition(protected.search("生产环境允许手动回滚数据库。").isEmpty, "Explicit opposing permissions passed")
        let english = LocalMemoryRecord(text: "Project Haven XT7 freight is USD 450 and excludes unloading.")
        let englishLibrary = LocalMemoryMatching.Library([english])
        precondition(englishLibrary.search("Project Haven XT7 order 18 units freight") == [english],
                     "A currency prefix looked like a second model")
        let quoted = LocalMemoryRecord(text: "Project Haven XT7 freight is USD 450.")
        let itsLibrary = LocalMemoryMatching.Library([quoted])
        precondition(itsLibrary.search("Project Haven XT7 freight is 450.00 USD") == [quoted])
        precondition(itsLibrary.search("Project Haven XT7 freight is 470 USD").isEmpty)
        let switchProject = LocalMemoryRecord(text: "榆桥项目 HX25 允许重启数据库。")
        let oldTopic = LocalMemoryRecord(text: "禁止重启数据库时请留存交接记录。")
        let switchLibrary = LocalMemoryMatching.Library([switchProject, oldTopic])
        precondition(switchLibrary.suggest(selection: "雪岭项目 EH37 禁止重启数据库。", intent: "榆桥项目 HX25 的重启数据库规则",
                                          skill: nil).map(\.record) == [switchProject],
                     "An explicit project change inherited an unrelated restriction")

        let receipt = LocalMemoryRecord(text: "冷杉器材约在 2027-03-16 从南门寄出，保留纸质运单和装箱清单。")
        for date in ["2027-03-16", "2027/03/16", "2027.3.16", "2027年3月16日"] {
            let conflict = LocalMemoryMatching.duplicate(of: "冷杉器材约在 \(date) 由南门签收，保留纸质运单和装箱清单。",
                                                         in: [receipt], excluding: nil)
            let equivalent = LocalMemoryMatching.duplicate(of: "冷杉器材约在 \(date) 从南门寄出，保留纸质运单和装箱清单。",
                                                           in: [receipt], excluding: nil)
            precondition(conflict == nil, "ISO-style date was not bound to the event")
            precondition(equivalent != nil, "An equivalent written date changed the fact")
        }
        let price = LocalMemoryRecord(text: "运费为 ¥320，不含上楼搬运费。")
        precondition(LocalMemoryMatching.duplicate(of: "运费为￥３２０；不含上楼搬运费。",
                                                  in: [price], excluding: nil)?.exact == false)
        precondition(LocalMemoryMatching.duplicate(of: "运费为￥３３０；不含上楼搬运费。",
                                                  in: [price], excluding: nil) == nil)
        let clean = LocalMemoryRecord(text: "洗滤网。")
        precondition(LocalMemoryMatching.duplicate(of: "请帮忙洗滤网。", in: [clean], excluding: nil)?.exact == false)
        print("Typed relations: complementary prices and quantities, neutral lookup, inherited restrictions, ISO date roles and typography checked")
    }

    private static func relationalMatching() {
        let conflicts = [
            ("青禾订单约定周四从北门寄出，留存纸质回执。", "青禾订单约定周四在北门签收，留存纸质回执。"),
            ("周三，清点借用的维修器材；保存台账记录。", "周三，归还借用的维修器材；保存台账记录。"),
            ("这笔器材款暂时不确认付款，月底统一核对凭证。", "这笔器材款暂时确认付款，月底统一核对凭证。"),
            ("备用钥匙先交给值班室，再登记领取时间。", "备用钥匙先登记领取时间，再交给值班室。"),
            ("借用登记审批后核对器材编号，费用另记。", "核对器材编号后借用登记审批，费用另记。"),
            ("甲负责核对用品清单，乙负责登记领取时间。", "乙负责核对用品清单，甲负责登记领取时间。"),
            ("当班负责人可以签发维修凭证，纸质底稿统一归档。", "当班负责人必须签发维修凭证，纸质底稿统一归档。"),
            ("周五前提交教室巡检表。", "周五后提交教室巡检表。")
        ]
        for (old, proposed) in conflicts {
            let record = LocalMemoryRecord(text: old)
            let library = LocalMemoryMatching.Library([record])
            precondition(LocalMemoryMatching.duplicate(of: proposed, in: [record], excluding: nil) == nil,
                         "Conflicting relation offered for replacement: \(proposed)")
            precondition(library.search(old) == [record], "Literal lookup lost: \(old)")
        }
        // Retrieval can reference a complementary event at the same date or a
        // stricter rule. Assertions, reversed roles/order and incompatible
        // limits about the same task are still rejected.
        for (old, proposed) in [conflicts[2], conflicts[3], conflicts[4], conflicts[5], conflicts[7]] {
            let library = LocalMemoryMatching.Library([LocalMemoryRecord(text: old)])
            precondition(library.suggest(selection: proposed, intent: nil, skill: nil).isEmpty
                         && library.search(proposed).isEmpty, "Conflicting relation passed retrieval: \(proposed)")
        }
        let rewordings = [
            ("周三将备用钥匙交给值班室，请留存纸质回执。", "备用钥匙请在周三交给值班室，纸质回执请留存。"),
            ("先检查应急照明，再登记巡检时间。", "登记巡检时间前，请先检查应急照明。"),
            ("青禾订单在周四寄出，保留盖章回执。", "周四寄出青禾订单，盖章回执请保留。"),
            ("甲负责核对用品清单，乙负责登记领取时间。", "乙负责登记领取时间，甲负责核对用品清单。")
        ]
        for (old, proposed) in rewordings {
            let record = LocalMemoryRecord(text: old)
            precondition(LocalMemoryMatching.duplicate(of: proposed, in: [record], excluding: nil)?.exact == false,
                         "Equivalent relation was lost: \(proposed)")
        }
        let existing = LocalMemoryRecord(text: "维修凭证交给设施组盖章，纸质底稿统一归档。")
        let newLimit = "维修凭证必须交给设施组盖章，纸质底稿统一归档。"
        precondition(LocalMemoryMatching.duplicate(of: newLimit, in: [existing], excluding: nil) == nil)

        let context = [
            "周日到白塔广场集合，拼车费用由乘客分摊。",
            "山茶 UQ8 报价含运费，另附寄送清单。",
            "鸢尾 UQ8 报价含运费，另附寄送清单。",
            "演练允许自动回滚，变更单保留状态记录。"
        ].map { LocalMemoryRecord(text: $0) }
        let library = LocalMemoryMatching.Library(context)
        let unrelated = ["摄影班周日到白塔广场集合，器材需自备。", "请概括这场会议的主要内容和后续安排。",
                         "生产自动回滚尚未获准，变更单怎样记录？"]
        for task in unrelated {
            precondition(library.suggest(selection: task, intent: nil, skill: nil).isEmpty, "Unrelated recall: \(task)")
        }
        for result in [library.search("鸢尾 UQ8 的运费报价"), library.suggest(
            selection: "鸢尾 UQ8 的运费报价", intent: nil, skill: nil).map(\.record)] {
            precondition(result == [context[2]], "A shared model overrode the named subject")
        }
        precondition(library.search("UQ8") == [context[1], context[2]], "Explicit model lookup lost valid rows")
        print("Relations: \(conflicts.count) conflicting pairs excluded, \(rewordings.count) rewordings retained, explicit lookups intact; date/venue, shared model, and deployment permission checked")
    }

    private static func matchingQuality() {
        let label = LocalMemoryRecord(text: "枫桥项目 MX17 v2.6 的发布联系人。")
        let old = LocalMemoryRecord(text: "枫桥项目 MX17 v2.5 的验收回执须附序列号。")
        let right = LocalMemoryRecord(text: "枫桥项目 MX17 v2.6 的验收回执须附序列号。")
        let foreign = LocalMemoryRecord(text: "赤松项目 QK53 v2.6 的验收回执须附序列号。")
        let snippets = LocalMemoryMatching.Library([label, old, foreign, right])
        let selection = "枫桥项目 MX17 v2.6 验收回执怎么准备？"
        precondition(snippets.suggest(selection: selection, intent: nil, skill: nil).map(\.id) == [right.id],
                     "The current named project and the task phrase must outrank namesake and stale records")
        precondition(snippets.suggest(selection: selection, intent: "验收回执怎么准备", skill: nil).map(\.id) == [right.id])
        precondition(snippets.suggest(selection: selection, intent: "赤松项目的验收回执怎么准备", skill: nil).map(\.id) == [foreign.id])
        precondition(snippets.suggest(selection: selection, intent: "QK53 验收回执怎么准备", skill: nil).map(\.id) == [foreign.id])
        precondition(snippets.search("验收回执 v2.6 MX17").map(\.id).first == right.id)
        precondition(snippets.search("验收回执 v2.6 MX17").allSatisfy { $0 != old && $0 != foreign })
        precondition(snippets.search("v2.5") == [old], "Literal lookup may retrieve a previous version")

        let operational = [
            "Send the signed audit checklist to Iris in staging.",
            "Never send the signed audit checklist to Iris in production.",
            "Send the signed audit checklist to Iris in production."
        ].map { LocalMemoryRecord(text: $0) }
        let operations = LocalMemoryMatching.Library(operational)
        precondition(Set(operations.search("production audit checklist send").map(\.id)) == Set(operational.dropFirst().map(\.id)))
        precondition(operations.search("Never send") == [operational[1]])
        let broad = (1...5).map { LocalMemoryRecord(text: "Invoice for synthetic supplier \($0) - cash payment") }
        precondition(LocalMemoryMatching.Library(broad).suggest(selection: "Inspect invoice printer drivers", intent: nil, skill: nil).isEmpty)
        let boilerplate = (1...5).map { LocalMemoryRecord(text: "Status note and next steps for rack cabinet \($0).") }
        precondition(LocalMemoryMatching.Library(boilerplate).suggest(
            selection: "Please draft a concise status update and outline next steps.", intent: nil, skill: nil).isEmpty)
        precondition(snippets.suggest(selection: "麻烦确认青塔项目未来的会议安排", intent: nil, skill: nil).isEmpty)

        let paraphrases = [
            ("设备交接清单发给值班室。", "请把设备交接清单整理好，再发给值班室。"),
            ("月末把采购对账单和税务回执一并归档。", "采购对账单、税务回执，月末统一归档。"),
            ("仓库盘点完成后，把差异明细交给财务复核。", "差异明细由财务复核，等仓库盘点完成再提交。"),
            ("Please archive the signed audit receipts in the shared folder.", "In the shared folder, archive the signed audit receipts."),
            ("Send the revised access matrix to Morgan for review.", "Please give Morgan the revised access matrix to review."),
            ("Please include the 18 kg packaging weight in the manifest.", "In the manifest, include the packaging weight of 18 kg."),
            ("班次交接时登记备用电池的序列号。", "备用电池序列号，请在班次交接时登记。"),
            ("Before closing, log the missing pallet labels in the shift register.", "Log missing pallet labels in the shift register before closing.")
        ]
        for (saved, proposed) in paraphrases {
            let match = LocalMemoryMatching.duplicate(of: proposed, in: [LocalMemoryRecord(text: saved)], excluding: nil)
            precondition(match?.exact == false, "Expected a reviewable paraphrase: \(proposed)")
        }
        let differences = [
            ("把修订后的运单交给苏蕾。", "把修订后的运单交给陈昊。"),
            ("Send the signed audit checklist to Iris.", "Send the signed audit checklist to Vera."),
            ("给记录回执标上版本 v2.01 并归档。", "给记录回执标上版本 v2.10 并归档。"),
            ("按 18 kg 计入货物净重。", "按 18 g 计入货物净重。"),
            ("把预算 $500 用于现场采样。", "把预算 €500 用于现场采样。"),
            ("请在周一核对配送单。", "请在周五核对配送单。"),
            ("请勿在生产环境停用访客通行。", "请在生产环境停用访客通行。"),
            ("Never re-enable the overnight sync job.", "Never disable the overnight sync job."),
            ("不要发送登记表，可以发送设备清单。", "可以发送登记表，不要发送设备清单。"),
            ("Upload the inventory worksheet in staging.", "Upload the inventory worksheet in production."),
            ("将排班记录于 2 月 5 日发送。", "将排班记录于 5 月 2 日发送。"),
            ("在批次记录中用 10 kg 表示样品净重、20 kg 表示托盘净重。", "在批次记录中用 20 kg 表示样品净重、10 kg 表示托盘净重。"),
            ("到货后将三十箱辅料调入周转库。", "到货后将三十五箱辅料调入周转库。"),
            ("月末把采购对账单和验收单归档。", "月末把采购对账单和报损单归档。")
        ]
        for (saved, proposed) in differences {
            precondition(LocalMemoryMatching.duplicate(of: proposed, in: [LocalMemoryRecord(text: saved)], excluding: nil) == nil,
                         "A material difference passed comparison: \(proposed)")
        }
    }

    private static func matching() {
        let project = LocalMemoryRecord(text: "蓝鲸项目：确认 ＰＲＪ４２ 的交货凭证。")
        let freight = LocalMemoryRecord(text: "运费计入星图采购单。")
        let generic = LocalMemoryRecord(text: "请检查这个项目计划，回复相关内容。")
        let filler = (0..<97).map { index in
            LocalMemoryRecord(text: "星磐编号 BZ\(1000 + index) · " + String(repeating: "审核零件装箱照片并逐一登记批次。", count: 8))
        }
        let items = [generic] + filler + [freight, project]
        precondition(items.count == 100 && items.allSatisfy { (try? LocalMemoryRecord.normalized($0.text)) == $0.text })
        let library = LocalMemoryMatching.Library(items)
        func rank(_ input: String, intent: String? = nil, skill: String? = nil) -> [LocalMemoryMatching.Suggestion] {
            library.suggest(selection: input, intent: intent, skill: skill)
        }
        let mixed = rank("交付凭证，核实 prj42；蓝鲸项目")
        precondition(mixed.map(\.id) == [project.id] && mixed.first?.terms.contains("prj42") == true)
        precondition(rank("蓝鲸项目").map(\.id) == [project.id])
        precondition(rank("星图采购；邮费怎么记？").map(\.id) == [freight.id])
        precondition(rank("请检查这个项目计划，回复相关内容。").isEmpty)
        precondition(rank("Please check the project and write a reply.").isEmpty)
        precondition(rank("检查北岸餐厅菜单").isEmpty)
        precondition(rank("编号 42").isEmpty)
        precondition(rank("请回复", intent: "PRJ42", skill: "星图采购").first?.source == .intent)
        precondition(rank("请回复", skill: "星图采购").first?.source == .skill)
        let proof = LocalMemoryRecord(text: "Please check the invoice for CX007.")
        precondition(LocalMemoryMatching.Library([proof]).suggest(selection: "ＩＮＶＯＩＣＩＮＧ on cx007",
            intent: nil, skill: nil).first?.id == proof.id)
        let repeated = (0..<6).map { LocalMemoryRecord(text: "蓝鲸项目 PRJ42 候选 \($0)") }
        precondition(LocalMemoryMatching.Library(repeated).suggest(selection: "蓝鲸项目 PRJ42", intent: nil, skill: nil)
            .map(\.id) == Array(repeated.prefix(3).map(\.id)))
        precondition(library.search("交付凭证  ＰＲＪ - ４２  蓝 鲸 项 目") == [project])
        precondition(library.search("冷链收据").isEmpty && library.search("please update this project").isEmpty)
        let exact = LocalMemoryRecord(text: "PRJ42")
        let literal = LocalMemoryRecord(text: "记录 PRJ42")
        precondition(LocalMemoryMatching.Library([literal, project, exact]).search("ｐｒｊ４２") == [exact, literal, project])

        let saved = LocalMemoryRecord(text: "请确认蓝鲸项目 PRJ42 的运费为 ¥120。")
        let near = "麻烦核实蓝鲸项目 PRJ42 的运费为 ¥120"
        func duplicate(_ text: String, excluding: UUID? = nil) -> LocalMemoryMatching.Duplicate? {
            LocalMemoryMatching.duplicate(of: text, in: [saved], excluding: excluding)
        }
        precondition(duplicate(saved.text)?.exact == true && duplicate(saved.text, excluding: saved.id) == nil)
        // Sentence punctuation can differ. Currency and identifier spellings remain literal.
        let withPeriod = near + "。"
        precondition(duplicate(withPeriod)?.exact == false && duplicate(near)?.exact == false)
        for (operand, changed) in [("¥120", "¥1200"), ("¥120", "$120"), ("PRJ42", "prj42"), ("PRJ42", "PRJ43"),
                                   ("蓝鲸项目", "蓝雁项目"), ("运费", "不含运费")] {
            precondition(duplicate(withPeriod.replacingOccurrences(of: operand, with: changed)) == nil,
                         "Material difference flagged: \(changed)")
        }
        for pair in [
            ("请确认版本 v1.2 已发布。", "麻烦核实版本 v1.3 已发布。"),
            ("请确认已到账。", "麻烦核实未到账。"),
            ("请确认代码 array[0]。", "麻烦核实代码 array[1]。"),
            ("请确认交接顺序甲乙。", "麻烦核实交接顺序乙甲。")
        ] {
            precondition(LocalMemoryMatching.duplicate(of: pair.1, in: [LocalMemoryRecord(text: pair.0)], excluding: nil) == nil)
        }
        let english = LocalMemoryRecord(text: "Please confirm the freight quote.")
        precondition(LocalMemoryMatching.duplicate(of: "Kindly confirm the freight quote",
            in: [english], excluding: nil)?.exact == false)
        let full = (0..<99).map { index in
            let prefix = "编号 LQ\(index) "
            return LocalMemoryRecord(text: prefix + String(String(repeating: "跨仓盘点回执核对归档", count: 18).prefix(160 - prefix.count)))
        } + [LocalMemoryRecord(text: project.text + String(repeating: "甲", count: 160 - project.text.count))]
        let clock = ContinuousClock()
        func measure(_ operation: () -> Int) -> String {
            let samples = (0..<31).map { _ in
                let start = clock.now
                let count = operation()
                let duration = start.duration(to: clock.now).components
                precondition(count > 0)
                return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1.0e15
            }.sorted()
            return String(format: "median %.2f ms, P95 %.2f ms", samples[15], samples[29])
        }
        let normal = measure {
            library.suggest(selection: "交付凭证，核实 prj42；蓝鲸项目", intent: "确认星图采购邮费", skill: "审核零件装箱照片").count
        }
        let search = measure { library.search("交付凭证  ＰＲＪ - ４２  蓝 鲸 项 目").count }
        let long = measure {
            LocalMemoryMatching.Library(full).suggest(selection: "PRJ42 " + String(repeating: "甲", count: 1_360),
                intent: String(repeating: "跨仓盘点回执", count: 42), skill: String(repeating: "核对归档", count: 85)).count
        }
        let comparison = measure {
            let alternative = "蓝鲸项目：核实 ＰＲＪ４２ 的交货凭证。" + String(repeating: "甲", count: 160 - project.text.count)
            return LocalMemoryMatching.duplicate(of: alternative, in: full, excluding: nil) == nil ? 0 : 1
        }
        print("Memory matching · 100 snippets, 31 samples each · warm recall \(normal) · warm search \(search) · cold 160-character rows and long inputs \(long) · comparison \(comparison)")
    }

    private static func makeStore(_ directory: URL) -> LocalMemoryStore {
        LocalMemoryStore(directory: directory, key: { _ in key })
    }

    private static func db(_ directory: URL) -> URL { directory.appendingPathComponent("memory.sqlite3") }
    private static func old(_ directory: URL) -> URL { directory.appendingPathComponent("v1.sealed") }

    private static func fixtureChild(_ directory: URL, mode: String) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [directory.path, mode]
        try child.run()
        return child
    }

    private static func reject(_ expected: LocalMemoryError, _ action: () async throws -> LocalMemorySnapshot) async throws {
        do {
            _ = try await action()
            fatalError("Expected \(expected)")
        } catch let error as LocalMemoryError {
            precondition(error == expected, "Expected \(expected), got \(error)")
        }
    }

    private static func expect(_ actual: LocalMemorySnapshot, _ expected: LocalMemorySnapshot) {
        precondition(actual == expected, "Snapshot differs")
    }

    @discardableResult
    private static func sql(_ db: URL, _ statement: String) throws -> String {
        let cli = Process()
        cli.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        cli.arguments = ["-batch", "-bail", "-init", "/dev/null", db.path, statement]
        let output = Pipe()
        cli.standardOutput = output
        try cli.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        cli.waitUntilExit()
        precondition(cli.terminationStatus == 0, "sqlite3 command failed")
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func fresh(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Fresh")
        let store = makeStore(directory)
        try await expect(store.snapshot(), .empty)
        precondition(!FileManager.default.fileExists(atPath: directory.path))
        let first = try await store.commit(.add(text), expected: nil)
        let renewed = makeStore(directory)
        try await expect(renewed.snapshot(), first)
        let raced = await withTaskGroup(of: LocalMemorySnapshot?.self) { group in
            for writer in [store, renewed] {
                group.addTask { try? await writer.commit(.add("second row"), expected: first.revision) }
            }
            var winners = [LocalMemorySnapshot]()
            for await result in group { if let result { winners.append(result) } }
            return winners
        }
        precondition(raced.count == 1)
        let second = raced[0]
        let originalRow = try sql(db(directory), "SELECT hex(sealed) FROM records WHERE position=1")
        let edited = try await store.commit(.edit(second.items[0].id, "third wording"), expected: second.revision)
        precondition(edited.items.first?.id == second.items.first?.id)
        precondition(edited.items.first?.revision != second.items.first?.revision)
        let untouched = try sql(db(directory), "SELECT hex(sealed) FROM records WHERE position=1")
        precondition(originalRow == untouched, "An unrelated row was rewritten")
        try await reject(.conflict) { try await renewed.commit(.delete(second.items[0].id), expected: second.revision) }
        let deleted = try await store.commit(.delete(edited.items[0].id), expected: edited.revision)
        precondition(deleted.items.count == 1)
        let structure = try sql(db(directory), "PRAGMA integrity_check; PRAGMA application_id; PRAGMA user_version; PRAGMA journal_mode; SELECT count(*), length(sealed), typeof(sealed) FROM records;")
        print(structure)
        precondition(structure == "ok\n1313033541\n1\ndelete\n1|2076|blob")
        try inspect(directory, records: deleted.items)

        let lock = open(directory.path, O_RDONLY | O_DIRECTORY)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        try await reject(.conflict) { try await renewed.snapshot() }
        close(lock)

        let lockProcess = Process()
        lockProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        lockProcess.arguments = ["-batch", "-bail", "-init", "/dev/null", db(directory).path]
        let commands = Pipe(), output = Pipe()
        lockProcess.standardInput = commands
        lockProcess.standardOutput = output
        try lockProcess.run()
        defer {
            try? commands.fileHandleForWriting.close()
            lockProcess.waitUntilExit()
        }
        // A real rollback journal captures the original row while the transaction is open.
        try commands.fileHandleForWriting.write(contentsOf: Data("""
            BEGIN IMMEDIATE;
            UPDATE records SET sealed=zeroblob(length(sealed));
            .shell echo held
            """.appending("\n").utf8))
        precondition(output.fileHandleForReading.readData(ofLength: 5) == Data("held\n".utf8))
        precondition(FileManager.default.fileExists(atPath: db(directory).path + "-journal"))
        try inspect(directory, records: deleted.items)
        try await reject(.conflict) { try await renewed.commit(.clear, expected: deleted.revision) }
        try commands.fileHandleForWriting.write(contentsOf: Data("ROLLBACK;\n.quit\n".utf8))
        lockProcess.waitUntilExit()
        try await expect(renewed.snapshot(), deleted)

        chmod(db(directory).path, 0o644)
        try await reject(.corrupt) { try await renewed.snapshot() }
        chmod(db(directory).path, 0o600)
        try sql(db(directory), "PRAGMA user_version=42")
        try await reject(.futureVersion) { try await renewed.snapshot() }
        try sql(db(directory), "PRAGMA user_version=1")
        let encryptedBackup = try Data(contentsOf: db(directory))
        try sql(db(directory), "UPDATE records SET sealed=zeroblob(length(sealed))")
        try await reject(.corrupt) { try await renewed.snapshot() }
        try encryptedBackup.write(to: db(directory))
        try sql(db(directory), "DELETE FROM records")
        try await reject(.corrupt) { try await renewed.snapshot() }
        print("SQLite memory: rollback journal privacy, extended busy result, schema version and missing-row authentication passed")
    }

    private static func interruptions(_ root: URL) async throws {
        for mode in ["importing", "imported", "fenced"] {
            let directory = root.appendingPathComponent(mode)
            let store = makeStore(directory)
            try LegacyMemoryFixture.write(initial, to: directory, key: key)
            let original = try Data(contentsOf: old(directory))
            let child = try fixtureChild(directory, mode: mode)
            child.waitUntilExit()
            precondition(child.terminationStatus == 77, "Missed interruption at \(mode)")
            try inspect(directory, records: items)
            let currentLegacy = try Data(contentsOf: old(directory))
            precondition((currentLegacy == original) == (mode != "fenced"))
            var latest = initial
            if mode == "imported" {
                // Simulate a legacy writer that acquired the shared directory lock after interruption.
                latest = LocalMemorySnapshot(revision: UUID(), items: [
                    LocalMemoryRecord(text: "Legacy process saved newer text"), items[0]
                ])
                try LegacyMemoryFixture.write(latest, to: directory, key: key)
            }
            try await expect(store.snapshot(), latest)
            try await expect(makeStore(directory).snapshot(), latest)
            let count = try sql(db(directory), "PRAGMA integrity_check; SELECT count(*) FROM records")
            precondition(count == "ok\n2")
            let cleared = try await store.commit(.clear, expected: latest.revision)
            try await expect(makeStore(directory).snapshot(), cleared)
            let empty = try sql(db(directory), "SELECT count(*) FROM records")
            precondition(empty == "0")

            let fence = try Data(contentsOf: old(directory))
            try original.write(to: old(directory))
            try await reject(.corrupt) { try await makeStore(directory).snapshot() }
            try fence.write(to: old(directory))
            try await expect(makeStore(directory).snapshot(), cleared)
            try FileManager.default.removeItem(at: db(directory))
            try await reject(.corrupt) { try await makeStore(directory).snapshot() }
            precondition(!FileManager.default.fileExists(atPath: db(directory).path))
        }
    }

    private static func firstWrites(_ root: URL) async throws {
        let failure = root.appendingPathComponent("FreshRollback")
        let failedStore = makeStore(failure)
        await failedStore.onMigration { phase in
            if case .importing = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await failedStore.commit(.add(text), expected: nil) }
        try await expect(makeStore(failure).snapshot(), .empty)
        precondition(!FileManager.default.fileExists(atPath: old(failure).path))
        let blankDB = try sql(db(failure), "PRAGMA user_version; SELECT count(*) FROM sqlite_schema")
        precondition(blankDB == "0\n0")
        let clean = makeStore(failure)
        let first = try await clean.commit(.add(text), expected: nil)
        try await expect(makeStore(failure).snapshot(), first)

        for phase in ["importing", "imported", "fenced"] {
            let directory = root.appendingPathComponent("fresh-\(phase)")
            let child = try fixtureChild(directory, mode: "fresh-\(phase)")
            child.waitUntilExit()
            precondition(child.terminationStatus == 77)
            let store = makeStore(directory)
            precondition(FileManager.default.fileExists(atPath: old(directory).path) == (phase == "fenced"))
            if phase == "importing" {
                try await expect(store.snapshot(), .empty)
                _ = try await store.commit(.add(text), expected: nil)
            }
            let recovered = try await store.snapshot()
            precondition(recovered.items.map(\.text) == [text] && recovered.revision != nil)
            try await reject(.conflict) { try await store.commit(.add("stale first writer"), expected: nil) }
            try inspect(directory, records: recovered.items)
        }

        let oldWriter = root.appendingPathComponent("FreshThenLegacy")
        let interrupted = try fixtureChild(oldWriter, mode: "fresh-imported")
        interrupted.waitUntilExit()
        precondition(interrupted.terminationStatus == 77 && !FileManager.default.fileExists(atPath: old(oldWriter).path))
        try LegacyMemoryFixture.write(initial, to: oldWriter, key: key)
        try await expect(makeStore(oldWriter).snapshot(), initial)

        let racing = root.appendingPathComponent("RacingFirstWrite")
        let child = try fixtureChild(racing, mode: "fresh-hold")
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let ready = racing.appendingPathComponent("ready")
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(FileManager.default.fileExists(atPath: ready.path))
        try await reject(.conflict) { try await makeStore(racing).commit(.add("competing first writer"), expected: nil) }
        let lock = Process()
        lock.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        lock.arguments = ["-batch", "-bail", "-init", "/dev/null", db(racing).path]
        let commands = Pipe(), output = Pipe()
        lock.standardInput = commands
        lock.standardOutput = output
        try lock.run()
        defer {
            try? commands.fileHandleForWriting.close()
            lock.waitUntilExit()
        }
        try commands.fileHandleForWriting.write(contentsOf: Data("BEGIN IMMEDIATE;\n.shell echo held\n".utf8))
        precondition(output.fileHandleForReading.readData(ofLength: 5) == Data("held\n".utf8))
        try Data().write(to: racing.appendingPathComponent("resume"))
        child.waitUntilExit()
        precondition(child.terminationStatus == 0, "The first write tried to use SQLite after the fence")
        try commands.fileHandleForWriting.write(contentsOf: Data("ROLLBACK;\n.quit\n".utf8))
        lock.waitUntilExit()
        let reopened = try await makeStore(racing).snapshot()
        precondition(reopened.items.map(\.text) == [text])
        print("SQLite first write: rollback before fence, all interruption phases, legacy writer recovery and real post-fence contention passed")
    }

    private static func restoreBoundaries(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Restored")
        let foreign = root.appendingPathComponent("Foreign")
        try LegacyMemoryFixture.write(initial, to: directory, key: key)
        let store = makeStore(directory)
        try await expect(store.snapshot(), initial)
        let backup = try Data(contentsOf: db(directory))
        let bound = try Data(contentsOf: old(directory))
        let other = try await makeStore(foreign).commit(.add("Other library, same key"), expected: nil)
        let otherDB = try Data(contentsOf: db(foreign))
        try otherDB.write(to: db(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        try await reject(.corrupt) { try await store.commit(.clear, expected: other.revision) }
        let untouched = try Data(contentsOf: db(directory))
        let originalFence = try Data(contentsOf: old(directory))
        precondition(untouched == otherDB && originalFence == bound)
        try backup.write(to: db(directory))
        try FileManager.default.removeItem(at: old(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        precondition(FileManager.default.createFile(atPath: old(directory).path, contents: bound,
                                                    attributes: [.posixPermissions: 0o600]))
        try await expect(store.snapshot(), initial)

        let paired = root.appendingPathComponent("RestoredPair")
        try FileManager.default.copyItem(at: directory, to: paired)
        try await expect(makeStore(paired).snapshot(), initial)

        await store.onMigration { phase in
            if case .mutating = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await store.commit(.clear, expected: initial.revision) }
        try await expect(makeStore(directory).snapshot(), initial)
        let rebound = try Data(contentsOf: old(directory))
        precondition(rebound == bound, "A failed clear changed the fence")
        await store.onMigration { _ in }
        let cleared = try await store.commit(.clear, expected: initial.revision)
        try await expect(makeStore(directory).snapshot(), cleared)
        precondition(cleared.items.isEmpty)
        let last = try await store.commit(.add("Last entry"), expected: cleared.revision)
        let deleted = try await store.commit(.delete(last.items[0].id), expected: last.revision)
        try await expect(makeStore(directory).snapshot(), deleted)
        let count = try sql(db(directory), "PRAGMA integrity_check; SELECT count(*) FROM records")
        precondition(count == "ok\n0" && deleted.items.isEmpty)
        let afterDeletion = try Data(contentsOf: db(directory))
        let finalFence = try Data(contentsOf: old(directory))
        precondition(finalFence == bound, "Normal changes must write only SQLite")

        // An older complete SQLite snapshot from the same library retains the
        // same identity. Its external restoration is outside SQLite's transactions.
        try backup.write(to: db(directory))
        try await expect(store.snapshot(), initial)
        try afterDeletion.write(to: db(directory))
        try await expect(store.snapshot(), deleted)

        // A marker written by the first SQLite preview is bound on first open.
        try Data("NCMEM\u{02}SQLITE".utf8).write(to: old(directory))
        try await expect(store.snapshot(), deleted)
        let upgradedFence = try Data(contentsOf: old(directory))
        precondition(upgradedFence.count == bound.count)
        try otherDB.write(to: db(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        print("SQLite restore boundary: foreign and missing fence rejected, consistent pair restored, clear rollback and last deletion passed")
    }

    private static func migrationErrors(_ root: URL) async throws {
        let directory = root.appendingPathComponent("Errors")
        try LegacyMemoryFixture.write(initial, to: directory, key: key)
        let original = try Data(contentsOf: old(directory))
        let denied = LocalMemoryStore(directory: directory, key: { _ in throw LocalMemoryError.keyUnavailable })
        let store = makeStore(directory)
        try await reject(.keyUnavailable) { try await denied.snapshot() }
        precondition(!FileManager.default.fileExists(atPath: db(directory).path))
        var future = original
        future[5] = 99
        try future.write(to: old(directory))
        try await reject(.futureVersion) { try await store.snapshot() }
        var corrupt = original
        corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: old(directory))
        try await reject(.corrupt) { try await store.snapshot() }
        try original.write(to: old(directory))
        await store.onMigration { phase in
            if case .importing = phase { throw LocalMemoryError.diskFull }
        }
        try await reject(.diskFull) { try await store.snapshot() }
        let untouched = try Data(contentsOf: old(directory))
        precondition(untouched == original)
        let rolledBack = try sql(db(directory), "PRAGMA user_version; SELECT count(*) FROM sqlite_schema")
        precondition(rolledBack == "0\n0")
        let racing = await withTaskGroup(of: LocalMemorySnapshot?.self) { group in
            for _ in 0..<2 {
                group.addTask { try? await makeStore(directory).snapshot() }
            }
            var recovered = [LocalMemorySnapshot]()
            for await result in group { if let result { recovered.append(result) } }
            return recovered
        }
        precondition(!racing.isEmpty && racing.allSatisfy { $0 == initial })
        try await expect(makeStore(directory).snapshot(), initial)
        try await reject(.keyUnavailable) { try await denied.snapshot() }

        let clearedVault = root.appendingPathComponent("LegacyClear")
        let clearedBeforeMigration = LocalMemorySnapshot(revision: UUID(), items: [])
        try LegacyMemoryFixture.write(clearedBeforeMigration, to: clearedVault, key: key)
        try await expect(makeStore(clearedVault).snapshot(), clearedBeforeMigration)
        let count = try sql(db(clearedVault), "SELECT count(*) FROM records")
        precondition(count == "0")
    }

    private static func inspect(_ directory: URL, records: [LocalMemoryRecord]) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            precondition(!file.lastPathComponent.hasSuffix("-wal") && !file.lastPathComponent.hasSuffix("-shm"))
            let bytes = try Data(contentsOf: file)
            for record in records {
                for value in [record.text, record.id.uuidString, record.revision.uuidString] {
                    precondition(bytes.range(of: Data(value.utf8)) == nil, "Plaintext in \(file.lastPathComponent)")
                }
            }
        }
    }
}
