import SwiftUI

/// The tabs of the settings window; "Edit Snippets…" opens it on `.snippets`.
enum SettingsTab: Hashable {
    case general, transfers, editor, terminal, snippets, ssh
}

/// The standard settings window (⌘,).
struct SettingsView: View {
    @Bindable var updates: UpdateController
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            GeneralSettingsView(updates: updates)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            TransfersSettingsView()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .tag(SettingsTab.transfers)
            EditorSettingsView()
                .tabItem { Label("Editor", systemImage: "doc.plaintext") }
                .tag(SettingsTab.editor)
            TerminalSettingsView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
                .tag(SettingsTab.terminal)
            SnippetsSettingsView()
                .tabItem { Label("Snippets", systemImage: "text.insert") }
                .tag(SettingsTab.snippets)
            SSHConfigSettingsView()
                .tabItem { Label("SSH", systemImage: "key") }
                .tag(SettingsTab.ssh)
        }
        .frame(width: 460)
    }
}
