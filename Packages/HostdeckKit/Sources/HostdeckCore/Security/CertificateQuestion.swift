import Foundation

/// What the «Trust the server certificate?» question says, line by line; the app's sheet lays it out.
public struct CertificateQuestion: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public static var title: String { loc("Trust the server certificate?") }
    public static var changedNotice: String { loc("The server certificate has changed since the last connection") }

    /// «name» — host:port: which server it is about (several questions may be queued).
    public let serverLine: String
    /// `changedNotice` when another certificate was trusted for this `host:port` before; shown first.
    public let notice: String?
    /// «Reason» / «Reasons» (`CertificateProblem.userText`); nil when none were found.
    public let reasons: Line?
    /// «Issued to», «Issued by», «Valid».
    public let details: [Line]
    /// «SHA-256 fingerprint».
    public let fingerprint: Line

    public init(serverName: String, host: String, port: Int, check: CertificateCheck, certificate: ServerCertificate) {
        serverLine = loc("“\(serverName)” — \(host):\(String(port))")
        let problems: [CertificateProblem]
        switch check {
        case let .unknown(found):
            problems = found
            notice = nil
        case let .changed(found, _):
            problems = found
            notice = Self.changedNotice
        }
        reasons = problems.isEmpty ? nil : Line(
            label: problems.count == 1 ? loc("Reason") : loc("Reasons"),
            value: problems.map(\.userText).joined(separator: "; "))
        let subject = certificate.subject.isEmpty ? certificate.dnsNames.joined(separator: ", ") : certificate.subject
        details = [
            Line(label: loc("Issued to"), value: subject.isEmpty ? "—" : subject),
            Line(label: loc("Issued by"), value: certificate.issuer.isEmpty ? "—" : certificate.issuer),
            Line(label: loc("Valid"), value: loc(
                "from \(CertificateProblem.format(certificate.notBefore)) to \(CertificateProblem.format(certificate.notAfter))")),
        ]
        fingerprint = Line(label: loc("SHA-256 fingerprint"), value: certificate.sha256)
    }
}
