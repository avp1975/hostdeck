import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct CertificateTrustTests {
    private func fingerprint(_ byte: UInt8) -> String {
        Array(repeating: String(format: "%02X", byte), count: 32).joined(separator: ":")
    }

    private func certificate(_ byte: UInt8) -> ServerCertificate {
        ServerCertificate(
            subject: "CN=ftp.example", issuer: "CN=ftp.example", dnsNames: ["ftp.example"],
            notBefore: Date(timeIntervalSince1970: 0), notAfter: Date(timeIntervalSince1970: 4_000_000_000),
            sha256: fingerprint(byte))
    }

    private func makeStore() -> (CertificateTrustStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "hostdeck-cert-\(UUID().uuidString)")
        let file = dir.appending(path: "trusted_certificates.json")
        return (CertificateTrustStore(file: file), file)
    }

    @Test func systemTrustedIsAcceptedSilently() throws {
        let (store, _) = makeStore()
        try store.trust(host: "h", port: 21, sha256: fingerprint(1))
        let v = store.verdict(host: "h", port: 21, certificate: certificate(2), systemTrusted: true, problems: [])
        #expect(v == .accept)
    }

    @Test func unknownAsks() {
        let (store, _) = makeStore()
        let v = store.verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: [.selfSigned])
        #expect(v == .ask(.unknown(problems: [.selfSigned])))
    }

    @Test func trustedFingerprintAccepted() throws {
        let (store, _) = makeStore()
        try store.trust(host: "h", port: 21, sha256: fingerprint(1))
        #expect(store.verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: [.selfSigned]) == .accept)
        #expect(store.verdict(host: "h", port: 2121, certificate: certificate(1), systemTrusted: false, problems: [.selfSigned])
            == .ask(.unknown(problems: [.selfSigned])))
    }

    @Test func changedCertificateAsksWithPrevious() throws {
        let (store, _) = makeStore()
        try store.trust(host: "h", port: 21, sha256: fingerprint(1))
        #expect(store.verdict(host: "h", port: 21, certificate: certificate(2), systemTrusted: false, problems: [.untrustedIssuer])
            == .ask(.changed(problems: [.untrustedIssuer], previous: fingerprint(1))))
        try store.trust(host: "h", port: 21, sha256: fingerprint(2))
        #expect(store.verdict(host: "h", port: 21, certificate: certificate(2), systemTrusted: false, problems: [.untrustedIssuer]) == .accept)
        #expect(store.verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: [.untrustedIssuer])
            == .ask(.changed(problems: [.untrustedIssuer], previous: fingerprint(2))))
    }

    @Test func storeSurvivesReloadAndIsPrivate() throws {
        let (store, file) = makeStore()
        try store.trust(host: "h", port: 21, sha256: fingerprint(1))
        let again = CertificateTrustStore(file: file)
        #expect(again.verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: []) == .accept)
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
    }

    @Test func corruptFileMeansNothingTrusted() throws {
        let (store, file) = makeStore()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("junk {{{".utf8).write(to: file)
        #expect(store.verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: [.selfSigned])
            == .ask(.unknown(problems: [.selfSigned])))
        try store.trust(host: "h", port: 21, sha256: fingerprint(1))
        #expect(CertificateTrustStore(file: file).verdict(host: "h", port: 21, certificate: certificate(1), systemTrusted: false, problems: []) == .accept)
    }

    @Test func problemTexts() {
        #expect(CertificateProblem.hostnameMismatch(names: ["*.hosting.example"]).userText == "issued to a different name: *.hosting.example")
        #expect(CertificateProblem.hostnameMismatch(names: ["a", "b"]).userText == "issued to a different name: a, b")
        #expect(CertificateProblem.selfSigned.userText == "self-signed")
        #expect(CertificateProblem.untrustedIssuer.userText == "issued by an unknown certificate authority")
        let date = Date(timeIntervalSince1970: 1_699_963_200) // 2023-11-14 12:00 UTC
        #expect(CertificateProblem.expired(date).userText == "expired on Nov 14, 2023")
        #expect(CertificateProblem.notYetValid(date).userText == "not valid until Nov 14, 2023")
    }
}
