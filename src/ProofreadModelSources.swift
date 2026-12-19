import Darwin
import Foundation

struct ProofreadModelSources: Sendable {
    var directories: [URL] = []
    var archives: [URL] = []
    var diskImages: [URL] = []

    static func inside(_ app: URL) -> URL {
        app.appendingPathComponent("Contents/Resources/ProofreadModel", isDirectory: true)
    }

    static func local(index: ProofreadModelIndex, includeDownloads: Bool, bundle: URL = Bundle.main.bundleURL) -> Self {
        let files = FileManager.default
        let userApps = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let volumes = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        let mounted = (try? files.contentsOfDirectory(at: volumes, includingPropertiesForKeys: nil)) ?? []
        let appLocations = [bundle.deletingLastPathComponent(), URL(fileURLWithPath: "/Applications"), userApps]
            + mounted.filter { $0.lastPathComponent.hasPrefix("NotesCopilot") }
        var apps = [bundle]
        for folder in Set(appLocations) {
            let children = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            apps += children.filter { $0.pathExtension == "app" && $0.lastPathComponent.hasPrefix("NotesCopilot") }
        }
        var sources = Self(directories: Array(Set(apps.map(inside))).sorted { $0.path < $1.path })
        if includeDownloads, let downloads = files.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            sources.archives = [downloads.appendingPathComponent(index.archive)]
            sources.diskImages = ["2.16.3", "2.16.2"].map { downloads.appendingPathComponent("NotesCopilot-\($0)-arm64.dmg") }
        }
        return sources
    }

    static func selected(_ url: URL) -> Self {
        switch url.pathExtension.lowercased() {
        case "app": return Self(directories: [inside(url)])
        case "tar": return Self(archives: [url])
        case "dmg": return Self(diskImages: [url])
        default: return Self(directories: [url])
        }
    }

    private static let legacyImages: [UInt64: String] = [
        392020792: "e24387548b6614dc5d85f9801a4fb1eac8d6daddbbdf30e153c5552d3896802a",
        391872991: "924c022c89ef160789aa51d3ff56af192ff3bc5be735243e0eafd6b3e3997776"
    ]

    static func withLegacyImage<T>(_ url: URL, in root: URL, fallback: T, use: (URL) throws -> T) throws -> T {
        guard let file = try? ProofreadModelFile.openExternal(url),
              let hash = legacyImages[try ProofreadModelFile.size(file)], try ProofreadModelFile.digest(file) == hash else {
            return fallback
        }
        let mount = root.appendingPathComponent(".legacy-image-\(UUID().uuidString)", isDirectory: true)
        _ = try ProofreadModelFile.directory(mount, create: true, privateDirectory: true)
        defer { _ = rmdir(mount.path) }
        guard diskUtility(["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, url.path]) != nil else {
            guard let existing = mountedImage(url) else { return fallback }
            return try use(inside(existing.appendingPathComponent("NotesCopilot.app", isDirectory: true)))
        }
        defer { _ = diskUtility(["detach", mount.path]) }
        return try use(inside(mount.appendingPathComponent("NotesCopilot.app", isDirectory: true)))
    }

    private static func mountedImage(_ url: URL) -> URL? {
        guard let data = diskUtility(["info", "-plist"]),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let images = info["images"] as? [[String: Any]] else { return nil }
        let resolved = url.resolvingSymlinksInPath().path
        for image in images {
            guard let path = image["image-path"] as? String, URL(fileURLWithPath: path).resolvingSymlinksInPath().path == resolved,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            if let mount = entities.compactMap({ $0["mount-point"] as? String }).first {
                return URL(fileURLWithPath: mount, isDirectory: true)
            }
        }
        return nil
    }

    private static func diskUtility(_ arguments: [String]) -> Data? {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        tool.arguments = arguments
        tool.standardInput = FileHandle.nullDevice
        let output = Pipe()
        tool.standardOutput = output
        tool.standardError = FileHandle.nullDevice
        do { try tool.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        return tool.terminationStatus == 0 ? data : nil
    }
}
