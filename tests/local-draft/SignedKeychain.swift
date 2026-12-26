import Foundation
import Security

@main
struct SignedKeychainFixture {
    static func main() async {
        do { try await run() } catch {
            fputs("Keychain fixture: \(error)\n", stderr)
            exit(1)
        }
    }

    private struct FixtureFailure: Error { let message: String }

    private static func run() async throws {
        // Fixture process only. Prevent any unexpected OS authorization dialog.
        SecKeychainSetUserInteractionAllowed(false)
        let argument = CommandLine.arguments
        let work = URL(fileURLWithPath: argument[1])
        let action = argument[2]
        let keychainPath = work.appendingPathComponent("isolated.keychain").path
        let password = "synthetic isolated keychain password"
        var keychain: SecKeychain?
        let account = work.lastPathComponent
        if action == "protection-probe" {
            let locator: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.notescopilot.memory-capability-fixture",
                kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
                kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
            var addition = locator
            addition[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            addition[kSecAttrSynchronizable as String] = false
            addition[kSecValueData as String] = Data(repeating: 0x2a, count: 32)
            let status = SecItemAdd(addition as CFDictionary, nil)
            print("data protection keychain capability status: \(status)")
            if status == errSecSuccess { try require(SecItemDelete(locator as CFDictionary)) }
            return
        }
        if action == "create" {
            try require(SecKeychainCreate(keychainPath, UInt32(password.utf8.count), password, false, nil, &keychain))
        } else {
            try require(SecKeychainOpen(keychainPath, &keychain))
        }
        guard let keychain else { throw CocoaError(.fileNoSuchFile) }
        if action == "cleanup" {
            try require(SecKeychainDelete(keychain))
            return
        }
        try require(SecKeychainUnlock(keychain, UInt32(password.utf8.count), password, true))
        let directory = action == "disk-full" ? work.appendingPathComponent("mounted/Memory")
            : work.appendingPathComponent("Memory")
        let store = LocalMemoryStore(directory: directory, key: { create in
            try LocalMemoryKeychain.key(create: create, keychain: keychain, account: account)
        })
        let synthetic = "青岚 fixture · 100 units only"
        switch action {
        case "create":
            let empty = try await store.snapshot()
            precondition(empty.items.isEmpty)
            _ = try await store.commit(.add(synthetic), expected: empty.revision)
        case "denied":
            do { _ = try await store.snapshot(); preconditionFailure("Different app identity read the key") }
            catch LocalMemoryError.keyUnavailable { print("unrelated signed app: denied") }
        case "read":
            let snapshot = try await store.snapshot()
            precondition(snapshot.items.first?.text == synthetic)
            #if REPLACEMENT
            print("replacement executable: recovered ciphertext")
            #else
            print("first executable: recovered ciphertext")
            #endif
        case "lock":
            let snapshot = try await store.snapshot()
            let path = directory.appendingPathComponent("v1.sealed")
            let original = try Data(contentsOf: path)
            try require(SecKeychainLock(keychain))
            do { _ = try await store.snapshot(); preconditionFailure("Read from locked keychain") }
            catch LocalMemoryError.keyUnavailable {}
            do { _ = try await store.commit(.clear, expected: snapshot.revision); preconditionFailure("Wrote with locked keychain") }
            catch LocalMemoryError.keyUnavailable {}
            let same = try Data(contentsOf: path) == original
            precondition(same)
            try require(SecKeychainUnlock(keychain, UInt32(password.utf8.count), password, true))
            let reopened = try await store.snapshot()
            precondition(reopened == snapshot)
            print("locked: rejected read/write; unlock recovered original ciphertext")
        case "disk-full":
            let snapshot = try await store.snapshot()
            let sealed = directory.appendingPathComponent("v1.sealed")
            let before = try Data(contentsOf: sealed)
            do {
                _ = try await store.commit(.add("disk space fixture"), expected: snapshot.revision)
                throw FixtureFailure(message: "A full disk unexpectedly accepted a write")
            } catch LocalMemoryError.diskFull {}
            let after = try Data(contentsOf: sealed)
            precondition(before == after)
            print("full image: rejected commit and preserved original ciphertext")
        default: preconditionFailure("Unknown fixture mode")
        }
    }

    private static func require(_ status: OSStatus) throws {
        if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
