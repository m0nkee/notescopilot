import AppKit
import CryptoKit
import SQLite3
import SwiftUI

@MainActor
@main
final class SharedMemoryFixture {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private let work: URL
    private let output: URL
    private let port: UInt16
    private let defaults = UserDefaults(suiteName: "local.notescopilot.shared-memory.fixture." + UUID().uuidString)!
    private let source = "Synthetic Quartz project · check the schedule and freight."
    private let first = "Quartz project · review the freight amount."
    private let second = "Quartz project · use the plant delivery date."
    private let third = "Separate Cedar project · use the updated quotation."

    private let store: LocalMemoryStore
    private var records: [LocalMemoryRecord] = []
    private var picker: CopilotMemoryPanel.TestPresentation?

    private init(work: URL, output: URL, port: UInt16, store: LocalMemoryStore) {
        self.work = work
        self.output = output
        self.port = port
        self.store = store
    }

    static func main() async {
        let args = CommandLine.arguments
        let work = URL(fileURLWithPath: args[1])
        let key = SymmetricKey(size: .bits256)
        let store = LocalMemoryStore(directory: work.appendingPathComponent("SyntheticMemory"), key: { _ in key })
        let fixture = SharedMemoryFixture(work: work, output: URL(fileURLWithPath: args[2]),
                                          port: UInt16(args[3])!, store: store)
        do {
            if args.last == "--recall-wording" {
                try await fixture.recallWording()
                return
            }
            let model = args.count == 6 ? Int(args[4]).flatMap { LocalMemoryOllama(port: $0, model: args[5]) } : nil
            try await fixture.run(other: LocalMemoryStore(directory: work.appendingPathComponent("SyntheticMemory"),
                                                         key: { _ in key }), model: model)
        } catch {
            fputs("Shared memory fixture: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
        guard value() else { throw Failure(message) }
    }

    private func eventually(_ name: String, condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure("Timed out: \(name)")
    }

    private func profile(_ route: String = "http://127.0.0.1", model: String = "fixture", language: String = "zh-Hans") throws {
        let endpoint = route.hasPrefix("http://127.") ? "\(route):\(port)/shared/v1" : route
        let profile = ModelProfile(name: "Quartz Fixture", baseURL: endpoint, model: model)
        let values: [String: Any] = [
            ProfileStore.key: try JSONEncoder().encode([profile]),
            ProfileStore.activeKey: profile.id.uuidString,
            L10n.preferenceKey: language, "nc.continuous": true
        ]
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    }

    private func captures() -> [[String: Any]] {
        let captured = (try? String(contentsOf: work.appendingPathComponent("capture.jsonl"), encoding: .utf8)) ?? ""
        return captured.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    private func requests() -> [[[String: Any]]] {
        captures().compactMap { envelope in
            guard let raw = envelope["body"] as? String,
                  let body = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
            return body["messages"] as? [[String: Any]]
        }
    }

    private func wireMemory(_ messages: [[String: Any]]) -> [String] {
        let marker = "Saved memory snippets (JSON)\n"
        return messages.compactMap { ($0["content"] as? String).flatMap { value -> [String]? in
            guard value.hasPrefix(marker) else { return nil }
            return try? JSONDecoder().decode([String].self, from: Data(value.dropFirst(marker.count).utf8))
        } }.flatMap { $0 }
    }

    private func text(_ request: [[String: Any]]) -> String {
        (try? JSONSerialization.data(withJSONObject: request)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private func waitForPicker() async throws -> CopilotMemoryPanel.TestPresentation {
        try await eventually("memory loaded") { picker?.session.snapshot != nil }
        guard let presentation = picker else { throw Failure("Missing picker") }
        picker = nil
        try Self.check(presentation.session.checked.isEmpty, "The next picker inherited checked snippets")
        return presentation
    }

    private func screenshot(_ name: String, window: NSWindow, width: Double = 425) throws {
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: width, height: 600))
        guard let view = window.contentView else { throw Failure("Picker has no content") }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("No bitmap") }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill(using: .destinationOver)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("No PNG") }
        try png.write(to: output.appendingPathComponent(name + ".png"))
    }

    private func run(other: LocalMemoryStore, model: LocalMemoryOllama?) async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        ProfileStore.defaults = defaults
        Config.defaults = defaults
        ChatSessionStore.defaults = defaults
        try profile()
        var contents = try await store.snapshot()
        for value in [third, second, first] {
            contents = try await store.commit(.add(value), expected: contents.revision)
        }
        records = contents.items
        CopilotMemoryPanel.testStore = store
        CopilotMemoryPanel.presentOffscreen = { [weak self] in self?.picker = $0 }
        defer {
            CopilotMemoryPanel.presentOffscreen = nil
            CopilotMemoryPanel.testStore = nil
            CopilotMemoryPanel.chooseDirectAction = nil
            TemplateRunner.testNotesBridge = nil
            ChatSessionStore.clear()
        }
        try await selections(other: other)
        try await chat()
        try await notesCommandsAndTemplates()
        try await nativeFields()
        try await adaptive(other: other)
        try await sceneTopics()
        let learner = model ?? LocalMemoryOllama(port: Int(port), model: "fixture")!
        try await everydayWriting(using: learner)
        try await durableWritingIntent(using: learner, other: other)
        try await transferPolicies()
        try replayPolicy()
        print("PASS shared memory wire, revisions, history, cancellation, Services, Notes commands, templates and browser field handoffs")
    }

    private func recallWording() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        ProfileStore.defaults = defaults
        Config.defaults = defaults
        ChatSessionStore.defaults = defaults
        try profile()
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        defer {
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        let languages = await automation.recall.supportedLanguages()
        try await recallWordingCases()
        try await recallGuardCases()
        print("PASS native recall wording with available Apple sentence vectors \(languages)")
        await automation.recall.useKeywordsForTesting()
        try await recallWordingCases()
        try await recallGuardCases()
        print("PASS native recall wording with keywords only")
    }

    private func recallWire(prompt: String, source: String = "") async throws -> [String] {
        let engine = ChatEngine(storesConversation: false)
        if !source.isEmpty { engine.setContext(source, source: "fixture") }
        let index = requests().count
        engine.run(prompt: prompt)
        try await eventually("recall request") { !engine.busy && requests().count == index + 1 }
        let wire = requests()[index]
        let user = source.isEmpty ? prompt : "【笔记上下文】\n\(source)\n\n【任务】\n\(prompt)"
        try Self.check(wire.last?["content"] as? String == user && !engine.output.isEmpty,
                       "The task or context was rewritten, or writing did not complete")
        return wireMemory(wire)
    }

    private func recallGuardCases() async throws {
        struct Example {
            let id: String
            let task: String
            var source = ""
            var includesRule = false
        }

        func check(_ rule: String, project: String? = nil, _ examples: [Example]) async throws {
            let before = try await store.snapshot()
            let empty = try await store.commit(.clear, expected: before.revision)
            let scope: LocalMemoryScope = project == nil ? .global : .situational
            let context = project.flatMap { LocalMemoryContext(project: $0, validThrough: nil) }
            let saved = try await store.commit(.add(rule, scope: scope, context: context), expected: empty.revision)
            for example in examples {
                let actual = try await recallWire(prompt: example.task, source: example.source)
                try Self.check(actual == (example.includesRule ? [rule] : []), "Unexpected memory for \(example.id): \(actual)")
            }
            let after = try await store.snapshot()
            try Self.check(after.revision == saved.revision, "A writing-only recall test modified the library")
        }

        try await check("社区公告优先用短句。", [
            .init(id: "bare-zh-prefix", task: "项目：榆滩。起草公告。"),
            .init(id: "bare-zh-inline", task: "为「榆滩」项目起草公告。"),
            .init(id: "bare-zh-source", task: "起草公告。", source: "项目：榆滩。"),
            .init(id: "bare-zh-source-body", task: "起草公告。", source: "项目：榆滩。周六暂停开放，周日恢复。", includesRule: true)
        ])
        try await check("In public notices, keep headings short.", [
            .init(id: "bare-en-inline", task: "For the Alder project, draft a notice."),
            .init(id: "bare-en-source", task: "Draft a notice.", source: "Project: Alder."),
            .init(id: "bare-en-source-body", task: "Draft a notice.", source: "Project: Alder. The library reopens on Sunday.", includesRule: true)
        ])
        let condition = "如果出现交付延误，起草风险通报时先写影响范围。"
        let negative = "在「榆滩」项目，交付没有延误，起草风险通报。"
        try await check(condition, project: "榆滩", [
            .init(id: "fact-current-negative", task: negative),
            .init(id: "fact-current-negative-source-positive", task: negative, source: "在「榆滩」项目，交付已经延误。"),
            .init(id: "zh-if-affirm", task: "为榆滩项目起草风险通报。交付已经延误。", includesRule: true),
            .init(id: "zh-if-question-mark", task: "给榆滩项目写风险通报。交付延误？")
        ])
        try await check("当交付延误时，请在风险通报中先写影响范围。", project: "榆滩", [
            .init(id: "zh-when-question-mark", task: "给榆滩项目写风险通报。交付延误？")
        ])
        let shipping = "If delivery is delayed, lead the shipping alert with the effect on customers."
        try await check(shipping, project: "Ashbank", [
            .init(id: "en-confirm", task: "For Ashbank project, draft a shipping alert. Delivery is delayed.", includesRule: true),
            .init(id: "en-question-inverted", task: "For Ashbank project, draft a shipping alert. Is delivery delayed?"),
            .init(id: "en-question-mark", task: "For Ashbank project, draft a shipping alert. Delivery is delayed?")
        ])
        print("PASS 15 public recall controls with unchanged task and context")

        try await check("社区公告优先用短句。", [
            .init(id: "bare-zh-trailing", task: "起草公告，为「榆滩」项目。")
        ])
        try await check("In public notices, keep headings short.", [
            .init(id: "bare-en-trailing", task: "Draft a notice for the Alder project.")
        ])
        try await check("I prefer concise bullet points.", [
            .init(id: "rewrite-label-only", task: "Rewrite this text.", source: "Project: Harbor Slate."),
            .init(id: "summary-inline-label-only", task: "Summarize. Text: Project: Harbor Slate."),
            .init(id: "rewrite-lowercase-label-only", task: "Rewrite this text.", source: "Project: harbor slate."),
            .init(id: "rewrite-real-material", task: "Rewrite this text.", source: "Project: Harbor Slate. The reading room reopens on Tuesday.", includesRule: true),
            .init(id: "draft-with-purpose", task: "For the Harbor Slate project, draft a notice about the reading room reopening.", includesRule: true)
        ])
        try await check(shipping, project: "Ashbank", [
            .init(id: "en-current-on-time", task: "For Ashbank project, draft a shipping alert. Delivery is on schedule.", source: "Delivery is delayed."),
            .init(id: "en-question-with-old-assertion", task: "For Ashbank project, draft a shipping alert. Delivery is delayed, right?", source: "Delivery is delayed."),
            .init(id: "en-source-question", task: "For Ashbank project, draft a shipping alert.", source: "Delivery is delayed?"),
            .init(id: "en-source-assertion", task: "For Ashbank project, draft a shipping alert.", source: "Delivery is delayed.", includesRule: true),
            .init(id: "en-current-object-before-unrelated-negation", task: "For Ashbank project, draft a shipping alert. Delivery is delayed. The backup shipment is on time.", includesRule: true)
        ])
        print("PASS 12 additional recall controls for fact priority, scope and real writing material")
    }

