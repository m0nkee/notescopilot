import AppKit
import SwiftUI

/// Retain the reading position when a writing-tools panel swaps its hosting view.
@MainActor
final class ConversationScrollState: ObservableObject {
    @Published fileprivate(set) var isAtLatest = true
    fileprivate var followsEnd = true
    fileprivate var offset: CGFloat = 0
    fileprivate var session: UUID?
    fileprivate weak var scroll: ConversationDocumentScroll?

    func showLatest() {
        scroll?.endReadingSelection()
        followsEnd = true
        scroll?.restorePosition()
    }

    fileprivate func updateButton() {
        // AppKit can call layout inside an NSViewRepresentable update.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isAtLatest != self.followsEnd else { return }
            self.isAtLatest = self.followsEnd
        }
    }
}

struct ConversationLatestButton: View {
    @ObservedObject var scroll: ConversationScrollState

    var body: some View {
        if !scroll.isAtLatest {
            LatestButton(scroll: scroll)
                .fixedSize()
        }
    }
}

private struct LatestButton: NSViewRepresentable {
    let scroll: ConversationScrollState

    func makeCoordinator() -> Target { Target(scroll: scroll) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Target.press))
        button.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        button.controlSize = .small
        button.imagePosition = .imageLeading
        button.setAccessibilityIdentifier("conversation.latest")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.title = L10n.text("Back to Latest")
        button.setAccessibilityLabel(button.title)
    }

    @MainActor final class Target: NSObject {
        let scroll: ConversationScrollState

        init(scroll: ConversationScrollState) { self.scroll = scroll }

        @objc func press() {
            scroll.showLatest()
        }
    }
}

struct ConversationDocument: View, Equatable {
    var earlier: [ConversationTurn] = []
    var question: String?
    var answer: String
    var editedDrafts: [String] = []
    var raw = false
    var emptyMessage: String?
    var locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(earlier) { turn in
                VStack(alignment: .leading, spacing: 8) {
                    if let question = turn.question { prompt(question) }
                    savedEdits(turn.editedDrafts)
                    heading(turn.question == nil ? "Initial Answer" : "Answer")
                    response(turn.answer)
                }
                Divider()
            }
            VStack(alignment: .leading, spacing: 8) {
                if let question { prompt(question) }
                savedEdits(editedDrafts)
                if !answer.isEmpty {
                    if question != nil || !earlier.isEmpty || !editedDrafts.isEmpty { heading("Latest Answer") }
                    response(answer)
                } else if let emptyMessage {
                    Text(verbatim: emptyMessage).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        // Use the same vertical size when SwiftUI measures the document and when it draws it.
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, locale)
    }

    private func heading(_ title: String) -> some View {
        Text(L10n.text(title)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func prompt(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            heading("Your Question")
            Text(verbatim: text).font(.callout).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder private func savedEdits(_ drafts: [String]) -> some View {
        ForEach(Array(drafts.enumerated()), id: \.offset) { _, draft in
            heading("Edited Draft Before Regeneration")
            Text(verbatim: draft).font(.callout).textSelection(.enabled)
        }
    }

    @ViewBuilder private func response(_ text: String) -> some View {
        // Keep trailing blank lines in the draft and copy payload, outside of the scroll layout.
        let end = text.lastIndex { !$0.isWhitespace }.map { last in
            text[last...].firstIndex(where: \.isNewline) ?? text.endIndex
        } ?? text.startIndex
        let preview = String(text[..<end])
        if raw {
            Text(verbatim: preview).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
        } else {
            MarkdownPreview(text: preview, inConversation: true)
        }
    }
}

struct ConversationResultsView: NSViewRepresentable {
    let document: ConversationDocument
    let state: ConversationScrollState
    let session: UUID

    func makeNSView(context: Context) -> ConversationDocumentScroll {
        ConversationDocumentScroll(document: document)
    }

    func updateNSView(_ view: ConversationDocumentScroll, context: Context) {
        view.update(document: document, state: state, session: session)
    }
}

private final class ConversationDocumentContainer: NSView {
    override var isFlipped: Bool { true }
}

/// As the response grows, the clip view either stays at its reading offset or pins to its end.
final class ConversationDocumentScroll: NSScrollView {
    private let host: NSHostingController<ConversationDocument>
    private let container = ConversationDocumentContainer()
    private weak var state: ConversationScrollState?
    private var viewport: NSSize = .zero
    private var measuring = false
    private var documentChanged = true

    init(document: ConversationDocument) {
        host = NSHostingController(rootView: document)
        super.init(frame: .zero)
        host.sizingOptions = []
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        documentView = container
        container.addSubview(host.view)
        setAccessibilityIdentifier("conversation.results")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(document: ConversationDocument, state: ConversationScrollState, session: UUID) {
        self.state = state
        state.scroll = self
        if state.session != session {
            state.session = session
            state.offset = 0
            state.followsEnd = true
            state.updateButton()
            documentChanged = true
        }
        if host.rootView != document {
            host.rootView = document
            documentChanged = true
        }
        if documentChanged { needsLayout = true }
    }

    override func layout() {
        measuring = true
        super.layout()
        let size = contentView.bounds.size
        if size.width > 0, size.height > 0, documentChanged || viewport != size {
            viewport = size
            let height = host.sizeThatFits(in: NSSize(width: size.width, height: .greatestFiniteMagnitude)).height
            container.frame = NSRect(origin: .zero, size: NSSize(width: size.width, height: max(size.height, ceil(height))))
            host.view.frame = NSRect(origin: .zero, size: NSSize(width: size.width, height: ceil(height)))
            documentChanged = false
            restorePosition()
        }
        measuring = false
    }

    fileprivate func restorePosition() {
        guard let state, state.scroll === self else { return }
        let end = max(0, container.frame.height - contentView.bounds.height)
        let y = state.followsEnd ? end : min(end, state.offset)
        contentView.scroll(to: NSPoint(x: 0, y: y))
        reflectScrolledClipView(contentView)
        state.updateButton()
    }

    fileprivate func endReadingSelection() {
        guard let window, let editor = window.firstResponder as? NSTextView,
              !editor.isEditable, !editor.hasMarkedText(),
              editor.isDescendant(of: container) ||
                (editor.delegate as? NSView)?.isDescendant(of: container) == true else { return }
        window.makeFirstResponder(nil)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        guard !measuring, !documentChanged, let state, state.scroll === self,
              clipView.bounds.size == viewport else { return }
        state.offset = max(0, clipView.bounds.minY)
        state.followsEnd = container.frame.height - clipView.bounds.maxY <= 6
        state.updateButton()
    }
}
