import AppKit

/// Attributes a live Safari reservation to the AX editor seen at handoff.
/// The editor lock still protects write access when Safari omits AX metadata.
@MainActor
final class ProofreadSafariOwnership {
    static let shared = ProofreadSafariOwnership()

    struct WindowGeometry: Equatable {
        let frame: CGRect
        let ambiguous: Bool
    }

    private struct Binding {
        let lease: UUID
        let host: ProofreadHost
        let fieldID: String
    }

    private var binding: Binding?
    private let identifier: @MainActor (ProofreadHost) -> String?
    private let windowGeometry: @MainActor (ProofreadHost) -> WindowGeometry?

    init(identifier: @escaping @MainActor (ProofreadHost) -> String? = {
        AXText.attribute($0.field, "AXDOMIdentifier") as? String
    }, windowGeometry: @escaping @MainActor (ProofreadHost) -> WindowGeometry? = ProofreadSafariOwnership.axWindowGeometry) {
        self.identifier = identifier
        self.windowGeometry = windowGeometry
    }

    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        if let rect = AXText.rect(AXText.attribute(element, "AXFrame")) { return rect }
        guard let position = AXText.attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = AXText.attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    static func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 4) -> Bool {
        abs(a.origin.x - b.origin.x) <= tolerance &&
            abs(a.origin.y - b.origin.y) <= tolerance &&
            abs(a.size.width - b.size.width) <= tolerance &&
            abs(a.size.height - b.size.height) <= tolerance
    }

    private static func axWindowGeometry(_ host: ProofreadHost) -> WindowGeometry? {
        guard AXText.attribute(host.window, kAXMinimizedAttribute) as? Bool != true,
              let frame = axFrame(host.window) else { return nil }
        let appElement = AXUIElementCreateApplication(host.app.processIdentifier)
        guard let raw = AXText.attribute(appElement, kAXWindowsAttribute) as? [AnyObject] else {
            return WindowGeometry(frame: frame, ambiguous: true)
        }
        let windows = raw.compactMap { item -> AXUIElement? in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
        if windows.count > 32 {
            return WindowGeometry(frame: frame, ambiguous: true)
        }
        for other in windows where !CFEqual(other, host.window) {
            if AXText.attribute(other, kAXMinimizedAttribute) as? Bool == true { continue }
            guard let otherFrame = axFrame(other) else {
                return WindowGeometry(frame: frame, ambiguous: true)
            }
            if framesMatch(frame, otherFrame, tolerance: 8) {
                return WindowGeometry(frame: frame, ambiguous: true)
            }
        }
        return WindowGeometry(frame: frame, ambiguous: false)
    }

    func bind(lease: UUID, host: ProofreadHost, pageURL: String, fieldID: String, windowFrame: CGRect? = nil) {
        guard host.scope == "com.apple.Safari", host.page != nil,
              let windowFrame,
              ProofreadFieldPolicy.matchesSafariField(pageURL: pageURL, fieldID: fieldID,
                                                      axURL: host.document, axID: identifier(host)),
              let geometry = windowGeometry(host), !geometry.ambiguous,
              Self.framesMatch(windowFrame, geometry.frame) else {
            clear(lease: lease)
            return
        }
        binding = Binding(lease: lease, host: host, fieldID: fieldID)
    }

    func clear(lease: UUID) {
        if binding?.lease == lease { binding = nil }
    }

    func pause(lease: UUID?, host: ProofreadHost) -> ProofreadInputPause {
        guard let binding, binding.lease == lease, host.same(as: binding.host),
              identifier(host) == binding.fieldID else { return .safariFieldHandoff }
        return .safariFieldAdapter
    }
}