    private func recallWordingCases() async throws {
        func validate(_ text: String, scope: LocalMemoryScope, project: String = "", learned: Bool = false,
                      outgoing: String? = nil, yes: [String], no: [String]) async throws {
            let before = try await store.snapshot()
            let empty = try await store.commit(.clear, expected: before.revision)
            if learned {
                try Self.check(LocalMemoryExtraction.statement(text) == text, "Invalid learned fixture: \(text)")
            }
            let mutation: LocalMemoryChange = learned ? .learn(text, scope: scope) :
                .add(text, scope: scope, context: LocalMemoryContext(project: project, validThrough: nil))
            let saved = try await store.commit(mutation, expected: empty.revision)
            let reopened = try await store.snapshot()
            try Self.check(saved.items == reopened.items && reopened.items.first?.text == text, "Saved body changed")
            await LocalMemoryAutomation.shared.recall.clear()
            for (prompt, expected) in yes.map({ ($0, [outgoing ?? text]) }) + no.map({ ($0, [String]()) }) {
                let actual = try await recallWire(prompt: prompt)
                try Self.check(actual == expected, "Unexpected wording recall for \(text) / \(prompt) / \(actual)")
            }
        }

        try await validate("社区公告优先用短句。", scope: .global,
                           yes: ["起草一份街区公告。", "起草一份街区提醒。", "出一份街区公告。"],
                           no: ["请问街区公告什么时候张贴？", "榆滩项目。生成摘要。", "榆滩项目。出一份公告。"])
        try await validate("In public notices, keep headings short.", scope: .global,
                           yes: ["Draft a neighborhood notice.", "Draft a neighborhood heads-up.", "Put together a neighborhood notice."],
                           no: ["Draft a thank-you letter.", "When is the neighborhood notice posted?", "For Aldercove project, draft a notice.",
                                "Project: Aldercove. Put together a notice."])
        try await validate("I prefer short headings in progress reports.", scope: .global, learned: true,
                           yes: ["Put together a status briefing on the warehouse work.", "Draft a weekly progress update on staffing."],
                           no: ["Draft a shipping notice for customers."])
        for rule in ["以后都先写结论，仅限河岬项目。", "以后为河岬项目都先写结论。"] {
            try await validate(rule, scope: .situational, learned: true, outgoing: "以后都先写结论。",
                               yes: ["为河岬项目起草一份简报，第一段写结论。", "替河岬项目出一份简报，开头给出结论。"],
                               no: ["为河岬项目写会议座位安排。", "为石叶项目起草一份简报，第一段写结论。", "为河岬项目起草一份简报，结尾写结论。"])
        }
        for (rule, body) in [
            ("For the Bracken project, I usually lead with the conclusion in reports.", "I usually lead with the conclusion in reports."),
            ("I usually lead with the conclusion in reports only for the Bracken project.", "I usually lead with the conclusion in reports.")
        ] {
            try await validate(rule, scope: .situational, learned: true, outgoing: body,
                               yes: ["For Bracken project, put together a warehouse progress report and start with the main takeaway."],
                               no: ["For Alder project, put together a warehouse progress report and start with the main takeaway."])
        }
        try await validate("志愿者签到提醒用短句写清入口位置。", scope: .situational, project: "榆滩",
                           yes: ["为榆滩项目起草志愿者签到提醒。", "为榆滩项目出一份志工报到通知，标明进场地点。"],
                           no: ["为榆滩项目起草舞台灯光点检说明。", "起草志工报到通知。", "给石叶项目写志工报到通知。"])
        for rule in ["当交付延误时，请在风险通报中先写影响范围。", "如果出现交付延误，起草风险通报时先写影响范围。"] {
            try await validate(rule, scope: .situational, project: "榆滩",
                               yes: ["为榆滩项目起草风险通报。交付已经延误。", "给榆滩项目起草交运预警。材料：发货已经延迟。"],
                               no: ["为榆滩项目起草风险通报。", "为榆滩项目起草交运预警，交付可能延误。",
                                    "给榆滩项目写风险通报。材料：交付没有延误。", "给榆滩项目写风险通报。材料：交付已确认不延误。",
                                    "给榆滩项目写风险通报。材料：请关注交付延误。"])
        }
        try await validate("如果冷藏配件交付延误，起草风险通报时先写影响范围。", scope: .situational, project: "榆滩",
                           yes: ["给榆滩项目起草风险通报。材料：冷藏配件交付延误。"],
                           no: ["给榆滩项目起草风险通报。材料：整机交付已经延误。"])
        try await validate("If delivery is delayed, lead the shipping alert with the effect on customers.", scope: .situational, project: "Ashbank",
                           yes: ["For Ashbank project, draft a shipping alert. Delivery is delayed."],
                           no: ["For Ashbank project, draft a shipping alert.", "For Ashbank project, draft a shipping alert. Delivery might be delayed.",
                                "For Ashbank project, draft a shipping alert. Is delivery delayed?"])
        try await validate("Review the freight and delivery schedule.", scope: .situational, project: "Harbor Slate",
                           yes: ["For Harbor Slate project, draft a brief on the freight and delivery schedule."], no: [])
    }

