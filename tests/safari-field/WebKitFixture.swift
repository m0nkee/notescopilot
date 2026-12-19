import AppKit
import Darwin
import WebKit

@MainActor
final class FixtureNative: NSObject, WKScriptMessageHandlerWithReply {
    let socket: URL
    let document = UUID()

    let writing: SafariWritingFixture?

    init(socket: URL, writing: SafariWritingFixture?) { self.socket = socket; self.writing = writing }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        if let body = message.body as? [String: Any], let log = body["fixtureLog"] as? String {
            fputs("WebKit fixture: \(log)\n", stderr)
            replyHandler(true, nil)
            return
        }
        if let body = message.body as? [String: Any], let action = body["writingAction"] as? [String: Any] {
            replyHandler(writing?.inspect(action), nil)
            return
        }
        guard let body = message.body as? [String: Any],
              let textID = body["id"] as? String, let id = UUID(uuidString: textID),
              let kind = body["kind"] as? String, let wireKind = SafariFieldWire.Kind(rawValue: kind) else {
            replyHandler(nil, "invalid fixture request")
            return
        }
        let page = (body["document"] as? String).flatMap(UUID.init(uuidString:)) ?? document
        var request = SafariFieldWire.Request(kind: wireKind, id: id, document: page)
        request.text = body["text"] as? String
        request.live = body["live"] as? Bool
        request.lease = (body["lease"] as? String).flatMap(UUID.init(uuidString:))
        if let command = body["command"], let encoded = try? JSONSerialization.data(withJSONObject: command) {
            request.command = try? JSONDecoder().decode(ChromeFieldDesktopMessage.self, from: encoded)
        }
        Task {
            let reply = await Task.detached { [socket] in SafariFieldWire.exchange(request, at: socket) }.value
            let data = try? JSONEncoder().encode(reply)
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            replyHandler(object, nil)
        }
    }
}

@MainActor
final class WebKitFixture: NSObject, WKNavigationDelegate {
    let bridge: SafariFieldBridge
    let webView: WKWebView
    let window: NSWindow
    let report: URL
    let appID: UUID
    let writing: SafariWritingFixture?

