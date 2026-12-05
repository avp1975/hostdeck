import HostdeckCore
import SwiftUI

/// Settings → SSH: the agent choice.
struct SSHAgentSection: View {
    @Binding var choice: SSHAgentChoice
    /// The agents found on this Mac; a saved one whose socket vanished (1Password quit) stays in the list.
    let detected: [SSHAgentChoice]
    @State private var customPath: String

    init(choice: Binding<SSHAgentChoice>, detected: [SSHAgentChoice]) {
        _choice = choice
        self.detected = detected
        if case .custom(let path) = choice.wrappedValue { _customPath = State(initialValue: path) } else { _customPath = State(initialValue: "") }
    }

    private enum Kind: Hashable {
        case system, onePassword, secretive, custom
    }

    var body: some View {
        Section {
            Picker("SSH agent", selection: kind) {
                ForEach(choices, id: \.self) { Text(label(of: $0)).tag(kindOf($0)) }
                Text("Custom…").tag(Kind.custom)
            }
            if case .custom = choice {
                TextField("Socket path", text: customPathBinding, prompt: Text("/path/to/agent.sock"))
            }
        }
    }

    private var choices: [SSHAgentChoice] {
        if case .custom = choice { return detected }
        return detected.contains(choice) ? detected : detected + [choice]
    }

    private func label(of choice: SSHAgentChoice) -> String {
        switch choice {
        case .system: String(localized: "System")
        case .onePassword: "1Password"
        case .secretive: "Secretive"
        case .custom: String(localized: "Custom…")
        }
    }

    private func kindOf(_ choice: SSHAgentChoice) -> Kind {
        switch choice {
        case .system: .system
        case .onePassword: .onePassword
        case .secretive: .secretive
        case .custom: .custom
        }
    }

    private var kind: Binding<Kind> {
        Binding(
            get: { kindOf(choice) },
            set: { new in
                switch new {
                case .system: choice = .system
                case .onePassword: choice = .onePassword
                case .secretive: choice = .secretive
                case .custom: choice = .custom(path: customPath)
                }
            })
    }

    private var customPathBinding: Binding<String> {
        Binding(get: { customPath }, set: { customPath = $0; choice = .custom(path: $0) })
    }
}

/// Settings → SSH: the ssh_config import and its result.
struct SSHImportSection: View {
    let canImport: Bool
    /// The last import's summary (one "alias: reason" line per skipped host) and whether it failed.
    let summary: String?
    let isFailure: Bool
    let importNow: () -> Void

    var body: some View {
        Section {
            Text("Import servers from ~/.ssh/config into the group “SSH Config”.")
                .foregroundStyle(.secondary)
            Button("Import Now", action: importNow)
                .disabled(!canImport)
            if let summary {
                Text(summary)
                    .foregroundStyle(isFailure ? Color.red : Color.secondary)
                    .textSelection(.enabled)
                    // Every line shows in full: the form does not scroll, the window grows.
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
