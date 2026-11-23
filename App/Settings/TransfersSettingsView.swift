import HostdeckCore
import SwiftUI

struct TransfersSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var preferences = model.preferences
        Form {
            Section("When a file already exists") {
                Picker("When downloading", selection: $preferences.conflictActionDownload) {
                    ForEach(ConflictAction.allCases, id: \.self) { Text(Self.title(of: $0)).tag($0) }
                }
                Picker("When uploading", selection: $preferences.conflictActionUpload) {
                    ForEach(ConflictAction.allCases, id: \.self) { Text(Self.title(of: $0)).tag($0) }
                }
            }
            Section {
                Stepper("Transfer up to \(preferences.maxParallelTransfers) files at once",
                        value: $preferences.maxParallelTransfers, in: Preferences.maxParallelTransfersRange)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    private static func title(of action: ConflictAction) -> LocalizedStringResource {
        switch action {
        case .ask: LocalizedStringResource("settings.conflict.ask", defaultValue: "Ask")
        case .replace: LocalizedStringResource("settings.conflict.replace", defaultValue: "Replace")
        case .keepBoth: LocalizedStringResource("settings.conflict.keepBoth", defaultValue: "Keep Both")
        case .skip: LocalizedStringResource("settings.conflict.skip", defaultValue: "Skip")
        }
    }
}
