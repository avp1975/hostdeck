import SwiftUI

/// File panel commands. Like `HostdeckCommands`, they act on the app model directly:
/// there is one window, so the target is the shown tab's panel, `model.shownBrowser`. That makes
/// the shortcuts work whenever the panel is on screen, including while the table has focus.
/// While a name is being edited inline they are off, so ⌘⌫ and friends edit the text.
///
/// While the terminal has the keyboard (focused, or filling the tab) they are off too, and so
/// are their shortcuts: SwiftTerm offers every ⌘-key to the main menu first, and a menu item
/// that is merely disabled still swallows its key equivalent. Without the shortcut, the key
/// reaches the terminal and the files are never touched. The same holds while a quick-look
/// window has the keyboard: ⌘⌫, ⌘R … are the editor's there, never the file table's.
///
/// While the cursor is in the filter field only the shortcuts are off: ⌘⌫, ⌘↑ … edit the text
/// there. The items stay on, since the files are in sight and a click in the menu is meant for them.
///
/// Quick look itself has no shortcut in the menu: Space belongs to whatever has the focus, and
/// only the file table turns it into quick look (`FileTableView.FileTable`).
struct FileCommands: Commands {
    let model: AppModel

    private var shown: FileBrowserController? { model.shownBrowser }
    private var keyboardElsewhere: Bool {
        model.quickLooks.keyController != nil || (shown?.terminalOwnsKeyboard ?? false)
    }
    private var browser: FileBrowserController? { keyboardElsewhere ? nil : shown }

    /// `key` with `modifiers`, or no shortcut while the terminal, an editor window or the filter
    /// field has the keyboard.
    private func shortcut(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> KeyboardShortcut? {
        keyboardElsewhere || shown?.filterHasKeyboard == true ? nil : KeyboardShortcut(key, modifiers: modifiers)
    }

    /// "Open With": the default app (⌥⌘↓), other apps for the selected file's type, "Other…".
    /// The default item is always there, so its shortcut is too.
    @ViewBuilder private var openWith: some View {
        let item = browser?.openWithTarget
        let choices = item.map { OpenWithMenu.choices(for: $0, preferred: model.preferences.openWithAppURL) }
        Menu("Open With") {
            Button(choices?.defaultTitle ?? String(localized: "Default Application")) { browser?.openInEditor(app: nil) }
                .keyboardShortcut(shortcut(.downArrow, [.command, .option]))
            ForEach(choices?.others ?? []) { app in
                Button(app.name) { browser?.openInEditor(app: app.url) }
            }
            Divider()
            Button("Other…") { browser?.openInOtherApp() }
        }
        .disabled(item == nil)
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Folder") { browser?.newFolder() }
                .keyboardShortcut(shortcut("n", [.command, .shift]))
                .disabled(!(browser?.canOperate ?? false))
            Button("New File") { browser?.newFile() }
                .keyboardShortcut(shortcut("n", [.command, .option]))
                .disabled(!(browser?.canOperate ?? false))
            Divider()
            Button("Import from SSH Config…") { model.importSSHConfigFromMenu() }
                .disabled(!model.canEditCatalog)
            Divider()
            Button("Quick Look") { browser?.quickLook() }
                .disabled(!(browser?.canQuickLook ?? false))
            openWith
            Divider()
            Button("Upload…") { browser?.chooseAndUpload() }
                .keyboardShortcut(shortcut("u", [.command, .shift]))
                .disabled(!(browser?.canUpload ?? false))
            Button("Download To…") { browser?.chooseFolderAndDownload() }
                .keyboardShortcut(shortcut("d", [.command, .shift]))
                .disabled(!(browser?.canDownload ?? false))
        }

        CommandGroup(after: .saveItem) {
            Divider()
            Button("Rename") { browser?.beginRename() }
                .disabled(!(browser?.canRename ?? false))
            Button("Permissions…") { browser?.showPermissions() }
                .keyboardShortcut(shortcut("i"))
                .disabled(!(browser?.canShowPermissions ?? false))
            Button("Copy Path") { browser?.copyPath() }
                .keyboardShortcut(shortcut("c", [.command, .option]))
                .disabled(!(browser?.canCopyPath ?? false))
            Divider()
            Button("Delete") { browser?.requestDelete() }
                .keyboardShortcut(shortcut(.delete))
                .disabled(!(browser?.canDelete ?? false))
        }

        CommandGroup(before: .toolbar) {
            Toggle("Show Hidden Files", isOn: Binding(
                get: { shown?.session.showHidden ?? false },
                set: { _ in browser?.toggleHidden() }))
                .keyboardShortcut(shortcut(".", [.command, .shift]))
                .disabled(browser == nil || (browser?.isEditing ?? false))
            Button("Refresh") { browser?.refresh() }
                .keyboardShortcut(shortcut("r"))
                .disabled(!(browser?.canOperate ?? false))
            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut(shortcut("["))
                .disabled(!(browser?.canGoBack ?? false))
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut(shortcut("]"))
                .disabled(!(browser?.canGoForward ?? false))
            Button("Enclosing Folder") { browser?.goUp() }
                .keyboardShortcut(shortcut(.upArrow))
                .disabled(!(browser?.canGoUp ?? false))
            Divider()
            Button("Go to Folder…") { browser?.goToFolder() }
                .keyboardShortcut(shortcut("g", [.command, .shift]))
                .disabled(!(browser?.canOperate ?? false))
        }
    }
}