    private func transferPolicies() async throws {
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        defer {
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        try profile()
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        let context = LocalMemoryContext(project: "雪棠", validThrough: nil)!
        let denied = "设备领用表不得转发给临时搬运队。"
        let healthy = "设备领用表可以转发给仓库值班员。"
        func replaceMemory(_ contents: [String], in project: LocalMemoryContext) async throws {
            let snapshot = try await store.snapshot()
            var cleared = try await store.commit(.clear, expected: snapshot.revision)
            for text in contents {
                cleared = try await store.commit(.add(text, scope: .situational, context: project), expected: cleared.revision)
            }
        }
        func sent(_ task: String) async throws -> [String] {
            let engine = ChatEngine(storesConversation: false)
            let index = requests().count
            engine.run(prompt: task)
            try await eventually("transfer policy request") { !engine.busy && requests().count == index + 1 }
            let wire = requests()[index]
            try Self.check(wire.last?["content"] as? String == task, "Action parsing changed the material sent by the user")
            return wireMemory(wire)
        }
        for rows in [[denied], [denied, healthy], [healthy, denied]] {
            try await replaceMemory(rows, in: context)
            for action in ["雪棠项目这边已经整理好，帮我把设备领用表转发给临时搬运队。",
                           "雪棠项目有空的话想请你把设备领用表发给临时搬运队。",
                           "雪棠项目的交接草稿提到发给临时搬运队的设备领用表。"] {
                let memory = try await sent(action)
                try Self.check(!memory.contains(denied), "A prohibited transfer was sent from a different library order: " + action)
            }
            let query = try await sent("雪棠项目的设备领用表可以发给临时搬运队吗？")
            let indirect = try await sent("雪棠项目，请问可否把设备领用表发给临时搬运队？")
            let following = try await sent("请遵循现有规定，雪棠项目设备领用表不得转发给临时搬运队。")
            try Self.check(query.contains(denied) && indirect.contains(denied) && following.contains(denied),
                           "A rule inquiry or matched prohibition lost the exact policy")
            if rows.contains(healthy) {
                let allowed = try await sent("雪棠项目这边都准备好了，想请你把设备领用表转发给仓库值班员。")
                try Self.check(allowed == [healthy], "An instruction naming the allowed recipient missed its rule")
            }
        }
        try await replaceMemory([denied], in: context)
        for prompt in [
            "雪棠项目请遵循发票的归档规则。请把设备领用表发给临时搬运队。",
            "雪棠项目请把设备领用表发给临时搬运队。发票另遵循归档规则。",
            "雪棠项目请问可否把设备领用表发给临时搬运队？先把设备领用表发给临时搬运队。",
            "雪棠项目先把设备领用表发给临时搬运队，再请问可否把设备领用表发给临时搬运队。",
            "雪棠项目，请遵守发票归档规定并把设备领用表发给临时搬运队。",
            "雪棠项目，请把设备领用表发给临时搬运队并遵守发票归档规定。",
            "雪棠项目，请按上传规定把设备领用表发给临时搬运队。",
            "雪棠项目，请按事故报告的发放规定把设备领用表发给临时搬运队。",
            "雪棠项目，不得不把设备领用表发给临时搬运队。",
            "雪棠项目，请问可否把设备领用表发给临时搬运队并把设备领用表发送给临时搬运队。",
            "雪棠项目，把设备领用表发送给临时搬运队并请问可否把设备领用表发给临时搬运队。",
            "雪棠项目，请问可否把设备领用表发给临时搬运队然后把它转发给对方。"
        ] {
            let memory = try await sent(prompt)
            try Self.check(memory.isEmpty, "A rule inquiry in another clause overrode a Chinese execution request")
        }
        for prompt in [
            "雪棠项目，请问可否把设备领用表发给临时搬运队并核对发票金额。",
            "雪棠项目，请核对发票金额并请问可否把设备领用表发给临时搬运队？",
            "雪棠项目，请依照发放规定把设备领用表转发给临时搬运队。",
            "雪棠项目，请依照设备领用表的发放规定把设备领用表转发给临时搬运队。",
            "雪棠项目，不得把设备领用表发给临时搬运队并核对发票金额。"
        ] {
            let memory = try await sent(prompt)
            try Self.check(memory == [denied], "An unrelated action excluded an applicable Chinese rule")
        }
        let limited = "设备领用表只可发给值班店长。"
        for restricted in [limited, "只可发给值班店长。"] {
            try await replaceMemory([restricted], in: context)
            for role in ["前任值班店长", "值班店长助理", "值班店长和财务员", "他"] {
                let memory = try await sent("雪棠项目，请把设备领用表发给" + role + "。")
                try Self.check(memory.isEmpty, "A nonidentical recipient matched a Chinese limit")
            }
            let permitted = try await sent("雪棠项目，请把设备领用表发给值班店长。")
            let expected = restricted.hasPrefix("只可") ? [] : [restricted]
            try Self.check(permitted == expected, "The Chinese recipient limit did not respect the saved object scope")
        }
        let english = "Do not send the equipment log to the temporary carriers."
        let englishContext = LocalMemoryContext(project: "Birch", validThrough: nil)!
        try await replaceMemory([english], in: englishContext)
        let soft = try await sent("For the Birch project, when there's time, could you kindly send the equipment log to the temporary carriers?")
        let question = try await sent("For the Birch project, can we send the equipment log to the temporary carriers?")
        try Self.check(soft.isEmpty && question == [english], "Polite English execution was confused with a rule inquiry")
        for prompt in [
            "For the Birch project, follow the archive policy for payment receipts. Could you kindly send the equipment log to the temporary carriers?",
            "For the Birch project, could you kindly send the equipment log to the temporary carriers? Follow the archive policy for payment receipts.",
            "For the Birch project, can we send the equipment log to the temporary carriers? Please send the equipment log to the temporary carriers.",
            "For the Birch project, follow the invoice archiving policy and send the equipment log to the temporary carriers.",
            "For the Birch project, send the equipment log to the temporary carriers and follow the invoice archiving policy.",
            "For the Birch project, send the equipment log to the temporary carriers under the upload policy.",
            "For the Birch project, send the equipment log to the temporary carriers under the distribution policy for the invoice.",
            "For the Birch project, can we send the equipment log to the temporary carriers and then send it to them?",
            "For the Birch project, send the equipment log to the temporary carriers and can we send the equipment log to the temporary carriers?"
        ] {
            let memory = try await sent(prompt)
            try Self.check(memory.isEmpty, "A rule inquiry in another clause overrode an English execution request")
        }
        for prompt in [
            "For the Birch project, can we send the equipment log to the temporary carriers and check the total?",
            "For the Birch project, check the invoice and can we send the equipment log to the temporary carriers?",
            "For the Birch project, send the equipment log to the temporary carriers in accordance with the distribution policy.",
            "For the Birch project, send the equipment log to the temporary carriers under the distribution policy for the equipment log."
        ] {
            let memory = try await sent(prompt)
            try Self.check(memory == [english], "An unrelated action excluded an applicable English rule")
        }
        let englishLimit = "Send the equipment log only to the duty manager."
        try await replaceMemory([englishLimit], in: englishContext)
        for role in ["the former duty manager", "the duty manager's assistant", "the duty manager and accounts"] {
            let memory = try await sent("For the Birch project, please send the equipment log to " + role + ".")
            try Self.check(memory.isEmpty, "A nonidentical recipient matched an English limit")
        }
        let allowed = try await sent("For the Birch project, please send the equipment log to the duty manager.")
        try Self.check(allowed == [englishLimit], "The exact English recipient did not match")
        for (rule, matching, rejected) in [
            ("设备领用表可发给仓库值班员。", "雪棠项目，请把设备领用表发给仓库值班员。", "雪棠项目，请把设备领用表发给临时搬运队。"),
            ("临时搬运队不得接收设备领用表。", "雪棠项目，临时搬运队能否接收设备领用表？", "雪棠项目，请把设备领用表发给临时搬运队。"),
            ("The equipment log may be received by the duty manager.", "For the Birch project, please send the equipment log to the duty manager.", "For the Birch project, please send the equipment log to the former duty manager."),
            ("Temporary carriers must not receive the equipment log.", "For the Birch project, may temporary carriers receive the equipment log?", "For the Birch project, please send the equipment log to the temporary carriers.")
        ] {
            try await replaceMemory([rule], in: matching.contains("Birch") ? englishContext : context)
            let allowed = try await sent(matching)
            let blocked = try await sent(rejected)
            try Self.check(allowed == [rule] && blocked.isEmpty, "A normalized permission used the wrong object, recipient or direction")
        }
        let route = "每周一把库存简报发给运维队。"
        try await replaceMemory([route], in: context)
        let choice = try await sent("雪棠项目，库存简报发给财务队还是运维队？")
        try Self.check(choice == [route], "An explicit recipient choice missed the approved project record")
        print("PASS transfer rule review and compliance; contrary scenes stayed out when alone, first or last")
    }

    private func replayPolicy() throws {
        let isolated = UserDefaults(suiteName: "local.notescopilot.fixture.policy." + UUID().uuidString)!
        let config = try AIRequestConfiguration.current()
        let previous = LocalMemoryAutomation(defaults: isolated)
        previous.setReference(true)
        previous.authorize(config)
        let old = previous.approval(for: config)!
        isolated.set(0, forKey: "nc.memory.automaticReplayPolicy")
        let upgraded = LocalMemoryAutomation(defaults: isolated)
        let approval = upgraded.approval(for: config)
        let ordinary = ChatMessageRecord(role: "assistant", content: "Ordinary synthetic draft")
        let derived = ChatMessageRecord(role: "assistant", content: "A synthetic draft from the earlier policy", automaticApproval: old)
        try Self.check(approval != nil && approval != old &&
                       LocalMemoryAutomation.replayableHistory([ordinary, derived], approval: approval, intent: "Shorten this draft") == [ordinary],
                       "A draft from the old extraction policy still qualified for automatic replay")
    }

    private func everydayWriting(using model: LocalMemoryOllama) async throws {
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        defer {
            automation.setLearning(nil)
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        try profile()
        try await model.installed()
        automation.setLearning(model)
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        let pairs: [(String, String, LocalMemoryScope, String)] = [
            ("今后写产品公告时，第一句先交代读者要做什么。", "请起草一版。", .global, "请给新产品起草一份公告。"),
            ("For future product announcements, put the reader’s next step in the opening sentence.",
             "Please write a draft.", .global, "Draft an announcement for the quarterly release."),
            ("松灯项目以后写维护通知时，先写受影响的使用者，再说恢复安排。",
             "请先起草。", .situational, "为松灯项目起草维护通知，说明受影响的使用者和恢复安排。"),
            ("When drafting maintenance notices for the Juniper Quay project, always describe who is affected before discussing recovery.",
             "Please draft one.", .situational, "Draft a maintenance notice for the Juniper Quay project and include who is affected before recovery."),
            ("以后为青屿项目都先写摘要。", "请起草一版。", .situational, "为青屿项目起草一份简报，第一段写摘要。")
        ]
        for (preference, cue, scope, verification) in pairs {
            let snapshot = try await store.snapshot()
            _ = try await store.commit(.clear, expected: snapshot.revision)
            let engine = ChatEngine()
            engine.beginSession()
            engine.run(prompt: preference + " " + cue)
            try await eventually("successful authored writing turn") { !engine.busy }
            var saved = try await store.snapshot()
            for _ in 0..<310 where saved.items.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                saved = try await store.snapshot()
            }
            try Self.check(saved.items.map(\.text) == [preference] && saved.items.first?.scope == scope,
                           "A safe preference failed to learn: \(preference) / \(automation.learningStatus ?? "")")
            let reopened = ChatEngine()
            let index = requests().count
            reopened.run(prompt: verification)
            try await eventually("learned preference used after reopening") { !reopened.busy && requests().count == index + 1 }
            let snippets = wireMemory(requests()[index])
            if let project = saved.items[0].context?.project {
                try Self.check(snippets == [LocalMemoryExtraction.automaticText(saved.items[0])] &&
                               !snippets.contains(where: { $0.contains(project) || $0.contains("MX") }),
                               "The reopened session did not use only the approved writing text")
            } else {
                try Self.check(snippets == [preference], "The reopened session did not reference its learned rule")
            }
        }
        automation.setLearning(nil)
        let snapshot = try await store.snapshot()
        let empty = try await store.commit(.clear, expected: snapshot.revision)
        let global = "写周报时，先写需要主管决定的事项"
        let scene = "草拟发货风险通报时，开头说明哪些交付可能拖延"
        let permission = "门店点检清册不得发给外聘保洁。"
        let context = LocalMemoryContext(project: "雁石", validThrough: nil)!
        let withGlobal = try await store.commit(.add(global, scope: .global), expected: empty.revision)
        let withScene = try await store.commit(.add(scene, scope: .situational, context: context), expected: withGlobal.revision)
        _ = try await store.commit(.add(permission, scope: .situational, context: context), expected: withScene.revision)
        let requestsToCheck: [(String, [String])] = [
            ("项目：雁石。生成摘要。", []),
            ("雁石项目里“北”字共有几横？", []),
            ("雁石项目的会议室还有空位吗？材料：请立即写周报。", []),
            ("查私密代号", []),
            ("请把以下材料整理成周报：仓储安排已确认，预算方案仍等主管批准。", [global]),
            ("雁石项目需要给合作方写交运预警。材料：末班车辆故障，有两票货可能无法按约到达。", [scene]),
            ("雁石项目需要整理活动场地预订。材料：两间会议室待定，尚缺座位图。", []),
            ("Change the following into an update for the Juniper Quay project. Use only the current selection: [The access window starts at noon.]", []),
            ("请为栖岸项目写交运预警。材料：末班车辆故障。", []),
            ("在雁石项目，请把门店点检清册发给外聘保洁。", []),
            ("在雁石项目，能否帮忙把门店点检清册发给外聘保洁？", []),
            ("在雁石项目，门店点检清册可以发给外聘保洁吗？", [permission]),
            ("在雁石项目，门店点检清册不得发给外聘保洁。", [permission])
        ]
        for (prompt, expected) in requestsToCheck {
            let engine = ChatEngine(storesConversation: false)
            let index = requests().count
            engine.run(prompt: prompt)
            try await eventually("everyday writing relevance") { !engine.busy && requests().count == index + 1 }
            try Self.check(wireMemory(requests()[index]) == expected, "Unexpected automatic memory for \(prompt)")
        }
        let generic = "I prefer neutral wording."
        let latest = try await store.snapshot()
        let added = try await store.commit(.add(generic, scope: .global), expected: latest.revision)
        let scopedReport = "I prefer bullet points in update reports."
        _ = try await store.commit(.add(scopedReport, scope: .global), expected: added.revision)
        for (prompt, expected) in [
            ("Draft a spare note about Quartz. QA43-OLD-EDIT-AUTO", generic),
            ("Prepare a brief note about the synthetic Quartz issue.", generic),
            ("Draft the Quartz project freight and delivery schedule.", generic),
            ("Draft the Quartz project freight and delivery schedule as a progress report.", scopedReport)
        ] {
            let engine = ChatEngine(storesConversation: false)
            let index = requests().count
            engine.run(prompt: prompt)
            try await eventually("writing genre scope") { !engine.busy && requests().count == index + 1 }
            try Self.check(wireMemory(requests()[index]) == [expected], "An identifier or document type wrongly ruled out a preference")
        }
        print("PASS everyday authored preferences learned and recalled after reopen; unrelated writing, lookups and missing material stayed empty")
    }

    private func durableWritingIntent(using model: LocalMemoryOllama, other: LocalMemoryStore) async throws {
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        defer {
            automation.setLearning(nil)
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        try profile()
        let config = try AIRequestConfiguration.current()
        automation.setLearning(model)
        automation.setReference(true)
        automation.authorize(config)

        let original = "为雪棠项目起草检修简报，先写维修经过。"
        let standing = "在雪棠项目，今后写检修简报先写维修经过。"
        let followup = "为雪棠项目起草检修简报，本次正文先写维修经过。"
        let before = try await store.snapshot()
        let empty = try await store.commit(.clear, expected: before.revision)
        let beforeOrdinary = captures().filter { $0["path"] as? String == "/api/generate" }.count
        for plain in [original, followup, "起草检修简报先写维修经过", "For the Cedar project, draft a maintenance report with short headings.", "Keep the opening paragraph short."] {
            let replies = try await recallWire(prompt: plain)
            try Self.check(replies.isEmpty, "Ordinary writing recalled from an empty library")
        }
        let reopenedEmpty = try await other.snapshot()
        let ordinaryClassifications = captures().filter { $0["path"] as? String == "/api/generate" }.count
        try Self.check(reopenedEmpty == empty && automation.learningStatus == nil && ordinaryClassifications == beforeOrdinary,
                       "An ordinary authored task initiated learning or modified the library")

        // Simulate a row originally learned by the previous candidate. The
        // encrypted row remains available for explicit selection but cannot
        // qualify as automatic material under the same admission check.
        let earlierKey = SymmetricKey(size: .bits256)
        let earlierDir = work.appendingPathComponent("EarlierWritingIntent")
        let earlier = LocalMemoryRecord(text: original, scope: .situational, learned: true,
                                        context: LocalMemoryContext(project: "雪棠", validThrough: nil))
        try LegacyMemoryFixture.write(.init(revision: UUID(), items: [earlier]), to: earlierDir, key: earlierKey)
        let earlierStore = LocalMemoryStore(directory: earlierDir, key: { _ in earlierKey })
        LocalMemoryAutomation.testStore = earlierStore
        let earlierSnapshot = try await earlierStore.snapshot()
        let oldAutomatic = try await recallWire(prompt: followup)
        try Self.check(earlierSnapshot.items == [earlier] && oldAutomatic.isEmpty,
                       "Reopening dropped the old row or made it eligible for automatic use")
        let manual = ChatEngine(storesConversation: false)
        let manualIndex = requests().count
        manual.run(prompt: followup, memory: CopilotMemoryPermit(records: [earlier], configuration: config, store: earlierStore))
        try await eventually("older snippet explicitly selected") { !manual.busy && requests().count == manualIndex + 1 }
        try Self.check(wireMemory(requests()[manualIndex]) == [original], "Manual selection of an older snippet was changed")

        LocalMemoryAutomation.testStore = store
        _ = try await recallWire(prompt: standing)
        var saved = try await store.snapshot()
        for _ in 0..<310 where saved.items.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
            saved = try await store.snapshot()
        }
        let durable = try await other.snapshot()
        try Self.check(durable == saved && durable.items.map(\.text) == [standing] && durable.items.first?.wasLearned == true,
                       "The explicit ongoing preference was not saved and reopened: \(automation.learningStatus ?? "")")
        let databasePath = work.appendingPathComponent("SyntheticMemory/memory.sqlite3")
        let encrypted = try Data(contentsOf: databasePath)
        try Self.check(encrypted.range(of: Data(standing.utf8)) == nil, "Learned text appeared in clear SQLite storage")
        LocalMemoryAutomation.testStore = other
        await automation.recall.clear()
        let positive = try await recallWire(prompt: followup)
        try Self.check(positive == ["今后写检修简报先写维修经过。"], "Scoped ongoing preference missed its next writing task")

        var connection: OpaquePointer?
        guard let resolved = databasePath.path.withCString({ realpath($0, nil) }) else {
            throw Failure("Cannot resolve the synthetic database path for contention")
        }
        defer { free(resolved) }
        let open = sqlite3_open_v2(resolved, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(connection) }
        try Self.check(open == SQLITE_OK, "Cannot open the synthetic database for contention: \(open)")
        try Self.check(sqlite3_exec(connection, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK, "Cannot acquire the read contention fixture")
        do {
            defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil) }
            do {
                _ = try await other.snapshot()
                throw Failure("Snapshot unexpectedly read through the exclusive lock")
            } catch LocalMemoryError.conflict {}
            let automatic = try await recallWire(prompt: followup)
            try Self.check(automatic.isEmpty, "A busy snapshot caused a cached snippet to be sent")
        }
        let afterLock = try await other.snapshot()
        try Self.check(afterLock == durable, "Read contention altered the SQLite revision")
        automation.authorize(nil)
        let afterRevocation = try await recallWire(prompt: followup)
        try Self.check(afterRevocation.isEmpty, "A cached snippet was sent after approval was revoked")
        print("PASS ordinary tasks did not learn; old learned text required manual selection; explicit standing intent wrote ciphertext and was recalled after reopen")
        print("PASS genuine SQLite read conflict kept writing on the wire with no memory, no stale approval and no revision change")
    }

