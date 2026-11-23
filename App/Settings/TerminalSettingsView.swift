import HostdeckCore
import SwiftUI

struct TerminalSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            MonospacedFontPicker(
                name: $preferences.terminalFontName, size: $preferences.terminalFontSize,
                sizeRange: Preferences.terminalFontSizeRange,
                previewText: "user@host:~$ ls -la", previewFont: model.preferredTerminalFont)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}
