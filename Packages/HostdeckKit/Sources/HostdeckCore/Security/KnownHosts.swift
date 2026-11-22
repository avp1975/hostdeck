import CryptoKit
import Foundation
import Synchronization

public struct HostKey: Hashable, Sendable {
    public var algorithm: String
    /// Base64 of the SSH public key blob, as in a known_hosts line.
    public var base64: String

    public init(algorithm: String, base64: String) {
        self.algorithm = algorithm
        self.base64 = base64
    }

    /// `SHA256:<base64 without padding>`, identical to `ssh-keygen -lf`.
    public var fingerprintSHA256: String {
        guard let blob = Data(base64Encoded: base64) else { return "SHA256:invalid" }
        return Self.fingerprint(ofBlob: blob)
    }

    static func fingerprint(ofBlob blob: Data) -> String {
        var b64 = Data(SHA256.hash(data: blob)).base64EncodedString()
        while b64.hasSuffix("=") { b64.removeLast() }
        return "SHA256:" + b64
    }
}

public enum HostKeyCheck: Equatable, Sendable {
    case trusted
    case unknown(fingerprint: String)
    case mismatch(expected: String, got: String)
    case revoked(fingerprint: String)
}

public final class KnownHostsStore: Sendable {
    public static var defaultAppFile: URL {
        URL.applicationSupportDirectory
            .appending(path: StorageNames.folderName, directoryHint: .isDirectory)
            .appending(path: "known_hosts", directoryHint: .notDirectory)
    }

    public static var defaultUserFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".ssh", directoryHint: .isDirectory)
            .appending(path: "known_hosts", directoryHint: .notDirectory)
    }

    private let appFile: URL
    private let userFile: URL?
    private let lock = Mutex<Void>(())

    public init(appFile: URL = KnownHostsStore.defaultAppFile, userFile: URL? = KnownHostsStore.defaultUserFile) {
        self.appFile = appFile
        self.userFile = userFile
    }

    // MARK: Parsing

    private struct Entry {
        enum Marker { case none, revoked, certAuthority }
        var marker: Marker
        var patterns: [String]
        var key: HostKey

        func matches(_ hostname: String) -> Bool {
            patterns.contains { Self.patternMatches($0, hostname) }
        }

        static func patternMatches(_ pattern: String, _ hostname: String) -> Bool {
            if pattern.hasPrefix("|1|") {
                let parts = pattern.split(separator: "|", omittingEmptySubsequences: false)
                // ["", "1", salt, hash]
                guard parts.count == 4, let salt = Data(base64Encoded: String(parts[2])),
                      let hash = Data(base64Encoded: String(parts[3])) else { return false }
                let mac = HMAC<Insecure.SHA1>.authenticationCode(
                    for: Data(hostname.utf8), using: SymmetricKey(data: salt))
                return Data(mac) == hash
            }
            if pattern.contains(where: { "*?!".contains($0) }) { return false }
            return pattern.lowercased() == hostname
        }
    }

    private static func parse(line: Substring) -> Entry? {
        var fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = fields.first, !first.hasPrefix("#") else { return nil }
        var marker = Entry.Marker.none
        if first.hasPrefix("@") {
            switch first {
            case "@revoked": marker = .revoked
            case "@cert-authority": marker = .certAuthority
            default: return nil
            }
            fields.removeFirst()
        }
        guard fields.count >= 3 else { return nil }
        let base64 = String(fields[2])
        guard Data(base64Encoded: base64) != nil else { return nil }
        let patterns = fields[0].split(separator: ",").map(String.init)
        guard !patterns.isEmpty else { return nil }
        return Entry(marker: marker, patterns: patterns, key: HostKey(algorithm: String(fields[1]), base64: base64))
    }

    private static func readLines(_ url: URL?) -> [String] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
    }

    private static func entries(_ url: URL?) -> [Entry] {
        readLines(url).compactMap { parse(line: Substring($0)) }
    }

    private static func hostname(_ host: String, _ port: Int) -> String {
        let h = host.lowercased()
        return port == 22 ? h : "[\(h)]:\(port)"
    }

    // MARK: API

    public func check(host: String, port: Int, key: HostKey) -> HostKeyCheck {
        let name = Self.hostname(host, port)
        let fingerprint = key.fingerprintSHA256
        return lock.withLock { _ in
            let app = Self.entries(appFile).filter { $0.marker != .certAuthority && $0.matches(name) }
            let user = Self.entries(userFile).filter { $0.marker != .certAuthority && $0.matches(name) }

            // A revoked key blocks for every host, whatever the line's host pattern
            // (`@revoked * <key>` is the common form).
            let allRevoked = (Self.entries(appFile) + Self.entries(userFile))
            if allRevoked.contains(where: { $0.marker == .revoked && $0.key.base64 == key.base64 }) {
                return .revoked(fingerprint: fingerprint)
            }
            for group in [app, user] {
                let active = group.filter { $0.marker == .none }
                if active.isEmpty { continue }
                if active.contains(where: { $0.key.base64 == key.base64 }) { return .trusted }
                // A different key type is a TOFU prompt, not a "key changed" alarm.
                guard let expected = active.first(where: { $0.key.algorithm == key.algorithm }) else {
                    return .unknown(fingerprint: fingerprint)
                }
                return .mismatch(expected: expected.key.fingerprintSHA256, got: fingerprint)
            }
            return .unknown(fingerprint: fingerprint)
        }
    }

    /// Replaces every entry for this host in the app file with one plain line.
    /// Never touches the user file.
    public func trust(host: String, port: Int, key: HostKey) throws {
        let name = Self.hostname(host, port)
        try lock.withLock { _ in
            var kept: [String] = []
            for line in Self.readLines(appFile) {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                guard let entry = Self.parse(line: Substring(line)), entry.marker == .none, entry.matches(name) else {
                    kept.append(line)
                    continue
                }
                // Drop only the matching patterns; keep the line if it covers other hosts.
                let others = entry.patterns.filter { !Entry.patternMatches($0, name) }
                if !others.isEmpty {
                    kept.append("\(others.joined(separator: ",")) \(entry.key.algorithm) \(entry.key.base64)")
                }
            }
            kept.append("\(name) \(key.algorithm) \(key.base64)")
            try FileManager.default.createDirectory(
                at: appFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((kept.joined(separator: "\n") + "\n").utf8).write(to: appFile, options: .atomic)
        }
    }
}
