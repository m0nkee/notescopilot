#if NC_CHROME_FIELD_DEVELOPMENT
import AppKit
import Darwin

/// Chrome owns the lifetime of its native messaging process. Enter the
/// copy-only drafting workspace in a separate process group before any editing
/// can occur. Only the explicitly selected source crosses the anonymous socket.
@MainActor
enum BrowserLocalDraftWindow {
    private static let flag = "--nc-browser-local-draft"
    private static let limit = 4096

    static func open(_ source: String) -> Bool {
        guard let executable = Bundle.main.executableURL?.path else { return false }
        let data = Data(source.utf8)
        guard !data.isEmpty, data.count <= limit else { return false }
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return false }
        defer { close(pair[0]); close(pair[1]) }
        var noSignal: Int32 = 1
        guard setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
        guard posix_spawnattr_setflags(&attributes, Int16(flags)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, pair[0]) == 0,
              posix_spawn_file_actions_addclose(&actions, pair[1]) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return false }
        var arguments = [strdup(executable), strdup(flag), nil]
        defer { arguments.forEach { free($0) } }
        var environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { environment.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, &arguments, &environment) == 0 else {
            return false
        }
        // Reap the opted-in child if it closes before the native host exits.
        DispatchQueue.global(qos: .utility).async { [pid] in
            while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
        }
        return data.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return false }
            var sent = 0
            while sent < buffer.count {
                let count = send(pair[0], start.advanced(by: sent), buffer.count - sent, 0)
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    static func runIfRequested() -> Int32? {
        guard CommandLine.arguments.dropFirst().first == flag else { return nil }
        guard CommandLine.arguments.count == 2, getpgrp() == getpid() else { return 2 }
        let input = FileHandle.standardInput
        var bytes = Data()
        while bytes.count <= limit {
            guard let chunk = try? input.read(upToCount: limit + 1 - bytes.count), !chunk.isEmpty else { break }
            bytes.append(chunk)
        }
        input.closeFile()
        guard (1...limit).contains(bytes.count), let text = String(data: bytes, encoding: .utf8),
              !text.contains("\0"), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 2 }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panel = SelectionAIPanel()
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let recover = NSMenuItem(title: L10n.text("Show Retained Drafts"), action: #selector(RecoveryMenu.show), keyEquivalent: "")
        let recoveryMenu = RecoveryMenu()
        recover.target = recoveryMenu
        appMenu.addItem(recover)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        app.mainMenu = mainMenu
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: L10n.text("Retained Draft"))
        let statusMenu = NSMenu()
        let show = NSMenuItem(title: L10n.text("Show Retained Drafts"), action: #selector(RecoveryMenu.show), keyEquivalent: "")
        show.target = recoveryMenu
        statusMenu.addItem(show)
        status.menu = statusMenu
        DispatchQueue.main.async {
            panel.openIndependentLocalDraft(text) { app.terminate(nil) }
        }
        app.run()
        withExtendedLifetime((panel, status, recoveryMenu)) {}
        return 0
    }

    @MainActor private final class RecoveryMenu: NSObject {
        @objc func show() { LocalDraftRecovery.shared.show() }
    }
}
#endif
