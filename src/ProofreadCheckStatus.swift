import Foundation
import CoreGraphics

enum ProofreadModelAvailability: Equatable {
    case preparing, downloading, verifying, loading, ready, unavailable

    init(resourcePhase: ProofreadModelPhase) {
        switch resourcePhase {
        case .idle, .checking, .importing: self = .preparing
        case .downloading: self = .downloading
        case .verifying: self = .verifying
        case .available: self = .loading
        case .missing, .failed: self = .unavailable
        }
    }

    var checkPhase: ProofreadCheckPhase? {
        switch self {
        case .preparing: return .preparing
        case .downloading: return .downloading
        case .verifying: return .verifyingModel
        case .loading: return .loadingModel
        case .ready: return nil
        case .unavailable: return .modelUnavailable
        }
    }
}

enum ProofreadSentenceDeadlineState: String {
    case waiting, ready, authorized, expired, invalidated
}

// A manual sentence request has one immutable deadline. Model readiness may
// authorize a body read only strictly before that deadline. Keeping this
// transition separate from wall-clock sleeps makes the boundary testable and
// prevents a late preparation callback from reaching the text pipeline.
struct ProofreadSentenceDeadline: Equatable {
    let deadline: TimeInterval
    private(set) var state: ProofreadSentenceDeadlineState = .waiting

    init(deadline: TimeInterval) {
        self.deadline = deadline
    }

    @discardableResult
    mutating func modelReady(at now: TimeInterval) -> Bool {
        guard state == .waiting else { return state == .ready || state == .authorized }
        guard now < deadline else {
            state = .expired
            return false
        }
        state = .ready
        return true
    }

    @discardableResult
    mutating func authorizeBodyRead(at now: TimeInterval) -> Bool {
        guard state == .waiting || state == .ready else { return false }
        guard now < deadline else {
            state = .expired
            return false
        }
        state = .authorized
        return true
    }

    @discardableResult
    mutating func expire(at now: TimeInterval) -> Bool {
        guard (state == .waiting || state == .ready), now >= deadline else { return false }
        state = .expired
        return true
    }

    mutating func invalidate() {
        guard state != .authorized else { return }
        state = .invalidated
    }
}

enum ProofreadCheckPhase: String, Equatable {
    case waiting, settling, composing, compositionUnknown, checking, checked, ignored
    case merged, superseded, unverified, noEligibleSentence
    case disabled, outsideScope, privacy, paused, permissions, secureInput, protectedField, unreadable, unlocated, chromeFieldAdapter, safariFieldAdapter
    case safariFieldHandoff, editorTimedOut, notesReadOnly, notesDocumentUnverified, notesEditUnverified, notesFocusUnverified, notesSentenceUnreadable, notesModelRetry
    case preparing, downloading, verifyingModel, loadingModel, modelUnavailable, memoryPressure, feedbackUnavailable, failed, timedOut

    var title: String {
        switch self {
        case .waiting: return L10n.text("Waiting for an edit")
        case .settling: return L10n.text("Combining recent edits")
        case .composing: return L10n.text("Waiting for input to commit")
        case .compositionUnknown: return L10n.text("The input method’s composition state is unavailable.")
        case .checking: return L10n.text("Checking changed sentences")
        case .checked: return L10n.text("Checked sentences")
        case .ignored: return L10n.text("Suggestions dismissed")
        case .merged: return L10n.text("Combined into a later check")
        case .superseded: return L10n.text("Replaced by a newer check")
        case .unverified: return L10n.text("Current text needs verification")
        case .noEligibleSentence: return L10n.text("No complete, eligible Chinese sentence in the changed range")
        case .disabled: return L10n.text("Live proofreading is off")
        case .outsideScope: return L10n.text("Live proofreading is off for this app")
        case .privacy: return L10n.text("Excluded by the writing tools privacy list")
        case .paused: return L10n.text("Live proofreading is paused")
        case .permissions: return L10n.text("Accessibility access is required")
        case .secureInput: return L10n.text("Secure input is active")
        case .safariFieldAdapter: return L10n.text("The Safari extension handles proofreading for this field.")
        case .safariFieldHandoff: return L10n.text("Waiting for Safari proofreading to release the editor.")
        case .chromeFieldAdapter: return L10n.text("Chrome page proofreading settings apply to this field.")
        case .protectedField: return L10n.text("Live proofreading skips secure, sensitive, search, and address fields.")
        case .unreadable: return L10n.text("Unable to verify the editor or read the current sentence")
        case .editorTimedOut: return L10n.text("The Notes editor did not respond in time")
        case .notesReadOnly: return L10n.text("The focused Notes editor is read-only")
        case .notesDocumentUnverified: return L10n.text("Notes did not identify the current document for automatic checking")
        case .notesEditUnverified: return L10n.text("This Notes change could not be verified as a local edit")
        case .notesFocusUnverified: return L10n.text("The requested Notes editor could not be verified")
        case .notesSentenceUnreadable: return L10n.text("The current sentence could not be read from Notes")
        case .notesModelRetry: return L10n.text("Local model ready. The sentence has not been checked.")
        case .unlocated: return L10n.text("No safe space beside this editor")
        case .preparing: return L10n.text("Preparing the local proofreading model")
        case .downloading: return L10n.text("Downloading the local proofreading model")
        case .verifyingModel: return L10n.text("Verifying the local proofreading model…")
        case .loadingModel: return L10n.text("Loading the verified local proofreading model")
        case .modelUnavailable: return L10n.text("The local proofreading model is unavailable")
        case .memoryPressure: return L10n.text("Waiting for memory to become available")
        case .feedbackUnavailable: return L10n.text("The local suggestion store is unavailable")
        case .failed: return L10n.text("The check could not finish")
        case .timedOut: return L10n.text("The check timed out")
        }
    }

