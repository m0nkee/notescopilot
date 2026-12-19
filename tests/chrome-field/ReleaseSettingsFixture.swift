import AppKit
import SwiftUI

// The fixture drives the same settings view and registration code. Chrome always launches the product binary.
enum ChromeFieldNativeHost {
    static func runIfRequested(_ args: [String], authorization: ChromeFieldRegistration.Authorization?,
                               stillRegistered: @Sendable () -> Bool) -> Int32? { fatalError("Fixture is not a native host") }
}

@main
@MainActor
struct ChromeReleaseSettingsFixture {
    static func main() {
        do { try run() }
        catch { fputs("\(error)\n", stderr); exit(2) }
    }

    private static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let bundle = Bundle(url: URL(fileURLWithPath: args[1])) else { exit(64) }
        let registration = ChromeFieldRegistration(bundle: bundle)
        switch args[2] {
        case "enable": try registration.enable()
        case "disconnect": try registration.disconnect()
        case "render":
            let application = NSApplication.shared
            application.setActivationPolicy(.prohibited)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 190),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: true)
            window.title = "Chrome field settings fixture"
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: ChromeFieldSettingsView(registration: registration).padding())
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            precondition(size.width > 0 && size.height > 0 && !window.isVisible)
            window.close()
            print("Hidden settings window closed; SwiftUI layout: \(size)")
        default: exit(64)
        }
        print(registration.status().state.rawValue)
    }
}