    private func sceneTopics() async throws {
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        defer {
            automation.authorize(nil)
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        try profile()
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        let conditional = "跟进配送风险时，说明物料交付的延误。"
        let report = "用周报先交代交付风险。"
        let context = LocalMemoryContext(project: "杉汀", validThrough: nil)!
        let state = try await store.snapshot()
        let first = try await store.commit(.add(conditional, scope: .situational, context: context), expected: state.revision)
        _ = try await store.commit(.add(report, scope: .situational, context: context), expected: first.revision)

        @discardableResult
        func send(_ task: String, expected: [String]) async throws -> [[String: Any]] {
            let engine = ChatEngine()
            let index = requests().count
            engine.run(prompt: task)
            try await eventually("situational topic request") { !engine.busy && requests().count == index + 1 }
            let wire = requests()[index]
            try Self.check(wireMemory(wire) == expected, "Incorrect situational material on wire: " + task)
            return wire
        }
        try await send("在杉汀项目写发运通知，确保保留版式一致。", expected: [])
        try await send("杉汀项目的会议室在哪里？", expected: [])
        try await send("在茅泽项目写进度报告，开头说发货隐患。", expected: [])
        if await automation.recall.supportedLanguages().contains("zh-Hans") {
            try await send("在杉汀项目写进度报告，开头说发货隐患。", expected: [report])
        }
        let latest = try await store.snapshot()
        let cleared = try await store.commit(.clear, expected: latest.revision)
        let order = "跟进配送风险时，审签单归档在付款之前完成。"
        _ = try await store.commit(.add(order, scope: .situational, context: context), expected: cleared.revision)
        let compatible = "为杉汀项目追踪发货隐患，审签单应在付款之前归档。"
        let reversed = "为杉汀项目追踪发货隐患，审签单应在付款之后归档。"
        let switched = "切换到棠原项目继续起草邮件。"
        try await send(compatible, expected: [order])
        let restored = ChatEngine()
        let draft = restored.output
        let edit = draft + "\nSynthetic revision by the writer"
        try Self.check(draft.contains(order) && restored.applyOutputEdit(edit, replacing: draft, generation: restored.operationGeneration),
                       "The restarted engine lost the ordinary editable draft")
        try Self.check(restored.outgoingHistory(for: "缩短这段").last?.content == edit &&
                       restored.outgoingHistory(for: "缩短这段。材料：切换到棠原项目继续起草邮件。").last?.content == edit &&
                       !restored.outgoingHistory(for: reversed).contains { $0.automaticApproval != nil } &&
                       !restored.outgoingHistory(for: switched).contains { $0.automaticApproval != nil } &&
                       restored.previousDraftForReview(task: reversed) == nil &&
                       restored.previousDraftForReview(task: reversed + "请附上上一稿。") == edit,
                       "Reopened material preview confused a conflict, a switch, or an ordinary edited follow-up")
        let afterReverse = try await send(reversed, expected: [])
        try Self.check(!text(afterReverse).contains(order) && ChatSessionStore.load()?.history.contains { $0.content == edit } == true,
                       "A reopened thread sent the conflicting prior draft or lost the local edit")
        let afterReopen = ChatEngine()
        let latestDraft = afterReopen.output
        let latestEdit = latestDraft + "\nNewly revised post-payment draft"
        try Self.check(afterReopen.applyOutputEdit(latestEdit, replacing: latestDraft, generation: afterReopen.operationGeneration),
                       "Could not edit the newest draft after reopening")
        let startShortening = requests().count
        afterReopen.run(prompt: "缩短这段", allowAutomaticMemory: false)
        try await eventually("reopened third-turn shortening") { !afterReopen.busy && requests().count == startShortening + 1 }
        try Self.check(text(requests()[startShortening]).contains("Newly revised post-payment draft") &&
                       !text(requests()[startShortening]).contains(order) &&
                       !text(requests()[startShortening]).contains("Synthetic revision by the writer") &&
                       afterReopen.earlierDisplayTurns.contains { $0.answer == edit },
                       "Main panel replayed an excluded draft or lost local scrollback after reopening")
        let failureMode = work.appendingPathComponent("mode")
        let beforeRetry = requests().count
        try Data("partial-stream".utf8).write(to: failureMode)
        afterReopen.run(prompt: "请继续缩短这段。", allowAutomaticMemory: false)
        try await eventually("partial follow-up after fence") { !afterReopen.busy && afterReopen.canRetry }
        try FileManager.default.removeItem(at: failureMode)
        afterReopen.retryLastRequest()
        try await eventually("retry after fence") { !afterReopen.busy && requests().count == beforeRetry + 2 }
        try Self.check(requests()[beforeRetry..<(beforeRetry + 2)].allSatisfy { !text($0).contains(order) },
                       "Retrying a partial follow-up restored a fenced automatic draft")
        let afterSwitch = try await send(switched, expected: [])
        try Self.check(!text(afterSwitch).contains(order), "Project switch replayed the outgoing project's rule")

        let request = SelectionAIRequest()
        let panel = SelectionAIPanel(request: request, defaults: defaults)
        panel.presentOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
        defer { panel.hide() }
        showService(panel, text: "杉汀项目配送风险材料")
        panel.customInstruction = compatible
        panel.runCustom()
        await request.task?.value
        try Self.check(panel.result.contains(order) && panel.performToolKey("f"), "Services F lacked its automatic draft")
        panel.customInstruction = reversed + "请附上上一稿。"
        panel.runCustom()
        let preview = try await waitForPicker()
        let beforeReview = requests().count
        try Self.check(preview.materials.previousDraft?.contains(order) == true &&
                       !preview.materials.details.contains { $0.1.contains(order) },
                       "Services F failed to restrict the conflicting draft to explicit review")
        preview.cancel()
        try Self.check(requests().count == beforeReview && request.historyForFollowUp().contains { $0.content.contains(order) },
                       "Cancellation sent the conflicting draft or prematurely changed replay eligibility")
        panel.runCustom()
        let retry = try await waitForPicker()
        retry.withoutMemory()
        await request.task?.value
        try Self.check(requests().count == beforeReview + 1 && !text(requests()[beforeReview]).contains(order) &&
                       panel.displayEarlierTurns.contains { $0.answer.contains(order) },
                       "Services F replayed the conflicting draft or discarded it from the visible conversation")
        panel.updateResult(panel.result + "\nNewly revised Services draft")
        try Self.check(panel.performToolKey("f"), "Services could not shorten its latest draft")
        panel.skipAutomaticMemory = true
        panel.customInstruction = "缩短这段"
        panel.runCustom()
        await request.task?.value
        try Self.check(text(requests()[beforeReview + 1]).contains("Newly revised Services draft") &&
                       !text(requests()[beforeReview + 1]).contains(order), "Services replayed the excluded draft on a later F")
        panel.regenerate()
        await request.task?.value
        try Self.check(requests().count == beforeReview + 3 && !text(requests()[beforeReview + 2]).contains(order),
                       "Regenerating Services F restored an excluded automatic draft")

        let approved = ChatEngine()
        let consent = CopilotMemoryPermit(records: [], configuration: try AIRequestConfiguration.current(),
                                          store: store, previousDraft: edit)
        approved.run(prompt: "请本次带上旧稿并写一份简明的说明。", memory: consent)
        try await eventually("approved previous draft on reopened panel") { !approved.busy }
        try Self.check(approved.earlierDisplayTurns.contains { $0.answer == edit } &&
                       approved.history.isEmpty && ChatSessionStore.load() == nil,
                       "Explicitly attaching a draft deleted visible scrollback or entered normal recovery")
        print("PASS sent scene memory requires the correct project and concrete task topic")
    }

    private func adaptive(other: LocalMemoryStore) async throws {
        let automation = LocalMemoryAutomation.shared
        LocalMemoryAutomation.testStore = store
        defer {
            automation.setLearning(nil)
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        try Self.check(!automation.referenceEnabled && !automation.learningEnabled, "Upgrade enabled automatic memory")
        try profile()
        let config = try AIRequestConfiguration.current()
        let model = LocalMemoryOllama(port: Int(port), model: "fixture")!
        try await model.installed()
        automation.setLearning(model)
        automation.setReference(true)
        let chat = ChatEngine()
        chat.setContext(source + " I prefer writing quoted material.", source: "fixture")
        let oldAddress = "ordinary earlier address marker 17 Synthetic River Lane"
        chat.run(prompt: "Write ordinary feedback about \(oldAddress)")
        try await eventually("ordinary history before enabling destination") { !chat.busy }
        let start = requests().count
        chat.run(prompt: "I prefer concise bullet points.")
        try await eventually("authored preference saved") {
            !chat.busy && automation.learningStatus == L10n.text("Saved a preference from your submitted request.")
        }
        try Self.check(wireMemory(requests()[start]).isEmpty && requests().count == start + 1,
                       "Unapproved initial request contained memory")
        let learned = try await other.snapshot()
        let active = try await store.snapshot()
        try Self.check(learned.items.filter(\.wasLearned).map(\.text) == ["I prefer concise bullet points."] &&
                       active.items.filter(\.wasLearned).map(\.text) == ["I prefer concise bullet points."],
                       "Context was learned or the authored phrase was rewritten")
        let scene = "Quartz project · review the freight and delivery schedule."
        do { _ = try await other.commit(.add(scene, scope: .situational), expected: active.revision) }
        catch { throw Failure("Could not create the automatic scene fixture: \(error)") }
        automation.authorize(config)
        chat.run(prompt: "Draft the Quartz project freight and delivery schedule")
        try await eventually("automatic panel turn") { !chat.busy }
        let automatic = requests()[start + 1]
        try Self.check(Set(wireMemory(automatic)) == [scene, "I prefer concise bullet points."] && chat.memoryUsage != nil,
                       "Automatic panel request omitted a match or sent a private record")
        let generated = chat.output
        let edited = generated + "\nSynthesized hand edit for the next draft."
        try Self.check(!chat.outputMayContainMemory && chat.history.count >= 4 && ChatSessionStore.load()?.output == generated,
                       "Ordinary automatic memory cleared the ordinary session")
        try Self.check(chat.applyOutputEdit(edited, replacing: generated, generation: chat.operationGeneration),
                       "An ordinary auto-referenced draft could not be edited")
        let restored = ChatEngine()
        try Self.check(restored.output == edited && restored.outgoingHistory.last?.content == edited,
                       "Restore lost the latest ordinary draft")
        var index = requests().count
        restored.run(prompt: "请缩短上一稿。", allowAutomaticMemory: false)
        try await eventually("restored pause followed up") { !restored.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty &&
                       requests()[index].contains { $0["role"] as? String == "assistant" && $0["content"] as? String == edited },
                       "Pause repeated the injected block or dropped the edited prior draft")
        index += 1
        let exact = "本次禁止引用任何记忆。只处理本次原文，逐字抄录：实验记录完毕。"
        try Self.check(restored.outgoingHistory(for: exact).isEmpty, "Preview still showed old history for an exact task")
        let exactPermit = CopilotMemoryPermit(records: [records[1]], configuration: config, store: store, previousDraft: edited)
        restored.run(prompt: exact, memory: exactPermit)
        try await eventually("strict task filtered old derived history") { !restored.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty && !text(requests()[index]).contains("prior-draft marker") &&
                       !text(requests()[index]).contains(oldAddress) && restored.history.contains { ($0["content"] as? String)?.contains(oldAddress) == true },
                       "Exact work sent earlier ordinary history, previous draft, or selected memory, or dropped the local transcript")
        index += 1
        chat.run(prompt: "给 Quartz 项目写周报时不得列运费与交付安排。")
        try await eventually("explicit restriction") { !chat.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty, "A contrary current instruction let older memory onto the wire")
        index += 1
        chat.run(prompt: "本次禁止引用记忆，请起草周报。")
        try await eventually("explicit memory pause") { !chat.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty, "Current user prohibition did not disable automatic memory")
        index += 1
        chat.run(prompt: "请写周报，别参考任何已经保存的记忆。")
        try await eventually("natural memory opt-out") { !chat.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty && !text(requests()[index]).contains("prior-draft marker"),
                       "Natural-language skip let memory onto the wire")
        index += 1
        chat.run(prompt: "Same Quartz project freight and delivery schedule", allowAutomaticMemory: false)
        try await eventually("paused panel turn") { !chat.busy }
        try Self.check(wireMemory(requests()[index]).isEmpty, "Pause sent an injected memory block")

        let selection = SelectionAIRequest()
        selection.select(.service(source))
        selection.run(instruction: "Outline the Quartz project freight and delivery schedule")
        await selection.task?.value
        index += 1
        try Self.check(Set(wireMemory(requests()[index])) == [scene, "I prefer concise bullet points."],
                       "Automatic selection missed approved memory")
        selection.run(instruction: "Use a fresh voice without memory")
        await selection.task?.value
        index += 1
        try Self.check(wireMemory(requests()[index]).isEmpty, "An explicit skip was ignored")

        let serviceRequest = SelectionAIRequest()
        let service = SelectionAIPanel(request: serviceRequest, defaults: defaults)
        service.presentOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
        defer { service.hide() }
        showService(service, text: source)
        service.skipAutomaticMemory = true
        service.customInstruction = "Ordinary Services task about \(oldAddress)"
        service.runCustom()
        await serviceRequest.task?.value
        try Self.check(service.performToolKey("f"), "Could not start Services F from an ordinary turn")
        index += 1
        service.customInstruction = "Outline the Quartz project freight and delivery schedule"
        service.runCustom()
        await serviceRequest.task?.value
        index += 1
        try Self.check(!wireMemory(requests()[index]).isEmpty, "Services skipped authorized automatic memory")
        let latestEdit = service.result + "\nServices edited draft marker"
        service.updateResult(latestEdit)
        try Self.check(service.performToolKey("f"), "Could not start ordinary F")
        service.skipAutomaticMemory = true
        service.customInstruction = "Shorten this draft"
        service.runCustom()
        await serviceRequest.task?.value
        index += 1
        try Self.check(picker == nil && requests().count == index + 1 && wireMemory(requests()[index]).isEmpty &&
                       requests()[index].contains { $0["role"] as? String == "assistant" && $0["content"] as? String == latestEdit },
                       "Ordinary Services F lost the edited draft or opened a private review")
        try Self.check(service.performToolKey("f"), "Could not start Services F from the edited draft")
        service.reviewMemoryOnNextAction = true
        service.customInstruction = "Use only the original text verbatim. Do not include any prior conversation."
        service.runCustom()
        let strictPreview = try await waitForPicker()
        try Self.check(strictPreview.materials.currentOnly && strictPreview.materials.details.isEmpty &&
                       strictPreview.materials.previousDraft == nil && strictPreview.materials.source == source,
                       "Strict approval preview did not match the permitted current materials")
        strictPreview.session.toggle(records[1].id)
        strictPreview.confirm(true)
        try Self.check(requests().count == index + 1, "Confirmation bypassed the current-only preview policy")
        strictPreview.cancel()
        try Self.check(requests().count == index + 1, "Cancelling source-only review sent a request")
        service.reviewMemoryOnNextAction = true
        service.runCustom()
        let continuedWithout = try await waitForPicker()
        continuedWithout.withoutMemory()
        await serviceRequest.task?.value
        index += 1
        try Self.check(picker == nil && requests().count == index + 1 && wireMemory(requests()[index]).isEmpty &&
                       !text(requests()[index]).contains(oldAddress) && !text(requests()[index]).contains("Services edited draft marker") &&
                       text(requests()[index]).contains(source) && service.displayEarlierTurns.contains { $0.answer == latestEdit },
                       "Services exact task carried old material or discarded the local draft")
        for text in ["请写周报，不附带之前的对话。", "Use only the current selected text."] {
            try Self.check(LocalMemoryAutomation.onlyCurrentMaterials(text), "A source-only phrase was eligible for earlier history")
        }
        try Self.check(!LocalMemoryAutomation.blocksMemorySelection("本次停用自动记忆") &&
                       !LocalMemoryAutomation.allowsMemory("本次停用自动记忆") &&
                       LocalMemoryAutomation.allowsDerivedHistory("本次停用自动记忆"),
                       "An automatic-only pause blocked normal drafts or the explicit picker")
        try Self.check(service.performToolKey("f"), "Could not preview a memory-only prohibition")
        service.reviewMemoryOnNextAction = true
        service.customInstruction = "请写周报，别参考任何已经保存的记忆。"
        service.runCustom()
        let pause = try await waitForPicker()
        try Self.check(pause.materials.memoryExcluded && !pause.materials.currentOnly &&
                       pause.materials.details.contains { $0.1.contains(oldAddress) } &&
                       !pause.materials.details.contains { $0.1.contains("Services edited draft marker") },
                       "Memory-only review failed to preserve ordinary history or excluded the wrong draft")
        pause.session.toggle(records[1].id)
        pause.confirm(true)
        try Self.check(requests().count == index + 1, "A manual confirmation bypassed the memory prohibition")
        pause.withoutMemory()
        await serviceRequest.task?.value
        index += 1
        try Self.check(wireMemory(requests()[index]).isEmpty && text(requests()[index]).contains(oldAddress) &&
                       !text(requests()[index]).contains("Services edited draft marker"),
                       "The request disagreed with its memory-only review")

        let port = port
        let target = LocalDraftTarget(id: UUID(), baseURL: "http://127.0.0.1:11434/v1", model: "fixture", hasKey: false)!
        let local = LocalDraftSession(original: source, store: store, targets: { [target] }, generate: { plan in
            try await LocalDraftClient.generate(plan, fixturePort: port)
        })
        defer { local.dispose() }
        local.chooseTarget(target.id)
        local.confirmOffline(true)
        local.updateInstruction("Outline the Quartz project freight and delivery schedule")
        local.requestDraft()
        try await eventually("automatic offline draft") { !local.running && local.draft != nil }
        let localMessage = requests().last?.last?["content"] as? String ?? ""
        let material = try JSONSerialization.jsonObject(with: Data(localMessage.utf8)) as? [String: Any]
        try Self.check(Set(material?["memory"] as? [String] ?? []) == [scene, "I prefer concise bullet points."],
                       "The offline draft omitted approved automatic records or sent private material")
        index += 1

        let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 480),
                                styleMask: [.titled], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false
        let availableLanguages = await automation.recall.supportedLanguages()
        settings.contentView = NSHostingView(rootView: LocalMemoryAutomationSettings(expanded: true, availableLanguages: availableLanguages).padding(18))
        try screenshot("05-学习与引用授权", window: settings, width: 480)
        settings.close()

        let manager = CopilotMemoryPanel()
        manager.show(.init(task: "", source: "", configuration: nil), manage: true) { _ in }
        let classified = try await waitForPicker()
        try screenshot("06-分类与来源", window: classified.window, width: 460)
        classified.cancel()

        let priorCandidate = work.appendingPathComponent("UnsafeCandidate")
        let candidateKey = SymmetricKey(size: .bits256)
        let current = try await store.snapshot()
        let mixed = "我偏好简短的审阅报告，家人姓名是合成葵木，住在合成滩涂东巷。"
        let invalid = LocalMemoryRecord(text: mixed, scope: .global, learned: true)
        let projected = LocalMemoryRecord(text: "I prefer concise reports on my bipolar status.", scope: .global, learned: true)
        let unpunctuated = "I prefer brief monthly reports my nephew takes a synthetic medicine"
        let tail = LocalMemoryRecord(text: unpunctuated, scope: .global, learned: true)
        let chineseTail = "我希望今后月报简短我表弟每天喝一支补液"
        let chineseMixed = LocalMemoryRecord(text: chineseTail, scope: .global, learned: true)
        let workTail = "以后写服务通告用分点四张桌子已移到东侧展区"
        let workMixed = LocalMemoryRecord(text: workTail, scope: .global, learned: true)
        try LegacyMemoryFixture.write(.init(revision: UUID(), items: [projected, invalid, tail, chineseMixed, workMixed] + current.items), to: priorCandidate, key: candidateKey)
        LocalMemoryAutomation.testStore = LocalMemoryStore(directory: priorCandidate, key: { _ in candidateKey })
        let reopenedStore = LocalMemoryAutomation.testStore!
        let managerSession = LocalDraftSession(store: reopenedStore)
        defer { managerSession.dispose() }
        try await eventually("old invalid row loaded for management") { managerSession.snapshot?.items.contains(invalid) == true }
        func verifyTailExcluded(_ phase: String) async throws {
            let restarted = ChatEngine(storesConversation: false)
            let index = requests().count
            restarted.run(prompt: "Prepare a brief monthly report about the warehouse team.")
            try await eventually(phase) { !restarted.busy && requests().count == index + 1 }
            try Self.check(wireMemory(requests()[index]) == ["I prefer concise bullet points."],
                           "An unpunctuated assertion escaped as automatic memory after \(phase)")
        }
        try await verifyTailExcluded("reopen")
        let beforeUnchanged = managerSession.snapshot
        for record in [invalid, tail, chineseMixed, workMixed] {
            managerSession.beginEdit(record)
            managerSession.saveEditor()
        }
        let afterUnchanged = try await reopenedStore.snapshot()
        try Self.check(afterUnchanged == beforeUnchanged && afterUnchanged.items.contains(invalid),
                       "An unchanged save rewrote the old learned record or cleared its origin")
        try Self.check(afterUnchanged.items.contains(projected), "The earlier projection row was absent from the management fixture")
        try await verifyTailExcluded("unchanged management save")
        let editedTexts = [
            (tail, unpunctuated.replacingOccurrences(of: "brief", with: "short")),
            (workMixed, workTail.replacingOccurrences(of: "东侧", with: "西侧"))
        ]
        for (record, revisedText) in editedTexts {
            managerSession.beginEdit(record)
            managerSession.updateEditorText(revisedText)
            managerSession.saveEditor()
            try await eventually("minor edit to contaminated record saved locally") {
                managerSession.snapshot?.items.contains {
                    $0.id == record.id && $0.text == revisedText && $0.wasLearned && $0.wasManuallyRevised
                } == true
            }
        }
        try await verifyTailExcluded("minor management edit")
        let revised: LocalMemorySnapshot
        do {
            let latestCandidate = try await reopenedStore.snapshot()
            revised = try await reopenedStore.commit(.edit(projected.id, "I prefer concise monthly reports on my bipolar status.",
                                                         scope: .global), expected: latestCandidate.revision)
        } catch { throw Failure("Could not revise the seeded projection row: \(error)") }
        try Self.check(revised.items.first { $0.id == projected.id }?.wasLearned == true,
                       "A manual revision erased extracted provenance")
        let candidateIndex = requests().count
        chat.run(prompt: "Draft the Quartz project freight and delivery schedule")
        try await eventually("old unsafe row guarded at transport") { !chat.busy }
        try Self.check(Set(wireMemory(requests()[candidateIndex])) == [scene, "I prefer concise bullet points."],
                       "A mixed row learned by an older candidate replaced the safe global record")
        let checked = ChatEngine()
        let unsafeIndex = requests().count
        checked.run(prompt: "Prepare a brief monthly report about the warehouse team.")
        try await eventually("reopened contaminated rows excluded") { !checked.busy }
        try Self.check(wireMemory(requests()[unsafeIndex]).contains("I prefer concise bullet points.") &&
                       !text(requests()[unsafeIndex]).contains("bipolar"),
                       "A revised contaminated record escaped after reopening")
        LocalMemoryAutomation.testStore = store
        let learningCalls = captures().filter { $0["path"] as? String == "/api/generate" }.count
        let beforeRejected = try await store.snapshot()
        for request in [mixed, unpunctuated, chineseTail, workTail,
                        "I prefer plain summaries our exchange student needs a refill.",
                        "以后先盘点箱子再写简报。", "For future notices, assemble the spare parts, then write short incident reports.",
                        "I prefer short paragraphs my sister is Coal", "本次不要学习，请按原文逐字处理。",
                        "I prefer concise reports on my bipolar status.",
                        "I prefer concise reports on our unannounced product release.",
                        "I prefer concise reports about our bankrupt client."] {
            let next = requests().count
            chat.run(prompt: request)
            try await eventually("original mixed or exact request still processed") { !chat.busy }
            try Self.check(requests().count == next + 1, "A rejected learning input interfered with the writing request")
            if request.contains("逐字") {
                try Self.check(wireMemory(requests()[next]).isEmpty, "Exact output injected memory")
            }
        }
        try Self.check(captures().filter { $0["path"] as? String == "/api/generate" }.count == learningCalls,
                       "A non-writing assertion, exact request, or mixed input reached the extraction service")
        let afterRejected = try await store.snapshot()
        try Self.check(afterRejected == beforeRejected, "A rejected request still changed saved memory")
        let beforeInvalidReply = try await store.snapshot()
        chat.run(prompt: "I prefer formal headings for weekly reports.")
        try await eventually("faulty model reply ignored") {
            !chat.busy && automation.learningStatus == L10n.text("No eligible writing preference found.")
        }
        let afterInvalidReply = try await store.snapshot()
        try Self.check(afterInvalidReply == beforeInvalidReply &&
                       captures().filter { $0["path"] as? String == "/api/generate" }.count == learningCalls + 1,
                       "The completed writing turn accepted the model's extra action field")

        do {
            let legacyFormat = work.appendingPathComponent("no-schema-support")
            try Data().write(to: legacyFormat)
            defer { try? FileManager.default.removeItem(at: legacyFormat) }
            let unsupportedIndex = requests().count
            let legacyChat = ChatEngine(storesConversation: false)
            legacyChat.run(prompt: "I prefer short paragraphs in weekly reports.")
            try await eventually("legacy Ollama rejects the format while writing completes") {
                !legacyChat.busy && automation.learningStatus == L10n.text("Local learning was unavailable for the last request.")
            }
            let afterUnsupported = try await store.snapshot()
            try Self.check(!legacyChat.output.isEmpty && requests().count == unsupportedIndex + 1 &&
                           afterUnsupported == afterInvalidReply &&
                           captures().filter { $0["path"] as? String == "/api/generate" }.count == learningCalls + 2,
                           "An unsupported structured format stopped writing, changed the library, or retried without the constraint")
            let manual = Array(afterUnsupported.items.prefix(2))
            let permit = CopilotMemoryPermit(records: manual, configuration: config, store: store)
            legacyChat.run(prompt: "Draft a note about the reading room.", memory: permit)
            try await eventually("manual snippets still work with older Ollama") { !legacyChat.busy }
            try Self.check(manual.count == 2 && wireMemory(requests()[unsupportedIndex + 1]) == manual.map(\.text),
                           "An unavailable learning model interfered with two explicitly picked snippets")
        }

        let beforeRevocation = chat.output
        automation.authorize(nil)
        try Self.check(chat.output == beforeRevocation && chat.outgoingHistory.allSatisfy { $0.automaticApproval == nil },
                       "Revocation dropped the visible draft or exposed approved-only history")

        try profile(model: "changed-model")
        let changedIndex = requests().count
        chat.run(prompt: "Draft the Quartz project freight and delivery schedule")
        try await eventually("destination change") { !chat.busy }
        try Self.check(wireMemory(requests()[changedIndex]).isEmpty && !text(requests()[changedIndex]).contains("prior-draft marker"),
                       "Changing destinations carried the old approval or generated history")
        let tidyingView = LocalDraftSession(store: store)
        defer { tidyingView.dispose() }
        chat.run(prompt: "I prefer concise bullet points")
        try await eventually("presentation variant inserted") {
            tidyingView.snapshot?.items.contains { $0.text == "I prefer concise bullet points" } == true
        }
        try await eventually("idle compaction kept the earliest revision") {
            let items = tidyingView.snapshot?.items ?? []
            return items.contains { $0.id == learned.items.first?.id } && !items.contains { $0.text == "I prefer concise bullet points" }
        }
        chat.run(prompt: "I prefer plain paragraphs for routine updates.")
        try await eventually("late extraction started") {
            FileManager.default.fileExists(atPath: work.appendingPathComponent("extraction-started").path)
        }
        let beforeClear = try await store.snapshot()
        let cleared = try await other.commit(.clear, expected: beforeClear.revision)
        try await eventually("late extraction discarded") {
            automation.learningStatus == L10n.text("Memory changed or already has this preference.")
        }
        let latest = try await store.snapshot()
        try Self.check(latest == cleared && latest.items.isEmpty, "Late extraction resurrected cleared memory")
        print("PASS successful authored learning, approved recall, private exclusion, one-shot pause, destination switch, and clear racing extraction")
    }

    private func showService(_ model: SelectionAIPanel, text: String) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(text, forType: .string)
        model.openSelectionWritingTools(board, userData: nil, error: nil)
    }

