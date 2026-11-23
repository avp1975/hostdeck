import SwiftUI

/// The standard settings window (⌘,).
struct SettingsView: View {
    @Bindable var updates: UpdateController

    var body: some View {
        TabView {
            GeneralSettingsView(updates: updates)
                .tabItem { Label("General", systemImage: "gearshape") }
            TransfersSettingsView()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
            EditorSettingsView()
                .tabItem { Label("Editor", systemImage: "doc.plaintext") }
            TerminalSettingsView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
            SSHConfigSettingsView()
                .tabItem { Label("SSH Config", systemImage: "doc.text") }
        }
        .frame(width: 460)
    }
}
