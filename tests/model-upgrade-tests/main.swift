import AppKit
import Darwin
import Foundation

func fixturePath(_ key: String) -> URL {
    URL(fileURLWithPath: Bundle.main.object(forInfoDictionaryKey: key) as! String, isDirectory: true)
}

func mark(_ name: String, _ value: String) throws {
    try Data(value.utf8).write(to: fixturePath("NCFixturePath").appendingPathComponent(name), options: .atomic)
}

#if NC_NEW_MODEL_FIXTURE
func preserve(_ previousApp: URL) -> Bool {
    do {
        let start = ProcessInfo.processInfo.systemUptime
        let index = try ProofreadModelIndex.load(Bundle.main.url(forResource: "proofread-model-index", withExtension: "json")!)
        let store = ProofreadModelStore(root: fixturePath("NCFixturePath").appendingPathComponent("Models"), index: index)
        try store.preserve(legacySource: ProofreadModelSources.inside(previousApp))
        try mark("verified", String(format: "%.3fs %@", ProcessInfo.processInfo.systemUptime - start, store.installed.path))
        return true
    } catch {
        try? mark("preserve-failed", String(describing: error))
        return false
    }
}
if let result = UpdateInstaller.handleHelperInvocation(preservePreviousModel: preserve) { exit(result) }
#else
if let result = UpdateInstaller.handleHelperInvocation() { exit(result) }
#endif

let args = CommandLine.arguments
if args.count == 3, args[1] == "--fixture-upgrade" {
    do {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "NCFixtureExpectedVersion") as? String else {
            exit(2)
        }
        let transaction = try UpdateInstaller.prepare(stagedApp: URL(fileURLWithPath: args[2]),
                                                      installedApp: Bundle.main.bundleURL, expectedVersion: version)
        try UpdateInstaller.start(transaction)
        try mark("transaction", transaction.directory.path)
        exit(0)
    } catch { fputs("Could not start isolated update: \(error)\n", stderr); exit(1) }
}

@MainActor
final class Fixture: NSObject, NSApplicationDelegate {
    var timer: Timer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let rollback = UpdateInstaller.consumeRestartError() != nil
        guard UpdateInstaller.isUpdateRestartLaunch else {
            try? mark("missing-restart-arguments", String(getpid()))
            NSApp.terminate(nil)
            return
        }
        UpdateInstaller.acknowledgeStartup()
        try? mark(rollback ? "rolled-back" : "started", String(getpid()))
        let stop = fixturePath("NCFixturePath").appendingPathComponent("stop")
        let deadline = Date().addingTimeInterval(25)
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if FileManager.default.fileExists(atPath: stop.path) || Date() >= deadline {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
    }
}
let app = NSApplication.shared
let fixture = MainActor.assumeIsolated { Fixture() }
app.delegate = fixture
app.setActivationPolicy(.prohibited)
app.run()
