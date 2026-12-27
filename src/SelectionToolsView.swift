import ApplicationServices
import SwiftUI

/// The launcher stays passive. Once opened, the panel owns its command keys
/// through the normal window responder chain, including for macOS Services.
final class SelectionKeyPanel: NSPanel {
    static let instructionKey = "i"
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
    weak var instructionField: NSTextField?
    weak var localDraftInstruction: NSTextField?
    var localDraftKey: ((NSEvent) -> Bool)?
    var performToolKey: ((String) -> Bool)?
    var performResultKey: ((ResultWriteAction) -> Bool)?
    var dismiss: (() -> Void)?
    var onClose: (() -> Void)?
    /// Escape leaves the active editor after the input method has finished composing.
    var cancelEditing: (() -> Void)?
    private var consumedKey: UInt16?
    private weak var resultUndoEditor: NSTextView?
    private weak var resultUndoManager: UndoManager?
    var hasMarkedText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() == true }

    var hasSelectedConversationText: Bool {
        guard let editor = firstResponder as? NSTextView, editor.selectedRange().length > 0 else { return false }
        guard let owner = editor.isFieldEditor ? editor.delegate as? NSView : editor else { return false }
        return sequence(first: owner, next: \.superview).contains { $0 is ConversationDocumentScroll }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func close() {
        onClose?()
        super.close()
    }

    var reviewScrollPositions: [NSPoint] {
        scrollViews(in: contentView).map { $0.contentView.bounds.origin }
    }

    func restoreReviewScroll(_ positions: [NSPoint]) {
        for (scroll, point) in zip(scrollViews(in: contentView), positions) {
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(
                NSRect(origin: point, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func scrollViews(in view: NSView?) -> [NSScrollView] {
        guard let view, !(view is ConversationDocumentScroll) else { return [] }
        return ([view as? NSScrollView].compactMap { $0 }) + view.subviews.flatMap { scrollViews(in: $0) }
    }

    func focusInstruction() -> Bool {
        // Returning from review creates a fresh hosting view. Attach its
        // native field before routing a rapidly following I keystroke.
        contentView?.layoutSubtreeIfNeeded()
        guard let field = instructionField, field.window === self,
              makeFirstResponder(field), let editor = field.currentEditor() else { return false }
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        return true
    }

    var resultEditor: NSTextView? {
        // Process the mode change now. A second keyDown can arrive before the next SwiftUI layout.
        guard let host = contentView?.subviews.first as? NSHostingView<SelectionToolsView> else { return nil }
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        return editor(in: host)
    }

    func focusResultEditor() {
        guard let resultEditor, makeFirstResponder(resultEditor) else { return }
        retainResultUndoBinding(for: resultEditor)
    }

    func retainResultUndoBinding(for editor: NSTextView) {
        guard resultUndoEditor !== editor || resultUndoManager !== editor.undoManager else { return }
        let center = NotificationCenter.default
        center.removeObserver(self, name: .NSUndoManagerDidUndoChange, object: resultUndoManager)
        center.removeObserver(self, name: .NSUndoManagerDidRedoChange, object: resultUndoManager)
        resultUndoEditor = editor
        resultUndoManager = editor.undoManager
        guard let undo = resultUndoManager else { return }
        center.addObserver(self, selector: #selector(resultUndoChanged), name: .NSUndoManagerDidUndoChange, object: undo)
        center.addObserver(self, selector: #selector(resultUndoChanged), name: .NSUndoManagerDidRedoChange, object: undo)
    }

    @objc private func resultUndoChanged() {
        // AppKit restores text storage without publishing to the SwiftUI TextEditor binding.
        guard let editor = resultUndoEditor, editor.window === self else { return }
        editor.didChangeText()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, consumedKey == event.keyCode {
            consumedKey = nil
            return
        }
        guard event.type == .keyDown, isKeyWindow, acceptsKeyboard else { super.sendEvent(event); return }
        if event.isARepeat, consumedKey == event.keyCode { return }
        if !event.isARepeat { consumedKey = nil }
        guard !event.isARepeat else { super.sendEvent(event); return }
        let editor = firstResponder as? NSTextView
        if editor?.hasMarkedText() == true {
            super.sendEvent(event)
            return
        }
        if let localDraftKey {
            if localDraftKey(event) { markHandled(event.keyCode) }
            else { super.sendEvent(event) }
            return
        }
        let modifiers = event.modifierFlags.intersection(ResultWriteAction.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let action = ResultWriteAction.shortcut(key, modifiers: modifiers, repeatKey: false, hasMarkedText: false)
        let writeKey = key == "a" || key.flatMap(ResultWriteAction.init(rawValue:)) != nil
        let commandMayWrite = modifiers.isEmpty && editor?.isEditable != true && writeKey
        if hasSelectedConversationText && (action != nil || (modifiers.isEmpty && (writeKey || key == "c"))) {
            super.sendEvent(event)
            return
        }
        if action != nil || commandMayWrite {
            let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
            guard AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                        candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
            else { super.sendEvent(event); return }
        }
        if let action, performResultKey?(action) == true {
            markHandled(event.keyCode)
            return
        }
        guard modifiers.isEmpty else { super.sendEvent(event); return }
        if event.keyCode == 53, cancelEditing != nil || dismiss != nil {
            cancelOperation(nil)
        } else {
            guard editor?.isEditable != true, let key,
                  performToolKey?(key) == true else { super.sendEvent(event); return }
        }
        markHandled(event.keyCode)
    }

    private func markHandled(_ code: UInt16) {
        consumedKey = code
        #if NC_APP
        KeywordListener.shared.trackHandledPanelKey(code)
        #endif
    }

    override func cancelOperation(_ sender: Any?) {
        if let editor = firstResponder as? NSTextView, editor.isEditable {
            if !editor.hasMarkedText() {
                if let cancelEditing {
                    cancelEditing()
                } else {
                    makeFirstResponder(nil)
                }
            }
        } else {
            dismiss?()
        }
    }
}

private final class InstructionField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? SelectionKeyPanel)?.instructionField = self
    }
}

private struct SelectionInstructionField: NSViewRepresentable {
    @ObservedObject private var localization = L10n.shared
    @Binding var text: String
    let standalone: Bool
    let followUp: Bool
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = InstructionField()
        field.bezelStyle = .roundedBezel
        field.controlSize = .small
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.lineBreakMode = .byTruncatingTail
        (field.cell as? NSTextFieldCell)?.usesSingleLineMode = true
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = L10n.text(followUp ? "Ask a follow-up…" : standalone ? "What would you like to do?" : "Describe the change you want…")
        field.setAccessibilityLabel(L10n.text("Custom Instruction"))
        field.setAccessibilityHelp(L10n.text(standalone
            ? "Type an instruction and press Return to run it"
            : "Press I to enter an instruction, then Return to run it"))
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SelectionInstructionField
        init(_ parent: SelectionInstructionField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
        @objc func submit(_ sender: NSTextField) {
            guard (sender.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            parent.text = sender.stringValue
            parent.submit()
        }
    }
}

/// A nonactivating panel receives its first click directly in this AppKit button.
final class SelectionLauncherButton: NSButton {
    static var displayName: String { L10n.text("Copilot Writing Tools") }
    static let size = NSSize(width: 198, height: 32)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }

    init(target: AnyObject, action: Selector, showsDoubleM: Bool = true) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        let label = Self.displayName
        title = label
        setAccessibilityLabel(label)
        toolTip = showsDoubleM ? L10n.format("Open %@ (M M)", label) : label
        setAccessibilityHelp(L10n.text(showsDoubleM ? "Press M twice within 0.35 seconds, or click."
                                                        : "Click to open Writing Tools."))
        image = NSImage(systemSymbolName: "book", accessibilityDescription: nil)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        imagePosition = .imageLeading
        imageHugsTitle = true
        isBordered = false
        contentTintColor = .labelColor
        controlSize = .regular
        let caption = NSMutableAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ])
        if showsDoubleM {
            caption.append(NSAttributedString(string: "   M M", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]))
        }
        attributedTitle = caption
        self.target = target
        self.action = action
        // Open on the press, as a menu button does. The host can withdraw its
        // selection or redirect mouse-up when a nonactivating panel takes focus.
        sendAction(on: .leftMouseDown)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // The host can be any colour, even when its appearance differs from ours.
        let bezel = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        NSColor.controlBackgroundColor.setFill()
        bezel.fill()
        if isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            bezel.fill()
        }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        NSColor.labelColor.withAlphaComponent(highContrast ? 0.9 : 0.6).setStroke()
        bezel.lineWidth = highContrast ? 2 : 1.5
        bezel.stroke()
        super.draw(dirtyRect)
    }
}

