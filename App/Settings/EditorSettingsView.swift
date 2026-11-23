import HostdeckCore
import SwiftUI

struct EditorSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            MonospacedFontPicker(
                name: $preferences.editorFontName, size: $preferences.editorFontSize,
                sizeRange: Preferences.terminalFontSizeRange,
                previewText: "let greeting = \"Hello, world\"", previewFont: model.preferredEditorFont)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}
