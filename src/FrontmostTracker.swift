import AppKit

// MARK: - 跟踪最近活跃的非本应用（用于 AX 读选中文本时定位 Notes）

final class FrontmostTracker {
    static let shared = FrontmostTracker()
    private(set) var lastForeignApp: NSRunningApplication?
    private var observer: NSObjectProtocol?

    static func isHost(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            && app.bundleIdentifier != Bundle.main.bundleIdentifier && app.activationPolicy != .prohibited
            && !["com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.loginwindow"].contains(app.bundleIdentifier)
    }

    var menuTarget: NSRunningApplication? {
        [NSWorkspace.shared.frontmostApplication, lastForeignApp].compactMap { $0 }.first(where: Self.isHost)
    }

    func start() {
        if let cur = NSWorkspace.shared.frontmostApplication, Self.isHost(cur) {
            lastForeignApp = cur
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            guard Self.isHost(app) else { return }
            self?.lastForeignApp = app
        }
    }
}
