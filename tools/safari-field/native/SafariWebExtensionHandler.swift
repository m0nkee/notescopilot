import SafariServices

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let containingApp: SafariFieldPeer? = {
        let suffix = ".Extension"
        guard let identifier = Bundle.main.bundleIdentifier, identifier.hasSuffix(suffix) else { return nil }
        return SafariFieldPeer(expectedIdentifier: String(identifier.dropLast(suffix.count)))
    }()

    func beginRequest(with context: NSExtensionContext) {
        guard let info = (context.inputItems.first as? NSExtensionItem)?.userInfo,
              let body = info[SFExtensionMessageKey],
              JSONSerialization.isValidJSONObject(body),
              let encoded = try? JSONSerialization.data(withJSONObject: body),
              encoded.count <= SafariFieldWire.limit,
              var request = try? JSONDecoder().decode(SafariFieldWire.Request.self, from: encoded),
              let location = SafariFieldWire.appGroupSocket(),
              let peer = Self.containingApp else {
            complete(context, reply: .init())
            return
        }
        // Browser profile identity comes only from Safari, never from JavaScript.
        let profile = info[SFExtensionProfileKey]
        request.profile = (profile as? UUID) ?? (profile as? String).flatMap(UUID.init(uuidString:))
        let message = request
        DispatchQueue.global(qos: .utility).async {
            self.complete(context, reply: SafariFieldWire.exchange(message, at: location, peer: peer))
        }
    }

    private func complete(_ context: NSExtensionContext, reply: SafariFieldWire.Reply) {
        let item = NSExtensionItem()
        let data = try? JSONEncoder().encode(reply)
        item.userInfo = [SFExtensionMessageKey: data.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? ["granted": false]]
        context.completeRequest(returningItems: [item])
    }
}
