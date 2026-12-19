import CryptoKit
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(description: message) }
}

func log(_ label: String) { print("PASS  \(label)") }

struct Request: Decodable {
    let path: String
    let start: UInt64
    let end: UInt64
    let sent: UInt64
    let cut: Bool
}

func readRequests(_ path: URL) throws -> [Request] {
    try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(Request.self, from: Data($0.utf8))
    }
}

func writeFixture(_ source: URL, _ archive: URL) throws -> ProofreadModelIndex {
    let contents = ["manifest.json": Data("synthetic manifest".utf8),
                    "Primary.mlmodelc/weights.bin": Data(repeating: 0x17, count: 262144),
                    "Primary.mlmodelc/shared.bin": Data(repeating: 0x41, count: 32),
                    "Secondary.mlmodelc/shared.bin": Data(repeating: 0x41, count: 32)]
    var bytes = Data(repeating: 0, count: 512)
    var entries = [ProofreadModelIndex.Entry]()
    for (name, data) in contents.sorted(by: { $0.key < $1.key }) {
        let file = source.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        entries.append(.init(path: "ProofreadModel/" + name, offset: UInt64(bytes.count), size: UInt64(data.count),
                             sha256: ProofreadModelFile.hex(SHA256.hash(data: data))))
        bytes.append(data)
        bytes.append(Data(repeating: 0, count: 512))
    }
    try bytes.write(to: archive)
    return ProofreadModelIndex(format: 1, revision: "synthetic-model-v1", releaseTag: "synthetic-release-v1",
                               archive: archive.lastPathComponent, size: UInt64(bytes.count),
                               sha256: ProofreadModelFile.hex(SHA256.hash(data: bytes)),
                               modelManifestSHA256: entries.first { $0.modelPath == "manifest.json" }!.sha256,
                               entries: entries)
}

func checkCachedModelInChildProcess(root: URL, index: String, endpoint: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["--check-cache", root.path, index, endpoint.absoluteString]
    try process.run()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "Another process did not reuse the verified model")
}

func checkVerificationThroughPathAlias(index: ProofreadModelIndex, archive: URL) async throws {
    let files = FileManager.default
    let name = "notescopilot-model-path-tests.\(UUID().uuidString)"
    let scratch = URL(fileURLWithPath: "/private/tmp/\(name)", isDirectory: true)
    try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: scratch) }
    let relativeRoot = "Application Support/NotesCopilot/Models"
    let store = ProofreadModelStore(root: scratch.appendingPathComponent(relativeRoot), index: index)
    let aliasStore = ProofreadModelStore(
        root: URL(fileURLWithPath: "/tmp/\(name)/\(relativeRoot)", isDirectory: true), index: index)
    let installed = try await store.resolve(sources: [], archives: [archive], endpoint: nil)
    try require(installed == store.installed && (try store.verify(store.installed)),
                "Canonical model did not verify")
    try require(try aliasStore.verify(aliasStore.installed), "The same model did not verify through /tmp")
    let reused = try await aliasStore.resolve(sources: [], archives: [], endpoint: nil)
    try require(reused == aliasStore.installed, "Verified model was not reused through the alias")
    log("canonical and /tmp paths verify and reuse the same model")

    let unexpected = store.installed.appendingPathComponent(".unexpected")
    try Data().write(to: unexpected)
    try require(try !aliasStore.verify(aliasStore.installed), "Unknown file was accepted through the alias")
    try files.removeItem(at: unexpected)
    try files.createDirectory(at: unexpected, withIntermediateDirectories: false)
    try require(try !aliasStore.verify(aliasStore.installed), "Unknown directory was accepted through the alias")
    try files.removeItem(at: unexpected)

    let linkedFile = store.installed.appendingPathComponent("Primary.mlmodelc/shared.bin")
    let matchingFile = store.installed.appendingPathComponent("Secondary.mlmodelc/shared.bin")
    let bytes = try Data(contentsOf: linkedFile)
    try files.removeItem(at: linkedFile)
    try files.createSymbolicLink(at: linkedFile, withDestinationURL: matchingFile)
    try require(try !aliasStore.verify(aliasStore.installed), "File symlink to verified in-tree bytes was accepted")
    try files.removeItem(at: linkedFile)
    try bytes.write(to: linkedFile)

    let linkedDirectory = store.installed.appendingPathComponent("Primary.mlmodelc", isDirectory: true)
    let sibling = store.root.appendingPathComponent(index.directoryName + "-sibling", isDirectory: true)
    try files.moveItem(at: linkedDirectory, to: sibling)
    try files.createSymbolicLink(at: linkedDirectory, withDestinationURL: sibling)
    try require(try !aliasStore.verify(aliasStore.installed), "Directory symlink to a same-prefix sibling was accepted")
    try files.removeItem(at: linkedDirectory)
    try files.moveItem(at: sibling, to: linkedDirectory)

    try files.moveItem(at: store.installed, to: sibling)
    try files.createSymbolicLink(at: store.installed, withDestinationURL: sibling)
    do {
        _ = try aliasStore.verify(aliasStore.installed)
        throw CheckFailure(description: "Model root symlink was accepted")
    } catch ProofreadModelFailure.unsafeStorage { }
    log("alias does not admit unknown members, in-tree links, or links outside the model")
}