struct SelectionToolsView: View {
    @ObservedObject private var localization = L10n.shared
    @ObservedObject private var memoryAutomation = LocalMemoryAutomation.shared
    @ObservedObject var model: SelectionAIPanel
    var idealWidth: CGFloat
    var measuring = false
    @AccessibilityFocusState private var followUpFocused: Bool
    @FocusState private var followUpKeyboardFocused: Bool
    @FocusState private var localDraftKeyboardFocused: Bool
    @AccessibilityFocusState private var localDraftFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let session = model.localDraft {
                LocalDraftWorkspaceView(session: session, close: model.completeLocalDraftClose,
                                        canOpenModelSettings: model.canOpenLocalDraftModelSettings)
            } else if measuring {
                contents(width: idealWidth - 24)
            } else if showsConversation {
                GeometryReader { viewport in
                    conversation(compact: viewport.size.width < 400)
                }
            } else {
                GeometryReader { viewport in
                    let resultHeight = model.phase == .review ? viewport.size.height : nil
                    ScrollView {
                        contents(width: viewport.size.width).frame(minHeight: resultHeight, idealHeight: resultHeight,
                                       alignment: .topLeading)
                            .padding(4)
                    }
                    .padding(-4) // Leave room for native focus rings outside a control's bounds.
                }
            }
            if model.localDraft == nil, model.phase == .working {
                generationActions
            }
            if model.localDraft == nil, model.phase == .review {
                Group {
                    if model.confirmingDetachedDiscard {
                        detachedDiscardConfirmation
                    } else {
                        ViewThatFits(in: .horizontal) {
                            reviewActions(compact: false)
                            reviewActions(compact: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .disabled(model.writing)
            }
            if model.localDraft == nil, !model.modifiedWriteHints.isEmpty {
                Text(verbatim: model.modifiedWriteHints.joined(separator: "  ·  "))
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(12)
        .frame(minWidth: 0, idealWidth: idealWidth, maxWidth: .infinity,
               minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.locale, localization.locale)
        .controlSize(.small)
        .onAppear {
            if model.canEnterLocalDraft && model.returnedFromLocalDraft {
                localDraftKeyboardFocused = true
                localDraftFocused = true
            } else if model.returnedFromFollowUp && model.reviewMode != .edit {
                followUpFocused = true
                followUpKeyboardFocused = true
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.22)))
    }

    private var showsConversation: Bool {
        (model.phase == .review && model.reviewMode == .preview && !model.reviewModes.isEmpty) ||
            (model.phase == .menu && model.isComposingFollowUp) ||
            (model.phase == .working && model.hasPreviousDraft)
    }

    private func conversation(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.phase == .review {
                reviewContext
                reviewPicker(compact: compact)
            }
            ConversationResultsView(document: ConversationDocument(earlier: model.displayEarlierTurns,
                question: model.displayQuestion, answer: model.displayAnswer, editedDrafts: model.displayEditedDrafts,
                locale: localization.locale), state: model.conversationScroll, session: model.displaySession)
                .frame(minHeight: 40, maxHeight: .infinity)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
            HStack {
                reviewFeedback(maxLines: 1)
                if let usage = model.memoryUsage {
                    Text(usage).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityIdentifier("copilotMemory.used")
                }
                Spacer(minLength: 0)
                ConversationLatestButton(scroll: model.conversationScroll)
            }
            if model.isComposingFollowUp {
                instructionField
                HStack {
                    Text(model.resultMayContainMemory ? L10n.text("Review before sharing the previous draft") :
                         L10n.format("Follow-up, draft and conversation → %@", model.modelDestination))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if !model.isStandaloneSession {
                        Menu(L10n.text("Tools")) {
                            ForEach(selectionQuickActions, id: \.name) { action in
                                Button(action.displayName) { model.run(action) }
                            }
                        }.fixedSize()
                    }
                    Button(L10n.text("Back"), action: model.cancelFollowUp)
                }
            }
        }
    }

    private func contents(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.phase {
            case .menu: menu
            case .working:
                if model.hasPreviousDraft {
                    Text(verbatim: model.result)
                        .font(.callout).lineLimit(3).accessibilityLabel(L10n.text("Previous draft"))
                } else if !model.isStandaloneSession { excerpt }
            case .review: review(compact: width < 400)
            case .unavailable:
                feedback
                Button(L10n.text("Read Selection Again"), action: model.openTools)
            case .launcher: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var generationActions: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(model.isRunningFollowUp ? L10n.text("Following up…")
                 : model.action.map { L10n.format("Running %@…", $0.displayName) } ?? L10n.text("Working…"))
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if model.hasPreviousDraft {
                Button(L10n.text(model.isRunningFollowUp ? "Stop Follow-up" : "Stop Generation"), action: model.stopGeneration)
            } else {
                Button(L10n.text("Cancel"), action: model.dismiss)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "book").foregroundStyle(Color.accentColor)
            Text(model.localDraft != nil ? L10n.text("Skills & Memory")
                 : model.phase == .review ? (model.action?.displayName ?? L10n.text("Result"))
                 : SelectionLauncherButton.displayName)
                .font(.headline)
            Spacer()
            if model.localDraft != nil {
                Button(L10n.text("Back to Writing Tools"), action: model.closeLocalDraft)
            } else if let source = model.sourceName {
                Text(L10n.format(model.original.count == 1 ? "%@ · %lld character" : "%@ · %lld characters",
                                 source, Int64(model.original.count))).lineLimit(1)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.localDraft == nil && (model.phase == .review || model.isComposingFollowUp) {
                Menu {
                    memoryToggle
                    pauseMemoryToggle
                    manageMemoryButton
                } label: {
                    Image(systemName: model.reviewMemoryOnNextAction ? "bookmark.fill" : "bookmark")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(L10n.text("Local Memory"))
                .help(L10n.text("Use Memory on Next Action"))
            }
            Button(action: model.dismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Close Writing Tools"))
            .help(L10n.text("Close Writing Tools (Esc)"))
        }
    }

    private var menu: some View {
        Group {
            if model.isComposingFollowUp {
                Text(verbatim: model.result)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).accessibilityLabel(L10n.text("Previous draft"))
                instructionField
                Text(L10n.format("Follow-up, draft and conversation → %@", model.modelDestination))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                if model.isStandaloneSession {
                    Text(L10n.format("Instruction → %@", model.modelDestination))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    excerpt
                    Text(L10n.format("Selected text → %@", model.modelDestination))
                        .font(.caption).foregroundStyle(.secondary)
                    if !model.isChromeSession {
                        Text(L10n.text("The draft can be copied and pasted into your original app."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                instructionField
            }
            if model.hasPreviousDraft {
                Button(L10n.text("Return to Previous Draft"), action: model.returnToDraft)
            }
            if !model.isStandaloneSession {
                Divider()
                ForEach(SelectionQuickAction.Group.allCases, id: \.self) { group in
                    HStack(spacing: 6) {
                        Text(group.title).font(.caption).foregroundStyle(.secondary)
                            .frame(width: 32, alignment: .leading)
                        ForEach(selectionQuickActions.filter { $0.group == group }, id: \.name) { action in
                            if let key = action.shortcut {
                                shortcutButton(action.displayName, key: key) { model.run(action) }
                                    .help(L10n.format("%@ (%@)",
                                                      action.instruction == .translate ? WritingInstruction.translationHint : action.displayName,
                                                      key.uppercased()))
                            }
                        }
                    }
                    if group == .read && !model.isChromeSession { explainContext }
                }
            }
            if !model.formats.isEmpty {
                Divider()
                Menu(L10n.text("Notes Formatting")) {
                    ForEach(model.formats, id: \.menuTitle) { item in
                        Button(item.label) { model.applyFormat(item) }
                    }
                }
                .fixedSize()
            }
            if !model.isComposingFollowUp { memoryControls }
            feedback
            if !model.isStandaloneSession {
                Text(L10n.text("Choose by letter · Return to run · Esc to go back"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var instructionField: some View {
        HStack(spacing: 6) {
            if !model.isStandaloneSession { keyHint(SelectionKeyPanel.instructionKey) }
            SelectionInstructionField(text: $model.customInstruction, standalone: model.isStandaloneSession,
                                      followUp: model.isComposingFollowUp, submit: model.runCustom)
                .frame(maxWidth: .infinity)
            Button(action: model.runCustom) { Image(systemName: "arrow.right") }
                .accessibilityLabel(L10n.text(model.isComposingFollowUp ? "Send Follow-up" : "Run Custom Instruction"))
                .disabled(model.customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if model.canEnterLocalDraft {
                Button(action: model.openLocalDraft) { Image(systemName: "plus") }
                    .help(L10n.text("Skills & Memory"))
                    .accessibilityLabel(L10n.text("Skills & Memory"))
                    .accessibilityIdentifier("localDraft.open")
                    .focused($localDraftKeyboardFocused)
                    .accessibilityFocused($localDraftFocused)
            }
        }
    }

    private var memoryControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { memoryToggle; Spacer(minLength: 4); manageMemoryButton }
                VStack(alignment: .leading, spacing: 4) { memoryToggle; manageMemoryButton }
            }
            pauseMemoryToggle
        }
        .controlSize(.small)
    }

    @ViewBuilder private var pauseMemoryToggle: some View {
        if memoryAutomation.referenceEnabled || memoryAutomation.learningEnabled {
            Toggle(L10n.text("Pause Automatic Memory for This Action"), isOn: $model.skipAutomaticMemory)
                .accessibilityIdentifier("copilotMemory.pause")
        }
    }

    private var memoryToggle: some View {
        Toggle(L10n.text("Use Memory on Next Action"), isOn: $model.reviewMemoryOnNextAction)
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .accessibilityIdentifier("copilotMemory.arm")
    }

    private var manageMemoryButton: some View {
        Button(L10n.text("Save or Manage Memory…"), action: model.manageCopilotMemory)
            .accessibilityIdentifier("copilotMemory.manage")
    }

    private var excerpt: some View {
        Text(verbatim: model.original).font(.callout).foregroundStyle(.secondary)
            .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func option(_ label: String, _ key: WritableKeyPath<ExplainOptions, Bool>, enabled: Bool = true) -> some View {
        Toggle(L10n.text(label), isOn: Binding(get: { enabled && model.explainOptions[keyPath: key] },
                                              set: { model.setExplainOption(key, $0) })).disabled(!enabled)
    }

    private var explainContext: some View {
        let preview = model.phase == .menu ? model.explainPreview : model.explainSent
        let fields = [(preview.application != nil, "Source"), (preview.title != nil, "Title"),
                      (preview.hasNearbyText, "Nearby text")].compactMap { enabled, label in
            enabled ? L10n.text(label) : nil
        }
        return VStack(alignment: .leading, spacing: 6) {
            Button(action: model.toggleExplainPreview) {
                HStack(spacing: 4) {
                    Image(systemName: model.explainExpanded ? "chevron.down" : "chevron.right")
                    Text(fields.isEmpty ? L10n.text("Explain Reference · Selection Only")
                         : L10n.format("Explain Reference · %@", fields.joined(separator: " · ")))
                }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            .accessibilityValue(L10n.text(model.explainExpanded ? "Expanded" : "Collapsed"))
            .help(L10n.text(model.phase == .menu ? "Preview what Explain will send" : "Reference sent with Explain"))
            if model.explainExpanded {
                if model.phase == .menu {
                    Text(L10n.text("These options apply only to Explain."))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        option("Source", \.source, enabled: model.explainAvailable.application != nil)
                        option("Title", \.title, enabled: model.explainOptions.source && model.explainAvailable.title != nil)
                        if model.explainAvailable.hasNearbyText {
                            option("Nearby text", \.nearby)
                        }
                    }
                }
                if model.phase == .review {
                    Text(L10n.format("Sent to %@", model.sentDestination)).font(.caption)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        previewField("Selection", model.original)
                        previewField("Application", preview.application)
                        previewField("Title", preview.title)
                        previewField("Before selection", preview.before)
                        previewField("After selection", preview.after)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 110)
                if model.phase == .menu && model.canRememberExplain {
                    Button(L10n.text(model.explainSaved ? "Saved for this app" : "Remember Explain options for this app"),
                           action: model.rememberExplain).disabled(model.explainSaved)
                }
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            model.updateOpenExplainPreview()
        }
    }

    @ViewBuilder private func previewField(_ label: String, _ text: String?) -> some View {
        if let text {
            Text(L10n.text(label)).font(.caption.bold())
            Text(verbatim: text).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func modeLabel(_ mode: SelectionAIPanel.ReviewMode, compact: Bool) -> String {
        let title: String
        switch mode {
        case .preview: title = "Preview"
        case .edit: title = "Edit"
        case .original: title = compact ? "Original" : "Original Selection"
        case .changes:
            if model.reviewMode == .changes { title = compact ? "Hide Diff" : "Hide Changes" }
            else { title = compact ? "Diff" : "Show Changes" }
        }
        return L10n.format("%@ (%@)", L10n.text(title), mode.rawValue.uppercased())
    }

    private func review(compact: Bool) -> some View {
        Group {
            reviewContext
            if !model.reviewModes.isEmpty {
                reviewPicker(compact: compact)
                switch model.reviewMode {
                case .preview:
                    ScrollView {
                        MarkdownPreview(text: model.result).padding(8)
                    }
                    .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                case .changes:
                    if let lines = model.diffLines {
                        Text(L10n.text("Line-by-line comparison")).font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(lines) { line in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(verbatim: line.kind == .removed ? "-" : line.kind == .added ? "+" : " ")
                                            .font(.system(.caption, design: .monospaced))
                                            .frame(width: 12)
                                        Text(verbatim: line.text)
                                            .font(.system(.caption, design: .monospaced))
                                            .textSelection(.enabled)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(Text(verbatim: line.text))
                                    .accessibilityValue(L10n.text(line.kind == .removed ? "Removed" : line.kind == .added ? "Added" : "Unchanged"))
                                    .background(line.kind == .removed ? Color.red.opacity(0.12)
                                                : line.kind == .added ? Color.green.opacity(0.12) : Color.clear)
                                }
                            }
                            .padding(6)
                        }
                        .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                        .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                    } else {
                        Text(L10n.text("Draft too long for a line-by-line comparison (over 1,000 lines)."))
                            .font(.callout)
                        HStack {
                            Button(L10n.text("Original Selection")) { model.selectReviewMode(.original) }
                            Button(L10n.text("Preview")) { model.selectReviewMode(.preview) }
                        }
                    }
                case .original:
                    shortcutButton(L10n.text("Copy Original Selection"), key: SelectionReviewKey.copy.rawValue) {
                        model.copy(original: true)
                    }
                    ScrollView {
                        Text(verbatim: model.original)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                case .edit:
                    Text(L10n.text("Press Esc to preview your edits"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: Binding(
                        get: { model.result },
                        set: { model.updateResult($0) }
                    ))
                    .font(.system(.callout, design: .default))
                    .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                    .scrollContentBackground(.hidden)
                    .background(.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
                    .disabled(model.writing || model.confirmingDetachedDiscard)
                    .accessibilityLabel(L10n.text("Edit AI Result"))
                    .accessibilityHint(L10n.text("Press Esc to preview your edits"))
                }
            }
            feedback
        }
    }

    @ViewBuilder private var reviewContext: some View {
        if model.explaining && !model.isChromeSession && model.hasSentExplain {
            explainContext
        }
        if model.isDetachedBrowserReview {
            Text(L10n.text("The browser session ended. Your edited draft is available to copy."))
                .font(.caption).foregroundStyle(.secondary)
        } else if model.isChromeSession {
            Text(model.browserFieldReviewHint)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func reviewPicker(compact: Bool) -> some View {
        Picker(L10n.text("View Text"), selection: Binding(
            get: { model.reviewMode }, set: { model.selectReviewMode($0) }
        )) {
            ForEach(model.reviewModes, id: \.self) { mode in
                Text(verbatim: modeLabel(mode, compact: compact))
                    .accessibilityLabel(Text(verbatim: modeLabel(mode, compact: false))).tag(mode)
            }
        }
        .labelsHidden().pickerStyle(.segmented)
        .help(model.reviewModes.map { modeLabel($0, compact: false) }.joined(separator: " · "))
        .disabled(model.writing)
    }

    private var detachedDiscardConfirmation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Discard your edited draft?")).font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button(L10n.text("Cancel"), action: model.cancelDetachedDiscard)
                Spacer(minLength: 4)
                Button(L10n.text("Discard Draft"), role: .destructive, action: model.discardDetachedDraft)
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func reviewActions(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            if model.needsConfiguration && model.result.isEmpty && !model.isChromeSession && !model.isDetachedBrowserReview {
                Button(L10n.text("Model Settings…")) {
                    model.hide()
                    NotificationCenter.default.post(name: .init("nc.openSettings"), object: nil)
                }
            }
            if model.isDetachedBrowserReview {
                Spacer(minLength: 0)
            } else if compact && !model.result.isEmpty {
                Menu {
                    Button(L10n.text(model.isStandaloneSession ? "Edit Instruction" : "Back to Tools"), action: model.chooseAnotherTool)
                    if model.action != nil { Button(L10n.text("Regenerate"), action: model.regenerate) }
                    if model.canInsert { Button(L10n.text(model.canAppendInChrome ? "Append" : "Insert"), action: model.insertResult) }
                    if model.canWrite { Button(L10n.text("Replace")) { model.writeResult(append: false) } }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .fixedSize()
                .accessibilityLabel(L10n.text("More Writing Actions"))
                .help(L10n.text("More Writing Actions"))
            } else {
                shortcutButton(L10n.text(model.isStandaloneSession ? "Edit Instruction" : "Back to Tools"),
                               key: SelectionReviewKey.back.rawValue, symbol: compact ? "arrow.uturn.backward" : nil,
                               action: model.chooseAnotherTool)
                if model.action != nil {
                    shortcutButton(L10n.text(model.result.isEmpty ? "Retry" : "Regenerate"),
                                   key: SelectionReviewKey.generate.rawValue, symbol: compact ? "arrow.clockwise" : nil,
                                   action: model.regenerate)
                }
            }
            if !model.result.isEmpty {
                Spacer(minLength: 4)
                if model.canFollowUp {
                    shortcutButton(L10n.text("Follow Up"), key: SelectionReviewKey.followUp.rawValue,
                                   action: model.beginFollowUp)
                    .focused($followUpKeyboardFocused)
                    .accessibilityFocused($followUpFocused)
                }
                if model.canInsert && !compact {
                    shortcutButton(L10n.text(model.canAppendInChrome ? "Append" : "Insert"),
                                   key: SelectionReviewKey.insert.rawValue, primary: !model.canWrite,
                                   symbol: compact ? "arrow.down.to.line" : nil, action: model.insertResult)
                        .help(model.insertHint)
                }
                if model.canWrite && !compact {
                    shortcutButton(L10n.text("Replace"), key: SelectionReviewKey.replace.rawValue,
                                   primary: model.action?.group == .edit,
                                   symbol: compact ? "arrow.left.arrow.right" : nil) { model.writeResult(append: false) }
                }
                shortcutButton(L10n.text("Copy Result"), key: model.reviewMode == .original ? "" : SelectionReviewKey.copy.rawValue,
                               primary: compact || !(model.canInsert || (model.canWrite && model.action?.group == .edit))) {
                    model.copy(original: false)
                }
            }
        }
    }

    private func keyHint(_ key: String) -> some View {
        Text(verbatim: key.uppercased()).font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }

    @ViewBuilder private func shortcutButton(_ title: String, key: String, primary: Bool = false, symbol: String? = nil,
                                            action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol) } else { Text(verbatim: title).lineLimit(1) }
                if !key.isEmpty { keyHint(key) }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text(key.isEmpty ? "" : L10n.format("Shortcut %@", key.uppercased())))
        .help(key.isEmpty ? title : L10n.format("%@ (%@)", title, key.uppercased()))
        if primary { button.buttonStyle(.borderedProminent) } else { button }
    }

    private var feedback: some View { reviewFeedback(maxLines: 4) }

    @ViewBuilder private func reviewFeedback(maxLines: Int) -> some View {
        if !model.status.isEmpty {
            Text(verbatim: model.status).font(.caption).foregroundStyle(.secondary)
                .lineLimit(maxLines).help(model.status)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
