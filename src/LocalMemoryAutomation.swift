import AppKit
import Combine
import CryptoKit
import Foundation

@MainActor
final class LocalMemoryAutomation: ObservableObject {
    static let shared = LocalMemoryAutomation()
    static let memoryChanged = Notification.Name("nc.localMemoryCommitted")
    #if NC_APP_TEST
    static var testStore: LocalMemoryStore?
    #endif

    private enum Key {
        static let learning = "nc.memory.learning"
        static let reference = "nc.memory.reference"
        static let model = "nc.memory.extractModel"
        static let port = "nc.memory.extractPort"
        static let destination = "nc.memory.referenceDestination"
        static let approval = "nc.memory.referenceApproval"
        static let replayPolicy = "nc.memory.automaticReplayPolicy"
    }

    private static let pauseAutomaticPattern = #"(?:暂停|关闭|停用|禁用|不要)(?:本次|本轮)?自动(?:使用|引用)?记忆|\b(?:pause|disable|turn off|skip) automatic memory\b|\b(?:do not|don't) automatically (?:use|include) (?:saved )?memory\b"#
    private static let chineseDenial = #"(?:不(?:要|得|用|必|再)?|无需|禁止|别|请勿|跳过|忽略|停用|关闭|禁用|排除)"#
    private static let materialAction = #"(?:再|用|使用|参考|参照|沿用|引用|调用|读取|采用|带入|纳入|包含|附带|附)"#
    private static let pastMaterial = #"(?:任何|全部|之前的?|此前的?|以往的?|过往的?|过去的?|前面的?|历史)"#

    struct LearningTicket {
        fileprivate let submitted: String
        fileprivate let revision: UUID?
        fileprivate let generation: UUID
        fileprivate let model: LocalMemoryOllama
        fileprivate let store: LocalMemoryStore
        fileprivate let owner: UUID
    }

