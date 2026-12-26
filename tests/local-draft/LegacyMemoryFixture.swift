import CryptoKit
import Foundation

// Matches the NCMEM v1 authenticated format written by both release tags.
enum LegacyMemoryFixture {
    static func write(_ snapshot: LocalMemorySnapshot, to directory: URL, key: SymmetricKey) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let header = Data("NCMEM".utf8) + Data([1])
        let sealed = try AES.GCM.seal(JSONEncoder().encode(snapshot), using: key, authenticating: header)
        let file = directory.appendingPathComponent("v1.sealed")
        guard FileManager.default.createFile(atPath: file.path, contents: header + sealed.combined!,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
