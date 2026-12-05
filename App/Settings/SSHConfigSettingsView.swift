import HostdeckCore
import SwiftUI

/// Settings → SSH: which agent signs in, and the ssh_config import.
struct SSHConfigSettingsView: View {
    @Environment(AppModel.self) private var model
    /// The last import's result; kept only while the window lives.
    @State private var outcome: SSHConfigImportOutcome?
    /// The agents that exist on this Mac, found when the view appears.
    @State private var detected: [SSHAgentChoice] = [.system]

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            SSHAgentSection(choice: $preferences.sshAgent, detected: detected)
            SSHImportSection(
                canImport: model.canEditCatalog, summary: outcome?.summary, isFailure: outcome?.isFailure ?? false
            ) { outcome = model.importSSHConfig() }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear {
            detected = SSHAgentChoice.detected(home: NSHomeDirectory()) { FileManager.default.fileExists(atPath: $0) }
        }
    }
}