    init(model: URL, root: URL, fixture: URL, scripts: [URL]) throws {
        let store = try ProofreadModelStore.standard()
        let socket = root.appendingPathComponent("s")
        let ownership = root.appendingPathComponent("ownership")
        let endpoint = ProcessInfo.processInfo.environment["NC_SAFARI_WRITING_TEST_ENDPOINT"]
        let writing = try endpoint.map { try SafariWritingFixture(endpoint: $0, root: root) }
        self.writing = writing
        guard let bridge = SafariFieldBridge(socket: socket,
            engine: LocalProofreader(pack: model, digest: store.index.modelManifestSHA256),
            ownershipDirectory: ownership, desktopHarness: writing?.harness, frontPID: { getpid() }) else { throw CocoaError(.fileWriteUnknown) }
        self.bridge = bridge
        report = root.appendingPathComponent("webkit-report.json")
        appID = UUID()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.userContentController.addScriptMessageHandler(
            FixtureNative(socket: socket, writing: writing), contentWorld: .page, name: "fixtureNative")
        for script in scripts {
            try configuration.userContentController.addUserScript(.init(
                source: String(contentsOf: script, encoding: .utf8), injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 880, height: 680), configuration: configuration)
        window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.makeFirstResponder(webView)
        super.init()
        webView.navigationDelegate = self
        fputs("WebKit startup PID \(getpid()) window \(window.windowNumber) visible \(window.isVisible)\n", stderr)
        if let endpoint, let location = URL(string: endpoint) {
            webView.load(URLRequest(url: location.deletingLastPathComponent().appendingPathComponent("field")))
        } else {
            try webView.loadHTMLString(String(contentsOf: fixture, encoding: .utf8),
                                       baseURL: URL(string: "http://127.0.0.1:9/fixture/"))
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fputs("WebKit provisional navigation failed: \(error)\n", stderr)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fputs("WebKit content process exited\n", stderr)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        fputs("WebKit navigation finished: \(webView.url?.absoluteString ?? "-")\n", stderr)
        Task { @MainActor in
            do {
                let result = try await webView.callAsyncJavaScript(
                    writing == nil ? "return await globalThis.runSafariFieldFixture()" :
                        "return await globalThis.runSafariWritingFixture()", arguments: [:], contentWorld: .page)
                let report: [String: Any] = [
                    "pid": getpid(), "window": window.windowNumber, "visible": window.isVisible,
                    "url": webView.url?.absoluteString ?? "", "driver": "WKWebView",
                    "appSession": appID.uuidString, "cases": result ?? NSNull()
                ]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: self.report)
                let cases = result as? [[String: Any]] ?? []
                webView.stopLoading()
                window.close()
                self.bridge.stop()
                self.writing?.cleanup()
                exit(!cases.isEmpty && cases.allSatisfy { $0["passed"] as? Bool == true } ? 0 : 1)
            } catch {
                fputs("WebKit fixture failed: \(error)\n", stderr)
                webView.stopLoading()
                window.close()
                self.bridge.stop()
                self.writing?.cleanup()
                exit(1)
            }
        }
    }
}

@main
struct FixtureMain {
    @MainActor
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard urls.count >= 4 else { exit(2) }
        if CommandLine.arguments.contains("--wire") {
            try exerciseWire(model: urls[0], root: urls[1])
            app.run()
            return
        }
        let fixture = try WebKitFixture(model: urls[0], root: urls[1], fixture: urls[2], scripts: Array(urls.dropFirst(3)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 115) {
            fixture.webView.stopLoading()
            fixture.window.close()
            fixture.bridge.stop()
            fixture.writing?.cleanup()
            fputs("WebKit fixture deadline\n", stderr)
            exit(3)
        }
        withExtendedLifetime(fixture) { app.run() }
    }
}

extension FixtureMain {
    @MainActor
    static func exerciseWire(model: URL, root: URL) throws {
        let store = try ProofreadModelStore.standard()
        let socket = root.appendingPathComponent("wire")
        let ownership = root.appendingPathComponent("wire-ownership")
        var foreground: pid_t? = getpid()
        guard let bridge = SafariFieldBridge(socket: socket,
            engine: LocalProofreader(pack: model, digest: store.index.modelManifestSHA256),
            ownershipDirectory: ownership, frontPID: { foreground }) else { throw CocoaError(.fileWriteUnknown) }
        Task { @MainActor in
            let lease = UUID(), profile = UUID(), document = UUID()
            var results: [[String: Any]] = []
            func record(_ name: String, _ passed: Bool) { results.append(["name": name, "passed": passed]) }
            func query(_ kind: SafariFieldWire.Kind, id: UUID = UUID(), doc: UUID = document,
                       browserProfile: UUID = profile, leaseIdentifier: UUID? = nil,
                       text: String? = nil, live: Bool = false) async -> SafariFieldWire.Reply {
                let request = SafariFieldWire.Request(kind: kind, id: id, document: doc, lease: leaseIdentifier,
                                                      live: text.map { _ in live }, text: text, profile: browserProfile)
                return await Task.detached { SafariFieldWire.exchange(request, at: socket) }.value
            }
            let sentence = "审批留成需要重新确认。"
            var reply = await query(.check, leaseIdentifier: lease, text: sentence)
            record("no lease does not analyze", reply.edit == nil)
            reply = await query(.hold, id: lease, text: sentence)
            record("malformed hold with text refused", !reply.granted)
            reply = await query(.hold, id: lease)
            record("verified field lease granted", reply.granted)
            let exclusive = ChromeFieldOwnership(pid: getpid(), directory: ownership)?.edit() == nil
            record("desktop editor excluded while browser holds the lease", exclusive)
            let heartbeat = Task { @MainActor in
                while !Task.isCancelled {
                    _ = await query(.hold, id: lease)
                    try? await Task.sleep(for: .milliseconds(700))
                }
            }
            let modelRequest = UUID()
            reply = await query(.check, id: modelRequest, leaseIdentifier: lease, text: sentence)
            let end = ContinuousClock.now + .seconds(75)
            while reply.pending && end > .now {
                try? await Task.sleep(for: .milliseconds(250))
                reply = await query(.poll, id: modelRequest, leaseIdentifier: lease)
            }
            heartbeat.cancel()
            await heartbeat.value
            let edit = reply.edit
            fputs("Wire model returned: \(String(describing: edit))\n", stderr)
            record("real Core ML result with exact range", edit?.start == 2 && edit?.end == 4 &&
                   edit?.original == "留成" && edit?.replacement == "流程")
            reply = await query(.check, doc: UUID(), leaseIdentifier: lease, text: sentence)
            record("cross-document analysis denied", reply.edit == nil)
            reply = await query(.check, browserProfile: UUID(), leaseIdentifier: lease, text: sentence)
            record("cross-profile analysis denied", reply.edit == nil)
            reply = await query(.hold, id: UUID(), doc: UUID())
            record("second document cannot take live lease", !reply.granted)
            foreground = nil
            reply = await query(.check, leaseIdentifier: lease, text: sentence)
            record("background Safari cannot analyze", reply.edit == nil)
            foreground = getpid()
            _ = await query(.yield, id: lease)
            record("yield makes desktop editor eligible again",
                   ChromeFieldOwnership(pid: getpid(), directory: ownership)?.edit() != nil)
            _ = await query(.revoke, id: lease)
            record("revoke after yield marks matching AX observation",
                   ChromeFieldOwnership(pid: getpid(), directory: ownership)?.record?.revoked == true)
            reply = await query(.check, leaseIdentifier: lease, text: sentence)
            record("revoked lease cannot analyze", reply.edit == nil)
            let renewed = UUID()
            reply = await query(.hold, id: renewed)
            record("fresh authorization can proceed", reply.granted)
            try? await Task.sleep(for: .seconds(5.25))
            reply = await query(.check, leaseIdentifier: renewed, text: sentence)
            record("expired lease cannot analyze", reply.edit == nil)
            bridge.stop()
            let report: [String: Any] = ["driver": "native-wire", "pid": getpid(), "cases": results]
            do {
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: root.appendingPathComponent("wire-report.json"))
            } catch {
                fputs("Could not save native wire evidence: \(error)\n", stderr)
                exit(1)
            }
            exit(results.allSatisfy { $0["passed"] as? Bool == true } ? 0 : 1)
        }
    }
}