    var retryable: Bool {
        [.timedOut, .failed, .feedbackUnavailable, .unverified, .unreadable, .waiting,
         .notesDocumentUnverified, .notesEditUnverified, .notesFocusUnverified, .notesSentenceUnreadable,
         .editorTimedOut, .compositionUnknown, .notesModelRetry].contains(self)
    }

    var allowsSentenceCheck: Bool {
        retryable || [.checked, .ignored, .noEligibleSentence].contains(self)
    }
}

struct ProofreadCheckBinding: Equatable {
    let process: Int32
    // An opaque lifetime for one verified AX window, document and field.
    let fieldSession = UUID()
}

struct ProofreadCheckAttempt: Equatable {
    let binding: ProofreadCheckBinding
    let version: Int
    let id = UUID()
}

struct ProofreadCheckRecord: Equatable {
    let binding: ProofreadCheckBinding
    let version: Int
    let createdAt: Date
    var phase: ProofreadCheckPhase
    var changedRange: NSRange?
    var checkedRanges: [NSRange] = []
    var suggestions = 0
    var dismissed = 0
    var eligibleSentences: Int?
    var elapsed: TimeInterval?

    var title: String {
        switch phase {
        case .checked:
            if suggestions == 0 { return L10n.text("No suggestions in the checked sentences") }
            return L10n.format("Suggestions in checked sentences · %d", suggestions - dismissed)
        default:
            return phase.title
        }
    }
}

// Holds metadata only. The controller owns all text, AX references and identity rechecks.
struct ProofreadCheckStatus {
    private(set) var binding: ProofreadCheckBinding?
    private(set) var current: ProofreadCheckRecord?
    private(set) var previous: ProofreadCheckRecord?
    private(set) var interruption: ProofreadCheckPhase?
    private var version = 0
    private var attempt: ProofreadCheckAttempt?
    private var started: TimeInterval?

    mutating func bind(_ binding: ProofreadCheckBinding?) {
        guard self.binding != binding else { return }
        self.binding = binding
        current = nil; previous = nil; interruption = nil; attempt = nil; started = nil
    }

    mutating func newVersion(at date: Date = Date()) {
        guard let binding else { return }
        archive(replacingWith: current?.phase == .settling ? .merged : .superseded)
        version &+= 1
        current = ProofreadCheckRecord(binding: binding, version: version, createdAt: date, phase: .settling)
        interruption = nil
    }

    mutating func setRange(_ range: NSRange) {
        guard current?.phase == .settling else { return }
        current?.changedRange = range
        interruption = nil
    }

    // The commit comes from the reconciled editor, never from a key event.
    // The requested range may also include pending edits from the same field.
    mutating func observeInput(_ event: ProofreadInputEvent, requestedRange: NSRange? = nil) {
        switch event {
        case .committed:
            guard let requestedRange else { return }
            if current?.phase != .settling || current?.changedRange != nil { newVersion() }
            setRange(requestedRange)
        case .paused(let pause):
            if pause == .memoryPressure, current?.phase == .settling { return }
            if let phase = ProofreadCheckPhase(pause: pause) { interrupt(phase) }
        }
    }

