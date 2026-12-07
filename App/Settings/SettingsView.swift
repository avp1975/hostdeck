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
                .fittingHeight()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            TransfersSettingsView()
                .fittingHeight()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .tag(SettingsTab.transfers)
            EditorSettingsView()
                .fittingHeight()
                .tabItem { Label("Editor", systemImage: "doc.plaintext") }
                .tag(SettingsTab.editor)
            TerminalSettingsView()
                .fittingHeight()
                .tabItem { Label("Terminal", systemImage: "terminal") }
                .tag(SettingsTab.terminal)
            SnippetsSettingsView()
                .fittingHeight()
                .tabItem { Label("Snippets", systemImage: "text.insert") }
                .tag(SettingsTab.snippets)
            SSHConfigSettingsView()
                .fittingHeight()
                .tabItem { Label("SSH", systemImage: "key") }
                .tag(SettingsTab.ssh)
        }
        .frame(width: 460)
    }
}

private extension View {
    /// The tab reports its own content height, so the window takes the height of the open tab
    /// (and changes it when another tab is chosen) instead of keeping one tall size for all.
    /// A grouped form otherwise takes whatever height it is offered.
    func fittingHeight() -> some View {
        fixedSize(horizontal: false, vertical: true)
    }
}