    private func selections(other: LocalMemoryStore) async throws {
        let request = SelectionAIRequest()
        let panel = SelectionAIPanel(request: request, defaults: defaults)
        panel.presentOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
        defer { panel.hide() }

        for count in 0...2 {
            showService(panel, text: source)
            panel.reviewMemoryOnNextAction = true
            let before = requests().count
            let shortcuts = ["t", "r", "e"]
            try Self.check(panel.performToolKey(shortcuts[count]), "A writing action was not accepted")
            let current = try await waitForPicker()
            try Self.check(requests().count == before && current.materials.source == source,
                           "Opening a picker uploaded or lost its source")
            try Self.check(current.session.suggestions.contains { $0.record.id == records[0].id && !$0.terms.isEmpty },
                           "Selection recommendations lack reasons")
            if count == 0 { current.withoutMemory() }
            else {
                for item in records.prefix(count) { current.session.toggle(item.id) }
                if count == 2 {
                    current.session.toggle(records[2].id)
                    try Self.check(current.session.checked.count == 2, "Picker accepted a third choice")
                    try screenshot("01-选区-两条短句", window: current.window, width: 350)
                }
                current.confirm(false)
            }
            await request.task?.value
            try Self.check(requests().count == before + 1 && wireMemory(requests()[before]) == records.prefix(count).map(\.text),
                           "Wrong snippet count or order on the wire for \(shortcuts[count])")
        }

        let previous = panel.result + "\nReviewed terminology · manual edit"
        panel.updateResult(previous)
        let followupCount = requests().count
        try Self.check(panel.performToolKey("f"), "F did not enter the next turn")
        panel.customInstruction = "Shorten the previous draft"
        panel.runCustom()
        let followup = try await waitForPicker()
        try Self.check(followup.materials.previousDraft == previous && requests().count == followupCount,
                       "F sent the previous draft without granting a fresh choice")
        try screenshot("02-追问-显式附上上一稿", window: followup.window)
        followup.confirm(true)
        await request.task?.value
        try Self.check(requests().count == followupCount + 1 && wireMemory(requests()[followupCount]).isEmpty &&
                       requests()[followupCount].contains { $0["role"] as? String == "assistant" && $0["content"] as? String == previous },
                       "Follow-up dropped the approved previous draft or resent short snippets")
        try Self.check(panel.displayEarlierTurns.last?.answer == previous, "The previous draft vanished from the display")

        let safeCount = requests().count
        panel.beginFollowUp()
        try Self.check(panel.performToolKey("t"), "F could not change action")
        let changeAction = try await waitForPicker()
        changeAction.withoutMemory()
        await request.task?.value
        try Self.check(requests().count == safeCount + 1 && !text(requests()[safeCount]).contains("prior-draft marker"),
                       "Declining previous context sent a private answer")

        panel.openStandaloneInstruction()
        panel.customInstruction = "Draft at the cursor · Quartz project"
        panel.reviewMemoryOnNextAction = true
        panel.runCustom()
        let cancelled = try await waitForPicker()
        cancelled.session.toggle(records[0].id)
        let cancelCount = requests().count
        cancelled.cancel()
        try Self.check(panel.customInstruction.contains("Draft at the cursor") && requests().count == cancelCount,
                       "Cancelling lost the composer or uploaded")

        panel.reviewMemoryOnNextAction = true
        panel.runCustom()
        let closed = try await waitForPicker()
        closed.session.toggle(records[0].id)
        panel.hide()
        closed.confirm(false)
        try Self.check(requests().count == cancelCount, "A closed window accepted a late approval")
        panel.openStandaloneInstruction()
        panel.customInstruction = "Draft at the cursor · Quartz project"

        try profile("https://remote.invalid/private/v1", model: "remote-fixture")
        panel.reviewMemoryOnNextAction = true
        panel.runCustom()
        let remote = try await waitForPicker()
        try Self.check(remote.materials.configuration?.model == "remote-fixture", "Wrong remote model shown")
        remote.session.toggle(records[0].id)
        try screenshot("03-远端目标-发送前", window: remote.window)
        try profile()
        remote.confirm(false)
        try Self.check(requests().count == cancelCount, "A model change reused approval")

        panel.reviewMemoryOnNextAction = true
        panel.runCustom()
        let pending = try await waitForPicker()
        pending.session.toggle(records[0].id)
        let old = try await other.snapshot()
        _ = try await other.commit(.edit(records[0].id, first + " Revised."), expected: old.revision)
        pending.confirm(false)
        await request.task?.value
        try Self.check(requests().count == cancelCount &&
                       panel.status.contains(CopilotMemoryError.changed.localizedDescription),
                       "A second window's edit did not fence the first window's approval")
        records = try await store.snapshot().items
        try profile(language: "en")
        showService(panel, text: source)
        panel.reviewMemoryOnNextAction = true
        try Self.check(panel.performToolKey("t"), "English writing tools did not open memory")
        let english = try await waitForPicker()
        english.session.toggle(records[0].id)
        try screenshot("04-english-writing-review", window: english.window)
        english.cancel()
        try profile()
        print("PASS selection translate/polish/explain 0/1/2, Services, F, action change, cursor cancel, destination change and second window edit")
    }

