import AppKit
import Darwin

#if NC_UPDATE_FIXTURE_NEW
private let fixtureVersion = "2.13.1"
#else
private let fixtureVersion = "2.13.0"
#endif

private func installedVersion(at app: URL) -> String? {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        return nil
    }
    return plist["CFBundleShortVersionString"] as? String
}

private struct FixtureLocation {
    let installedApp = Bundle.main.bundleURL

    func sibling(_ name: String) -> URL {
        let directory = Bundle.main.object(forInfoDictionaryKey: "NCUpdateFixtureDirectory") as? String
        return (directory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? installedApp.deletingLastPathComponent()).appendingPathComponent(name)
    }

    func record(_ name: String, transactionDirectory: URL? = nil) {
        guard installedVersion(at: installedApp) == fixtureVersion else {
            fputs("Fixture executable and on-disk app versions differ.\n", stderr)
            exit(1)
        }
        let line = "\(name) \(fixtureVersion) \(getpid()) \(installedApp.path)\n"
        do {
            if let transactionDirectory {
                try Data(transactionDirectory.path.utf8).write(to: sibling("transaction-directory"), options: .atomic)
            }
            try Data(line.utf8).write(to: sibling(name), options: .atomic)
        } catch {
            fputs("Could not record fixture event: \(error)\n", stderr)
            exit(1)
        }
    }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private let location = FixtureLocation()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if fixtureVersion == "2.13.1", FileManager.default.fileExists(atPath: location.sibling("withhold-receipt").path) {
            location.record("refused-startup")
            NSApp.terminate(nil)
            return
        }
        guard UpdateInstaller.isUpdateRestartLaunch else {
            location.record("missing-restart-arguments")
            NSApp.terminate(nil)
            return
        }
        if fixtureVersion == "2.13.1", FileManager.default.fileExists(atPath: location.sibling("block-receipt").path),
           let flag = CommandLine.arguments.firstIndex(of: "--nc-update-started") {
            let manifest = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
            do {
                try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent().appendingPathComponent("launched"),
                                                        withIntermediateDirectories: false)
            } catch {
                NSApp.terminate(nil)
                return
            }
        }
        guard UpdateInstaller.acknowledgeStartup() else {
            location.record("startup-denied")
            NSApp.terminate(nil)
            return
        }
        location.record("started")
        let deadline = Date().addingTimeInterval(30)
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Date() > deadline || FileManager.default.fileExists(atPath: self.location.sibling("stop").path) {
                    NSApp.terminate(nil)
                }
            }
        }
    }
}

if let code = UpdateInstaller.handleHelperInvocation() {
    exit(code)
}

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--fixture-update" {
    guard CommandLine.arguments.count == 5 else { exit(2) }
    let location = FixtureLocation()
    let dmg = URL(fileURLWithPath: CommandLine.arguments[2])
    let checksum = CommandLine.arguments[3]
    let version = CommandLine.arguments[4]
    do {
        let transaction = try UpdatePackage.prepare(dmg: dmg, checksum: checksum,
                                                    installedApp: location.installedApp, expectedVersion: version)
        try UpdateInstaller.start(transaction)
        // The helper must wait for this process to exit before replacing it.
        Thread.sleep(forTimeInterval: 0.25)
        guard installedVersion(at: location.installedApp) == "2.13.0" else {
            fputs("The bundle was modified while the old process was running.\n", stderr)
            exit(1)
        }
        location.record("exiting", transactionDirectory: transaction.directory)
        exit(0)
    } catch {
        if let failure = error as? UpdateInstaller.Failure, failure == .unsupportedLocation {
            fputs("Update refused: unsupported location\n", stderr)
            exit(1)
        }
        fputs("Update refused: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

let app = NSApplication.shared
private let delegate = MainActor.assumeIsolated { FixtureDelegate() }
app.setActivationPolicy(.prohibited)
app.delegate = delegate
app.run()
