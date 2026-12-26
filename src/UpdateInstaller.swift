import AppKit
import Darwin
import OSLog
import Security

enum UpdateInstaller {
    enum Failure: LocalizedError {
        case invalidPackageVersion, untrustedPackage, unsupportedLocation, cannotPrepare, cannotStart, restartFailed

        var offersManualInstall: Bool {
            switch self {
            case .unsupportedLocation, .cannotPrepare, .cannotStart, .restartFailed: return true
            case .invalidPackageVersion, .untrustedPackage: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .invalidPackageVersion:
                return L10n.text("The update package doesn’t match the expected app or version.")
            case .untrustedPackage:
                return L10n.text("The update package couldn’t be verified with the NotesCopilot signing identity.")
            case .unsupportedLocation:
                return L10n.text("NotesCopilot can’t update itself from this location. Install the downloaded update manually.")
            case .cannotPrepare:
                return L10n.text("Couldn’t prepare the update. Install the downloaded update manually.")
            case .cannotStart:
                return L10n.text("Couldn’t start the installer. Install the downloaded update manually.")
            case .restartFailed:
                return L10n.text("The update couldn’t start. The previous version is still installed. You can install the update manually.")
            }
        }
    }

    fileprivate struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64

        init(_ path: URL) throws {
            var info = stat()
            guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsupportedLocation }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    struct Transaction: Codable {
        fileprivate let folder: URL
        fileprivate let installed: URL
        fileprivate let folderIdentity: Identity
        fileprivate let installedIdentity: Identity
        fileprivate let replacementIdentity: Identity
        fileprivate let originalCodeHash: Data
        fileprivate let replacementCodeHash: Data
        fileprivate let executableName: String
        fileprivate let version: String
        fileprivate let oldPID: Int32
        fileprivate let token: String

        fileprivate var replacement: URL { folder.appendingPathComponent("Replacement.app", isDirectory: true) }
        fileprivate var helperBundle: URL { folder.appendingPathComponent("Installer.app", isDirectory: true) }
        fileprivate var helper: URL { helperBundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(executableName) }
        fileprivate var manifest: URL { folder.appendingPathComponent("transaction.json") }
        fileprivate var ready: URL { folder.appendingPathComponent("ready") }
        fileprivate var receipt: URL { folder.appendingPathComponent("launched") }
        fileprivate var launchingPID: URL { folder.appendingPathComponent("launching") }
        var directory: URL { folder }
    }

    private struct SignedBundle {
        let version: String
        let minimumSystemVersion: String?
        let executable: URL
        let code: SecStaticCode
        let requirement: SecRequirement
        let identifier: String
        let team: String
        let hash: Data
    }