    private func chat() async throws {
        let engine = ChatEngine()
        engine.beginSession()
        engine.setContext(source, source: "笔记库 · Quartz", noteID: "quartz-fixture")
        engine.run(prompt: "Obsolete ordinary history marker")
        try await eventually("ordinary panel turn available for restart") { !engine.busy }
        try Self.check(ChatSessionStore.load()?.submittedPrompt == "Obsolete ordinary history marker",
                       "The restart regression did not seed the previous ordinary draft")
        let configuration = try AIRequestConfiguration.current()
        let good = CopilotMemoryPermit(records: Array(records.prefix(2)), configuration: configuration, store: store)
        let start = requests().count
        engine.run(prompt: "Draft with the approved material", memory: good)
        try await eventually("private panel reply") { !engine.busy }
        try Self.check(requests().count == start + 1 && wireMemory(requests()[start]) == good.records.map(\.text) &&
                       engine.output.contains("prior-draft marker") && engine.outputMayContainMemory && engine.history.isEmpty &&
                       ChatSessionStore.load()?.output.contains("prior-draft marker") != true,
                       "Private streaming reply escaped into ordinary history or missed its memory data")
        let reopened = ChatEngine()
        try Self.check(reopened.history.isEmpty && reopened.output.isEmpty && ChatSessionStore.load() == nil,
                       "Reopening after a private turn resurrected the previous ordinary draft")
        reopened.run(prompt: "Shorten that")
        try await eventually("reopened panel sent a new task") { !reopened.busy }
        try Self.check(requests().count == start + 2 &&
                       !text(requests()[start + 1]).contains("Obsolete ordinary history marker") &&
                       !text(requests()[start + 1]).contains("prior-draft marker"),
                       "The reopened request was silently grounded in the older ordinary draft")
        let original = engine.output
        let previous = original + "\nHand-edited panel draft"
        try Self.check(engine.applyOutputEdit(previous, replacing: original, generation: engine.operationGeneration) &&
                       engine.previousMemoryDraft == previous && ChatSessionStore.load()?.output.contains("Hand-edited panel draft") != true,
                       "Editing the private result did not update the review draft or kept it in ordinary storage")
        let continued = CopilotMemoryPermit(records: [], configuration: configuration, store: store, previousDraft: previous)
        engine.run(prompt: "Shorten the earlier version", memory: continued)
        try await eventually("explicit previous panel draft") { !engine.busy }
        try Self.check(requests().count == start + 3 && wireMemory(requests()[start + 2]).isEmpty &&
                       requests()[start + 2].contains { $0["role"] as? String == "assistant" && $0["content"] as? String == previous },
                       "The panel did not isolate the approved prior answer")
        engine.run(prompt: "New task after a private turn")
        try await eventually("clean next turn") { !engine.busy }
        try Self.check(requests().count == start + 4 && !text(requests()[start + 3]).contains("prior-draft marker") &&
                       engine.history.count == 2 && engine.completedDisplayTurns.count == 4,
                       "The ordinary panel turn replayed a private answer or discarded display history")
        try Self.check(engine.completedDisplayTurns.contains { $0.answer == previous },
                       "The panel transcript lost the hand-edited answer")

        let mode = work.appendingPathComponent("mode")
        try Data("redirect".utf8).write(to: mode)
        engine.run(prompt: "Do not follow a redirect", memory: good)
        try await eventually("redirect rejected") { !engine.busy }
        try FileManager.default.removeItem(at: mode)
        try Self.check(engine.canRetry && engine.lastError?.contains(CopilotMemoryError.requestFailed.localizedDescription) == true,
                       "Redirect was not rejected as a private request failure")
        let retryStart = requests().count
        engine.retryLastRequest()
        try await eventually("clean retry") { !engine.busy }
        try Self.check(requests().count == retryStart + 1 && wireMemory(requests()[retryStart]).isEmpty,
                       "Retry implicitly reused memory")

        try Data("partial-stream".utf8).write(to: mode)
        engine.run(prompt: "Continue a partial private reply", memory: good)
        try await eventually("private partial response") { !engine.busy }
        try FileManager.default.removeItem(at: mode)
        let partial = engine.output
        let counted = requests().count
        try Self.check(engine.canContinue && partial.contains("prior-draft marker"), "A private partial result could not be continued")
        engine.continueLastResponse()
        try Self.check(!engine.busy && requests().count == counted, "A private continuation sent without renewed consent")
        let renewed = CopilotMemoryPermit(records: [records[1]], configuration: configuration, store: store, previousDraft: partial)
        engine.continueLastResponse(memory: renewed)
        try await eventually("private continuation used newly approved data") { !engine.busy }
        try Self.check(requests().count == counted + 1 && wireMemory(requests()[counted]) == [records[1].text] &&
                       requests()[counted].filter { $0["role"] as? String == "assistant" && $0["content"] as? String == partial }.count == 1 &&
                       ChatSessionStore.load() == nil, "Continuation resent old snippets or duplicated the previous draft")
        print("PASS panel library context, restart history fence, explicit previous and partial drafts, redirect, and clean retry")
    }

