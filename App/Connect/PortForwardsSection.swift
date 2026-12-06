import HostdeckCore
import SwiftUI

/// A port forward rule as typed in a form: the ports stay text until they parse, so the form can
/// tell what is wrong while the user types.
struct ForwardDraft: Identifiable, Equatable {
    /// The rule's id (kept from a saved rule, so an unchanged rule stays the same rule).
    var id: UUID
    var localPort: String
    var host: String
    var port: String
    var startOnConnect: Bool

    init(_ rule: PortForward) {
        id = rule.id
        localPort = String(rule.localPort)
        host = rule.host
        port = String(rule.port)
        startOnConnect = rule.startOnConnect
    }

    /// A new rule: host `localhost`, starts on connect, ports still to be typed.
    init() {
        id = UUID()
        localPort = ""
        host = "localhost"
        port = ""
        startOnConnect = true
    }

    /// Both ports have something typed in them.
    var hasBothPorts: Bool {
        !localPort.trimmingCharacters(in: .whitespaces).isEmpty && !port.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The rule, or nil while a port is not a number or the rule is not valid (`PortForward.isValid`).
    var rule: PortForward? {
        let trim = { (text: String) in text.trimmingCharacters(in: .whitespaces) }
        guard let local = Int(trim(localPort)), let remote = Int(trim(port)) else { return nil }
        let rule = PortForward(id: id, localPort: local, host: trim(host), port: remote, startOnConnect: startOnConnect)
        return rule.isValid ? rule : nil
    }

    /// Why `rules` cannot be saved together, nil when they can: a rule that is not valid, or one
    /// local port in two rules (the second could never start).
    static func problem(_ rules: [PortForward?]) -> String? {
        if rules.contains(where: { $0 == nil }) {
            return String(localized: "Ports must be from 1 to 65535, and the host must not be empty or contain spaces.")
        }
        var seen = Set<Int>()
        for rule in rules.compactMap(\.self) where !seen.insert(rule.localPort).inserted {
            return String(localized: "Local port \(rule.localPort) is used by more than one rule.")
        }
        return nil
    }
}

/// The server form's "Port Forwarding" section (SFTP only): rows `local port → host : port`
/// with "Start on connect", added with "Add Forward" and removed with −. What is wrong with
/// the rows whose ports are both typed is shown under them (a row being filled in is not an
/// error yet); the form does not save while any row is incomplete or wrong.
struct PortForwardsSection: View {
    @Binding var drafts: [ForwardDraft]

    var body: some View {
        Section {
            ForEach($drafts) { $draft in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("Local port", text: $draft.localPort, prompt: Text("Local port"))
                            .frame(width: 84)
                        Image(systemName: "arrow.right")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("Host", text: $draft.host, prompt: Text(verbatim: "localhost"))
                        Text(verbatim: ":")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("Port", text: $draft.port, prompt: Text("Port"))
                            .frame(width: 64)
                        Button {
                            drafts.removeAll { $0.id == draft.id }
                        } label: {
                            Label("Remove Forward", systemImage: "minus.circle")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove Forward")
                    }
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    Toggle("Start on connect", isOn: $draft.startOnConnect)
                        .toggleStyle(.checkbox)
                }
                .padding(.vertical, 2)
            }
            Button {
                drafts.append(ForwardDraft())
            } label: {
                Label("Add Forward", systemImage: "plus")
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Port Forwarding")
        } footer: {
            Group {
                if let problem {
                    Text(problem)
                        .foregroundStyle(.red)
                } else {
                    Text("While the tab is connected, connections to 127.0.0.1:<local port> on this Mac go through the server to the host and port as the server sees them.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var problem: String? { ForwardDraft.problem(drafts.filter(\.hasBothPorts).map(\.rule)) }
}
