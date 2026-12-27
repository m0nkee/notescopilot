import AppKit
import Combine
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
    }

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
    }

    private static func identity(_ configuration: AIRequestConfiguration) -> [String]? {
        guard let url = URLComponents(string: configuration.baseURL),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && AIRequestConfiguration.isLoopback(url.host ?? "")) else { return nil }
        return [configuration.profileIdentity, configuration.baseURL, configuration.model]
    }

    func isAuthorized(_ configuration: AIRequestConfiguration) -> Bool {
        guard referenceEnabled, !locked, let destination else { return false }
        return Self.identity(configuration) == destination && (try? AIRequestConfiguration.current()) == configuration
    }

    func automatic(intent: String, source: String, configuration: AIRequestConfiguration?,
                   offlineDraft: Bool = false, store: LocalMemoryStore? = nil) async -> [LocalMemoryRecall.Match] {
        guard referenceEnabled, !locked, !Task.isCancelled, Self.allowsMemory(intent),
              offlineDraft || configuration.map(isAuthorized) == true else { return [] }
        let store = Self.resolveStore(store)
        guard let snapshot = try? await store.snapshot() else { return [] }
        let matches = await recall.matches(snapshot, intent: intent, source: source)
        guard referenceEnabled, !locked, !Task.isCancelled,
              offlineDraft || configuration.map(isAuthorized) == true, !matches.isEmpty,
              let current = try? await store.snapshot(), current.revision == snapshot.revision else { return [] }
        return matches
    }

    private static func allowsMemory(_ intent: String) -> Bool {
        intent.range(of: #"不用记忆|不使用记忆|无需记忆|忽略.*记忆|不引用.*记忆|本次.*(?:停用|关闭).*记忆|\b(?:no|without) (?:saved )?memory\b|\b(?:ignore|skip|do not use|don't use) (?:my |any |saved )?(?:memory|preferences)\b"#,
                     options: [.regularExpression, .caseInsensitive]) == nil
    }

    func beginLearning(_ submitted: String?, owner: UUID, store: LocalMemoryStore? = nil) async -> LearningTicket? {
        guard learningEnabled, !locked, extraction == nil, let extractor,
              let submitted, Self.allowsMemory(submitted), let statement = LocalMemoryExtraction.statement(submitted) else { return nil }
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
        Task { await recall.clear() }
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