    private static let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        | kSecCSStrictValidate | kSecCSRestrictSymlinks)
    private static let helperFlag = "--nc-install-update"
    private static let receiptFlag = "--nc-update-started"
    private static let rollbackFlag = "--nc-update-rolled-back"
    private static let prefix = ".notescopilot-update-"
    private static let workspace = FileManager.default
    private static let logger = Logger(subsystem: "local.notescopilot.app", category: "update")

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    // macOS exposes system aliases such as /tmp and /var. Normalize the
    // containing path, while refusing a symbolic link as the bundle itself.
    private static func canonicalBundle(_ path: URL) throws -> URL {
        let path = path.standardizedFileURL
        guard (try? Identity(path)) != nil,
              let resolved = canonicalPath(path.deletingLastPathComponent().path) else { throw Failure.unsupportedLocation }
        return URL(fileURLWithPath: resolved, isDirectory: true).appendingPathComponent(path.lastPathComponent, isDirectory: true)
    }

    private static func signedBundle(at url: URL) throws -> SignedBundle {
        guard let location = try? canonicalBundle(url),
              location.pathExtension == "app" else { throw Failure.invalidPackageVersion }
        // NSBundle caches metadata by URL. Read the actual Info.plist because
        // the same path refers to a different bundle after the atomic swap.
        let manifest = location.appendingPathComponent("Contents/Info.plist")
        guard canonicalPath(manifest.path) == manifest.path,
              let bytes = try? Data(contentsOf: manifest),
              let info = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String,
              info["CFBundlePackageType"] as? String == "APPL",
              let version = info["CFBundleShortVersionString"] as? String,
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
              name != ".", name != "..", !name.contains("/") else { throw Failure.invalidPackageVersion }
        let executable = location.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
        guard canonicalPath(executable.path) == executable.path, workspace.isExecutableFile(atPath: executable.path),
              let architectures = CFBundleCopyExecutableArchitecturesForURL(location as CFURL) as? [NSNumber],
              architectures.contains(where: { $0.intValue == kCFBundleExecutableArchitectureARM64 })
        else { throw Failure.invalidPackageVersion }

        var anchor: SecRequirement?
        var code: SecStaticCode?
        var designated: SecRequirement?
        var rawInformation: CFDictionary?
        guard SecRequirementCreateWithString("anchor apple generic" as CFString, [], &anchor) == errSecSuccess,
              let anchor,
              SecStaticCodeCreateWithPath(location as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, anchor) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(code, [], &designated) == errSecSuccess, let designated,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &rawInformation) == errSecSuccess,
              let information = rawInformation as? [String: Any],
              information[kSecCodeInfoIdentifier as String] as? String == identifier,
              let team = information[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              let hash = information[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty else {
            throw Failure.untrustedPackage
        }
        return SignedBundle(version: version, minimumSystemVersion: info["LSMinimumSystemVersion"] as? String,
                            executable: executable, code: code, requirement: designated,
                            identifier: identifier, team: team, hash: hash)
    }

    private static func verifiedPair(stagedApp: URL, installedApp: URL,
                                     expectedVersion: String) throws -> (old: SignedBundle, new: SignedBundle) {
        let old = try signedBundle(at: installedApp)
        let new = try signedBundle(at: stagedApp)
        let system = ProcessInfo.processInfo.operatingSystemVersion
        guard let systemVersion = ReleaseVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"),
              old.identifier == new.identifier,
              new.version == expectedVersion,
              new.minimumSystemVersion.map({ ReleaseVersion($0).map { $0 <= systemVersion } == true }) ?? true,
              let installedVersion = ReleaseVersion(old.version),
              let offeredVersion = ReleaseVersion(expectedVersion), offeredVersion > installedVersion else {
            throw Failure.invalidPackageVersion
        }
        guard old.team == new.team,
              SecStaticCodeCheckValidity(new.code, flags, old.requirement) == errSecSuccess else {
            throw Failure.untrustedPackage
        }
        return (old, new)
    }

    static func validatePackage(stagedApp: URL, installedApp: URL, expectedVersion: String) throws {
        _ = try verifiedPair(stagedApp: stagedApp.standardizedFileURL, installedApp: installedApp.standardizedFileURL,
                             expectedVersion: expectedVersion)
    }

    static func permitsParent(path: String, mode: mode_t, owner: uid_t, group: gid_t, currentUID: uid_t) -> Bool {
        // The system's Applications folder is owned by root:admin. Grant no
        // other group-writable folder this exception, nor any world-writable folder.
        guard mode & S_IWOTH == 0, owner == currentUID || owner == 0 else { return false }
        return mode & S_IWGRP == 0 || (path == "/Applications" && owner == 0 && group == 80)
    }

    private static func verifyLocation(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        var volume = statfs()
        var installedInfo = stat()
        var parentInfo = stat()
        guard canonicalPath(url.path) == url.path,
              url.pathComponents.dropFirst().dropLast().allSatisfy({ !$0.hasSuffix(".app") }),
              !url.path.hasPrefix("/Volumes/"), !url.path.hasPrefix("/System/"),
              !url.pathComponents.contains("AppTranslocation"),
              lstat(url.path, &installedInfo) == 0, installedInfo.st_mode & S_IFMT == S_IFDIR,
              lstat(parent.path, &parentInfo) == 0, parentInfo.st_mode & S_IFMT == S_IFDIR,
              installedInfo.st_dev == parentInfo.st_dev,
              permitsParent(path: parent.path, mode: parentInfo.st_mode, owner: parentInfo.st_uid,
                            group: parentInfo.st_gid, currentUID: getuid()),
              statfs(parent.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              volume.f_flags & UInt32(MNT_RDONLY) == 0,
              access(parent.path, W_OK | X_OK) == 0 else { throw Failure.unsupportedLocation }
    }

    static func prepare(stagedApp: URL, installedApp: URL, expectedVersion: String) throws -> Transaction {
        let pair = try verifiedPair(stagedApp: stagedApp, installedApp: installedApp, expectedVersion: expectedVersion)
        let installed = try canonicalBundle(installedApp)
        let staged = try canonicalBundle(stagedApp)
        let original = try Identity(installed)
        guard try canonicalBundle(Bundle.main.bundleURL) == installed,
              executablePath(of: getpid()) == pair.old.executable.path else { throw Failure.unsupportedLocation }
        try verifyLocation(installed)

        let token = UUID().uuidString
        let folder = installed.deletingLastPathComponent().appendingPathComponent(prefix + token, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw Failure.cannotPrepare }
        var finished = false
        defer { if !finished { try? workspace.removeItem(at: folder) } }
        do {
            let replacement = folder.appendingPathComponent("Replacement.app", isDirectory: true)
            try workspace.copyItem(at: staged, to: replacement)
            // Read-only DMG bundles may be copied into mutable local storage. Recheck the copy.
            let copied = try verifiedPair(stagedApp: replacement, installedApp: installed, expectedVersion: expectedVersion)
            guard copied.old.hash == pair.old.hash, copied.new.hash == pair.new.hash,
                  try Identity(installed) == original else { throw Failure.untrustedPackage }
            let transaction = Transaction(folder: folder, installed: installed, folderIdentity: try Identity(folder),
                installedIdentity: original,
                replacementIdentity: try Identity(replacement), originalCodeHash: pair.old.hash,
                replacementCodeHash: pair.new.hash, executableName: pair.old.executable.lastPathComponent,
                version: expectedVersion, oldPID: getpid(), token: token)
            // A raw executable copy loses its sealed app context on macOS and
            // may be terminated before main. Run the complete signed clone.
            try workspace.copyItem(at: installed, to: transaction.helperBundle)
            guard try signedBundle(at: transaction.helperBundle).hash == transaction.originalCodeHash else {
                throw Failure.untrustedPackage
            }
            try JSONEncoder().encode(transaction).write(to: transaction.manifest, options: .withoutOverwriting)
            try checkSwap(in: folder)
            finished = true
            return transaction
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.cannotPrepare
        }
    }

    private static func checkSwap(in folder: URL) throws {
        let a = folder.appendingPathComponent("swap-a")
        let b = folder.appendingPathComponent("swap-b")
        defer {
            _ = rmdir(a.path)
            _ = rmdir(b.path)
        }
        guard mkdir(a.path, 0o700) == 0, mkdir(b.path, 0o700) == 0,
              renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure.unsupportedLocation }
    }

    static func discard(_ transaction: Transaction) {
        guard (try? Identity(transaction.folder)) == transaction.folderIdentity else { return }
        try? workspace.removeItem(at: transaction.folder)
    }

    static func start(_ transaction: Transaction) throws {
        let process = Process()
        process.executableURL = transaction.helper
        process.arguments = [helperFlag, transaction.manifest.path, transaction.token]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            discard(transaction)
            throw Failure.cannotStart
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if (try? String(contentsOf: transaction.ready, encoding: .utf8)) == transaction.token, process.isRunning { return }
            if !process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        discard(transaction)
        throw Failure.cannotStart
    }

    static func handleHelperInvocation() -> Int32? {
        let args = CommandLine.arguments
        if args.contains(receiptFlag) { return beginRestart() }
        guard args.dropFirst().first == helperFlag else { return nil }
        guard args.count == 4, let token = UUID(uuidString: args[3]), token.uuidString == args[3] else { return 1 }
        let manifest = URL(fileURLWithPath: args[2])
        guard let data = try? Data(contentsOf: manifest), let transaction = try? JSONDecoder().decode(Transaction.self, from: data),
              transaction.manifest.path == manifest.path, transaction.token == args[3], transaction.oldPID == getppid(),
              transaction.folder.lastPathComponent == prefix + args[3],
              transaction.folder.deletingLastPathComponent().path == transaction.installed.deletingLastPathComponent().path,
              executablePath(of: getpid()) == transaction.helper.path,
              privateFolder(transaction.folder) else { return 1 }
        do {
            let old = try validateTransaction(transaction)
            guard try signedBundle(at: transaction.helperBundle).hash == old.hash else { throw Failure.untrustedPackage }
            guard executablePath(of: transaction.oldPID) == old.executable.path else { throw Failure.cannotStart }
            let event = try watchExit(of: transaction.oldPID)
            defer { close(event) }
            try Data(transaction.token.utf8).write(to: transaction.ready, options: .withoutOverwriting)
            guard didExit(event, within: 25) else {
                discard(transaction) // The old app remains installed.
                return 1
            }
        } catch {
            return 1 // The caller still owns a live old app and will discard the staging folder.
        }
        return apply(transaction)
    }

    private static func validateTransaction(_ transaction: Transaction) throws -> SignedBundle {
        try verifyLocation(transaction.installed)
        guard privateFolder(transaction.folder),
              try Identity(transaction.folder) == transaction.folderIdentity,
              try Identity(transaction.installed) == transaction.installedIdentity,
              try Identity(transaction.replacement) == transaction.replacementIdentity else { throw Failure.unsupportedLocation }
        let pair = try verifiedPair(stagedApp: transaction.replacement, installedApp: transaction.installed,
                                    expectedVersion: transaction.version)
        guard pair.old.hash == transaction.originalCodeHash, pair.new.hash == transaction.replacementCodeHash else {
            throw Failure.untrustedPackage
        }
        return pair.old
    }

    private static func privateFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700
    }

    private static func executablePath(of pid: Int32) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let bytes = path.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
        return String(bytes: bytes, encoding: .utf8).flatMap(canonicalPath)
    }

    private static func watchExit(of pid: Int32) throws -> Int32 {
        let queue = kqueue()
        guard queue >= 0 else { throw Failure.cannotStart }
        var event = kevent()
        event.ident = UInt(pid)
        event.filter = Int16(EVFILT_PROC)
        event.flags = UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT)
        event.fflags = UInt32(NOTE_EXIT)
        guard kevent(queue, &event, 1, nil, 0, nil) == 0 else {
            close(queue)
            throw Failure.cannotStart
        }
        return queue
    }

    private static func didExit(_ queue: Int32, within seconds: Int) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
        while ProcessInfo.processInfo.systemUptime < deadline {
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            var timeout = timespec(tv_sec: Int(remaining), tv_nsec: Int(remaining.truncatingRemainder(dividingBy: 1) * 1e9))
            var event = kevent()
            let result = kevent(queue, nil, 0, &event, 1, &timeout)
            if result < 0, errno == EINTR { continue }
            return result == 1 && event.filter == Int16(EVFILT_PROC) && event.fflags & UInt32(NOTE_EXIT) != 0
        }
        return false
    }

    private static func swap(_ transaction: Transaction, restoring: Bool = false) -> Bool {
        let parent = open(transaction.installed.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        let stage = openat(parent, transaction.folder.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard stage >= 0 else { return false }
        defer { close(stage) }
        let appName = transaction.installed.lastPathComponent
        let stagedName = transaction.replacement.lastPathComponent
        var installed = stat()
        var staged = stat()
        var stageFolder = stat()
        let old = restoring ? transaction.replacementIdentity : transaction.installedIdentity
        let new = restoring ? transaction.installedIdentity : transaction.replacementIdentity
        guard fstat(stage, &stageFolder) == 0, stageFolder.st_dev == transaction.folderIdentity.device,
              stageFolder.st_ino == transaction.folderIdentity.inode,
              fstatat(parent, appName, &installed, AT_SYMLINK_NOFOLLOW) == 0,
              fstatat(stage, stagedName, &staged, AT_SYMLINK_NOFOLLOW) == 0,
              installed.st_mode & S_IFMT == S_IFDIR, staged.st_mode & S_IFMT == S_IFDIR,
              installed.st_dev == old.device, installed.st_ino == old.inode,
              staged.st_dev == new.device, staged.st_ino == new.inode else { return false }
        return renameatx_np(parent, appName, stage, stagedName, UInt32(RENAME_SWAP)) == 0
    }

    private static func apply(_ transaction: Transaction) -> Int32 {
        var keepBackup = false
        defer { if !keepBackup { discard(transaction) } }
        var didSwap = false
        do {
            _ = try validateTransaction(transaction)
            guard swap(transaction) else { throw Failure.cannotPrepare }
            didSwap = true
            let installed = try signedBundle(at: transaction.installed)
            guard installed.hash == transaction.replacementCodeHash else { throw Failure.untrustedPackage }
            try launchUpdatedApp(transaction, bundle: installed)
            return 0
        } catch is RestartStillRunning {
            keepBackup = true
            logger.fault("The restarted application did not exit. The old signed app remains at \(transaction.replacement.path, privacy: .private).")
            return 1
        } catch {
            if didSwap {
                guard (try? Identity(transaction.installed)) == transaction.replacementIdentity,
                      (try? Identity(transaction.replacement)) == transaction.installedIdentity,
                      swap(transaction, restoring: true) else {
                    keepBackup = true
                    logger.fault("Automatic update rollback could not replace the destination. The old signed app remains at \(transaction.replacement.path, privacy: .private).")
                    return 1
                }
            }
            guard (try? Identity(transaction.installed)) == transaction.installedIdentity else {
                keepBackup = true
                return 1
            }
            guard (try? signedBundle(at: transaction.installed).hash) == transaction.originalCodeHash else {
                keepBackup = true
                return 1
            }
            if (try? launch(transaction.installed, arguments: [rollbackFlag])) == nil {
                logger.error("The previous version remained installed but its relaunch failed.")
            }
            return 1
        }
    }

    private final class LaunchResult: @unchecked Sendable {
        private let lock = NSLock()
        private var result: NSRunningApplication??

        func complete(_ app: NSRunningApplication?) {
            lock.lock(); defer { lock.unlock() }
            result = .some(app)
        }

        func value() -> NSRunningApplication?? {
            lock.lock(); defer { lock.unlock() }
            return result
        }
    }

    private static func launch(_ url: URL, arguments: [String]) throws -> NSRunningApplication {
        let callback = openApplication(url, arguments: arguments)
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if let result = callback.value() {
                guard let app = result, let launched = app.bundleURL, canonicalPath(launched.path) == url.path else {
                    throw Failure.restartFailed
                }
                return app
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure.restartFailed
    }

    private static func openApplication(_ url: URL, arguments: [String]) -> LaunchResult {
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = arguments
        config.activates = false
        config.addsToRecentItems = false
        config.allowsRunningApplicationSubstitution = false
        config.createsNewApplicationInstance = true
        let callback = LaunchResult()
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, _ in callback.complete(app) }
        return callback
    }

    private static func launchUpdatedApp(_ transaction: Transaction, bundle: SignedBundle) throws {
        let callback = openApplication(transaction.installed, arguments: [receiptFlag, transaction.manifest.path, transaction.token])
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        var launched: NSRunningApplication?
        repeat {
            if let result = callback.value() {
                if let app = result, let url = app.bundleURL, canonicalPath(url.path) == transaction.installed.path {
                    if launched == nil { launched = app }
                } else {
                    break
                }
            } else if launched == nil,
                      let pid = launchPID(transaction),
                      executablePath(of: pid) == bundle.executable.path {
                launched = NSRunningApplication(processIdentifier: pid)
            }
            if let running = launched {
                guard !running.isTerminated else { break }
                let expected = "\(transaction.token):\(running.processIdentifier)"
                if (try? String(contentsOf: transaction.receipt, encoding: .utf8)) == expected,
                   !running.isTerminated { return }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        } while ProcessInfo.processInfo.systemUptime < deadline

        // If LaunchServices hasn't responded, the restarted process may still
        // be on its way. Remove the startup permit so a late process exits
        // before app initialization. A process already initialized advertises
        // its PID before accepting the permit.
        try? workspace.removeItem(at: transaction.ready)
        if launched == nil, let pid = launchPID(transaction), executablePath(of: pid) == bundle.executable.path {
            launched = NSRunningApplication(processIdentifier: pid)
        }
        if let launched, !stop(launched) { throw RestartStillRunning() }
        throw Failure.restartFailed
    }

    private struct RestartStillRunning: Error {}

    private static func launchPID(_ transaction: Transaction) -> Int32? {
        guard let text = try? String(contentsOf: transaction.launchingPID, encoding: .utf8),
              text.hasPrefix(transaction.token + ":"),
              let pid = Int32(text.dropFirst(transaction.token.count + 1)), pid > 0 else { return nil }
        return pid
    }

    private static func stop(_ application: NSRunningApplication) -> Bool {
        guard !application.isTerminated else { return true }
        _ = application.terminate()
        for attempt in 0..<80 {
            if application.isTerminated { return true }
            if attempt == 40 { _ = application.forceTerminate() }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        return application.isTerminated
    }

    private static func restartTransaction() -> Transaction? {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: receiptFlag), args.count == flag + 3,
              let token = UUID(uuidString: args[flag + 2]), token.uuidString == args[flag + 2] else { return nil }
        let manifest = URL(fileURLWithPath: args[flag + 1])
        guard let data = try? Data(contentsOf: manifest), let transaction = try? JSONDecoder().decode(Transaction.self, from: data),
              transaction.manifest.path == manifest.path, token.uuidString == transaction.token,
              transaction.folder.lastPathComponent == prefix + transaction.token,
              transaction.folder.deletingLastPathComponent().path == transaction.installed.deletingLastPathComponent().path,
              privateFolder(transaction.folder), (try? Identity(transaction.folder)) == transaction.folderIdentity,
              canonicalPath(Bundle.main.bundleURL.path) == transaction.installed.path,
              Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == transaction.version,
              (try? Identity(transaction.installed)) == transaction.replacementIdentity else { return nil }
        return transaction
    }

    private static func beginRestart() -> Int32? {
        guard let transaction = restartTransaction() else { return 1 }
        do {
            try Data("\(transaction.token):\(getpid())".utf8).write(to: transaction.launchingPID, options: .withoutOverwriting)
            guard try String(contentsOf: transaction.ready, encoding: .utf8) == transaction.token else { return 1 }
            return nil
        } catch {
            return 1
        }
    }

    /// Keep the app unopened until the old helper has committed the swap. The
    /// v2.20.0 helper can still roll back after a receipt is written.
    @discardableResult
    static func acknowledgeStartup(waitingUpTo timeout: TimeInterval = 15) -> Bool {
        guard CommandLine.arguments.contains(receiptFlag) else {
            return !hasPendingReplacement()
        }
        guard let transaction = restartTransaction(), launchPID(transaction) == getpid(),
              (try? String(contentsOf: transaction.ready, encoding: .utf8)) == transaction.token else { return false }
        do {
            try Data("\(transaction.token):\(getpid())".utf8).write(to: transaction.receipt, options: .withoutOverwriting)
        } catch {
            logger.error("Could not write the update startup receipt.")
            return false
        }

        // Both success and rollback remove the transaction directory. Only
        // success leaves the replacement bundle at the installation path.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            var info = stat()
            if lstat(transaction.folder.path, &info) != 0, errno == ENOENT {
                return (try? Identity(transaction.installed)) == transaction.replacementIdentity
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        } while ProcessInfo.processInfo.systemUptime < deadline
        logger.error("The update helper did not finish the installation.")
        return false
    }

    /// Opening the replacement manually while the helper is still running must
    /// not bypass its rollback window. The restored old bundle can launch.
    private static func hasPendingReplacement() -> Bool {
        guard let installed = try? canonicalBundle(Bundle.main.bundleURL),
              let identity = try? Identity(installed),
              let folders = try? workspace.contentsOfDirectory(
                at: installed.deletingLastPathComponent(), includingPropertiesForKeys: nil) else { return false }
        return folders.contains { folder in
            guard folder.lastPathComponent.hasPrefix(prefix), privateFolder(folder),
                  let data = try? Data(contentsOf: folder.appendingPathComponent("transaction.json")),
                  let transaction = try? JSONDecoder().decode(Transaction.self, from: data),
                  transaction.folder.path == folder.path,
                  transaction.folder.lastPathComponent == prefix + transaction.token,
                  transaction.folderIdentity == (try? Identity(folder)),
                  transaction.installed == installed else { return false }
            return identity == transaction.replacementIdentity
        }
    }

    static func consumeRestartError() -> String? {
        CommandLine.arguments.contains(rollbackFlag) ? Failure.restartFailed.errorDescription : nil
    }

    static var isUpdateRestartLaunch: Bool {
        CommandLine.arguments.contains(receiptFlag) || CommandLine.arguments.contains(rollbackFlag)
    }
}
