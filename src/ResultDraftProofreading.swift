import AppKit
import Carbon
import Combine

/// Suggestions for the result editor's own text storage, committed on the main actor.
@MainActor
final class ResultDraftProofreading: NSObject, ObservableObject {
    enum Action: String {
        case insert = "i", append = "a", replace = "r"

        var shortcut: String { ResultWriteAction.modifierHint + rawValue.uppercased() }
        var title: String {
            switch self {
            case .insert: return L10n.text("Insert at Draft Caret")
            case .append: return L10n.text("Append after Draft Selection")
            case .replace: return L10n.text("Replace in Draft")
            }
        }
    }

    struct Suggestion: Identifiable {
        let id = UUID()
        let range: NSRange
        let edit: ProofreadEdit
    }

    private struct Source {
        let id = UUID()
        let text: NSAttributedString
        let selection: NSRange
    }

    private struct Region {
        weak var view: NSView?
        let mountedAt: TimeInterval
    }

    private struct Hover: Equatable {
        let id: UUID
        let bounds: NSRect
        let mountedAt: TimeInterval
    }

    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var status = ""
    @Published private var hovered: Hover?
    static var permitsWritingInput: () -> Bool = {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        return AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                     candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
    }
    private var regions = [UUID: Region]()
    private var pointer: NSPoint?
    private var inputSourceID: String?
    private weak var editor: NSTextView?
    private weak var window: NSWindow?
    private var source: Source?
    private var synchronizeResult: ((String) -> Void)?
    private var applying = false
    private var deadline = TimeInterval.zero
    private var analysis: Task<Void, Never>?
    private var expiration: Task<Void, Never>?

