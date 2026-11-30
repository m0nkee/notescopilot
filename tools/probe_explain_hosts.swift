import AppKit
import Carbon

/// Synthetic host acceptance. Run inside the existing authorized launch-test
/// bundle. No model call. Only modify a new note, our local pages or an empty draft.
@main @MainActor struct ExplainHostProbe {
    static let sample = "Previous paragraph.\n🧪 Redis marker. Cache eviction frees keys. Last phrase.\nOther message."
    static let term = "eviction"
    static let title = "NC Explain synthetic cache"
    static let range = (sample as NSString).range(of: term)
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            print("Trusted", AXIsProcessTrusted())
            guard AXIsProcessTrusted() else { exit(2) }
            guard CommandLine.arguments.count == 2 else { print("Expected a host bundle identifier"); exit(2) }
            let id = CommandLine.arguments[1]
            if id == NotesBridge.notesBundleID { await note() }
            else if id == "com.stablyai.orca" { await orca() }
            else { await browser(id) }
            exit(0)
        }
        app.run()
    }

    static func pause(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
    static func selected(_ element: AXUIElement, _ r: NSRange) -> Bool {
        var range = CFRange(location: r.location, length: r.length)
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange,&range)!) == .success
    }
    static func inspect(_ host: NSRunningApplication) async {
        let notation = host.bundleIdentifier == NotesBridge.notesBundleID
        let anchor = notation ? NotesBridge.shared.selectionAnchor() : InputFieldBridge.anchor(in: host, allowPointerLookup: false)
        guard let anchor, anchor.extent.text(in: anchor.element) == term else { print("Unable to bind synthetic selection"); return }
        print("AX", AXText.attribute(anchor.element,kAXRoleAttribute) as? String ?? "-", "numberOfCharacters", AXText.attribute(anchor.element,kAXNumberOfCharactersAttribute) != nil)
        let name = "local.notescopilot.probe." + UUID().uuidString
        let prefs = UserDefaults(suiteName: name)!
        prefs.set("global", forKey: SelectionScope.defaultsKey)
        defer { prefs.removePersistentDomain(forName: name) }
        var payloads: [[String:String]] = []
        let config = AIRequestConfiguration(baseURL: "https://fixture.invalid", apiKey: "", model: "fixture",
                                            systemPrompt: "fixture", temperature: nil, maxTokens: 128, reasoningEffort: nil,
                                            profileIdentity: "isolated")
        let req = SelectionAIRequest(referenceCompletion: { instruction, text, history, ref in
            let outgoing = try AIService.completionRequest(instruction: instruction, context: text, contextKind: .selection,
                                                          configuration: config, history: history, reference: ref)
            let body = try JSONSerialization.jsonObject(with: outgoing.httpBody!) as! [String:Any]
            let messages = body["messages"] as! [[String:String]]
            let json = messages.count == 3 ? String(messages[1]["content"]!.split(separator: "\n",maxSplits: 1)[1]) : "{}"
            let fields = try JSONDecoder().decode([String:String].self, from: Data(json.utf8))
            payloads.append(fields)
            print("Wire", payloads.count, "fields", fields.keys.sorted(), "titleAbsent", fields["title"] == nil,
                  "exactTitle", fields["title"] == title, "exactSelection", text == term)
            return "synthetic result"
        })
        let panel = SelectionAIPanel(request: req, defaults: prefs)
        panel.showLauncher(at: anchor)
        panel.openTools()
        print("Menu", panel.original == term, "noRequest", req.task == nil, "options", panel.explainOptions,
              "collapsedFields", panel.explainPreview.fields.keys.sorted())
        await pause(180)
        panel.toggleExplainPreview()
        func report(_ step: String) {
            let p = panel.explainPreview
            print(step, "fields", p.fields.keys.sorted(), "app", p.application == host.localizedName,
                  "titleAbsent", p.title == nil, "title", p.title == title,
                  "before", p.before?.contains("Cache") == true, "after", p.after?.contains("frees keys") == true,
                  "other paragraph", (p.before ?? "").contains("Previous") || (p.after ?? "").contains("Other message"))
        }
        func checkRequests(_ label: String) async {
            let start = payloads.count
            let preview = panel.explainPreview.fields
            report(label)
            panel.run(selectionQuickActions.first { $0.titleKey == "Explain" }!)
            await req.task?.value
            panel.regenerate()
            await req.task?.value
            print(label, "wire equals preview", payloads.count == start + 2
                  && payloads.dropFirst(start).allSatisfy { $0 == preview } && panel.explainPreview.fields == preview)
            panel.chooseAnotherTool()
        }
        await checkRequests("Default")
        panel.setExplainOption(\.title, false)
        await checkRequests("Title off")
        panel.setExplainOption(\.source, false)
        await checkRequests("Source off")
        panel.setExplainOption(\.source, true)
        panel.setExplainOption(\.title, true)
        panel.setExplainOption(\.nearby, true)
        await checkRequests("With nearby text")
        panel.hide()
    }

    static func browser(_ id: String) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.html")
        let html = """
        <meta charset="utf-8"><title>\(title)</title><textarea id="t" autofocus>\(sample)</textarea>
        <script>function selectFixture(){ t.focus(); t.setSelectionRange(\(range.location),\(NSMaxRange(range))) }
        addEventListener('load',selectFixture);setTimeout(selectFixture,250);</script>
        """
        try! html.write(to: url, atomically: true, encoding: .utf8)
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { print("No browser"); return }
        do {
            let host = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            let access = BrowserSelectionAccess()
            access.update(for: host)
            await pause(1300)
            let ax = AXUIElementCreateApplication(host.processIdentifier)
            if let w = AXText.element(ax,kAXFocusedWindowAttribute),
               (AXText.attribute(w,kAXTitleAttribute) as? String)?.contains(title) == true {
                print("Synthetic browser window", true)
                if let e = find(w, accept: { AXText.attribute($0,kAXRoleAttribute) as? String == kAXTextAreaRole && AXText.attribute($0,kAXValueAttribute) as? String == sample }) {
                    _ = AXUIElementSetAttributeValue(e,kAXFocusedAttribute as CFString,kCFBooleanTrue)
                    print("Synthetic browser range", selected(e,range))
                    await pause(180)
                }
            }
            await inspect(host)
            if let focus = AXText.element(ax, kAXFocusedUIElementAttribute),
               AXText.attribute(focus, kAXValueAttribute) as? String == sample,
               NSWorkspace.shared.frontmostApplication == host { key(host, 13, .maskCommand) }
            access.update(for: nil)
        } catch { print("Could not open fixture", error.localizedDescription) }
    }

    static func key(_ host: NSRunningApplication, _ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true,false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.postToPid(host.processIdentifier)
        }
    }
    static func note() async {
        guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: NotesBridge.notesBundleID).first else { return }
        let target = NSAppleEventDescriptor(bundleIdentifier: NotesBridge.notesBundleID)
        let permitted = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
        print("Notes existing automation", permitted)
        if permitted != noErr {
            _ = host.activate(options: [])
            await pause(350)
            guard NSWorkspace.shared.frontmostApplication == host else { return }
            key(host,45,.maskCommand)
            await pause(600)
            let ax = AXUIElementCreateApplication(host.processIdentifier)
            if let f = AXText.element(ax,kAXFocusedUIElementAttribute) {
                print("New note focus", AXText.attribute(f,kAXRoleAttribute) as? String ?? "-", "length", (AXText.attribute(f,kAXValueAttribute) as? String)?.utf16.count ?? -1)
            }
            guard let e = AXText.element(ax,kAXFocusedUIElementAttribute),
                  AXText.attribute(e,kAXRoleAttribute) as? String == kAXTextAreaRole,
                  let empty = AXText.attribute(e,kAXValueAttribute) as? String,
                  empty.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { print("No empty test note"); return }
            let value = title + "\n" + sample
            let set = AXUIElementSetAttributeValue(e,kAXSelectedTextAttribute as CFString,value as CFString)
            guard set == .success, let live = AXText.attribute(e,kAXValueAttribute) as? String,
                  live.hasPrefix(value), selected(e, (live as NSString).range(of: term)) else { print("Cannot select synthetic note"); return }
            await inspect(host)
            if NSWorkspace.shared.frontmostApplication == host, let focus = AXText.element(ax,kAXFocusedUIElementAttribute),
               CFEqual(focus,e), AXText.attribute(e,kAXValueAttribute) as? String == live { key(host,51,.maskCommand) }
            return
        }
        var error: NSDictionary?
        let script = """
        tell application "Notes"
            set n to make new note at default account with properties {body:"<h1>\(title)</h1><div>Previous paragraph.</div><div>🧪 Redis marker. Cache eviction frees keys. Last phrase.</div><div>Other message.</div>"}
            show n
            activate
            return id of n
        end tell
        """
        guard let id = NSAppleScript(source: script)?.executeAndReturnError(&error).stringValue, error == nil else { print("Cannot create fixture"); return }
        defer {
            let cleanup = NSAppleScript(source: "tell application \"Notes\" to delete (first note whose id is \"" + id + "\")")
            _ = cleanup?.executeAndReturnError(&error)
        }
        await pause(600)
        let ax = AXUIElementCreateApplication(host.processIdentifier)
        guard NotesBridge.shared.selectedNoteID() == id, let window = AXText.element(ax,kAXFocusedWindowAttribute) else { return }
        guard let e = find(window, accept: { AXText.attribute($0,kAXRoleAttribute) as? String == kAXTextAreaRole }),
              let text = AXText.attribute(e,kAXValueAttribute) as? String, text.hasPrefix(title), text.contains(sample.components(separatedBy: "\n")[1]) else { print("Cannot bind note editor"); return }
        _ = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = selected(e, (text as NSString).range(of: term))
        await pause(180)
        await inspect(host)
    }

    static func find(_ window: AXUIElement, accept: (AXUIElement)->Bool) -> AXUIElement? {
        var nodes = [window], seen = Set<AXUIElement>(), index = 0
        while index < nodes.count && index < 6000 {
            let e = nodes[index]
            index += 1
            guard seen.insert(e).inserted else { continue }
            if accept(e) { return e }
            nodes += AXText.attribute(e,kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }
    static func orca() async {
        guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca").first else { return }
        let access = BrowserSelectionAccess()
        access.update(for: host)
        if let url = host.bundleURL {
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        _ = host.activate(options: [])
        await pause(1600)
        let ax = AXUIElementCreateApplication(host.processIdentifier)
        let wins = AXText.attribute(ax,kAXWindowsAttribute) as? [AXUIElement] ?? []
        print("Orca AX windows", wins.count)
        guard let win = AXText.element(ax,kAXFocusedWindowAttribute) ?? wins.first else { print("No window"); return }
        var roles: [String:Int] = [:]
        guard let e = find(win, accept: {
                  let role = AXText.attribute($0,kAXRoleAttribute) as? String ?? ""
                  roles[role, default: 0] += 1
                  return [kAXTextAreaRole,kAXTextFieldRole].contains(role)
                    && (AXText.attribute($0,"AXDOMClassList") as? [String])?.contains("ProseMirror") == true
              }) else { print("No Orca composer; roles", roles); return }
        _ = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        await pause(120)
        func focused() -> Bool { NSWorkspace.shared.frontmostApplication == host && AXText.element(ax,kAXFocusedUIElementAttribute).map { CFEqual($0,e) } == true }
        guard focused(), let caret = InputFieldBridge.captureInstructionCaret(in: host),
              caret.field.value.isEmpty || caret.field.showsPlaceholder else { print("Occupied composer; no edit"); return }
        let fixture = "Cache eviction frees keys."
        guard await InputFieldBridge.insertInstruction(fixture, into: caret, isValid: focused) == nil,
              AXText.attribute(e,kAXValueAttribute) as? String == fixture,
              selected(e, (fixture as NSString).range(of: term)) else { print("Cannot insert or select fixture"); return }
        await pause(200)
        await inspect(host)
        await pause(200)
        if focused(), AXText.attribute(e,kAXValueAttribute) as? String == fixture,
           selected(e,NSRange(location: 0,length: fixture.utf16.count)),
           AXText.attribute(e,kAXSelectedTextAttribute) as? String == fixture { key(host,51) }
        access.update(for: nil)
    }
}
