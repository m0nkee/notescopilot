import CoreGraphics
import Foundation

struct ProofreadTextSample: Equatable {
    let cursor: Int
    let length: Int
    let offset: Int
    let text: String
    let selectionLength: Int?

    var end: Int { offset + text.utf16.count }
    var isComplete: Bool { offset == 0 && end == length }
    var hasCaret: Bool { selectionLength == 0 }

    init(cursor: Int, length: Int, offset: Int, text: String, selectionLength: Int? = 0) {
        self.cursor = cursor; self.length = length; self.offset = offset; self.text = text
        self.selectionLength = selectionLength
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cursor == rhs.cursor && lhs.selectionLength == rhs.selectionLength &&
            lhs.sameText(as: rhs)
    }

    func sameText(as other: Self) -> Bool {
        length == other.length && offset == other.offset && text.utf16.elementsEqual(other.text.utf16)
    }

    static let wholeFieldLimit = 2_048

    static func captureRange(length: Int, selection: NSRange?) -> NSRange? {
        guard length >= 0, length < Int.max - wholeFieldLimit else { return nil }
        if let selection {
            guard selection.location >= 0, selection.location <= length, selection.length >= 0,
                  selection.length <= length - selection.location else { return nil }
        }
        if length <= wholeFieldLimit { return NSRange(location: 0, length: length) }
        guard let selection else { return nil }
        let start = max(0, selection.location - 640)
        let end = min(length, selection.location + 160)
        return NSRange(location: start, length: end - start)
    }

    private func text(in span: NSRange) -> String? {
        guard span.location >= offset, span.location <= end, span.length <= end - span.location,
              let range = Range(NSRange(location: span.location - offset, length: span.length), in: text) else { return nil }
        return String(text[range])
    }

    // The change separates an unchanged prefix from a suffix that may have
    // shifted. A run crossing the edit (including a deletion) has no origin.
    func unchangedOrigin(of span: NSRange, in previous: Self, change: NSRange?) -> NSRange? {
        var origin = span
        if let change {
            if span.location >= NSMaxRange(change) {
                origin.location -= length - previous.length
            } else if NSMaxRange(span) > change.location {
                return nil
            }
        }
        guard let value = text(in: span), let original = previous.text(in: origin),
              value.utf16.elementsEqual(original.utf16) else { return nil }
        return origin
    }

    func change(from previous: Self?, reported: Bool) -> NSRange? {
        guard let previous else {
            return reported ? NSRange(location: offset, length: end - offset) : nil
        }
        let old = Array(previous.text.utf16), new = Array(text.utf16)
        let start = max(offset, previous.offset)
        let endOfOverlap = min(end, previous.end)
        // Moving the caret can move the sampling window without editing it.
        if length == previous.length {
            guard start < endOfOverlap else { return nil }
            guard (start..<endOfOverlap).contains(where: { new[$0 - offset] != old[$0 - previous.offset] }) else { return nil }
        }
        var left = min(start, end)
        while left < endOfOverlap, new[left - offset] == old[left - previous.offset] { left += 1 }
        let delta = length - previous.length
        var right = max(left, min(end, previous.end + delta))
        while right > left, right - delta > max(left, previous.offset),
              new[right - 1 - offset] == old[right - 1 - delta - previous.offset] { right -= 1 }
        // Nonoverlapping windows are expected after a large paste. Prefer the
        // bounded inserted span ending at the new caret over untouched context.
        if start >= endOfOverlap || (delta > 0 && right - left < delta) {
            guard delta > 0, hasCaret, let previousSelection = previous.selectionLength,
                  cursor == previous.cursor + previousSelection + delta else { return nil }
            let insertionEnd = min(end, max(offset, cursor))
            return NSRange(location: max(offset, insertionEnd - max(delta, 0)), length: min(insertionEnd - offset, max(delta, 0)))
        }
        return NSRange(location: left, length: right - left)
    }
}

