import Combine
import Foundation

@MainActor
final class ProofreadModelDelivery: ObservableObject {
    struct Location: Sendable {
        let directory: URL
        let manifestSHA256: String
    }

    static let shared = ProofreadModelDelivery()
    @Published private(set) var phase = ProofreadModelPhase.idle
    private var cached: Location?
    private var retryAfter: Date?
    private var running: Operation?
    private var users = Set<UUID>()

    private struct Operation {
        let id: UUID
        let task: Task<Location?, Error>
        let downloads: Bool
    }

    static nonisolated func preserveUpdateCopy(from app: URL) -> Bool {
        let source = ProofreadModelSources.inside(app)
        do {
            guard try ProofreadModelFile.directory(source) else { return true }
            try ProofreadModelStore.standard().preserve(legacySource: source)
            return true
        } catch { return false }
    }

    func probe() {
        guard cached == nil, running == nil else { return }
        let operation = start(downloads: false)
        Task { _ = try? await wait(for: operation) }
    }

    func requireLocalModel() async throws -> Location {
        try Task.checkCancellation()
        if let cached { return cached }
        // A previously requested download can finish independently. The
        // one-shot Notes command never begins or waits for network delivery.
        guard running?.downloads != true,
              let local = try await wait(for: start(downloads: false)) else { throw ProofreadModelFailure.missing }
        try Task.checkCancellation()
        return local
    }

    func requireModel() async throws -> Location {
        try Task.checkCancellation()
        if let cached { return cached }
        let user = UUID()
        users.insert(user)
        defer { remove(user: user) }
        return try await withTaskCancellationHandler {
            if let running {
                if let local = try await wait(for: running) { return local }
                try Task.checkCancellation()
            }
            if let retryAfter, retryAfter > Date(), case .failed(let failure) = phase { throw failure }
            guard let location = try await wait(for: start(downloads: true)) else { throw ProofreadModelFailure.missing }
            try Task.checkCancellation()
            return location
        } onCancel: { Task { @MainActor in self.remove(user: user) } }
    }

    func importLocal(_ url: URL) async throws {
        if cached != nil { return }
        if let running { _ = try? await wait(for: running) }
        if cached != nil { return }
        guard try await wait(for: start(downloads: false, selected: url)) != nil else { throw ProofreadModelFailure.invalid }
    }

    func allowRetry() { retryAfter = nil }

    func invalidate(_ location: URL) {
        guard cached?.directory.standardizedFileURL == location.standardizedFileURL else { return }
        cached = nil
        phase = .failed(.invalid)
    }

    private func remove(user: UUID) {
        guard users.remove(user) != nil, users.isEmpty, let running, running.downloads else { return }
        running.task.cancel()
        self.running = nil
        phase = .missing
    }

    private func start(downloads: Bool, selected: URL? = nil) -> Operation {
        if let running { return running }
        let id = UUID()
        let (updates, continuation) = AsyncStream.makeStream(of: ProofreadModelPhase.self)
        let task = Task.detached(priority: .utility) { () throws -> Location? in
            defer { continuation.finish() }
            let store = try ProofreadModelStore.standard()
            let sources = selected.map(ProofreadModelSources.selected) ?? .local(index: store.index, includeDownloads: downloads)
            let path = try await store.resolve(sources: sources.directories, archives: sources.archives,
                                               diskImages: sources.diskImages, endpoint: downloads ? store.index.endpoint : nil) { phase in
                continuation.yield(phase)
            }
            if selected != nil && path == nil { throw ProofreadModelFailure.invalid }
            return path.map { Location(directory: $0, manifestSHA256: store.index.modelManifestSHA256) }
        }
        let operation = Operation(id: id, task: task, downloads: downloads)
        running = operation
        phase = .checking
        Task {
            for await update in updates {
                guard running?.id == id else { return }
                phase = update
            }
        }
        return operation
    }

    private func wait(for operation: Operation) async throws -> Location? {
        do {
            let location = try await operation.task.value
            if running?.id == operation.id {
                cached = location
                running = nil
                retryAfter = nil
                phase = location == nil ? .missing : .available
            }
            return location
        } catch {
            let failure = ProofreadModelFailure.classify(error)
            if running?.id == operation.id {
                running = nil
                if operation.task.isCancelled {
                    phase = .missing
                } else {
                    retryAfter = operation.downloads ? Date().addingTimeInterval(30) : nil
                    phase = .failed(failure)
                }
            }
            if operation.task.isCancelled { throw CancellationError() }
            throw failure
        }
    }
}