    mutating func clearInterruption() {
        interruption = nil
    }

    mutating func recordVerifiedWrite(_ range: NSRange) {
        newVersion()
        setRange(range)
        current?.phase = .unverified
    }

    mutating func interrupt(_ reason: ProofreadCheckPhase) {
        guard reason != interruption else { return }
        archive(replacingWith: .superseded)
        current = nil
        interruption = reason
    }

    private mutating func archive(replacingWith phase: ProofreadCheckPhase) {
        if var record = current {
            if record.phase == .checking || record.phase == .settling {
                record.phase = phase
            }
            previous = record
        }
        attempt = nil; started = nil
    }

    mutating func begin(eligible: Int, at now: TimeInterval) -> ProofreadCheckAttempt? {
        guard let binding, let current, current.phase == .settling, current.changedRange != nil else { return nil }
        self.current?.eligibleSentences = eligible
        guard eligible > 0 else { self.current?.phase = .noEligibleSentence; return nil }
        self.current?.phase = .checking
        let token = ProofreadCheckAttempt(binding: binding, version: current.version)
        attempt = token; started = now
        return token
    }

    func owns(_ token: ProofreadCheckAttempt) -> Bool {
        attempt == token && binding == token.binding && current?.version == token.version
    }

    @discardableResult
    mutating func record(_ range: NSRange, suggestions: Int, for token: ProofreadCheckAttempt) -> Bool {
        guard owns(token), current?.checkedRanges.contains(range) == false else { return false }
        current?.checkedRanges.append(range)
        current?.suggestions += suggestions
        return true
    }

    @discardableResult
    mutating func finish(_ token: ProofreadCheckAttempt, with phase: ProofreadCheckPhase, at now: TimeInterval) -> Bool {
        guard owns(token), let started else { return false }
        // An empty pipeline and a completed inference yielding zero edits are different outcomes.
        if phase == .checked, let current {
            if current.checkedRanges.isEmpty { self.current?.phase = .unverified }
            else if current.suggestions > 0, current.dismissed == current.suggestions { self.current?.phase = .ignored }
            else { self.current?.phase = .checked }
        } else {
            current?.phase = phase
        }
        current?.elapsed = max(0, now - started)
        attempt = nil; self.started = nil
        return true
    }

    mutating func dismissSuggestion() {
        guard let current, [.checked, .checking].contains(current.phase), current.dismissed < current.suggestions else { return }
        self.current?.dismissed += 1
        if current.phase == .checked, current.dismissed + 1 == current.suggestions { self.current?.phase = .ignored }
    }
}

struct ProofreadCheckReport: Equatable {
    var phase: ProofreadCheckPhase
    var record: ProofreadCheckRecord?
    var previous: ProofreadCheckRecord?
    var placementUnavailable = false
    var downloadProgress: Double?
    var modelIssue: String?
    var manualModelFollowUp = false

    var title: String { record.flatMap { $0.phase == phase ? $0.title : nil } ?? phase.title }

    var details: String {
        var lines: [String] = []
        switch phase {
        case .notesFocusUnverified, .editorTimedOut:
            lines.append(L10n.text("Click in the Notes body and choose Check Current Sentence again."))
        case .notesSentenceUnreadable:
            lines.append(L10n.text("Place the caret in one complete sentence and try again."))
        case .notesDocumentUnverified:
            lines.append(L10n.text("Place the caret in the Notes body and choose Check Current Sentence."))
        case .notesReadOnly:
            lines.append(L10n.text("Move the caret to ordinary editable text."))
        case .compositionUnknown, .composing:
            lines.append(L10n.text("Commit or cancel the unfinished input, then choose Check Current Sentence."))
        default: break
        }
        if manualModelFollowUp {
            if phase == .notesModelRetry { lines.append(L10n.text("Click in the Notes body and choose Check Current Sentence again.")) }
            else if phase != .modelUnavailable { lines.append(L10n.text("When the local model is ready, click in the Notes body and choose Check Current Sentence again.")) }
        }
        if phase == .downloading, let progress = downloadProgress, progress.isFinite, (0...1).contains(progress) {
            lines.append(L10n.format("Model download · %d%%", Int((progress * 100).rounded())))
        }
        if phase == .modelUnavailable, let modelIssue { lines.append(modelIssue) }
        if let record {
            lines.append(L10n.format("Check version %d · %@", record.version,
                record.createdAt.formatted(.dateTime.hour().minute().second().locale(L10n.shared.locale))))
            if let elapsed = record.elapsed { lines.append(L10n.format("Elapsed time · %.2f s", elapsed)) }
            if let range = record.changedRange { lines.append(L10n.format("Requested range · %@", Self.describe(range))) }
            if !record.checkedRanges.isEmpty {
                lines.append(L10n.format("Checked sentence ranges · %@", record.checkedRanges.map(Self.describe).joined(separator: ", ")))
            }
            if let count = record.eligibleSentences, count > record.checkedRanges.count {
                lines.append(L10n.format("Eligible sentences checked · %d of %d", record.checkedRanges.count, count))
            }
            if record.changedRange != nil { lines.append(L10n.text("Only the listed sentence ranges were checked.")) }
        }
        if let previous {
            lines.append(L10n.format("Previous check %d · %@", previous.version, previous.title))
        }
        if placementUnavailable { lines.append(ProofreadCheckPhase.unlocated.title) }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ range: NSRange) -> String {
        L10n.format("%d + %d UTF-16 units", range.location, range.length)
    }
}