struct ProofreadTextChanges {
    enum Observation: Equatable { case unchanged, provisional, settle, committed(NSRange) }
    private var reference: ProofreadTextSample?
    // The reference can prove a later edit without certifying every part of
    // the AX value. These ranges cannot enter either model input.
    private(set) var untrustedRanges: [NSRange] = []
    private var pending: ProofreadTextSample?
    private var reported = false
    private(set) var settlesAt = TimeInterval.zero

    mutating func reportValueChange() { reported = true }
    mutating func suspend() { pending = nil; settlesAt = 0 }
    mutating func reset(to sample: ProofreadTextSample?) {
        adopt(sample, excluding: [])
    }
    mutating func adoptVerifiedWrite(_ sample: ProofreadTextSample) {
        let edit = sample.change(from: reference, reported: true)
        adopt(sample, excluding: untrusted(in: sample, change: edit))
    }
    private mutating func adopt(_ sample: ProofreadTextSample?, excluding ranges: [NSRange]) {
        reference = sample; untrustedRanges = ranges; suspend(); reported = false
    }
    mutating func observe(_ sample: ProofreadTextSample, at now: TimeInterval = 0,
                          stableFor interval: TimeInterval = 0, composition: ProofreadComposition = .committed) -> Observation {
        guard composition.permitsSampling else {
            suspend()
            return .provisional
        }
        let fallback = composition == .chineseFallback
        let change = sample.change(from: reference, reported: reported && (!fallback || reference == nil))
        let excluded = fallback ? untrusted(in: sample, change: change) : []
        // Keep the existing coalescing protection when the edit itself contains
        // unverified phonetics. An unrelated, unchanged exclusion only limits
        // which sentences and review context can use this sample.
        if excluded.contains(where: { run in
            (run.location...NSMaxRange(run)).contains(sample.cursor) ||
                change.map { Self.overlaps(run, edit: $0) } == true
        }) {
            if reference == nil { adopt(sample, excluding: excluded) }
            suspend()
            return .provisional
        }
        guard let change else {
            adopt(sample, excluding: excluded)
            return .unchanged
        }
        if fallback, change.length == 0, let reference, reference.length > sample.length {
            let removed = NSRange(location: change.location, length: reference.length - sample.length)
            if untrustedRanges.contains(where: { NSIntersectionRange(removed, $0).length > 0 }) {
                adopt(sample, excluding: excluded)
                return .unchanged
            }
        }
        guard pending?.sameText(as: sample) == true else {
            pending = sample
            settlesAt = now + interval
            return .settle
        }
        guard now >= settlesAt else { return .settle }
        adopt(sample, excluding: excluded)
        return .committed(change)
    }

    private static func overlaps(_ run: NSRange, edit: NSRange) -> Bool {
        if edit.length == 0 { return run.location < edit.location && edit.location < NSMaxRange(run) }
        return NSIntersectionRange(run, edit).length > 0
    }

    private func untrusted(in sample: ProofreadTextSample, change: NSRange?) -> [NSRange] {
        let runs = sample.phoneticRuns
        if let reference {
            return runs.filter { run in
                guard let origin = sample.unchangedOrigin(of: run, in: reference, change: change) else { return true }
                return untrustedRanges.contains { NSIntersectionRange($0, origin).length > 0 }
            }
        }
        // A quiet initial read can establish pre-existing context. With an edit
        // signal but no reference, the entire bounded sample may be new.
        return runs.filter { change != nil || ($0.location...NSMaxRange($0)).contains(sample.cursor) }
    }
}

extension ProofreadTextSample {
    private static let phonetics = try! NSRegularExpression(
        pattern: #"[\p{Latin}\p{Bopomofo}][\p{Latin}\p{Bopomofo}\p{M}'’ʼˉˊˇˋ˙]*"#
    )

    // Phonetic text can form before any Han and coexist with other edits or a
    // moved caret. Scan the bounded AX value independently of its separators.
    fileprivate var phoneticRuns: [NSRange] {
        Self.phonetics.matches(in: text, range: NSRange(location: 0, length: end - offset)).map {
            NSRange(location: offset + $0.range.location, length: $0.range.length)
        }
    }
}

