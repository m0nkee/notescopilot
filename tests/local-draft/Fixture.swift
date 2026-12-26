import AppKit
import CryptoKit
import Foundation
import SwiftUI

private struct Failure: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func check(_ flag: Bool, _ description: String) throws {
    if !flag { throw Failure(description) }
}

@MainActor
private func eventually(_ description: String, condition: () -> Bool) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Failure("Did not reach expected state: \(description)")
}

private final class FixtureKey: @unchecked Sendable {
    private let lock = NSLock()
    private let material = SymmetricKey(size: .bits256)
    private var calls = [Bool]()
    private var available = true

    func use(_ create: Bool) throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        calls.append(create)
        if !available { throw LocalMemoryError.keyUnavailable }
        return material
    }

    func setAvailable(_ available: Bool) {
        lock.lock()
        self.available = available
        lock.unlock()
    }

    var accesses: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private final class Options {
    let a = LocalDraftTarget(id: UUID(), baseURL: "http://127.0.0.1:11434/v1", model: "offline-test-a", hasKey: false)!
    let b = LocalDraftTarget(id: UUID(), baseURL: "http://localhost:1234/v1/", model: "offline-test-b", hasKey: false)!
    let custom = LocalDraftSkill(id: .custom(UUID()), label: "Dates", instruction: "提取所有待确认日期，区分发货和到货。")
    let dynamic = LocalDraftSkill(id: .custom(UUID()), label: "Variable", instruction: "请读取 {{clipboard}} 后作答。")
    var customEnabled = true

    var targets: [LocalDraftTarget] { [a, b] }
    var skills: [LocalDraftSkill] { customEnabled ? [.reply, custom, dynamic] : [.reply, dynamic] }
}

@MainActor
private final class LateReplies {
    var jobs: [(LocalDraftPlan, CheckedContinuation<String, Error>)] = []
    func generate(_ plan: LocalDraftPlan) async throws -> String {
        try await withCheckedThrowingContinuation { jobs.append((plan, $0)) }
    }
    func reply(_ index: Int, _ result: Result<String, Error>) { jobs[index].1.resume(with: result) }
}

@MainActor
@main
struct Fixture {
    private static let source = "We can ship 300 units by Jan 12 if artwork is approved by Jan 5. Freight is not included."

