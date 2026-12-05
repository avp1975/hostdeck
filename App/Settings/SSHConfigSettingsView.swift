import HostdeckCore
import SwiftUI

/// Settings → SSH: which agent signs in, and the ssh_config import.
struct SSHConfigSettingsView: View {
    @Environment(AppModel.self) private var model
    /// The last import's result; kept only while the window lives.
    @State private var outcome: SSHConfigImportOutcome?
    /// The agents that exist on this Mac, found when the view appears.
    @State private var detected: [SSHAgentChoice] = [.system]
    @State private var customPath = ""

    private enum AgentKind: Hashable {
        case system, onePassword, secretive, custom
    }

    var body: some View {
        Form {
            Section {
                Picker("SSH agent", selection: kind) {
                    ForEach(choices, id: \.self) { Text(label(of: $0)).tag(kindOf($0)) }
                    Text("Custom…").tag(AgentKind.custom)
                }
                if case .custom = model.preferences.sshAgent {
                    TextField("Socket path", text: customPathBinding, prompt: Text("/path/to/agent.sock"))
                }
            }
            Section {
                Text("Import servers from ~/.ssh/config into the group “SSH Config”.")
                    .foregroundStyle(.secondary)
                Button("Import Now") { outcome = model.importSSHConfig() }
                    .disabled(!model.canEditCatalog)
                if let outcome {
                    Text(outcome.summary)
                        .foregroundStyle(outcome.isFailure ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear {
            let home = NSHomeDirectory()
            detected = SSHAgentChoice.detected(home: home) { FileManager.default.fileExists(atPath: $0) }
            if case .custom(let path) = model.preferences.sshAgent { customPath = path }
        }
    }

    private func label(of choice: SSHAgentChoice) -> String {
        switch choice {
        case .system: String(localized: "System")
        case .onePassword: "1Password"
        case .secretive: "Secretive"
        case .custom: String(localized: "Custom…")
        }
    }

    private func kindOf(_ choice: SSHAgentChoice) -> AgentKind {
        switch choice {
        case .system: .system
        case .onePassword: .onePassword
        case .secretive: .secretive
        case .custom: .custom
        }
    }

    /// The detected agents; a saved one whose socket has vanished (1Password quit) stays in the list.
    private var choices: [SSHAgentChoice] {
        let saved = model.preferences.sshAgent
        if case .custom = saved { return detected }
        return detected.contains(saved) ? detected : detected + [saved]
    }

    /// The picker's choice.
    private var kind: Binding<AgentKind> {
        Binding(
            get: { kindOf(model.preferences.sshAgent) },
            set: { new in
                switch new {
                case .system: model.preferences.sshAgent = .system
                case .onePassword: model.preferences.sshAgent = .onePassword
                case .secretive: model.preferences.sshAgent = .secretive
                case .custom: model.preferences.sshAgent = .custom(path: customPath)
                }
            })
    }

    private var customPathBinding: Binding<String> {
        Binding(
            get: { customPath },
            set: { customPath = $0; model.preferences.sshAgent = .custom(path: $0) })
    }
}
