import ApplicationServices
import SwiftUI

/// The launcher stays passive. Once opened, the panel owns its command keys
/// through the normal window responder chain, including for macOS Services.
final class SelectionKeyPanel: NSPanel {
    static let instructionKey = "i"
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
    weak var instructionField: NSTextField?
    var performToolKey: ((String) -> Bool)?
    var performResultKey: ((ResultWriteAction) -> Bool)?
    weak var draftProofreading: ResultDraftProofreading?
    var dismiss: (() -> Void)?
    /// Escape leaves the active editor after the input method has finished composing.
    var cancelEditing: (() -> Void)?
    private var consumedKey: UInt16?
    private weak var resultUndoEditor: NSTextView?
    private weak var resultUndoManager: UndoManager?
    var hasMarkedText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() == true }

    deinit { NotificationCenter.default.removeObserver(self) }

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

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let previous = firstResponder
        let changed = super.makeFirstResponder(responder)
        if changed, firstResponder !== previous { draftProofreading?.invalidate() }
        return changed
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved:
            draftProofreading?.pointerMoved(event, in: self)
        case .scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            draftProofreading?.clearHover()
        default: break
        }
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
            draftProofreading?.invalidate()
            super.sendEvent(event)
            return
        }
        let modifiers = event.modifierFlags.intersection(ResultWriteAction.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let action = ResultWriteAction.shortcut(key, modifiers: modifiers, repeatKey: false, hasMarkedText: false)
        let draftWriteKey = draftProofreading != nil &&
            ((event.keyCode == 48 && modifiers.isEmpty) ||
             (modifiers == ResultWriteAction.eventModifiers && (key == "i" || key == "a" || key == "r")))
        let commandMayWrite = modifiers.isEmpty && editor?.isEditable != true &&
            (key == "a" || key.flatMap(ResultWriteAction.init(rawValue:)) != nil)
        if action != nil || commandMayWrite || draftWriteKey {
            let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
            guard AXText.permitsWriting(input: .current, hasNoMarkedText: true,
                                        candidateWindowIsAbsent: AXText.chineseCandidateWindowIsAbsent(in: application))
            else { super.sendEvent(event); return }
        }
        if draftProofreading?.routeKey(event) == true {
            markHandled(event.keyCode)
            return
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

    init(target: AnyObject, action: Selector) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        let label = Self.displayName
        title = label
        setAccessibilityLabel(label)
        toolTip = L10n.format("Open %@ (M M)", label)
        setAccessibilityHelp(L10n.format("Press M twice to open %@", label))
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
        caption.append(NSAttributedString(string: "   M M", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]))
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
    @ObservedObject var model: SelectionAIPanel
    var idealWidth: CGFloat
    var measuring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if measuring {
                contents(width: idealWidth - 24)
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
            if model.phase == .review {
                ViewThatFits(in: .horizontal) {
                    reviewActions(compact: false)
                    reviewActions(compact: true)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .disabled(model.writing)
            }
            if !model.modifiedWriteHints.isEmpty {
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.22)))
    }

    private func contents(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.phase {
            case .menu: menu
            case .working:
                if !model.isStandaloneSession { excerpt }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.action.map { L10n.format("Running %@…", $0.displayName) }
                         ?? L10n.text("Working…"))
                    Spacer()
                    Button(L10n.text("Cancel"), action: model.dismiss)
                }
            case .review: review(compact: width < 400)
            case .unavailable:
                feedback
                Button(L10n.text("Read Selection Again"), action: model.openTools)
            case .launcher: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "book").foregroundStyle(Color.accentColor)
            Text(model.phase == .review ? (model.action?.displayName ?? L10n.text("Result"))
                  : SelectionLauncherButton.displayName)
                .font(.headline)
            Spacer()
            if let source = model.sourceName {
                Text(L10n.format(model.original.count == 1 ? "%@ · %lld character" : "%@ · %lld characters",
                                 source, Int64(model.original.count))).lineLimit(1)
                    .font(.caption).foregroundStyle(.secondary)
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
            if !model.isStandaloneSession {
                excerpt
                if !model.isChromeSession { explainContext }
            }
            if model.isChromeSession {
                Text(L10n.text(model.isComposingFollowUp
                    ? "Your follow-up and this conversation use the configured writing model."
                    : model.isStandaloneSession
                        ? "Drafting sends your instruction to the configured writing model."
                        : "Running a writing action sends your selection to the configured writing model."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.isComposingFollowUp {
                Text(verbatim: model.result).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                if !model.isStandaloneSession { keyHint(SelectionKeyPanel.instructionKey) }
                SelectionInstructionField(text: $model.customInstruction, standalone: model.isStandaloneSession,
                                          followUp: model.isComposingFollowUp, submit: model.runCustom)
                    .frame(maxWidth: .infinity)
                Button(action: model.runCustom) { Image(systemName: "arrow.right") }
                    .accessibilityLabel(L10n.text("Run Custom Instruction"))
                    .disabled(model.customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                }
            }
            if !model.isStandaloneSession && !model.isChromeSession {
                HStack {
                    Button(L10n.text("Local Chinese Proofreading (Preview)")) { model.localFromSelection() }
                    if UserDefaults.standard.bool(forKey: ProofreadPreferences.review) {
                        Button(L10n.text("Review Again Locally")) { model.localFromSelection(deep: true) }
                    }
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
            feedback
            if !model.isStandaloneSession {
                Text(L10n.text("Choose by letter · Return to run · Esc to go back"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var excerpt: some View {
        Text(verbatim: model.original).font(.callout).foregroundStyle(.secondary)
            .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func option(_ label: String, _ key: WritableKeyPath<ExplainOptions, Bool>, enabled: Bool = true) -> some View {
        Toggle(L10n.text(label), isOn: Binding(get: { model.explainOptions[keyPath: key] },
                                              set: { model.setExplainOption(key, $0) })).disabled(!enabled)
    }

    private var explainContext: some View {
        let preview = model.explainPreview
        return VStack(alignment: .leading, spacing: 6) {
            Button(action: model.toggleExplainPreview) {
                HStack(spacing: 4) {
                    Image(systemName: model.explainExpanded ? "chevron.down" : "chevron.right")
                    Text(L10n.text(preview.fields.isEmpty ? "Context: selection only" : "Context: selection + reference"))
                }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            .help(L10n.text("Preview what Explain will send"))
            if model.explainExpanded {
                if model.phase == .menu {
                    HStack {
                        option("Source", \.source, enabled: model.explainAvailable.application != nil)
                        option("Title", \.title, enabled: model.explainOptions.source && model.explainAvailable.title != nil)
                        if model.explainAvailable.hasNearbyText {
                            option("Nearby text", \.nearby)
                        }
                    }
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
                .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                    model.updateOpenExplainPreview()
                }
                if model.phase == .menu && model.canRememberExplain {
                    Button(L10n.text(model.explainSaved ? "Saved for this app" : "Remember Explain options for this app"),
                           action: model.rememberExplain).disabled(model.explainSaved)
                }
            }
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
        case .original: title = "Original"
        case .changes:
            if model.reviewMode == .changes { title = compact ? "Hide Diff" : "Hide Changes" }
            else { title = compact ? "Diff" : "Show Changes" }
        }
        return L10n.format("%@ (%@)", L10n.text(title), mode.rawValue.uppercased())
    }

    private func review(compact: Bool) -> some View {
        Group {
            if model.explaining && !model.isChromeSession { explainContext }
            if model.isChromeSession {
                Text(model.browserFieldReviewHint)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.reviewModes.isEmpty {
                Picker(L10n.text("View Text"), selection: Binding(
                    get: { model.reviewMode }, set: { model.selectReviewMode($0) }
                )) {
                    ForEach(model.reviewModes, id: \.self) { mode in
                        Text(verbatim: modeLabel(mode, compact: compact)).tag(mode)
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
                .help(model.reviewModes.map { modeLabel($0, compact: false) }.joined(separator: " · "))
                .disabled(model.writing)
                switch model.reviewMode {
                case .preview:
                    ScrollView {
                        MarkdownPreview(text: model.result).padding(8)
                    }
                    .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                case .changes:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(model.diffLines) { line in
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
                                .background(line.kind == .removed ? Color.red.opacity(0.12)
                                            : line.kind == .added ? Color.green.opacity(0.12) : Color.clear)
                            }
                        }
                        .padding(6)
                    }
                    .frame(minHeight: 44, idealHeight: 124, maxHeight: .infinity)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                case .original:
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
                    .disabled(model.writing)
                    .accessibilityLabel(L10n.text("Edit AI Result"))
                    .accessibilityHint(L10n.text("Press Esc to preview your edits"))
                    DraftProofreadControls(draft: model.draftProofreading, check: model.checkResultDraft)
                }
            }
            feedback
        }
    }

    private func reviewActions(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            if model.needsConfiguration && model.result.isEmpty && !model.isChromeSession {
                Button(L10n.text("Model Settings…")) {
                    model.hide()
                    NotificationCenter.default.post(name: .init("nc.openSettings"), object: nil)
                }
            }
            shortcutButton(L10n.text(model.isChromeProofreading ? "Cancel" : model.isStandaloneSession ? "Edit Instruction" : "Back to Tools"),
                           key: SelectionReviewKey.back.rawValue, symbol: compact ? "arrow.uturn.backward" : nil,
                           action: model.chooseAnotherTool)
            if model.action != nil {
                shortcutButton(L10n.text(model.result.isEmpty ? "Retry" : "Regenerate"),
                               key: SelectionReviewKey.generate.rawValue, symbol: compact ? "arrow.clockwise" : nil,
                               action: model.regenerate)
            }
            if !model.result.isEmpty {
                Spacer(minLength: 4)
                if model.canFollowUp {
                    shortcutButton(L10n.text("Follow Up"), key: SelectionReviewKey.followUp.rawValue,
                                   symbol: compact ? "bubble.left" : nil, action: model.beginFollowUp)
                }
                if model.canInsert {
                    shortcutButton(L10n.text(model.canAppendInChrome ? "Append" : "Insert"),
                                   key: SelectionReviewKey.insert.rawValue, primary: !model.canWrite,
                                   symbol: compact ? "arrow.down.to.line" : nil, action: model.insertResult)
                        .help(model.insertHint)
                }
                if model.canWrite {
                    shortcutButton(L10n.text("Replace"), key: SelectionReviewKey.replace.rawValue,
                                   primary: model.action?.group == .edit,
                                   symbol: compact ? "arrow.left.arrow.right" : nil) { model.writeResult(append: false) }
                }
                let copyTitle = model.reviewMode == .original ? "Copy Original" : "Copy Result"
                shortcutButton(L10n.text(copyTitle), key: SelectionReviewKey.copy.rawValue,
                               primary: !(model.canInsert || (model.canWrite && model.action?.group == .edit)),
                               symbol: compact ? "doc.on.doc" : nil) { model.copyPreview() }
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
                keyHint(key)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text(L10n.format("Shortcut %@", key.uppercased())))
        .help(L10n.format("%@ (%@)", title, key.uppercased()))
        if primary { button.buttonStyle(.borderedProminent) } else { button }
    }

    @ViewBuilder private var feedback: some View {
        if !model.status.isEmpty {
            Text(verbatim: model.status).font(.caption).foregroundStyle(.secondary)
                .lineLimit(4).help(model.status)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DraftProofreadControls: View {
    @ObservedObject var draft: ResultDraftProofreading
    let check: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(L10n.text("Proofread Draft Text"), action: check).focusable(false)
            if !draft.status.isEmpty {
                Text(draft.status).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(draft.suggestions) { suggestion in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: suggestion.edit.old + " → " + suggestion.edit.new)
                    HStack {
                        if draft.canInsert { action(.insert, suggestion: suggestion) }
                        if draft.canAppend { action(.append, suggestion: suggestion) }
                        if draft.canReplace(suggestion) { action(.replace, suggestion: suggestion) }
                        if draft.offersTab(suggestion) { Text(verbatim: "Tab").font(.caption.monospaced()) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
                .background(DraftHoverRegion(draft: draft, id: suggestion.id))
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { _ in
                    draft.regionMoved(suggestion.id)
                }
                .onHover { if !$0 { draft.pointerLeft(suggestion.id) } }
                .onDisappear { draft.pointerLeft(suggestion.id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func action(_ action: ResultDraftProofreading.Action, suggestion: ResultDraftProofreading.Suggestion) -> some View {
        Button(action.title) {
            // SwiftUI is still handling the button's update transaction here.
            // Revalidate and commit at the next main-queue turn.
            DispatchQueue.main.async { draft.apply(action, to: suggestion.id) }
        }
        .focusable(false)
        .help(action.shortcut)
    }
}

private struct DraftHoverRegion: NSViewRepresentable {
    let draft: ResultDraftProofreading
    let id: UUID

    final class RegionView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> RegionView { RegionView() }

    func updateNSView(_ view: RegionView, context: Context) {
        draft.registerRegion(view, for: id, mountedAt: ProcessInfo.processInfo.systemUptime)
    }
}