struct ProofreadAnalysisRequest: Equatable {
    let sample: ProofreadTextSample
    let ranges: [NSRange]
    let excluded: [NSRange]

    init(sample: ProofreadTextSample, range: NSRange, excluded: [NSRange]) {
        self.init(sample: sample, ranges: [range], excluded: excluded)
    }

    init(sample: ProofreadTextSample, ranges: [NSRange], excluded: [NSRange]) {
        self.sample = sample; self.ranges = ranges; self.excluded = excluded
    }

    var range: NSRange { ranges.dropFirst().reduce(ranges[0], NSUnionRange) }

    var sentences: [ProofreadSentence] {
        var offsets = Set<Int>()
        return ranges.flatMap { ProofreadSentence.changed(in: sample, range: $0, excluding: excluded) }
            .filter { offsets.insert($0.offset).inserted }
    }
}

struct ProofreadPendingAnalysis {
    private var request: ProofreadAnalysisRequest?

    mutating func record(_ range: NSRange, in sample: ProofreadTextSample, excluding ranges: [NSRange] = []) {
        var combined = [range]
        if let prior = request {
            let delta = sample.length - prior.sample.length
            let oldLength = range.length - delta
            if oldLength >= 0, range.location < Int.max - oldLength {
                let oldEnd = range.location + oldLength
                for affected in prior.ranges {
                    let updated: NSRange
                    if NSMaxRange(affected) <= range.location { updated = affected }
                    else if affected.location >= oldEnd {
                        updated = NSRange(location: affected.location + delta, length: affected.length)
                    } else {
                        // The incoming edit already covers the overlapping part.
                        let start = min(affected.location, range.location)
                        let end = max(NSMaxRange(affected) + delta, NSMaxRange(range))
                        updated = NSRange(location: start, length: end - start)
                    }
                    guard updated.location >= sample.offset, NSMaxRange(updated) <= sample.end else { continue }
                    if !combined.contains(updated) { combined.append(updated) }
                }
            }
        }
        // Coalesce intersecting ranges. Keep disjoint ranges disjoint so
        // unrelated paragraphs never enter inference because of a union.
        var merged: [NSRange] = []
        for affected in combined.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, affected.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, affected)
            } else {
                merged.append(affected)
            }
        }
        request = ProofreadAnalysisRequest(sample: sample, ranges: merged, excluded: ranges)
    }

    mutating func matching(_ sample: ProofreadTextSample) -> ProofreadAnalysisRequest? {
        if let prior = request, prior.sample != sample {
            if prior.sample.sameText(as: sample) {
                request = ProofreadAnalysisRequest(sample: sample, ranges: prior.ranges, excluded: prior.excluded)
            } else {
                request = nil
            }
        }
        return request
    }

    mutating func complete(_ completed: ProofreadAnalysisRequest) {
        if request == completed { request = nil }
    }

    mutating func clear() { request = nil }
}

struct ProofreadReconciliation {
    static let notificationDelay = 0.045
    static let stabilityInterval = 0.090
    private(set) var deadline: TimeInterval?

    mutating func schedule(at now: TimeInterval, after delay: TimeInterval) -> Bool {
        let next = now + delay
        guard deadline.map({ next < $0 }) ?? true else { return false }
        deadline = next
        return true
    }

    mutating func isDue(at now: TimeInterval) -> Bool {
        guard deadline.map({ now >= $0 }) ?? true else { return false }
        deadline = nil
        return true
    }
}

