import Foundation

enum ProofreadTabWrite {
    enum Disposition: Equatable {
        case pass, selectionUncertain, dispatched(acknowledged: Bool)

        // A selection can still be active when no text write was sent.
        var consumesOriginalPress: Bool { self != .pass }
    }
    enum SelectionRequest { case notDispatched, acknowledged, unconfirmed }
    enum Readback { case verified, unavailable, rejected, changed }
    enum NoWriteEvidence { case restored, unresolved }

    static func matchRange(_ actual: NSRange, expected: NSRange, pendingAt original: NSRange?) -> Readback {
        if actual == expected { return .verified }
        return actual == original ? .unavailable : .changed
    }

    // A missing AX response is not a mismatch. Re-read it once within the
    // original budget, without ever retrying a contradictory observation.
    static func verify(canRead: () -> Bool, read: (_ retry: Bool) -> Readback) -> Readback {
        guard canRead() else { return .unavailable }
        let first = read(false)
        let result = first == .unavailable && canRead() ? read(true) : first
        return result == .verified && !canRead() ? .unavailable : result
    }

    // The original event can still be returned. A submitted AX request can
    // take effect even when no acknowledgment arrived. Only independent
    // readback authorizes a write, and only a proved no-write permits a pass.
    static func run(select: () -> SelectionRequest, ready: () -> Readback,
                    resolveWithoutWrite: (SelectionRequest) -> NoWriteEvidence, write: () -> Bool?) -> Disposition {
        let request = select()
        guard request != .notDispatched else { return .pass }
        let proof = ready()
        guard proof != .changed else { return .selectionUncertain }
        if proof == .verified, let acknowledged = write() {
            return .dispatched(acknowledged: acknowledged)
        }
        return resolveWithoutWrite(request) == .restored ? .pass : .selectionUncertain
    }
}

@MainActor
enum ProofreadSelectionWrite {
    enum Selection: Equatable { case pending, target, changed }
    enum Result: Equatable { case notWritten, attempted, verified }

    static func run(attempts: Int, select: () -> Bool, read: () -> Selection,
                    wait: () async -> Void, restoreIfOwned: () async -> Void,
                    write: (_ willDispatch: () -> Void) async -> Bool) async -> Result {
        guard select() else { return .notWritten }
        let result = await attemptWrite(attempts: attempts, read: read, wait: wait, write: write)
        if result == .notWritten { await restoreIfOwned() }
        return result
    }

    private static func attemptWrite(attempts: Int, read: () -> Selection, wait: () async -> Void,
                                     write: (_ willDispatch: () -> Void) async -> Bool) async -> Result {
        var dispatched = false
        for attempt in 0..<attempts {
            switch read() {
            case .changed:
                return .notWritten
            case .pending:
                if attempt + 1 < attempts { await wait() }
            case .target:
                let verified = await write { dispatched = true }
                return verified && dispatched ? .verified : dispatched ? .attempted : .notWritten
            }
        }
        return .notWritten
    }

    static func restoreLateSelection(attempts: Int, read: () -> Selection,
                                     wait: () async -> Void, restore: () -> Void) async {
        for attempt in 0..<attempts where !Task.isCancelled {
            switch read() {
            case .changed: return
            case .target: restore(); return
            case .pending:
                if attempt + 1 < attempts { await wait() }
            }
        }
    }
}
