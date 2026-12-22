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

    init(root: URL, fixture: URL, scripts: [URL]) throws {
        let socket = root.appendingPathComponent("s")
        let ownership = root.appendingPathComponent("ownership")
        let endpoint = ProcessInfo.processInfo.environment["NC_SAFARI_WRITING_TEST_ENDPOINT"]
        let writing = try endpoint.map { try SafariWritingFixture(endpoint: $0, root: root) }
        self.writing = writing
        guard let bridge = SafariFieldBridge(socket: socket, ownershipDirectory: ownership,
                                             desktopHarness: writing?.harness, frontPID: { getpid() }) else {
            throw CocoaError(.fileWriteUnknown)
        }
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
        guard urls.count >= 2 else { exit(2) }
        if CommandLine.arguments.contains("--wire") {
            try exerciseWire(root: urls[0])
            app.run()
            return
        }
        guard urls.count >= 3 else { exit(2) }
        let fixture = try WebKitFixture(root: urls[0], fixture: urls[1], scripts: Array(urls.dropFirst(2)))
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
    static func exerciseWire(root: URL) throws {
        let socket = root.appendingPathComponent("wire")
        let ownership = root.appendingPathComponent("wire-ownership")
        var foreground: pid_t? = getpid()
        guard let bridge = SafariFieldBridge(socket: socket, ownershipDirectory: ownership,
                                             frontPID: { foreground }) else { throw CocoaError(.fileWriteUnknown) }
        Task { @MainActor in
            let lease = UUID(), profile = UUID(), document = UUID()
            var results: [[String: Any]] = []
            func record(_ name: String, _ passed: Bool) { results.append(["name": name, "passed": passed]) }
            func query(_ kind: SafariFieldWire.Kind, id: UUID = UUID(), doc: UUID = document,
                       browserProfile: UUID = profile, leaseIdentifier: UUID? = nil,
                       command: ChromeFieldDesktopMessage? = nil) async -> SafariFieldWire.Reply {
                let request = SafariFieldWire.Request(kind: kind, id: id, document: doc, lease: leaseIdentifier,
                                                      profile: browserProfile, command: command)
                return await Task.detached { SafariFieldWire.exchange(request, at: socket) }.value
            }
            var reply = await query(.hold, id: lease)
            record("verified field lease granted", reply.granted)
            let exclusive = ChromeFieldOwnership(pid: getpid(), directory: ownership)?.edit() == nil
            record("browser holds exclusive editor lock during lease", exclusive)
            reply = await query(.hold, id: UUID(), doc: UUID())
            record("second document cannot take live lease", !reply.granted)
            _ = await query(.yield, id: lease)
            let released = ChromeFieldOwnership(pid: getpid(), directory: ownership)?.edit() != nil
            record("yield releases browser editor lock", released)
            let revoked = UUID()
            reply = await query(.hold, id: revoked)
            record("new browser lease can acquire the released editor", reply.granted)
            _ = await query(.revoke, id: revoked)
            let outOfOrder = UUID()
            _ = await query(.revoke, id: outOfOrder)
            let reordered = await query(.hold, id: outOfOrder)
            record("a late hold after revoke cannot reserve the editor again", !reordered.granted)
            let renewed = UUID()
            reply = await query(.hold, id: renewed)
            record("fresh authorization can proceed", reply.granted)
            try? await Task.sleep(for: .seconds(5.25))
            let resumed = await query(.hold, id: renewed)
            record("expired heartbeat cannot re-acquire lease", !resumed.granted)
            let successor = UUID()
            let successorReply = await query(.hold, id: successor)
            let oldDuringSuccessor = await query(.hold, id: renewed)
            _ = await query(.yield, id: successor)
            let oldAfterYield = await query(.hold, id: renewed)
            let freshAfterYield = await query(.hold, id: UUID())
            record("expired heartbeat stays retired after successor yields while fresh lease succeeds",
                   successorReply.granted && !oldDuringSuccessor.granted && !oldAfterYield.granted && freshAfterYield.granted)
            foreground = nil
            let bgHold = await query(.hold, id: UUID())
            record("background Safari cannot acquire a new lease", !bgHold.granted)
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
