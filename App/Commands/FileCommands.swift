import AppKit
import SwiftUI

/// The shortcuts of the file commands, kept together: the menu shows them, and a search field
/// that must not let them through to the files knows them by this list.
enum FileShortcut: CaseIterable {
    case newFolder, newFile, openInEditor, upload, download
    case permissions, copyPath, delete
    case showHidden, refresh
    case back, forward, enclosingFolder, goToFolder

    var shortcut: KeyboardShortcut {
        switch self {
        case .newFolder: KeyboardShortcut("n", modifiers: [.command, .shift])
        case .newFile: KeyboardShortcut("n", modifiers: [.command, .option])
        case .openInEditor: KeyboardShortcut(.downArrow, modifiers: [.command, .option])
        case .upload: KeyboardShortcut("u", modifiers: [.command, .shift])
        case .download: KeyboardShortcut("d", modifiers: [.command, .shift])
        case .permissions: KeyboardShortcut("i")
        case .copyPath: KeyboardShortcut("c", modifiers: [.command, .option])
        case .delete: KeyboardShortcut(.delete)
        case .showHidden: KeyboardShortcut(".", modifiers: [.command, .shift])
        case .refresh: KeyboardShortcut("r")
        case .back: KeyboardShortcut("[")
        case .forward: KeyboardShortcut("]")
        case .enclosingFolder: KeyboardShortcut(.upArrow)
        case .goToFolder: KeyboardShortcut("g", modifiers: [.command, .shift])
        }
    }

    /// Whether the key pressed is the shortcut of one of the file commands.
    static func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags
        guard flags.contains(.command) else { return false }
        var modifiers: EventModifiers = .command
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        // With ⌘ alone applied a layout gives the Latin letter, also a Cyrillic one, and the
        // period of ⇧⌘. instead of what Shift makes of it.
        let typed = [event.characters(byApplyingModifiers: .command), event.charactersIgnoringModifiers]
            .compactMap { $0?.lowercased() }
            // The Delete key types DEL, its key equivalent is a backspace.
            .map { $0 == "\u{7F}" ? String(KeyEquivalent.delete.character) : $0 }
        return allCases.contains { command in
            let shortcut = command.shortcut
            return shortcut.modifiers == modifiers && typed.contains(String(shortcut.key.character))
        }
    }
}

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
/// While the cursor is in the filter field, or the search palette is up, only the shortcuts are
/// off: ⌘⌫, ⌘↑ … edit the text there. The items stay on, since the files are in sight and a click
/// in the menu is meant for them.
///
/// Quick look itself has no shortcut in the menu: Space belongs to whatever has the focus, and
/// only the file table turns it into quick look (`FileTableView.FileTable`).
struct FileCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var shown: FileBrowserController? { model.shownBrowser }
    private var keyboardElsewhere: Bool {
        model.quickLooks.keyController != nil || (shown?.terminalOwnsKeyboard ?? false)
    }
    private var browser: FileBrowserController? { keyboardElsewhere ? nil : shown }

    /// The command's shortcut, or none while the terminal, an editor window, the filter field or
    /// the search palette has the keyboard.
    private func shortcut(_ command: FileShortcut) -> KeyboardShortcut? {
        keyboardElsewhere || model.isPaletteShown || shown?.filterHasKeyboard == true ? nil : command.shortcut
    }

    /// "Open With": the default app (⌥⌘↓), other apps for the selected file's type, "Other…".
    /// The default item is always there, so its shortcut is too.
    @ViewBuilder private var openWith: some View {
        let item = browser?.openWithTarget
        let choices = item.map { OpenWithMenu.choices(for: $0, preferred: model.preferences.openWithAppURL) }
        Menu("Open With") {
            Button(choices?.defaultTitle ?? String(localized: "Default Application")) { browser?.openInEditor(app: nil) }
                .keyboardShortcut(shortcut(.openInEditor))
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
                .keyboardShortcut(shortcut(.newFolder))
                .disabled(!(browser?.canOperate ?? false))
            Button("New File") { browser?.newFile() }
                .keyboardShortcut(shortcut(.newFile))
                .disabled(!(browser?.canOperate ?? false))
            Divider()
            Button("Import from SSH Config…") { model.importSSHConfigFromMenu() }
                .disabled(!model.canEditCatalog)
            Button("Edits Not Uploaded…") {
                model.showLeftoverEdits()
                openMainWindow(model, openWindow)
            }
                .disabled(!model.canShowLeftoverEdits)
            Divider()
            Button("Quick Look") { browser?.quickLook() }
                .disabled(!(browser?.canQuickLook ?? false))
            openWith
            Divider()
            Button("Upload…") { browser?.chooseAndUpload() }
                .keyboardShortcut(shortcut(.upload))
                .disabled(!(browser?.canUpload ?? false))
            Button("Download To…") { browser?.chooseFolderAndDownload() }
                .keyboardShortcut(shortcut(.download))
                .disabled(!(browser?.canDownload ?? false))
            Button("Synchronize Folders…") { browser?.synchronizeFolders() }
                .disabled(!(browser?.canOperate ?? false))
        }

        CommandGroup(after: .saveItem) {
            Divider()
            Button(shown?.renameTitle ?? String(localized: "Rename")) { browser?.renameSelection() }
                .disabled(!(browser?.canRenameSelection ?? false))
            Button("Permissions…") { browser?.showPermissions() }
                .keyboardShortcut(shortcut(.permissions))
                .disabled(!(browser?.canShowPermissions ?? false))
            Button("Copy Path") { browser?.copyPath() }
                .keyboardShortcut(shortcut(.copyPath))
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
                .keyboardShortcut(shortcut(.showHidden))
                .disabled(browser == nil || (browser?.isEditing ?? false))
            Button("Refresh") { browser?.refresh() }
                .keyboardShortcut(shortcut(.refresh))
                .disabled(!(browser?.canOperate ?? false))
            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut(shortcut(.back))
                .disabled(!(browser?.canGoBack ?? false))
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut(shortcut(.forward))
                .disabled(!(browser?.canGoForward ?? false))
            Button("Enclosing Folder") { browser?.goUp() }
                .keyboardShortcut(shortcut(.enclosingFolder))
                .disabled(!(browser?.canGoUp ?? false))
            Divider()
            Button("Go to Folder…") { browser?.goToFolder() }
                .keyboardShortcut(shortcut(.goToFolder))
                .disabled(!(browser?.canOperate ?? false))
        }
    }
}
