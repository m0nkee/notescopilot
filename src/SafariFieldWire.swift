import CoreGraphics
import Darwin
import Foundation
import Security

/// Authenticate both ends of the App Group socket, including on macOS versions
/// before group directories received additional system protection.
final class SafariFieldPeer: @unchecked Sendable {
    private let requirement: SecRequirement

    init?(expectedIdentifier: String) {
        var own: SecCode?
        var ownStatic: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopySigningInformation(ownStatic, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let information = information as? [String: Any],
              let team = information[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              expectedIdentifier.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else { return nil }
        let expression = "anchor apple generic and identifier \"\(expectedIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &compiled) == errSecSuccess,
              let compiled else { return nil }
        requirement = compiled
    }

    func accepts(_ fd: Int32) -> Bool {
        var audit = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &audit, &length) == 0,
              length == MemoryLayout<audit_token_t>.size else { return false }
        // The sandboxed extension cannot resolve the containing app through a filesystem-backed guest lookup.
        let attributes: [String: Any] = [
            kSecGuestAttributeAudit as String: withUnsafeBytes(of: &audit) { Data($0) },
            kSecGuestAttributeDynamicCode as String: true,
        ]
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }
}

/// One bounded request and response, over a local App Group socket.
enum SafariFieldWire {
    static let groupKey = "NCSafariFieldAppGroup"
    static let limit = 16 * 1024

    enum Kind: String, Codable { case hold, yield, revoke, check, poll, desktop }

    struct WindowFrame: Codable, Equatable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        var rect: CGRect? {
            guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
                  width > 0, height > 0, abs(x) < 100_000, abs(y) < 100_000,
                  width < 100_000, height < 100_000 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }

    struct Field: Codable {
        let pageURL: String
        let id: String
        var windowFrame: WindowFrame? = nil
    }

    struct Request: Codable {
        let kind: Kind
        let id: UUID
        let document: UUID
        var lease: UUID? = nil
        var live: Bool? = nil
        var text: String? = nil
        var profile: UUID? = nil
        var command: ChromeFieldDesktopMessage? = nil
        var field: Field? = nil
    }

    struct Edit: Codable {
        let start: Int
        let end: Int
        let original: String
        let replacement: String
    }

    struct Reply: Codable {
        var granted: Bool = false
        var pending: Bool = false
        var edit: Edit? = nil
        var command: ChromeFieldDesktopMessage? = nil
    }

    static func appGroupSocket() -> URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: groupKey) as? String,
              !group.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("ncs-field.socket")
    }

    private static func withAddress<T>(_ url: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        let path = Array(url.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(2 + path.count)
        let size = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
        }
    }

    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    static func connect(to url: URL) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        configure(fd)
        guard withAddress(url, { Darwin.connect(fd, $0, $1) }) == 0 else { close(fd); return nil }
        return fd
    }

    static func bind(_ fd: Int32, to url: URL) -> Bool {
        withAddress(url, { Darwin.bind(fd, $0, $1) }) == 0
    }

    static func exchange(_ request: Request, at url: URL, peer: SafariFieldPeer? = nil) -> Reply {
        guard let fd = connect(to: url) else { return Reply() }
        defer { close(fd) }
        if let peer, !peer.accepts(fd) { return Reply() }
        guard send(request, to: fd), let reply = receive(Reply.self, from: fd) else { return Reply() }
        return reply
    }

    private static func read(_ count: Int, from fd: Int32) -> Data? {
        var data = Data(count: count)
        let success = data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                let amount = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                if amount <= 0 { return false }
                offset += amount
            }
            return true
        }
        return success ? data : nil
    }

    static func receive<T: Decodable>(_ type: T.Type, from fd: Int32) -> T? {
        guard let header = read(4, from: fd) else { return nil }
        let count = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard (1...limit).contains(count), let data = read(count, from: fd) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    @discardableResult
    static func send(_ message: some Encodable, to fd: Int32) -> Bool {
        guard let body = try? JSONEncoder().encode(message), body.count <= limit else { return false }
        var size = UInt32(body.count).littleEndian
        var packet = Data(bytes: &size, count: 4)
        packet.append(body)
        return packet.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let amount = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if amount <= 0 { return false }
                offset += amount
            }
            return true
        }
    }
}