extension ProofreadCheckPhase {
    init?(pause: ProofreadInputPause) {
        switch pause {
        case .disabled: self = .disabled
        case .paused: self = .paused
        case .privacyExcluded: self = .privacy
        case .outsideScope: self = .outsideScope
        case .accessibilityUnavailable: self = .permissions
        case .privateField: self = .protectedField
        case .safariFieldAdapter: self = .safariFieldAdapter
        case .safariFieldHandoff: self = .safariFieldHandoff
        case .chromeFieldAdapter: self = .chromeFieldAdapter
        case .compositionActive: self = .composing
        case .compositionUnverifiable: self = .compositionUnknown
        case .memoryPressure: self = .memoryPressure
        case .focusUnavailable, .noEditableField, .textUnavailable, .writingPanel: self = .unreadable
        case .editorTimedOut: self = .editorTimedOut
        case .notesReadOnly: self = .notesReadOnly
        case .geometryUnavailable: return nil
        }
    }
}

enum ProofreadStatusPlacement {
    // AX only describes the editor, not its padding. Keep a gap for scrollbars
    // and decline placement if the entire panel cannot fit outside it.
    static func frame(size: CGSize, editor: CGRect, window: CGRect, screen: CGRect,
                      avoiding other: CGRect? = nil) -> CGRect? {
        let bounds = screen.insetBy(dx: 4, dy: 4)
        guard !editor.isEmpty, !window.isEmpty, bounds.intersects(editor),
              size.width <= bounds.width, size.height <= bounds.height else { return nil }
        let gap: CGFloat = 16
        let y = min(bounds.maxY - size.height, max(bounds.minY, editor.maxY - size.height))
        let x = min(bounds.maxX - size.width, max(bounds.minX, editor.maxX - size.width))
        let origins = [
            CGPoint(x: editor.maxX + gap, y: y),
            CGPoint(x: editor.minX - gap - size.width, y: y),
            CGPoint(x: x, y: editor.maxY + gap),
            CGPoint(x: x, y: editor.minY - gap - size.height)
        ]
        let outsideWindow: [CGPoint] = [
            CGPoint(x: max(origins[0].x, window.maxX + 4), y: y),
            CGPoint(x: min(origins[1].x, window.minX - 4 - size.width), y: y),
            CGPoint(x: x, y: max(origins[2].y, window.maxY + 4)),
            CGPoint(x: x, y: min(origins[3].y, window.minY - 4 - size.height))
        ].enumerated().compactMap { index, point -> CGPoint? in
            abs(point.x - origins[index].x) + abs(point.y - origins[index].y) <= 40 ? point : nil
        }
        var positions = origins + outsideWindow
        if let other {
            for origin in origins + outsideWindow {
                if origin.x >= editor.maxX + gap || origin.x + size.width <= editor.minX - gap {
                    positions.append(CGPoint(x: origin.x, y: other.minY - 4 - size.height))
                    positions.append(CGPoint(x: origin.x, y: other.maxY + 4))
                } else {
                    positions.append(CGPoint(x: other.minX - 4 - size.width, y: origin.y))
                    positions.append(CGPoint(x: other.maxX + 4, y: origin.y))
                }
            }
        }
        let candidates = positions.map { CGRect(origin: $0, size: size) }.filter {
            bounds.contains($0) && other?.intersects($0) != true
        }
        return candidates.first { !window.intersects($0) } ?? candidates.first
    }
}