func runTests() async throws {
    let args = CommandLine.arguments
    let files = FileManager.default
    let temp = URL(fileURLWithPath: args[1], isDirectory: true)
    let archive = URL(fileURLWithPath: args[2])
    let officialIndex = try ProofreadModelIndex.load(URL(fileURLWithPath: args[3]))
    let genuine = args.count >= 5
    let legacy = genuine ? URL(fileURLWithPath: args[4], isDirectory: true)
        : temp.appendingPathComponent("legacy.app/Contents/Resources/ProofreadModel", isDirectory: true)
    let index = genuine ? officialIndex : try writeFixture(legacy, archive)
    if !genuine { try await checkVerificationThroughPathAlias(index: index, archive: archive) }
    let requests = temp.appendingPathComponent("requests.jsonl")
    try Data().write(to: requests)
    let portFile = temp.appendingPathComponent("port")
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    server.arguments = ["python3", args[0].replacingOccurrences(of: "/model-delivery-tests", with: "/range_server.py"),
                        archive.path, requests.path, portFile.path]
    try server.run()
    defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
    for _ in 0..<100 where !files.fileExists(atPath: portFile.path) { try await Task.sleep(nanoseconds: 20_000_000) }
    let port = try String(contentsOf: portFile, encoding: .utf8)
    @Sendable func endpoint(_ path: String = "archive") -> URL { URL(string: "http://127.0.0.1:\(port)/\(path)")! }
    func store(_ name: String) -> ProofreadModelStore {
        ProofreadModelStore(root: temp.appendingPathComponent("\(name)/Models", isDirectory: true), index: index)
    }

    try require(!ProofreadModelFile.safePath("weights/../escape") && !ProofreadModelFile.safePath("/absolute"), "Path traversal accepted")
    let tampered = temp.appendingPathComponent("modified-index.json")
    try Data("{}".utf8).write(to: tampered)
    do { _ = try ProofreadModelIndex.load(tampered); throw CheckFailure(description: "Mutated index accepted") }
    catch ProofreadModelFailure.invalid { }
    log("pinned index and unsafe paths")

    let offline = store("offline")
    let absent = try await offline.resolve(sources: [], archives: [], endpoint: nil)
    try require(absent == nil, "Missing offline install marked available")
    let unreachable = URL(string: "http://127.0.0.1:1/archive")!
    do {
        _ = try await offline.resolve(sources: [], archives: [], endpoint: unreachable)
        throw CheckFailure(description: "Unreachable download unexpectedly succeeded")
    } catch is CheckFailure { throw CheckFailure(description: "Unreachable download unexpectedly succeeded") }
    catch { try require(ProofreadModelFailure.classify(error) == .unavailable, "Wrong offline failure: \(error)") }
    let local = try await offline.resolve(sources: [], archives: [archive], endpoint: unreachable)
    try require(try offline.verify(local!), "Offline archive was not imported")
    let offlineAgain = try await offline.resolve(sources: [], archives: [], endpoint: unreachable)
    try require(offlineAgain == local, "Offline reuse changed location")
    log("offline missing, offline archive import and repeated offline reuse")

    let migration = store("migration")
    let copiedLegacy = temp.appendingPathComponent("legacy-transaction/Replacement.app/Contents/Resources/ProofreadModel")
    try files.createDirectory(at: copiedLegacy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: legacy, to: copiedLegacy)
    let started = ProcessInfo.processInfo.systemUptime
    try migration.preserve(legacySource: copiedLegacy)
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    try files.removeItem(at: temp.appendingPathComponent("legacy-transaction"))
    let migrated = try await migration.resolve(sources: [], archives: [], endpoint: endpoint())
    try require(try migration.verify(migrated!), "Legacy staging cleanup destroyed the only copy")
    try require(readRequests(requests).isEmpty, "Verified offline migration made a network request")
    log(String(format: "legacy transaction preservation and deletion; committed in %.3fs, zero model bytes", elapsed))

    let applications = temp.appendingPathComponent("Applications", isDirectory: true)
    let activeApp = applications.appendingPathComponent("NotesCopilot.app", isDirectory: true)
    let retainedApp = applications.appendingPathComponent("NotesCopilot-previous.app", isDirectory: true)
    let embedded = ProofreadModelSources.inside(activeApp)
    try files.createDirectory(at: embedded.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: legacy, to: embedded)
    try files.moveItem(at: activeApp, to: retainedApp)
    try files.createDirectory(at: embedded.deletingLastPathComponent(), withIntermediateDirectories: true)
    func replacementSources() -> [URL] {
        ProofreadModelSources.local(index: index, includeDownloads: false, bundle: activeApp).directories
            .filter { $0.path.hasPrefix(applications.path + "/") }
    }

    let manual = store("manual-replacement")
    try require(replacementSources().contains(ProofreadModelSources.inside(retainedApp)), "Retained sibling app was not discovered")
    let manualImport = try await manual.resolve(sources: replacementSources(), archives: [], endpoint: endpoint())
    try require(manualImport == manual.installed && (try manual.verify(manual.installed))
                && (try readRequests(requests)).isEmpty, "Retained sibling app was re-downloaded")
    log("manual replacement with a retained old app reused its model with zero model bytes")

    if args.count >= 6 {
        let diskImage = store("disk-image")
        let imageImport = try await diskImage.resolve(sources: [], archives: [], diskImages: [URL(fileURLWithPath: args[5])], endpoint: nil)
        try require(imageImport != nil, "Verified legacy installer was not reused offline")
        log("published legacy DMG imported using the read-only private mount")
    }

    try files.removeItem(at: retainedApp)
    let fresh = store("manual-replacement-without-backup")
    let remainingSources = replacementSources()
    try require(!remainingSources.contains { files.fileExists(atPath: $0.path) }, "A legacy model survived the replacement")
    let afterReplacement = try await fresh.resolve(sources: remainingSources, archives: [], endpoint: nil)
    try require(afterReplacement == nil && (try readRequests(requests)).isEmpty, "Missing local model was marked usable")
    log("manual replacement without any surviving model reports a missing local model")
    do {
        _ = try await fresh.resolve(sources: remainingSources, archives: [], endpoint: endpoint("interrupt"))
        throw CheckFailure(description: "Interrupted transfer was exposed as installed")
    } catch is CheckFailure { throw CheckFailure(description: "Interrupted transfer was exposed as installed") }
    catch { }
    try require(!files.fileExists(atPath: fresh.installed.path), "Partial install was published")
    let interrupted = try readRequests(requests).first(where: \.cut)
    guard let interrupted, let interruptedEntry = index.modelEntries.first(where: { $0.offset == interrupted.start }) else {
        throw CheckFailure(description: "The server did not interrupt the first range for a model file")
    }
    let partialFile = fresh.root.appendingPathComponent(index.directoryName + ".transfers/\(interruptedEntry.sha256)")
    let savedBytes = try ProofreadModelFile.size(ProofreadModelFile.openExternal(partialFile))
    try require(savedBytes > 0 && savedBytes <= interrupted.sent, "The interrupted transfer retained \(savedBytes) of \(interrupted.sent) sent bytes")
    async let first = fresh.resolve(sources: remainingSources, archives: [], endpoint: endpoint())
    async let second = fresh.resolve(sources: remainingSources, archives: [], endpoint: endpoint())
    let verified = try await (first, second)
    try require(verified.0 == fresh.installed && verified.1 == fresh.installed && (try fresh.verify(fresh.installed)),
                "Concurrent retry did not publish the same verified pack")
    let initial = try readRequests(requests)
    let byDigest = Dictionary(grouping: index.modelEntries, by: \.sha256)
    let modelBytes = byDigest.values.reduce(UInt64(0)) { $0 + $1[0].size }
    let actualBytes = initial.reduce(UInt64(0)) { $0 + $1.sent }
    try require(initial.contains { $0.start == interrupted.start + savedBytes && $0.end == interrupted.end }, "Retry did not resume at the saved prefix")
    let unreceivedBytes = interrupted.sent - savedBytes
    try require(actualBytes == modelBytes + unreceivedBytes,
                "Redundant bytes: expected \(modelBytes + unreceivedBytes) got \(actualBytes)")
    log("automatic download after replacement resumed with concurrent deduplication; \(initial.count) range requests, \(actualBytes) sent bytes, \(unreceivedBytes) lost before persistence")

    for _ in 0..<2 {
        if genuine {
            try checkCachedModelInChildProcess(root: fresh.root, index: args[3], endpoint: endpoint())
        } else {
            let reopened = ProofreadModelStore(root: fresh.root, index: index)
            let reused = try await reopened.resolve(sources: remainingSources, archives: [], endpoint: endpoint())
            try require(reused == fresh.installed, "Verified install did not survive another resolver")
        }
    }
    try require(readRequests(requests).count == initial.count, "Restart made redundant requests")
    log("repeat startup / same-model app upgrade requests no model payload")

    let damaged = index.modelEntries.filter { $0.size > 65536 && byDigest[$0.sha256]?.count == 1 }
        .min { $0.size < $1.size }!
    let damagedURL = fresh.installed.appendingPathComponent(damaged.modelPath)
    try Data("wrong".utf8).write(to: damagedURL)
    for route in ["wrong-range", "wrong-bytes", "ignored-range"] {
        do {
            _ = try await fresh.resolve(sources: [], archives: [], endpoint: endpoint(route))
            throw CheckFailure(description: "Accepted invalid HTTP response: \(route)")
        } catch is CheckFailure { throw CheckFailure(description: "Accepted invalid HTTP response: \(route)") }
        catch {
            let expected: ProofreadModelFailure = route == "wrong-bytes" ? .invalid : .server
            try require(ProofreadModelFailure.classify(error) == expected, "Wrong failure for \(route): \(error)")
        }
        try require(try Data(contentsOf: damagedURL) == Data("wrong".utf8), "Failed repair changed active directory")
    }
    let beforeRepair = try readRequests(requests).count
    let repaired = try await fresh.resolve(sources: [], archives: [], endpoint: endpoint())
    let repair = Array(try readRequests(requests).dropFirst(beforeRepair))
    try require(repaired == fresh.installed && (try fresh.verify(fresh.installed)) && repair.count == 1 && repair[0].sent == damaged.size,
                "Repair downloaded more than the damaged file or failed verification")
    log("invalid range and bytes rejected; repair transferred only \(damaged.size) missing bytes")

    let duplicate = index.modelEntries.first { (byDigest[$0.sha256]?.count ?? 0) > 1 }!
    try Data("wrong".utf8).write(to: fresh.installed.appendingPathComponent(duplicate.modelPath))
    let repairedOffline = try await fresh.resolve(sources: [], archives: [], endpoint: nil)
    try require(repairedOffline == fresh.installed && (try fresh.verify(fresh.installed))
                && (try readRequests(requests)).count == beforeRepair + 1, "Another verified copy could not repair the pack offline")
    log("a surviving local copy of the same file digest repaired the pack with zero network bytes")

    let changedIndex = ProofreadModelIndex(format: index.format, revision: "future-revision", releaseTag: index.releaseTag,
                                           archive: index.archive, size: index.size, sha256: index.sha256,
                                           modelManifestSHA256: index.modelManifestSHA256, entries: index.entries)
    let future = ProofreadModelStore(root: fresh.root, index: changedIndex)
    do { _ = try await future.resolve(sources: [], archives: [], endpoint: endpoint("wrong-range")) }
    catch ProofreadModelFailure.server { }
    try require(!files.fileExists(atPath: future.installed.path) && (try fresh.verify(fresh.installed)),
                "Failed new revision changed the previous model")
    let rolledBack = try await fresh.resolve(sources: [], archives: [], endpoint: nil)
    try require(rolledBack == fresh.installed, "Old release unavailable during app rollback")
    log("failed new revision retained previous compatible model for rollback")

    let unsafe = store("unsafe")
    _ = try await unsafe.resolve(sources: [], archives: [], endpoint: nil)
    try files.createSymbolicLink(at: unsafe.installed, withDestinationURL: migration.installed)
    do {
        _ = try await unsafe.resolve(sources: [], archives: [], endpoint: endpoint())
        throw CheckFailure(description: "Unsafe symlink accepted")
    } catch ProofreadModelFailure.unsafeStorage { }
    do {
        try ProofreadModelFile.assertSpace(UInt64.max, at: temp)
        throw CheckFailure(description: "No space check accepted an impossible request")
    } catch ProofreadModelFailure.noSpace { }
    log("unsafe replacement refused; insufficient disk space detected")
}

Task {
    do {
        let args = CommandLine.arguments
        if args.count == 5, args[1] == "--check-cache" {
            let index = try ProofreadModelIndex.load(URL(fileURLWithPath: args[3]))
            let store = ProofreadModelStore(root: URL(fileURLWithPath: args[2], isDirectory: true), index: index)
            let cached = try await store.resolve(sources: [], archives: [], endpoint: URL(string: args[4]))
            try require(cached == store.installed, "Expected verified pack was missing in a new process")
        } else {
            try await runTests()
        }
        exit(0)
    }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
dispatchMain()