    deinit {
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func check(in editor: NSTextView, window: NSWindow, synchronizeResult: @escaping (String) -> Void) {
        invalidate()
        guard Self.canEdit(editor, in: window), let storage = editor.textStorage else { return }
        let source = Source(text: NSAttributedString(attributedString: storage), selection: editor.selectedRange())
        guard Range(source.selection, in: source.text.string) != nil else { return }
        let sample = ProofreadTextSample(cursor: source.selection.location, length: source.text.length, offset: 0,
                                         text: source.text.string, selectionLength: source.selection.length)
        let sentences = ProofreadSentence.changed(in: sample, range: source.selection)
        guard !sentences.isEmpty else {
            status = L10n.text("Place the caret in a Chinese sentence in the draft.")
            return
        }
        self.editor = editor
        self.window = window
        self.source = source
        self.synchronizeResult = synchronizeResult
        pointer = window.convertPoint(toScreen: window.mouseLocationOutsideOfEventStream)
        inputSourceID = HostShortcutInputSource.currentID
        deadline = ProcessInfo.processInfo.systemUptime + 30
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(draftChanged), name: NSTextStorage.didProcessEditingNotification, object: storage)
        center.addObserver(self, selector: #selector(draftChanged), name: NSTextView.didChangeSelectionNotification, object: editor)
        center.addObserver(self, selector: #selector(draftChanged), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(draftChanged), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(draftChanged), name: NSWindow.willMiniaturizeNotification, object: window)
        center.addObserver(self, selector: #selector(windowGeometryChanged), name: NSWindow.didMoveNotification, object: window)
        center.addObserver(self, selector: #selector(windowGeometryChanged), name: NSWindow.didResizeNotification, object: window)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(inputSourceChanged),
            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil
        )
        status = L10n.text("Checking the draft…")
        analysis = Task { [weak self] in
            do {
                var found = [Suggestion]()
                for sentence in sentences.prefix(3) {
                    try Task.checkCancellation()
                    let edits = try await ProofreadManual.edits(sentence.text, scope: Bundle.main.bundleIdentifier ?? "local.notescopilot.app")
                    for edit in edits where ResultWriteAction.hasOutput(edit.new) && !edit.new.utf16.elementsEqual(edit.old.utf16) {
                        let range = NSRange(location: sentence.offset + edit.range.location, length: edit.range.length)
                        if let span = Range(range, in: source.text.string), !span.isEmpty,
                           source.text.string[span].utf16.elementsEqual(edit.old.utf16) {
                            found.append(Suggestion(range: range, edit: edit))
                        }
                    }
                    if found.count >= 3 { break }
                }
                guard let self, self.source?.id == source.id, !Task.isCancelled else { return }
                guard self.current(source) != nil else { self.invalidate(); return }
                self.suggestions = Array(found.prefix(3))
                self.status = found.isEmpty ? L10n.text("No proofreading suggestions for this draft text.") : ""
                self.deadline = ProcessInfo.processInfo.systemUptime + 30
                self.expiration = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled, self?.source?.id == source.id else { return }
                    self?.invalidate()
                }
            } catch {
                guard let self, self.source?.id == source.id, !Task.isCancelled else { return }
                self.invalidate()
                self.status = error.localizedDescription
            }
        }
    }

    private static func canEdit(_ editor: NSTextView, in window: NSWindow) -> Bool {
        guard window.isKeyWindow, editor.window === window, window.firstResponder === editor,
              editor.isEditable, !editor.isFieldEditor, editor.allowsUndo, editor.selectedRanges.count == 1,
              !editor.hasMarkedText(), !IsSecureEventInputEnabled(), permitsWritingInput(),
              let undo = editor.undoManager else { return false }
        return undo.isUndoRegistrationEnabled && !undo.isUndoing && !undo.isRedoing
    }

    private func current(_ source: Source) -> NSTextView? {
        guard !applying, self.source?.id == source.id, ProcessInfo.processInfo.systemUptime < deadline,
              let editor, let window, Self.canEdit(editor, in: window),
              editor.selectedRange() == source.selection,
              let storage = editor.textStorage, storage.string.utf16.elementsEqual(source.text.string.utf16),
              storage.isEqual(to: source.text) else { return nil }
        return editor
    }

    func invalidate() {
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        analysis?.cancel()
        expiration?.cancel()
        analysis = nil
        expiration = nil
        source = nil
        synchronizeResult = nil
        editor = nil
        window = nil
        regions.removeAll()
        pointer = nil
        inputSourceID = nil
        if !suggestions.isEmpty { suggestions = [] }
        if hovered != nil { hovered = nil }
        if !status.isEmpty { status = "" }
    }

    @objc private func draftChanged() {
        if !applying { invalidate() }
    }

    @objc private func inputSourceChanged() {
        guard !applying else { return }
        let currentID = HostShortcutInputSource.currentID
        guard currentID != inputSourceID else { return }
        inputSourceID = currentID
        clearHover()
        if let source, current(source) == nil { invalidate() }
    }

    @objc private func windowGeometryChanged() { clearHover() }

    func registerRegion(_ view: NSView, for id: UUID, mountedAt: TimeInterval) {
        guard suggestions.contains(where: { $0.id == id }), regions[id]?.view !== view else { return }
        regions[id] = Region(view: view, mountedAt: mountedAt)
    }

    func pointerMoved(_ event: NSEvent, in window: NSWindow) {
        guard self.window === window else { return }
        let point = event.locationInWindow
        let screenPoint = window.convertPoint(toScreen: point)
        guard screenPoint != pointer else { return }
        pointer = screenPoint
        guard let source, current(source) != nil else { clearHover(); return }
        // Only mouse movement after the row mounted can authorize a correction.
        let match = suggestions.lazy.compactMap { suggestion -> Hover? in
            guard let region = self.regions[suggestion.id], event.timestamp >= region.mountedAt,
                  let bounds = self.visibleBounds(of: suggestion.id), bounds.contains(point) else { return nil }
            return Hover(id: suggestion.id, bounds: bounds, mountedAt: region.mountedAt)
        }.first
        if hovered != match { hovered = match }
    }

    func clearHover() {
        if hovered != nil { hovered = nil }
    }

    func pointerLeft(_ id: UUID) {
        if hovered?.id == id { clearHover() }
    }

    func regionMoved(_ id: UUID) {
        if hovered?.id == id, hovered?.bounds != visibleBounds(of: id) { clearHover() }
    }

    private func visibleBounds(of id: UUID) -> NSRect? {
        guard let view = regions[id]?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor,
              !view.visibleRect.isEmpty else { return nil }
        return view.convert(view.visibleRect, to: nil)
    }

    private var hoveredID: UUID? {
        guard let hovered, let window, hovered.mountedAt == regions[hovered.id]?.mountedAt,
              hovered.bounds == visibleBounds(of: hovered.id),
              hovered.bounds.contains(window.mouseLocationOutsideOfEventStream) else { return nil }
        return hovered.id
    }

    func canReplace(_ suggestion: Suggestion) -> Bool {
        guard let source, current(source) != nil, source.selection == suggestion.range || hoveredID == suggestion.id else { return false }
        return replacementAttributes(for: suggestion, in: source) != nil
    }

    var canInsert: Bool { source.flatMap(current)?.selectedRange().length == 0 }
    var canAppend: Bool { (source.flatMap(current)?.selectedRange().length ?? 0) > 0 }
    func offersTab(_ suggestion: Suggestion) -> Bool { hoveredID == suggestion.id && canReplace(suggestion) }

    private func replacementAttributes(for suggestion: Suggestion, in source: Source) -> [NSAttributedString.Key: Any]? {
        guard let span = Range(suggestion.range, in: source.text.string),
              source.text.string[span].utf16.elementsEqual(suggestion.edit.old.utf16),
              !span.isEmpty else { return nil }
        var run = NSRange()
        let style = source.text.attributes(at: suggestion.range.location, longestEffectiveRange: &run, in: suggestion.range)
        guard run == suggestion.range, style[.attachment] == nil else { return nil }
        return style
    }

    @discardableResult
    func apply(_ action: Action, to id: UUID) -> Bool {
        guard let source, let editor = current(source), let storage = editor.textStorage,
              let undo = editor.undoManager, let synchronizeResult,
              let suggestion = suggestions.first(where: { $0.id == id }),
              ResultWriteAction.hasOutput(suggestion.edit.new) else { return false }
        let range: NSRange
        let selection: NSRange
        var style: [NSAttributedString.Key: Any]
        switch action {
        case .insert, .append:
            guard (source.selection.length == 0) == (action == .insert) else { return false }
            range = NSRange(location: NSMaxRange(source.selection), length: 0)
            style = action == .insert ? editor.typingAttributes
                : source.text.attributes(at: range.location - 1, effectiveRange: nil)
            selection = action == .append ? source.selection
                : NSRange(location: range.location + suggestion.edit.new.utf16.count, length: 0)
        case .replace:
            guard canReplace(suggestion), let originalStyle = replacementAttributes(for: suggestion, in: source) else { return false }
            range = suggestion.range
            style = originalStyle
            let end = range.location + suggestion.edit.new.utf16.count
            if source.selection.location >= NSMaxRange(range) {
                selection = NSRange(location: source.selection.location + end - NSMaxRange(range), length: source.selection.length)
            } else if NSMaxRange(source.selection) <= range.location {
                selection = source.selection
            } else {
                selection = NSRange(location: end, length: 0)
            }
        }
        style.removeValue(forKey: .attachment)
        let expected = (source.text.string as NSString).replacingCharacters(in: range, with: suggestion.edit.new)
        guard !expected.utf16.elementsEqual(source.text.string.utf16) else { return false }
        let text = NSAttributedString(string: suggestion.edit.new, attributes: style)
        applying = true
        defer { applying = false }

        editor.breakUndoCoalescing()
        // AppKit can register a text undo even when its delegate vetoes the edit.
        // Publish an undo operation only after the resulting text is verified.
        undo.disableUndoRegistration()
        let replaced = editor.performValidatedReplacement(in: range, with: text)
        undo.enableUndoRegistration()
        guard replaced else { return false }
        guard editor.string.utf16.elementsEqual(expected.utf16) else { invalidate(); return false }

        let changedRange = NSRange(location: range.location, length: text.length)
        let changed = storage.attributedSubstring(from: changedRange)
        undo.beginUndoGrouping()
        Self.registerUndo(in: editor, at: range.location, replacing: changed, with: source.text.attributedSubstring(from: range),
                          selection: source.selection, inverseSelection: selection)
        undo.endUndoGrouping()
        editor.setSelectedRange(selection)
        editor.breakUndoCoalescing()
        synchronizeResult(editor.string)
        invalidate()
        return true
    }

    private static func registerUndo(in editor: NSTextView, at location: Int, replacing current: NSAttributedString,
                                     with replacement: NSAttributedString, selection: NSRange, inverseSelection: NSRange) {
        editor.undoManager?.registerUndo(withTarget: editor) { editor in
            MainActor.assumeIsolated {
                let range = NSRange(location: location, length: current.length)
                guard editor.window != nil, let storage = editor.textStorage, NSMaxRange(range) <= storage.length,
                      storage.attributedSubstring(from: range).string.utf16.elementsEqual(current.string.utf16) else { return }
                Self.registerUndo(in: editor, at: location, replacing: replacement, with: current,
                                  selection: inverseSelection, inverseSelection: selection)
                storage.replaceCharacters(in: range, with: replacement)
                editor.setSelectedRange(selection)
            }
        }
    }

    func routeKey(_ event: NSEvent) -> Bool {
        guard let source, current(source) != nil else { return false }
        let modifiers = event.modifierFlags.intersection(ResultWriteAction.relevantModifiers)
        if event.keyCode == UInt16(kVK_Tab), modifiers.isEmpty {
            guard let id = hoveredID else { return false }
            return apply(.replace, to: id)
        }
        guard modifiers == ResultWriteAction.eventModifiers,
              let character = event.charactersIgnoringModifiers?.lowercased(), let action = Action(rawValue: character) else { return false }
        let id = hoveredID ?? suggestions.first(where: { $0.range == source.selection })?.id
            ?? (suggestions.count == 1 ? suggestions.first?.id : nil)
        guard let id else { return false }
        return apply(action, to: id)
    }
}
