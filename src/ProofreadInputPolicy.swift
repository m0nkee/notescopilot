import Foundation

enum ProofreadComposition: String {
    case composing = "组词中"
    case committed = "已提交"
    case chineseFallback = "未检测到候选窗，组词状态未核实"
    case unknown = "输入法状态未知"

    var permitsSampling: Bool { self == .committed || self == .chineseFallback }
}

// This vocabulary carries no editor content and can be consumed by a status recorder.
enum ProofreadInputPause: String, Equatable {
    case disabled, paused, privacyExcluded, outsideScope, accessibilityUnavailable
    case focusUnavailable, privateField, noEditableField, compositionActive, compositionUnverifiable
    case textUnavailable, geometryUnavailable, writingPanel, memoryPressure, chromeFieldAdapter, safariFieldAdapter
    case safariFieldHandoff, editorTimedOut, notesReadOnly
}

enum ProofreadInputEvent: Equatable {
    case paused(ProofreadInputPause)
    case committed(utf16Length: Int)
}

enum ProofreadFieldPolicy {
    static func usesChromeFieldAdapter(bundleID: String, webArea: Bool) -> Bool {
        webArea && ["com.google.Chrome", "com.google.Chrome.forTesting"].contains(bundleID)
    }

    static func usesSafariFieldAdapter(bundleID: String, webArea: Bool, configured: Bool) -> Bool {
        configured && webArea && bundleID == "com.apple.Safari"
    }

    static func matchesSafariField(pageURL: String, fieldID: String, axURL: String?, axID: String?) -> Bool {
        guard !fieldID.isEmpty, fieldID.utf16.count <= 128, axID == fieldID,
              pageURL.utf16.count <= 2048, let page = URL(string: pageURL),
              ["https", "http"].contains(page.scheme?.lowercased() ?? ""),
              let axURL, let current = URL(string: axURL) else { return false }
        return page.absoluteString == current.absoluteString
    }

    static func isPrivate(role: String?, subrole: String?, identifier: String?,
                          protected: Bool, secureEntry: Bool, toolbar: Bool) -> Bool {
        if protected || secureEntry || toolbar { return true }
        let privateKinds = ["securetext", "protected", "private", "sensitive", "password", "passcode", "searchfield",
                            "searchbox", "omnibox", "addressbar", "urlbar", "urlfield", "creditcard", "cardnumber",
                            "onetimecode", "verificationcode", "securitycode", "username", "emailaddress", "phonenumber"]
        return [role, subrole, identifier].compactMap { $0 }.contains { value in
            let normalized = value.lowercased().filter(\.isLetter)
            return privateKinds.contains(where: normalized.contains)
        }
    }

    static func canObserve(textRole: Bool, editable: Bool?, enabled: Bool?, settableValue: Bool) -> Bool {
        guard enabled != false, editable != false else { return false }
        return editable == true || (textRole && settableValue)
    }

    static func composition(isKeyboardLayout: Bool, markedLength: Int?, markedUnavailable: Bool,
                            candidateWindowIsAbsent: Bool?) -> ProofreadComposition {
        if candidateWindowIsAbsent == false || markedLength.map({ $0 > 0 }) == true { return .composing }
        guard candidateWindowIsAbsent == true else { return .unknown }
        if markedLength == 0 || (isKeyboardLayout && markedUnavailable) { return .committed }
        return .unknown
    }
}
