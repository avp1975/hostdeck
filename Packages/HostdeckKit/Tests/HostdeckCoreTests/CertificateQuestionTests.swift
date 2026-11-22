import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct CertificateQuestionTests {
    private let fingerprint = Array(repeating: "AB", count: 32).joined(separator: ":")

    private func certificate(subject: String = "ftp.example", issuer: String = "ftp.example",
                             dnsNames: [String] = ["ftp.example"]) -> ServerCertificate {
        ServerCertificate(
            subject: subject, issuer: issuer, dnsNames: dnsNames,
            notBefore: Date(timeIntervalSince1970: 1_699_963_200), // 2023-11-14 12:00 UTC
            notAfter: Date(timeIntervalSince1970: 1_731_585_600), // 2024-11-14 12:00 UTC
            sha256: fingerprint)
    }

    @Test func unknownCertificateTexts() {
        let question = CertificateQuestion(
            serverName: "Stand", host: "127.0.0.1", port: 2121,
            check: .unknown(problems: [.selfSigned]), certificate: certificate())
        #expect(CertificateQuestion.title == "Trust the server certificate?")
        #expect(question.serverLine == "“Stand” — 127.0.0.1:2121")
        #expect(question.notice == nil)
        #expect(question.reasons == .init(label: "Reason", value: "self-signed"))
        #expect(question.details == [
            .init(label: "Issued to", value: "ftp.example"),
            .init(label: "Issued by", value: "ftp.example"),
            .init(label: "Valid", value: "from Nov 14, 2023 to Nov 14, 2024"),
        ])
        #expect(question.fingerprint == .init(label: "SHA-256 fingerprint", value: fingerprint))
    }

    @Test func changedCertificateSaysSoFirst() {
        let question = CertificateQuestion(
            serverName: "Hosting", host: "ftp.example", port: 21,
            check: .changed(problems: [.hostnameMismatch(names: ["*.hosting.example"]), .untrustedIssuer],
                            previous: "00"),
            certificate: certificate(subject: "*.hosting.example", issuer: "Hosting CA"))
        #expect(question.notice == "The server certificate has changed since the last connection")
        #expect(CertificateQuestion.changedNotice == "The server certificate has changed since the last connection")
        #expect(question.reasons == .init(
            label: "Reasons",
            value: "issued to a different name: *.hosting.example; issued by an unknown certificate authority"))
        #expect(question.details.first == .init(label: "Issued to", value: "*.hosting.example"))
        #expect(question.details[1] == .init(label: "Issued by", value: "Hosting CA"))
    }

    @Test func missingNamesFallBack() {
        let question = CertificateQuestion(
            serverName: "s", host: "h", port: 21, check: .unknown(problems: []),
            certificate: certificate(subject: "", issuer: "", dnsNames: ["a.example", "b.example"]))
        #expect(question.reasons == nil)
        #expect(question.details[0] == .init(label: "Issued to", value: "a.example, b.example"))
        #expect(question.details[1] == .init(label: "Issued by", value: "—"))

        let bare = CertificateQuestion(
            serverName: "s", host: "h", port: 21, check: .unknown(problems: []),
            certificate: certificate(subject: "", issuer: "", dnsNames: []))
        #expect(bare.details[0] == .init(label: "Issued to", value: "—"))
    }
}
