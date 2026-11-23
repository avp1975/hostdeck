import SwiftUI

@main
struct HostdeckApp: App {
    /// The delegate owns the model, so it can ask before quitting while transfers run.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    private var model: AppModel { delegate.model }

    var body: some Scene {
        // One window: open connections are tabs in its sidebar.
        Window("Hostdeck", id: "main") {
            MainView()
                .environment(model)
        }
        .defaultSize(width: 1000, height: 640)
        .commands {
            // The `.newItem`/`.saveItem` replacements come before FileCommands: declared after it,
            // they would drop its groups placed after those items (its menu items and shortcuts).
            HostdeckFileItemCommands(model: model)
            FileCommands(model: model)
            HostdeckCommands(model: model, updates: delegate.updates)
        }
        Window("Acknowledgements", id: AcknowledgementsWindow.windowID) {
            AcknowledgementsWindow()
        }
        .defaultSize(width: 640, height: 480)
        .windowResizability(.contentMinSize)
        Settings {
            SettingsView(updates: delegate.updates)
                .environment(model)
        }
    }
}
