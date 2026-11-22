import Foundation
import Synchronization

public struct ServerCertificate: Equatable, Sendable {
    public var subject: String
    public var issuer: String
    public var dnsNames: [String]
    public var notBefore: Date
    public var notAfter: Date
    /// `AB:CD:…`: upper case, 32 pairs.
    public var sha256: String

    public init(subject: String, issuer: String, dnsNames: [String], notBefore: Date, notAfter: Date, sha256: String) {
        self.subject = subject
        self.issuer = issuer
        self.dnsNames = dnsNames
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.sha256 = sha256
    }
}

public enum CertificateProblem: Equatable, Sendable {
    case hostnameMismatch(names: [String])
    case selfSigned
    case expired(Date)
    case notYetValid(Date)
    case untrustedIssuer

    public var userText: String {
        switch self {
        case let .hostnameMismatch(names): loc("issued to a different name: \(names.joined(separator: ", "))")
        case .selfSigned: loc("self-signed")
        case let .expired(date): loc("expired on \(Self.format(date))")
        case let .notYetValid(date): loc("not valid until \(Self.format(date))")
        case .untrustedIssuer: loc("issued by an unknown certificate authority")
        }
    }

    /// «Nov 14, 2023»: the dates of the problems and of the certificate question.
    static func format(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: Localized.locale).day().month().year())
    }
}

public enum CertificateCheck: Equatable, Sendable {
    case unknown(problems: [CertificateProblem])
    case changed(problems: [CertificateProblem], previous: String)
}

public typealias CertificateDecision = @Sendable (CertificateCheck, ServerCertificate) async -> Bool

public enum CertificateVerdict: Equatable, Sendable {
    case accept
    case ask(CertificateCheck)
}

/// SHA-256 fingerprints of certificates the user chose to trust, per `host:port`.
public final class CertificateTrustStore: Sendable {
    public static var defaultFile: URL {
        URL.applicationSupportDirectory
            .appending(path: StorageNames.folderName, directoryHint: .isDirectory)
            .appending(path: "trusted_certificates.json", directoryHint: .notDirectory)
    }

    private let file: URL
    private let lock = Mutex<Void>(())

    public init(file: URL) {
        self.file = file
    }

    private static func key(_ host: String, _ port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// An unreadable or corrupt file means nothing is trusted.
    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    public func verdict(
        host: String, port: Int, certificate: ServerCertificate, systemTrusted: Bool, problems: [CertificateProblem]
    ) -> CertificateVerdict {
        if systemTrusted { return .accept }
        let stored = lock.withLock { _ in load()[Self.key(host, port)] }
        guard let stored else { return .ask(.unknown(problems: problems)) }
        if stored == certificate.sha256 { return .accept }
        return .ask(.changed(problems: problems, previous: stored))
    }

    /// Replaces any earlier fingerprint for `host:port`. Atomic write, file mode 0600.
    public func trust(host: String, port: Int, sha256: String) throws {
        try lock.withLock { _ in
            var map = load()
            map[Self.key(host, port)] = sha256
            let fm = FileManager.default
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(map).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}