    static func main() async {
        #if NC_CHROME_FIELD_DEVELOPMENT
        if BrowserLocalDraftWindow.isRequested {
            let text = BrowserLocalDraftWindow.receiveSource()
            guard text == source, let root = ProcessInfo.processInfo.environment["NC_BROWSER_DRAFT_FIXTURE"] else { exit(2) }
            let directory = URL(fileURLWithPath: root)
            do {
                try Data("independent".utf8).write(to: directory.appendingPathComponent("started"))
                for _ in 0..<150 {
                    if FileManager.default.fileExists(atPath: directory.appendingPathComponent("port-closed").path) {
                        try Data("source received".utf8).write(to: directory.appendingPathComponent("survived"))
                        return
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            } catch { exit(2) }
            exit(2)
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--browser-draft-parent" {
            setenv("NC_BROWSER_DRAFT_FIXTURE", CommandLine.arguments[2], 1)
            exit(BrowserLocalDraftWindow.spawn(source) == nil ? 2 : 0)
        }
        #endif
        do { try await run() } catch {
            fputs("Local draft fixture: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func run() async throws {
        let arguments = CommandLine.arguments
        let work = URL(fileURLWithPath: arguments[1])
        let output = URL(fileURLWithPath: arguments[2])
        let port = UInt16(arguments[3])!
        let reference = try arguments.dropFirst(4).first.map {
            try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: $0))) as! [String: Any]
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try await SlashAcceptance.run(port: port, work: work, output: output)

        let key = FixtureKey()
        let directory = work.appendingPathComponent("Memory")
        let store = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        try await storage(store: store, key: key, directory: directory, work: work)
        let records = reference?["recordsInDisplayOrder"] as? [[String: String]] ?? [
            ["id": "A", "text": "远川 · Confirm the quoted price"],
            ["id": "B", "text": "远川 · Confirm the ship date"],
            ["id": "C", "text": "远川 · Confirm the freight cost"]
        ]
        var current = try await store.snapshot()
        for entry in records.reversed() { current = try await store.commit(.add(entry["text"]!), expected: current.revision) }
        let mapping = Dictionary(uniqueKeysWithValues: zip(records.map { $0["id"]! }, current.items))
        if let reference {
            try await contract(reference: reference, store: store, mapping: mapping, port: port, work: work)
        }
        try await state(store: store, mapping: mapping, port: port, output: output, work: work)
        try await mergedWritingBoundaries(port: port, output: output, work: work)
        try await recallAndComparison(port: port, output: output, work: work)
        try await browserRecovery(store: store, output: output)
        try await serviceRecoveryAndRevision(store: store, independent: LocalMemoryStore(directory: directory, key: { try key.use($0) }))
        #if NC_CHROME_FIELD_DEVELOPMENT
        let handoff = work.appendingPathComponent("process-handoff")
        try FileManager.default.createDirectory(at: handoff, withIntermediateDirectories: false)
        let parent = Process()
        parent.executableURL = Bundle.main.executableURL
        parent.arguments = ["--browser-draft-parent", handoff.path]
        try parent.run()
        parent.waitUntilExit()
        try check(parent.terminationStatus == 0, "Chrome draft process did not start")
        try await eventually("independent draft received source") {
            FileManager.default.fileExists(atPath: handoff.appendingPathComponent("started").path)
        }
        try Data().write(to: handoff.appendingPathComponent("port-closed"))
        try await eventually("draft owner survived native host exit") {
            FileManager.default.fileExists(atPath: handoff.appendingPathComponent("survived").path)
        }
        print("Chrome development host: opted-in draft child received source over a private socket and survived native host process exit")
        #endif
        print("Native fixture passed the isolated storage, request and writing regression.")
    }

    private static func browserRecovery(store: LocalMemoryStore, output: URL) async throws {
        for safari in [false, true] {
            for ending in ["expiry", "application switch", "cancel", "disconnect", "hide entry"] {
                let options = Options()
                let late = LateReplies()
                let id = UUID().uuidString
                let events = NotificationCenter()
                var model: SelectionAIPanel?
                var sent: [String] = []
                var finished = 0
                var duration: Duration?
                var advance: CheckedContinuation<Void, Never>?
                var ordinaryWindow: SelectionKeyPanel?
                let message = ChromeFieldDesktopMessage(type: "desktop-open", id: id, text: source,
                                                       selected: true, workflow: .writing)
                let harness = ChromeFieldDesktopSession.Harness(canOpen: { true }, ownsFocus: { true }, restore: { true },
                    completion: { _, _ in "Original ordinary browser reply" }, inspectPanel: { panel, _ in
                        model = panel
                        panel.presentOffscreen = { ordinaryWindow = $0; $0.contentView?.layoutSubtreeIfNeeded() }
                        panel.makeLocalDraftForTests = { text in
                            LocalDraftSession(original: text, store: store, skills: { options.skills },
                                              targets: { options.targets }, generate: late.generate)
                        }
                    }, applicationEvents: events, waitForExpiry: { interval in
                        duration = interval
                        await withCheckedContinuation { advance = $0 }
                    })
                let session = ChromeFieldDesktopSession(message, chrome: nil, harness: harness, safari: safari,
                    ownsLease: { true }, transmit: { sent.append($0.type); return true }, didFinish: { finished += 1 })
                session.begin()
                session.receive(.init(type: "desktop-handoff", id: id))
                guard let model else { throw Failure("Browser handoff did not create a panel") }
                try check(model.isChromeSession && model.isSafariFieldSession == safari &&
                          model.canOpenLocalDraftModelSettings == safari && model.original == source,
                          "Real browser handoff lost source or settings routing")
                model.run(selectionQuickActions[1])
                try await eventually("ordinary browser review") { model.phase == .review }
                let ordinaryEdit = "Edited ordinary browser review · " + ending
                model.updateResult(ordinaryEdit)
                model.chooseAnotherTool()
                model.openLocalDraft()
                guard let workspace = model.localDraft else { throw Failure("Browser skill entry did not open") }
                try await eventually("configured 90-second browser deadline") { advance != nil }
                try check(duration == .seconds(90), "Browser desktop deadline changed")
                workspace.chooseSkill(.replyV1)
                workspace.chooseTarget(options.a.id)
                workspace.confirmOffline(true)
                workspace.requestDraft()
                try await eventually("first browser draft submitted") { late.jobs.count == 1 }
                late.reply(0, .success("First browser result"))
                try await eventually("first browser draft rendered") { workspace.isReviewing }
                workspace.editDraft("Edited \(safari ? "Safari" : "Chrome") draft · \(ending)")
                let expected = workspace.draft
                workspace.changeReview(false)
                workspace.requestDraft()
                workspace.acceptConfirmation(close: {})
                try await eventually("browser replacement pending") { late.jobs.count == 2 }
                switch ending {
                case "expiry": advance?.resume(); advance = nil
                case "application switch":
                    let application = NSWorkspace.shared.frontmostApplication
                    let info: [AnyHashable: Any] = application.map { [NSWorkspace.applicationUserInfoKey: $0] } ?? [:]
                    events.post(name: NSWorkspace.didActivateApplicationNotification, object: nil, userInfo: info)
                case "disconnect": session.readChannel { nil }
                case "hide entry": model.suspendLocalDraft()
                default: session.receive(.init(type: "desktop-cancel", id: id))
                }
                try await eventually("browser binding ended") { model.isDetachedBrowserReview && !model.isChromeSession }
                try check(finished == (safari ? 1 : 0), "Only Safari releases the independent browser controller immediately")
                advance?.resume()
                advance = nil
                guard let retained = LocalDraftRecovery.shared.lastWindowForTests else { throw Failure("Missing native recovery window") }
                defer { retained.discard() }
                try check(retained.text == expected && sent == ["desktop-offer", "desktop-closed"],
                          "Browser end did not retain exact edited text without sending it to the browser")
                try check(!model.isChromeSession && !model.canWrite && !model.canInsert && !model.canAppendInChrome &&
                          model.localDraft == nil && model.original.isEmpty && workspace.reviewPlan == nil && !workspace.running,
                          "Expired browser session retained a write target or draft inputs")
                late.reply(1, .success("Late browser model result"))
                session.receive(.init(type: "desktop-handoff", id: id))
                try await Task.sleep(for: .milliseconds(20))
                try check(retained.text == expected && workspace.draft == nil && model.result == ordinaryEdit && sent.count == 2,
                          "Late browser inputs never replace either draft or revive the finished lease")
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                model.copy(original: false, to: board)
                try check(board.string(forType: .string) == ordinaryEdit, "Ordinary recovery copied the local draft")
                retained.copy(to: board)
                try check(board.string(forType: .string) == expected, "Recovery did not copy the edited local draft")
                guard let ordinaryWindow else { throw Failure("Missing ordinary review window") }
                if safari && ending == "disconnect" {
                    try check(ordinaryWindow.performToolKey?("e") == true, "Detached E did not enter editing")
                    guard let editor = ordinaryWindow.resultEditor else { throw Failure("Missing detached native editor") }
                    ordinaryWindow.focusResultEditor()
                    editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                    try await eventually("empty ordinary draft") { model.result.isEmpty }
                    try check(model.reviewMode == .edit && model.reviewModes == [.preview, .edit] &&
                              ordinaryWindow.resultEditor === editor, "Clearing the detached draft removed its editor")
                    try await Task.sleep(for: .milliseconds(30))
                    editor.undoManager?.undo()
                    try await eventually("native undo restores the detached edit") { model.result == ordinaryEdit }
                    editor.insertText("Retyped ordinary draft", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                    try await eventually("typing after empty and undo") { model.result == "Retyped ordinary draft" }
                    ordinaryWindow.cancelOperation(nil)
                    try check(model.reviewMode == .preview && !model.confirmingDetachedDiscard,
                              "First Escape in edit should preview the edited text")
                    ordinaryWindow.cancelOperation(nil)
                    try check(model.confirmingDetachedDiscard && retained.text == expected,
                              "Escape from preview must ask before discarding, independently of the local draft")
                    try snapshot(model, size: NSSize(width: 320, height: 330), "09-detached-ordinary-confirm", output)
                    ordinaryWindow.cancelOperation(nil)
                    try check(!model.confirmingDetachedDiscard && model.result == "Retyped ordinary draft",
                              "Escape did not cancel discard and retain the edit")
                    model.copyPreview(to: board)
                    try check(board.string(forType: .string) == "Retyped ordinary draft", "Retyped ordinary text did not copy")
                    try check(ordinaryWindow.performToolKey?("g") == false && ordinaryWindow.performToolKey?("o") == false &&
                              !model.performResultKey(.insert), "Detached review revived an old browser or model action")
                }
                model.dismiss()
                try check(model.confirmingDetachedDiscard && model.isDetachedBrowserReview && retained.text == expected,
                          "The close button silently dropped an ordinary edit or changed the local draft")
                model.cancelDetachedDiscard()
                try check(!model.confirmingDetachedDiscard && model.isDetachedBrowserReview,
                          "Cancel must keep the ordinary review")
                model.dismiss()
                model.discardDetachedDraft()
                try check(finished == 1 && retained.text == expected, "Closing the ordinary recovery affected the retained local draft")
                if let window = retained.window {
                    try check(!retained.windowShouldClose(window) && retained.confirmingDiscard,
                              "Closing recovery silently discarded the edit")
                    if safari && ending == "expiry", let view = window.contentView {
                        window.appearance = NSAppearance(named: .darkAqua)
                        try snapshot(view, "07-retained-draft-en-dark", output)
                        let prior = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                        UserDefaults.standard.setVolatileDomain([L10n.preferenceKey: "zh-Hans"],
                                                                 forName: UserDefaults.argumentDomain)
                        defer { UserDefaults.standard.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
                        window.appearance = NSAppearance(named: .aqua)
                        retained.confirmingDiscard = false
                        try snapshot(view, "08-retained-draft-zh-light", output)
                    }
                }
                let reopened = SelectionAIPanel()
                reopened.presentOffscreen = { _ in }
                reopened.makeLocalDraftForTests = { LocalDraftSession(original: $0, store: store) }
                reopened.openChromeField("New field", selected: true, safari: safari, canUseSource: { true },
                                         submit: { _, _, _ in false }, cancel: {})
                reopened.openLocalDraft()
                try check(reopened.localDraft?.original == "New field" && reopened.localDraft?.draft == nil &&
                          reopened.localDraft?.checked.isEmpty == true, "Reopened browser draft inherited prior inputs")
                reopened.hide()
            }
        }
        print("Browser lifecycle: separate ordinary and local drafts survive the 90-second deadline, app switch, cancel, EOF disconnect and hide; no browser write survives")
    }

    private static func serviceRecoveryAndRevision(store: LocalMemoryStore, independent: LocalMemoryStore) async throws {
        let options = Options()
        let late = LateReplies()
        let panel = SelectionAIPanel(request: SelectionAIRequest { _, _ in "Ordinary Services fixture" })
        panel.presentOffscreen = { _ in }
        var retained: [(String, Bool)] = []
        var retainedOrdinary: [(String, Bool)] = []
        panel.keepLocalDraftForTests = { text, concealed in retained.append((text, concealed)) }
        panel.keepOrdinaryDraftForTests = { text, concealed in retainedOrdinary.append((text, concealed)) }
        panel.makeLocalDraftForTests = { text in
            LocalDraftSession(original: text, store: store, skills: { options.skills }, targets: { options.targets }, generate: late.generate)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(source, forType: .string)
        panel.openSelectionWritingTools(board, userData: nil, error: nil)
        try check(panel.isServiceSession && !panel.isChromeSession && panel.original == source,
                  "macOS Services selection did not open the ordinary service entry")
        panel.run(selectionQuickActions[1])
        try await eventually("ordinary Services review") { panel.phase == .review }
        panel.updateResult("Retained ordinary Services draft")
        panel.chooseAnotherTool()
        panel.openLocalDraft()
        guard let workspace = panel.localDraft else { throw Failure("Services skill entry did not open") }
        try await eventually("service memory") { workspace.snapshot?.items.isEmpty == false }
        let record = workspace.snapshot!.items[0]
        workspace.toggle(record.id)
        let first = try await independent.snapshot()
        _ = try await independent.commit(.edit(record.id, "Fresh independent update"), expected: first.revision)
        panel.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        try await eventually("native panel focus refresh") { workspace.checked.isEmpty }
        try check(workspace.snapshot?.items[0].text == "Fresh independent update", "Native focus retained old material")
        workspace.chooseSkill(.replyV1)
        workspace.chooseTarget(options.a.id)
        workspace.confirmOffline(true)
        workspace.requestDraft()
        try await eventually("service draft requested") { late.jobs.count == 1 }
        late.reply(0, .success("Service result"))
        try await eventually("service review") { workspace.isReviewing }
        workspace.editDraft("Retained Service draft")
        workspace.changeReview(false)
        workspace.requestDraft()
        workspace.acceptConfirmation(close: {})
        try await eventually("service replacement requested") { late.jobs.count == 2 }
        // Invoke the settings handler directly. The isolated fixture must not
        // broadcast a preference change to another NotesCopilot process.
        panel.suspendLocalDraft()
        try await eventually("Settings toggle stopped service draft") { panel.localDraft == nil }
        late.reply(1, .success("Late Services response"))
        try check(retained.map(\.0) == ["Retained Service draft"] && workspace.draft == nil && !workspace.running &&
                  panel.result == "Retained ordinary Services draft" && panel.phase == .review,
                  "Feature toggle discarded one of the edits or kept working inputs")
        panel.chooseAnotherTool()
        panel.openLocalDraft()
        guard let concealed = panel.localDraft else { throw Failure("Missing concealed local workspace") }
        concealed.chooseSkill(.replyV1)
        concealed.chooseTarget(options.a.id)
        concealed.confirmOffline(true)
        concealed.requestDraft()
        try await eventually("draft before simulated lock") { late.jobs.count == 3 }
        late.reply(2, .success("Before simulated lock"))
        try await eventually("review before simulated lock") { concealed.isReviewing }
        concealed.editDraft("Concealed local edit")
        panel.suspendLocalDraft(concealed: true)
        try check(retained.last?.0 == "Concealed local edit" && retained.last?.1 == true &&
                  retainedOrdinary.count == 1 && retainedOrdinary.first?.0 == "Retained ordinary Services draft" &&
                  retainedOrdinary.first?.1 == true && panel.original.isEmpty && panel.result.isEmpty,
                  "The simulated lock retains both edits concealed without their original or prompt")
        let manager = LocalDraftSession(store: store)
        try await eventually("load memory manager") { manager.snapshot != nil }
        manager.requestClearMemory()
        let original = try await independent.snapshot()
        _ = try await independent.commit(.edit(original.items[0].id, "Same count, changed revision"), expected: original.revision)
        manager.acceptConfirmation(close: {})
        try await eventually("reject stale cross-store clear") { manager.memoryError != nil && !manager.memoryBusy }
        let preserved = try await independent.snapshot()
        try check(preserved.items.count == original.items.count && preserved.items[0].text == "Same count, changed revision",
                  "Outdated clear erased the independent revision")
        manager.requestClearMemory()
        manager.acceptConfirmation(close: {})
        try await eventually("fresh clear confirmed") { manager.snapshot?.items.isEmpty == true }
        print("System Services handler and settings hide: retain edited draft, cancel replacement and refresh changed selection on focus")
        print("Memory management: stale full-library confirmation rejected with unchanged count; fresh confirmation succeeds")
    }

    private static func storage(store: LocalMemoryStore, key: FixtureKey, directory: URL, work: URL) async throws {
        let sealed = directory.appendingPathComponent("memory.sqlite3")
        let empty = try await store.snapshot()
        try check(empty == .empty && key.accesses.isEmpty && !FileManager.default.fileExists(atPath: directory.path), "A23 lazy empty library")
        func reject(_ change: LocalMemoryChange, expected: UUID?, _ error: LocalMemoryError) async throws {
            do { _ = try await store.commit(change, expected: expected); throw Failure("Accepted a rejected snippet") }
            catch let actual as LocalMemoryError { try check(actual == error, "Wrong storage error \(actual)") }
        }
        try await reject(.add(" \n "), expected: nil, .blank)
        try check(key.accesses.isEmpty, "Invalid first save generated a key")
        let limit = String(repeating: "记", count: 160)
        let first = try await store.commit(.add(limit), expected: nil)
        try check(key.accesses == [true], "First save did not create exactly one key")
        try await reject(.add(limit + "记"), expected: first.revision, .tooLong)
        try await reject(.add(String(repeating: "👨‍👧‍👧", count: 70)), expected: first.revision, .tooLong)
        try await reject(.add("  " + limit), expected: first.revision, .duplicate)
        let winner = try await store.commit(.edit(first.items[0].id, "ＡBC Café"), expected: first.revision)
        try check(winner.items[0].matches("abc cafe\u{301}"), "NFKC search folding")
        let independent = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        do {
            _ = try await independent.commit(.edit(first.items[0].id, "second window"), expected: first.revision)
            throw Failure("A24 second writer overwrote the winning revision")
        } catch LocalMemoryError.conflict {}
        var full = winner
        for index in 1..<100 { full = try await store.commit(.add("synthetic-\(index)"), expected: full.revision) }
        try await reject(.add("overflow"), expected: full.revision, .full)
        let bytes = try Data(contentsOf: sealed)
        let mode = try FileManager.default.attributesOfItem(atPath: sealed.path)[.posixPermissions] as? NSNumber
        try check(mode?.intValue == 0o600 && bytes.range(of: Data("synthetic-99".utf8)) == nil, "plaintext or permissions on disk")
        key.setAvailable(false)
        do { _ = try await independent.snapshot(); throw Failure("Read without a key") }
        catch LocalMemoryError.keyUnavailable {}
        try await reject(.clear, expected: full.revision, .keyUnavailable)
        let afterFailure = try Data(contentsOf: sealed)
        try check(afterFailure == bytes, "A22 key failure modified ciphertext")
        key.setAvailable(true)
        var corrupted = bytes
        corrupted[0] ^= 1
        try corrupted.write(to: sealed)
        do { _ = try await independent.snapshot(); throw Failure("Read corrupted ciphertext") }
        catch LocalMemoryError.corrupt {}
        try bytes.write(to: sealed)
        let recovered = try await independent.snapshot()
        try check(recovered == full, "Restart did not read the winning revision")
        let cleared = try await store.commit(.clear, expected: full.revision)
        try check(cleared.items.isEmpty && cleared.revision != nil, "Clear did not commit")
        let linkedDirectory = work.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: directory)
        do {
            let linkedStore = LocalMemoryStore(directory: linkedDirectory, key: { try key.use($0) })
            _ = try await linkedStore.snapshot()
            throw Failure("Followed a symlinked vault")
        } catch LocalMemoryError.readFailed {}
        print("T01 T02 T03 / A21 A22 A23 A24: lazy open, encryption, limits, concurrent revision and damaged SQLite file")
    }

    private static func contract(reference: [String: Any], store: LocalMemoryStore,
                                 mapping: [String: LocalMemoryRecord], port: UInt16, work: URL) async throws {
        let cases = reference["cases"] as! [[String: Any]]
        let defaults = reference["defaultInput"] as! [String: Any]
        let generators = reference["generators"] as! [String: [String: Any]]
        func generated(_ name: String?) -> String? {
            guard let name, let spec = generators[name] else { return nil }
            return String(repeating: spec["unit"] as! String, count: spec["repeat"] as! Int)
        }
        let capture = work.appendingPathComponent("capture.jsonl")
        let mode = work.appendingPathComponent("mode")
        func requests() throws -> [[String: Any]] {
            guard FileManager.default.fileExists(atPath: capture.path) else { return [] }
            return try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
        }
        for test in cases.prefix(16) {
            let id = test["id"] as! String
            let input = defaults.merging(test["input"] as! [String: Any]) { _, override in override }
            let expect = test["expect"] as! [String: Any]
            let count = expect["postCount"] as! Int
            let options = Options()
            let selection = generated(input["selectionFrom"] as? String) ?? input["selection"] as! String
            let instruction = generated(input["instructionFrom"] as? String) ?? input["instruction"] as! String
            let profile = input["profile"] as! String
            let response = id == "A15" ? "redirect" : id == "A16" ? "delay" : "success"
            try response.write(to: mode, atomically: true, encoding: .utf8)
            let session = LocalDraftSession(original: selection, store: store, skills: { options.skills },
                                            targets: { profile == "localA" || profile == "localB" ? options.targets : [] }, generate: {
                try await LocalDraftClient.generate($0, fixturePort: port, deadline: id == "A16" ? 0.35 : 5)
            })
            try await eventually(id + " load") { session.snapshot != nil }
            try check(session.checked.isEmpty && session.skill == nil && session.target == nil, id + " default choices")
            switch input["skill"] as? String {
            case "reply": session.chooseSkill(.replyV1)
            case "custom": session.chooseSkill(options.custom.id)
            case "dynamic": session.chooseSkill(options.dynamic.id)
            default: break
            }
            if profile == "localA" || profile == "localB" {
                session.chooseTarget(profile == "localB" ? options.b.id : options.a.id)
                session.confirmOffline(true)
            }
            session.updateInstruction(instruction)
            for key in input["checked"] as! [String] { session.toggle(mapping[key]!.id) }
            let events = test["events"] as! [String]
            let before = try requests().count
            for event in events {
                switch event {
                case "generate": session.requestDraft()
                case "search:远川":
                    session.query = "远川"
                    try check(session.visibleRecords.count == 3, id + " checked items hidden")
                case "tryCheck:C": session.toggle(mapping["C"]!.id)
                case "disable:custom": options.customEnabled = false
                case let add where add.hasPrefix("addRecord:"):
                    session.beginEdit()
                    session.updateEditorText(String(add.dropFirst("addRecord:".count)))
                    session.saveEditor()
                    try await eventually("A05 explicit save") { session.editor == nil }
                case "copyRecord:A":
                    let pasteboard = NSPasteboard.withUniqueName()
                    defer { pasteboard.releaseGlobally() }
                    session.copy(mapping["A"]!.text, message: "copied", to: pasteboard)
                    try check(pasteboard.string(forType: .string) == mapping["A"]!.text, "A13 copy with no service")
                default: break
                }
            }
            try await eventually(id) { !session.running }
            let seen = Array(try requests().dropFirst(before))
            try check(seen.count == count, id + " expected \(count) POST, saw \(seen.count). \(session.status ?? "")")
            if let entry = seen.first {
                let body = entry["body"] as! String
                let request = try JSONSerialization.jsonObject(with: Data(body.utf8)) as! [String: Any]
                let messages = request["messages"] as! [[String: String]]
                let materials = try JSONSerialization.jsonObject(with: Data(messages[1]["content"]!.utf8)) as! [String: Any]
                let expected = (expect["promptIDsByPost"] as! [[String]])[0].map { mapping[$0]!.text }
                try check(entry["method"] as? String == "POST" && entry["path"] as? String == "/v1/chat/completions" && request.keys.count == 3 &&
                          (request["stream"] as? Bool) == false && request["model"] as? String ==
                          (profile == "localB" ? options.b.model : options.a.model), id + " request envelope")
                try check(materials["memory"] as? [String] == (expected.isEmpty ? nil : expected), id + " memory order")
                try check(materials["selection"] as? String == selection, id + " selection truncation")
                try check(materials["instruction"] as? String == (instruction.isEmpty ? nil : instruction), id + " instruction")
                for value in reference["neverInclude"] as! [String] { try check(!body.contains(value), id + " included forbidden material") }
                if id == "A02" {
                    let example = reference["exampleRequest"] as! [String: Any]
                    let expectedBody = example["body"] as! [String: Any]
                    let expectedMessages = expectedBody["messages"] as! [[String: String]]
                    let expectedMaterials = try JSONSerialization.jsonObject(with: Data(expectedMessages[1]["content"]!.utf8)) as! NSDictionary
                    try check(messages[0] == expectedMessages[0] && expectedMaterials == materials as NSDictionary, "A02 example body")
                }
            }
            if id == "A15" || id == "A16" { try check(session.draft == nil && session.status != nil, id + " accepted failed response") }
            session.dispose()
        }
        for base in ["https://model.invalid/v1", "http://127.0.0.1:8800/v1", "http://127.0.0.1:11434/%76%31",
                     "http://user@127.0.0.1:11434/v1", "http://127.0.0.1:11434/v1?x", "http://localhost.:11434/v1"] {
            try check(LocalDraftTarget(id: UUID(), baseURL: base, model: "fixture", hasKey: false) == nil, "Allowed target \(base)")
        }
        let base = "http://localhost:11434/v1"
        try check(LocalDraftTarget(id: UUID(), baseURL: base, model: "fixture", hasKey: true) == nil, "Included keyed profile")
        try check(LocalDraftTarget(id: UUID(), baseURL: base, model: "fixture:cloud", hasKey: false) == nil, "Included Ollama cloud model")
        let conflictSelection = "300 units at EUR 19 can ship on Jan 12, only if art is approved Jan 5. Freight is not included."
        let conflictInstruction = "请先确认条件。不要承诺下单，也不要把 USD 和 EUR 换算。"
        let conflicting = [LocalMemoryRecord(text: "青岚只询 100 件 USD 价格，预计到货日 1 月 22 日待确认。")]
        let conflictPlan = try LocalDraftPlan(selection: conflictSelection, skill: .reply, instruction: conflictInstruction,
                                              records: conflicting, target: Options().a)
        try "success".write(to: mode, atomically: true, encoding: .utf8)
        _ = try await LocalDraftClient.generate(conflictPlan, fixturePort: port)
        let conflictBody = try JSONSerialization.jsonObject(with: Data((try requests().last!["body"] as! String).utf8)) as! [String: Any]
        let conflictMessages = conflictBody["messages"] as! [[String: String]]
        let conflictMaterials = try JSONSerialization.jsonObject(with: Data(conflictMessages[1]["content"]!.utf8)) as! [String: Any]
        try check(conflictMaterials["selection"] as? String == conflictSelection &&
                  conflictMaterials["instruction"] as? String == conflictInstruction &&
                  conflictMaterials["memory"] as? [String] == conflicting.map(\.text), "T10 conflicting facts changed in transit")
        let plan = try LocalDraftPlan(selection: source, skill: .reply, instruction: "", records: [], target: Options().a)
        for (value, error): (String, LocalDraftError) in [
            ("disconnect", .serviceOffline), ("auth", .authentication), ("missing", .modelUnavailable),
            ("empty", .invalidResponse), ("truncate", .invalidResponse), ("tools", .invalidResponse),
            ("long-text", .responseLimit), ("large", .responseLimit)
        ] {
            let before = try requests().count
            try value.write(to: mode, atomically: true, encoding: .utf8)
            do {
                _ = try await LocalDraftClient.generate(plan, fixturePort: port)
                throw Failure("Accepted response: \(value)")
            } catch let received as LocalDraftError {
                try check(received == error, "Wrong response error for \(value): \(received)")
            }
            let after = try requests().count
            try check(after == before + 1, "Unexpected retry after \(value)")
        }
        print("T04 T05 T06 T09 T10 / A01–A16: acceptance payload, branching, timeout, redirect, TLS-free loopback and output limits")
    }

    private static func state(store: LocalMemoryStore, mapping: [String: LocalMemoryRecord], port: UInt16,
                              output: URL, work: URL) async throws {
        let late = LateReplies()
        let options = Options()
        let session = LocalDraftSession(original: source, store: store, skills: { options.skills },
                                        targets: { options.targets }, generate: late.generate)
        try await eventually("load") { session.snapshot != nil }
        session.chooseSkill(.replyV1)
        session.chooseTarget(options.a.id)
        session.confirmOffline(true)
        session.toggle(mapping["A"]!.id)
        session.requestDraft()
        try await eventually("A17 first") { late.jobs.count == 1 }
        session.stop()
        session.clearChecks()
        session.toggle(mapping["B"]!.id)
        session.requestDraft()
        try await eventually("A17 second") { late.jobs.count == 2 }
        late.reply(1, .success("second reply"))
        try await eventually("A17 displayed second") { session.draft == "second reply" }
        late.reply(0, .success("obsolete reply"))
        try await Task.sleep(for: .milliseconds(30))
        try check(session.draft == "second reply", "A17 late reply replaced draft")
        session.editDraft("手改稿一字不丢")
        session.changeReview(false)
        session.requestDraft()
        try check(session.confirmation == .replaceDraft && !session.running, "A19 edited draft lacked confirmation")
        session.acceptConfirmation(close: {})
        try await eventually("A19 pending") { late.jobs.count == 3 }
        late.reply(2, .failure(LocalDraftError.invalidResponse))
        try await eventually("A19 failed") { !session.running }
        try check(session.draft == "手改稿一字不丢", "A19 failed request replaced manual draft")
        session.clearChecks()
        session.toggle(mapping["A"]!.id)
        session.requestDraft()
        session.acceptConfirmation(close: {})
        try await eventually("A18 pending") { late.jobs.count == 4 }
        let manager = LocalDraftSession(store: store)
        try await eventually("A18 manager open") { manager.snapshot != nil }
        manager.confirmation = .delete(mapping["A"]!)
        manager.acceptConfirmation(close: {})
        try await eventually("A18 deletion cancelled request") { !session.running && !session.checked.contains(mapping["A"]!.id) }
        late.reply(3, .success("deleted context"))
        try await Task.sleep(for: .milliseconds(30))
        try check(session.draft == "手改稿一字不丢", "A18 late response reintroduced deleted record")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        session.copy(session.draft!, message: "copied", to: clipboard)
        try check(clipboard.string(forType: .string) == "手改稿一字不丢", "T09 manual copy")
        session.copy(session.reviewPlan!.materials.selection, message: "copied", to: clipboard)
        try check(clipboard.string(forType: .string) == source, "T09 original copy")
        session.invalidateSelection()
        session.closeRequested(close: { fatalError("Discarded edited draft without confirmation") })
        try check(session.confirmation == .discardDraft, "T07 unconfirmed switch discarded edits")
        session.acceptConfirmation(close: {})
        try check(session.draft == nil && session.original == nil && session.checked.isEmpty, "T07 after close")
        let reopened = LocalDraftSession(original: source, store: store)
        try await eventually("A18 reopened") { reopened.snapshot != nil }
        try check(reopened.draft == nil && reopened.snapshot?.items.contains(mapping["A"]!) == false, "A18 reopen")
        let mode = work.appendingPathComponent("mode")
        try "delay".write(to: mode, atomically: true, encoding: .utf8)
        let capture = work.appendingPathComponent("capture.jsonl")
        let before = (try? Data(contentsOf: capture).count) ?? 0
        let plan = try LocalDraftPlan(selection: source, skill: .reply, instruction: "", records: [], target: options.a)
        let cancelled = Task { try await LocalDraftClient.generate(plan, fixturePort: port) }
        try await eventually("transport received POST before cancellation") {
            ((try? Data(contentsOf: capture).count) ?? 0) > before
        }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw Failure("Transport ignored cancel") }
        catch is CancellationError {}
        try await render(store: store, options: options, output: output)
        print("T07 T08 T09 / A17–A20: late-result rejection, edit protection, simulated marked text, layout and clipboard")
    }

    private static func render(store: LocalMemoryStore, options: Options, output: URL) async throws {
        var ordinary: (String, String, Int)?
        let selection = SelectionAIPanel(request: SelectionAIRequest(conversationCompletion: { instruction, source, history in
            ordinary = (instruction, source, history.count)
            return "ordinary fixture response"
        }))
        let session = LocalDraftSession(original: source, store: store, skills: { options.skills },
                                        targets: { options.targets }, generate: { _ in
            "Thank you for the quote. Could you confirm the unit price and estimated arrival date?"
        })
        selection.makeLocalDraftForTests = { _ in session }
        var panel: SelectionKeyPanel?
        selection.presentOffscreen = { panel = $0 }
        selection.openChromeField(source, selected: true, canUseSource: { true }, submit: { _, _, _ in false }, cancel: { })
        guard let panel else { throw Failure("Missing native panel") }
        defer { selection.hide(); panel.close() }
        try snapshot(selection, size: panel.contentRect(forFrameRect: panel.frame).size, "01-writing-tools", output)
        selection.openLocalDraft()
        try await eventually("render local materials") { session.snapshot != nil }
        try snapshot(selection, size: NSSize(width: 440, height: 500), "02-default-no-selection", output)
        session.chooseSkill(.replyV1)
        session.chooseTarget(options.a.id)
        session.confirmOffline(true)
        for record in session.visibleRecords.prefix(2) { session.toggle(record.id) }
        let narrow = NSSize(width: 320, height: 550)
        try snapshot(selection, size: narrow, "03-narrow-dark-materials", output, dark: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        if let field = panel.localDraftInstruction {
            _ = panel.makeFirstResponder(field)
        }
        guard let editor = panel.firstResponder as? NSTextView else { throw Failure("Missing native request editor") }
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try check(panel.hasMarkedText, "Missing simulated IME composition")
        for (code, symbol, flags): (UInt16, String, NSEvent.ModifierFlags) in [
            (36, "\r", .command), (53, "\u{1b}", []), (48, "\t", []), (0, "a", [])
        ] {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                         timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                         characters: symbol, charactersIgnoringModifiers: symbol, isARepeat: false, keyCode: code)!
            try check(!selection.localDraftKeyForTests(event) && !session.running, "A20 composition consumed \(code)")
        }
        editor.unmarkText()
        session.updateInstruction("")
        session.requestDraft()
        try await eventually("render review") { session.isReviewing }
        session.review = .edit
        try snapshot(selection, size: narrow, "04-narrow-dark-review", output, dark: true)
        session.editDraft("Edited offline fixture draft.")
        session.changeReview(false)
        session.requestDraft()
        try snapshot(selection, size: narrow, "05-protect-edited-draft", output, dark: true)
        let prior = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain([L10n.preferenceKey: "zh-Hans"], forName: UserDefaults.argumentDomain)
        try snapshot(selection, size: narrow, "06-chinese-light-confirmation", output)
        UserDefaults.standard.setVolatileDomain(prior, forName: UserDefaults.argumentDomain)
        selection.closeLocalDraft()
        session.acceptConfirmation(close: selection.completeLocalDraftClose)
        selection.customInstruction = "Ordinary writing fixture"
        selection.runCustom()
        try await eventually("ordinary fixture") { ordinary != nil }
        try check(ordinary?.0 == "Ordinary writing fixture" && ordinary?.1 == source && ordinary?.2 == 0,
                  "T01 normal writing path inherited local materials or history")
    }

    /// One native process, one profile store and the same loopback capture for both request routes.
    private static func mergedWritingBoundaries(port: UInt16, output: URL, work: URL) async throws {
        let mode = work.appendingPathComponent("mode")
        try "success".write(to: mode, atomically: true, encoding: .utf8)
        let capture = work.appendingPathComponent("capture.jsonl")
        func bodies() throws -> [[String: Any]] {
            try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map { line in
                let entry = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
                return try JSONSerialization.jsonObject(with: Data((entry["body"] as! String).utf8)) as! [String: Any]
            }
        }
        let config = UserDefaults(suiteName: "local.notescopilot.fusion." + UUID().uuidString)!
        let oldConfig = Config.defaults, oldProfiles = ProfileStore.defaults, oldChat = ChatSessionStore.defaults
        Config.defaults = config
        ProfileStore.defaults = config
        ChatSessionStore.defaults = config
        defer {
            Config.defaults = oldConfig
            ProfileStore.defaults = oldProfiles
            ChatSessionStore.defaults = oldChat
        }
        let remote = ModelProfile(name: "Legacy remote fixture", baseURL: "https://legacy.invalid/v1",
                                  apiKey: "fixture-key", model: "legacy-remote")
        func configure(_ profiles: [ModelProfile]) throws {
            config.setVolatileDomain([
                "nc.profiles": try JSONEncoder().encode(profiles),
                "nc.activeProfileID": profiles[0].id.uuidString,
                "nc.continuous": true
            ], forName: UserDefaults.argumentDomain)
        }
        try configure([remote])
        let key = FixtureKey()
        let directory = work.appendingPathComponent("BoundaryMemory")
        let store = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        let keyBoard = NSPasteboard.withUniqueName()
        defer { keyBoard.releaseGlobally() }
        keyBoard.setString("clipboard-fusion-marker", forType: .string)
        let baseline = try bodies().count
        let legacy = LocalDraftSession(original: "legacy fixture selection", store: store)
        try await eventually("legacy settings") { legacy.snapshot != nil }
        legacy.requestDraft()
        let afterLegacy = try bodies().count
        try check(legacy.targets.isEmpty && !legacy.running && legacy.snapshot?.items.isEmpty == true &&
                  key.accesses.isEmpty && !FileManager.default.fileExists(atPath: directory.path) &&
                  afterLegacy == baseline, "Legacy remote-only config must not migrate, create a key, or submit")
        legacy.dispose()

        let ordinary = ModelProfile(name: "Ordinary model fixture", baseURL: "http://127.0.0.1:\(port)/v1",
                                    apiKey: "", model: "ordinary-fusion")
        let local = ModelProfile(name: "Local fixture", baseURL: "http://localhost:11434/v1", model: "local-fusion")
        let target = LocalDraftTarget(id: local.id, baseURL: local.baseURL, model: local.model, hasKey: false)!
        let source = "source-fusion-marker"
        try configure([ordinary, local])
        let selectedMarker = "memory-selected-fusion-marker"
        let unselectedMarker = "memory-unselected-fusion-marker"
        let selectedRecord = LocalMemoryRecord(text: selectedMarker)
        let unselectedRecord = LocalMemoryRecord(text: unselectedMarker)
        let unrelatedRecord = LocalMemoryRecord(text: "Unrelated test snippet")
        let prior = LocalMemorySnapshot(revision: UUID(), items: [unselectedRecord, selectedRecord, unrelatedRecord])
        try LegacyMemoryFixture.write(prior, to: directory, key: key.use(true))
        let records = try await store.snapshot()
        try check(records == prior, "Legacy migration changed the source references")

        func checkLatest(_ session: LocalDraftSession, memory: [String]?) throws {
            let body = (try bodies()).last!
            let messages = body["messages"] as! [[String: String]]
            let user = try JSONSerialization.jsonObject(with: Data(messages.last!["content"]!.utf8)) as! [String: Any]
            let sameMemory = memory == nil ? user["memory"] == nil : user["memory"] as? [String] == memory
            try check(body["model"] as? String == local.model && user["selection"] as? String == session.original &&
                      sameMemory && session.reviewPlan?.materials.memory == memory,
                      "Sent and reviewed materials must agree")
        }

        let search = LocalDraftSession(original: source, store: store, targets: { [target] }, generate: {
            try await LocalDraftClient.generate($0, fixturePort: port)
        })
        try await eventually("migrated results") { search.snapshot?.items.count == 3 }
        search.query = "fusion-marker"
        search.chooseTarget(local.id)
        search.confirmOffline(true)
        search.updateInstruction("Respond to the selection.")
        try check(search.visibleRecords == Array(records.items.prefix(2)) && search.materials.memory == nil,
                  "Search shows multiple matches without selecting any")
        search.requestDraft()
        try await eventually("wire with no selected records") { search.isReviewing }
        try checkLatest(search, memory: nil)
        search.changeReview(false)
        search.query = ""
        search.toggle(selectedRecord.id)
        search.toggle(unselectedRecord.id)
        search.toggle(unrelatedRecord.id)
        let twoSelected = [unselectedMarker, selectedMarker]
        try check(search.materials.memory == twoSelected, "Preview permits two snippets in display order")
        search.requestDraft()
        try await eventually("wire with two selected records") { search.isReviewing }
        try checkLatest(search, memory: twoSelected)

        let independent = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        let beforeStaleSearch = try bodies().count
        for edit in [true, false] {
            let stale = LocalDraftSession(original: source, store: store, targets: { [target] }, generate: {
                try await LocalDraftClient.generate($0, fixturePort: port)
            })
            try await eventually("migrated selection for stale test") { stale.snapshot != nil }
            stale.chooseTarget(local.id)
            stale.confirmOffline(true)
            stale.updateInstruction("Respond to the selection.")
            stale.toggle(unselectedRecord.id)
            let current = try await independent.snapshot()
            let change: LocalMemoryChange = edit ? .edit(unselectedRecord.id, "edited-fusion-marker") : .delete(unselectedRecord.id)
            _ = try await independent.commit(change, expected: current.revision)
            stale.requestDraft()
            try await eventually("changed selection rejected before send") { stale.status != nil && !stale.running && stale.checked.isEmpty }
            try check(try bodies().count == beforeStaleSearch, "An edited or deleted old selection reached the wire")
            stale.dispose()
        }
        search.dispose()

        let mismatched = LocalDraftSession(original: source, store: store, targets: { [target] }, generate: {
            try await LocalDraftClient.generate($0, fixturePort: port)
        })
        try await eventually("load before database replacement") { mismatched.snapshot != nil }
        mismatched.chooseTarget(local.id)
        mismatched.confirmOffline(true)
        mismatched.updateInstruction("Respond to the selection.")
        mismatched.toggle(selectedRecord.id)
        let foreignPath = work.appendingPathComponent("ForeignBoundaryMemory")
        let foreign = LocalMemoryStore(directory: foreignPath, key: { try key.use($0) })
        _ = try await foreign.commit(.add("foreign-fusion-marker"), expected: nil)
        let filename = "memory.sqlite3"
        let database = directory.appendingPathComponent(filename)
        let originalBytes = try Data(contentsOf: database)
        try Data(contentsOf: foreignPath.appendingPathComponent(filename)).write(to: database)
        mismatched.requestDraft()
        try await eventually("wrong library rejected before generation") { mismatched.status != nil && !mismatched.running }
        try check(try bodies().count == beforeStaleSearch, "A selection reached the wire after a mismatched database restore")
        try originalBytes.write(to: database)
        mismatched.dispose()

        let removed = try await store.commit(.delete(unrelatedRecord.id), expected: try await store.snapshot().revision)
        _ = try await store.commit(.add(unselectedMarker), expected: removed.revision)
        let baselineAfterSearch = try bodies().count

        let request = SelectionAIRequest()
        let tools = SelectionAIPanel(request: request, defaults: config)
        let late = LateReplies()
        var nextLocalReplyShouldWait = false
        tools.makeLocalDraftForTests = { selection in
            LocalDraftSession(original: selection, store: store, generate: { plan in
                if nextLocalReplyShouldWait { return try await late.generate(plan) }
                return try await LocalDraftClient.generate(plan, fixturePort: port)
            })
        }
        var window: SelectionKeyPanel?
        tools.presentOffscreen = { window = $0; $0.contentView?.layoutSubtreeIfNeeded() }
        tools.openChromeField(source, selected: true, canUseSource: { true },
                              submit: { _, _, _ in false }, cancel: {})
        defer { tools.hide(); window?.close() }
        tools.openLocalDraft()
        guard let draft = tools.localDraft else { throw Failure("Plus did not open local workspace") }
        try await eventually("local snippets") { draft.snapshot?.items.count == 2 }
        try check(draft.checked.isEmpty && draft.target == nil && draft.targets.map(\.id) == [local.id],
                  "Plus defaults to no memory and offers only the supported local profile")
        draft.chooseTarget(local.id)
        draft.confirmOffline(true)
        draft.updateInstruction("Local fixture instruction")
        draft.query = "fusion-marker"
        draft.toggle(selectedRecord.id)
        try check(draft.visibleRecords.count == 2 && draft.materials.memory == [selectedMarker],
                  "Only the checked result is part of the material preview")
        draft.requestDraft()
        try await eventually("local wire response") { draft.isReviewing }
        try checkLatest(draft, memory: [selectedMarker])
        print("Migrated memory search: multiple matches, preview matches wire, edits, deletions and a mismatched database block stale selections")
        draft.copy(draft.draft!, message: "copied", to: keyBoard)
        try check(keyBoard.string(forType: .string) == draft.draft, "Local copy returns the local draft")
        keyBoard.setString("clipboard-fusion-marker", forType: .string)
        tools.closeLocalDraft()
        try check(tools.localDraft == nil && draft.original == nil && draft.checked.isEmpty &&
                  draft.reviewPlan == nil && tools.returnedFromLocalDraft, "Closing local drafting discards its materials and returns focus to Plus")
        try check(tools.performToolKey("i") && window?.instructionField?.currentEditor() === window?.firstResponder,
                  "I still focuses the ordinary instruction after returning from Plus")
        tools.customInstruction = "ordinary I fixture"
        tools.runCustom()
        await request.task?.value
        let ordinaryText = "hand-edited ordinary fusion draft"
        tools.selectReviewMode(.edit)
        tools.updateResult(ordinaryText)
        tools.chooseAnotherTool()
        tools.customInstruction = "unsent B fixture"
        nextLocalReplyShouldWait = true
        tools.openLocalDraft()
        let waiting = tools.localDraft!
        try await eventually("second local workspace") { waiting.snapshot?.items.count == 2 }
        waiting.chooseTarget(local.id)
        waiting.confirmOffline(true)
        waiting.updateInstruction("local response held")
        waiting.requestDraft()
        try await eventually("pending local reply") { late.jobs.count == 1 }
        waiting.stop()
        tools.closeLocalDraft()
        try check(tools.phase == .review && tools.reviewMode == .edit && tools.result == ordinaryText,
                  "Stopping Plus returns to the same edited ordinary review")
        tools.updateResult("new ordinary edit")
        late.reply(0, .success("obsolete local reply"))
        try await Task.sleep(for: .milliseconds(25))
        tools.copy(original: false, to: keyBoard)
        try check(keyBoard.string(forType: .string) == "new ordinary edit" && tools.localDraft == nil,
                  "Late local reply never replaces the ordinary edit or its copy object")
        tools.chooseAnotherTool()
        try check(tools.customInstruction == "unsent B fixture", "B keeps the unsubmitted instruction through Plus and back")
        keyBoard.setString("clipboard-fusion-marker", forType: .string)

        let reference = ExplainReference(application: "Fixture Notes", title: "reference-fusion-marker")
        var liveReference = reference
        tools.installExplainCaptureForTests(ExplainCapture(bundleID: "fixture.reference", original: reference, read: { liveReference }))
        tools.setExplainOption(\.source, true)
        tools.setExplainOption(\.title, true)
        let explain = selectionQuickActions.first { $0.shortcut == "e" }!
        tools.run(explain)
        await request.task?.value
        try check(tools.explainSent == reference, "Explain displays exactly its sent reference fields")

        let chat = ChatEngine()
        chat.continuous = true
        chat.setContext("main-panel-fusion-context", source: "手动输入")
        chat.run(prompt: "main panel fixture task")
        try await eventually("main panel fixture") { !chat.busy }
        let requests = Array(try bodies().dropFirst(baselineAfterSearch))
        try check(requests.count == 4, "Only the four deliberate network requests were sent")
        let wire = try requests.map { try JSONSerialization.data(withJSONObject: $0) }
            .map { String(decoding: $0, as: UTF8.self) }
        try check(wire[1].contains("ordinary I fixture") && !wire[1].contains("reference-fusion-marker") &&
                  wire[2].contains("reference-fusion-marker") && !wire[3].contains("reference-fusion-marker") &&
                  wire[3].contains("main-panel-fusion-context"), "I, Explain and main panel match their separate scopes")
        try check(wire.dropFirst().allSatisfy { !$0.contains(selectedMarker) && !$0.contains(unselectedMarker) } &&
                  wire.allSatisfy { !$0.contains("clipboard-fusion-marker") } &&
                  keyBoard.string(forType: .string) == "clipboard-fusion-marker", "No ordinary request or clipboard mixes in local memory")
        try snapshot(tools, size: NSSize(width: 320, height: 320), "07-fusion-ordinary-explain", output)
        let summarize = selectionQuickActions.first { $0.shortcut == "s" }!
        tools.chooseAnotherTool()
        tools.run(summarize)
        await request.task?.value
        tools.updateResult("edited summary fixture")
        tools.chooseAnotherTool()
        tools.customInstruction = "unsent replacement instruction"
        try "delay".write(to: mode, atomically: true, encoding: .utf8)
        let beforeStop = try bodies().count
        tools.run(explain)
        let stopped = request.task
        try await eventually("Explain reached the wire before Stop") { ((try? bodies().count) ?? 0) == beforeStop + 1 }
        tools.stopGeneration()
        try check(tools.result == "edited summary fixture" && tools.action == summarize && tools.explainSent.fields.isEmpty,
                  "Stop restores the edited Summary and its displayed materials")
        try "success".write(to: mode, atomically: true, encoding: .utf8)
        tools.regenerate()
        await request.task?.value
        await stopped?.value
        let afterG = try bodies()
        let rerun = afterG.last?["messages"] as? [[String: String]]
        let original = afterG[beforeStop - 1]["messages"] as? [[String: String]]
        try check(rerun == original && tools.action == summarize && tools.explainSent.fields.isEmpty,
                  "G reuses the restored Summary request and never sends references from the stopped Explain")
        tools.chooseAnotherTool()
        try check(tools.customInstruction == "unsent replacement instruction", "B preserves an unsubmitted instruction across quick tools")
        tools.returnToDraft()
        tools.updateResult("edited summary before failed follow-up")
        tools.beginFollowUp()
        tools.customInstruction = "follow-up fixture fails"
        try "auth".write(to: mode, atomically: true, encoding: .utf8)
        tools.runCustom()
        await request.task?.value
        try check(tools.result == "edited summary before failed follow-up" && tools.action == summarize,
                  "Failed follow-up restores the preceding edited Summary")
        tools.beginFollowUp()
        try check(tools.customInstruction == "follow-up fixture fails", "F keeps a failed follow-up editable for another attempt")
        tools.cancelFollowUp()
        try "success".write(to: mode, atomically: true, encoding: .utf8)
        tools.regenerate()
        await request.task?.value
        let afterFailureG = try bodies()
        try check(afterFailureG.last?["messages"] as? [[String: String]] == original,
                  "G after failed follow-up uses the actual restored prompt")

        tools.chooseAnotherTool()
        tools.run(explain)
        await request.task?.value
        let beforeStale = try bodies().count
        liveReference.title = "new unrelated title"
        tools.regenerate()
        let afterStale = try bodies().count
        try check(tools.phase == .menu && tools.explainExpanded && afterStale == beforeStale,
                  "G with stale Explain references asks for explicit review and sends no request")
        liveReference = reference
        tools.run(explain)
        await request.task?.value
        let beforeDestinationChange = try bodies().count
        let newDestination = ModelProfile(name: "Changed fixture profile", baseURL: ordinary.baseURL,
                                          model: "new fixture model")
        try configure([newDestination, local])
        tools.regenerate()
        let afterDestinationChange = try bodies().count
        try check(tools.phase == .menu && tools.explainExpanded && afterDestinationChange == beforeDestinationChange,
                  "A changed destination requires explicit review before resending Explain references")
        try configure([ordinary, local])
        let followUpSource = "fresh writing selection for a synthetic market note"
        tools.openChromeField(followUpSource, selected: true, safari: true, canUseSource: { true },
                              submit: { _, _, _ in false }, cancel: {})
        tools.customInstruction = "Summarize the market note"
        tools.runCustom()
        await request.task?.value
        try check(tools.displayEarlierTurns.isEmpty, "A new host field starts with an empty transcript")
        for number in 1...7 {
            tools.beginFollowUp()
            tools.customInstruction = "Market follow-up \(number)"
            tools.runCustom()
            await request.task?.value
        }
        let edited = "The market opens at nine. Keep the handwritten correction."
        tools.updateResult(edited)
        let earlier = tools.displayEarlierTurns
        try check(earlier.count == 7 && tools.resultEdited, "The ordinary transcript includes all seven earlier answers")
        let beforePlus = try bodies().count
        tools.chooseAnotherTool()
        nextLocalReplyShouldWait = false
        tools.openLocalDraft()
        guard let localReview = tools.localDraft else { throw Failure("Plus did not reopen from a followed-up draft") }
        try await eventually("local session after repeated ordinary follow-up") { localReview.snapshot?.items.count == 2 }
        localReview.query = "fusion-marker"
        localReview.chooseTarget(local.id)
        localReview.confirmOffline(true)
        localReview.updateInstruction("Draft a short market announcement.")
        try check(localReview.visibleRecords.count == 2 && localReview.checked.isEmpty && localReview.materials.memory == nil,
                  "Switching from an ordinary transcript does not preselect local memory")
        localReview.requestDraft()
        try await eventually("new local request with no selected records") { localReview.isReviewing }
        try checkLatest(localReview, memory: nil)
        let localPackets = try bodies()
        let localMessages = localPackets.last?["messages"] as? [[String: String]]
        let localUser = try JSONSerialization.jsonObject(with: Data((localMessages?.last?["content"] ?? "").utf8)) as? [String: Any]
        try check(localPackets.count == beforePlus + 1 && localMessages?.count == 2 &&
                  Set(localUser?.keys.map { $0 } ?? []) == ["selection", "instruction"],
                  "Local generation sends fresh materials and no ordinary turn history")
        tools.closeLocalDraft()
        try check(tools.result == edited && tools.displayEarlierTurns == earlier && tools.localDraft == nil,
                  "Returning from Plus restores both the hand edit and its earlier answers")

        tools.chooseAnotherTool()
        nextLocalReplyShouldWait = true
        tools.openLocalDraft()
        guard let staleDraft = tools.localDraft else { throw Failure("Plus did not open to test a late reply") }
        try await eventually("new local workspace with a deferred response") { staleDraft.snapshot?.items.count == 2 }
        staleDraft.chooseTarget(local.id)
        staleDraft.confirmOffline(true)
        staleDraft.updateInstruction("Hold this local draft.")
        let lateIndex = late.jobs.count
        staleDraft.requestDraft()
        try await eventually("second pending local reply") { late.jobs.count == lateIndex + 1 }
        staleDraft.stop()
        tools.closeLocalDraft()
        tools.beginFollowUp()
        tools.customInstruction = "What should go on the sign?"
        tools.runCustom()
        await request.task?.value
        late.reply(lateIndex, .success("expired local draft marker"))
        try await Task.sleep(for: .milliseconds(25))
        let lastPackets = try bodies()
        let lastOrdinary = lastPackets.last?["messages"] as? [[String: String]] ?? []
        let expectedPrior = Array(earlier.suffix(5)).flatMap { turn in
            [["role": "user", "content": turn.question ?? ""], ["role": "assistant", "content": turn.answer]]
        } + [["role": "user", "content": "Market follow-up 7"], ["role": "assistant", "content": edited]]
        try check(lastPackets.count == beforePlus + 2 && lastOrdinary.count == 14 &&
                  Array(lastOrdinary.dropFirst().dropLast()) == expectedPrior &&
                  lastOrdinary.last == ["role": "user", "content": "What should go on the sign?"],
                  "Ordinary F resumes with exactly the original six exchanges and its edited answer")
        try check(tools.displayEarlierTurns.count == 8 && tools.displayEarlierTurns.last?.answer == edited &&
                  !tools.result.contains("expired local draft marker") && tools.localDraft == nil,
                  "A canceled local reply cannot replace a later follow-up or its mirrored history")
        print("FUSION: ordinary follow-up survives Plus, unchecked memories stay off the wire, late local replies are ignored and ordinary context remains six exchanges")
    }

    private static func recallAndComparison(port: UInt16, output: URL, work: URL) async throws {
        let key = FixtureKey()
        let directory = work.appendingPathComponent("RecallMemory")
        let store = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        let otherWindow = LocalMemoryStore(directory: directory, key: { try key.use($0) })
        let topic = "蓝鲸项目 PRJ42 的交货凭证须附箱单。"
        let saved = "请确认蓝鲸项目 PRJ42 的验收联系人。"
        let proposed = "验收联系人请核实，蓝鲸项目 PRJ42。"
        let separate = "星图订单的冷链运输费单列。"
        let foreign = "琥珀项目 MH32 的冷链运输费单列。"
        let sharedModel = "琥珀仓储｜PRJ42 的交货凭证须附箱单。"
        var current = LocalMemorySnapshot.empty
        for phrase in [topic, saved, separate, foreign, sharedModel, "请检查这个项目计划。"] {
            current = try await store.commit(.add(phrase), expected: current.revision)
        }
        let baseCount = current.items.count
        let topicRecord = current.items.first { $0.text == topic }!
        let savedRecord = current.items.first { $0.text == saved }!
        let options = Options()
        let skill = LocalDraftSkill(id: .custom(UUID()), label: "星图冷链", instruction: "检查冷链运输费。")
        let tools = SelectionAIPanel(request: SelectionAIRequest())
        var panel: SelectionKeyPanel?
        tools.presentOffscreen = { panel = $0 }
        tools.makeLocalDraftForTests = { text in
            LocalDraftSession(original: text, store: store, skills: { [skill] }, targets: { options.targets }, generate: {
                try await LocalDraftClient.generate($0, fixturePort: port)
            })
        }
        let source = "ＰＲＪ４２：蓝鲸项目交付凭证何时确认？"
        tools.openChromeField(source, selected: true, canUseSource: { true },
                              submit: { _, _, _ in false }, cancel: {})
        try check(tools.localDraft == nil, "Ordinary writing opened memory")
        tools.openLocalDraft()
        guard let session = tools.localDraft, let panel else { throw Failure("Production entry did not open recall panel") }
        defer { tools.hide(); panel.close() }
        let capture = work.appendingPathComponent("capture.jsonl")
        func packets() -> [Substring] {
            ((try? String(contentsOf: capture, encoding: .utf8)) ?? "").split(separator: "\n")
        }
        func checkWire(_ expected: [String]?, _ count: Int) throws {
            let received = packets()
            try check(received.count == count, "Unexpected request count")
            let packet = try JSONSerialization.jsonObject(with: Data(received.last!.utf8)) as! [String: Any]
            let request = try JSONSerialization.jsonObject(with: Data((packet["body"] as! String).utf8)) as! [String: Any]
            let content = (request["messages"] as! [[String: String]]).last!["content"]!
            let materials = try JSONSerialization.jsonObject(with: Data(content.utf8)) as! [String: Any]
            let keys: Set<String> = expected == nil ? ["selection", "instruction"] : ["selection", "instruction", "memory"]
            try check(Set(materials.keys) == keys && materials["selection"] as? String == source &&
                materials["instruction"] as? String == "冷链运输费如何列出？" && materials["memory"] as? [String] == expected &&
                session.reviewPlan?.materials.memory == expected, "Wire included unpicked snippets, search or ranking evidence")
        }
        try "success".write(to: work.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let initialRequests = packets().count
        try await eventually("recall panel loaded") { session.suggestions.contains { $0.record == topicRecord } }
        try check(session.suggestions.map(\.id) == [topicRecord.id] && session.materials.memory == nil,
                  "Selection recall was less specific than the task phrase or marked a record")
        let prior = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain([L10n.preferenceKey: "zh-Hans"], forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        let narrow = NSSize(width: 330, height: 600)
        try snapshot(tools, size: narrow, "10-local-memory-recall-zh", output)
        let initial = session.suggestions
        session.updateInstruction("冷链运输费如何列出？")
        try check(session.suggestions == initial && !session.didRecallIntent, "Typing invoked recall")
        session.chooseSkill(skill.id)
        try check(session.suggestions.contains { $0.record.text == separate && $0.source == .skill }, "Skill recall failed")
        session.chooseSkill(nil)
        session.suggestForIntent()
        try check(session.suggestions.contains { $0.record.text == separate && $0.source == .intent }, "Explicit intent recall failed")
        try check(!session.suggestions.contains { $0.record.text == foreign }, "An explicitly different project entered recall")
        session.toggle(topicRecord.id)
        session.toggle(topicRecord.id)
        try snapshot(tools, size: narrow, "12-local-memory-intent-zh", output)
        session.query = "交付凭证  ＰＲＪ - ４２"
        try check(session.visibleRecords.contains(topicRecord) && session.checked.isEmpty, "Manual search did not find a reformatted query")
        session.query = "PRJ42；蓝鲸，交付凭证"
        try check(session.visibleRecords.first == topicRecord && !session.visibleRecords.contains { $0.text == sharedModel },
                  "A detached subject did not constrain the shared model")
        session.query = "PRJ42"
        try check(session.visibleRecords.contains { $0.text == sharedModel }, "Bare model lookup lost a valid row")
        session.query = "search-private-fixture"
        try check(session.visibleRecords.isEmpty, "Unrelated search displayed a result")
        session.chooseTarget(options.a.id)
        session.confirmOffline(true)
        try check(session.materials.memory == nil && packets().count == initialRequests, "Review or search sent a request")
        session.requestDraft()
        try await eventually("request with unselected suggestions") { session.isReviewing }
        try checkWire(nil, initialRequests + 1)
        session.changeReview(false)
        session.query = ""

        session.beginEdit()
        session.updateEditorText(" \(saved)\n")
        session.saveEditor()
        try check(session.duplicate?.exact == true && session.duplicate?.record == savedRecord && session.checked.isEmpty,
            "Exact duplicate did not show the saved record")
        try check(try await store.snapshot() == current, "Inspecting exact duplicate wrote to SQLite")
        session.useExistingSnippet()
        try await eventually("explicit existing selection") { session.checked == [savedRecord.id] && !session.memoryBusy }
        try check(session.editor?.text == " \(saved)\n" && session.materials.memory == [saved], "Existing choice lost the editor input")
        session.cancelEditor()
        session.requestDraft()
        try await eventually("request with one explicit selection") { session.isReviewing }
        try checkWire([saved], initialRequests + 2)
        session.changeReview(false)

        session.beginEdit()
        session.updateEditorText(proposed)
        session.saveEditor()
        try check(session.duplicate?.exact == false && session.duplicate?.record == savedRecord, "Missing near comparison")
        try snapshot(tools, size: NSSize(width: 330, height: 690), "11-local-memory-similar-zh", output)
        session.cancelComparison()
        try check(session.editor?.text == proposed && session.checked.isEmpty,
                  "Comparison cancel changed input or restored the previous request’s picks")
        session.saveEditor()
        let updatedElsewhere = "请帮忙确认蓝鲸项目 PRJ42 的验收联系人。"
        current = try await otherWindow.commit(.edit(savedRecord.id, updatedElsewhere), expected: current.revision)
        session.updateExistingSnippet()
        try await eventually("stale comparison rejected by SQLite") {
            session.snapshot == current && !session.memoryBusy && session.memoryError != nil
        }
        try check(!session.editorIsCurrent && session.editor?.text == proposed && session.checked.isEmpty,
            "Concurrent change discarded proposed wording or left a stale choice")
        session.retryEditorOnLatest()
        session.saveEditor()
        try check(session.duplicate?.record.text == updatedElsewhere, "Review failed to show the updated saved wording")
        session.updateExistingSnippet()
        try await eventually("explicit update") { session.editor == nil && session.snapshot?.items.first?.text == proposed }
        try check(session.snapshot?.items.first?.id == savedRecord.id && session.snapshot?.items.count == baseCount, "Update was not in place")

        session.beginEdit()
        session.updateEditorText(saved)
        session.saveEditor()
        try check(session.duplicate?.exact == false, "Variant wasn't offered Keep Both")
        session.keepBothSnippets()
        try await eventually("kept both variants") { session.editor == nil && session.snapshot?.items.count == baseCount + 1 }
        session.beginEdit(topicRecord)
        session.updateEditorText(saved)
        session.saveEditor()
        try check(session.duplicate?.exact == true && session.duplicate?.record.id != savedRecord.id, "Exact match did not take precedence during edit")
        session.cancelEditor()
        let disallowed = "不确认蓝鲸项目 PRJ42 的验收联系人。"
        session.beginEdit()
        session.updateEditorText(disallowed)
        session.saveEditor()
        try await eventually("negated snippet saved separately without a comparison") {
            session.editor == nil && session.snapshot?.items.count == baseCount + 2
        }
        session.query = "验收联系人"
        try check(session.duplicate == nil && session.visibleRecords.contains { $0.text == saved } &&
            session.visibleRecords.contains { $0.text == disallowed }, "Literal lookup did not surface both separately saved notes")
        try snapshot(tools, size: narrow, "13-local-memory-conflict-zh", output)
        session.query = "PRJ42 联系人 验收"
        try check(session.visibleRecords.contains { $0.text == saved } &&
            session.visibleRecords.contains { $0.text == disallowed }, "Neutral fuzzy lookup excluded one polarity")
        try snapshot(tools, size: narrow, "14-local-memory-neutral-zh", output)

        session.query = ""
        let shipping = "白鸥仓储｜DV-24 的 2027-04-10 是交运日，验收日期待定。"
        session.beginEdit()
        session.updateEditorText(shipping)
        session.saveEditor()
        try await eventually("dated title saved") { session.editor == nil && session.snapshot?.items.first?.text == shipping }
        session.beginEdit()
        session.updateEditorText("验收日期待定。白鸥仓储 DV-24：交运日为 2027/04/10。")
        session.saveEditor()
        try check(session.duplicate?.exact == false && session.duplicate?.record.text == shipping,
                  "Date and event rewording was not reviewable")
        try snapshot(tools, size: NSSize(width: 330, height: 690), "15-local-memory-iso-zh", output)
        session.cancelEditor()

        let receipt = "杉坪财务｜FP-14 的收据由甲方查验。"
        session.beginEdit()
        session.updateEditorText(receipt)
        session.saveEditor()
        try await eventually("receipt saved") { session.editor == nil && session.snapshot?.items.first?.text == receipt }
        let otherParty = "杉坪财务：乙方查验 FP-14 的收据。"
        session.beginEdit()
        session.updateEditorText(otherParty)
        session.saveEditor()
        try await eventually("different party saved separately") {
            session.editor == nil && session.snapshot?.items.first?.text == otherParty
        }
        session.beginEdit()
        session.updateEditorText("杉坪财务：甲方查验 FP-14 的收据。")
        session.saveEditor()
        try check(session.duplicate?.exact == false && session.duplicate?.record.text == receipt,
                  "Review must match the explicit actor and original numbered object")
        try snapshot(tools, size: NSSize(width: 330, height: 660), "16-local-memory-party-zh", output)
        session.cancelEditor()

        try check(session.checked.isEmpty && session.snapshot?.items.contains(topicRecord) == true &&
            packets().count == initialRequests + 2, "Duplicate actions altered an unrelated record or generated a draft")
        session.invalidateSelection()
        try check(session.suggestions.isEmpty, "Stale original continued exposing recommendations")
        print("Recall and deduplication: real panel entry, Chinese snapshots, explicit selection and isolated wire, comparison cancellation and SQLite version conflict passed")
    }

    private static func snapshot(_ model: SelectionAIPanel, size: NSSize, _ name: String,
                                 _ output: URL, dark: Bool = false) throws {
        let frame = NSRect(origin: .zero, size: size)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: SelectionToolsView(model: model, idealWidth: size.width))
        view.sizingOptions = []
        view.frame = frame
        window.contentView = view
        defer { window.close() }
        try snapshot(view, name, output)
    }

    private static func snapshot(_ view: NSView, _ name: String, _ output: URL) throws {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("No bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("No PNG") }
        try png.write(to: output.appendingPathComponent(name + ".png"))
    }
}
