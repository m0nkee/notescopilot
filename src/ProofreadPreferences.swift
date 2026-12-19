import Foundation

enum ProofreadPreferences {
    enum Scope: String { case global, selected }

    static let enabled = "nc.proofread.enabled", hosts = "nc.proofread.hosts", review = "nc.proofread.review"
    static let scopeKey = "nc.proofread.scope"
    static let allEditors = "nc.proofread.allEditors", edgeStatus = "nc.proofread.edgeStatus"

    static func apps(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: hosts) ?? ["com.apple.Notes", "com.apple.TextEdit"]
    }

    static func scope(_ defaults: UserDefaults = .standard) -> Scope {
        if let explicit = defaults.string(forKey: scopeKey).flatMap(Scope.init(rawValue:)) { return explicit }
        if let oldScope = defaults.object(forKey: allEditors) as? Bool { return oldScope ? .global : .selected }
        // v2.16.3 used a default in code and persisted the array only after a user edit.
        return defaults.object(forKey: hosts) == nil ? .global : .selected
    }

    static func showsStatus(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: edgeStatus) == nil || defaults.bool(forKey: edgeStatus)
    }

    static func denial(_ id: String, in defaults: UserDefaults) -> ProofreadInputPause? {
        if !defaults.bool(forKey: enabled) { return .disabled }
        if SelectionScope.isPaused(in: defaults) { return .paused }
        if !SelectionScope.passesAppList(id, in: defaults) { return .privacyExcluded }
        if scope(defaults) == .selected && !apps(defaults).contains(id) { return .outsideScope }
        return nil
    }

    static func allows(_ id: String, in defaults: UserDefaults) -> Bool { denial(id, in: defaults) == nil }

    static func isEffective(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: enabled), !SelectionScope.isPaused(in: defaults) else { return false }
        return scope(defaults) == .global || apps(defaults).contains { allows($0, in: defaults) }
    }
}
