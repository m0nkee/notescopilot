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
            let pid = getpid()
            let fallback = ChromeFieldFallback<String>(matches: ==,
                makeOwnership: { ChromeFieldOwnership(pid: $0, directory: ownership) })
            let ax = NSRunningApplication.current
            let node = AXUIElementCreateApplication(pid)
            let window = AXUIElementCreateSystemWide()
            let otherWindow = AXUIElementCreateApplication(pid + 1)
            let url = "https://fixture.invalid/first"
            let host = ProofreadHost(app: ax, field: node, window: window, page: window, document: url, scope: "com.apple.Safari")
            let sameURLOtherWindow = ProofreadHost(app: ax, field: node, window: otherWindow, page: otherWindow,
                                                   document: url, scope: "com.apple.Safari")
            let otherHost = ProofreadHost(app: ax, field: node, window: window, page: window,
                                          document: "https://fixture.invalid/second", scope: "com.apple.Safari")
            let frameA = CGRect(x: 100, y: 120, width: 900, height: 680)
            let frameB = CGRect(x: 340, y: 180, width: 900, height: 680)
            var identifier = "draft"
            var ambiguousWindow = false
            let source = ProofreadSafariOwnership(identifier: { _ in identifier }, windowGeometry: { candidate in
                let frame = CFEqual(candidate.window, window) ? frameA : frameB
                return .init(frame: frame, ambiguous: ambiguousWindow)
            })
            let scope = { fallback.activeLease(pid: pid) }
            record("no Safari extension leaves the existing desktop editor eligible",
                   fallback.claim(pid: pid, focus: "first", rememberExtensionOptOut: false))
            fallback.release()
            let sentence = "审批留成需要重新确认。"
            var reply = await query(.check, leaseIdentifier: lease, text: sentence)
            record("an unauthorized page does not analyze and desktop remains eligible",
                   reply.edit == nil && fallback.claim(pid: pid, focus: "first", rememberExtensionOptOut: false))
            fallback.release()
            reply = await query(.hold, id: lease, text: sentence)
            record("malformed hold with text refused", !reply.granted)
            reply = await query(.hold, id: lease)
            record("verified field lease granted", reply.granted)
            let exclusive = ChromeFieldOwnership(pid: getpid(), directory: ownership)?.edit() == nil
            record("desktop editor excluded while browser holds the lease", exclusive)
            record("unverified Safari attribution is a handoff, not an active-field label",
                   source.pause(lease: scope(), host: host) == .safariFieldHandoff)
            source.bind(lease: lease, host: sameURLOtherWindow, pageURL: url, fieldID: "draft")
            record("descriptor without window proof cannot label same-URL same-ID window",
                   source.pause(lease: scope(), host: sameURLOtherWindow) == .safariFieldHandoff)
            source.bind(lease: lease, host: sameURLOtherWindow, pageURL: url, fieldID: "draft", windowFrame: frameA)
            record("mismatched window geometry cannot misattribute same-URL same-ID window",
                   source.pause(lease: scope(), host: sameURLOtherWindow) == .safariFieldHandoff)
            ambiguousWindow = true
            source.bind(lease: lease, host: host, pageURL: url, fieldID: "draft", windowFrame: frameA)
            record("ambiguous overlapping Safari windows fail closed to handoff",
                   source.pause(lease: scope(), host: host) == .safariFieldHandoff)
            ambiguousWindow = false
            source.bind(lease: lease, host: host, pageURL: url, fieldID: "draft", windowFrame: frameA)
            record("live Safari owner reports the exact AX field", source.pause(lease: scope(), host: host) == .safariFieldAdapter)
            record("same-URL same-ID other window remains handoff after binding window A",
                   source.pause(lease: scope(), host: sameURLOtherWindow) == .safariFieldHandoff)
            record("current document changes cannot inherit the old field status",
                   source.pause(lease: scope(), host: otherHost) == .safariFieldHandoff)
            identifier = "otherDraft"
            record("AX identifier changes invalidate Safari attribution",
                   source.pause(lease: scope(), host: host) == .safariFieldHandoff)
            identifier = "draft"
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
                   fallback.claim(pid: pid, focus: "second", rememberExtensionOptOut: false))
            fallback.release()
            record("old Safari status disappears after yield", source.pause(lease: scope(), host: host) != .safariFieldAdapter)
            let revoked = UUID()
            reply = await query(.hold, id: revoked)
            record("new browser lease can acquire the released editor", reply.granted)
            _ = await query(.revoke, id: revoked)
            record("revoking Safari field authorization returns to separately authorized desktop proofreading",
                   fallback.claim(pid: pid, focus: "second", rememberExtensionOptOut: false))
            fallback.release()
            reply = await query(.check, leaseIdentifier: lease, text: sentence)
            record("revoked lease cannot analyze", reply.edit == nil)
            let outOfOrder = UUID()
            _ = await query(.revoke, id: outOfOrder)
            let reordered = await query(.hold, id: outOfOrder)
            record("a late hold after revoke cannot reserve the editor again",
                   !reordered.granted && !fallback.browserReservesEditor(pid: pid))
            let renewed = UUID()
            reply = await query(.hold, id: renewed)
            record("fresh authorization can proceed", reply.granted)
            let pending = UUID()
            reply = await query(.check, id: pending, leaseIdentifier: renewed, text: sentence)
            record("second analysis starts under the fresh lease", reply.pending)
            try? await Task.sleep(for: .seconds(5.25))
            reply = await query(.check, leaseIdentifier: renewed, text: sentence)
            record("expired lease cannot analyze", reply.edit == nil)
            record("loss of extension heartbeats returns the editor to desktop",
                   fallback.claim(pid: pid, focus: "second", rememberExtensionOptOut: false))
            fallback.release()
            let resumed = await query(.hold, id: renewed)
            let stale = await query(.poll, id: pending, leaseIdentifier: renewed)
            record("expired heartbeat cannot re-acquire lease or reuse prior analysis",
                   !resumed.granted && !stale.pending && stale.edit == nil &&
                   fallback.claim(pid: pid, focus: "second", rememberExtensionOptOut: false))
            fallback.release()
            let successor = UUID()
            let successorReply = await query(.hold, id: successor)
            let oldDuringSuccessor = await query(.hold, id: renewed)
            _ = await query(.yield, id: successor)
            let oldAfterYield = await query(.hold, id: renewed)
            let freshAfterYield = await query(.hold, id: UUID())
            let staleAfterFresh = await query(.poll, id: pending, leaseIdentifier: renewed)
            record("expired heartbeat stays retired after successor yields while fresh lease succeeds",
                   successorReply.granted && !oldDuringSuccessor.granted && !oldAfterYield.granted &&
                   freshAfterYield.granted && !staleAfterFresh.pending && staleAfterFresh.edit == nil)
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
