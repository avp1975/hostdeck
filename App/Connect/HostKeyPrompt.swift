import HostdeckCore
import SwiftUI

/// The host-key question, asked before any password is sent.
/// Unknown key: show the fingerprint and ask. Changed key: a blocking warning where
/// "Cancel" is the default (Return and Esc both cancel) and trusting is destructive.
/// The sheet can't be dismissed without an answer (`interactiveDismissDisabled`).
struct HostKeyPrompt: View {
    let server: Server
    let check: HostKeyCheck
    /// Other questions waiting behind this one.
    let queued: Int
    let onAnswer: (_ trusted: Bool) -> Void

    private var hostPort: String { "\(server.host):\(server.port)" }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            icon
            VStack(alignment: .leading, spacing: 10) {
                content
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
        .frame(width: 500)
    }

    @ViewBuilder
    private var icon: some View {
        if case .mismatch = check {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.yellow)
        } else {
            Image(systemName: "lock.shield")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch check {
        case .mismatch(let expected, let got):
            Text("The server key has changed!")
                .font(.headline)
            serverLine
            Text("This may mean the server is being impersonated.")
            fingerprint("Expected:", expected)
            fingerprint("Received:", got)
        case .unknown(let value):
            Text("First connection to \(hostPort).")
                .font(.headline)
            serverLine
            fingerprint("Key fingerprint:", value)
            Text("Trust this server?")
        case .trusted, .revoked:
            // Never asked for these; refuse rather than guess.
            Text("Unexpected server key request for \(hostPort).")
                .font(.headline)
        }
    }

    /// Which server the question is about (several may be queued by "Connect to All").
    private var serverLine: some View {
        Text("“\(server.displayName)” — \(server.user)@\(hostPort)")
            .foregroundStyle(.secondary)
    }

    private func fingerprint(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
            Text(value)
                .font(.body.monospaced())
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Spacer()
            switch check {
            case .mismatch:
                Button("Trust the New Key", role: .destructive) { onAnswer(true) }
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
            case .unknown:
                Button("Cancel") { onAnswer(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Trust and Connect") { onAnswer(true) }
                    .keyboardShortcut(.defaultAction)
            case .trusted, .revoked:
                Button("Cancel") { onAnswer(false) }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
