import SwiftUI

/// The standard settings window (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            TerminalSettingsView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
            SSHConfigSettingsView()
                .tabItem { Label("SSH Config", systemImage: "doc.text") }
        }
        .frame(width: 460)
    }
}