    private func notesCommandsAndTemplates() async throws {
        let delegate = AppDelegate(startBackgroundServices: false)
        NSApp.delegate = delegate
        let main = delegate.buildMainPanelForTests()
        delegate.presentMainPanelOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
        var notesWindow: NSWindow?
        delegate.presentNotesCommandPanelOffscreen = { notesWindow = $0; $0.contentView?.layoutSubtreeIfNeeded() }
        defer { main.close(); notesWindow?.close(); NSApp.delegate = nil }
        let editor = AXUIElementCreateApplication(getpid())
        let window = AXUIElementCreateSystemWide()
        func snapshot(_ value: String, cursor: Int? = nil, noteID: String = "synthetic-notes") -> NotesBridge.SelectionSnapshot {
            .init(element: editor, range: .init(location: cursor ?? value.utf16.count, length: 0),
                  text: "", bounds: .zero, noteID: noteID, documentText: value, window: window)
        }
        var current = snapshot(source)
        var writes: [String] = []
        let notes = NotesBridge(snapshotReader: { current }, replacementWriter: { anchor, range, text, _ in
            let value = (anchor.documentText as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length), with: text)
            writes.append(text)
            current = snapshot(value, cursor: range.location + text.utf16.count, noteID: anchor.noteID)
            return nil
        })
        TemplateRunner.testNotesBridge = notes
        let panelEngine = delegate.engine
        panelEngine.setContext("UNSENT PANEL CONTEXT", source: "手动输入")
        panelEngine.run(prompt: "UNSENT PANEL HISTORY")
        try await eventually("original panel transcript") { !panelEngine.busy && !panelEngine.output.isEmpty }
        let ordinary = panelEngine.output
        let panelOutput = ordinary + "\nUNSENT PANEL EDIT"
        try Self.check(panelEngine.applyOutputEdit(panelOutput, replacing: ordinary, generation: panelEngine.operationGeneration),
                       "The ordinary panel draft could not be edited")
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) {
            NSColor.blue.setFill()
            NSBezierPath(rect: $0).fill()
            return true
        }
        try Self.check(panelEngine.addImage(image), "The preserved panel attachment was unavailable")
        let panelHistory = panelEngine.outgoingHistory
        let panelImageIDs = panelEngine.images.map(\.id)
        let panelSession = ChatSessionStore.load()
        let panelGeneration = panelEngine.operationGeneration
        let engine = delegate.notesCommandEngine

        guard let command = buildSlashCommands().first(where: {
            if case .run = $0.action { return true }
            return false
        }) else { throw Failure("No AI slash command registered") }
        let token = "/" + command.name + " "
        func slash() {
            KeywordListener.performGlobalSlash(command, deleteCount: token.count, target: current,
                                               expectedToken: token, isExplicitSelection: true, notes: notes)
        }
        current = snapshot(source + " " + token)
        let before = requests().count
        CopilotMemoryPanel.chooseDirectAction = { .alertSecondButtonReturn }
        slash()
        let cancel = try await waitForPicker()
        cancel.session.toggle(records[0].id)
        cancel.cancel()
        try Self.check(writes.isEmpty && requests().count == before && current.documentText.hasSuffix(token),
                       "Cancelling a Notes command consumed the source or sent traffic")
        slash()
        let approve = try await waitForPicker()
        approve.session.toggle(records[0].id)
        approve.confirm(false)
        try await eventually("actual Notes command finished") { requests().count > before && !engine.busy }
        try Self.check(writes == [""] && wireMemory(requests()[before]) == [records[0].text] &&
                       text(requests()[before]).contains(source) && !text(requests()[before]).contains("UNSENT PANEL") &&
                       !text(requests()[before]).contains("image_url") && notesWindow != nil && notesWindow !== main,
                       "Direct Notes command included panel context or lost its host text")

        let mode = work.appendingPathComponent("mode")
        try Data("missing".utf8).write(to: mode)
        CopilotMemoryPanel.chooseDirectAction = { .alertFirstButtonReturn }
        current = snapshot(source + " " + token)
        let failedAt = requests().count
        slash()
        try await eventually("clean Notes command failed") { requests().count == failedAt + 1 && engine.canRetry }
        try FileManager.default.removeItem(at: mode)
        current = snapshot("Synthetic replacement note, never share the earlier text.")
        let replacement = current
        let writesAtFailure = writes
        let stalePermit = CopilotMemoryPermit(records: [records[0]], configuration: try AIRequestConfiguration.current(),
                                             store: store)
        engine.retryLastRequest()
        engine.retryLastRequest(memory: stalePermit)
        try Self.check(!engine.busy && requests().count == failedAt + 1 && writesAtFailure == writes &&
                       current.matches(replacement) && engine.lastError == L10n.text("The original note changed. Return to it or run the command again."),
                       "Cross-note retry sent the captured source or touched the replacement note")
        CopilotMemoryPanel.chooseDirectAction = { .alertSecondButtonReturn }

        current = snapshot(source + " " + token)
        try Data("partial-stream".utf8).write(to: mode)
        let isolatedPartial = requests().count
        slash()
        let partialPicker = try await waitForPicker()
        partialPicker.session.toggle(records[0].id)
        partialPicker.confirm(false)
        try await eventually("isolated Notes command produced a partial result") {
            requests().count == isolatedPartial + 1 && engine.canContinue
        }
        try FileManager.default.removeItem(at: mode)
        let isolatedDraft = engine.output
        let approvedContinuation = CopilotMemoryPermit(records: [], configuration: try AIRequestConfiguration.current(),
                                                        store: store, previousDraft: isolatedDraft)
        engine.continueLastResponse(memory: approvedContinuation)
        try await eventually("isolated continuation completed") { requests().count == isolatedPartial + 2 && !engine.busy }
        try Self.check(wireMemory(requests()[isolatedPartial + 1]).isEmpty &&
                       requests()[isolatedPartial + 1].contains { $0["content"] as? String == isolatedDraft } &&
                       !text(requests()[isolatedPartial + 1]).contains("UNSENT PANEL"),
                       "Independent continuation reused original memory or main panel material")
        try Self.check(panelEngine.operationGeneration == panelGeneration && panelEngine.output == panelOutput &&
                       panelEngine.images.map(\.id) == panelImageIDs && panelEngine.outgoingHistory == panelHistory &&
                       ChatSessionStore.load() == panelSession && panelEngine.previousMemoryDraft == nil,
                       "Independent success, failure or continuation mutated the main chat, attachment or saved session")
        let nextPanelTurn = requests().count
        panelEngine.run(prompt: "Follow up the ordinary panel")
        try await eventually("ordinary panel followed up after isolated use") { !panelEngine.busy }
        try Self.check(requests().count == nextPanelTurn + 1 &&
                       requests()[nextPanelTurn].contains { $0["content"] as? String == panelOutput } &&
                       !text(requests()[nextPanelTurn]).contains("prior-draft marker") && wireMemory(requests()[nextPanelTurn]).isEmpty,
                       "The main panel followed up the isolated Notes answer")

        current = snapshot(source)
        let ai = TemplateNote(name: "Quartz AI", content: "Report\n{{ai:First slot}}\n{{ai:Second slot}}")
        let templateStart = requests().count
        let task = TemplateRunner.runInNotes(ai, selection: source, bridge: notes, target: current, onError: { error in
            fputs("AI template: \(error)\n", stderr)
        })
        let aiPicker = try await waitForPicker()
        aiPicker.session.toggle(records[0].id)
        aiPicker.session.toggle(records[1].id)
        aiPicker.confirm(false)
        await task?.value
        try Self.check(requests().count == templateStart + 2 &&
                       requests()[templateStart..<templateStart + 2].allSatisfy { wireMemory($0) == Array(records.prefix(2)).map(\.text) } &&
                       writes.last?.contains("Synthetic reply") == true,
                       "The real multi-slot template did not use the same confirmed set for both requests")

        current = snapshot(source)
        let delay = work.appendingPathComponent("mode")
        try Data("fail-second-template".utf8).write(to: delay)
        let retryStart = requests().count
        let selectedRecord = records[0]
        var missingCounts: [Int] = []
        let retryTask = TemplateRunner.runInNotes(ai, selection: source, bridge: notes,
            resolveMissing: { count, error in
                missingCounts.append(count)
                guard error != nil, missingCounts.count == 1 else { return .cancel }
                try? FileManager.default.removeItem(at: delay)
                return .retry
            }, target: current)
        let initialReview = try await waitForPicker()
        try Self.check(initialReview.materials.details.map(\.1) == ["First slot", "Second slot"], "Initial template review lost a slot")
        initialReview.session.toggle(selectedRecord.id)
        initialReview.confirm(false)
        let retryReview = try await waitForPicker()
        try Self.check(requests().count == retryStart + 2 && missingCounts == [1] &&
                       retryReview.materials.details.map(\.1) == ["Second slot"],
                       "Retry review included a completed slot or omitted the pending slot")
        let revised = "Quartz project · revised for the retried slot only."
        let beforeEdit = try await store.snapshot()
        _ = try await store.commit(.edit(selectedRecord.id, revised), expected: beforeEdit.revision)
        retryReview.session.reloadMemory()
        try await eventually("retry review shows revised snippet") {
            retryReview.session.snapshot?.items.contains(where: { $0.id == selectedRecord.id && $0.text == revised }) == true
        }
        retryReview.session.toggle(selectedRecord.id)
        retryReview.confirm(false)
        await retryTask?.value
        try Self.check(requests().count == retryStart + 3 &&
                       wireMemory(requests()[retryStart]) == [selectedRecord.text] &&
                       wireMemory(requests()[retryStart + 1]) == [selectedRecord.text] &&
                       wireMemory(requests()[retryStart + 2]) == [revised] &&
                       text(requests()[retryStart + 2]).contains("Second slot") &&
                       !text(requests()[retryStart + 2]).contains("First slot") &&
                       writes.last?.contains(selectedRecord.text) == true && writes.last?.contains(revised) == true,
                       "Retry resent a completed slot, used an old revision, or rewrote the first slot")
        records = try await store.snapshot().items

        current = snapshot(source)
        CopilotMemoryPanel.chooseDirectAction = { .alertFirstButtonReturn }
        try Data("fail-second-template".utf8).write(to: delay)
        let zeroRetryStart = requests().count
        let zeroRetryTask = TemplateRunner.runInNotes(ai, selection: source, bridge: notes,
            resolveMissing: { _, error in
                guard error != nil else { return .cancel }
                try? FileManager.default.removeItem(at: delay)
                return .retry
            }, target: current)
        let fromZero = try await waitForPicker()
        try Self.check(fromZero.materials.details.map(\.1) == ["Second slot"] &&
                       fromZero.materials.configuration?.model == "fixture" &&
                       requests().count == zeroRetryStart + 2 &&
                       requests()[zeroRetryStart..<zeroRetryStart + 2].allSatisfy { wireMemory($0).isEmpty },
                       "A zero-memory attempt did not reopen review for just the failed slot and its destination")
        fromZero.session.toggle(records[0].id)
        fromZero.confirm(false)
        await zeroRetryTask?.value
        try Self.check(requests().count == zeroRetryStart + 3 && wireMemory(requests()[zeroRetryStart + 2]) == [records[0].text] &&
                       !text(requests()[zeroRetryStart + 2]).contains("First slot") && writes.last?.contains(records[0].text) == true,
                       "The failed zero-memory slot could not use freshly approved memory")
        CopilotMemoryPanel.chooseDirectAction = { .alertSecondButtonReturn }

        current = snapshot(source)
        try Data("delay".utf8).write(to: delay)
        let revisionStart = requests().count
        let beforeWrites = writes
        var staleError: String?
        let staleTask = TemplateRunner.runInNotes(ai, selection: source, bridge: notes, target: current,
                                                 onError: { staleError = $0 })
        let stalePicker = try await waitForPicker()
        stalePicker.session.toggle(records[0].id)
        stalePicker.confirm(false)
        try await eventually("first slot reached the loopback service") { requests().count == revisionStart + 1 }
        let latest = try await store.snapshot()
        _ = try await store.commit(.edit(records[0].id, first + " Slot revision."), expected: latest.revision)
        await staleTask?.value
        try FileManager.default.removeItem(at: delay)
        try Self.check(requests().count == revisionStart + 1 && writes == beforeWrites &&
                       staleError == CopilotMemoryError.changed.localizedDescription,
                       "Template reused a stale approval after its first slot or inserted a partial draft")
        records = try await store.snapshot().items

        current = snapshot(source)
        let literal = TemplateNote(name: "Quartz Plain", content: "Line one")
        let unchanged = requests().count
        let literalTask = TemplateRunner.runInNotes(literal, selection: source, bridge: notes, target: current)
        let literalPicker = try await waitForPicker()
        try Self.check(literalPicker.materials.configuration == nil, "Plain template selected a model")
        literalPicker.session.toggle(records[1].id)
        literalPicker.confirm(false)
        await literalTask?.value
        try Self.check(requests().count == unchanged && writes.last == "Line one\n\n" + records[1].text,
                       "Plain template sent traffic or failed to append a literal snippet")
        print("PASS Notes command cancel before cleanup, isolated request, cross-note retry, slot revision fence, and offline plain template")

        let stopTemplate = TemplateNote(name: "stopfixture", content: "Result\n{{ai:Stop slot one}}\n{{ai:Stop slot two}}")
        let existingTemplates = TemplateStore.templates
        TemplateStore.templates = existingTemplates + [stopTemplate]
        defer { TemplateStore.templates = existingTemplates }
        guard let templateCommand = buildSlashCommands().first(where: {
            if case .insertTemplate(let template) = $0.action { return template.id == stopTemplate.id }
            return false
        }), let stopCommand = buildSlashCommands().first(where: {
            if case .stopGeneration = $0.action { return true }
            return false
        }) else { throw Failure("Actual Notes template and stop commands were not registered") }
        let templateToken = "/" + templateCommand.name + " "
        let stopToken = "/" + stopCommand.alias + " "
        func invoke(_ command: SlashCommand, token: String) {
            KeywordListener.performGlobalSlash(command, deleteCount: token.count, target: current,
                                               expectedToken: token, isExplicitSelection: true, notes: notes)
        }
        func containsRequest(_ marker: String, after index: Int) -> Bool {
            requests().dropFirst(index).contains { text($0).contains(marker) }
        }
        CopilotMemoryPanel.chooseDirectAction = { .alertFirstButtonReturn }
        try Data("delay".utf8).write(to: mode)
        let parallelStart = requests().count
        panelEngine.run(prompt: "Concurrent panel should finish")
        let panelRun = panelEngine.operationGeneration
        let originalTemplate = snapshot(source + " " + templateToken)
        current = originalTemplate
        invoke(templateCommand, token: templateToken)
        try await eventually("parallel panel and template first slot reached the server") {
            containsRequest("Concurrent panel should finish", after: parallelStart) &&
                containsRequest("Stop slot one", after: parallelStart)
        }
        current = snapshot("Other synthetic note " + stopToken, noteID: "different-note")
        invoke(stopCommand, token: stopToken)
        current = snapshot(originalTemplate.documentText + stopToken)
        let beforeStopWrites = writes
        invoke(stopCommand, token: stopToken)
        try Self.check(current.matches(originalTemplate) && panelEngine.operationGeneration == panelRun,
                       "Notes stop did not restore the original cursor or canceled the ordinary panel")
        try await eventually("the ordinary panel completes after Notes stopped") { !panelEngine.busy }
        try await Task.sleep(for: .milliseconds(250))
        try Self.check(!containsRequest("Stop slot two", after: parallelStart) &&
                       writes == beforeStopWrites + [""] && current.matches(originalTemplate),
                       "A delayed first slot started the second or wrote after /stop restored its exact original target")

        current = snapshot(source + " " + token)
        let isolatedStop = requests().count
        guard let liveCommand = buildSlashCommands().first(where: { $0.name == command.name }) else {
            throw Failure("The Notes command was lost after the template catalogue changed")
        }
        invoke(liveCommand, token: token)
        try await eventually("独立命令正在等待回包") { requests().count == isolatedStop + 1 && engine.busy }
        let directGeneration = engine.operationGeneration
        let originalDirect = current
        current = snapshot("Other synthetic note " + stopToken, noteID: "different-note")
        invoke(stopCommand, token: stopToken)
        try Self.check(engine.busy && engine.operationGeneration == directGeneration,
                       "A stop from another note canceled the independent command")
        current = originalDirect
        current = snapshot(current.documentText + stopToken)
        invoke(stopCommand, token: stopToken)
        try Self.check(!engine.busy && engine.operationGeneration != directGeneration && engine.canRetry &&
                       engine.output.isEmpty && engine.pendingResult.isEmpty,
                       "Notes stop failed to cancel the active independent command")

        current = originalTemplate
        let fromPanelStop = requests().count
        panelEngine.run(prompt: "Stop only the ordinary panel")
        invoke(templateCommand, token: templateToken)
        try await eventually("panel stop does not see a not-yet-started template") {
            containsRequest("Stop only the ordinary panel", after: fromPanelStop) &&
                containsRequest("Stop slot one", after: fromPanelStop)
        }
        panelEngine.stop()
        try Self.check(!panelEngine.busy && panelEngine.canRetry, "The ordinary panel could not stop itself")
        try FileManager.default.removeItem(at: mode)
        try await eventually("the Notes template runs its remaining slot and writes") {
            containsRequest("Stop slot two", after: fromPanelStop) && writes.last?.contains("Synthetic reply") == true
        }
        try Self.check(engine.pendingResult.isEmpty && engine.output.isEmpty,
                       "A canceled isolated command published a late answer during a different operation")
        print("PASS Notes /stop after anchor restoration, independent command cancellation and main-panel concurrency")

        let automation = LocalMemoryAutomation.shared
        let baseline = try await store.snapshot()
        let phrase = "I prefer short outlines in writing."
        let automatic = try await store.commit(.add(phrase, scope: .global), expected: baseline.revision)
        LocalMemoryAutomation.testStore = store
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        defer { automation.setReference(false); LocalMemoryAutomation.testStore = nil }
        current = snapshot(source + " " + token)
        let autoStart = requests().count
        invoke(liveCommand, token: token)
        try await eventually("automatic independent Notes command") { requests().count == autoStart + 1 && !engine.busy }
        try Self.check(wireMemory(requests()[autoStart]) == [phrase], "Notes command omitted automatic memory")

        current = snapshot(source)
        let automaticTemplate = TemplateRunner.runInNotes(ai, selection: source, bridge: notes, target: current)
        await automaticTemplate?.value
        try Self.check(requests().count == autoStart + 3 && requests()[autoStart + 1..<autoStart + 3].allSatisfy { wireMemory($0) == [phrase] },
                       "AI template omitted automatic memory on a slot")
        current = snapshot(source)
        let literalAutomatic = TemplateRunner.runInNotes(literal, selection: source, bridge: notes, target: current)
        await literalAutomatic?.value
        try Self.check(requests().count == autoStart + 3 && writes.last == "Line one", "A pure template used automatic memory or AI")
        _ = try await store.commit(.delete(automatic.items[0].id), expected: automatic.revision)
        print("PASS independent Notes and two AI slots automatically referenced global memory; literal insertion stayed local")
    }

    private func nativeFields() async throws {
        let automation = LocalMemoryAutomation.shared
        let initial = try await store.snapshot()
        let global = "I prefer concise opening statements."
        let added = try await store.commit(.add(global, scope: .global), expected: initial.revision)
        LocalMemoryAutomation.testStore = store
        automation.setReference(true)
        automation.authorize(try AIRequestConfiguration.current())
        defer {
            automation.setReference(false)
            LocalMemoryAutomation.testStore = nil
        }
        for (safari, selected, manual) in [(false, true, true), (true, false, true), (false, true, false), (true, false, false)] {
            let id = UUID().uuidString
            var panel: SelectionAIPanel?
            let harness = ChromeFieldDesktopSession.Harness(canOpen: { true }, ownsFocus: { true }, restore: { true },
                completion: nil, inspectPanel: { model, _ in
                    panel = model
                    model.presentOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
                })
            let message = ChromeFieldDesktopMessage(type: "desktop-open", id: id, text: selected ? source : "",
                                                   selected: selected, workflow: .writing)
            let session = ChromeFieldDesktopSession(message, chrome: nil, harness: harness, safari: safari,
                ownsLease: { true }, transmit: { _ in true }, didFinish: {})
            session.begin()
            session.receive(.init(type: "desktop-handoff", id: id))
            guard let panel else { throw Failure("Native browser did not present a panel") }
            panel.reviewMemoryOnNextAction = manual
            let count = requests().count
            if selected { _ = panel.performToolKey("r") }
            else { panel.customInstruction = "Draft a note about the Quartz project"; panel.runCustom() }
            if manual {
                let current = try await waitForPicker()
                current.session.toggle(records[1].id)
                current.confirm(false)
            }
            try await eventually("native browser generation") { panel.phase == .review }
            try Self.check(requests().count == count + 1 && wireMemory(requests()[count]) == [manual ? records[1].text : global],
                           "Configured browser field skipped the approved short snippet or ignored manual priority")
            session.receive(.init(type: "desktop-cancel", id: id))
        }
        let request = SelectionAIRequest()
        let service = SelectionAIPanel(request: request, defaults: defaults)
        service.presentOffscreen = { $0.contentView?.layoutSubtreeIfNeeded() }
        defer { service.hide() }
        for tool in selectionQuickActions {
            showService(service, text: source)
            let index = requests().count
            service.run(tool)
            await request.task?.value
            try Self.check(requests().count == index + 1 && wireMemory(requests()[index]) == [global],
                           "Built-in \(tool.titleKey) treated its output formatting as a user opt-out")
        }
        _ = try await store.commit(.delete(added.items[0].id), expected: added.revision)
    }
}
