import HostdeckCore
import SwiftUI

/// "Trust the server's certificate?" for an FTPS certificate the system does not trust, asked
/// before the password is sent. "Cancel" is the default: Return and Esc both cancel. A changed
/// certificate says so first but is not a blocking warning (hosting providers renew theirs).
/// The texts come from `CertificateQuestion`. The sheet can't be dismissed without an answer
/// (`interactiveDismissDisabled`).
struct CertificatePrompt: View {
    let server: Server
    let check: CertificateCheck
    let certificate: ServerCertificate
    /// Other questions waiting behind this one.
    let queued: Int
    let onAnswer: (_ trusted: Bool) -> Void

    private var question: CertificateQuestion {
        CertificateQuestion(
            serverName: server.displayName, host: server.host, port: server.port,
            check: check, certificate: certificate)
    }

    var body: some View {
        let question = question
        HStack(alignment: .top, spacing: 16) {
            icon(changed: question.notice != nil)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(CertificateQuestion.title)
                        .font(.headline)
                    Text(question.serverLine)
                        .foregroundStyle(.secondary)
                }
                if let notice = question.notice {
                    Text(notice)
                        .fontWeight(.semibold)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let reasons = question.reasons { line(reasons) }
                    ForEach(question.details, id: \.label) { line($0) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(question.fingerprint.label):")
                    Text(question.fingerprint.value)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if queued > 0 {
                    Text("More requests in the queue: \(queued)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                buttons
                    .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func icon(changed: Bool) -> some View {
        Image(systemName: changed ? "exclamationmark.triangle.fill" : "lock.shield")
            .font(.system(size: 36))
            .foregroundStyle(changed ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
    }

    private func line(_ line: CertificateQuestion.Line) -> some View {
        Text("\(line.label): \(line.value)")
            .fixedSize(horizontal: false, vertical: true)
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Trust") { onAnswer(true) }
            Button("Cancel") { onAnswer(false) }
                .keyboardShortcut(.defaultAction)
                .background {
                    // A button takes one shortcut: this invisible twin maps Esc to "Cancel" too.
                    Button("Cancel") { onAnswer(false) }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
    }
}
