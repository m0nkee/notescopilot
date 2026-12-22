import Foundation

enum BrowserFieldHost {
    static func isSupportedChrome(_ bundleID: String) -> Bool {
        ["com.google.Chrome", "com.google.Chrome.forTesting"].contains(bundleID)
    }
}

enum ChromeFieldWorkflow: String, Codable {
    case writing

    func accepts(_ text: String, selected: Bool) -> Bool {
        guard text.utf16.count <= 640, !text.utf16.contains(0) else { return false }
        return selected ? !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : text.isEmpty
    }
}

struct ChromeFieldDesktopMessage: Codable {
    let type: String
    let id: String
    var lease: UUID? = nil
    var text: String? = nil
    var selected: Bool? = nil
    var workflow: ChromeFieldWorkflow? = nil
    var mode: String? = nil
    var status: String? = nil
}
