import AppKit
import HostdeckCore
import SwiftUI

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @Bindable var updates: UpdateController

    private enum EditorChoice: Hashable {
        case system, app, choose
    }

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            Picker("Appearance", selection: $preferences.appearance) {
                Text("System appearance").tag(AppAppearance.system)
                Text("Light").tag(AppAppearance.light)
                Text("Dark").tag(AppAppearance.dark)
            }
            .pickerStyle(.segmented)
            Toggle("Show hidden files in new connections", isOn: $preferences.showHiddenFiles)
            editorPicker
            Toggle("Check for updates automatically", isOn: $updates.automatic)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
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
