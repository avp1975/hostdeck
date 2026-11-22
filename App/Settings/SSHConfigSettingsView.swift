import SwiftUI

struct SSHConfigSettingsView: View {
    @Environment(AppModel.self) private var model
    /// The last import's result; kept only while the window lives.
    @State private var outcome: SSHConfigImportOutcome?

    var body: some View {
        Form {
            Section {
                Text("Import servers from ~/.ssh/config into the folder “SSH Config”.")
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
    }
}