enum ProofreadEditFormatting {
    static func uniform(_ rich: NSAttributedString?, matching original: String) -> NSDictionary? {
        guard let rich, rich.length > 0, rich.string.utf16.elementsEqual(original.utf16) else { return nil }
        var style: NSDictionary?
        var verified = true
        rich.enumerateAttributes(in: NSRange(location: 0, length: rich.length)) { attributes, _, stop in
            let visible = attributes.filter { key, _ in
                let name = key.rawValue.lowercased()
                return !["misspell", "spelling", "grammar", "autocorrect"].contains(where: name.contains)
            } as NSDictionary
            let keys = visible.allKeys.map { String(describing: $0).lowercased() }
            guard keys.contains(where: { key in
                      ["font", "color", "paragraph", "kern", "baseline", "superscript", "underline", "strikethrough",
                       "stroke", "shadow", "writingdirection", "ligature", "obliqueness", "expansion"].contains(where: key.contains)
                  }),
                  !keys.contains(where: { key in ["attachment", "link", "marked"].contains(where: key.contains) }),
                  style.map({ $0 == visible }) ?? true else {
                verified = false
                stop.pointee = true
                return
            }
            style = visible
        }
        return verified ? style : nil
    }
}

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

enum ProofreadGeometry: Equatable {
    case marks([CGRect]), offscreen, unavailable

    static func resolve(_ ranges: [NSRange], visible: NSRange?, viewport: CGRect?,
                        bounds: (NSRange) -> CGRect?) -> Self {
        guard let viewport else { return .unavailable }
        guard !viewport.isEmpty else { return .offscreen }
        let visibleRanges = ranges.filter { range in
            visible.map { NSIntersectionRange(range, $0) == range } ?? true
        }
        guard !visibleRanges.isEmpty else { return .offscreen }
        var lines: [CGRect] = []
        for range in visibleRanges {
            guard let rect = bounds(range), !rect.isNull, !rect.isInfinite, rect.width > 1, rect.height > 1 else {
                return .unavailable
            }
            let clipped = rect.intersection(viewport)
            // Hide marks whose baseline is clipped away. Do not underline the
            // viewport's bottom edge as if it were the original text.
            guard clipped.width > 1, clipped.height > 1, rect.maxY <= viewport.maxY + 1 else { continue }
            if let last = lines.last,
               abs(last.maxY - clipped.maxY) <= 2, abs(last.maxX - clipped.minX) <= 2 {
                lines[lines.count - 1] = last.union(clipped)
            } else {
                lines.append(clipped)
            }
        }
        return lines.isEmpty ? .offscreen : .marks(lines)
    }
}

struct ProofreadKeyboardSelection {
    static let rowKeys = ["1", "2", "3"]
    let rows: [UUID]
    private(set) var explicitRow: UUID?

    var selected: UUID? { explicitRow ?? (rows.count == 1 ? rows.first : nil) }

    init(rows: [UUID] = []) { self.rows = rows }

    func row(at index: Int, in currentRows: [UUID]) -> UUID? {
        guard currentRows == rows, rows.indices.contains(index) else { return nil }
        return rows[index]
    }

    mutating func select(_ id: UUID) {
        guard rows.contains(id) else { return }
        explicitRow = id
    }
}

struct ProofreadConfirmation {
    private(set) var tabTarget: UUID?
    private(set) var applying: UUID?

    mutating func activate(_ id: UUID?) { tabTarget = id }

    static func supportsTab(in scope: String, hasWebArea: Bool) -> Bool {
        scope == "com.apple.TextEdit" && !hasWebArea
    }

    static func isPlainTab(_ event: CGEvent) -> Bool {
        isUnmodifiedTab(event) && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
    }

    static func isUnmodifiedTab(_ event: CGEvent) -> Bool {
        event.type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 48 &&
            event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskAlphaShift, .maskHelp]).isEmpty
    }

    func tabSuggestion(for event: CGEvent, validate: (UUID) -> Bool) -> UUID? {
        guard applying == nil, let tabTarget, Self.isPlainTab(event), validate(tabTarget) else { return nil }
        return tabTarget
    }

    mutating func claim(_ id: UUID, requiresTabTarget: Bool = false) -> Bool {
        guard applying == nil, !requiresTabTarget || tabTarget == id else { return false }
        applying = id
        tabTarget = nil
        return true
    }

    mutating func finish() { applying = nil }
}
