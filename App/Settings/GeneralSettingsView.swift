import AppKit
import HostdeckCore
import SwiftUI

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model

    private enum EditorChoice: Hashable {
        case system, app, choose
    }

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            Toggle("Show hidden files in new connections", isOn: $preferences.showHiddenFiles)
            Picker("When a file already exists", selection: $preferences.conflictActionUpload) {
                ForEach(ConflictAction.allCases, id: \.self) { action in
                    Text(title(of: action)).tag(action)
                }
            }
            editorPicker
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    private func title(of action: ConflictAction) -> LocalizedStringResource {
        switch action {
        case .ask: LocalizedStringResource("settings.conflict.ask", defaultValue: "Ask")
        case .replace: LocalizedStringResource("settings.conflict.replace", defaultValue: "Replace")
        case .keepBoth: LocalizedStringResource("settings.conflict.keepBoth", defaultValue: "Keep Both")
        case .skip: LocalizedStringResource("settings.conflict.skip", defaultValue: "Skip")
        }
    }

    /// "System Default", the chosen app, a divider, "Choose…".
    private var editorPicker: some View {
        let path = model.preferences.openWithAppURL?.path
        let selection = Binding<EditorChoice>(
            get: { path == nil ? .system : .app },
            set: { choice in
                switch choice {
                case .system: model.preferences.openWithAppPath = nil
                case .app: break
                case .choose:
                    if let url = OpenWithMenu.chooseOtherApp() {
                        model.preferences.openWithAppPath = url.path(percentEncoded: false)
                    }
                }
            })
        return Picker("Default editor for “Open With”", selection: selection) {
            Text("System Default").tag(EditorChoice.system)
            if let path {
                Label {
                    Text(appName(path))
                } icon: {
                    Image(nsImage: appIcon(path))
                }
                .tag(EditorChoice.app)
            }
            Divider()
            Text("Choose…").tag(EditorChoice.choose)
        }
    }

    private func appName(_ path: String) -> String {
        FileManager.default.displayName(atPath: path)
            .replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
    }

    private func appIcon(_ path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}
