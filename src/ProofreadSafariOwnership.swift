import AppKit

/// Attributes a live Safari reservation to the AX editor seen at handoff.
/// The editor lock still protects write access when Safari omits AX metadata.
@MainActor
final class ProofreadSafariOwnership {
    static let shared = ProofreadSafariOwnership()

    private struct Binding {
        let lease: UUID
        let host: ProofreadHost
        let fieldID: String
    }

    private var binding: Binding?
    private let identifier: (ProofreadHost) -> String?

    init(identifier: @escaping (ProofreadHost) -> String? = {
        AXText.attribute($0.field, "AXDOMIdentifier") as? String
    }) {
        self.identifier = identifier
    }

    func bind(lease: UUID, host: ProofreadHost, pageURL: String, fieldID: String) {
        guard host.scope == "com.apple.Safari", host.page != nil,
              ProofreadFieldPolicy.matchesSafariField(pageURL: pageURL, fieldID: fieldID,
                                                      axURL: host.document, axID: identifier(host)) else { return }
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
