import HostdeckCore
import SwiftUI

struct TerminalSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            Section {
                MonospacedFontPicker(
                    name: $preferences.terminalFontName, size: $preferences.terminalFontSize,
                    sizeRange: Preferences.terminalFontSizeRange,
                    previewText: "user@host:~$ ls -la", previewFont: model.preferredTerminalFont)
            }
            Section {
                Toggle("Track the terminal's folder", isOn: $preferences.trackTerminalFolder)
            } footer: {
                Text("Hostdeck adds a prompt hook to each new shell for this session only. Nothing is written on the server.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}
