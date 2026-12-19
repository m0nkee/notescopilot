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

    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var status = ""
    @Published private var hovered: UUID?
    private weak var editor: NSTextView?
    private weak var window: NSWindow?
    private var source: Source?
    private var deadline = TimeInterval.zero
    private var analysis: Task<Void, Never>?
    private var expiration: Task<Void, Never>?

    func check(in editor: NSTextView, window: NSWindow) {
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
        deadline = ProcessInfo.processInfo.systemUptime + 30
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(draftChanged), name: NSTextStorage.didProcessEditingNotification, object: storage)
        center.addObserver(self, selector: #selector(draftChanged), name: NSTextView.didChangeSelectionNotification, object: editor)
        center.addObserver(self, selector: #selector(draftChanged), name: NSWindow.didResignKeyNotification, object: window)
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
              !editor.hasMarkedText(), !IsSecureEventInputEnabled(), let undo = editor.undoManager else { return false }
        return undo.isUndoRegistrationEnabled && !undo.isUndoing && !undo.isRedoing
    }

    private func current(_ source: Source) -> NSTextView? {
        guard self.source?.id == source.id, ProcessInfo.processInfo.systemUptime < deadline,
              let editor, let window, Self.canEdit(editor, in: window),
              editor.selectedRange() == source.selection,
              let storage = editor.textStorage, storage.string.utf16.elementsEqual(source.text.string.utf16),
              storage.isEqual(to: source.text) else { return nil }
        return editor
    }

    func invalidate() {
        NotificationCenter.default.removeObserver(self)
        analysis?.cancel()
        expiration?.cancel()
        analysis = nil
        expiration = nil
        source = nil
        editor = nil
        window = nil
        if !suggestions.isEmpty { suggestions = [] }
        if hovered != nil { hovered = nil }
        if !status.isEmpty { status = "" }
    }

    @objc private func draftChanged() { invalidate() }

    func hover(_ id: UUID, entered: Bool) {
        if entered {
            guard suggestions.contains(where: { $0.id == id }) else { return }
            hovered = id
        } else if hovered == id {
            hovered = nil
        }
    }

    func canReplace(_ suggestion: Suggestion) -> Bool {
        guard let source, current(source) != nil, source.selection == suggestion.range || hovered == suggestion.id else { return false }
        return replacementAttributes(for: suggestion, in: source) != nil
    }

    var canInsert: Bool { source.flatMap(current)?.selectedRange().length == 0 }
    var canAppend: Bool { (source.flatMap(current)?.selectedRange().length ?? 0) > 0 }
    func offersTab(_ suggestion: Suggestion) -> Bool { hovered == suggestion.id && canReplace(suggestion) }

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
        guard let source, let editor = current(source), let undo = editor.undoManager,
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
        let text = NSAttributedString(string: suggestion.edit.new, attributes: style)
        editor.breakUndoCoalescing()
        undo.beginUndoGrouping()
        defer {
            undo.endUndoGrouping()
            editor.breakUndoCoalescing()
            invalidate()
        }
        guard editor.performValidatedReplacement(in: range, with: text) else { return false }
        editor.setSelectedRange(selection)
        return true
    }

    func routeKey(_ event: NSEvent) -> Bool {
        guard let source, current(source) != nil else { return false }
        let modifiers = event.modifierFlags.intersection(ResultWriteAction.relevantModifiers)
        if event.keyCode == UInt16(kVK_Tab), modifiers.isEmpty {
            guard let hovered, let suggestion = suggestions.first(where: { $0.id == hovered }),
                  offersTab(suggestion) else { return false }
            return apply(.replace, to: hovered)
        }
        guard modifiers == ResultWriteAction.eventModifiers,
              let character = event.charactersIgnoringModifiers?.lowercased(), let action = Action(rawValue: character) else { return false }
        let id = hovered ?? suggestions.first(where: { $0.range == source.selection })?.id
            ?? (suggestions.count == 1 ? suggestions.first?.id : nil)
        guard let id else { return false }
        return apply(action, to: id)
    }
}