    private let defaults: UserDefaults
    let recall = LocalMemoryRecall()
    private var generation = UUID()
    private var extraction: Task<Void, Never>?
    private var extractionOwner: UUID?
    private var consolidation: Task<Void, Never>?
    private var consolidationID: UUID?
    private var locked = false
    private var observers: Set<AnyCancellable> = []
    @Published private(set) var referenceEnabled: Bool
    @Published private(set) var learningEnabled: Bool
    @Published private(set) var destination: [String]?
    @Published private(set) var learningStatus: String?
    @Published private(set) var lastUsage: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        referenceEnabled = defaults.bool(forKey: Key.reference)
        learningEnabled = defaults.bool(forKey: Key.learning)
        destination = defaults.stringArray(forKey: Key.destination)
        if defaults.integer(forKey: Key.replayPolicy) < 1 {
            // Drafts from older extraction rules may contain material that
            // the current admission rule would not allow.
            if destination != nil { defaults.set(UUID().uuidString, forKey: Key.approval) }
            defaults.set(1, forKey: Key.replayPolicy)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
                   distributed.publisher(for: .init("com.apple.screenIsLocked")))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.setLocked(true) }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification),
                   distributed.publisher(for: .init("com.apple.screenIsUnlocked")))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.setLocked(false) }.store(in: &observers)
    }

    var configuredModel: String { defaults.string(forKey: Key.model) ?? "" }
    var configuredPort: Int { defaults.object(forKey: Key.port) as? Int ?? 11434 }
    private var extractor: LocalMemoryOllama? { LocalMemoryOllama(port: configuredPort, model: configuredModel) }

    private static func resolveStore(_ store: LocalMemoryStore?) -> LocalMemoryStore {
        #if NC_APP_TEST
        if let testStore { return store ?? testStore }
        #endif
        return store ?? .shared
    }

    func setLearning(_ model: LocalMemoryOllama?) {
        cancelLearning()
        learningStatus = nil
        if let model {
            defaults.set(model.port, forKey: Key.port)
            defaults.set(model.model, forKey: Key.model)
        }
        learningEnabled = model != nil
        defaults.set(learningEnabled, forKey: Key.learning)
        if model != nil { scheduleTidying() }
    }

    func setReference(_ enabled: Bool) {
        referenceEnabled = enabled
        defaults.set(enabled, forKey: Key.reference)
        if !enabled {
            authorize(nil)
            Task { await recall.clear() }
        }
    }

    func authorize(_ configuration: AIRequestConfiguration?) {
        destination = configuration.flatMap(Self.identity)
        defaults.set(destination, forKey: Key.destination)
        defaults.set(destination.map { _ in UUID().uuidString }, forKey: Key.approval)
    }

    func fenceEarlierDrafts() {
        if destination != nil { defaults.set(UUID().uuidString, forKey: Key.approval) }
    }

    private static func identity(_ configuration: AIRequestConfiguration) -> [String]? {
        guard let url = URLComponents(string: configuration.baseURL),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && AIRequestConfiguration.isLoopback(url.host ?? "")) else { return nil }
        guard let boundSettings = try? JSONEncoder().encode([configuration.apiKey, configuration.systemPrompt]) else { return nil }
        let fingerprint = SHA256.hash(data: boundSettings).map { String(format: "%02x", $0) }.joined()
        return [configuration.profileIdentity, configuration.baseURL, fingerprint, configuration.model]
    }

    func isAuthorized(_ configuration: AIRequestConfiguration) -> Bool {
        approval(for: configuration) != nil
    }

    func approval(for configuration: AIRequestConfiguration) -> UUID? {
        guard referenceEnabled, !locked, let destination else { return nil }
        guard defaults.bool(forKey: Key.reference), defaults.stringArray(forKey: Key.destination) == destination,
              Self.identity(configuration) == destination, (try? AIRequestConfiguration.current()) == configuration else { return nil }
        return defaults.string(forKey: Key.approval).flatMap(UUID.init(uuidString:))
    }

    func automatic(intent: String, source: String, configuration: AIRequestConfiguration?,
                   offlineDraft: Bool = false, store: LocalMemoryStore? = nil,
                   hasPreviousDraft: Bool = false, configuredWritingTask: Bool = false) async -> [LocalMemoryRecall.Match] {
        guard referenceEnabled, !locked, !Task.isCancelled, Self.allowsMemory(intent),
              !Self.isSensitiveLookup(intent), offlineDraft || configuration.map(isAuthorized) == true else { return [] }
        let writing = Self.writingTask(intent, source: source, hasPreviousDraft: hasPreviousDraft,
                                       configured: configuredWritingTask)
        guard !writing.missingMaterial else { return [] }
        let store = Self.resolveStore(store)
        guard let snapshot = try? await store.snapshot() else { return [] }
        let matches = await recall.matches(snapshot, intent: writing.task ?? intent, source: source, globals: writing.globals)
        guard referenceEnabled, !locked, !Task.isCancelled,
              offlineDraft || configuration.map(isAuthorized) == true, !matches.isEmpty,
              let current = try? await store.snapshot(), current.revision == snapshot.revision else { return [] }
        return matches
    }

    private static func isSensitiveLookup(_ intent: String) -> Bool {
        let sensitiveLookup = #"私密(?:代号|短句|记忆)|密码|密钥|验证码|\b(?:private\s+(?:codewords?|snippets?|memory|memories)|passwords?|passcodes?|api[- ]?keys?)\b"#
        return intent.range(of: sensitiveLookup, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func writingTask(_ intent: String, source: String, hasPreviousDraft: Bool,
                                    configured: Bool) -> (globals: LocalMemoryRecall.GlobalUse, missingMaterial: Bool, task: String?) {
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        if LocalMemoryWriting.startsWithDelimitedLookup(intent) { return (.skip, false, nil) }
        if let conversion = LocalMemoryWriting.inlineConversion(intent) {
            let body = LocalMemoryMatching.separateInlineMaterial(
                in: conversion.material.trimmingCharacters(in: .whitespacesAndNewlines))
            let material = LocalMemoryMatching.writingBody(body.task + "\n" + body.material).text.filter(\.isLetter).count >= 4
            let selection = LocalMemoryMatching.writingBody(source).text.filter(\.isLetter).count >= 4
            guard material || selection else { return (.skip, true, conversion.task) }
            return (.inlineWriting(output: conversion.genres), false, conversion.task)
        }
        let inline = LocalMemoryMatching.separateInlineMaterial(in: intent)
        let task = inline.task.replacingOccurrences(
            of: #"(?<![A-Za-z0-9_-])[A-Z]{1,12}[0-9]+(?:-[A-Z0-9]+)+(?![A-Za-z0-9_-])"#, with: " ", options: .regularExpression)
        let replay = refersToEarlierDraft(task) || task.range(
            of: #"这(?:段|篇|稿|份|封)|续写|缩短|精简|继续写|接着写|\b(?:this|that|previous)\s+(?:draft|text|paragraph|message|answer)\b|\b(?:continue writing|shorten|summarize it|summarise it)\b"#,
            options: options) != nil
        let selectedBody = LocalMemoryMatching.writingBody(source)
        let inlineBody = LocalMemoryMatching.writingBody(inline.material)
        let material = (hasPreviousDraft && replay) ||
            selectedBody.text.filter(\.isLetter).count >= 4 || inlineBody.text.filter(\.isLetter).count >= 4
        let transform = #"摘要|总结|概括|润色|翻译|改写|校对|润饰|续写|精简|扩写|缩短|压缩|简化|\b(?:summarize|summarise|summary|polish|translate|rewrite|proofread|continue writing|shorten|condense|rephrase|edit|revise)\b"#
        let scoped = LocalMemoryMatching.writingBody(task)
        let shortAction = #"^(?:/[^\s]{1,24}|润色|翻译|解释|改写|校对|续写|精简|总结|扩写|要点|标题|修拼写|格式检查|变短|变长|polish|translate|explain|rewrite|proofread|summarize|shorten)[！!？?]?$"#
        if !material, !hasPreviousDraft, scoped.text.range(of: shortAction, options: options) != nil {
            return (.skip, true, nil)
        }
        if !material, scoped.hasProjectLabel || selectedBody.hasProjectLabel || inlineBody.hasProjectLabel,
           LocalMemoryWriting.isBareArtifact(scoped.text) {
            return (.skip, true, nil)
        }
        // A revision heading can precede the task. Leave the original intent
        // and identifiers intact for matching and permission checks.
        let bareOutput = inline.task.replacingOccurrences(
            of: #"^\s*[A-Z]{1,12}[0-9]+(?:-[A-Z0-9]+)+(?:\s+v[0-9]+)?\s*[,，:：]\s*"#,
            with: "", options: .regularExpression)
        let output = LocalMemoryWriting.outputRequest(
            bareOutput == inline.task ? scoped.text : LocalMemoryMatching.writingBody(bareOutput).text)
        if output?.requiresMaterial == true && !material { return (.skip, true, nil) }
        let edits = task.range(of: transform, options: options) != nil
        if edits && !material {
            let artifact = #"(?:起草|拟写|草拟|撰写|编写|写).{0,12}(?:邮件|报告|简报|周报|通知|公告|预警|纪要|文案)|\b(?:draft|compose|write|prepare)\s+.{0,30}\b(?:email|report|notice|announcement|memo|note|brief|update)\b"#
            let drafting = task.range(of: artifact, options: options) != nil
            return (drafting ? .writing(output: output?.genres, scopedWording: true) : .skip, !drafting, nil)
        }
        let lookup = #"^\s*(?:请问|什么是|\b(?:what is|where is|how many|when is|who is)\b)|(?:在哪里|几横|几画|如何拼写)[?？。.]?$"#
        guard task.range(of: lookup, options: options) == nil else { return (.skip, false, nil) }
        let legacyWriting = LocalMemoryWriting.isDrafting(task) || (material && (configured || edits))
        // New phrasing can qualify for global style without changing the
        // evidence required to send a situational rule.
        let applies = legacyWriting || (output != nil && material)
        return (applies ? .writing(output: output?.genres, scopedWording: legacyWriting) : .skip, false, nil)
    }

    static func allowsMemory(_ intent: String) -> Bool {
        let noLearning = #"(?:不要|不再|禁止|别|停用|关闭|禁用)(?:自动|本机)?学习|\b(?:do not|don't) learn\b"#
        return !blocksMemorySelection(intent) &&
            intent.range(of: noLearning + "|" + pauseAutomaticPattern, options: [.regularExpression, .caseInsensitive]) == nil
    }

    static func blocksMemorySelection(_ intent: String) -> Bool {
        if onlyCurrentMaterials(intent) { return true }
        let chinese = chineseDenial + materialAction + "*(?:" + pastMaterial + #"|本机|已经保存的?|此前保存的?|已保存的?|保存过的?|保留的?|已有的?)*(?:记忆|已存偏好)"#
        let english = #"\b(?:no|without) (?:any |my |your |previously |saved |stored )*(?:memory|memories)\b|\b(?:ignore|skip|disable|turn off|(?:do not|don't|never|no need to) (?:use|consult|reference|refer to|draw (?:on|from)|rely on|include|apply|retrieve)) (?:any of |my |your |any |the |old |already |previously |existing |saved |stored )*(?:memory|memories|preferences)\b"#
        return intent.range(of: chinese + "|" + english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func onlyCurrentMaterials(_ intent: String) -> Bool {
        let chinese = #"逐字|一字不(?:改|差)|原样(?:照抄|输出|转录|保留|复制)|照录|照抄|(?:仅|只)(?:需|要)?(?:使用|用|依据|根据|处理)(?:我提供的|给定的|本次的?|当前的?)?(?:原文|选区|正文|选中文字|源文本)|只发(?:本轮|本次)(?:内容|材料|原文)|"# +
            chineseDenial + materialAction + "*" + pastMaterial + "*对话"
        let english = #"\bverbatim\b|\bword[ -]for[ -]word\b|\b(?:copy|transcribe|reproduce) (?:it |this |the text )?exactly\b|\b(?:use|include|process|work with)\s*[,;:]?\s*(?:only|just)\s*[,;:]?\s+(?:(?:the|this)\s+)?(?:(?:current|original|source|selected|highlighted|supplied|provided)\s*[,]?\s+){1,3}(?:text|materials?|selection|content)\b|\b(?:use|include|process) (?:only|just) (?:the |this )?selection\b|\b(?:omit|exclude|ignore|do not include|don't include|without|no) (?:any |all |the )*(?:(?:prior|previous|earlier|old|chat|conversation) )*(?:conversation|messages|history|context|turns)\b"#
        return intent.range(of: chinese + "|" + english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func refersToEarlierDraft(_ intent: String) -> Bool {
        intent.range(of: #"上一稿|上一版|前稿|上一次的稿|刚才的稿|\b(?:previous|earlier|last|this) draft\b"#,
                     options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func allowsDerivedHistory(_ intent: String) -> Bool {
        let current = intent.replacingOccurrences(of: pauseAutomaticPattern, with: "", options: [.regularExpression, .caseInsensitive])
        return !blocksMemorySelection(intent) && !LocalMemorySignals.hasSubstantiveRestriction(LocalMemoryRecord.searchText(current).lowercased())
    }

    static func allowsDerivedHistory(_ intent: String, in history: [ChatMessageRecord]) -> Bool {
        allowsDerivedHistory(intent) && !fencesConflictingHistory(intent, in: history)
    }

    static func fencesConflictingHistory(_ intent: String, in history: [ChatMessageRecord]) -> Bool {
        let derived = history.filter { $0.automaticApproval != nil && $0.replayFenced != true }
        guard !blocksMemorySelection(intent), !intent.isEmpty, !derived.isEmpty else { return false }
        let task = LocalMemoryMatching.separateInlineMaterial(in: intent).task.replacingOccurrences(
            of: #"[“「][^”」]*[”」]|"[^"\n]+""#, with: " ", options: .regularExpression)
        let projectSwitch = #"(?:(?:换到|切换到|切到|改为|转到|切换为|另一个|另一个新)\s*[^，。；,;\n]{0,28}项目)|\b(?:switch|move|change)\s+(?:to|over to)\s+[^,;.\n]{1,40}\bproject\b"#
        if task.range(of: projectSwitch, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        let constraints = LocalMemoryMatching.HistoryConstraints(task)
        return derived.contains { record in
            if record.role == "user", let boundary = record.content.range(of: "\n【任务】\n", options: .backwards) {
                let source = String(record.content[..<boundary.lowerBound])
                return constraints.conflicts(with: record.taskText, scopeFrom: source)
            }
            return constraints.conflicts(with: record.content, scopeFrom: record.role == "user" ? "" : nil)
        }
    }

    static func replayableHistory(_ history: [ChatMessageRecord], approval: UUID?, intent: String) -> [ChatMessageRecord] {
        guard !onlyCurrentMaterials(intent) else { return [] }
        let authorized = history.filter { $0.canReplay(under: approval) }
        // Any later derived reply can repeat a rule from an earlier automatic
        // turn. Leave the visible transcript intact and fence replay together.
        if allowsDerivedHistory(intent, in: authorized) { return authorized }
        return authorized.filter { $0.automaticApproval == nil }
    }

    func beginLearning(_ submitted: String?, owner: UUID, store: LocalMemoryStore? = nil) async -> LearningTicket? {
        guard learningEnabled, !locked, extraction == nil, let extractor,
              let submitted, Self.allowsMemory(submitted), let statement = LocalMemoryExtraction.candidate(from: submitted),
              LocalMemoryExtraction.context(of: statement, scope: .situational)?.isCurrent != false else { return nil }
        let generation = generation
        let store = Self.resolveStore(store)
        guard let snapshot = try? await store.snapshot(), generation == self.generation,
              snapshot.items.count < 100, !Task.isCancelled else { return nil }
        return LearningTicket(submitted: statement, revision: snapshot.revision, generation: generation,
                              model: extractor, store: store, owner: owner)
    }

    func learnAfterSuccess(_ ticket: LearningTicket?) {
        guard let ticket, ticket.generation == generation, learningEnabled, !locked, extraction == nil else { return }
        extractionOwner = ticket.owner
        extraction = Task(priority: .utility) {
            defer { extraction = nil; extractionOwner = nil }
            do {
                guard let scope = try await ticket.model.classify(ticket.submitted) else {
                    if generation == ticket.generation { learningStatus = L10n.text("No eligible writing preference found.") }
                    return
                }
                try Task.checkCancellation()
                guard generation == ticket.generation, !locked else { return }
                _ = try await ticket.store.commit(.learn(ticket.submitted, scope: scope), expected: ticket.revision)
                guard generation == ticket.generation else { return }
                learningStatus = L10n.text("Saved a preference from your submitted request.")
                NotificationCenter.default.post(name: Self.memoryChanged, object: nil, userInfo: ["ids": Set<UUID>()])
                scheduleTidying(store: ticket.store)
            } catch let error as LocalMemoryError where [.conflict, .duplicate, .full].contains(error) {
                if generation == ticket.generation { learningStatus = L10n.text("Memory changed or already has this preference.") }
            } catch {
                if generation == ticket.generation { learningStatus = L10n.text("Local learning was unavailable for the last request.") }
            }
        }
    }

    func cancelLearning() {
        generation = UUID()
        extraction?.cancel()
        consolidation?.cancel()
        consolidation = nil
        consolidationID = nil
        Task { await recall.clear() }
    }

    func scheduleTidying(store: LocalMemoryStore? = nil) {
        guard learningEnabled, !locked else { return }
        consolidation?.cancel()
        let id = UUID()
        consolidationID = id
        let store = Self.resolveStore(store)
        consolidation = Task(priority: .utility) {
            defer {
                if consolidationID == id { consolidation = nil; consolidationID = nil }
            }
            do {
                try await Task.sleep(for: .seconds(2))
                guard extraction == nil, learningEnabled, !locked else { return }
                let before = try await store.snapshot()
                guard let revision = before.revision, before.items.count > 1, consolidationID == id else { return }
                try Task.checkCancellation()
                let after = try await store.commit(.tidy, expected: revision)
                guard after.revision != revision else { return }
                let deleted = Set(before.items.map(\.id)).subtracting(after.items.map(\.id))
                NotificationCenter.default.post(name: Self.memoryChanged, object: nil, userInfo: ["ids": deleted])
            } catch { return }
        }
    }

    func cancelLearning(owner: UUID) {
        if extractionOwner == owner { cancelLearning() }
    }

    private func setLocked(_ locked: Bool) {
        self.locked = locked
        if locked { cancelLearning() }
    }

    static func usage(_ matches: [LocalMemoryRecall.Match], manual: Int = 0) -> String? {
        if manual > 0 { return L10n.format("Memory sent manually · %lld", Int64(manual)) }
        guard !matches.isEmpty else { return nil }
        return L10n.format("Memory used automatically · %@", matches.map { $0.reason.title }.joined(separator: " · "))
    }

    @discardableResult
    func recordUsage(_ matches: [LocalMemoryRecall.Match], manual: Int = 0) -> String? {
        lastUsage = Self.usage(matches, manual: manual)
        return lastUsage
    }
}
