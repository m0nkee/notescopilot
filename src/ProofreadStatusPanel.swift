import AppKit

enum ProofreadCheckAction {
    case retry, resume, enableInApp, permissions, settings, suggestions, checkSelection

    var title: String {
        switch self {
        case .retry: return L10n.text("Check Current Sentence")
        case .resume: return L10n.text("Resume Live Proofreading")
        case .enableInApp: return L10n.text("Enable for This App")
        case .permissions: return L10n.text("Open Accessibility Settings")
        case .settings: return L10n.text("Open Proofreading Settings")
        case .suggestions: return L10n.text("Show Suggestions")
        case .checkSelection: return L10n.text("Check selected text")
        }
    }
}

@MainActor
final class ProofreadStatusPanel {
    private let badge = ProofreadPanel.make()
    private let details = ProofreadPanel.make()
    private var button: ProofreadButton?
    private var snapshot: ProofreadCheckReport?
    private var action: ProofreadCheckAction?
    private var sentenceTarget: LiveProofreadController.SentenceTarget?
    private var open = false
    private let toggle: () -> Void
    private let perform: (ProofreadCheckAction, LiveProofreadController.SentenceTarget?) -> Void
    private let badgeSize = CGSize(width: 27, height: 27)

    init(toggle: @escaping () -> Void,
         perform: @escaping (ProofreadCheckAction, LiveProofreadController.SentenceTarget?) -> Void) {
        self.toggle = toggle
        self.perform = perform
        badge.backgroundColor = .clear
        badge.isOpaque = false
        badge.hasShadow = false
        details.backgroundColor = .windowBackgroundColor
        details.hasShadow = true
    }

    var isOpen: Bool { open }
    var badgeFrame: CGRect? { badge.isVisible ? badge.frame : nil }

    func closeDetails() {
        open = false
        if details.isVisible { details.orderOut(nil) }
    }

    func hide() {
        closeDetails()
        if badge.isVisible { badge.orderOut(nil) }
    }

    func toggleDetails() {
        guard badge.isVisible else { return }
        if open { closeDetails() }
        else { open = true }
    }

    func render(_ report: ProofreadCheckReport, action: ProofreadCheckAction?,
                sentenceTarget: LiveProofreadController.SentenceTarget?,
                editor: CGRect, window: CGRect) -> Bool {
        let screens = NSScreen.screens.map(\.visibleFrame).sorted { a, b in
            func area(_ frame: CGRect) -> CGFloat {
                let overlap = frame.intersection(editor)
                return overlap.isNull ? 0 : overlap.width * overlap.height
            }
            return area(a) > area(b)
        }
        guard let screen = screens.first(where: {
            ProofreadStatusPlacement.frame(size: badgeSize, editor: editor, window: window, screen: $0) != nil
        }), let frame = ProofreadStatusPlacement.frame(size: badgeSize, editor: editor, window: window, screen: screen) else {
            hide()
            return false
        }
        if button == nil {
            let button = ProofreadButton(title: "", perform: toggle)
            button.bezelStyle = .circular
            button.imagePosition = .imageOnly
            button.focusRingType = .none
            badge.contentView = button
            self.button = button
        }
        let appearance: (symbol: String, color: NSColor)
        switch report.phase {
        case .checked where report.record?.suggestions == 0: appearance = ("checkmark", .systemGreen)
        case .checked: appearance = ("pencil", .systemBlue)
        case .settling, .checking, .preparing, .downloading, .verifyingModel, .loadingModel: appearance = ("ellipsis", .secondaryLabelColor)
        case .failed, .timedOut, .modelUnavailable, .permissions: appearance = ("exclamationmark", .systemOrange)
        default: appearance = ("info", .secondaryLabelColor)
        }
        if snapshot != report || button?.toolTip != report.title {
            button?.image = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: report.title)
            button?.contentTintColor = appearance.color
            button?.toolTip = report.title
            button?.setAccessibilityLabel(L10n.text("Proofreading Status"))
            button?.setAccessibilityValue(report.title)
        }
        display(badge, at: frame)
        if open {
            renderDetails(report, action: action, sentenceTarget: sentenceTarget,
                          editor: editor, window: window, screen: screen, badgeFrame: frame)
        }
        snapshot = report
        self.action = action
        self.sentenceTarget = sentenceTarget
        return true
    }

    private func renderDetails(_ report: ProofreadCheckReport, action: ProofreadCheckAction?,
                               sentenceTarget: LiveProofreadController.SentenceTarget?,
                               editor: CGRect, window: CGRect, screen: CGRect, badgeFrame: CGRect) {
        if snapshot != report || self.action != action || !details.isVisible ||
            self.sentenceTarget?.binding != sentenceTarget?.binding || self.sentenceTarget?.revision != sentenceTarget?.revision {
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 7
            stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
            let title = NSTextField(wrappingLabelWithString: report.title)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            title.preferredMaxLayoutWidth = 256
            stack.addArrangedSubview(title)
            if !report.details.isEmpty {
                let text = NSTextField(wrappingLabelWithString: report.details)
                text.font = .systemFont(ofSize: 12)
                text.textColor = .secondaryLabelColor
                text.preferredMaxLayoutWidth = 256
                stack.addArrangedSubview(text)
            }
            let actions = NSStackView()
            if let action {
                actions.addArrangedSubview(ProofreadButton(title: action.title) { [weak self] in
                    self?.perform(action, sentenceTarget)
                })
            }
            actions.addArrangedSubview(ProofreadButton(title: L10n.text("Close")) { [weak self] in self?.closeDetails() })
            stack.addArrangedSubview(actions)
            details.contentView = stack
            details.setAccessibilityLabel(L10n.text("Proofreading Status"))
        }
        guard let view = details.contentView, let frame = ProofreadStatusPlacement.frame(
            size: view.fittingSize, editor: editor, window: window, screen: screen,
            avoiding: badgeFrame.insetBy(dx: -4, dy: -4)
        ) else {
            closeDetails()
            button?.toolTip = L10n.text("See Check Current App in the NotesCopilot menu for details.")
            return
        }
        display(details, at: frame)
    }

    private func display(_ panel: NSPanel, at frame: CGRect) {
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
